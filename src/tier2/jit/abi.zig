//! Runtime ABI context (`JitCtx`) and C-ABI helper routines for the Tier 2 JIT.
//!
//! Hot ASCII instructions run inline in generated x86-64 machine code with zero
//! calls out to Zig. Cold paths (UTF-8/UTF-16 multi-unit decoding, Unicode
//! properties/scripts, case-insensitive backreferences, stack growth, loop
//! guards, and LookLinear delegation) call `HelpersFor(Unit)` through the
//! platform C ABI (SysV on Linux/macOS, Win64 on Windows), passing `ctx` in
//! `ARG0` and keeping every helper to `<= 4` integer arguments.

const std = @import("std");
const types = @import("types.zig");
const opcodes = @import("../bytecode/opcodes.zig");
const format = @import("../bytecode/format.zig");
const program_mod = @import("../program.zig");
const core_mod = @import("../executor/core.zig");
const backtrack_mod = @import("../executor/backtrack.zig");
const properties = @import("unicode").properties;
const casefold = @import("unicode").casefold;
const word = @import("ir").word;
const CharSet = @import("ir").charset.CharSet;
const subject_mod = @import("subject");
const Subject = subject_mod.Subject;
const Decoded = subject_mod.Decoded;
const Mode = subject_mod.Mode;
const tier0 = @import("tier0");
const Budget = @import("utils").budget.Budget;

pub const NO_CAP = types.NO_CAP;
pub const JitCap = types.JitCap;
pub const JitTrail = types.JitTrail;
pub const JitChoice = types.JitChoice;
pub const ChoiceKind = types.ChoiceKind;
pub const JitStatus = types.JitStatus;
pub const JitErr = types.JitErr;

const Scratch = core_mod.Scratch;
const LoopState = core_mod.LoopState;
const ExecLimits = backtrack_mod.ExecLimits;
const LookMemo = backtrack_mod.LookMemo;
const LinearSite = program_mod.LinearSite;

const GUARD_SET_MIN: usize = 64;
const STRICT_LIMIT_THRESHOLD: usize = 64 * 1024;

/// Immutable per-execution view borrowed from `Matcher` for helper callbacks.
pub const RuntimeView = struct {
    bytecode: []const u8,
    charsets: []const CharSet,
    linear: []const LinearSite,
    linear_programs: []const tier0.Program,
    mode: Mode,
    word_fold: bool,
    limits: ExecLimits,
};

/// Stack-allocated execution context passed to the JIT entry point in `ARG0`
/// and pinned in `rbp` for the duration of the call. All hot fields reside in
/// `[0..120)` so x86-64 instructions use compact 1-byte signed displacements.
pub const JitCtx = extern struct {
    input_ptr: u64,
    input_len: u64,
    pos: u64,
    steps_left: u64,

    choices_ptr: [*]JitChoice,
    trail_ptr: [*]JitTrail,
    caps_ptr: [*]JitCap,
    look_evals_ptr: *u64,

    choices_len: u32,
    choices_limit: u32,
    trail_len: u32,
    trail_limit: u32,

    caps_len: u32,
    look_top: u32,
    guard_len: u32,
    pos_len: u32,

    caps_dirty: u32,
    err_code: u32,

    /// Start position of the current attempt (updated in-JIT during unanchored
    /// search loops; holds `slots[0]` on `matched` and current pos on `advance_slow`).
    start_pos: u64,
    /// Initial per-start-position step budget (`limits.max_steps` or `maxInt(u64)`).
    init_steps: u64,

    /// Scratch return slots populated by `consumeAllSlow` (`mark`, `last - 1` or `NO_CAP`).
    tmp0: u64,
    tmp1: u64,

    /// Non-zero when the JIT should drive the unanchored search loop itself.
    in_jit_search: u32,
    _pad0: u32 = 0,

    /// Cold Zig pointers (only accessed inside `HelpersFor`).
    scratch: *anyopaque,
    runtime: *const anyopaque,
    max_steps: u64,
    mode_u8: u8,
    word_fold: u8,
    _pad: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
};

comptime {
    std.debug.assert(@offsetOf(JitCtx, "in_jit_search") < 160);
}

pub inline fn getScratch(ctx: *const JitCtx) *Scratch {
    return @ptrCast(@alignCast(ctx.scratch));
}

pub inline fn getRuntime(ctx: *const JitCtx) *const RuntimeView {
    return @ptrCast(@alignCast(ctx.runtime));
}

pub fn computeLimits(ctx: *JitCtx, scratch: *const Scratch, rt: *const RuntimeView) void {
    const limit = rt.limits.max_backtrack_stack_bytes;
    const cap_c = scratch.jit_choices.capacity;
    const cap_t = scratch.jit_trail.capacity;
    if (limit == 0) {
        ctx.choices_limit = @intCast(@min(cap_c, std.math.maxInt(u32)));
        ctx.trail_limit = @intCast(@min(cap_t, std.math.maxInt(u32)));
        return;
    }
    // For small explicit stack-byte limits (e.g. hardening tests), route every
    // push through `growChoices`/`growTrail` for exact combined-stack accounting
    // without adding any instructions to the hot path for normal runs.
    if (limit < STRICT_LIMIT_THRESHOLD) {
        ctx.choices_limit = 0;
        ctx.trail_limit = 0;
        return;
    }
    const max_c = limit / @sizeOf(JitChoice);
    const max_t = limit / @sizeOf(JitTrail);
    ctx.choices_limit = @intCast(@min(cap_c, @min(max_c, std.math.maxInt(u32))));
    ctx.trail_limit = @intCast(@min(cap_t, @min(max_t, std.math.maxInt(u32))));
}

fn checkBytes(ctx: *const JitCtx, scratch: *const Scratch, rt: *const RuntimeView, extra_choices: usize, extra_trail: usize) bool {
    const limit = rt.limits.max_backtrack_stack_bytes;
    if (limit == 0) return true;
    const bytes = (@as(usize, ctx.choices_len) + extra_choices) * @sizeOf(JitChoice) +
        (@as(usize, ctx.trail_len) + extra_trail) * @sizeOf(JitTrail) +
        scratch.loop_guard.items.len * @sizeOf(LoopState) +
        scratch.guard_set.count * @sizeOf(LoopState) +
        scratch.positions.items.len * @sizeOf(usize);
    return bytes <= limit;
}

/// Truncate `scratch.loop_guard` and its `GuardSet` mirror down to height `h`.
pub fn truncateGuardsRaw(scratch: *Scratch, h: usize) void {
    const guards = scratch.loop_guard.items;
    if (h >= guards.len) return;
    if (guards.len > GUARD_SET_MIN) {
        if (h <= GUARD_SET_MIN) {
            scratch.guard_set.removeAll(guards);
        } else {
            var i = guards.len;
            while (i > h) {
                i -= 1;
                scratch.guard_set.removeNewest(guards[i]);
            }
        }
    }
    scratch.loop_guard.shrinkRetainingCapacity(h);
}

/// Shared unit-independent C-ABI helpers (stack growth, loop guards).
pub const SharedHelpers = struct {
    pub fn growChoices(ctx: *JitCtx) callconv(.c) u32 {
        const scratch = getScratch(ctx);
        const rt = getRuntime(ctx);
        scratch.positions.shrinkRetainingCapacity(ctx.pos_len);
        if (!checkBytes(ctx, scratch, rt, 1, 0)) {
            ctx.err_code = @backingInt(JitErr.backtrack_stack_exhausted);
            return 0;
        }
        const need: usize = @as(usize, ctx.choices_len) + 1;
        if (need > scratch.jit_choices.capacity) {
            scratch.jit_choices.items.len = ctx.choices_len;
            const new_cap = @max(@as(usize, 32), @max(need, scratch.jit_choices.capacity * 2));
            scratch.jit_choices.ensureTotalCapacity(scratch.gpa, new_cap) catch {
                ctx.err_code = @backingInt(JitErr.out_of_memory);
                return 0;
            };
            ctx.choices_ptr = scratch.jit_choices.items.ptr;
        }
        computeLimits(ctx, scratch, rt);
        return 1;
    }

    pub fn growTrail(ctx: *JitCtx) callconv(.c) u32 {
        const scratch = getScratch(ctx);
        const rt = getRuntime(ctx);
        scratch.positions.shrinkRetainingCapacity(ctx.pos_len);
        if (!checkBytes(ctx, scratch, rt, 0, 1)) {
            ctx.err_code = @backingInt(JitErr.backtrack_stack_exhausted);
            return 0;
        }
        const need: usize = @as(usize, ctx.trail_len) + 1;
        if (need > scratch.jit_trail.capacity) {
            scratch.jit_trail.items.len = ctx.trail_len;
            const new_cap = @max(@as(usize, 64), @max(need, scratch.jit_trail.capacity * 2));
            scratch.jit_trail.ensureTotalCapacity(scratch.gpa, new_cap) catch {
                ctx.err_code = @backingInt(JitErr.out_of_memory);
                return 0;
            };
            ctx.trail_ptr = scratch.jit_trail.items.ptr;
        }
        computeLimits(ctx, scratch, rt);
        return 1;
    }

    pub fn enterBackEdge(ctx: *JitCtx, target_pc: u32, pos: u64) callconv(.c) u32 {
        const scratch = getScratch(ctx);
        const rt = getRuntime(ctx);
        scratch.positions.shrinkRetainingCapacity(ctx.pos_len);

        const entry: LoopState = .{ .pc = target_pc, .pos = @intCast(pos) };
        const guards = scratch.loop_guard.items;
        const already = if (guards.len > GUARD_SET_MIN)
            scratch.guard_set.contains(entry)
        else blk: {
            for (guards) |g| if (g.pc == entry.pc and g.pos == entry.pos) break :blk true;
            break :blk false;
        };
        if (already) return 0;

        scratch.loop_guard.append(scratch.gpa, entry) catch {
            ctx.err_code = @backingInt(JitErr.out_of_memory);
            return 0;
        };
        const after = scratch.loop_guard.items;
        const mirrored = if (after.len == GUARD_SET_MIN + 1)
            scratch.guard_set.rebuild(scratch.gpa, after)
        else if (after.len > GUARD_SET_MIN + 1)
            scratch.guard_set.insert(scratch.gpa, entry, after)
        else {};
        mirrored catch {
            scratch.loop_guard.shrinkRetainingCapacity(after.len - 1);
            ctx.err_code = @backingInt(JitErr.out_of_memory);
            return 0;
        };
        ctx.guard_len = @intCast(scratch.loop_guard.items.len);
        if (!checkBytes(ctx, scratch, rt, 0, 0)) {
            ctx.err_code = @backingInt(JitErr.backtrack_stack_exhausted);
            return 0;
        }
        return 1;
    }

    pub fn truncateGuards(ctx: *JitCtx, h: u32) callconv(.c) void {
        const scratch = getScratch(ctx);
        truncateGuardsRaw(scratch, h);
        ctx.guard_len = @intCast(scratch.loop_guard.items.len);
    }

    pub fn popStarGreedyPos(ctx: *JitCtx) callconv(.c) u64 {
        const scratch = getScratch(ctx);
        const top = &ctx.choices_ptr[ctx.choices_len - 1];
        const idx: usize = @intCast(top.pos);
        scratch.positions.shrinkRetainingCapacity(idx + 1);
        ctx.pos_len = @intCast(idx + 1);
        const next_pos: u64 = scratch.positions.items[idx];
        if (idx > top.extra) {
            top.pos = idx - 1;
        } else {
            ctx.choices_len -= 1;
        }
        return next_pos;
    }
};

/// Monomorphized C-ABI helpers for `Unit = u8` (WTF-8) and `Unit = u16` (UTF-16).
pub fn HelpersFor(comptime Unit: type) type {
    comptime std.debug.assert(Unit == u8 or Unit == u16);
    return struct {
        inline fn inputSlice(ctx: *const JitCtx) []const Unit {
            if (ctx.input_len == 0) return &.{};
            const ptr: [*]const Unit = @ptrFromInt(ctx.input_ptr);
            return ptr[0..@intCast(ctx.input_len)];
        }

        inline fn subjectOf(input: []const Unit) Subject {
            return if (Unit == u8) .{ .wtf8 = input } else .{ .utf16 = input };
        }

        inline fn isSingle(u: Unit) bool {
            return if (Unit == u8) u < 0x80 else (u < 0xD800 or u > 0xDFFF);
        }

        inline fn decodeAt(input: []const Unit, mode: Mode, pos: usize) ?Decoded {
            if (pos < input.len and isSingle(input[pos])) return .{ .value = input[pos], .pos = pos + 1 };
            return subjectOf(input).decodeAt(mode, pos);
        }

        inline fn decodeBefore(input: []const Unit, mode: Mode, pos: usize) ?Decoded {
            if (pos > 0 and pos <= input.len and isSingle(input[pos - 1])) return .{ .value = input[pos - 1], .pos = pos - 1 };
            return subjectOf(input).decodeBefore(mode, pos);
        }

        inline fn isLineTerminator(c: u32) bool {
            return c == '\n' or c == '\r' or c == 0x2028 or c == 0x2029;
        }

        fn inBitTable(table: *const [32]u8, c: u32) bool {
            if (c > 0xFF) return false;
            return (table[c / 8] & (@as(u8, 1) << @as(u3, @intCast(c % 8)))) != 0;
        }

        fn charMatches(rt: *const RuntimeView, inst: format.Instruction, pc: usize, d: Decoded, ctx: *JitCtx) ?bool {
            const c = d.value;
            return switch (inst.opcode) {
                .CHAR32 => !d.invalid and c == inst.operands[0],
                .CHAR => !isLineTerminator(c),
                .CHAR_ANY => true,
                .CHAR_RANGE => c >= inst.operands[0] and c <= inst.operands[1],
                .CHAR_RANGE_INV => c < inst.operands[0] or c > inst.operands[1],
                .CHAR_CLASS, .CHAR_CLASS_INV => blk: {
                    if (pc + 33 > rt.bytecode.len) {
                        ctx.err_code = @backingInt(JitErr.unexpected_end_of_bytecode);
                        return null;
                    }
                    const in_class = inBitTable(rt.bytecode[pc + 1 ..][0..32], c);
                    break :blk if (inst.opcode == .CHAR_CLASS) in_class else !in_class;
                },
                else => unreachable,
            };
        }

        fn checkBackRefImpl(ctx: *JitCtx, rt: *const RuntimeView, input: []const Unit, pos: usize, group: usize, case_insensitive: bool) u64 {
            if (group >= ctx.caps_len) return NO_CAP;
            const cap = ctx.caps_ptr[group];
            if (!cap.isValid()) return pos;
            const cap_start: usize = @intCast(cap.start);
            const cap_end: usize = @intCast(cap.end);
            if (cap_end < cap_start) return pos;
            const cap_len = cap_end - cap_start;
            const subj = subjectOf(input);

            if (!case_insensitive) {
                if (pos + cap_len > input.len) return NO_CAP;
                var cap_pos = cap_start;
                var cur_pos = pos;
                while (cap_pos < cap_end) {
                    const ca = input[cap_pos];
                    if (isSingle(ca)) {
                        if (input[cur_pos] != ca) return NO_CAP;
                        cap_pos += 1;
                        cur_pos += 1;
                        continue;
                    }
                    const a = subj.decodeAt(.code_unit, cap_pos).?;
                    const b = subj.decodeAt(.code_unit, cur_pos) orelse return NO_CAP;
                    if (a.value != b.value or a.invalid != b.invalid or a.pos - cap_pos != b.pos - cur_pos) {
                        return NO_CAP;
                    }
                    cap_pos = a.pos;
                    cur_pos = b.pos;
                }
                return cur_pos;
            }

            const fold_mode: casefold.FoldMode = if (rt.mode == .code_point) .unicode else .legacy;
            var cap_pos = cap_start;
            var cur_pos = pos;
            while (cap_pos < cap_end) {
                const a = subj.decodeAt(rt.mode, cap_pos).?;
                const b = subj.decodeAt(rt.mode, cur_pos) orelse return NO_CAP;
                if (a.invalid != b.invalid or casefold.canonicalize(a.value, fold_mode) != casefold.canonicalize(b.value, fold_mode)) {
                    return NO_CAP;
                }
                cap_pos = a.pos;
                cur_pos = b.pos;
            }
            return cur_pos;
        }

        fn checkBackRefBackImpl(ctx: *JitCtx, rt: *const RuntimeView, input: []const Unit, pos: usize, group: usize, case_insensitive: bool) u64 {
            if (group >= ctx.caps_len) return NO_CAP;
            const cap = ctx.caps_ptr[group];
            if (!cap.isValid()) return pos;
            const cap_start: usize = @intCast(cap.start);
            const cap_end: usize = @intCast(cap.end);
            if (cap_end < cap_start) return pos;
            const decode_mode: Mode = if (case_insensitive) rt.mode else .code_unit;
            const fold_mode: casefold.FoldMode = if (rt.mode == .code_point) .unicode else .legacy;
            const subj = subjectOf(input);

            var cap_pos = cap_end;
            var cur_pos = pos;
            while (cap_pos > cap_start) {
                const a = subj.decodeBefore(decode_mode, cap_pos).?;
                const b = subj.decodeBefore(decode_mode, cur_pos) orelse return NO_CAP;
                const eq = if (case_insensitive)
                    casefold.canonicalize(a.value, fold_mode) == casefold.canonicalize(b.value, fold_mode)
                else
                    a.value == b.value;
                const same_len = case_insensitive or cap_pos - a.pos == cur_pos - b.pos;
                if (!eq or a.invalid != b.invalid or !same_len) return NO_CAP;
                cap_pos = a.pos;
                cur_pos = b.pos;
            }
            return cur_pos;
        }

        fn matchAtomImpl(ctx: *JitCtx, rt: *const RuntimeView, input: []const Unit, inst: format.Instruction, pc: usize, pos: usize) u64 {
            if (inst.opcode.isBackward()) {
                var f = inst;
                f.opcode = inst.opcode.forward();
                if (f.opcode == .BACK_REF or f.opcode == .BACK_REF_I) {
                    return checkBackRefBackImpl(ctx, rt, input, pos, f.operands[0], f.opcode == .BACK_REF_I);
                }
                if (f.opcode == .BYTE) {
                    if (Unit != u8 or pos == 0 or input[pos - 1] != f.operands[0]) return NO_CAP;
                    return pos - 1;
                }
                const d = decodeBefore(input, rt.mode, pos) orelse return NO_CAP;
                const matched = switch (f.opcode) {
                    .CHAR32, .CHAR, .CHAR_ANY, .CHAR_RANGE, .CHAR_RANGE_INV, .CHAR_CLASS, .CHAR_CLASS_INV => charMatches(rt, f, pc, d, ctx) orelse return NO_CAP,
                    .CHAR_SET, .CHAR_SET_INV => blk: {
                        const idx = f.operands[0];
                        if (idx >= rt.charsets.len) {
                            ctx.err_code = @backingInt(JitErr.invalid_charset);
                            return NO_CAP;
                        }
                        const in_set = rt.charsets[idx].contains(d.value);
                        break :blk if (f.opcode == .CHAR_SET_INV) !in_set else in_set;
                    },
                    .UNICODE_PROPERTY, .UNICODE_PROPERTY_INV => blk: {
                        if (pc + 2 > rt.bytecode.len) {
                            ctx.err_code = @backingInt(JitErr.unexpected_end_of_bytecode);
                            return NO_CAP;
                        }
                        const in_cat = properties.isInCategory(d.value, @fromBackingInt(@intCast(rt.bytecode[pc + 1])));
                        break :blk if (f.opcode == .UNICODE_PROPERTY_INV) !in_cat else in_cat;
                    },
                    .UNICODE_SCRIPT, .UNICODE_SCRIPT_INV => blk: {
                        if (pc + 2 > rt.bytecode.len) {
                            ctx.err_code = @backingInt(JitErr.unexpected_end_of_bytecode);
                            return NO_CAP;
                        }
                        const in_sc = properties.isInScript(d.value, rt.bytecode[pc + 1]);
                        break :blk if (f.opcode == .UNICODE_SCRIPT_INV) !in_sc else in_sc;
                    },
                    .UNICODE_SCRIPT_EXTENSIONS, .UNICODE_SCRIPT_EXTENSIONS_INV => blk: {
                        if (pc + 2 > rt.bytecode.len) {
                            ctx.err_code = @backingInt(JitErr.unexpected_end_of_bytecode);
                            return NO_CAP;
                        }
                        const in_scx = properties.isInScriptExtensions(d.value, rt.bytecode[pc + 1]);
                        break :blk if (f.opcode == .UNICODE_SCRIPT_EXTENSIONS_INV) !in_scx else in_scx;
                    },
                    else => false,
                };
                return if (matched) d.pos else NO_CAP;
            }

            switch (inst.opcode) {
                .BYTE => {
                    if (Unit != u8 or pos >= input.len or input[pos] != inst.operands[0]) return NO_CAP;
                    return pos + 1;
                },
                .CHAR32, .CHAR, .CHAR_ANY, .CHAR_RANGE, .CHAR_RANGE_INV, .CHAR_CLASS, .CHAR_CLASS_INV => {
                    const d = decodeAt(input, rt.mode, pos) orelse return NO_CAP;
                    const matched = charMatches(rt, inst, pc, d, ctx) orelse return NO_CAP;
                    return if (matched) d.pos else NO_CAP;
                },
                .CHAR_SET, .CHAR_SET_INV => {
                    const idx = inst.operands[0];
                    if (idx >= rt.charsets.len) {
                        ctx.err_code = @backingInt(JitErr.invalid_charset);
                        return NO_CAP;
                    }
                    const d = decodeAt(input, rt.mode, pos) orelse return NO_CAP;
                    const in_set = rt.charsets[idx].contains(d.value);
                    const matched = if (inst.opcode == .CHAR_SET_INV) !in_set else in_set;
                    return if (matched) d.pos else NO_CAP;
                },
                .UNICODE_PROPERTY, .UNICODE_PROPERTY_INV => {
                    if (pos >= input.len) return NO_CAP;
                    if (pc + 2 > rt.bytecode.len) {
                        ctx.err_code = @backingInt(JitErr.unexpected_end_of_bytecode);
                        return NO_CAP;
                    }
                    const d = decodeAt(input, rt.mode, pos) orelse return NO_CAP;
                    const in_cat = properties.isInCategory(d.value, @fromBackingInt(@intCast(rt.bytecode[pc + 1])));
                    const matched = if (inst.opcode == .UNICODE_PROPERTY_INV) !in_cat else in_cat;
                    return if (matched) d.pos else NO_CAP;
                },
                .UNICODE_SCRIPT, .UNICODE_SCRIPT_INV => {
                    if (pos >= input.len) return NO_CAP;
                    if (pc + 2 > rt.bytecode.len) {
                        ctx.err_code = @backingInt(JitErr.unexpected_end_of_bytecode);
                        return NO_CAP;
                    }
                    const d = decodeAt(input, rt.mode, pos) orelse return NO_CAP;
                    const in_sc = properties.isInScript(d.value, rt.bytecode[pc + 1]);
                    const matched = if (inst.opcode == .UNICODE_SCRIPT_INV) !in_sc else in_sc;
                    return if (matched) d.pos else NO_CAP;
                },
                .UNICODE_SCRIPT_EXTENSIONS, .UNICODE_SCRIPT_EXTENSIONS_INV => {
                    if (pos >= input.len) return NO_CAP;
                    if (pc + 2 > rt.bytecode.len) {
                        ctx.err_code = @backingInt(JitErr.unexpected_end_of_bytecode);
                        return NO_CAP;
                    }
                    const d = decodeAt(input, rt.mode, pos) orelse return NO_CAP;
                    const in_scx = properties.isInScriptExtensions(d.value, rt.bytecode[pc + 1]);
                    const matched = if (inst.opcode == .UNICODE_SCRIPT_EXTENSIONS_INV) !in_scx else in_scx;
                    return if (matched) d.pos else NO_CAP;
                },
                .BACK_REF, .BACK_REF_I => {
                    return checkBackRefImpl(ctx, rt, input, pos, inst.operands[0], inst.opcode == .BACK_REF_I);
                },
                else => return NO_CAP,
            }
        }

        pub fn matchSlowAtom(ctx: *JitCtx, pc: u32, pos: u64) callconv(.c) u64 {
            const rt = getRuntime(ctx);
            const inst = format.decodeInstruction(rt.bytecode, pc) catch |err| {
                ctx.err_code = switch (err) {
                    error.UnexpectedEndOfBytecode => @backingInt(JitErr.unexpected_end_of_bytecode),
                    error.UnknownOpcode => @backingInt(JitErr.unknown_opcode),
                };
                return NO_CAP;
            };
            return matchAtomImpl(ctx, rt, inputSlice(ctx), inst, pc, @intCast(pos));
        }

        pub fn checkBackRefSlow(ctx: *JitCtx, group: u32, pos: u64, case_insensitive: u32) callconv(.c) u64 {
            const rt = getRuntime(ctx);
            return checkBackRefImpl(ctx, rt, inputSlice(ctx), @intCast(pos), group, case_insensitive != 0);
        }

        /// `kind`: 0 = LINE_START, 1 = LINE_END, 2 = WORD_BOUNDARY, 3 = NOT_WORD_BOUNDARY,
        /// 4 = WORD_BOUNDARY_CI, 5 = NOT_WORD_BOUNDARY_CI.
        pub fn checkAssertionSlow(ctx: *JitCtx, kind: u32, pos_u64: u64) callconv(.c) u32 {
            const rt = getRuntime(ctx);
            const input = inputSlice(ctx);
            const pos: usize = @intCast(pos_u64);
            const ok: bool = switch (kind) {
                0 => pos == 0 or if (decodeBefore(input, rt.mode, pos)) |d| isLineTerminator(d.value) else false,
                1 => pos == input.len or if (decodeAt(input, rt.mode, pos)) |d| isLineTerminator(d.value) else false,
                2, 3, 4, 5 => blk: {
                    const extended = (kind >= 4) and rt.mode == .code_point;
                    const before = if (decodeBefore(input, rt.mode, pos)) |d| word.isWordChar(d.value, extended) else false;
                    const after = if (decodeAt(input, rt.mode, pos)) |d| word.isWordChar(d.value, extended) else false;
                    const is_wb = before != after;
                    break :blk if (kind == 2 or kind == 4) is_wb else !is_wb;
                },
                else => false,
            };
            return @intFromBool(ok);
        }

        pub fn charsBack(ctx: *JitCtx, pos_u64: u64, count: u32) callconv(.c) u64 {
            const rt = getRuntime(ctx);
            const input = inputSlice(ctx);
            var p: usize = @intCast(pos_u64);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                p = (decodeBefore(input, rt.mode, p) orelse return NO_CAP).pos;
            }
            return p;
        }

        /// Slow/non-ASCII `consumeAll` for greedy/possessive stars.
        /// `pc_and_flags`: low 32 bits = `pc_atom`, bit 32 = `is_possessive`,
        /// bit 33 = `has_ascii_prefix` (`start_pos..cur_pos` already matched as 1-unit ASCII).
        /// On greedy match with `last > mark`, sets `ctx.tmp0 = mark`, `ctx.tmp1 = last - 1`;
        /// otherwise sets `ctx.tmp1 = NO_CAP`. Returns final `end_pos` (or `NO_CAP` on error).
        pub fn consumeAllSlow(ctx: *JitCtx, pc_and_flags: u64, start_pos_u64: u64, cur_pos_u64: u64) callconv(.c) u64 {
            const scratch = getScratch(ctx);
            const rt = getRuntime(ctx);
            const input = inputSlice(ctx);
            const pc_atom: usize = @intCast(pc_and_flags & 0xFFFF_FFFF);
            const flags: u32 = @intCast(pc_and_flags >> 32);
            const is_possessive = (flags & 1) != 0;
            const has_ascii_prefix = (flags & 2) != 0;

            const inst = format.decodeInstruction(rt.bytecode, pc_atom) catch |err| {
                ctx.err_code = switch (err) {
                    error.UnexpectedEndOfBytecode => @backingInt(JitErr.unexpected_end_of_bytecode),
                    error.UnknownOpcode => @backingInt(JitErr.unknown_opcode),
                };
                return NO_CAP;
            };

            scratch.positions.shrinkRetainingCapacity(ctx.pos_len);
            const mark = scratch.positions.items.len;
            const start_pos: usize = @intCast(start_pos_u64);
            var at: usize = @intCast(cur_pos_u64);

            if (!is_possessive) {
                if (has_ascii_prefix) {
                    const count = at - start_pos + 1;
                    scratch.positions.ensureUnusedCapacity(scratch.gpa, count) catch {
                        ctx.err_code = @backingInt(JitErr.out_of_memory);
                        return NO_CAP;
                    };
                    var p = start_pos;
                    while (p <= at) : (p += 1) {
                        scratch.positions.appendAssumeCapacity(p);
                    }
                } else {
                    scratch.positions.append(scratch.gpa, start_pos) catch {
                        ctx.err_code = @backingInt(JitErr.out_of_memory);
                        return NO_CAP;
                    };
                }
            }

            const backward = inst.opcode.isBackward();
            while (if (backward) at > 0 else at < input.len) {
                const next = matchAtomImpl(ctx, rt, input, inst, pc_atom, at);
                if (ctx.err_code != 0) return NO_CAP;
                if (next == NO_CAP or next == at) break;
                at = @intCast(next);
                if (!is_possessive) {
                    scratch.positions.append(scratch.gpa, at) catch {
                        ctx.err_code = @backingInt(JitErr.out_of_memory);
                        return NO_CAP;
                    };
                }
            }

            ctx.pos_len = @intCast(scratch.positions.items.len);
            if (!is_possessive) {
                if (!checkBytes(ctx, scratch, rt, 0, 0)) {
                    ctx.err_code = @backingInt(JitErr.backtrack_stack_exhausted);
                    return NO_CAP;
                }
                const last = scratch.positions.items.len - 1;
                if (last > mark) {
                    ctx.tmp0 = mark;
                    ctx.tmp1 = last - 1;
                } else {
                    ctx.tmp1 = NO_CAP;
                }
            } else {
                ctx.tmp1 = NO_CAP;
            }
            return at;
        }

        pub fn starLazyStepSlow(ctx: *JitCtx, pc_atom: u32, pos_u64: u64) callconv(.c) u64 {
            const rt = getRuntime(ctx);
            const input = inputSlice(ctx);
            const pos: usize = @intCast(pos_u64);
            const inst = format.decodeInstruction(rt.bytecode, pc_atom) catch |err| {
                ctx.err_code = switch (err) {
                    error.UnexpectedEndOfBytecode => @backingInt(JitErr.unexpected_end_of_bytecode),
                    error.UnknownOpcode => @backingInt(JitErr.unknown_opcode),
                };
                return NO_CAP;
            };
            if (!inst.opcode.isBackward() and pos >= input.len) return NO_CAP;
            const end = matchAtomImpl(ctx, rt, input, inst, pc_atom, pos);
            if (ctx.err_code != 0) return NO_CAP;
            if (end == NO_CAP or end == pos) return NO_CAP;
            return end;
        }

        fn memoFor(scratch: *Scratch, rt: *const RuntimeView, input_len: usize, index: usize) !?*LookMemo {
            const bytes = input_len / 4 + 1;
            if (bytes > rt.limits.max_memo_bytes) return null;
            if (scratch.look_memo.items.len < rt.linear_programs.len) {
                try scratch.look_memo.appendNTimes(scratch.gpa, .{}, rt.linear_programs.len - scratch.look_memo.items.len);
            }
            const m = &scratch.look_memo.items[index];
            if (m.gen != scratch.look_gen) m.begin(scratch.look_gen);
            if (m.bits.items.len < bytes) {
                try m.bits.appendNTimes(scratch.gpa, 0, bytes - m.bits.items.len);
            }
            return m;
        }

        /// Delegated LookLinear check (T0 VM + LookMemo).
        /// Returns: 0 = not found, 1 = found, 2 = fallback to bytecode body, 3 = error (`ctx.err_code`).
        pub fn lookLinear(ctx: *JitCtx, site_idx: u32, pos_u64: u64) callconv(.c) u32 {
            const scratch = getScratch(ctx);
            const rt = getRuntime(ctx);
            const input = inputSlice(ctx);
            const pos: usize = @intCast(pos_u64);
            const site = rt.linear[site_idx];

            const memo = memoFor(scratch, rt, input.len, site.program) catch {
                ctx.err_code = @backingInt(JitErr.out_of_memory);
                return 3;
            };
            if (memo) |m| if (m.get(pos)) |found| {
                scratch.look_memo_hits += 1;
                return @intFromBool(found);
            };

            var budget: Budget = if (ctx.max_steps > 0) .init(@intCast(ctx.steps_left)) else .unlimited;
            const before = budget.remaining;
            const found = tier0.existsAnchoredMatch(
                &rt.linear_programs[site.program],
                subjectOf(input),
                rt.mode,
                pos,
                .forward,
                &scratch.look_vm,
                &budget,
            ) catch |err| switch (err) {
                error.OutOfMemory => {
                    ctx.err_code = @backingInt(JitErr.out_of_memory);
                    return 3;
                },
                error.StepLimitExceeded => {
                    ctx.err_code = @backingInt(JitErr.step_limit_exceeded);
                    return 3;
                },
                error.InvalidIndex, error.Unsupported => return 2,
            };

            if (ctx.max_steps > 0) {
                const spent = before - budget.remaining;
                ctx.steps_left = if (spent >= ctx.steps_left) 0 else ctx.steps_left - spent;
            }
            scratch.look_evals += 1;
            if (memo) |m| m.put(pos, found);
            return @intFromBool(found);
        }
    };
}
