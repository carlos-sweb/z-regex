//! The backtracker's compiled program (F2e: moved here from the compile
//! pipeline so the executor doesn't depend on it): bytecode plus the tables
//! it needs to run, as `compile()` returns it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const opcodes = @import("bytecode/opcodes.zig");
const Opcode = opcodes.Opcode;
const format_mod = @import("bytecode/format.zig");
const charset_mod = @import("ir").charset;
const Mode = @import("subject").Mode;
const tier0 = @import("tier0");
const prefilter_mod = @import("prefilter.zig");
const jit_t2 = @import("jit/root.zig");

pub const NamedGroup = format_mod.NamedGroup;
pub const CharSet = charset_mod.CharSet;
pub const T2Prefilter = prefilter_mod.T2Prefilter;

/// Pre-resolved star quantifier metadata for a `SPLIT*` instruction at `pc`
/// (Block 1 / B5), avoiding runtime `isStarQuantifier`/`isStarConsumePath`
/// bytecode decoding on every `SPLIT`.
pub const StarSplit = struct {
    pc: u32,
    pc_atom: u32,
    pc_rest: u32,
};

/// Pre-resolved closing `LOOKAHEAD_END` / `LOOKBEHIND_END` PC for a
/// lookaround header at `pc` (Block 1 / B5), avoiding runtime linear scans.
pub const LookEnd = struct {
    pc: u32,
    end: u32,
};

/// Pre-resolved side-table for `BacktrackerFor` (built in one linear pass over
/// `bytecode`, keeping `bytecode` bytes and `tests/snapshots/bytecode.txt` intact).
pub const BtMeta = struct {
    star_splits: []const StarSplit = &.{},
    look_ends: []const LookEnd = &.{},
    present: bool = false,

    pub fn deinit(self: BtMeta, allocator: Allocator) void {
        allocator.free(self.star_splits);
        allocator.free(self.look_ends);
    }
};

/// Compilation result
pub const CompileResult = struct {
    bytecode: []const u8,
    /// Owned copies of named-group name strings (see `NamedGroup`); empty for
    /// patterns with no named capture groups.
    named_groups: []const NamedGroup,
    /// Total number of capturing groups in the pattern (0 if none). Used to
    /// distinguish "group N doesn't exist in this pattern" from "group N
    /// exists but didn't participate in this match" -- e.g. for `$N`
    /// substitution in `Regex.replace`/`replaceAll`.
    group_count: u16,
    /// The CharSet table CHAR_SET/CHAR_SET_INV index into (F2b). Not part
    /// of the bytecode: the bytecode alone isn't executable, and isn't a
    /// stable serialization format (docs/REGEX_TIERS_PLAN.md, F2b).
    charsets: []const CharSet = &.{},
    /// What one character of the subject is (F3c): `code_point` when the
    /// pattern was compiled with `u` or `v`, `code_unit` otherwise. The
    /// matcher follows it from F3d; until then every pattern decodes code
    /// points, as before F3.
    mode: Mode = .code_unit,
    /// How many REPEAT_MARK marks the bytecode uses (F7a(4)): hidden slots
    /// the explicit-stack backtracker keeps after the capture groups.
    mark_count: u16 = 0,
    /// `i` together with `u`/`v`: `\b`/`\B` count the extended
    /// WordCharacters (`ir.word`, F5b).
    word_fold: bool = false,
    /// The lookarounds T0's VM answers (F6a, LookLinear; lookbehinds since
    /// B′): bodies without captures, backreferences or nested lookarounds
    /// that `tier0.check` takes. Sorted by `pc`. Empty unless the pattern runs on the
    /// backtracker (and `CompileOptions.t2_look_linear`).
    linear: []const LinearSite = &.{},
    /// Their programs: sites that are copies of one HIR node (an unrolled
    /// counted repeat) with the same flags share one.
    linear_programs: []const tier0.Program = &.{},
    /// Pre-resolved `SPLIT` star and lookaround-end side-tables (B5).
    bt_meta: BtMeta = .{},
    /// Start-position prefilter for unanchored backtracker searches (B5).
    prefilter: T2Prefilter = .none,
    /// Native x86-64 JIT code block (`u8` + `u16` entry points, J1), or null
    /// when disabled / unsupported / bytecode above JIT limits.
    jit: ?*const jit_t2.CompiledJit = null,
    allocator: Allocator,

    /// Free the compilation result
    pub fn deinit(self: CompileResult) void {
        if (self.jit) |j| j.destroy(self.allocator);
        self.bt_meta.deinit(self.allocator);
        for (self.named_groups) |ng| self.allocator.free(ng.name);
        self.allocator.free(self.named_groups);
        freeCharSets(self.allocator, self.charsets);
        for (self.linear_programs) |prog| prog.deinit(self.allocator);
        self.allocator.free(self.linear_programs);
        self.allocator.free(self.linear);
        self.allocator.free(self.bytecode);
    }
};

/// A lookaround whose body T0's VM answers: the LOOKAHEAD/LOOKBEHIND_FIXED
/// (or negative) at `pc`, its END at `end`, the body's program at
/// `linear_programs[program]` (a lookbehind's runs from `L` characters
/// back, B′).
pub const LinearSite = struct { pc: u32, end: u32, program: u32 };

/// The number of REPEAT_MARK marks in `bytecode`: one past the highest.
pub fn markSlotsIn(bytecode: []const u8) usize {
    var n: usize = 0;
    var pc: usize = 0;
    while (pc < bytecode.len) {
        const inst = format_mod.decodeInstruction(bytecode, pc) catch return n;
        if (inst.opcode == .REPEAT_MARK) n = @max(n, @as(usize, inst.operands[0]) + 1);
        pc += inst.size;
    }
    return n;
}

pub fn freeCharSets(allocator: Allocator, charsets: []const CharSet) void {
    for (charsets) |cs| cs.deinit(allocator);
    allocator.free(charsets);
}

fn isQuantifiableAtomOpcode(opcode: Opcode) bool {
    return switch (opcode) {
        .CHAR, .CHAR_ANY, .CHAR32, .BYTE, .CHAR_RANGE, .CHAR_RANGE_INV, .CHAR_CLASS, .CHAR_CLASS_INV, .CHAR_SET, .CHAR_SET_INV, .UNICODE_PROPERTY, .UNICODE_PROPERTY_INV, .UNICODE_SCRIPT, .UNICODE_SCRIPT_INV, .UNICODE_SCRIPT_EXTENSIONS, .UNICODE_SCRIPT_EXTENSIONS_INV, .BACK_REF, .BACK_REF_I, .CHAR_B, .CHAR32_B, .CHAR_RANGE_B, .CHAR_RANGE_INV_B, .CHAR_CLASS_B, .CHAR_CLASS_INV_B, .CHAR_ANY_B, .CHAR_SET_B, .CHAR_SET_INV_B, .UNICODE_PROPERTY_B, .UNICODE_PROPERTY_INV_B, .UNICODE_SCRIPT_B, .UNICODE_SCRIPT_INV_B, .UNICODE_SCRIPT_EXTENSIONS_B, .UNICODE_SCRIPT_EXTENSIONS_INV_B, .BYTE_B, .BACK_REF_B, .BACK_REF_I_B => true,
        else => false,
    };
}

fn isStarConsumePath(bytecode: []const u8, split_pc: usize, consume_pc: usize) bool {
    if (consume_pc >= bytecode.len) return false;
    const inst1 = format_mod.decodeInstruction(bytecode, consume_pc) catch return false;
    if (!isQuantifiableAtomOpcode(inst1.opcode)) return false;
    const next_pc = consume_pc + inst1.size;
    if (next_pc == split_pc) return true;
    if (next_pc >= bytecode.len) return false;
    const inst2 = format_mod.decodeInstruction(bytecode, next_pc) catch return false;
    if (inst2.opcode != .GOTO) return false;
    const goto_offset: i32 = @bitCast(inst2.operands[0]);
    const target_pc: i64 = @as(i64, @intCast(next_pc)) + goto_offset;
    return target_pc == @as(i64, @intCast(split_pc));
}

fn jumpTarget(pc: usize, operand: u32) usize {
    const offset: i32 = @bitCast(operand);
    return @intCast(@as(i64, @intCast(pc)) + offset);
}

/// Build `BtMeta` (`star_splits` and `look_ends`, both sorted by `pc`) in one
/// linear pass over `bytecode`.
pub fn buildMeta(allocator: Allocator, bytecode: []const u8) Allocator.Error!BtMeta {
    var stars: std.ArrayListUnmanaged(StarSplit) = .empty;
    errdefer stars.deinit(allocator);
    var looks: std.ArrayListUnmanaged(LookEnd) = .empty;
    errdefer looks.deinit(allocator);
    // Open lookaround stacks: separate for lookahead and lookbehind (matching
    // `core.findLookEnd`'s nesting rules). Stores index into `looks`.
    var open_la: std.ArrayListUnmanaged(usize) = .empty;
    defer open_la.deinit(allocator);
    var open_lb: std.ArrayListUnmanaged(usize) = .empty;
    defer open_lb.deinit(allocator);

    var pc: usize = 0;
    while (pc < bytecode.len) {
        const inst = format_mod.decodeInstruction(bytecode, pc) catch break;
        const next = pc + inst.size;
        switch (inst.opcode) {
            .SPLIT, .SPLIT_GREEDY, .SPLIT_LAZY, .SPLIT_POSSESSIVE => {
                const pc1 = if (inst.operands[0] == 0) next else jumpTarget(pc, inst.operands[0]);
                const pc2 = if (inst.operands[1] == 0) next else jumpTarget(pc, inst.operands[1]);
                if (isStarConsumePath(bytecode, pc, pc1)) {
                    try stars.append(allocator, .{ .pc = @intCast(pc), .pc_atom = @intCast(pc1), .pc_rest = @intCast(pc2) });
                } else if (isStarConsumePath(bytecode, pc, pc2)) {
                    try stars.append(allocator, .{ .pc = @intCast(pc), .pc_atom = @intCast(pc2), .pc_rest = @intCast(pc1) });
                }
            },
            .LOOKAHEAD, .NEGATIVE_LOOKAHEAD => {
                const idx = looks.items.len;
                try looks.append(allocator, .{ .pc = @intCast(pc), .end = std.math.maxInt(u32) });
                try open_la.append(allocator, idx);
            },
            .LOOKAHEAD_END => {
                if (open_la.pop()) |idx| looks.items[idx].end = @intCast(pc);
            },
            .LOOKBEHIND, .NEGATIVE_LOOKBEHIND, .LOOKBEHIND_FIXED, .NEGATIVE_LOOKBEHIND_FIXED => {
                const idx = looks.items.len;
                try looks.append(allocator, .{ .pc = @intCast(pc), .end = std.math.maxInt(u32) });
                try open_lb.append(allocator, idx);
            },
            .LOOKBEHIND_END => {
                if (open_lb.pop()) |idx| looks.items[idx].end = @intCast(pc);
            },
            else => {},
        }
        pc = next;
    }

    const star_owned = try stars.toOwnedSlice(allocator);
    errdefer allocator.free(star_owned);
    const look_owned = try looks.toOwnedSlice(allocator);
    return .{
        .star_splits = star_owned,
        .look_ends = look_owned,
        .present = true,
    };
}
