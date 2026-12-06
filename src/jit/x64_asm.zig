//! Minimal, self-contained x86-64 machine code assembler for z-regex JIT.
//!
//! Zero external dependencies. Supports:
//! - Full 64-bit & 32-bit GPR register set (`rax`..`r15`), with automatic
//!   `ModRM`/`SIB` handling for `rsp`/`r12` and `rbp`/`r13`.
//! - Indexed `u8` (scale 1) and `u16` (scale 2) memory loads and immediate
//!   compares for unified WTF-8 / UTF-16 regex codegen.
//! - Position-independent forward/backward `Label` branches, `lea rip+label`
//!   (for backtrack continuation addresses), and an inline deduplicated
//!   read-only data pool with `bt [rip + data], r32` (32-byte ASCII bitmaps).
//! - Portable SysV (Linux/macOS) and Win64 prolog/epilog and argument regs.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const code_memory = @import("code_memory.zig");

pub const Reg = enum(u4) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,

    pub inline fn low3(self: Reg) u3 {
        return @truncate(@backingInt(self));
    }

    pub inline fn hi(self: Reg) bool {
        return @backingInt(self) >= 8;
    }
};

pub const Scale = enum(u2) {
    x1 = 0,
    x2 = 1,
    x4 = 2,
    x8 = 3,
};

pub const Cond = enum(u4) {
    o = 0x0,
    no = 0x1,
    b = 0x2, // unsigned <  (cf=1)
    ae = 0x3, // unsigned >= (cf=0)
    e = 0x4, // ==          (zf=1)
    ne = 0x5, // !=          (zf=0)
    be = 0x6, // unsigned <= (cf=1 or zf=1)
    a = 0x7, // unsigned >  (cf=0 and zf=0)
    s = 0x8, // sign        (sf=1)
    ns = 0x9, // no sign     (sf=0)
    p = 0xA,
    np = 0xB,
    l = 0xC, // signed <
    ge = 0xD, // signed >=
    le = 0xE, // signed <=
    g = 0xF, // signed >

    pub const c = Cond.b;
    pub const nc = Cond.ae;
    pub const z = Cond.e;
    pub const nz = Cond.ne;

    pub inline fn invert(self: Cond) Cond {
        return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
    }
};

pub const Label = enum(u32) { _ };
pub const DataId = enum(u32) { _ };

pub const is_win64 = builtin.os.tag == .windows;

/// C-ABI integer argument registers on the current OS (SysV vs Win64).
pub const ARG0: Reg = if (is_win64) .rcx else .rdi;
pub const ARG1: Reg = if (is_win64) .rdx else .rsi;
pub const ARG2: Reg = if (is_win64) .r8 else .rdx;
pub const ARG3: Reg = if (is_win64) .r9 else .rcx;

const UNBOUND: u32 = std.math.maxInt(u32);

const FixupKind = enum(u8) {
    label_rel32,
    data_rel32,
};

const Fixup = struct {
    kind: FixupKind,
    /// Byte offset of the 4-byte `rel32` displacement inside `code`.
    patch_offset: u32,
    /// Target `Label` or `DataId` index.
    target: u32,
};

const DataEntry = struct {
    offset: u32,
    len: u32,
    alignment: u8,
    final_offset: u32 = 0,
};

pub const Error = std.mem.Allocator.Error || error{
    CodeTooLarge,
    UnboundLabel,
    DisplacementOverflow,
};

pub const Assembler = struct {
    gpa: std.mem.Allocator,
    code: std.ArrayListUnmanaged(u8) = .empty,
    labels: std.ArrayListUnmanaged(u32) = .empty,
    fixups: std.ArrayListUnmanaged(Fixup) = .empty,
    data_bytes: std.ArrayListUnmanaged(u8) = .empty,
    data_entries: std.ArrayListUnmanaged(DataEntry) = .empty,
    max_code_bytes: usize = 256 * 1024,

    pub fn init(gpa: std.mem.Allocator) Assembler {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Assembler) void {
        self.code.deinit(self.gpa);
        self.labels.deinit(self.gpa);
        self.fixups.deinit(self.gpa);
        self.data_bytes.deinit(self.gpa);
        self.data_entries.deinit(self.gpa);
    }

    /// Pre-reserve internal buffers to avoid repeated reallocations during compilation.
    pub fn reserve(self: *Assembler, code_cap: usize, label_cap: usize, fixup_cap: usize) std.mem.Allocator.Error!void {
        try self.code.ensureTotalCapacity(self.gpa, code_cap);
        try self.labels.ensureTotalCapacity(self.gpa, label_cap);
        try self.fixups.ensureTotalCapacity(self.gpa, fixup_cap);
    }

    pub fn offset(self: *const Assembler) u32 {
        return @intCast(self.code.items.len);
    }

    pub fn newLabel(self: *Assembler) Error!Label {
        const id: u32 = @intCast(self.labels.items.len);
        try self.labels.append(self.gpa, UNBOUND);
        return @fromBackingInt(@intCast(id));
    }

    pub fn bind(self: *Assembler, label: Label) void {
        const idx = @backingInt(label);
        std.debug.assert(self.labels.items[idx] == UNBOUND);
        self.labels.items[idx] = @intCast(self.code.items.len);
    }

    /// Append immutable bytes to the inline RIP-relative data pool. Identical
    /// payloads with compatible alignment are deduplicated automatically so
    /// `u8` and `u16` entry points share 32-byte ASCII bitmaps for free.
    pub fn addData(self: *Assembler, bytes: []const u8, alignment: u8) Error!DataId {
        std.debug.assert(alignment > 0 and (alignment & (alignment - 1)) == 0);
        for (self.data_entries.items, 0..) |entry, i| {
            if (entry.len == bytes.len and entry.alignment >= alignment) {
                const existing = self.data_bytes.items[entry.offset .. entry.offset + entry.len];
                if (std.mem.eql(u8, existing, bytes)) {
                    return @fromBackingInt(@intCast(@as(u32, @intCast(i))));
                }
            }
        }
        const data_off: u32 = @intCast(self.data_bytes.items.len);
        try self.data_bytes.appendSlice(self.gpa, bytes);
        const id: u32 = @intCast(self.data_entries.items.len);
        try self.data_entries.append(self.gpa, .{
            .offset = data_off,
            .len = @intCast(bytes.len),
            .alignment = alignment,
        });
        return @fromBackingInt(@intCast(id));
    }

    /// Pad code stream with single-byte `NOP`s up to `alignment` (power of 2).
    pub fn alignCode(self: *Assembler, alignment: u8) Error!void {
        std.debug.assert(alignment > 0 and (alignment & (alignment - 1)) == 0);
        const mask: usize = alignment - 1;
        while ((self.code.items.len & mask) != 0) {
            try self.emitByte(0x90);
        }
    }

    /// Emit inline data pool after code (16-byte aligned with `int3` guard
    /// bytes) and resolve all `rel32` label & data fixups.
    pub fn finalize(self: *Assembler) Error![]const u8 {
        if (self.data_entries.items.len > 0) {
            // Separate code from inline rodata with trap padding up to 16B.
            while ((self.code.items.len & 15) != 0) {
                try self.emitByte(0xCC);
            }
            for (self.data_entries.items) |*entry| {
                const mask: usize = entry.alignment - 1;
                while ((self.code.items.len & mask) != 0) {
                    try self.emitByte(0x00);
                }
                entry.final_offset = @intCast(self.code.items.len);
                const payload = self.data_bytes.items[entry.offset .. entry.offset + entry.len];
                if (self.code.items.len + payload.len > self.max_code_bytes) {
                    return error.CodeTooLarge;
                }
                try self.code.appendSlice(self.gpa, payload);
            }
        }

        for (self.fixups.items) |fix| {
            const target_off: u32 = switch (fix.kind) {
                .label_rel32 => blk: {
                    const pos = self.labels.items[fix.target];
                    if (pos == UNBOUND) return error.UnboundLabel;
                    break :blk pos;
                },
                .data_rel32 => self.data_entries.items[fix.target].final_offset,
            };
            const next_rip: i64 = @as(i64, fix.patch_offset) + 4;
            const delta: i64 = @as(i64, target_off) - next_rip;
            if (delta < std.math.minInt(i32) or delta > std.math.maxInt(i32)) {
                return error.DisplacementOverflow;
            }
            const rel: i32 = @intCast(delta);
            std.mem.writeInt(i32, self.code.items[fix.patch_offset..][0..4], rel, .little);
        }

        return self.code.items;
    }

    // --------------------------------------------------------- ABI prolog/epilog

    /// Compute the stack subtraction needed so `rsp` is 16-byte aligned after
    /// saving all callee-saved registers, plus `extra_frame_bytes` of locals
    /// (and Win64's 32-byte shadow space).
    pub fn frameSubBytes(extra_frame_bytes: u32) u32 {
        // SysV pushes 6 regs (48 B) -> rsp mod 16 == 8.
        // Win64 pushes 8 regs (64 B) -> rsp mod 16 == 8.
        // In both ABIs we need `frame_sub % 16 == 8`.
        const shadow: u32 = if (is_win64) 32 else 0;
        const base = shadow + extra_frame_bytes;
        const rem = base & 15;
        return if (rem <= 8) base + (8 - rem) else base + (24 - rem);
    }

    /// Save callee-saved GPRs and allocate aligned stack frame.
    /// Locals live at `[rsp + shadow .. rsp + frame_sub]`.
    pub fn emitProlog(self: *Assembler, extra_frame_bytes: u32) Error!void {
        try self.push(.rbx);
        try self.push(.rbp);
        if (comptime is_win64) {
            try self.push(.rsi);
            try self.push(.rdi);
        }
        try self.push(.r12);
        try self.push(.r13);
        try self.push(.r14);
        try self.push(.r15);
        const sub_bytes = frameSubBytes(extra_frame_bytes);
        if (sub_bytes > 0) try self.subRegImm32(.rsp, @intCast(sub_bytes));
    }

    /// Restore stack frame, pop callee-saved GPRs, and return.
    pub fn emitEpilog(self: *Assembler, extra_frame_bytes: u32) Error!void {
        const sub_bytes = frameSubBytes(extra_frame_bytes);
        if (sub_bytes > 0) try self.addRegImm32(.rsp, @intCast(sub_bytes));
        try self.pop(.r15);
        try self.pop(.r14);
        try self.pop(.r13);
        try self.pop(.r12);
        if (comptime is_win64) {
            try self.pop(.rdi);
            try self.pop(.rsi);
        }
        try self.pop(.rbp);
        try self.pop(.rbx);
        try self.ret();
    }

    // --------------------------------------------------------- low-level emitters

    inline fn emitByte(self: *Assembler, b: u8) Error!void {
        if (self.code.items.len >= self.max_code_bytes) return error.CodeTooLarge;
        try self.code.append(self.gpa, b);
    }

    inline fn emitU16(self: *Assembler, v: u16) Error!void {
        if (self.code.items.len + 2 > self.max_code_bytes) return error.CodeTooLarge;
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, v, .little);
        try self.code.appendSlice(self.gpa, &buf);
    }

    inline fn emitI32(self: *Assembler, v: i32) Error!void {
        if (self.code.items.len + 4 > self.max_code_bytes) return error.CodeTooLarge;
        var buf: [4]u8 = undefined;
        std.mem.writeInt(i32, &buf, v, .little);
        try self.code.appendSlice(self.gpa, &buf);
    }

    inline fn emitU32(self: *Assembler, v: u32) Error!void {
        try self.emitI32(@bitCast(v));
    }

    inline fn emitU64(self: *Assembler, v: u64) Error!void {
        if (self.code.items.len + 8 > self.max_code_bytes) return error.CodeTooLarge;
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .little);
        try self.code.appendSlice(self.gpa, &buf);
    }

    inline fn emitRex(self: *Assembler, w: bool, r: bool, x: bool, b: bool, force: bool) Error!void {
        if (w or r or x or b or force) {
            const rex: u8 = 0x40 |
                (@as(u8, @intFromBool(w)) << 3) |
                (@as(u8, @intFromBool(r)) << 2) |
                (@as(u8, @intFromBool(x)) << 1) |
                @as(u8, @intFromBool(b));
            try self.emitByte(rex);
        }
    }

    inline fn modRm(mod: u2, reg: u3, rm: u3) u8 {
        return (@as(u8, mod) << 6) | (@as(u8, reg) << 3) | @as(u8, rm);
    }

    inline fn sib(scale: Scale, index: u3, base: u3) u8 {
        return (@as(u8, @backingInt(scale)) << 6) | (@as(u8, index) << 3) | @as(u8, base);
    }

    fn emitMemModRm(self: *Assembler, reg_field: u3, base: Reg, disp: i32) Error!void {
        const b3 = base.low3();
        // `rbp`/`r13` (low3 == 5) cannot use mod=00 (that encodes RIP-relative).
        const needs_disp8 = (disp == 0 and b3 == 5) or (disp != 0 and disp >= -128 and disp <= 127);
        const mod: u2 = if (disp == 0 and b3 != 5) 0b00 else if (needs_disp8) 0b01 else 0b10;

        try self.emitByte(modRm(mod, reg_field, b3));
        // `rsp`/`r12` (low3 == 4) always requires a SIB byte (index=4 means none).
        if (b3 == 4) try self.emitByte(0x24);

        if (mod == 0b01) {
            try self.emitByte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 0b10) {
            try self.emitI32(disp);
        }
    }

    fn emitSibModRm(self: *Assembler, reg_field: u3, base: Reg, index: Reg, scale: Scale, disp: i32) Error!void {
        std.debug.assert(index != .rsp);
        const b3 = base.low3();
        const needs_disp8 = (disp == 0 and b3 == 5) or (disp != 0 and disp >= -128 and disp <= 127);
        const mod: u2 = if (disp == 0 and b3 != 5) 0b00 else if (needs_disp8) 0b01 else 0b10;

        try self.emitByte(modRm(mod, reg_field, 4));
        try self.emitByte(sib(scale, index.low3(), b3));

        if (mod == 0b01) {
            try self.emitByte(@bitCast(@as(i8, @intCast(disp))));
        } else if (mod == 0b10) {
            try self.emitI32(disp);
        }
    }

    // --------------------------------------------------------- stack & misc

    pub fn push(self: *Assembler, r: Reg) Error!void {
        try self.emitRex(false, false, false, r.hi(), false);
        try self.emitByte(0x50 + @as(u8, r.low3()));
    }

    pub fn pop(self: *Assembler, r: Reg) Error!void {
        try self.emitRex(false, false, false, r.hi(), false);
        try self.emitByte(0x58 + @as(u8, r.low3()));
    }

    pub fn ret(self: *Assembler) Error!void {
        try self.emitByte(0xC3);
    }

    pub fn nop(self: *Assembler) Error!void {
        try self.emitByte(0x90);
    }

    pub fn int3(self: *Assembler) Error!void {
        try self.emitByte(0xCC);
    }

    // --------------------------------------------------------- moves & loads

    pub fn movRegReg64(self: *Assembler, dst: Reg, src: Reg) Error!void {
        if (dst == src) return;
        try self.emitRex(true, src.hi(), false, dst.hi(), false);
        try self.emitByte(0x89);
        try self.emitByte(modRm(0b11, src.low3(), dst.low3()));
    }

    pub fn movRegReg32(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emitRex(false, src.hi(), false, dst.hi(), false);
        try self.emitByte(0x89);
        try self.emitByte(modRm(0b11, src.low3(), dst.low3()));
    }

    /// `mov r32, imm32` (zero-extends into full 64-bit register). Uses `xor` for 0.
    pub fn movImm32(self: *Assembler, dst: Reg, imm: u32) Error!void {
        if (imm == 0) {
            try self.xorRegReg32(dst, dst);
            return;
        }
        try self.emitRex(false, false, false, dst.hi(), false);
        try self.emitByte(0xB8 + @as(u8, dst.low3()));
        try self.emitU32(imm);
    }

    /// `mov r64, imm64` (full 64-bit immediate, e.g. C-ABI helper address).
    pub fn movImm64(self: *Assembler, dst: Reg, imm: u64) Error!void {
        if (imm <= std.math.maxInt(u32)) {
            try self.movImm32(dst, @intCast(imm));
            return;
        }
        try self.emitRex(true, false, false, dst.hi(), false);
        try self.emitByte(0xB8 + @as(u8, dst.low3()));
        try self.emitU64(imm);
    }

    pub fn movLoad64(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.emitRex(true, dst.hi(), false, base.hi(), false);
        try self.emitByte(0x8B);
        try self.emitMemModRm(dst.low3(), base, disp);
    }

    pub fn movStore64(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        try self.emitRex(true, src.hi(), false, base.hi(), false);
        try self.emitByte(0x89);
        try self.emitMemModRm(src.low3(), base, disp);
    }

    pub fn movLoad32(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.emitRex(false, dst.hi(), false, base.hi(), false);
        try self.emitByte(0x8B);
        try self.emitMemModRm(dst.low3(), base, disp);
    }

    pub fn movStore32(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        try self.emitRex(false, src.hi(), false, base.hi(), false);
        try self.emitByte(0x89);
        try self.emitMemModRm(src.low3(), base, disp);
    }

    pub fn movStoreImm32(self: *Assembler, base: Reg, disp: i32, imm: u32) Error!void {
        try self.emitRex(false, false, false, base.hi(), false);
        try self.emitByte(0xC7);
        try self.emitMemModRm(0, base, disp);
        try self.emitU32(imm);
    }

    /// `mov qword [base + disp], sign_extend(imm32)`.
    pub fn movStoreImm64(self: *Assembler, base: Reg, disp: i32, imm: i32) Error!void {
        try self.emitRex(true, false, false, base.hi(), false);
        try self.emitByte(0xC7);
        try self.emitMemModRm(0, base, disp);
        try self.emitI32(imm);
    }

    pub fn movLoad8(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.emitRex(false, dst.hi(), false, base.hi(), false);
        try self.emitByte(0x0F);
        try self.emitByte(0xB6);
        try self.emitMemModRm(dst.low3(), base, disp);
    }

    pub fn movLoad16(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.emitRex(false, dst.hi(), false, base.hi(), false);
        try self.emitByte(0x0F);
        try self.emitByte(0xB7);
        try self.emitMemModRm(dst.low3(), base, disp);
    }

    pub fn movStore8(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        const needs_spl_rex = src.low3() >= 4;
        try self.emitRex(false, src.hi(), false, base.hi(), needs_spl_rex);
        try self.emitByte(0x88);
        try self.emitMemModRm(src.low3(), base, disp);
    }

    /// `movzx dst32, byte [base + index*1 + disp]` (WTF-8 unit load).
    pub fn movzx8Indexed(self: *Assembler, dst: Reg, base: Reg, index: Reg, disp: i32) Error!void {
        try self.emitRex(false, dst.hi(), index.hi(), base.hi(), false);
        try self.emitByte(0x0F);
        try self.emitByte(0xB6);
        try self.emitSibModRm(dst.low3(), base, index, .x1, disp);
    }

    /// `movzx dst32, word [base + index*2 + disp]` (UTF-16 unit load).
    pub fn movzx16Indexed(self: *Assembler, dst: Reg, base: Reg, index: Reg, disp: i32) Error!void {
        try self.emitRex(false, dst.hi(), index.hi(), base.hi(), false);
        try self.emitByte(0x0F);
        try self.emitByte(0xB7);
        try self.emitSibModRm(dst.low3(), base, index, .x2, disp);
    }

    /// `mov dst64, [base + index*scale + disp]`.
    pub fn movLoad64Indexed(self: *Assembler, dst: Reg, base: Reg, index: Reg, scale: Scale, disp: i32) Error!void {
        try self.emitRex(true, dst.hi(), index.hi(), base.hi(), false);
        try self.emitByte(0x8B);
        try self.emitSibModRm(dst.low3(), base, index, scale, disp);
    }

    /// `mov [base + index*scale + disp], src64`.
    pub fn movStore64Indexed(self: *Assembler, base: Reg, index: Reg, scale: Scale, disp: i32, src: Reg) Error!void {
        try self.emitRex(true, src.hi(), index.hi(), base.hi(), false);
        try self.emitByte(0x89);
        try self.emitSibModRm(src.low3(), base, index, scale, disp);
    }

    /// `mov dst32, [base + index*scale + disp]`.
    pub fn movLoad32Indexed(self: *Assembler, dst: Reg, base: Reg, index: Reg, scale: Scale, disp: i32) Error!void {
        try self.emitRex(false, dst.hi(), index.hi(), base.hi(), false);
        try self.emitByte(0x8B);
        try self.emitSibModRm(dst.low3(), base, index, scale, disp);
    }

    /// `mov [base + index*scale + disp], src32`.
    pub fn movStore32Indexed(self: *Assembler, base: Reg, index: Reg, scale: Scale, disp: i32, src: Reg) Error!void {
        try self.emitRex(false, src.hi(), index.hi(), base.hi(), false);
        try self.emitByte(0x89);
        try self.emitSibModRm(src.low3(), base, index, scale, disp);
    }

    /// `cmp byte [base + index*1 + disp], imm8`.
    pub fn cmpMem8IndexedImm(self: *Assembler, base: Reg, index: Reg, disp: i32, imm: u8) Error!void {
        try self.emitRex(false, false, index.hi(), base.hi(), false);
        try self.emitByte(0x80);
        try self.emitSibModRm(7, base, index, .x1, disp);
        try self.emitByte(imm);
    }

    /// `cmp word [base + index*2 + disp], imm16`.
    pub fn cmpMem16IndexedImm(self: *Assembler, base: Reg, index: Reg, disp: i32, imm: u16) Error!void {
        try self.emitByte(0x66);
        try self.emitRex(false, false, index.hi(), base.hi(), false);
        try self.emitByte(0x81);
        try self.emitSibModRm(7, base, index, .x2, disp);
        try self.emitU16(imm);
    }

    pub fn lea64(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.emitRex(true, dst.hi(), false, base.hi(), false);
        try self.emitByte(0x8D);
        try self.emitMemModRm(dst.low3(), base, disp);
    }

    pub fn leaIndexed64(self: *Assembler, dst: Reg, base: Reg, index: Reg, scale: Scale, disp: i32) Error!void {
        try self.emitRex(true, dst.hi(), index.hi(), base.hi(), false);
        try self.emitByte(0x8D);
        try self.emitSibModRm(dst.low3(), base, index, scale, disp);
    }

    /// `lea dst, [rip + label]` — loads runtime address of `label`.
    pub fn leaRipLabel(self: *Assembler, dst: Reg, label: Label) Error!void {
        try self.emitRex(true, dst.hi(), false, false, false);
        try self.emitByte(0x8D);
        try self.emitByte(modRm(0b00, dst.low3(), 0b101));
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emitI32(0);
        try self.fixups.append(self.gpa, .{
            .kind = .label_rel32,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    /// `lea dst, [rip + data]` — loads runtime address of inline data blob.
    pub fn leaRipData(self: *Assembler, dst: Reg, data_id: DataId) Error!void {
        try self.emitRex(true, dst.hi(), false, false, false);
        try self.emitByte(0x8D);
        try self.emitByte(modRm(0b00, dst.low3(), 0b101));
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emitI32(0);
        try self.fixups.append(self.gpa, .{
            .kind = .data_rel32,
            .patch_offset = patch_off,
            .target = @backingInt(data_id),
        });
    }

    /// `bt dword [rip + data], bit_reg32` — sets `CF` to bit `bit_reg32` of
    /// the bitmap at `data_id` (valid for bit indices `0..255` in 32B bitmap).
    pub fn btRipData32(self: *Assembler, data_id: DataId, bit_reg: Reg) Error!void {
        try self.emitRex(false, bit_reg.hi(), false, false, false);
        try self.emitByte(0x0F);
        try self.emitByte(0xA3);
        try self.emitByte(modRm(0b00, bit_reg.low3(), 0b101));
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emitI32(0);
        try self.fixups.append(self.gpa, .{
            .kind = .data_rel32,
            .patch_offset = patch_off,
            .target = @backingInt(data_id),
        });
    }

    // --------------------------------------------------------- ALU & compares

    fn emitAluRegReg(self: *Assembler, w: bool, op: u8, dst: Reg, src: Reg) Error!void {
        try self.emitRex(w, src.hi(), false, dst.hi(), false);
        try self.emitByte(op);
        try self.emitByte(modRm(0b11, src.low3(), dst.low3()));
    }

    fn emitAluRegImm(self: *Assembler, w: bool, subop: u3, dst: Reg, imm: i32) Error!void {
        try self.emitRex(w, false, false, dst.hi(), false);
        if (imm >= -128 and imm <= 127) {
            try self.emitByte(0x83);
            try self.emitByte(modRm(0b11, subop, dst.low3()));
            try self.emitByte(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emitByte(0x81);
            try self.emitByte(modRm(0b11, subop, dst.low3()));
            try self.emitI32(imm);
        }
    }

    pub fn addRegReg64(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emitAluRegReg(true, 0x01, dst, src);
    }

    pub fn subRegReg64(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emitAluRegReg(true, 0x29, dst, src);
    }

    pub fn orRegReg64(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emitAluRegReg(true, 0x09, dst, src);
    }

    pub fn andRegReg64(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emitAluRegReg(true, 0x21, dst, src);
    }

    pub fn xorRegReg32(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emitAluRegReg(false, 0x31, dst, src);
    }

    pub fn cmpRegReg64(self: *Assembler, a: Reg, b: Reg) Error!void {
        try self.emitAluRegReg(true, 0x39, a, b);
    }

    pub fn cmpRegReg32(self: *Assembler, a: Reg, b: Reg) Error!void {
        try self.emitAluRegReg(false, 0x39, a, b);
    }

    pub fn addRegImm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(true, 0, dst, imm);
    }

    pub fn orRegImm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(true, 1, dst, imm);
    }

    pub fn andRegImm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(true, 4, dst, imm);
    }

    pub fn subRegImm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(true, 5, dst, imm);
    }

    pub fn cmpRegImm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(true, 7, dst, imm);
    }

    pub fn addReg32Imm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(false, 0, dst, imm);
    }

    pub fn orReg32Imm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(false, 1, dst, imm);
    }

    pub fn andReg32Imm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(false, 4, dst, imm);
    }

    pub fn subReg32Imm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(false, 5, dst, imm);
    }

    pub fn cmpReg32Imm32(self: *Assembler, dst: Reg, imm: i32) Error!void {
        try self.emitAluRegImm(false, 7, dst, imm);
    }

    pub fn cmpMem64Imm32(self: *Assembler, base: Reg, disp: i32, imm: i32) Error!void {
        try self.emitRex(true, false, false, base.hi(), false);
        if (imm >= -128 and imm <= 127) {
            try self.emitByte(0x83);
            try self.emitMemModRm(7, base, disp);
            try self.emitByte(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emitByte(0x81);
            try self.emitMemModRm(7, base, disp);
            try self.emitI32(imm);
        }
    }

    pub fn cmpMem32Imm32(self: *Assembler, base: Reg, disp: i32, imm: i32) Error!void {
        try self.emitRex(false, false, false, base.hi(), false);
        if (imm >= -128 and imm <= 127) {
            try self.emitByte(0x83);
            try self.emitMemModRm(7, base, disp);
            try self.emitByte(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emitByte(0x81);
            try self.emitMemModRm(7, base, disp);
            try self.emitI32(imm);
        }
    }

    pub fn testRegReg64(self: *Assembler, a: Reg, b: Reg) Error!void {
        try self.emitRex(true, b.hi(), false, a.hi(), false);
        try self.emitByte(0x85);
        try self.emitByte(modRm(0b11, b.low3(), a.low3()));
    }

    pub fn testRegReg32(self: *Assembler, a: Reg, b: Reg) Error!void {
        try self.emitRex(false, b.hi(), false, a.hi(), false);
        try self.emitByte(0x85);
        try self.emitByte(modRm(0b11, b.low3(), a.low3()));
    }

    pub fn testReg32Imm32(self: *Assembler, dst: Reg, imm: u32) Error!void {
        try self.emitRex(false, false, false, dst.hi(), false);
        try self.emitByte(0xF7);
        try self.emitByte(modRm(0b11, 0, dst.low3()));
        try self.emitU32(imm);
    }

    pub fn shlRegImm8(self: *Assembler, dst: Reg, shift: u6) Error!void {
        try self.emitRex(true, false, false, dst.hi(), false);
        try self.emitByte(0xC1);
        try self.emitByte(modRm(0b11, 4, dst.low3()));
        try self.emitByte(shift);
    }

    pub fn shrRegImm8(self: *Assembler, dst: Reg, shift: u6) Error!void {
        try self.emitRex(true, false, false, dst.hi(), false);
        try self.emitByte(0xC1);
        try self.emitByte(modRm(0b11, 5, dst.low3()));
        try self.emitByte(shift);
    }

    pub fn shrReg32Imm8(self: *Assembler, dst: Reg, shift: u5) Error!void {
        try self.emitRex(false, false, false, dst.hi(), false);
        try self.emitByte(0xC1);
        try self.emitByte(modRm(0b11, 5, dst.low3()));
        try self.emitByte(shift);
    }

    pub fn setcc(self: *Assembler, cc: Cond, dst: Reg) Error!void {
        const needs_spl_rex = dst.low3() >= 4;
        try self.emitRex(false, false, false, dst.hi(), needs_spl_rex);
        try self.emitByte(0x0F);
        try self.emitByte(0x90 + @as(u8, @backingInt(cc)));
        try self.emitByte(modRm(0b11, 0, dst.low3()));
    }

    pub fn movzx8Reg(self: *Assembler, dst: Reg, src: Reg) Error!void {
        const needs_spl_rex = src.low3() >= 4;
        try self.emitRex(false, dst.hi(), false, src.hi(), needs_spl_rex);
        try self.emitByte(0x0F);
        try self.emitByte(0xB6);
        try self.emitByte(modRm(0b11, dst.low3(), src.low3()));
    }

    pub fn cmovcc64(self: *Assembler, cc: Cond, dst: Reg, src: Reg) Error!void {
        try self.emitRex(true, dst.hi(), false, src.hi(), false);
        try self.emitByte(0x0F);
        try self.emitByte(0x40 + @as(u8, @backingInt(cc)));
        try self.emitByte(modRm(0b11, dst.low3(), src.low3()));
    }

    // --------------------------------------------------------- control flow

    pub fn jmp(self: *Assembler, label: Label) Error!void {
        try self.emitByte(0xE9);
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emitI32(0);
        try self.fixups.append(self.gpa, .{
            .kind = .label_rel32,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn jcc(self: *Assembler, cc: Cond, label: Label) Error!void {
        try self.emitByte(0x0F);
        try self.emitByte(0x80 + @as(u8, @backingInt(cc)));
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emitI32(0);
        try self.fixups.append(self.gpa, .{
            .kind = .label_rel32,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn jmpReg(self: *Assembler, r: Reg) Error!void {
        try self.emitRex(false, false, false, r.hi(), false);
        try self.emitByte(0xFF);
        try self.emitByte(modRm(0b11, 4, r.low3()));
    }

    pub fn callReg(self: *Assembler, r: Reg) Error!void {
        try self.emitRex(false, false, false, r.hi(), false);
        try self.emitByte(0xFF);
        try self.emitByte(modRm(0b11, 2, r.low3()));
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "x64_asm: prolog/epilog, u8/u16 indexed loads, btRipData32, labels & leaRipLabel" {
    if (!comptime (build_options.enable_jit and builtin.cpu.arch == .x86_64 and code_memory.is_supported_os)) return;

    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    // 32-byte ASCII/Latin-1 bitmap: set bits 0, 7, 8, 31, 32, 63, 64, 97 ('a'), 127, 255.
    var bitmap: [32]u8 = @splat(0);
    const set_bits = [_]u8{ 0, 7, 8, 31, 32, 63, 64, 'a', 127, 255 };
    for (set_bits) |bit| {
        bitmap[bit >> 3] |= @as(u8, 1) << @as(u3, @truncate(bit & 7));
    }
    const bmp_id = try a.addData(&bitmap, 16);
    // Deduplication check: identical payload returns the same DataId.
    const bmp_id2 = try a.addData(&bitmap, 16);
    try testing.expectEqual(bmp_id, bmp_id2);

    // Function 1: `fn(ptr: [*]const u8, len: usize) callconv(.c) u64`
    // Counts how many bytes in ptr[0..len] have their bit set in `bitmap`.
    const fn_u8_off = a.offset();
    try a.emitProlog(16);
    try a.movRegReg64(.r12, ARG0); // base = r12 (tests SIB base=r12!)
    try a.movRegReg64(.r13, ARG1); // len  = r13 (tests mod=01 base=r13!)
    try a.movImm32(.r14, 0); // idx = 0
    try a.movImm32(.r15, 0); // count = 0

    const loop_u8 = try a.newLabel();
    const skip_u8 = try a.newLabel();
    const done_u8 = try a.newLabel();
    a.bind(loop_u8);
    try a.cmpRegReg64(.r14, .r13);
    try a.jcc(.ae, done_u8);
    try a.movzx8Indexed(.rax, .r12, .r14, 0);
    try a.btRipData32(bmp_id, .rax);
    try a.jcc(.nc, skip_u8);
    try a.addRegImm32(.r15, 1);
    a.bind(skip_u8);
    try a.addRegImm32(.r14, 1);
    try a.jmp(loop_u8);

    a.bind(done_u8);
    try a.movRegReg64(.rax, .r15);
    try a.emitEpilog(16);

    // Function 2: `fn(ptr: [*]const u16, len: usize) callconv(.c) u64`
    // Sums u16 units matching `cmp word [r12 + r14*2], 'Z'` or bit-in-bitmap,
    // and tests `leaRipLabel` + `jmpReg` indirect dispatch!
    try a.alignCode(16);
    const fn_u16_off = a.offset();
    try a.emitProlog(0);
    try a.movRegReg64(.r12, ARG0);
    try a.movRegReg64(.r13, ARG1);
    try a.movImm32(.r14, 0);
    try a.movImm32(.r15, 0);

    const loop_u16 = try a.newLabel();
    const hit_u16 = try a.newLabel();
    const next_u16 = try a.newLabel();
    const done_u16 = try a.newLabel();

    a.bind(loop_u16);
    try a.cmpRegReg64(.r14, .r13);
    try a.jcc(.ae, done_u16);
    try a.cmpMem16IndexedImm(.r12, .r14, 0, 'Z');
    try a.jcc(.e, hit_u16);
    try a.movzx16Indexed(.rax, .r12, .r14, 0);
    try a.cmpReg32Imm32(.rax, 256);
    try a.jcc(.ae, next_u16);
    try a.btRipData32(bmp_id, .rax);
    try a.jcc(.c, hit_u16);
    try a.jmp(next_u16);

    a.bind(hit_u16);
    try a.addRegImm32(.r15, 1);
    try a.leaRipLabel(.rax, next_u16);
    try a.jmpReg(.rax);

    a.bind(next_u16);
    try a.addRegImm32(.r14, 1);
    try a.jmp(loop_u16);

    a.bind(done_u16);
    try a.movRegReg64(.rax, .r15);
    try a.emitEpilog(0);

    const bytes = try a.finalize();
    const mem = try code_memory.allocExecutable(bytes);
    defer code_memory.freeExecutable(mem);

    const f_u8: *const fn ([*]const u8, usize) callconv(.c) u64 = @ptrCast(mem.ptr + fn_u8_off);
    const sample_u8 = [_]u8{ 0, 1, 7, 8, 9, 31, 32, 63, 64, 'a', 'b', 127, 128, 254, 255 };
    try testing.expectEqual(@as(u64, set_bits.len), f_u8(&sample_u8, sample_u8.len));

    const f_u16: *const fn ([*]const u16, usize) callconv(.c) u64 = @ptrCast(mem.ptr + fn_u16_off);
    const sample_u16 = [_]u16{ 0, 'Z', 'a', 0x0161, 0xD83D, 255, 256, 7 };
    // Hits: 0 (bmp), 'Z' (cmpMem16), 'a' (bmp), 255 (bmp), 7 (bmp) => 5.
    try testing.expectEqual(@as(u64, 5), f_u16(&sample_u16, sample_u16.len));
}

test "x64_asm: C-ABI helper callback with stack alignment check" {
    if (!comptime (build_options.enable_jit and builtin.cpu.arch == .x86_64 and code_memory.is_supported_os)) return;

    const Helper = struct {
        fn addFour(a: u64, b: u64, c: u64, d: u64) callconv(.c) u64 {
            return a * 1000 + b * 100 + c * 10 + d;
        }
    };

    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    try a.emitProlog(24);
    // Test stack-local store/load via `[rsp + shadow]` (rsp SIB encoding!).
    const local_off: i32 = if (is_win64) 32 else 0;
    try a.movStore64(.rsp, local_off, ARG0);
    try a.movLoad64(.r12, .rsp, local_off);

    try a.movRegReg64(ARG0, .r12);
    try a.movImm32(ARG1, 2);
    try a.movImm32(ARG2, 3);
    try a.movImm32(ARG3, 4);
    try a.movImm64(.rax, @intFromPtr(&Helper.addFour));
    try a.callReg(.rax);
    try a.emitEpilog(24);

    const bytes = try a.finalize();
    const mem = try code_memory.allocExecutable(bytes);
    defer code_memory.freeExecutable(mem);

    const f: *const fn (u64) callconv(.c) u64 = @ptrCast(mem.ptr);
    try testing.expectEqual(@as(u64, 7234), f(7));
}
