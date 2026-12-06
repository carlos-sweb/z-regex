//! Minimal, self-contained ARMv8-A (AArch64) machine code assembler for z-regex JIT.
//!
//! Fixed 32-bit little-endian instructions per ARM DDI 0487.
//! Supports:
//! - Full 64-bit & 32-bit GPRs (`x0..x30`, `sp`/`xzr`), reserving `x16`/`x17`
//!   for internal scratch and never touching platform register `x18`.
//! - Indexed `u8` (`ldrb w, [base, idx]`) and `u16` (`ldrh w, [base, idx, lsl #1]`)
//!   loads, shifted-register addressing, and arbitrary-displacement load/store.
//! - ±1 MiB PC-relative `ADR` (for labels & inline rodata), `B` (±128 MiB),
//!   `B.cond` / `CBZ` / `CBNZ` (±1 MiB), and inline deduplicated data pool.
//! - AAPCS64 & Apple ARM64 prolog/epilog saving `x19..x24`, `x29`, `x30` (64 B).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const code_memory = @import("code_memory.zig");

pub const Reg = enum(u5) {
    x0 = 0,
    x1 = 1,
    x2 = 2,
    x3 = 3,
    x4 = 4,
    x5 = 5,
    x6 = 6,
    x7 = 7,
    x8 = 8,
    x9 = 9,
    x10 = 10,
    x11 = 11,
    x12 = 12,
    x13 = 13,
    x14 = 14,
    x15 = 15,
    x16 = 16, // ip0 (internal scratch 0)
    x17 = 17, // ip1 (internal scratch 1)
    x18 = 18, // platform register (never used!)
    x19 = 19,
    x20 = 20,
    x21 = 21,
    x22 = 22,
    x23 = 23,
    x24 = 24,
    x25 = 25,
    x26 = 26,
    x27 = 27,
    x28 = 28,
    x29 = 29, // fp
    x30 = 30, // lr
    sp = 31, // sp or xzr depending on encoding

    pub const ip0: Reg = .x16;
    pub const ip1: Reg = .x17;
    pub const fp: Reg = .x29;
    pub const lr: Reg = .x30;
    pub const xzr: Reg = .sp;

    pub inline fn enc(self: Reg) u32 {
        return @backingInt(self);
    }
};

pub const Cond = enum(u4) {
    eq = 0x0,
    ne = 0x1,
    cs = 0x2, // unsigned >= (HS)
    cc = 0x3, // unsigned <  (LO)
    mi = 0x4,
    pl = 0x5,
    vs = 0x6,
    vc = 0x7,
    hi = 0x8, // unsigned >
    ls = 0x9, // unsigned <=
    ge = 0xA, // signed >=
    lt = 0xB, // signed <
    gt = 0xC, // signed >
    le = 0xD, // signed <=
    al = 0xE,

    pub inline fn invert(self: Cond) Cond {
        return @fromBackingInt(@as(u4, @backingInt(self) ^ 1));
    }
};

pub const Label = enum(u32) { _ };
pub const DataId = enum(u32) { _ };

const UNBOUND: u32 = std.math.maxInt(u32);

const FixupKind = enum(u8) {
    b26, // B imm26 (word offset)
    b19, // B.cond / CBZ / CBNZ imm19 (word offset)
    adr_label, // ADR imm21 (byte offset) to label
    adr_data, // ADR imm21 (byte offset) to data pool
};

const Fixup = struct {
    kind: FixupKind,
    patch_offset: u32,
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
        return @fromBackingInt(id);
    }

    pub fn bind(self: *Assembler, label: Label) void {
        const idx = @backingInt(label);
        std.debug.assert(self.labels.items[idx] == UNBOUND);
        self.labels.items[idx] = @intCast(self.code.items.len);
    }

    pub fn addData(self: *Assembler, bytes: []const u8, alignment: u8) Error!DataId {
        std.debug.assert(alignment > 0 and (alignment & (alignment - 1)) == 0);
        for (self.data_entries.items, 0..) |entry, i| {
            if (entry.len == bytes.len and entry.alignment >= alignment) {
                const existing = self.data_bytes.items[entry.offset .. entry.offset + entry.len];
                if (std.mem.eql(u8, existing, bytes)) {
                    return @fromBackingInt(@as(u32, @intCast(i)));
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
        return @fromBackingInt(id);
    }

    pub fn alignCode(self: *Assembler, alignment: u8) Error!void {
        std.debug.assert(alignment >= 4 and (alignment & (alignment - 1)) == 0);
        const mask: usize = alignment - 1;
        while ((self.code.items.len & mask) != 0) {
            try self.nop();
        }
    }

    pub fn finalize(self: *Assembler) Error![]const u8 {
        if (self.data_entries.items.len > 0) {
            while ((self.code.items.len & 15) != 0) {
                try self.brk(0);
            }
            for (self.data_entries.items) |*entry| {
                const mask: usize = entry.alignment - 1;
                while ((self.code.items.len & mask) != 0) {
                    if (self.code.items.len >= self.max_code_bytes) return error.CodeTooLarge;
                    try self.code.append(self.gpa, 0);
                }
                entry.final_offset = @intCast(self.code.items.len);
                const payload = self.data_bytes.items[entry.offset .. entry.offset + entry.len];
                if (self.code.items.len + payload.len > self.max_code_bytes) return error.CodeTooLarge;
                try self.code.appendSlice(self.gpa, payload);
            }
        }

        for (self.fixups.items) |fix| {
            const target_off: u32 = switch (fix.kind) {
                .b26, .b19, .adr_label => blk: {
                    const pos = self.labels.items[fix.target];
                    if (pos == UNBOUND) return error.UnboundLabel;
                    break :blk pos;
                },
                .adr_data => self.data_entries.items[fix.target].final_offset,
            };
            const delta: i64 = @as(i64, target_off) - @as(i64, fix.patch_offset);
            var insn = std.mem.readInt(u32, self.code.items[fix.patch_offset..][0..4], .little);
            switch (fix.kind) {
                .b26 => {
                    if ((delta & 3) != 0) return error.DisplacementOverflow;
                    const imm26 = delta >> 2;
                    if (imm26 < -(1 << 25) or imm26 >= (1 << 25)) return error.DisplacementOverflow;
                    insn |= @as(u32, @truncate(@as(u64, @bitCast(imm26)))) & 0x03FF_FFFF;
                },
                .b19 => {
                    if ((delta & 3) != 0) return error.DisplacementOverflow;
                    const imm19 = delta >> 2;
                    if (imm19 < -(1 << 18) or imm19 >= (1 << 18)) return error.DisplacementOverflow;
                    insn |= (@as(u32, @truncate(@as(u64, @bitCast(imm19)))) & 0x7FFFF) << 5;
                },
                .adr_label, .adr_data => {
                    if (delta < -(1 << 20) or delta >= (1 << 20)) return error.DisplacementOverflow;
                    const u: u32 = @truncate(@as(u64, @bitCast(delta)));
                    const immlo = u & 0x3;
                    const immhi = (u >> 2) & 0x7FFFF;
                    insn |= (immlo << 29) | (immhi << 5);
                },
            }
            std.mem.writeInt(u32, self.code.items[fix.patch_offset..][0..4], insn, .little);
        }

        return self.code.items;
    }

    // --------------------------------------------------------- low-level

    inline fn emit32(self: *Assembler, word: u32) Error!void {
        if (self.code.items.len + 4 > self.max_code_bytes) return error.CodeTooLarge;
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, word, .little);
        try self.code.appendSlice(self.gpa, &buf);
    }

    pub fn nop(self: *Assembler) Error!void {
        try self.emit32(0xD503_201F);
    }

    pub fn brk(self: *Assembler, imm16: u16) Error!void {
        try self.emit32(0xD420_0000 | (@as(u32, imm16) << 5));
    }

    pub fn ret(self: *Assembler) Error!void {
        try self.emit32(0xD65F_03C0);
    }

    // --------------------------------------------------------- prolog / epilog

    /// Save `x29, x30, x19..x24` (8 registers = 64 bytes, 16-byte aligned).
    pub fn emitProlog(self: *Assembler) Error!void {
        // stp x29, x30, [sp, #-64]!
        try self.stpPre(.x29, .x30, .sp, -64);
        // mov x29, sp  (add x29, sp, #0)
        try self.addImm64(.x29, .sp, 0);
        try self.stpOff(.x19, .x20, .sp, 16);
        try self.stpOff(.x21, .x22, .sp, 32);
        try self.stpOff(.x23, .x24, .sp, 48);
    }

    pub fn emitEpilog(self: *Assembler) Error!void {
        try self.ldpOff(.x23, .x24, .sp, 48);
        try self.ldpOff(.x21, .x22, .sp, 32);
        try self.ldpOff(.x19, .x20, .sp, 16);
        // ldp x29, x30, [sp], #64
        try self.ldpPost(.x29, .x30, .sp, 64);
        try self.ret();
    }

    fn stpPre(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, off: i32) Error!void {
        std.debug.assert((off & 7) == 0 and off >= -512 and off <= 504);
        const imm7: u32 = @as(u32, @bitCast(@divExact(off, 8))) & 0x7F;
        try self.emit32(0xA980_0000 | (imm7 << 15) | (rt2.enc() << 10) | (rn.enc() << 5) | rt1.enc());
    }

    fn stpOff(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, off: i32) Error!void {
        std.debug.assert((off & 7) == 0 and off >= -512 and off <= 504);
        const imm7: u32 = @as(u32, @bitCast(@divExact(off, 8))) & 0x7F;
        try self.emit32(0xA900_0000 | (imm7 << 15) | (rt2.enc() << 10) | (rn.enc() << 5) | rt1.enc());
    }

    fn ldpOff(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, off: i32) Error!void {
        std.debug.assert((off & 7) == 0 and off >= -512 and off <= 504);
        const imm7: u32 = @as(u32, @bitCast(@divExact(off, 8))) & 0x7F;
        try self.emit32(0xA940_0000 | (imm7 << 15) | (rt2.enc() << 10) | (rn.enc() << 5) | rt1.enc());
    }

    fn ldpPost(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, off: i32) Error!void {
        std.debug.assert((off & 7) == 0 and off >= -512 and off <= 504);
        const imm7: u32 = @as(u32, @bitCast(@divExact(off, 8))) & 0x7F;
        try self.emit32(0xA8C0_0000 | (imm7 << 15) | (rt2.enc() << 10) | (rn.enc() << 5) | rt1.enc());
    }

    // --------------------------------------------------------- moves & immediates

    pub fn movReg64(self: *Assembler, dst: Reg, src: Reg) Error!void {
        if (dst == src) return;
        // ORR Xd, XZR, Xm
        try self.emit32(0xAA00_03E0 | (src.enc() << 16) | dst.enc());
    }

    pub fn movReg32(self: *Assembler, dst: Reg, src: Reg) Error!void {
        // ORR Wd, WZR, Wm (zero-extends to 64 bits)
        try self.emit32(0x2A00_03E0 | (src.enc() << 16) | dst.enc());
    }

    pub fn movz64(self: *Assembler, dst: Reg, imm16: u16, shift_quad: u2) Error!void {
        try self.emit32(0xD280_0000 | (@as(u32, shift_quad) << 21) | (@as(u32, imm16) << 5) | dst.enc());
    }

    pub fn movn64(self: *Assembler, dst: Reg, imm16: u16, shift_quad: u2) Error!void {
        try self.emit32(0x9280_0000 | (@as(u32, shift_quad) << 21) | (@as(u32, imm16) << 5) | dst.enc());
    }

    pub fn movk64(self: *Assembler, dst: Reg, imm16: u16, shift_quad: u2) Error!void {
        try self.emit32(0xF280_0000 | (@as(u32, shift_quad) << 21) | (@as(u32, imm16) << 5) | dst.enc());
    }

    pub fn movImm64(self: *Assembler, dst: Reg, imm: u64) Error!void {
        if (imm == 0) {
            try self.movz64(dst, 0, 0);
            return;
        }
        if (imm == std.math.maxInt(u64)) {
            try self.movn64(dst, 0, 0);
            return;
        }
        const inv = ~imm;
        if (inv <= 0xFFFF) {
            try self.movn64(dst, @truncate(inv), 0);
            return;
        }
        var emitted = false;
        inline for (0..4) |q| {
            const part: u16 = @truncate(imm >> (q * 16));
            if (part != 0) {
                if (!emitted) {
                    try self.movz64(dst, part, @intCast(q));
                    emitted = true;
                } else {
                    try self.movk64(dst, part, @intCast(q));
                }
            }
        }
    }

    pub fn movImm32(self: *Assembler, dst: Reg, imm: u32) Error!void {
        try self.movImm64(dst, imm);
    }

    // --------------------------------------------------------- ALU

    /// `ADD Xd, Xn, #imm12` (`imm12` in 0..4095).
    pub fn addImm64(self: *Assembler, dst: Reg, src: Reg, imm12: u12) Error!void {
        try self.emit32(0x9100_0000 | (@as(u32, imm12) << 10) | (src.enc() << 5) | dst.enc());
    }

    /// `SUB Xd, Xn, #imm12` (`imm12` in 0..4095).
    pub fn subImm64(self: *Assembler, dst: Reg, src: Reg, imm12: u12) Error!void {
        try self.emit32(0xD100_0000 | (@as(u32, imm12) << 10) | (src.enc() << 5) | dst.enc());
    }

    /// `SUBS Xd, Xn, #imm12` (sets flags).
    pub fn subsImm64(self: *Assembler, dst: Reg, src: Reg, imm12: u12) Error!void {
        try self.emit32(0xF100_0000 | (@as(u32, imm12) << 10) | (src.enc() << 5) | dst.enc());
    }

    /// `ADD Wd, Wn, #imm12`.
    pub fn addImm32(self: *Assembler, dst: Reg, src: Reg, imm12: u12) Error!void {
        try self.emit32(0x1100_0000 | (@as(u32, imm12) << 10) | (src.enc() << 5) | dst.enc());
    }

    /// `SUB Wd, Wn, #imm12`.
    pub fn subImm32(self: *Assembler, dst: Reg, src: Reg, imm12: u12) Error!void {
        try self.emit32(0x5100_0000 | (@as(u32, imm12) << 10) | (src.enc() << 5) | dst.enc());
    }

    /// `ADD Xd, Xn, Xm, LSL #shift`.
    pub fn addReg64Shifted(self: *Assembler, dst: Reg, rn: Reg, rm: Reg, lsl: u6) Error!void {
        try self.emit32(0x8B00_0000 | (rm.enc() << 16) | (@as(u32, lsl) << 10) | (rn.enc() << 5) | dst.enc());
    }

    pub fn addReg64(self: *Assembler, dst: Reg, rn: Reg, rm: Reg) Error!void {
        try self.addReg64Shifted(dst, rn, rm, 0);
    }

    pub fn subReg64(self: *Assembler, dst: Reg, rn: Reg, rm: Reg) Error!void {
        try self.emit32(0xCB00_0000 | (rm.enc() << 16) | (rn.enc() << 5) | dst.enc());
    }

    pub fn cmpReg64(self: *Assembler, rn: Reg, rm: Reg) Error!void {
        // SUBS XZR, Xn, Xm
        try self.emit32(0xEB00_001F | (rm.enc() << 16) | (rn.enc() << 5));
    }

    pub fn cmpReg32(self: *Assembler, rn: Reg, rm: Reg) Error!void {
        // SUBS WZR, Wn, Wm
        try self.emit32(0x6B00_001F | (rm.enc() << 16) | (rn.enc() << 5));
    }

    pub fn cmpImm64(self: *Assembler, rn: Reg, imm12: u12) Error!void {
        // SUBS XZR, Xn, #imm12
        try self.emit32(0xF100_001F | (@as(u32, imm12) << 10) | (rn.enc() << 5));
    }

    pub fn cmnImm64(self: *Assembler, rn: Reg, imm12: u12) Error!void {
        // ADDS XZR, Xn, #imm12 (compares rn against -imm12!)
        try self.emit32(0xB100_001F | (@as(u32, imm12) << 10) | (rn.enc() << 5));
    }

    pub fn cmpImm32(self: *Assembler, rn: Reg, imm12: u12) Error!void {
        // SUBS WZR, Wn, #imm12
        try self.emit32(0x7100_001F | (@as(u32, imm12) << 10) | (rn.enc() << 5));
    }

    /// `AND Xd, Xn, Xm`
    pub fn andReg64(self: *Assembler, dst: Reg, rn: Reg, rm: Reg) Error!void {
        try self.emit32(0x8A00_0000 | (rm.enc() << 16) | (rn.enc() << 5) | dst.enc());
    }

    /// `TST Wn, Wm` (`ANDS WZR, Wn, Wm`)
    pub fn tstReg32(self: *Assembler, rn: Reg, rm: Reg) Error!void {
        try self.emit32(0x6A00_001F | (rm.enc() << 16) | (rn.enc() << 5));
    }

    /// `AND Wd, Wn, #1` (immr=0, imms=0)
    pub fn andOne32(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emit32(0x1200_0000 | (src.enc() << 5) | dst.enc());
    }

    /// `AND Wd, Wn, #7` (immr=0, imms=2)
    pub fn andSeven32(self: *Assembler, dst: Reg, src: Reg) Error!void {
        try self.emit32(0x1200_0800 | (src.enc() << 5) | dst.enc());
    }

    /// `LSR Xd, Xn, #shift` (`UBFM Xd, Xn, #shift, #63`)
    pub fn lsrImm64(self: *Assembler, dst: Reg, src: Reg, shift: u6) Error!void {
        try self.emit32(0xD340_FC00 | (@as(u32, shift) << 16) | (src.enc() << 5) | dst.enc());
    }

    /// `LSL Xd, Xn, #shift` (`UBFM Xd, Xn, #(-shift mod 64), #(63 - shift)`)
    pub fn lslImm64(self: *Assembler, dst: Reg, src: Reg, shift: u6) Error!void {
        if (shift == 0) {
            try self.movReg64(dst, src);
            return;
        }
        const immr: u32 = @as(u32, 64) - @as(u32, shift);
        const imms: u32 = @as(u32, 63) - @as(u32, shift);
        try self.emit32(0xD340_0000 | (immr << 16) | (imms << 10) | (src.enc() << 5) | dst.enc());
    }

    /// `LSR Wd, Wn, Wm` (`LSRV Wd, Wn, Wm`)
    pub fn lsrReg32(self: *Assembler, dst: Reg, rn: Reg, rm: Reg) Error!void {
        try self.emit32(0x1AC0_2400 | (rm.enc() << 16) | (rn.enc() << 5) | dst.enc());
    }

    /// `LSR Wd, Wn, #shift` (`UBFM Wd, Wn, #shift, #31`)
    pub fn lsrImm32(self: *Assembler, dst: Reg, src: Reg, shift: u5) Error!void {
        try self.emit32(0x5300_7C00 | (@as(u32, shift) << 16) | (src.enc() << 5) | dst.enc());
    }

    // --------------------------------------------------------- loads / stores

    /// Resolve arbitrary `disp` into `(addr_base, final_off)` using `scratch` if needed.
    fn materializeBase(self: *Assembler, base: Reg, disp: i32, scale_shift: u2, scratch: Reg) Error!struct { b: Reg, off: i32 } {
        std.debug.assert(base != scratch);
        const align_mask: i32 = (@as(i32, 1) << scale_shift) - 1;
        const max_uoff: i32 = @as(i32, 4095) << scale_shift;
        if (disp >= 0 and disp <= max_uoff and (disp & align_mask) == 0) {
            return .{ .b = base, .off = disp };
        }
        if (disp >= -256 and disp <= 255) {
            return .{ .b = base, .off = disp };
        }
        if (disp > 0 and disp <= 4095) {
            try self.addImm64(scratch, base, @intCast(disp));
        } else if (disp < 0 and disp >= -4095) {
            try self.subImm64(scratch, base, @intCast(-disp));
        } else {
            const abs_u: u64 = @bitCast(@as(i64, disp));
            try self.movImm64(scratch, abs_u);
            try self.addReg64(scratch, base, scratch);
        }
        return .{ .b = scratch, .off = 0 };
    }

    pub fn ldr64(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.materializeBase(base, disp, 3, .ip0);
        if (loc.off >= 0 and (loc.off & 7) == 0 and loc.off <= 4095 * 8) {
            const imm12: u32 = @intCast(@divExact(loc.off, 8));
            try self.emit32(0xF940_0000 | (imm12 << 10) | (loc.b.enc() << 5) | dst.enc());
        } else {
            // LDUR Xt, [Xn, #simm9]
            const imm9: u32 = @as(u32, @bitCast(loc.off)) & 0x1FF;
            try self.emit32(0xF840_0000 | (imm9 << 12) | (loc.b.enc() << 5) | dst.enc());
        }
    }

    pub fn str64(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        const loc = try self.materializeBase(base, disp, 3, .ip0);
        if (loc.off >= 0 and (loc.off & 7) == 0 and loc.off <= 4095 * 8) {
            const imm12: u32 = @intCast(@divExact(loc.off, 8));
            try self.emit32(0xF900_0000 | (imm12 << 10) | (loc.b.enc() << 5) | src.enc());
        } else {
            const imm9: u32 = @as(u32, @bitCast(loc.off)) & 0x1FF;
            try self.emit32(0xF800_0000 | (imm9 << 12) | (loc.b.enc() << 5) | src.enc());
        }
    }

    pub fn ldr32(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.materializeBase(base, disp, 2, .ip0);
        if (loc.off >= 0 and (loc.off & 3) == 0 and loc.off <= 4095 * 4) {
            const imm12: u32 = @intCast(@divExact(loc.off, 4));
            try self.emit32(0xB940_0000 | (imm12 << 10) | (loc.b.enc() << 5) | dst.enc());
        } else {
            const imm9: u32 = @as(u32, @bitCast(loc.off)) & 0x1FF;
            try self.emit32(0xB840_0000 | (imm9 << 12) | (loc.b.enc() << 5) | dst.enc());
        }
    }

    pub fn str32(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        const loc = try self.materializeBase(base, disp, 2, .ip0);
        if (loc.off >= 0 and (loc.off & 3) == 0 and loc.off <= 4095 * 4) {
            const imm12: u32 = @intCast(@divExact(loc.off, 4));
            try self.emit32(0xB900_0000 | (imm12 << 10) | (loc.b.enc() << 5) | src.enc());
        } else {
            const imm9: u32 = @as(u32, @bitCast(loc.off)) & 0x1FF;
            try self.emit32(0xB800_0000 | (imm9 << 12) | (loc.b.enc() << 5) | src.enc());
        }
    }

    pub fn ldrb(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.materializeBase(base, disp, 0, .ip0);
        if (loc.off >= 0 and loc.off <= 4095) {
            const imm12: u32 = @intCast(loc.off);
            try self.emit32(0x3940_0000 | (imm12 << 10) | (loc.b.enc() << 5) | dst.enc());
        } else {
            const imm9: u32 = @as(u32, @bitCast(loc.off)) & 0x1FF;
            try self.emit32(0x3840_0000 | (imm9 << 12) | (loc.b.enc() << 5) | dst.enc());
        }
    }

    pub fn strb(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        const loc = try self.materializeBase(base, disp, 0, .ip0);
        if (loc.off >= 0 and loc.off <= 4095) {
            const imm12: u32 = @intCast(loc.off);
            try self.emit32(0x3900_0000 | (imm12 << 10) | (loc.b.enc() << 5) | src.enc());
        } else {
            const imm9: u32 = @as(u32, @bitCast(loc.off)) & 0x1FF;
            try self.emit32(0x3800_0000 | (imm9 << 12) | (loc.b.enc() << 5) | src.enc());
        }
    }

    /// `LDRH Wt, [Xn, #imm]` (zero-extends u16 to 64-bit).
    pub fn ldrh(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.materializeBase(base, disp, 1, .ip0);
        if (loc.off >= 0 and (loc.off & 1) == 0 and loc.off <= 4095 * 2) {
            const imm12: u32 = @intCast(@divExact(loc.off, 2));
            try self.emit32(0x7940_0000 | (imm12 << 10) | (loc.b.enc() << 5) | dst.enc());
        } else {
            const imm9: u32 = @as(u32, @bitCast(loc.off)) & 0x1FF;
            try self.emit32(0x7840_0000 | (imm9 << 12) | (loc.b.enc() << 5) | dst.enc());
        }
    }

    /// `LDRB Wt, [Xn, Xm]` (zero-extends u8 to 64-bit).
    pub fn ldrbReg(self: *Assembler, dst: Reg, base: Reg, index: Reg) Error!void {
        // option=011 (LSL), S=0
        try self.emit32(0x3860_6800 | (index.enc() << 16) | (base.enc() << 5) | dst.enc());
    }

    /// `LDRH Wt, [Xn, Xm, LSL #1]` (zero-extends u16 to 64-bit).
    pub fn ldrhRegScaled(self: *Assembler, dst: Reg, base: Reg, index: Reg) Error!void {
        // option=011 (LSL), S=1 (shift by 1)
        try self.emit32(0x7860_7800 | (index.enc() << 16) | (base.enc() << 5) | dst.enc());
    }

    // --------------------------------------------------------- PC-relative & branches

    pub fn adrLabel(self: *Assembler, dst: Reg, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0x1000_0000 | dst.enc());
        try self.fixups.append(self.gpa, .{
            .kind = .adr_label,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn adrData(self: *Assembler, dst: Reg, data_id: DataId) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0x1000_0000 | dst.enc());
        try self.fixups.append(self.gpa, .{
            .kind = .adr_data,
            .patch_offset = patch_off,
            .target = @backingInt(data_id),
        });
    }

    pub fn b(self: *Assembler, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0x1400_0000);
        try self.fixups.append(self.gpa, .{
            .kind = .b26,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn bCond(self: *Assembler, cc: Cond, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0x5400_0000 | @as(u32, @backingInt(cc)));
        try self.fixups.append(self.gpa, .{
            .kind = .b19,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn cbz64(self: *Assembler, reg: Reg, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0xB400_0000 | reg.enc());
        try self.fixups.append(self.gpa, .{
            .kind = .b19,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn cbnz64(self: *Assembler, reg: Reg, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0xB500_0000 | reg.enc());
        try self.fixups.append(self.gpa, .{
            .kind = .b19,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn cbz32(self: *Assembler, reg: Reg, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0x3400_0000 | reg.enc());
        try self.fixups.append(self.gpa, .{
            .kind = .b19,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn cbnz32(self: *Assembler, reg: Reg, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(0x3500_0000 | reg.enc());
        try self.fixups.append(self.gpa, .{
            .kind = .b19,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn br(self: *Assembler, reg: Reg) Error!void {
        try self.emit32(0xD61F_0000 | (reg.enc() << 5));
    }

    pub fn blr(self: *Assembler, reg: Reg) Error!void {
        try self.emit32(0xD63F_0000 | (reg.enc() << 5));
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "a64_asm: encoding and label/data patching (runs on every host)" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    const data_id = try a.addData(&[_]u8{ 0xAA, 0x55, 0x11, 0x22 }, 16);
    const done = try a.newLabel();
    try a.emitProlog();
    try a.adrData(.x1, data_id);
    try a.movImm64(.x0, 42);
    try a.cbnz64(.x0, done);
    try a.movImm64(.x0, 99);
    a.bind(done);
    try a.emitEpilog();

    const code = try a.finalize();
    try testing.expect(code.len >= 48);
    // Verify `stp x29, x30, [sp, #-64]!` = 0xA9BC7BFD.
    try testing.expectEqual(@as(u32, 0xA9BC_7BFD), std.mem.readInt(u32, code[0..4], .little));
    // Verify `ret` right before data padding.
    const ret_off = a.labels.items[@backingInt(done)] + 4 * 4;
    try testing.expectEqual(@as(u32, 0xD65F_03C0), std.mem.readInt(u32, code[ret_off..][0..4], .little));

    if (comptime (build_options.enable_jit and builtin.cpu.arch == .aarch64 and code_memory.is_supported_os)) {
        const mem = try code_memory.allocExecutable(code);
        defer code_memory.freeExecutable(mem);
        const f: *const fn () callconv(.c) u64 = @ptrCast(mem.ptr);
        try testing.expectEqual(@as(u64, 42), f());
    }
}
