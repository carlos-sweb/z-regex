//! Minimal, self-contained RISC-V 64 (RV64I) machine code assembler for z-regex JIT.
//!
//! Fixed 32-bit little-endian instructions per the RISC-V Unprivileged ISA.
//! Supports:
//! - Full 64-bit integer register set (`x0..x31`), reserving `t0`/`t1`/`t2`
//!   (`x5`/`x6`/`x7`) for internal lowering scratch.
//! - PC-relative `AUIPC + ADDI` (±2 GiB) for labels and inline deduplicated
//!   read-only data pool.
//! - Wide conditional branches (`b<inv> +8; jal x0, target`, ±1 MiB range)
//!   so large regexes never overflow RV64's ±4 KiB B-type branch immediate.
//! - LP64D prolog/epilog saving `ra`, `s0..s5` (64 B, 16-byte aligned).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const code_memory = @import("code_memory.zig");

pub const Reg = enum(u5) {
    zero = 0,
    ra = 1,
    sp = 2,
    gp = 3,
    tp = 4,
    t0 = 5, // internal scratch 0
    t1 = 6, // internal scratch 1
    t2 = 7, // internal scratch 2
    s0 = 8, // fp
    s1 = 9,
    a0 = 10,
    a1 = 11,
    a2 = 12,
    a3 = 13,
    a4 = 14,
    a5 = 15,
    a6 = 16,
    a7 = 17,
    s2 = 18,
    s3 = 19,
    s4 = 20,
    s5 = 21,
    s6 = 22,
    s7 = 23,
    s8 = 24,
    s9 = 25,
    s10 = 26,
    s11 = 27,
    t3 = 28,
    t4 = 29,
    t5 = 30,
    t6 = 31,

    pub inline fn enc(self: Reg) u32 {
        return @backingInt(self);
    }
};

pub const BranchCond = enum(u3) {
    eq = 0b000,
    ne = 0b001,
    lt = 0b100,
    ge = 0b101,
    ltu = 0b110,
    geu = 0b111,

    pub inline fn invert(self: BranchCond) BranchCond {
        return @fromBackingInt(@as(u3, @backingInt(self) ^ 1));
    }
};

pub const Label = enum(u32) { _ };
pub const DataId = enum(u32) { _ };

const UNBOUND: u32 = std.math.maxInt(u32);

const FixupKind = enum(u8) {
    jal20, // JAL rd, imm21 (±1 MiB)
    auipc_addi_label, // AUIPC + ADDI pair (±2 GiB) to label
    auipc_addi_data, // AUIPC + ADDI pair (±2 GiB) to data pool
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
                try self.ebreak();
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
                .jal20, .auipc_addi_label => blk: {
                    const pos = self.labels.items[fix.target];
                    if (pos == UNBOUND) return error.UnboundLabel;
                    break :blk pos;
                },
                .auipc_addi_data => self.data_entries.items[fix.target].final_offset,
            };
            const delta: i64 = @as(i64, target_off) - @as(i64, fix.patch_offset);
            switch (fix.kind) {
                .jal20 => {
                    if ((delta & 1) != 0 or delta < -(1 << 20) or delta >= (1 << 20)) {
                        return error.DisplacementOverflow;
                    }
                    const u: u32 = @truncate(@as(u64, @bitCast(delta)));
                    const bit20 = (u >> 20) & 0x1;
                    const bits10_1 = (u >> 1) & 0x3FF;
                    const bit11 = (u >> 11) & 0x1;
                    const bits19_12 = (u >> 12) & 0xFF;
                    var insn = std.mem.readInt(u32, self.code.items[fix.patch_offset..][0..4], .little);
                    insn |= (bit20 << 31) | (bits10_1 << 21) | (bit11 << 20) | (bits19_12 << 12);
                    std.mem.writeInt(u32, self.code.items[fix.patch_offset..][0..4], insn, .little);
                },
                .auipc_addi_label, .auipc_addi_data => {
                    if (delta < -(1 << 31) or delta >= (1 << 31) - 0x800) {
                        return error.DisplacementOverflow;
                    }
                    const hi: i32 = @intCast((delta + 0x800) >> 12);
                    const lo: i32 = @intCast(delta - (@as(i64, hi) << 12));
                    const hi_u: u32 = @bitCast(hi);
                    const lo_u: u32 = @bitCast(lo);
                    var insn0 = std.mem.readInt(u32, self.code.items[fix.patch_offset..][0..4], .little);
                    var insn1 = std.mem.readInt(u32, self.code.items[fix.patch_offset + 4 ..][0..4], .little);
                    insn0 |= (hi_u & 0xFFFFF) << 12;
                    insn1 |= (lo_u & 0xFFF) << 20;
                    std.mem.writeInt(u32, self.code.items[fix.patch_offset..][0..4], insn0, .little);
                    std.mem.writeInt(u32, self.code.items[fix.patch_offset + 4 ..][0..4], insn1, .little);
                },
            }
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

    inline fn encR(opcode: u7, rd: Reg, funct3: u3, rs1: Reg, rs2: Reg, funct7: u7) u32 {
        return (@as(u32, funct7) << 25) | (rs2.enc() << 20) | (rs1.enc() << 15) |
            (@as(u32, funct3) << 12) | (rd.enc() << 7) | @as(u32, opcode);
    }

    inline fn encI(opcode: u7, rd: Reg, funct3: u3, rs1: Reg, imm12: i12) u32 {
        const u: u32 = @as(u12, @bitCast(imm12));
        return (u << 20) | (rs1.enc() << 15) | (@as(u32, funct3) << 12) | (rd.enc() << 7) | @as(u32, opcode);
    }

    inline fn encS(opcode: u7, funct3: u3, rs1: Reg, rs2: Reg, imm12: i12) u32 {
        const u: u32 = @as(u12, @bitCast(imm12));
        const hi7 = (u >> 5) & 0x7F;
        const lo5 = u & 0x1F;
        return (hi7 << 25) | (rs2.enc() << 20) | (rs1.enc() << 15) |
            (@as(u32, funct3) << 12) | (lo5 << 7) | @as(u32, opcode);
    }

    inline fn encB(funct3: u3, rs1: Reg, rs2: Reg, imm13: i13) u32 {
        const u: u32 = @as(u13, @bitCast(imm13));
        const bit12 = (u >> 12) & 0x1;
        const bits10_5 = (u >> 5) & 0x3F;
        const bits4_1 = (u >> 1) & 0xF;
        const bit11 = (u >> 11) & 0x1;
        return (bit12 << 31) | (bits10_5 << 25) | (rs2.enc() << 20) | (rs1.enc() << 15) |
            (@as(u32, funct3) << 12) | (bits4_1 << 8) | (bit11 << 7) | 0x63;
    }

    inline fn encU(opcode: u7, rd: Reg, imm20: u20) u32 {
        return (@as(u32, imm20) << 12) | (rd.enc() << 7) | @as(u32, opcode);
    }

    pub fn nop(self: *Assembler) Error!void {
        try self.addi(.zero, .zero, 0);
    }

    pub fn ebreak(self: *Assembler) Error!void {
        try self.emit32(0x0010_0073);
    }

    pub fn ret(self: *Assembler) Error!void {
        try self.jalr(.zero, .ra, 0);
    }

    // --------------------------------------------------------- prolog / epilog

    /// Save `ra`, `s0..s5` (7 regs + 8 B pad = 64 B, 16-byte aligned).
    pub fn emitProlog(self: *Assembler) Error!void {
        try self.addi(.sp, .sp, -64);
        try self.sd(.sp, 56, .ra);
        try self.sd(.sp, 48, .s0);
        try self.sd(.sp, 40, .s1);
        try self.sd(.sp, 32, .s2);
        try self.sd(.sp, 24, .s3);
        try self.sd(.sp, 16, .s4);
        try self.sd(.sp, 8, .s5);
    }

    pub fn emitEpilog(self: *Assembler) Error!void {
        try self.ld(.s5, .sp, 8);
        try self.ld(.s4, .sp, 16);
        try self.ld(.s3, .sp, 24);
        try self.ld(.s2, .sp, 32);
        try self.ld(.s1, .sp, 40);
        try self.ld(.s0, .sp, 48);
        try self.ld(.ra, .sp, 56);
        try self.addi(.sp, .sp, 64);
        try self.ret();
    }

    // --------------------------------------------------------- ALU & immediates

    pub fn mv(self: *Assembler, dst: Reg, src: Reg) Error!void {
        if (dst == src) return;
        try self.addi(dst, src, 0);
    }

    pub fn addi(self: *Assembler, dst: Reg, src: Reg, imm12: i12) Error!void {
        try self.emit32(encI(0x13, dst, 0b000, src, imm12));
    }

    pub fn addiw(self: *Assembler, dst: Reg, src: Reg, imm12: i12) Error!void {
        try self.emit32(encI(0x1B, dst, 0b000, src, imm12));
    }

    pub fn andi(self: *Assembler, dst: Reg, src: Reg, imm12: i12) Error!void {
        try self.emit32(encI(0x13, dst, 0b111, src, imm12));
    }

    pub fn slli(self: *Assembler, dst: Reg, src: Reg, shamt: u6) Error!void {
        try self.emit32((@as(u32, shamt) << 20) | (src.enc() << 15) | (0b001 << 12) | (dst.enc() << 7) | 0x13);
    }

    pub fn srli(self: *Assembler, dst: Reg, src: Reg, shamt: u6) Error!void {
        try self.emit32((@as(u32, shamt) << 20) | (src.enc() << 15) | (0b101 << 12) | (dst.enc() << 7) | 0x13);
    }

    pub fn add(self: *Assembler, dst: Reg, rs1: Reg, rs2: Reg) Error!void {
        try self.emit32(encR(0x33, dst, 0b000, rs1, rs2, 0x00));
    }

    pub fn sub(self: *Assembler, dst: Reg, rs1: Reg, rs2: Reg) Error!void {
        try self.emit32(encR(0x33, dst, 0b000, rs1, rs2, 0x20));
    }

    pub fn srl(self: *Assembler, dst: Reg, rs1: Reg, rs2: Reg) Error!void {
        try self.emit32(encR(0x33, dst, 0b101, rs1, rs2, 0x00));
    }

    pub fn andReg(self: *Assembler, dst: Reg, rs1: Reg, rs2: Reg) Error!void {
        try self.emit32(encR(0x33, dst, 0b111, rs1, rs2, 0x00));
    }

    pub fn lui(self: *Assembler, dst: Reg, imm20: u20) Error!void {
        try self.emit32(encU(0x37, dst, imm20));
    }

    /// Materialize any signed 32-bit value sign-extended into 64-bit `dst`.
    pub fn liSigned32(self: *Assembler, dst: Reg, val: i32) Error!void {
        if (val >= -2048 and val <= 2047) {
            try self.addi(dst, .zero, @intCast(val));
            return;
        }
        const hi: i64 = (@as(i64, val) + 0x800) >> 12;
        const lo: i64 = @as(i64, val) - (hi << 12);
        const hi20: u20 = @truncate(@as(u64, @bitCast(hi)));
        try self.lui(dst, hi20);
        if (lo != 0) try self.addiw(dst, dst, @intCast(lo));
    }

    /// Materialize any 64-bit value into `dst` (clobbers only `dst`, uses no temp!).
    pub fn movImm64(self: *Assembler, dst: Reg, val: u64) Error!void {
        const sval: i64 = @bitCast(val);
        if (sval >= std.math.minInt(i32) and sval <= std.math.maxInt(i32)) {
            try self.liSigned32(dst, @intCast(sval));
            return;
        }
        // Build 64-bit immediate in 4 signed 12-bit steps using wrapping subtraction
        // so all 2^64 values (including `maxInt(i64)`) materialize without overflow.
        const lo12: i64 = @as(i64, @as(i12, @bitCast(@as(u12, @truncate(val)))));
        const rem1: i64 = @as(i64, @bitCast(val -% @as(u64, @bitCast(lo12)))) >> 12;
        const mid12: i64 = @as(i64, @as(i12, @bitCast(@as(u12, @truncate(@as(u64, @bitCast(rem1)))))));
        const rem2: i64 = @as(i64, @bitCast(@as(u64, @bitCast(rem1)) -% @as(u64, @bitCast(mid12)))) >> 12;
        const hi12: i64 = @as(i64, @as(i12, @bitCast(@as(u12, @truncate(@as(u64, @bitCast(rem2)))))));
        const top: i64 = @as(i64, @bitCast(@as(u64, @bitCast(rem2)) -% @as(u64, @bitCast(hi12)))) >> 12;
        try self.liSigned32(dst, @intCast(top));
        try self.slli(dst, dst, 12);
        if (hi12 != 0) try self.addi(dst, dst, @intCast(hi12));
        try self.slli(dst, dst, 12);
        if (mid12 != 0) try self.addi(dst, dst, @intCast(mid12));
        try self.slli(dst, dst, 12);
        if (lo12 != 0) try self.addi(dst, dst, @intCast(lo12));
    }

    pub fn movImm32(self: *Assembler, dst: Reg, val: u32) Error!void {
        try self.movImm64(dst, val);
    }

    // --------------------------------------------------------- loads / stores

    fn resolveBase(self: *Assembler, base: Reg, disp: i32, scratch: Reg) Error!struct { b: Reg, off: i12 } {
        std.debug.assert(base != scratch);
        if (disp >= -2048 and disp <= 2047) {
            return .{ .b = base, .off = @intCast(disp) };
        }
        try self.liSigned32(scratch, disp);
        try self.add(scratch, base, scratch);
        return .{ .b = scratch, .off = 0 };
    }

    pub fn ld(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.resolveBase(base, disp, .t0);
        try self.emit32(encI(0x03, dst, 0b011, loc.b, loc.off));
    }

    pub fn lwu(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.resolveBase(base, disp, .t0);
        try self.emit32(encI(0x03, dst, 0b110, loc.b, loc.off));
    }

    pub fn lhu(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.resolveBase(base, disp, .t0);
        try self.emit32(encI(0x03, dst, 0b101, loc.b, loc.off));
    }

    pub fn lbu(self: *Assembler, dst: Reg, base: Reg, disp: i32) Error!void {
        const loc = try self.resolveBase(base, disp, .t0);
        try self.emit32(encI(0x03, dst, 0b100, loc.b, loc.off));
    }

    pub fn sd(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        const loc = try self.resolveBase(base, disp, .t0);
        try self.emit32(encS(0x23, 0b011, loc.b, src, loc.off));
    }

    pub fn sw(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        const loc = try self.resolveBase(base, disp, .t0);
        try self.emit32(encS(0x23, 0b010, loc.b, src, loc.off));
    }

    pub fn sb(self: *Assembler, base: Reg, disp: i32, src: Reg) Error!void {
        const loc = try self.resolveBase(base, disp, .t0);
        try self.emit32(encS(0x23, 0b000, loc.b, src, loc.off));
    }

    // --------------------------------------------------------- PC-relative & branches

    pub fn leaLabel(self: *Assembler, dst: Reg, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        // AUIPC dst, 0; ADDI dst, dst, 0
        try self.emit32(encU(0x17, dst, 0));
        try self.emit32(encI(0x13, dst, 0b000, dst, 0));
        try self.fixups.append(self.gpa, .{
            .kind = .auipc_addi_label,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    pub fn leaData(self: *Assembler, dst: Reg, data_id: DataId) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        try self.emit32(encU(0x17, dst, 0));
        try self.emit32(encI(0x13, dst, 0b000, dst, 0));
        try self.fixups.append(self.gpa, .{
            .kind = .auipc_addi_data,
            .patch_offset = patch_off,
            .target = @backingInt(data_id),
        });
    }

    pub fn j(self: *Assembler, label: Label) Error!void {
        const patch_off: u32 = @intCast(self.code.items.len);
        // JAL zero, target
        try self.emit32(0x6F);
        try self.fixups.append(self.gpa, .{
            .kind = .jal20,
            .patch_offset = patch_off,
            .target = @backingInt(label),
        });
    }

    /// Wide conditional branch (±1 MiB): `b<inv> rs1, rs2, +8; jal zero, label`.
    pub fn bCondWide(self: *Assembler, cc: BranchCond, rs1: Reg, rs2: Reg, label: Label) Error!void {
        try self.emit32(encB(@backingInt(cc.invert()), rs1, rs2, 8));
        try self.j(label);
    }

    pub fn jalr(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) Error!void {
        try self.emit32(encI(0x67, rd, 0b000, rs1, imm12));
    }

    pub fn jr(self: *Assembler, rs1: Reg) Error!void {
        try self.jalr(.zero, rs1, 0);
    }

    pub fn callReg(self: *Assembler, rs1: Reg) Error!void {
        try self.jalr(.ra, rs1, 0);
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "rv64_asm: encoding, 64-bit immediates and label/data patching (runs on every host)" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    const data_id = try a.addData(&[_]u8{ 0x10, 0x20, 0x30, 0x40 }, 16);
    const done = try a.newLabel();
    try a.emitProlog();
    try a.leaData(.a1, data_id);
    try a.movImm64(.a0, 0x0123_4567_89AB_CDEF);
    try a.movImm64(.a0, 42);
    try a.bCondWide(.ne, .a0, .zero, done);
    try a.movImm64(.a0, 99);
    a.bind(done);
    try a.emitEpilog();

    const code = try a.finalize();
    try testing.expect(code.len >= 64);
    // First instruction: `addi sp, sp, -64` = 0xFC010113.
    try testing.expectEqual(@as(u32, 0xFC01_0113), std.mem.readInt(u32, code[0..4], .little));

    if (comptime (build_options.enable_jit and builtin.cpu.arch == .riscv64 and code_memory.is_supported_os)) {
        const mem = try code_memory.allocExecutable(code);
        defer code_memory.freeExecutable(mem);
        const f: *const fn () callconv(.c) u64 = @ptrCast(mem.ptr);
        try testing.expectEqual(@as(u64, 42), f());
    }
}
