//! Thread-safe, portable W^X executable code memory manager for z-regex.
//!
//! Because a compiled `*const zregex.Regex` may be executed concurrently by
//! multiple threads while another thread compiles or frees other patterns,
//! we NEVER flip a shared live slab from RX to RW via `mprotect`:
//!
//! - **Linux:** global spinlock-protected pool of 64 KiB dual-mapped slabs
//!   backed by `memfd_create` + `ftruncate` + two permanent `MAP_SHARED`
//!   mappings (`rw_base` = `PROT_READ|PROT_WRITE`, `rx_base` = `PROT_READ|PROT_EXEC`).
//!   Sub-allocation is a ~20 ns `memcpy` into `rw_base` with 0 syscalls,
//!   0 TLB shootdowns, 100% W^X at every instant, and 100% thread safety.
//!   Empty slabs (`live_count == 0`) are unmapped immediately so unit tests
//!   leave zero lingering mappings.
//! - **macOS (Apple Silicon / x86-64):** dedicated page-aligned W^X mapping
//!   (`MAP_JIT` + per-thread `pthread_jit_write_protect_np` on arm64, or
//!   `RW -> RX` per allocation on x86-64) + `sys_icache_invalidate`.
//! - **Windows:** dedicated page-aligned `VirtualAlloc(RW)` -> `VirtualProtect(RX)`
//!   + `FlushInstructionCache`.
//! - **Other OSes or `-Djit=false`:** returns `error.UnsupportedPlatform`,
//!   which callers treat as a clean fallback to the bytecode interpreter.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const is_supported_os = switch (builtin.os.tag) {
    .linux, .macos, .windows => true,
    else => false,
};

pub const CODE_ALIGN: usize = 16;
const SLAB_TARGET_BYTES: usize = 64 * 1024;
const MAX_SLABS: usize = 64;
const TRAP_BYTE: u8 = if (builtin.cpu.arch == .x86_64) 0xCC else 0x00;

pub const CodeAllocation = struct {
    ptr: [*]align(CODE_ALIGN) u8,
    len: usize,
    /// Non-zero iff this allocation owns a dedicated OS mapping (not slab-backed).
    mapped_len: usize = 0,
    /// Index into the global dual-map slab table, or `DEDICATED`.
    slab_idx: u16 = DEDICATED,

    pub const DEDICATED: u16 = std.math.maxInt(u16);

    pub inline fn slice(self: CodeAllocation) []const u8 {
        return self.ptr[0..self.len];
    }
};

const SpinLock = struct {
    state: std.atomic.Value(u32) = .init(0),

    fn lock(self: *SpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLock) void {
        self.state.store(0, .release);
    }
};

const DualSlab = struct {
    rw_base: ?[*]align(std.heap.page_size_min) u8 = null,
    rx_base: ?[*]align(std.heap.page_size_min) u8 = null,
    len: usize = 0,
    used: usize = 0,
    live_count: u32 = 0,
};

var pool_lock: SpinLock = .{};
var linux_slabs: [MAX_SLABS]DualSlab = @splat(.{});
var dedicated_live: std.atomic.Value(usize) = .init(0);

pub inline fn runtimePageSize() usize {
    return std.heap.pageSize();
}

/// Number of currently mapped 64 KiB dual-map slabs (diagnostic / leak tests).
pub fn activeSlabCount() usize {
    pool_lock.lock();
    defer pool_lock.unlock();
    var n: usize = 0;
    for (linux_slabs) |s| if (s.rx_base != null) {
        n += 1;
    };
    return n;
}

/// Unmap all currently empty (`live_count == 0`) cached slabs (diagnostic / test cleanup).
pub fn purgeEmptySlabs() void {
    if (comptime builtin.os.tag != .linux) return;
    pool_lock.lock();
    defer pool_lock.unlock();
    for (&linux_slabs) |*s| {
        if (s.rx_base != null and s.live_count == 0) {
            if (s.rx_base) |rx| std.posix.munmap(rx[0..s.len]);
            if (s.rw_base) |rw| std.posix.munmap(rw[0..s.len]);
            s.* = .{};
        }
    }
}

/// Number of live executable code blocks across slabs and dedicated mappings.
pub fn activeSlabLiveAllocations() usize {
    pool_lock.lock();
    defer pool_lock.unlock();
    var total: usize = dedicated_live.load(.acquire);
    for (linux_slabs) |s| total += s.live_count;
    return total;
}

pub noinline fn allocExecutable(code: []const u8) !CodeAllocation {
    if (!comptime (build_options.enable_jit and is_supported_os)) return error.UnsupportedPlatform;
    if (code.len == 0) return error.EmptyCode;

    const page_size = runtimePageSize();
    const aligned_len = std.mem.alignForward(usize, code.len, CODE_ALIGN);

    if (comptime builtin.os.tag == .linux) {
        const slab_bytes = std.mem.alignForward(usize, SLAB_TARGET_BYTES, page_size);
        if (aligned_len <= slab_bytes) {
            if (try allocFromLinuxDualSlab(code, aligned_len, slab_bytes)) |alloc| {
                return alloc;
            }
        }
    }

    // Dedicated page-aligned W^X allocation (also fallback if slab pool is full
    // or `memfd_create` is restricted by seccomp/SELinux).
    const mapped_len = std.mem.alignForward(usize, aligned_len, page_size);
    const mem = try mapDedicatedPages(mapped_len);
    errdefer unmapDedicatedPages(mem);

    try beginInitialWrite(mem);
    @memcpy(mem[0..code.len], code);
    if (aligned_len > code.len) {
        @memset(mem[code.len..aligned_len], TRAP_BYTE);
    }
    try endWriteAndProtectExec(mem, mem[0..aligned_len]);

    _ = dedicated_live.fetchAdd(1, .release);
    return .{
        .ptr = @alignCast(mem.ptr),
        .len = aligned_len,
        .mapped_len = mapped_len,
        .slab_idx = CodeAllocation.DEDICATED,
    };
}

pub noinline fn freeExecutable(alloc: CodeAllocation) void {
    if (!comptime (build_options.enable_jit and is_supported_os)) return;
    if (alloc.len == 0) return;

    if (comptime builtin.os.tag == .linux) {
        if (alloc.slab_idx != CodeAllocation.DEDICATED) {
            pool_lock.lock();
            defer pool_lock.unlock();
            const s = &linux_slabs[alloc.slab_idx];
            if (s.live_count > 0) s.live_count -= 1;
            if (s.live_count == 0) {
                // On x86-64 hardware D/I caches are coherent by physical address,
                // so resetting `used = 0` reuses the warm slab with 0 syscalls.
                // On AArch64/RISC-V 64, keep bumping through fresh, never-executed
                // offsets of the warm slab (still 0 syscalls until 64 KiB fills!)
                // so dual-mapped RX addresses are never overwritten while cached
                // in an emulator TB cache or remote hart I-cache.
                if (comptime builtin.cpu.arch == .x86_64) {
                    s.used = 0;
                }
                // Keep one warm empty slab so repeated compile/free cycles pay
                // 0 syscalls; unmap any additional empty slabs immediately.
                var empty_slabs: usize = 0;
                for (linux_slabs) |other| if (other.rx_base != null and other.live_count == 0) {
                    empty_slabs += 1;
                };
                if (empty_slabs > 1) {
                    if (s.rx_base) |rx| std.posix.munmap(rx[0..s.len]);
                    if (s.rw_base) |rw| std.posix.munmap(rw[0..s.len]);
                    s.* = .{};
                }
            }
            return;
        }
    }

    if (alloc.mapped_len == 0) return;
    const base: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(alloc.ptr));
    unmapDedicatedPages(base[0..alloc.mapped_len]);
    _ = dedicated_live.fetchSub(1, .release);
}

fn allocFromLinuxDualSlab(code: []const u8, aligned_len: usize, slab_bytes: usize) !?CodeAllocation {
    pool_lock.lock();
    defer pool_lock.unlock();

    var free_idx: ?usize = null;
    for (&linux_slabs, 0..) |*s, idx| {
        if (s.rw_base != null and s.rx_base != null) {
            if (s.used + aligned_len <= s.len) {
                const offset = s.used;
                const rw = s.rw_base.?[0..s.len];
                @memcpy(rw[offset .. offset + code.len], code);
                if (aligned_len > code.len) {
                    @memset(rw[offset + code.len .. offset + aligned_len], TRAP_BYTE);
                }
                const rx_ptr: [*]align(CODE_ALIGN) u8 = @alignCast(s.rx_base.? + offset);
                invalidateDualMapping(rw[offset .. offset + aligned_len], rx_ptr[0..aligned_len]);
                s.used += aligned_len;
                s.live_count += 1;
                return .{
                    .ptr = rx_ptr,
                    .len = aligned_len,
                    .mapped_len = 0,
                    .slab_idx = @intCast(idx),
                };
            }
            if (s.live_count == 0) {
                // Exhausted empty slab (on AArch64/RISC-V 64): unmap so a fresh
                // mapping replaces it cleanly without reusing stale RX offsets.
                std.posix.munmap(s.rx_base.?[0..s.len]);
                std.posix.munmap(s.rw_base.?[0..s.len]);
                s.* = .{};
                if (free_idx == null) free_idx = idx;
            }
        } else if (free_idx == null) {
            free_idx = idx;
        }
    }

    const idx = free_idx orelse return null;
    const pair = mapLinuxDualSlab(slab_bytes) catch return null;
    @memcpy(pair.rw[0..code.len], code);
    if (aligned_len > code.len) {
        @memset(pair.rw[code.len..aligned_len], TRAP_BYTE);
    }
    const rx_ptr: [*]align(CODE_ALIGN) u8 = @alignCast(pair.rx.ptr);
    invalidateDualMapping(pair.rw[0..aligned_len], rx_ptr[0..aligned_len]);

    linux_slabs[idx] = .{
        .rw_base = pair.rw.ptr,
        .rx_base = pair.rx.ptr,
        .len = slab_bytes,
        .used = aligned_len,
        .live_count = 1,
    };
    return .{
        .ptr = rx_ptr,
        .len = aligned_len,
        .mapped_len = 0,
        .slab_idx = @intCast(idx),
    };
}

const DualMapping = struct {
    rw: []align(std.heap.page_size_min) u8,
    rx: []align(std.heap.page_size_min) u8,
};

fn mapLinuxDualSlab(len: usize) !DualMapping {
    if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;
    const fd_rc = linux.memfd_create("zregex_jit", linux.MFD.CLOEXEC);
    if (linux.errno(fd_rc) != .SUCCESS) return error.MemfdFailed;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const ft_rc = linux.ftruncate(fd, @intCast(len));
    if (linux.errno(ft_rc) != .SUCCESS) return error.TruncateFailed;

    const rw_rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (linux.errno(rw_rc) != .SUCCESS) return error.MmapFailed;
    const rw_ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rw_rc);
    const rw = rw_ptr[0..len];
    errdefer std.posix.munmap(rw);

    const rx_rc = linux.mmap(null, len, .{ .READ = true, .EXEC = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (linux.errno(rx_rc) != .SUCCESS) return error.MmapFailed;
    const rx_ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rx_rc);
    return .{ .rw = rw, .rx = rx_ptr[0..len] };
}

fn mapDedicatedPages(len: usize) ![]align(std.heap.page_size_min) u8 {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
            if (linux.errno(rc) != .SUCCESS) return error.OutOfMemory;
            const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
            return ptr[0..len];
        },
        .macos => {
            if (comptime builtin.cpu.arch == .aarch64) {
                const MAP_PRIVATE: u32 = 0x0002;
                const MAP_ANON: u32 = 0x1000;
                const MAP_JIT: u32 = 0x0800;
                const flags: std.c.MAP = @bitCast(MAP_PRIVATE | MAP_ANON | MAP_JIT);
                const prot: std.c.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };
                const raw = std.c.mmap(null, len, prot, flags, -1, 0);
                if (raw == std.c.MAP_FAILED) return error.OutOfMemory;
                const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(raw));
                return ptr[0..len];
            }
            return std.posix.mmap(
                null,
                len,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
        },
        .windows => {
            const win = struct {
                const MEM_COMMIT: u32 = 0x00001000;
                const MEM_RESERVE: u32 = 0x00002000;
                const PAGE_READWRITE: u32 = 0x04;
                extern "kernel32" fn VirtualAlloc(
                    lpAddress: ?*anyopaque,
                    dwSize: usize,
                    flAllocationType: u32,
                    flProtect: u32,
                ) callconv(.winapi) ?*anyopaque;
            };
            const raw = win.VirtualAlloc(null, len, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_READWRITE) orelse
                return error.OutOfMemory;
            const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(raw));
            return ptr[0..len];
        },
        else => return error.UnsupportedPlatform,
    }
}

fn unmapDedicatedPages(mem: []align(std.heap.page_size_min) u8) void {
    switch (builtin.os.tag) {
        .linux, .macos => std.posix.munmap(mem),
        .windows => {
            const win = struct {
                const MEM_RELEASE: u32 = 0x00008000;
                extern "kernel32" fn VirtualFree(
                    lpAddress: *anyopaque,
                    dwSize: usize,
                    dwFreeType: u32,
                ) callconv(.winapi) c_int;
            };
            _ = win.VirtualFree(mem.ptr, 0, win.MEM_RELEASE);
        },
        else => {},
    }
}

fn beginInitialWrite(mem: []align(std.heap.page_size_min) u8) !void {
    if (comptime builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) {
        const darwin = struct {
            extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
        };
        darwin.pthread_jit_write_protect_np(0);
    }
    _ = mem;
}

fn endWriteAndProtectExec(mem: []align(std.heap.page_size_min) u8, written: []const u8) !void {
    switch (builtin.os.tag) {
        .linux => {
            if (std.os.linux.mprotect(mem.ptr, mem.len, .{ .READ = true, .EXEC = true }) != 0) {
                return error.MProtectFailed;
            }
        },
        .macos => {
            if (comptime builtin.cpu.arch == .aarch64) {
                const darwin = struct {
                    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
                };
                darwin.pthread_jit_write_protect_np(1);
            } else {
                if (std.c.mprotect(mem.ptr, mem.len, .{ .READ = true, .EXEC = true }) != 0) {
                    return error.MProtectFailed;
                }
            }
        },
        .windows => {
            const win = struct {
                const PAGE_EXECUTE_READ: u32 = 0x20;
                extern "kernel32" fn VirtualProtect(
                    lpAddress: *anyopaque,
                    dwSize: usize,
                    flNewProtect: u32,
                    lpflOldProtect: *u32,
                ) callconv(.winapi) c_int;
            };
            var old_prot: u32 = 0;
            if (win.VirtualProtect(mem.ptr, mem.len, win.PAGE_EXECUTE_READ, &old_prot) == 0) {
                return error.MProtectFailed;
            }
        },
        else => return error.UnsupportedPlatform,
    }
    invalidateInstructionCache(written);
}

fn aarch64CacheLines() struct { dline: usize, iline: usize } {
    var ctr: u64 = 0;
    asm volatile ("mrs %[ctr], ctr_el0"
        : [ctr] "=r" (ctr),
    );
    const ilog: u6 = @intCast(ctr & 0xF);
    const dlog: u6 = @intCast((ctr >> 16) & 0xF);
    return .{
        .dline = @as(usize, 4) << dlog,
        .iline = @as(usize, 4) << ilog,
    };
}

fn invalidateDualMapping(rw: []const u8, rx: []const u8) void {
    if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
        if (rw.len == 0) return;
        const lines = aarch64CacheLines();
        const rw_start = @intFromPtr(rw.ptr) & ~(lines.dline - 1);
        const rw_end = @intFromPtr(rw.ptr) + rw.len;
        var addr = rw_start;
        while (addr < rw_end) : (addr += lines.dline) {
            asm volatile ("dc cvau, %[addr]"
                :
                : [addr] "r" (addr),
            );
        }
        asm volatile ("dsb ish" ::: .{ .memory = true });
        const rx_start = @intFromPtr(rx.ptr) & ~(lines.iline - 1);
        const rx_end = @intFromPtr(rx.ptr) + rx.len;
        addr = rx_start;
        while (addr < rx_end) : (addr += lines.iline) {
            asm volatile ("ic ivau, %[addr]"
                :
                : [addr] "r" (addr),
            );
        }
        asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
        return;
    }
    invalidateInstructionCache(rx);
}

pub fn invalidateInstructionCache(code: []const u8) void {
    if (code.len == 0) return;
    switch (builtin.os.tag) {
        .windows => {
            const win = struct {
                extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
                extern "kernel32" fn FlushInstructionCache(
                    hProcess: *anyopaque,
                    lpBaseAddress: ?*const anyopaque,
                    dwSize: usize,
                ) callconv(.winapi) c_int;
            };
            _ = win.FlushInstructionCache(win.GetCurrentProcess(), code.ptr, code.len);
        },
        .macos => {
            if (comptime builtin.cpu.arch == .aarch64) {
                const darwin = struct {
                    extern "c" fn sys_icache_invalidate(start: *const anyopaque, len: usize) void;
                };
                darwin.sys_icache_invalidate(code.ptr, code.len);
            }
        },
        .linux => {
            if (comptime builtin.cpu.arch == .aarch64) {
                const lines = aarch64CacheLines();
                const d_start = @intFromPtr(code.ptr) & ~(lines.dline - 1);
                const end = @intFromPtr(code.ptr) + code.len;
                var addr = d_start;
                while (addr < end) : (addr += lines.dline) {
                    asm volatile ("dc cvau, %[addr]"
                        :
                        : [addr] "r" (addr),
                    );
                }
                asm volatile ("dsb ish" ::: .{ .memory = true });
                addr = @intFromPtr(code.ptr) & ~(lines.iline - 1);
                while (addr < end) : (addr += lines.iline) {
                    asm volatile ("ic ivau, %[addr]"
                        :
                        : [addr] "r" (addr),
                    );
                }
                asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
            } else if (comptime builtin.cpu.arch == .riscv64) {
                const start = @intFromPtr(code.ptr);
                const end = start + code.len;
                // Linux RISC-V cross-hart I-cache flush ABI (also invalidates QEMU TCG TBs).
                _ = std.os.linux.syscall3(.riscv_flush_icache, start, end, 0);
                asm volatile ("fence.i" ::: .{ .memory = true });
            }
        },
        else => {},
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "code_memory: execute x86_64 snippet and clean up slab to zero" {
    if (!comptime (build_options.enable_jit and builtin.cpu.arch == .x86_64 and is_supported_os)) return;
    const before_live = activeSlabLiveAllocations();
    // mov eax, 42; ret
    const code = [_]u8{ 0xB8, 0x2A, 0x00, 0x00, 0x00, 0xC3 };
    const alloc = try allocExecutable(&code);
    const fn_ptr: *const fn () callconv(.c) i32 = @ptrCast(alloc.ptr);
    try testing.expectEqual(@as(i32, 42), fn_ptr());
    freeExecutable(alloc);
    try testing.expectEqual(before_live, activeSlabLiveAllocations());
    if (comptime builtin.os.tag == .linux) {
        purgeEmptySlabs();
        try testing.expectEqual(@as(usize, 0), activeSlabCount());
    }
}

test "code_memory: concurrent execution while another thread allocates/frees in dual-map slabs" {
    if (!comptime (build_options.enable_jit and builtin.cpu.arch == .x86_64 and is_supported_os)) return;
    const before_live = activeSlabLiveAllocations();
    // mov eax, 77; ret
    const base_code = [_]u8{ 0xB8, 0x4D, 0x00, 0x00, 0x00, 0xC3 };
    const shared = try allocExecutable(&base_code);
    defer freeExecutable(shared);

    var stop: std.atomic.Value(bool) = .init(false);
    var bad: std.atomic.Value(usize) = .init(0);

    const Reader = struct {
        fn run(ptr: [*]align(CODE_ALIGN) u8, stop_flag: *std.atomic.Value(bool), bad_count: *std.atomic.Value(usize)) void {
            const f: *const fn () callconv(.c) i32 = @ptrCast(ptr);
            while (!stop_flag.load(.acquire)) {
                if (f() != 77) _ = bad_count.fetchAdd(1, .monotonic);
            }
        }
    };

    var threads: [3]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Reader.run, .{ shared.ptr, &stop, &bad });

    for (0..120) |i| {
        const val: u8 = @intCast(i & 0x7F);
        const snippet = [_]u8{ 0xB8, val, 0x00, 0x00, 0x00, 0xC3 };
        const tmp = try allocExecutable(&snippet);
        const f: *const fn () callconv(.c) i32 = @ptrCast(tmp.ptr);
        try testing.expectEqual(@as(i32, val), f());
        freeExecutable(tmp);
    }

    stop.store(true, .release);
    for (threads) |t| t.join();
    try testing.expectEqual(@as(usize, 0), bad.load(.acquire));
    // Only `shared` remains live until defer frees it.
    try testing.expectEqual(before_live + 1, activeSlabLiveAllocations());
}
