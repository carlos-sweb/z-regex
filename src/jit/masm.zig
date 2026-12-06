//! Portable MacroAssembler (`Masm`) for z-regex Tier 2 JIT across all 3 ISAs:
//! - `.x86_64` (`x64_asm.zig`: System V AMD64 & Win64 ABI)
//! - `.aarch64` (`a64_asm.zig`: AAPCS64 & Apple ARM64 ABI)
//! - `.riscv64` (`rv64_asm.zig`: RV64I / LP64D ABI)
//!
//! Logical register assignments map 1:1 onto the exact x86-64 registers used
//! by the original x86-64 backend so x86-64 codegen has zero overhead, while
//! AArch64 (`x19..x24`, `x0..x6`, internal `x16`/`x17`) and RV64 (`s0..s5`,
//! `a0..a6`, internal `t0`/`t1`/`t2`) emit idiomatic fixed-width code.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const code_memory = @import("code_memory.zig");
const x64 = @import("x64_asm.zig");
const a64 = @import("a64_asm.zig");
const rv64 = @import("rv64_asm.zig");

pub const Backend = enum {
    x86_64,
    aarch64,
    riscv64,
};

pub const host_backend: Backend = switch (builtin.cpu.arch) {
    .aarch64 => .aarch64,
    .riscv64 => .riscv64,
    else => .x86_64,
};

pub const Masm = MasmFor(host_backend);

/// Logical GPRs exposed to the Tier 2 JIT compiler (6 callee-saved + 7 scratch).
pub const Reg = enum(u4) {
    r_ctx, // pinned *JitCtx (callee-saved)
    r_in, // pinned input_ptr (callee-saved)
    r_pos, // pinned pos (callee-saved)
    r_steps, // pinned steps_left (callee-saved)
    r_len, // pinned input_len (callee-saved)
    r_save, // callee-saved temp (survives C-ABI calls)
    t0, // scratch 0 (also C-ABI return register)
    t1, // scratch 1
    t2, // scratch 2
    t3, // scratch 3
    t4, // scratch 4
    t5, // scratch 5
    t6, // scratch 6
};

/// Portable integer branch conditions (equality + unsigned comparisons).
pub const Cond = enum {
    eq,
    ne,
    u_lt,
    u_le,
    u_gt,
    u_ge,
};

/// Struct stride multipliers for `JitCap` (16 B), `JitTrail` (24 B), `JitChoice` (48 B).
pub const Stride = enum { x16, x24, x48 };

/// C-ABI helper call argument.
pub const CArg = union(enum) {
    reg: Reg,
    imm32: u32,
    imm64: u64,
};

pub const Error = std.mem.Allocator.Error || error{
    CodeTooLarge,
    UnboundLabel,
    DisplacementOverflow,
};

pub fn MasmFor(comptime backend: Backend) type {
    const Asm = switch (backend) {
        .x86_64 => x64.Assembler,
        .aarch64 => a64.Assembler,
        .riscv64 => rv64.Assembler,
    };

    return struct {
        a: Asm,

        pub const Label = switch (backend) {
            .x86_64 => x64.Label,
            .aarch64 => a64.Label,
            .riscv64 => rv64.Label,
        };
        pub const DataId = switch (backend) {
            .x86_64 => x64.DataId,
            .aarch64 => a64.DataId,
            .riscv64 => rv64.DataId,
        };

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .a = Asm.init(gpa) };
        }

        pub fn deinit(self: *Self) void {
            self.a.deinit();
        }

        pub fn setMaxCodeBytes(self: *Self, n: usize) void {
            self.a.max_code_bytes = n;
        }

        pub fn reserve(self: *Self, code_cap: usize, label_cap: usize, fixup_cap: usize) std.mem.Allocator.Error!void {
            try self.a.reserve(code_cap, label_cap, fixup_cap);
        }

        pub fn offset(self: *const Self) u32 {
            return self.a.offset();
        }

        pub fn newLabel(self: *Self) Error!Label {
            return self.a.newLabel();
        }

        pub fn bind(self: *Self, label: Label) void {
            self.a.bind(label);
        }

        pub fn addData(self: *Self, bytes: []const u8, alignment: u8) Error!DataId {
            return self.a.addData(bytes, alignment);
        }

        pub fn alignCode(self: *Self, alignment: u8) Error!void {
            try self.a.alignCode(alignment);
        }

        pub fn finalize(self: *Self) Error![]const u8 {
            return self.a.finalize();
        }

        // ------------------------------------------------- register mappings

        inline fn xReg(r: Reg) x64.Reg {
            return switch (r) {
                .r_ctx => .rbp,
                .r_in => .r12,
                .r_pos => .r13,
                .r_steps => .r14,
                .r_len => .r15,
                .r_save => .rbx,
                .t0 => .rax,
                .t1 => .rcx,
                .t2 => .rdx,
                .t3 => .r8,
                .t4 => .r9,
                .t5 => .r10,
                .t6 => .r11,
            };
        }

        inline fn aReg(r: Reg) a64.Reg {
            return switch (r) {
                .r_ctx => .x19,
                .r_in => .x20,
                .r_pos => .x21,
                .r_steps => .x22,
                .r_len => .x23,
                .r_save => .x24,
                .t0 => .x0,
                .t1 => .x1,
                .t2 => .x2,
                .t3 => .x3,
                .t4 => .x4,
                .t5 => .x5,
                .t6 => .x6,
            };
        }

        inline fn rReg(r: Reg) rv64.Reg {
            return switch (r) {
                .r_ctx => .s0,
                .r_in => .s1,
                .r_pos => .s2,
                .r_steps => .s3,
                .r_len => .s4,
                .r_save => .s5,
                .t0 => .a0,
                .t1 => .a1,
                .t2 => .a2,
                .t3 => .a3,
                .t4 => .a4,
                .t5 => .a5,
                .t6 => .a6,
            };
        }

        inline fn xCond(c: Cond) x64.Cond {
            return switch (c) {
                .eq => .e,
                .ne => .ne,
                .u_lt => .b,
                .u_le => .be,
                .u_gt => .a,
                .u_ge => .ae,
            };
        }

        inline fn aCond(c: Cond) a64.Cond {
            return switch (c) {
                .eq => .eq,
                .ne => .ne,
                .u_lt => .cc,
                .u_le => .ls,
                .u_gt => .hi,
                .u_ge => .cs,
            };
        }

        // ------------------------------------------------- prolog / epilog

        pub fn emitProlog(self: *Self) Error!void {
            switch (backend) {
                .x86_64 => try self.a.emitProlog(0),
                .aarch64 => try self.a.emitProlog(),
                .riscv64 => try self.a.emitProlog(),
            }
        }

        pub fn emitEpilog(self: *Self) Error!void {
            switch (backend) {
                .x86_64 => try self.a.emitEpilog(0),
                .aarch64 => try self.a.emitEpilog(),
                .riscv64 => try self.a.emitEpilog(),
            }
        }

        /// Copy incoming C-ABI argument 0 into `dst`.
        pub fn movFromArg0(self: *Self, dst: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movRegReg64(xReg(dst), x64.ARG0),
                .aarch64 => try self.a.movReg64(aReg(dst), .x0),
                .riscv64 => try self.a.mv(rReg(dst), .a0),
            }
        }

        // ------------------------------------------------- moves & immediates

        pub fn mov64(self: *Self, dst: Reg, src: Reg) Error!void {
            if (dst == src) return;
            switch (backend) {
                .x86_64 => try self.a.movRegReg64(xReg(dst), xReg(src)),
                .aarch64 => try self.a.movReg64(aReg(dst), aReg(src)),
                .riscv64 => try self.a.mv(rReg(dst), rReg(src)),
            }
        }

        pub fn mov32(self: *Self, dst: Reg, src: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movRegReg32(xReg(dst), xReg(src)),
                .aarch64 => try self.a.movReg32(aReg(dst), aReg(src)),
                .riscv64 => try self.a.mv(rReg(dst), rReg(src)),
            }
        }

        pub fn movImm32(self: *Self, dst: Reg, imm: u32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movImm32(xReg(dst), imm),
                .aarch64 => try self.a.movImm32(aReg(dst), imm),
                .riscv64 => try self.a.movImm32(rReg(dst), imm),
            }
        }

        pub fn movImm64(self: *Self, dst: Reg, imm: u64) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movImm64(xReg(dst), imm),
                .aarch64 => try self.a.movImm64(aReg(dst), imm),
                .riscv64 => try self.a.movImm64(rReg(dst), imm),
            }
        }

        // ------------------------------------------------- loads & stores

        pub fn load64(self: *Self, dst: Reg, base: Reg, disp: i32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movLoad64(xReg(dst), xReg(base), disp),
                .aarch64 => try self.a.ldr64(aReg(dst), aReg(base), disp),
                .riscv64 => try self.a.ld(rReg(dst), rReg(base), disp),
            }
        }

        pub fn store64(self: *Self, base: Reg, disp: i32, src: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movStore64(xReg(base), disp, xReg(src)),
                .aarch64 => try self.a.str64(aReg(base), disp, aReg(src)),
                .riscv64 => try self.a.sd(rReg(base), disp, rReg(src)),
            }
        }

        /// Zero-extending 32-bit load into 64-bit `dst`.
        pub fn load32(self: *Self, dst: Reg, base: Reg, disp: i32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movLoad32(xReg(dst), xReg(base), disp),
                .aarch64 => try self.a.ldr32(aReg(dst), aReg(base), disp),
                .riscv64 => try self.a.lwu(rReg(dst), rReg(base), disp),
            }
        }

        pub fn store32(self: *Self, base: Reg, disp: i32, src: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movStore32(xReg(base), disp, xReg(src)),
                .aarch64 => try self.a.str32(aReg(base), disp, aReg(src)),
                .riscv64 => try self.a.sw(rReg(base), disp, rReg(src)),
            }
        }

        /// Zero-extending 8-bit load into 64-bit `dst`.
        pub fn load8(self: *Self, dst: Reg, base: Reg, disp: i32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movLoad8(xReg(dst), xReg(base), disp),
                .aarch64 => try self.a.ldrb(aReg(dst), aReg(base), disp),
                .riscv64 => try self.a.lbu(rReg(dst), rReg(base), disp),
            }
        }

        pub fn store8(self: *Self, base: Reg, disp: i32, src: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movStore8(xReg(base), disp, xReg(src)),
                .aarch64 => try self.a.strb(aReg(base), disp, aReg(src)),
                .riscv64 => try self.a.sb(rReg(base), disp, rReg(src)),
            }
        }

        pub fn storeImm8(self: *Self, base: Reg, disp: i32, imm: u8) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.movImm32(.rax, imm);
                    try self.a.movStore8(xReg(base), disp, .rax);
                },
                .aarch64 => {
                    if (imm == 0) {
                        try self.a.strb(aReg(base), disp, .xzr);
                    } else {
                        try self.a.movImm32(.ip1, imm);
                        try self.a.strb(aReg(base), disp, .ip1);
                    }
                },
                .riscv64 => {
                    if (imm == 0) {
                        try self.a.sb(rReg(base), disp, .zero);
                    } else {
                        try self.a.addi(.t1, .zero, @intCast(imm));
                        try self.a.sb(rReg(base), disp, .t1);
                    }
                },
            }
        }

        pub fn storeImm32(self: *Self, base: Reg, disp: i32, imm: u32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movStoreImm32(xReg(base), disp, imm),
                .aarch64 => {
                    if (imm == 0) {
                        try self.a.str32(aReg(base), disp, .xzr);
                    } else {
                        try self.a.movImm32(.ip1, imm);
                        try self.a.str32(aReg(base), disp, .ip1);
                    }
                },
                .riscv64 => {
                    if (imm == 0) {
                        try self.a.sw(rReg(base), disp, .zero);
                    } else {
                        try self.a.movImm32(.t1, imm);
                        try self.a.sw(rReg(base), disp, .t1);
                    }
                },
            }
        }

        /// Store sign-extended `i32` immediate into 64-bit memory slot.
        pub fn storeImm64(self: *Self, base: Reg, disp: i32, imm: i32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movStoreImm64(xReg(base), disp, imm),
                .aarch64 => {
                    if (imm == 0) {
                        try self.a.str64(aReg(base), disp, .xzr);
                    } else {
                        try self.a.movImm64(.ip1, @bitCast(@as(i64, imm)));
                        try self.a.str64(aReg(base), disp, .ip1);
                    }
                },
                .riscv64 => {
                    if (imm == 0) {
                        try self.a.sd(rReg(base), disp, .zero);
                    } else {
                        try self.a.liSigned32(.t1, imm);
                        try self.a.sd(rReg(base), disp, .t1);
                    }
                },
            }
        }

        /// Zero-extending load of `Unit` (`u8` or `u16`) at `base[index] + byte_disp`.
        pub fn loadUnit(self: *Self, comptime Unit: type, dst: Reg, base: Reg, index: Reg, byte_disp: i32) Error!void {
            switch (backend) {
                .x86_64 => {
                    if (Unit == u8) {
                        try self.a.movzx8Indexed(xReg(dst), xReg(base), xReg(index), byte_disp);
                    } else {
                        try self.a.movzx16Indexed(xReg(dst), xReg(base), xReg(index), byte_disp);
                    }
                },
                .aarch64 => {
                    if (byte_disp == 0) {
                        if (Unit == u8) {
                            try self.a.ldrbReg(aReg(dst), aReg(base), aReg(index));
                        } else {
                            try self.a.ldrhRegScaled(aReg(dst), aReg(base), aReg(index));
                        }
                    } else {
                        const shift: u6 = if (Unit == u8) 0 else 1;
                        try self.a.addReg64Shifted(.ip1, aReg(base), aReg(index), shift);
                        if (Unit == u8) {
                            try self.a.ldrb(aReg(dst), .ip1, byte_disp);
                        } else {
                            try self.a.ldrh(aReg(dst), .ip1, byte_disp);
                        }
                    }
                },
                .riscv64 => {
                    if (Unit == u8) {
                        try self.a.add(.t1, rReg(base), rReg(index));
                        try self.a.lbu(rReg(dst), .t1, byte_disp);
                    } else {
                        try self.a.slli(.t1, rReg(index), 1);
                        try self.a.add(.t1, rReg(base), .t1);
                        try self.a.lhu(rReg(dst), .t1, byte_disp);
                    }
                },
            }
        }

        /// Compare `base[index] + byte_disp` against immediate `imm` and branch.
        /// Preserves all logical registers (`t0..t6`, `r_*`) on every backend.
        pub fn branchCmpUnitImm(self: *Self, comptime Unit: type, base: Reg, index: Reg, byte_disp: i32, imm: u16, jump_if_eq: bool, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    if (Unit == u8) {
                        try self.a.cmpMem8IndexedImm(xReg(base), xReg(index), byte_disp, @intCast(imm));
                    } else {
                        try self.a.cmpMem16IndexedImm(xReg(base), xReg(index), byte_disp, imm);
                    }
                    try self.a.jcc(if (jump_if_eq) .e else .ne, label);
                },
                .aarch64 => {
                    if (byte_disp == 0) {
                        if (Unit == u8) {
                            try self.a.ldrbReg(.ip1, aReg(base), aReg(index));
                        } else {
                            try self.a.ldrhRegScaled(.ip1, aReg(base), aReg(index));
                        }
                    } else {
                        const shift: u6 = if (Unit == u8) 0 else 1;
                        try self.a.addReg64Shifted(.ip1, aReg(base), aReg(index), shift);
                        if (Unit == u8) {
                            try self.a.ldrb(.ip1, .ip1, byte_disp);
                        } else {
                            try self.a.ldrh(.ip1, .ip1, byte_disp);
                        }
                    }
                    if (imm <= 4095) {
                        try self.a.cmpImm32(.ip1, @intCast(imm));
                    } else {
                        try self.a.movImm32(.ip0, imm);
                        try self.a.cmpReg32(.ip1, .ip0);
                    }
                    try self.a.bCond(if (jump_if_eq) .eq else .ne, label);
                },
                .riscv64 => {
                    if (Unit == u8) {
                        try self.a.add(.t1, rReg(base), rReg(index));
                        try self.a.lbu(.t1, .t1, byte_disp);
                    } else {
                        try self.a.slli(.t1, rReg(index), 1);
                        try self.a.add(.t1, rReg(base), .t1);
                        try self.a.lhu(.t1, .t1, byte_disp);
                    }
                    const cc: Cond = if (jump_if_eq) .eq else .ne;
                    if (imm == 0) {
                        try self.rvBranchRegs(cc, .t1, .zero, label);
                    } else {
                        try self.a.movImm32(.t0, imm);
                        try self.rvBranchRegs(cc, .t1, .t0, label);
                    }
                },
            }
        }

        /// Load 64-bit word at `base + byte_off + disp`.
        pub fn load64AtOff(self: *Self, dst: Reg, base: Reg, byte_off: Reg, disp: i32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movLoad64Indexed(xReg(dst), xReg(base), xReg(byte_off), .x1, disp),
                .aarch64 => {
                    try self.a.addReg64(.ip1, aReg(base), aReg(byte_off));
                    try self.a.ldr64(aReg(dst), .ip1, disp);
                },
                .riscv64 => {
                    try self.a.add(.t1, rReg(base), rReg(byte_off));
                    try self.a.ld(rReg(dst), .t1, disp);
                },
            }
        }

        /// Store 64-bit word at `base + byte_off + disp`.
        pub fn store64AtOff(self: *Self, base: Reg, byte_off: Reg, disp: i32, src: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movStore64Indexed(xReg(base), xReg(byte_off), .x1, disp, xReg(src)),
                .aarch64 => {
                    try self.a.addReg64(.ip1, aReg(base), aReg(byte_off));
                    try self.a.str64(.ip1, disp, aReg(src));
                },
                .riscv64 => {
                    try self.a.add(.t1, rReg(base), rReg(byte_off));
                    try self.a.sd(.t1, disp, rReg(src));
                },
            }
        }

        /// Zero-extending 32-bit load at `base + byte_off + disp`.
        pub fn load32AtOff(self: *Self, dst: Reg, base: Reg, byte_off: Reg, disp: i32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.movLoad32Indexed(xReg(dst), xReg(base), xReg(byte_off), .x1, disp),
                .aarch64 => {
                    try self.a.addReg64(.ip1, aReg(base), aReg(byte_off));
                    try self.a.ldr32(aReg(dst), .ip1, disp);
                },
                .riscv64 => {
                    try self.a.add(.t1, rReg(base), rReg(byte_off));
                    try self.a.lwu(rReg(dst), .t1, disp);
                },
            }
        }

        // ------------------------------------------------- ALU & addressing

        pub fn add64(self: *Self, dst: Reg, src: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.addRegReg64(xReg(dst), xReg(src)),
                .aarch64 => try self.a.addReg64(aReg(dst), aReg(dst), aReg(src)),
                .riscv64 => try self.a.add(rReg(dst), rReg(dst), rReg(src)),
            }
        }

        pub fn sub64(self: *Self, dst: Reg, src: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.subRegReg64(xReg(dst), xReg(src)),
                .aarch64 => try self.a.subReg64(aReg(dst), aReg(dst), aReg(src)),
                .riscv64 => try self.a.sub(rReg(dst), rReg(dst), rReg(src)),
            }
        }

        pub fn addImm64(self: *Self, dst: Reg, imm: i32) Error!void {
            if (imm == 0) return;
            switch (backend) {
                .x86_64 => try self.a.addRegImm32(xReg(dst), imm),
                .aarch64 => {
                    if (imm > 0 and imm <= 4095) {
                        try self.a.addImm64(aReg(dst), aReg(dst), @intCast(imm));
                    } else if (imm < 0 and imm >= -4095) {
                        try self.a.subImm64(aReg(dst), aReg(dst), @intCast(-imm));
                    } else {
                        try self.a.movImm64(.ip0, @bitCast(@as(i64, imm)));
                        try self.a.addReg64(aReg(dst), aReg(dst), .ip0);
                    }
                },
                .riscv64 => {
                    if (imm >= -2048 and imm <= 2047) {
                        try self.a.addi(rReg(dst), rReg(dst), @intCast(imm));
                    } else {
                        try self.a.liSigned32(.t0, imm);
                        try self.a.add(rReg(dst), rReg(dst), .t0);
                    }
                },
            }
        }

        pub fn subImm64(self: *Self, dst: Reg, imm: i32) Error!void {
            try self.addImm64(dst, -imm);
        }

        /// Subtract positive small `imm` from unsigned 32-bit value in `dst`
        /// (wrapping 32-bit or 64-bit so unsigned `> hi - lo` check works identically!).
        pub fn sub32Imm(self: *Self, dst: Reg, imm: u32) Error!void {
            if (imm == 0) return;
            switch (backend) {
                .x86_64 => try self.a.subReg32Imm32(xReg(dst), @intCast(imm)),
                .aarch64 => {
                    if (imm <= 4095) {
                        try self.a.subImm32(aReg(dst), aReg(dst), @intCast(imm));
                    } else {
                        try self.a.movImm32(.ip0, imm);
                        // 64-bit sub preserves unsigned > check too.
                        try self.a.subReg64(aReg(dst), aReg(dst), .ip0);
                    }
                },
                .riscv64 => {
                    if (imm <= 2048) {
                        try self.a.addi(rReg(dst), rReg(dst), @intCast(-@as(i32, @intCast(imm))));
                    } else {
                        try self.a.movImm32(.t0, imm);
                        try self.a.sub(rReg(dst), rReg(dst), .t0);
                    }
                },
            }
        }

        pub fn leaOff(self: *Self, dst: Reg, base: Reg, disp: i32) Error!void {
            switch (backend) {
                .x86_64 => try self.a.lea64(xReg(dst), xReg(base), disp),
                .aarch64 => {
                    if (disp == 0) {
                        try self.a.movReg64(aReg(dst), aReg(base));
                    } else if (disp > 0 and disp <= 4095) {
                        try self.a.addImm64(aReg(dst), aReg(base), @intCast(disp));
                    } else if (disp < 0 and disp >= -4095) {
                        try self.a.subImm64(aReg(dst), aReg(base), @intCast(-disp));
                    } else {
                        try self.a.movImm64(.ip0, @bitCast(@as(i64, disp)));
                        try self.a.addReg64(aReg(dst), aReg(base), .ip0);
                    }
                },
                .riscv64 => {
                    if (disp >= -2048 and disp <= 2047) {
                        try self.a.addi(rReg(dst), rReg(base), @intCast(disp));
                    } else {
                        try self.a.liSigned32(.t0, disp);
                        try self.a.add(rReg(dst), rReg(base), .t0);
                    }
                },
            }
        }

        pub fn leaAdd(self: *Self, dst: Reg, a: Reg, b: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.leaIndexed64(xReg(dst), xReg(a), xReg(b), .x1, 0),
                .aarch64 => try self.a.addReg64(aReg(dst), aReg(a), aReg(b)),
                .riscv64 => try self.a.add(rReg(dst), rReg(a), rReg(b)),
            }
        }

        /// `dst = idx * stride` (byte offset for `JitCap` 16, `JitTrail` 24, `JitChoice` 48).
        pub fn mulStride(self: *Self, dst: Reg, idx: Reg, stride: Stride) Error!void {
            switch (backend) {
                .x86_64 => switch (stride) {
                    .x16 => {
                        try self.a.movRegReg64(xReg(dst), xReg(idx));
                        try self.a.shlRegImm8(xReg(dst), 4);
                    },
                    .x24 => {
                        try self.a.leaIndexed64(xReg(dst), xReg(idx), xReg(idx), .x2, 0);
                        try self.a.shlRegImm8(xReg(dst), 3);
                    },
                    .x48 => {
                        try self.a.leaIndexed64(xReg(dst), xReg(idx), xReg(idx), .x2, 0);
                        try self.a.shlRegImm8(xReg(dst), 4);
                    },
                },
                .aarch64 => switch (stride) {
                    .x16 => try self.a.lslImm64(aReg(dst), aReg(idx), 4),
                    .x24 => {
                        try self.a.addReg64Shifted(.ip0, aReg(idx), aReg(idx), 1);
                        try self.a.lslImm64(aReg(dst), .ip0, 3);
                    },
                    .x48 => {
                        try self.a.addReg64Shifted(.ip0, aReg(idx), aReg(idx), 1);
                        try self.a.lslImm64(aReg(dst), .ip0, 4);
                    },
                },
                .riscv64 => switch (stride) {
                    .x16 => try self.a.slli(rReg(dst), rReg(idx), 4),
                    .x24 => {
                        try self.a.slli(.t0, rReg(idx), 1);
                        try self.a.add(.t0, .t0, rReg(idx));
                        try self.a.slli(rReg(dst), .t0, 3);
                    },
                    .x48 => {
                        try self.a.slli(.t0, rReg(idx), 1);
                        try self.a.add(.t0, .t0, rReg(idx));
                        try self.a.slli(rReg(dst), .t0, 4);
                    },
                },
            }
        }

        /// `dst = base + idx * stride`. Note `dst` must not alias `base` on x86-64
        /// unless `base` is loaded directly (we support `dst == base` cleanly too!).
        pub fn mulStrideAdd(self: *Self, dst: Reg, base: Reg, idx: Reg, stride: Stride) Error!void {
            switch (backend) {
                .x86_64 => {
                    // Use `t2`? No — don't clobber caller regs! Compute offset in `dst` if `dst != base`.
                    std.debug.assert(dst != base and dst != idx);
                    try self.mulStride(dst, idx, stride);
                    try self.a.addRegReg64(xReg(dst), xReg(base));
                },
                .aarch64 => switch (stride) {
                    .x16 => try self.a.addReg64Shifted(aReg(dst), aReg(base), aReg(idx), 4),
                    .x24 => {
                        try self.a.addReg64Shifted(.ip0, aReg(idx), aReg(idx), 1);
                        try self.a.addReg64Shifted(aReg(dst), aReg(base), .ip0, 3);
                    },
                    .x48 => {
                        try self.a.addReg64Shifted(.ip0, aReg(idx), aReg(idx), 1);
                        try self.a.addReg64Shifted(aReg(dst), aReg(base), .ip0, 4);
                    },
                },
                .riscv64 => {
                    switch (stride) {
                        .x16 => try self.a.slli(.t0, rReg(idx), 4),
                        .x24 => {
                            try self.a.slli(.t0, rReg(idx), 1);
                            try self.a.add(.t0, .t0, rReg(idx));
                            try self.a.slli(.t0, .t0, 3);
                        },
                        .x48 => {
                            try self.a.slli(.t0, rReg(idx), 1);
                            try self.a.add(.t0, .t0, rReg(idx));
                            try self.a.slli(.t0, .t0, 4);
                        },
                    }
                    try self.a.add(rReg(dst), rReg(base), .t0);
                },
            }
        }

        // ------------------------------------------------- control flow & branches

        pub fn jmp(self: *Self, label: Label) Error!void {
            switch (backend) {
                .x86_64 => try self.a.jmp(label),
                .aarch64 => try self.a.b(label),
                .riscv64 => try self.a.j(label),
            }
        }

        pub fn jmpReg(self: *Self, r: Reg) Error!void {
            switch (backend) {
                .x86_64 => try self.a.jmpReg(xReg(r)),
                .aarch64 => try self.a.br(aReg(r)),
                .riscv64 => try self.a.jr(rReg(r)),
            }
        }

        pub fn leaLabel(self: *Self, dst: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => try self.a.leaRipLabel(xReg(dst), label),
                .aarch64 => try self.a.adrLabel(aReg(dst), label),
                .riscv64 => try self.a.leaLabel(rReg(dst), label),
            }
        }

        fn rvBranchRegs(self: *Self, cc: Cond, rs1: rv64.Reg, rs2: rv64.Reg, label: Label) Error!void {
            switch (cc) {
                .eq => try self.a.bCondWide(.eq, rs1, rs2, label),
                .ne => try self.a.bCondWide(.ne, rs1, rs2, label),
                .u_lt => try self.a.bCondWide(.ltu, rs1, rs2, label),
                .u_ge => try self.a.bCondWide(.geu, rs1, rs2, label),
                .u_gt => try self.a.bCondWide(.ltu, rs2, rs1, label), // a > b <=> b < a
                .u_le => try self.a.bCondWide(.geu, rs2, rs1, label), // a <= b <=> b >= a
            }
        }

        pub fn branchCmp64(self: *Self, cc: Cond, a: Reg, b: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.cmpRegReg64(xReg(a), xReg(b));
                    try self.a.jcc(xCond(cc), label);
                },
                .aarch64 => {
                    try self.a.cmpReg64(aReg(a), aReg(b));
                    try self.a.bCond(aCond(cc), label);
                },
                .riscv64 => try self.rvBranchRegs(cc, rReg(a), rReg(b), label),
            }
        }

        pub fn branchCmp32(self: *Self, cc: Cond, a: Reg, b: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.cmpRegReg32(xReg(a), xReg(b));
                    try self.a.jcc(xCond(cc), label);
                },
                .aarch64 => {
                    try self.a.cmpReg32(aReg(a), aReg(b));
                    try self.a.bCond(aCond(cc), label);
                },
                .riscv64 => try self.rvBranchRegs(cc, rReg(a), rReg(b), label),
            }
        }

        pub fn branchCmpImm64(self: *Self, cc: Cond, a: Reg, imm: i32, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.cmpRegImm32(xReg(a), imm);
                    try self.a.jcc(xCond(cc), label);
                },
                .aarch64 => {
                    if (imm >= 0 and imm <= 4095) {
                        try self.a.cmpImm64(aReg(a), @intCast(imm));
                    } else if (imm < 0 and imm >= -4095 and (cc == .eq or cc == .ne)) {
                        try self.a.cmnImm64(aReg(a), @intCast(-imm));
                    } else {
                        try self.a.movImm64(.ip0, @bitCast(@as(i64, imm)));
                        try self.a.cmpReg64(aReg(a), .ip0);
                    }
                    try self.a.bCond(aCond(cc), label);
                },
                .riscv64 => {
                    if (imm == 0) {
                        try self.rvBranchRegs(cc, rReg(a), .zero, label);
                    } else {
                        try self.a.liSigned32(.t0, imm);
                        try self.rvBranchRegs(cc, rReg(a), .t0, label);
                    }
                },
            }
        }

        pub fn branchCmpImm32(self: *Self, cc: Cond, a: Reg, imm: u32, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.cmpReg32Imm32(xReg(a), @bitCast(imm));
                    try self.a.jcc(xCond(cc), label);
                },
                .aarch64 => {
                    if (imm <= 4095) {
                        try self.a.cmpImm32(aReg(a), @intCast(imm));
                    } else {
                        try self.a.movImm32(.ip0, imm);
                        try self.a.cmpReg32(aReg(a), .ip0);
                    }
                    try self.a.bCond(aCond(cc), label);
                },
                .riscv64 => {
                    if (imm == 0) {
                        try self.rvBranchRegs(cc, rReg(a), .zero, label);
                    } else {
                        try self.a.movImm32(.t0, imm);
                        try self.rvBranchRegs(cc, rReg(a), .t0, label);
                    }
                },
            }
        }

        pub fn branchCmpMem32Imm(self: *Self, cc: Cond, base: Reg, disp: i32, imm: u32, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.cmpMem32Imm32(xReg(base), disp, @bitCast(imm));
                    try self.a.jcc(xCond(cc), label);
                },
                .aarch64 => {
                    try self.a.ldr32(.ip1, aReg(base), disp);
                    if (imm == 0 and (cc == .eq or cc == .ne)) {
                        if (cc == .eq) try self.a.cbz32(.ip1, label) else try self.a.cbnz32(.ip1, label);
                        return;
                    }
                    if (imm <= 4095) {
                        try self.a.cmpImm32(.ip1, @intCast(imm));
                    } else {
                        try self.a.movImm32(.ip0, imm);
                        try self.a.cmpReg32(.ip1, .ip0);
                    }
                    try self.a.bCond(aCond(cc), label);
                },
                .riscv64 => {
                    try self.a.lwu(.t1, rReg(base), disp);
                    if (imm == 0) {
                        try self.rvBranchRegs(cc, .t1, .zero, label);
                    } else {
                        try self.a.movImm32(.t0, imm);
                        try self.rvBranchRegs(cc, .t1, .t0, label);
                    }
                },
            }
        }

        pub fn branchTestZero64(self: *Self, r: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.testRegReg64(xReg(r), xReg(r));
                    try self.a.jcc(.z, label);
                },
                .aarch64 => try self.a.cbz64(aReg(r), label),
                .riscv64 => try self.a.bCondWide(.eq, rReg(r), .zero, label),
            }
        }

        pub fn branchTestNonZero64(self: *Self, r: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.testRegReg64(xReg(r), xReg(r));
                    try self.a.jcc(.nz, label);
                },
                .aarch64 => try self.a.cbnz64(aReg(r), label),
                .riscv64 => try self.a.bCondWide(.ne, rReg(r), .zero, label),
            }
        }

        pub fn branchTestZero32(self: *Self, r: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.testRegReg32(xReg(r), xReg(r));
                    try self.a.jcc(.z, label);
                },
                .aarch64 => try self.a.cbz32(aReg(r), label),
                .riscv64 => try self.a.bCondWide(.eq, rReg(r), .zero, label),
            }
        }

        pub fn branchTestNonZero32(self: *Self, r: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.testRegReg32(xReg(r), xReg(r));
                    try self.a.jcc(.nz, label);
                },
                .aarch64 => try self.a.cbnz32(aReg(r), label),
                .riscv64 => try self.a.bCondWide(.ne, rReg(r), .zero, label),
            }
        }

        /// Branch if `(r & mask) != 0` (when `jump_if_nonzero`) or `== 0`.
        pub fn branchTestBits32(self: *Self, r: Reg, mask: u32, jump_if_nonzero: bool, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.testReg32Imm32(xReg(r), mask);
                    try self.a.jcc(if (jump_if_nonzero) .nz else .z, label);
                },
                .aarch64 => {
                    try self.a.movImm32(.ip0, mask);
                    try self.a.tstReg32(aReg(r), .ip0);
                    try self.a.bCond(if (jump_if_nonzero) .ne else .eq, label);
                },
                .riscv64 => {
                    if (mask <= 2047) {
                        try self.a.andi(.t0, rReg(r), @intCast(mask));
                    } else {
                        try self.a.movImm32(.t0, mask);
                        try self.a.andReg(.t0, rReg(r), .t0);
                    }
                    try self.a.bCondWide(if (jump_if_nonzero) .ne else .eq, .t0, .zero, label);
                },
            }
        }

        /// Decrement step budget `r_steps -= 1` and jump to `label` if it hits 0.
        pub fn branchSubStepZero(self: *Self, r_steps: Reg, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.subRegImm32(xReg(r_steps), 1);
                    try self.a.jcc(.z, label);
                },
                .aarch64 => {
                    try self.a.subsImm64(aReg(r_steps), aReg(r_steps), 1);
                    try self.a.bCond(.eq, label);
                },
                .riscv64 => {
                    try self.a.addi(rReg(r_steps), rReg(r_steps), -1);
                    try self.a.bCondWide(.eq, rReg(r_steps), .zero, label);
                },
            }
        }

        /// Test bit `bit_reg` (`0..127`) in 32-byte rodata bitmap `data_id`.
        pub fn branchBitTestData(self: *Self, data_id: DataId, bit_reg: Reg, jump_if_set: bool, label: Label) Error!void {
            switch (backend) {
                .x86_64 => {
                    try self.a.btRipData32(data_id, xReg(bit_reg));
                    try self.a.jcc(if (jump_if_set) .c else .nc, label);
                },
                .aarch64 => {
                    // ip0 = &bitmap[0]; ip1 = bit_reg >> 3; ip0 = bitmap[ip1]
                    try self.a.adrData(.ip0, data_id);
                    try self.a.lsrImm32(.ip1, aReg(bit_reg), 3);
                    try self.a.ldrbReg(.ip0, .ip0, .ip1);
                    // ip1 = bit_reg & 7; ip0 = (ip0 >> ip1) & 1
                    try self.a.andSeven32(.ip1, aReg(bit_reg));
                    try self.a.lsrReg32(.ip0, .ip0, .ip1);
                    try self.a.andOne32(.ip0, .ip0);
                    if (jump_if_set) {
                        try self.a.cbnz32(.ip0, label);
                    } else {
                        try self.a.cbz32(.ip0, label);
                    }
                },
                .riscv64 => {
                    try self.a.leaData(.t0, data_id);
                    try self.a.srli(.t1, rReg(bit_reg), 3);
                    try self.a.add(.t1, .t0, .t1);
                    try self.a.lbu(.t0, .t1, 0);
                    try self.a.andi(.t1, rReg(bit_reg), 7);
                    try self.a.srl(.t0, .t0, .t1);
                    try self.a.andi(.t0, .t0, 1);
                    try self.a.bCondWide(if (jump_if_set) .ne else .eq, .t0, .zero, label);
                },
            }
        }

        /// Set `dst = (bitmap[bit_reg] ? 1 : 0)` (caller guarantees `bit_reg < 128`).
        /// Note: `dst` must not alias `bit_reg`.
        pub fn bitTestDataToBool(self: *Self, data_id: DataId, bit_reg: Reg, dst: Reg) Error!void {
            std.debug.assert(dst != bit_reg);
            switch (backend) {
                .x86_64 => {
                    try self.a.xorRegReg32(xReg(dst), xReg(dst));
                    try self.a.btRipData32(data_id, xReg(bit_reg));
                    try self.a.setcc(.c, xReg(dst));
                },
                .aarch64 => {
                    try self.a.adrData(.ip0, data_id);
                    try self.a.lsrImm32(.ip1, aReg(bit_reg), 3);
                    try self.a.ldrbReg(.ip0, .ip0, .ip1);
                    try self.a.andSeven32(.ip1, aReg(bit_reg));
                    try self.a.lsrReg32(.ip0, .ip0, .ip1);
                    try self.a.andOne32(aReg(dst), .ip0);
                },
                .riscv64 => {
                    try self.a.leaData(.t0, data_id);
                    try self.a.srli(.t1, rReg(bit_reg), 3);
                    try self.a.add(.t1, .t0, .t1);
                    try self.a.lbu(.t0, .t1, 0);
                    try self.a.andi(.t1, rReg(bit_reg), 7);
                    try self.a.srl(.t0, .t0, .t1);
                    try self.a.andi(rReg(dst), .t0, 1);
                },
            }
        }

        // ------------------------------------------------- C-ABI calls (0..4 args)

        /// Call C-ABI helper at `fn_addr` with up to 4 arguments; result lands in `t0`.
        /// Safely orders register moves so source registers in caller-saved slots
        /// (e.g. `t2` passed as `ARG1`) are never overwritten before being read.
        pub fn callC(self: *Self, fn_addr: u64, args: []const CArg) Error!void {
            std.debug.assert(args.len <= 4);
            switch (backend) {
                .x86_64 => {
                    const arg_regs = [_]x64.Reg{ x64.ARG0, x64.ARG1, x64.ARG2, x64.ARG3 };
                    // Stage 1: emit register-to-register moves in safe order.
                    // In our compiler, `args[0]` is always `.r_ctx` (`rbp`, callee-saved),
                    // and at most one scratch reg (`t2`/`rdx`) may appear in `args[1]`.
                    // Move non-arg-clobbering reg args first: specifically emit any
                    // arg whose target is NOT read by another reg arg, repeating.
                    var done = [_]bool{ false, false, false, false };
                    var remaining: usize = args.len;
                    while (remaining > 0) {
                        var progressed = false;
                        for (args, 0..) |arg, i| {
                            if (done[i]) continue;
                            const dst = arg_regs[i];
                            // Check if any undone `.reg` arg reads `dst`.
                            var conflict = false;
                            for (args, 0..) |other, j| {
                                if (j == i or done[j]) continue;
                                if (other == .reg and xReg(other.reg) == dst) {
                                    conflict = true;
                                    break;
                                }
                            }
                            if (conflict) continue;
                            switch (arg) {
                                .reg => |r| try self.a.movRegReg64(dst, xReg(r)),
                                .imm32 => |v| try self.a.movImm32(dst, v),
                                .imm64 => |v| try self.a.movImm64(dst, v),
                            }
                            done[i] = true;
                            remaining -= 1;
                            progressed = true;
                        }
                        if (!progressed) {
                            // Break any 2-cycle via `r11` (scratch).
                            for (args, 0..) |arg, i| {
                                if (done[i] or arg != .reg) continue;
                                try self.a.movRegReg64(.r11, xReg(arg.reg));
                                for (args, 0..) |other, j| {
                                    if (j == i or done[j]) continue;
                                    if (other == .reg and xReg(other.reg) == arg_regs[i]) {
                                        try self.a.movRegReg64(arg_regs[j], xReg(other.reg));
                                        done[j] = true;
                                        remaining -= 1;
                                    }
                                }
                                try self.a.movRegReg64(arg_regs[i], .r11);
                                done[i] = true;
                                remaining -= 1;
                                break;
                            }
                        }
                    }
                    try self.a.movImm64(.rax, fn_addr);
                    try self.a.callReg(.rax);
                },
                .aarch64 => {
                    const arg_regs = [_]a64.Reg{ .x0, .x1, .x2, .x3 };
                    var done = [_]bool{ false, false, false, false };
                    var remaining: usize = args.len;
                    while (remaining > 0) {
                        var progressed = false;
                        for (args, 0..) |arg, i| {
                            if (done[i]) continue;
                            const dst = arg_regs[i];
                            var conflict = false;
                            for (args, 0..) |other, j| {
                                if (j == i or done[j]) continue;
                                if (other == .reg and aReg(other.reg) == dst) {
                                    conflict = true;
                                    break;
                                }
                            }
                            if (conflict) continue;
                            switch (arg) {
                                .reg => |r| try self.a.movReg64(dst, aReg(r)),
                                .imm32 => |v| try self.a.movImm32(dst, v),
                                .imm64 => |v| try self.a.movImm64(dst, v),
                            }
                            done[i] = true;
                            remaining -= 1;
                            progressed = true;
                        }
                        if (!progressed) {
                            for (args, 0..) |arg, i| {
                                if (done[i] or arg != .reg) continue;
                                try self.a.movReg64(.ip1, aReg(arg.reg));
                                for (args, 0..) |other, j| {
                                    if (j == i or done[j]) continue;
                                    if (other == .reg and aReg(other.reg) == arg_regs[i]) {
                                        try self.a.movReg64(arg_regs[j], aReg(other.reg));
                                        done[j] = true;
                                        remaining -= 1;
                                    }
                                }
                                try self.a.movReg64(arg_regs[i], .ip1);
                                done[i] = true;
                                remaining -= 1;
                                break;
                            }
                        }
                    }
                    try self.a.movImm64(.ip0, fn_addr);
                    try self.a.blr(.ip0);
                },
                .riscv64 => {
                    const arg_regs = [_]rv64.Reg{ .a0, .a1, .a2, .a3 };
                    var done = [_]bool{ false, false, false, false };
                    var remaining: usize = args.len;
                    while (remaining > 0) {
                        var progressed = false;
                        for (args, 0..) |arg, i| {
                            if (done[i]) continue;
                            const dst = arg_regs[i];
                            var conflict = false;
                            for (args, 0..) |other, j| {
                                if (j == i or done[j]) continue;
                                if (other == .reg and rReg(other.reg) == dst) {
                                    conflict = true;
                                    break;
                                }
                            }
                            if (conflict) continue;
                            switch (arg) {
                                .reg => |r| try self.a.mv(dst, rReg(r)),
                                .imm32 => |v| try self.a.movImm32(dst, v),
                                .imm64 => |v| try self.a.movImm64(dst, v),
                            }
                            done[i] = true;
                            remaining -= 1;
                            progressed = true;
                        }
                        if (!progressed) {
                            for (args, 0..) |arg, i| {
                                if (done[i] or arg != .reg) continue;
                                try self.a.mv(.t1, rReg(arg.reg));
                                for (args, 0..) |other, j| {
                                    if (j == i or done[j]) continue;
                                    if (other == .reg and rReg(other.reg) == arg_regs[i]) {
                                        try self.a.mv(arg_regs[j], rReg(other.reg));
                                        done[j] = true;
                                        remaining -= 1;
                                    }
                                }
                                try self.a.mv(arg_regs[i], .t1);
                                done[i] = true;
                                remaining -= 1;
                                break;
                            }
                        }
                    }
                    try self.a.movImm64(.t0, fn_addr);
                    try self.a.callReg(.t0);
                },
            }
        }
    };
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn emitTestKernel(comptime backend: Backend, allocator: std.mem.Allocator) ![]u8 {
    var m = MasmFor(backend).init(allocator);
    defer m.deinit();

    var bmp: [32]u8 = @splat(0);
    for ([_]u8{ 'a', 'z', '0', '9', 0, 127 }) |b| {
        bmp[b >> 3] |= @as(u8, 1) << @as(u3, @truncate(b & 7));
    }
    const bmp_id = try m.addData(&bmp, 16);

    const loop = try m.newLabel();
    const skip = try m.newLabel();
    const done = try m.newLabel();

    // fn(ctx: *const [2]u64) callconv(.c) u64  -- ctx[0]=ptr, ctx[1]=len; counts matching bytes.
    try m.emitProlog();
    try m.movFromArg0(.r_ctx);
    try m.load64(.r_in, .r_ctx, 0);
    try m.load64(.r_len, .r_ctx, 8);
    try m.movImm32(.r_pos, 0);
    try m.movImm32(.r_save, 0);

    m.bind(loop);
    try m.branchCmp64(.u_ge, .r_pos, .r_len, done);
    try m.loadUnit(u8, .t0, .r_in, .r_pos, 0);
    try m.branchCmpImm32(.u_ge, .t0, 128, skip);
    try m.branchBitTestData(bmp_id, .t0, false, skip);
    try m.addImm64(.r_save, 1);
    m.bind(skip);
    try m.addImm64(.r_pos, 1);
    try m.jmp(loop);

    m.bind(done);
    try m.mov64(.t0, .r_save);
    try m.emitEpilog();

    const code = try m.finalize();
    return allocator.dupe(u8, code);
}

test "masm: lowers and finalizes cleanly for all 3 backends (x86_64, aarch64, riscv64)" {
    inline for (.{ Backend.x86_64, Backend.aarch64, Backend.riscv64 }) |b| {
        const code = try emitTestKernel(b, testing.allocator);
        defer testing.allocator.free(code);
        try testing.expect(code.len >= 32);
    }
}

test "masm: executes bitmap-counting kernel on host architecture" {
    const supported = switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .windows,
        .riscv64 => builtin.os.tag == .linux,
        else => false,
    };
    if (!comptime (build_options.enable_jit and supported)) return;

    const code = try emitTestKernel(host_backend, testing.allocator);
    defer testing.allocator.free(code);
    const mem = try code_memory.allocExecutable(code);
    defer code_memory.freeExecutable(mem);

    const sample = [_]u8{ 0, 'a', 'b', 'z', '0', '5', '9', 127, 128, 255 };
    const ctx = [_]u64{ @intFromPtr(&sample), sample.len };
    const f: *const fn (*const [2]u64) callconv(.c) u64 = @ptrCast(mem.ptr);
    try testing.expectEqual(@as(u64, 6), f(&ctx));
}
