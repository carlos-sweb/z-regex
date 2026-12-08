//! Portable native JIT compiler for Tier 2 backtracker bytecode across all 3 ISAs:
//! `x86_64`, `aarch64`, and `riscv64` via `jit.MasmFor(backend)`.
//!
//! Emits BOTH `entry_u8` (WTF-8, scale x1) and `entry_u16` (UTF-16, scale x2)
//! via `comptime Unit: type` into a SINGLE `code_memory.CodeAllocation` sharing
//! one deduplicated inline 32-byte ASCII bitmap data pool.
//!
//! Logical register convention inside generated code (`jit.masm.Reg`):
//! - `r_ctx`: `ctx: *abi.JitCtx` (pinned, callee-saved)
//! - `r_in`: `input_ptr` (`[*]const Unit`, pinned, callee-saved)
//! - `r_pos`: `pos` (current unit index, `0..input_len`, callee-saved)
//! - `r_steps`: `steps_left` (remaining step budget; `maxInt(u64)` if unlimited)
//! - `r_len`: `input_len` (pinned, callee-saved)
//! - `r_save`: callee-saved scratch (survives C-ABI helper calls)
//! - `t0..t6`: caller-saved scratch (`t0` is C-ABI return register)

const std = @import("std");
const jit = @import("jit");
const masm_mod = jit.masm;
const code_memory = jit.code_memory;
const Backend = jit.Backend;
const Reg = masm_mod.Reg;
const CArg = masm_mod.CArg;

const abi = @import("abi.zig");
const types = @import("types.zig");
const opcodes = @import("../bytecode/opcodes.zig");
const Opcode = opcodes.Opcode;
const format = @import("../bytecode/format.zig");
const program_mod = @import("../program.zig");
const BtMeta = program_mod.BtMeta;
const StarSplit = program_mod.StarSplit;
const LookEnd = program_mod.LookEnd;
const LinearSite = program_mod.LinearSite;
const Mode = @import("subject").Mode;

pub const EntryFn = *const fn (*abi.JitCtx) callconv(.c) u32;

/// Maximum bytecode length compiled to native code; giant generated patterns
/// fall back cleanly to the bytecode interpreter.
const MAX_JIT_BYTECODE_BYTES: usize = 32 * 1024;
const MAX_JIT_CODE_BYTES: usize = 256 * 1024;
const INVALID_IDX: u32 = std.math.maxInt(u32);

/// Compiled native code block owning both WTF-8 (`u8`) and UTF-16 (`u16`)
/// entry points in a single W^X executable allocation.
pub const CompiledJit = struct {
    mem: code_memory.CodeAllocation,
    entry_u8_off: u32,
    entry_u16_off: u32,

    pub inline fn entryFor(self: *const CompiledJit, comptime Unit: type) EntryFn {
        const off = if (Unit == u8) self.entry_u8_off else self.entry_u16_off;
        return @ptrCast(@alignCast(self.mem.ptr + off));
    }

    pub fn destroy(self: *const CompiledJit, allocator: std.mem.Allocator) void {
        code_memory.freeExecutable(self.mem);
        allocator.destroy(self);
    }
};

// `JitCtx` field offsets (all hot fields < 128 -> 1-byte signed displacements on x86-64).
const OFF_INPUT_PTR: i32 = @offsetOf(abi.JitCtx, "input_ptr");
const OFF_INPUT_LEN: i32 = @offsetOf(abi.JitCtx, "input_len");
const OFF_POS: i32 = @offsetOf(abi.JitCtx, "pos");
const OFF_STEPS_LEFT: i32 = @offsetOf(abi.JitCtx, "steps_left");
const OFF_CHOICES_PTR: i32 = @offsetOf(abi.JitCtx, "choices_ptr");
const OFF_TRAIL_PTR: i32 = @offsetOf(abi.JitCtx, "trail_ptr");
const OFF_CAPS_PTR: i32 = @offsetOf(abi.JitCtx, "caps_ptr");
const OFF_LOOK_EVALS_PTR: i32 = @offsetOf(abi.JitCtx, "look_evals_ptr");
const OFF_CHOICES_LEN: i32 = @offsetOf(abi.JitCtx, "choices_len");
const OFF_CHOICES_LIMIT: i32 = @offsetOf(abi.JitCtx, "choices_limit");
const OFF_TRAIL_LEN: i32 = @offsetOf(abi.JitCtx, "trail_len");
const OFF_TRAIL_LIMIT: i32 = @offsetOf(abi.JitCtx, "trail_limit");
const OFF_LOOK_TOP: i32 = @offsetOf(abi.JitCtx, "look_top");
const OFF_GUARD_LEN: i32 = @offsetOf(abi.JitCtx, "guard_len");
const OFF_POS_LEN: i32 = @offsetOf(abi.JitCtx, "pos_len");
const OFF_CAPS_DIRTY: i32 = @offsetOf(abi.JitCtx, "caps_dirty");
const OFF_ERR_CODE: i32 = @offsetOf(abi.JitCtx, "err_code");
const OFF_START_POS: i32 = @offsetOf(abi.JitCtx, "start_pos");
const OFF_INIT_STEPS: i32 = @offsetOf(abi.JitCtx, "init_steps");
const OFF_TMP0: i32 = @offsetOf(abi.JitCtx, "tmp0");
const OFF_TMP1: i32 = @offsetOf(abi.JitCtx, "tmp1");
const OFF_IN_JIT_SEARCH: i32 = @offsetOf(abi.JitCtx, "in_jit_search");

// `JitChoice` field offsets.
const CH_TARGET: i32 = @offsetOf(types.JitChoice, "target_addr");
const CH_POS: i32 = @offsetOf(types.JitChoice, "pos");
const CH_EXTRA: i32 = @offsetOf(types.JitChoice, "extra");
const CH_TRAIL_H: i32 = @offsetOf(types.JitChoice, "trail_h");
const CH_GUARD_H: i32 = @offsetOf(types.JitChoice, "guard_h");
const CH_POS_H: i32 = @offsetOf(types.JitChoice, "pos_h");
const CH_LOOK_TOP: i32 = @offsetOf(types.JitChoice, "look_top");
const CH_KIND: i32 = @offsetOf(types.JitChoice, "kind");
const CH_FLAGS: i32 = @offsetOf(types.JitChoice, "flags");
const CH_AUX_U32: i32 = @offsetOf(types.JitChoice, "aux_u32");

// `JitTrail` field offsets.
const TR_SLOT: i32 = @offsetOf(types.JitTrail, "slot");
const TR_PREV_START: i32 = @offsetOf(types.JitTrail, "prev_start");
const TR_PREV_END: i32 = @offsetOf(types.JitTrail, "prev_end");

// `JitCap` field offsets.
const CAP_START: i32 = @offsetOf(types.JitCap, "start");
const CAP_END: i32 = @offsetOf(types.JitCap, "end");

/// Standard ASCII `\w` (`[0-9A-Za-z_]`) 32-byte bitmap for `\b`/`\B`.
const ASCII_WORD_BITMAP: [32]u8 = blk: {
    var tbl: [32]u8 = @splat(0);
    for (0..128) |c| {
        const is_w = (c >= '0' and c <= '9') or (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_';
        if (is_w) tbl[c >> 3] |= @as(u8, 1) << @as(u3, @truncate(c & 7));
    }
    break :blk tbl;
};

pub const CompileInput = struct {
    bytecode: []const u8,
    bt_meta: BtMeta,
    linear: []const LinearSite,
    capture_slots: usize,
    mark_slots: usize,
    mode: Mode,
    word_fold: bool,
    prefilter: *const program_mod.T2Prefilter,
};

/// Compile Tier 2 bytecode to native machine code (`u8` + `u16` entry points)
/// for the active host ISA (`x86_64`, `aarch64`, or `riscv64`).
/// Returns `null` when JIT is disabled, unsupported on this target, or the
/// bytecode exceeds JIT bounds / contains malformed opcodes (clean fallback).
pub noinline fn compile(allocator: std.mem.Allocator, input: *const CompileInput) std.mem.Allocator.Error!?*const CompiledJit {
    if (!comptime jit.enabled) return null;
    const raw = (try compileForBackend(jit.host_backend, allocator, input)) orelse return null;
    defer allocator.free(raw.code);

    const mem = code_memory.allocExecutable(raw.code) catch return null;
    errdefer code_memory.freeExecutable(mem);

    const compiled = try allocator.create(CompiledJit);
    compiled.* = .{
        .mem = mem,
        .entry_u8_off = raw.entry_u8_off,
        .entry_u16_off = raw.entry_u16_off,
    };
    return compiled;
}

const RawCompiled = struct {
    code: []u8,
    entry_u8_off: u32,
    entry_u16_off: u32,
};

/// Compile bytecode to raw machine code bytes for any `Backend` (used by
/// `compile` for `host_backend`, and by cross-ISA unit tests for all 3 ISAs).
fn compileForBackend(comptime backend: Backend, allocator: std.mem.Allocator, input: *const CompileInput) std.mem.Allocator.Error!?RawCompiled {
    if (input.bytecode.len == 0 or input.bytecode.len > MAX_JIT_BYTECODE_BYTES) return null;
    if (!input.bt_meta.present) return null;

    const M = jit.MasmFor(backend);
    var m = M.init(allocator);
    defer m.deinit();
    m.setMaxCodeBytes(MAX_JIT_CODE_BYTES);

    var inst_pcs: std.ArrayListUnmanaged(u32) = .empty;
    defer inst_pcs.deinit(allocator);
    try inst_pcs.ensureTotalCapacity(allocator, @max(@as(usize, 16), input.bytecode.len / 2));
    const pc_to_idx = try allocator.alloc(u32, input.bytecode.len + 1);
    defer allocator.free(pc_to_idx);
    @memset(pc_to_idx, INVALID_IDX);

    var scan_pc: usize = 0;
    while (scan_pc < input.bytecode.len) {
        const inst = format.decodeInstruction(input.bytecode, scan_pc) catch return null;
        if (inst.opcode.category() == .unknown) return null;
        const idx: u32 = @intCast(inst_pcs.items.len);
        pc_to_idx[scan_pc] = idx;
        try inst_pcs.append(allocator, @intCast(scan_pc));
        scan_pc += inst.size;
    }
    if (scan_pc != input.bytecode.len) return null;
    pc_to_idx[input.bytecode.len] = @intCast(inst_pcs.items.len);

    const est_insts = inst_pcs.items.len;
    const est_code = @min(MAX_JIT_CODE_BYTES, est_insts * 64 + 2048);
    try m.reserve(est_code, est_insts * 4 + 64, est_insts * 6 + 96);

    const entry_u8_off = m.offset();
    const ok_u8 = Emitter(backend).emitUnit(u8, allocator, &m, input, inst_pcs.items, pc_to_idx) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!ok_u8) return null;

    m.alignCode(16) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const entry_u16_off = m.offset();
    const ok_u16 = Emitter(backend).emitUnit(u16, allocator, &m, input, inst_pcs.items, pc_to_idx) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!ok_u16) return null;

    const code = m.finalize() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return .{
        .code = try allocator.dupe(u8, code),
        .entry_u8_off = entry_u8_off,
        .entry_u16_off = entry_u16_off,
    };
}

const AutoPossessiveKind = enum { none, match_follow, disjoint_follow };

fn Emitter(comptime backend: Backend) type {
    const M = jit.MasmFor(backend);
    const Label = M.Label;
    const DataId = M.DataId;

    const LazyStubSpec = struct {
        stub_label: Label,
        pc_atom: u32,
        rest_label: Label,
        skip_until_ascii: ?u8 = null,
    };

    const AsciiAtomKind = union(enum) {
        char32: u8,
        range: struct { lo: u8, hi: u8 },
        class_bmp: DataId,
    };

    const DotStarLookahead = struct {
        dot_all: bool,
        atom: AsciiAtomKind,
    };

    const EmitCtx = struct {
        allocator: std.mem.Allocator,
        m: *M,
        input: *const CompileInput,
        pc_to_idx: []const u32,
        labels: []const Label,
        total_cap_slots: usize,

        match_exit: Label,
        no_match_exit: Label,
        step_limit_exit: Label,
        err_exit: Label,
        backtrack_dispatch: Label,
        backtrack_loop: Label,
        lazy_slow: Label,
        lazy_pop: Label,
        lookahead_end_stub: Label,
        lookbehind_end_stub: Label,

        lazy_stubs: std.ArrayListUnmanaged(LazyStubSpec) = .empty,
        word_bmp_id: ?DataId = null,
        seen_top_branch: bool = false,
        look_depth: usize = 0,
    };

    return struct {
        noinline fn emitUnit(
            comptime Unit: type,
            allocator: std.mem.Allocator,
            m: *M,
            input: *const CompileInput,
            inst_pcs: []const u32,
            pc_to_idx: []const u32,
        ) masm_mod.Error!bool {
            const labels = try allocator.alloc(Label, inst_pcs.len + 1);
            defer allocator.free(labels);
            for (labels) |*l| l.* = try m.newLabel();

            var ctx: EmitCtx = .{
                .allocator = allocator,
                .m = m,
                .input = input,
                .pc_to_idx = pc_to_idx,
                .labels = labels,
                .total_cap_slots = input.capture_slots + input.mark_slots,
                .match_exit = try m.newLabel(),
                .no_match_exit = try m.newLabel(),
                .step_limit_exit = try m.newLabel(),
                .err_exit = try m.newLabel(),
                .backtrack_dispatch = try m.newLabel(),
                .backtrack_loop = try m.newLabel(),
                .lazy_slow = try m.newLabel(),
                .lazy_pop = try m.newLabel(),
                .lookahead_end_stub = try m.newLabel(),
                .lookbehind_end_stub = try m.newLabel(),
            };
            defer ctx.lazy_stubs.deinit(allocator);

            try emitProlog(m);

            for (inst_pcs, 0..) |pc_u32, idx| {
                m.bind(labels[idx]);
                const inst = format.decodeInstruction(input.bytecode, pc_u32) catch return false;
                if (!try emitInstruction(Unit, &ctx, pc_u32, inst)) return false;
            }

            // Sentinel label (`pc == bytecode.len`): fall through to backtrack.
            m.bind(labels[inst_pcs.len]);
            try m.jmp(ctx.backtrack_dispatch);

            if (!try emitLazyStubs(Unit, &ctx)) return false;
            try emitLookEndStubs(&ctx);
            try emitBacktrackStub(Unit, &ctx);
            try emitExitStubs(Unit, &ctx);

            return true;
        }

        noinline fn emitProlog(m: *M) masm_mod.Error!void {
            try m.emitProlog();
            try m.movFromArg0(.r_ctx);
            try m.load64(.r_in, .r_ctx, OFF_INPUT_PTR);
            try m.load64(.r_len, .r_ctx, OFF_INPUT_LEN);
            try m.load64(.r_pos, .r_ctx, OFF_POS);
            try m.load64(.r_steps, .r_ctx, OFF_STEPS_LEFT);
        }

        noinline fn emitInstruction(comptime Unit: type, ctx: *EmitCtx, pc_u32: u32, inst: format.Instruction) masm_mod.Error!bool {
            const m = ctx.m;
            switch (inst.opcode) {
                .MATCH => {
                    try m.jmp(ctx.match_exit);
                    return true;
                },
                .CHAR32, .CHAR, .CHAR_ANY, .CHAR_RANGE, .CHAR_RANGE_INV, .CHAR_CLASS, .CHAR_CLASS_INV, .CHAR32_B => {
                    return emitCharOp(Unit, ctx, pc_u32, inst);
                },
                .BYTE, .CHAR_SET, .CHAR_SET_INV, .UNICODE_PROPERTY, .UNICODE_PROPERTY_INV, .UNICODE_SCRIPT, .UNICODE_SCRIPT_INV, .UNICODE_SCRIPT_EXTENSIONS, .UNICODE_SCRIPT_EXTENSIONS_INV, .CHAR_B, .CHAR_RANGE_B, .CHAR_RANGE_INV_B, .CHAR_CLASS_B, .CHAR_CLASS_INV_B, .CHAR_ANY_B, .CHAR_SET_B, .CHAR_SET_INV_B, .UNICODE_PROPERTY_B, .UNICODE_PROPERTY_INV_B, .UNICODE_SCRIPT_B, .UNICODE_SCRIPT_INV_B, .UNICODE_SCRIPT_EXTENSIONS_B, .UNICODE_SCRIPT_EXTENSIONS_INV_B, .BYTE_B, .BACK_REF_B, .BACK_REF_I_B => {
                    try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                    return true;
                },
                .BACK_REF, .BACK_REF_I => {
                    try emitBackRefOp(Unit, ctx, inst);
                    return true;
                },
                .SAVE_START, .SAVE_END, .CLEAR_CAPTURE, .REPEAT_MARK, .REPEAT_CHECK => {
                    return emitCaptureOp(ctx, inst);
                },
                .STRING_START, .STRING_END, .LINE_START, .LINE_END, .WORD_BOUNDARY, .NOT_WORD_BOUNDARY, .WORD_BOUNDARY_CI, .NOT_WORD_BOUNDARY_CI => {
                    try emitAssertionOp(Unit, ctx, inst.opcode);
                    return true;
                },
                .GOTO => return emitGotoOp(ctx, pc_u32, inst),
                .SPLIT, .SPLIT_GREEDY, .SPLIT_LAZY, .SPLIT_POSSESSIVE => return emitSplitOp(Unit, ctx, pc_u32, inst),
                .LOOKAHEAD, .NEGATIVE_LOOKAHEAD, .LOOKBEHIND_FIXED, .NEGATIVE_LOOKBEHIND_FIXED, .LOOKBEHIND, .NEGATIVE_LOOKBEHIND, .LOOKAHEAD_END, .LOOKBEHIND_END => {
                    return emitLookOp(Unit, ctx, pc_u32, inst);
                },
                .SAVE_START_NAMED, .SAVE_END_NAMED, .PUSH_POS, .CHECK_POS => {
                    try m.jmp(ctx.backtrack_dispatch);
                    return true;
                },
                else => return false,
            }
        }

        noinline fn emitCharOp(comptime Unit: type, ctx: *EmitCtx, pc_u32: u32, inst: format.Instruction) masm_mod.Error!bool {
            const m = ctx.m;
            const pc: usize = pc_u32;
            switch (inst.opcode) {
                .CHAR32 => {
                    const expected = inst.operands[0];
                    const fast_limit: u32 = if (Unit == u8) 0x80 else 0xD800;
                    if (expected < fast_limit) {
                        try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.backtrack_dispatch);
                        try m.branchCmpUnitImm(Unit, .r_in, .r_pos, 0, @intCast(expected), false, ctx.backtrack_dispatch);
                        try m.addImm64(.r_pos, 1);
                    } else {
                        try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                    }
                },
                .CHAR => {
                    const slow_lbl = try m.newLabel();
                    const done_lbl = try m.newLabel();
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.backtrack_dispatch);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                    try m.branchCmpImm32(.eq, .t0, '\n', ctx.backtrack_dispatch);
                    try m.branchCmpImm32(.eq, .t0, '\r', ctx.backtrack_dispatch);
                    try m.addImm64(.r_pos, 1);
                    try m.jmp(done_lbl);
                    m.bind(slow_lbl);
                    try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                    m.bind(done_lbl);
                },
                .CHAR_ANY => {
                    const slow_lbl = try m.newLabel();
                    const done_lbl = try m.newLabel();
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.backtrack_dispatch);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    const fast_limit: u32 = if (Unit == u8) 0x80 else 0xD800;
                    try m.branchCmpImm32(.u_ge, .t0, fast_limit, slow_lbl);
                    try m.addImm64(.r_pos, 1);
                    try m.jmp(done_lbl);
                    m.bind(slow_lbl);
                    try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                    m.bind(done_lbl);
                },
                .CHAR_RANGE => {
                    const lo = inst.operands[0];
                    const hi = inst.operands[1];
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.backtrack_dispatch);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    if (hi < 0x80) {
                        if (lo > 0) try m.sub32Imm(.t0, lo);
                        try m.branchCmpImm32(.u_gt, .t0, hi - lo, ctx.backtrack_dispatch);
                        try m.addImm64(.r_pos, 1);
                    } else {
                        const slow_lbl = try m.newLabel();
                        const done_lbl = try m.newLabel();
                        try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                        if (lo < 0x80) {
                            if (lo > 0) try m.sub32Imm(.t0, lo);
                            try m.branchCmpImm32(.u_gt, .t0, @min(hi, 0x7F) - lo, ctx.backtrack_dispatch);
                            try m.addImm64(.r_pos, 1);
                            try m.jmp(done_lbl);
                        } else {
                            try m.jmp(ctx.backtrack_dispatch);
                        }
                        m.bind(slow_lbl);
                        try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                        m.bind(done_lbl);
                    }
                },
                .CHAR_RANGE_INV => {
                    const lo = inst.operands[0];
                    const hi = inst.operands[1];
                    const slow_lbl = try m.newLabel();
                    const done_lbl = try m.newLabel();
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.backtrack_dispatch);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                    if (lo < 0x80) {
                        if (lo > 0) try m.sub32Imm(.t0, lo);
                        try m.branchCmpImm32(.u_le, .t0, @min(hi, 0x7F) - lo, ctx.backtrack_dispatch);
                    }
                    try m.addImm64(.r_pos, 1);
                    try m.jmp(done_lbl);
                    m.bind(slow_lbl);
                    try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                    m.bind(done_lbl);
                },
                .CHAR_CLASS => {
                    if (pc + 33 > ctx.input.bytecode.len) return false;
                    const table = ctx.input.bytecode[pc + 1 ..][0..32];
                    const ascii_only = isAsciiOnlyBitmap(table);
                    const bmp_id = try m.addData(table, 16);
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.backtrack_dispatch);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    if (ascii_only) {
                        try m.branchCmpImm32(.u_ge, .t0, 128, ctx.backtrack_dispatch);
                        try m.branchBitTestData(bmp_id, .t0, false, ctx.backtrack_dispatch);
                        try m.addImm64(.r_pos, 1);
                    } else {
                        const slow_lbl = try m.newLabel();
                        const done_lbl = try m.newLabel();
                        try m.branchCmpImm32(.u_ge, .t0, 128, slow_lbl);
                        try m.branchBitTestData(bmp_id, .t0, false, ctx.backtrack_dispatch);
                        try m.addImm64(.r_pos, 1);
                        try m.jmp(done_lbl);
                        m.bind(slow_lbl);
                        try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                        m.bind(done_lbl);
                    }
                },
                .CHAR_CLASS_INV => {
                    if (pc + 33 > ctx.input.bytecode.len) return false;
                    const table = ctx.input.bytecode[pc + 1 ..][0..32];
                    const bmp_id = try m.addData(table, 16);
                    const slow_lbl = try m.newLabel();
                    const done_lbl = try m.newLabel();
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.backtrack_dispatch);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    try m.branchCmpImm32(.u_ge, .t0, 128, slow_lbl);
                    try m.branchBitTestData(bmp_id, .t0, true, ctx.backtrack_dispatch);
                    try m.addImm64(.r_pos, 1);
                    try m.jmp(done_lbl);
                    m.bind(slow_lbl);
                    try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                    m.bind(done_lbl);
                },
                .CHAR32_B => {
                    const expected = inst.operands[0];
                    if (expected < 0x80) {
                        try m.branchTestZero64(.r_pos, ctx.backtrack_dispatch);
                        const neg_scale: i32 = if (Unit == u8) -1 else -2;
                        try m.branchCmpUnitImm(Unit, .r_in, .r_pos, neg_scale, @intCast(expected), false, ctx.backtrack_dispatch);
                        try m.subImm64(.r_pos, 1);
                    } else {
                        try emitSlowAtomCall(Unit, m, pc_u32, ctx.backtrack_dispatch, ctx.err_exit);
                    }
                },
                else => unreachable,
            }
            return true;
        }

        noinline fn emitBackRefOp(comptime Unit: type, ctx: *EmitCtx, inst: format.Instruction) masm_mod.Error!void {
            const m = ctx.m;
            const H = abi.HelpersFor(Unit);
            const group: usize = inst.operands[0];
            if (inst.opcode == .BACK_REF_I) {
                try m.callC(@intFromPtr(&H.checkBackRefSlow), &.{
                    .{ .reg = .r_ctx },
                    .{ .imm32 = @intCast(group) },
                    .{ .reg = .r_pos },
                    .{ .imm32 = 1 },
                });
                try m.branchCmpImm64(.eq, .t0, -1, ctx.backtrack_dispatch);
                try m.mov64(.r_pos, .t0);
                return;
            }

            if (group >= ctx.total_cap_slots) {
                try m.jmp(ctx.backtrack_dispatch);
                return;
            }
            const done_lbl = try m.newLabel();
            const slow_lbl = try m.newLabel();
            const loop_lbl = try m.newLabel();
            const slot_off: i32 = @intCast(group * 16);

            try m.load64(.t0, .r_ctx, OFF_CAPS_PTR);
            try m.load64(.t1, .t0, slot_off + CAP_START);
            try m.load64(.t2, .t0, slot_off + CAP_END);
            try m.branchCmpImm64(.eq, .t1, -1, done_lbl);
            try m.branchCmpImm64(.eq, .t2, -1, done_lbl);
            try m.branchCmp64(.u_lt, .t2, .t1, done_lbl);
            try m.mov64(.t3, .t2);
            try m.sub64(.t3, .t1);
            try m.branchTestZero64(.t3, done_lbl);
            try m.leaAdd(.t4, .r_pos, .t3);
            try m.branchCmp64(.u_gt, .t4, .r_len, ctx.backtrack_dispatch);

            try m.mov64(.t5, .r_pos);
            m.bind(loop_lbl);
            try m.loadUnit(Unit, .t0, .r_in, .t1, 0);
            try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
            try m.loadUnit(Unit, .t6, .r_in, .t5, 0);
            try m.branchCmp32(.ne, .t0, .t6, ctx.backtrack_dispatch);
            try m.addImm64(.t1, 1);
            try m.addImm64(.t5, 1);
            try m.branchCmp64(.u_lt, .t1, .t2, loop_lbl);
            try m.mov64(.r_pos, .t5);
            try m.jmp(done_lbl);

            m.bind(slow_lbl);
            try m.callC(@intFromPtr(&H.checkBackRefSlow), &.{
                .{ .reg = .r_ctx },
                .{ .imm32 = @intCast(group) },
                .{ .reg = .r_pos },
                .{ .imm32 = 0 },
            });
            try m.branchCmpImm64(.eq, .t0, -1, ctx.backtrack_dispatch);
            try m.mov64(.r_pos, .t0);
            m.bind(done_lbl);
        }

        noinline fn emitCaptureOp(ctx: *EmitCtx, inst: format.Instruction) masm_mod.Error!bool {
            const m = ctx.m;
            switch (inst.opcode) {
                .SAVE_START, .SAVE_END, .CLEAR_CAPTURE => {
                    const group: usize = inst.operands[0];
                    if (group < ctx.total_cap_slots) {
                        try emitTrailAndWriteCap(m, @intCast(group), inst.opcode, ctx.err_exit);
                    }
                },
                .REPEAT_MARK => {
                    const mark: usize = inst.operands[0];
                    if (mark >= ctx.total_cap_slots) return false;
                    const slot: u32 = @intCast(ctx.total_cap_slots - 1 - mark);
                    try emitTrailAndWriteCap(m, slot, .REPEAT_MARK, ctx.err_exit);
                },
                .REPEAT_CHECK => {
                    const mark: usize = inst.operands[0];
                    if (mark >= ctx.total_cap_slots) return false;
                    const slot: usize = ctx.total_cap_slots - 1 - mark;
                    const slot_off: i32 = @intCast(slot * 16);
                    try m.load64(.t0, .r_ctx, OFF_CAPS_PTR);
                    try m.load64(.t1, .t0, slot_off + CAP_START);
                    try m.branchCmp64(.eq, .t1, .r_pos, ctx.backtrack_dispatch);
                },
                else => unreachable,
            }
            return true;
        }

        noinline fn emitAssertionOp(comptime Unit: type, ctx: *EmitCtx, op: Opcode) masm_mod.Error!void {
            const m = ctx.m;
            const neg_scale: i32 = if (Unit == u8) -1 else -2;
            switch (op) {
                .STRING_START => try m.branchTestNonZero64(.r_pos, ctx.backtrack_dispatch),
                .STRING_END => try m.branchCmp64(.ne, .r_pos, .r_len, ctx.backtrack_dispatch),
                .LINE_START => {
                    const ok_lbl = try m.newLabel();
                    const slow_lbl = try m.newLabel();
                    try m.branchTestZero64(.r_pos, ok_lbl);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, neg_scale);
                    try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                    try m.branchCmpImm32(.eq, .t0, '\n', ok_lbl);
                    try m.branchCmpImm32(.eq, .t0, '\r', ok_lbl);
                    try m.jmp(ctx.backtrack_dispatch);
                    m.bind(slow_lbl);
                    try emitAssertionSlowCall(Unit, m, 0, ctx.backtrack_dispatch);
                    m.bind(ok_lbl);
                },
                .LINE_END => {
                    const ok_lbl = try m.newLabel();
                    const slow_lbl = try m.newLabel();
                    try m.branchCmp64(.eq, .r_pos, .r_len, ok_lbl);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                    try m.branchCmpImm32(.eq, .t0, '\n', ok_lbl);
                    try m.branchCmpImm32(.eq, .t0, '\r', ok_lbl);
                    try m.jmp(ctx.backtrack_dispatch);
                    m.bind(slow_lbl);
                    try emitAssertionSlowCall(Unit, m, 1, ctx.backtrack_dispatch);
                    m.bind(ok_lbl);
                },
                .WORD_BOUNDARY, .NOT_WORD_BOUNDARY, .WORD_BOUNDARY_CI, .NOT_WORD_BOUNDARY_CI => {
                    const wbmp = ctx.word_bmp_id orelse blk: {
                        const id = try m.addData(&ASCII_WORD_BITMAP, 16);
                        ctx.word_bmp_id = id;
                        break :blk id;
                    };
                    const after_lbl = try m.newLabel();
                    const cmp_lbl = try m.newLabel();
                    const slow_lbl = try m.newLabel();
                    const ok_lbl = try m.newLabel();

                    try m.movImm32(.t1, 0);
                    try m.branchTestZero64(.r_pos, after_lbl);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, neg_scale);
                    try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                    try m.bitTestDataToBool(wbmp, .t0, .t1);

                    m.bind(after_lbl);
                    try m.movImm32(.t2, 0);
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, cmp_lbl);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                    try m.bitTestDataToBool(wbmp, .t0, .t2);

                    m.bind(cmp_lbl);
                    const is_wb = (op == .WORD_BOUNDARY or op == .WORD_BOUNDARY_CI);
                    try m.branchCmp32(if (is_wb) .eq else .ne, .t1, .t2, ctx.backtrack_dispatch);
                    try m.jmp(ok_lbl);

                    m.bind(slow_lbl);
                    const kind: u32 = switch (op) {
                        .WORD_BOUNDARY => 2,
                        .NOT_WORD_BOUNDARY => 3,
                        .WORD_BOUNDARY_CI => 4,
                        .NOT_WORD_BOUNDARY_CI => 5,
                        else => unreachable,
                    };
                    try emitAssertionSlowCall(Unit, m, kind, ctx.backtrack_dispatch);
                    m.bind(ok_lbl);
                },
                else => unreachable,
            }
        }

        noinline fn emitGotoOp(ctx: *EmitCtx, pc_u32: u32, inst: format.Instruction) masm_mod.Error!bool {
            const m = ctx.m;
            const S = abi.SharedHelpers;
            const pc: usize = pc_u32;
            if (ctx.look_depth == 0) ctx.seen_top_branch = true;
            const target = jumpTarget(pc, inst.operands[0]) orelse return false;
            const target_lbl = labelForPc(target, ctx.pc_to_idx, ctx.labels) orelse return false;
            if (target < pc) {
                try m.branchSubStepZero(.r_steps, ctx.step_limit_exit);
                try m.callC(@intFromPtr(&S.enterBackEdge), &.{
                    .{ .reg = .r_ctx },
                    .{ .imm32 = @intCast(target) },
                    .{ .reg = .r_pos },
                });
                try m.branchCmpMem32Imm(.ne, .r_ctx, OFF_ERR_CODE, 0, ctx.err_exit);
                try m.branchTestZero32(.t0, ctx.backtrack_dispatch);
            }
            try m.jmp(target_lbl);
            return true;
        }

        noinline fn emitSplitOp(comptime Unit: type, ctx: *EmitCtx, pc_u32: u32, inst: format.Instruction) masm_mod.Error!bool {
            const m = ctx.m;
            const S = abi.SharedHelpers;
            const pc: usize = pc_u32;
            const next_pc = pc + inst.size;
            if (ctx.look_depth == 0) ctx.seen_top_branch = true;

            try m.branchSubStepZero(.r_steps, ctx.step_limit_exit);

            const pc1 = if (inst.operands[0] == 0) next_pc else (jumpTarget(pc, inst.operands[0]) orelse return false);
            const pc2 = if (inst.operands[1] == 0) next_pc else (jumpTarget(pc, inst.operands[1]) orelse return false);
            const lbl1 = labelForPc(pc1, ctx.pc_to_idx, ctx.labels) orelse return false;
            const lbl2 = labelForPc(pc2, ctx.pc_to_idx, ctx.labels) orelse return false;

            if (findStarSplit(ctx.input.bt_meta.star_splits, pc_u32)) |star| {
                const rest_lbl = labelForPc(star.pc_rest, ctx.pc_to_idx, ctx.labels) orelse return false;
                const atom_inst = format.decodeInstruction(ctx.input.bytecode, star.pc_atom) catch return false;

                if (inst.opcode == .SPLIT_LAZY) {
                    var stub_lbl: ?Label = null;
                    const skip_ascii: ?u8 = blk: {
                        if (atom_inst.opcode != .CHAR and atom_inst.opcode != .CHAR_ANY) break :blk null;
                        if (star.pc_rest >= ctx.input.bytecode.len) break :blk null;
                        const rest_inst = format.decodeInstruction(ctx.input.bytecode, star.pc_rest) catch break :blk null;
                        if (rest_inst.opcode == .CHAR32 and rest_inst.operands[0] < 0x80) {
                            break :blk @intCast(rest_inst.operands[0]);
                        }
                        break :blk null;
                    };
                    if (isInlinableLazyAtom(ctx.input.bytecode, star.pc_atom, atom_inst)) {
                        const sl = try m.newLabel();
                        try ctx.lazy_stubs.append(ctx.allocator, .{
                            .stub_label = sl,
                            .pc_atom = star.pc_atom,
                            .rest_label = rest_lbl,
                            .skip_until_ascii = skip_ascii,
                        });
                        stub_lbl = sl;
                    }
                    if (skip_ascii) |target_c| {
                        try emitLazyAsciiSkip(Unit, m, atom_inst.opcode == .CHAR_ANY, target_c, ctx.step_limit_exit);
                    }
                    try emitPushChoiceSlot(m, ctx.err_exit); // t4 = &new_choice
                    try m.leaLabel(.t0, rest_lbl);
                    try m.store64(.t4, CH_TARGET, .t0);
                    try m.store64(.t4, CH_POS, .r_pos);
                    if (stub_lbl) |sl| {
                        try m.leaLabel(.t0, sl);
                        try m.store64(.t4, CH_EXTRA, .t0);
                    } else {
                        try m.storeImm64(.t4, CH_EXTRA, 0);
                    }
                    try m.storeImm8(.t4, CH_KIND, @backingInt(types.ChoiceKind.star_lazy));
                    try m.storeImm8(.t4, CH_FLAGS, 0);
                    try m.storeImm32(.t4, CH_AUX_U32, star.pc_atom);
                    try m.jmp(rest_lbl);
                } else {
                    try emitGreedyStar(
                        Unit,
                        m,
                        ctx.input.bytecode,
                        star.pc_atom,
                        star.pc_rest,
                        atom_inst,
                        rest_lbl,
                        inst.opcode == .SPLIT_POSSESSIVE,
                        ctx.step_limit_exit,
                        ctx.err_exit,
                    );
                }
                return true;
            }

            try emitPushChoiceSlot(m, ctx.err_exit); // t4 = &new_choice
            try m.leaLabel(.t0, lbl2);
            try m.store64(.t4, CH_TARGET, .t0);
            try m.store64(.t4, CH_POS, .r_pos);
            try m.storeImm64(.t4, CH_EXTRA, 0);
            try m.storeImm8(.t4, CH_KIND, @backingInt(types.ChoiceKind.alt));
            const back2: u8 = if (pc2 < pc) types.CHOICE_FLAG_BACK else 0;
            try m.storeImm8(.t4, CH_FLAGS, back2);
            try m.storeImm32(.t4, CH_AUX_U32, @intCast(pc2));

            if (pc1 < pc) {
                try m.callC(@intFromPtr(&S.enterBackEdge), &.{
                    .{ .reg = .r_ctx },
                    .{ .imm32 = @intCast(pc1) },
                    .{ .reg = .r_pos },
                });
                try m.branchCmpMem32Imm(.ne, .r_ctx, OFF_ERR_CODE, 0, ctx.err_exit);
                try m.branchTestZero32(.t0, ctx.backtrack_dispatch);
            }
            try m.jmp(lbl1);
            return true;
        }

        noinline fn emitLookOp(comptime Unit: type, ctx: *EmitCtx, pc_u32: u32, inst: format.Instruction) masm_mod.Error!bool {
            const m = ctx.m;
            const H = abi.HelpersFor(Unit);
            const pc: usize = pc_u32;
            const next_pc = pc + inst.size;

            switch (inst.opcode) {
                .LOOKAHEAD, .NEGATIVE_LOOKAHEAD => {
                    const negative = inst.opcode == .NEGATIVE_LOOKAHEAD;
                    const is_single_visit = ctx.look_depth == 0 and !ctx.seen_top_branch;
                    ctx.look_depth += 1;

                    const end_pc = findLookEnd(ctx.input.bt_meta.look_ends, pc_u32) orelse return false;
                    const after_lbl = labelForPc(end_pc + 1, ctx.pc_to_idx, ctx.labels) orelse return false;
                    const site_idx = findLinearSiteIdx(ctx.input.linear, pc_u32);

                    if (is_single_visit) {
                        if (try matchDotStarAsciiLookahead(m, ctx.input.bytecode, ctx.input.bt_meta.star_splits, next_pc, end_pc)) |pat| {
                            const scan_lbl = try m.newLabel();
                            const slow_lbl = try m.newLabel();
                            const found_lbl = try m.newLabel();
                            const not_found_lbl = try m.newLabel();

                            try m.mov64(.t1, .r_pos);
                            m.bind(scan_lbl);
                            try m.branchCmp64(.u_ge, .t1, .r_len, not_found_lbl);
                            try m.branchSubStepZero(.r_steps, ctx.step_limit_exit);
                            try m.loadUnit(Unit, .t0, .r_in, .t1, 0);
                            try m.branchCmpImm32(.u_ge, .t0, 0x80, slow_lbl);
                            try emitTestAsciiAtomJumpIfMatch(m, pat.atom, .t0, found_lbl);
                            if (!pat.dot_all) {
                                try m.branchCmpImm32(.eq, .t0, '\n', not_found_lbl);
                                try m.branchCmpImm32(.eq, .t0, '\r', not_found_lbl);
                            }
                            try m.addImm64(.t1, 1);
                            try m.jmp(scan_lbl);

                            m.bind(found_lbl);
                            if (site_idx != null) try emitIncLookEvals(m);
                            try m.jmp(if (negative) ctx.backtrack_dispatch else after_lbl);

                            m.bind(not_found_lbl);
                            if (site_idx != null) try emitIncLookEvals(m);
                            try m.jmp(if (negative) after_lbl else ctx.backtrack_dispatch);

                            m.bind(slow_lbl);
                        }
                    }

                    if (site_idx) |sidx| {
                        const fallback_lbl = try m.newLabel();
                        try m.store64(.r_ctx, OFF_STEPS_LEFT, .r_steps);
                        try m.callC(@intFromPtr(&H.lookLinear), &.{
                            .{ .reg = .r_ctx },
                            .{ .imm32 = sidx },
                            .{ .reg = .r_pos },
                        });
                        try m.load64(.r_steps, .r_ctx, OFF_STEPS_LEFT);
                        try m.branchCmpImm32(.eq, .t0, 3, ctx.err_exit);
                        try m.branchCmpImm32(.eq, .t0, 2, fallback_lbl);
                        try m.branchCmpImm32(.eq, .t0, if (negative) 1 else 0, ctx.backtrack_dispatch);
                        try m.jmp(after_lbl);
                        m.bind(fallback_lbl);
                    }

                    try emitPushLookBarrier(m, after_lbl, @intFromBool(negative), ctx.err_exit);
                },

                .LOOKBEHIND_FIXED, .NEGATIVE_LOOKBEHIND_FIXED => {
                    const negative = inst.opcode == .NEGATIVE_LOOKBEHIND_FIXED;
                    const fixed_len = inst.operands[0];
                    const is_single_visit = ctx.look_depth == 0 and !ctx.seen_top_branch;
                    ctx.look_depth += 1;

                    const end_pc = findLookEnd(ctx.input.bt_meta.look_ends, pc_u32) orelse return false;
                    const after_lbl = labelForPc(end_pc + 1, ctx.pc_to_idx, ctx.labels) orelse return false;
                    const site_idx = findLinearSiteIdx(ctx.input.linear, pc_u32);

                    if (is_single_visit and fixed_len == 1) {
                        if (try matchSingleAsciiLookbehind(m, ctx.input.bytecode, next_pc, end_pc)) |atom| {
                            const hit_lbl = try m.newLabel();
                            const miss_lbl = try m.newLabel();
                            const neg_scale: i32 = if (Unit == u8) -1 else -2;
                            if (site_idx != null) try emitIncLookEvals(m);
                            try m.branchTestZero64(.r_pos, miss_lbl);
                            try m.loadUnit(Unit, .t0, .r_in, .r_pos, neg_scale);
                            try emitTestAsciiAtomJumpIfMatch(m, atom, .t0, hit_lbl);
                            m.bind(miss_lbl);
                            try m.jmp(if (negative) after_lbl else ctx.backtrack_dispatch);
                            m.bind(hit_lbl);
                            try m.jmp(if (negative) ctx.backtrack_dispatch else after_lbl);
                            return true;
                        }
                    }

                    try m.callC(@intFromPtr(&H.charsBack), &.{
                        .{ .reg = .r_ctx },
                        .{ .reg = .r_pos },
                        .{ .imm32 = fixed_len },
                    });
                    try m.mov64(.r_save, .t0);

                    if (site_idx) |sidx| {
                        const fallback_lbl = try m.newLabel();
                        const no_start_lbl = try m.newLabel();
                        try m.branchCmpImm64(.eq, .r_save, -1, no_start_lbl);
                        try m.store64(.r_ctx, OFF_STEPS_LEFT, .r_steps);
                        try m.callC(@intFromPtr(&H.lookLinear), &.{
                            .{ .reg = .r_ctx },
                            .{ .imm32 = sidx },
                            .{ .reg = .r_save },
                        });
                        try m.load64(.r_steps, .r_ctx, OFF_STEPS_LEFT);
                        try m.branchCmpImm32(.eq, .t0, 3, ctx.err_exit);
                        try m.branchCmpImm32(.eq, .t0, 2, fallback_lbl);
                        try m.branchCmpImm32(.eq, .t0, if (negative) 1 else 0, ctx.backtrack_dispatch);
                        try m.jmp(after_lbl);

                        m.bind(no_start_lbl);
                        try m.jmp(if (negative) after_lbl else ctx.backtrack_dispatch);
                        m.bind(fallback_lbl);
                    } else {
                        const have_start = try m.newLabel();
                        try m.branchCmpImm64(.ne, .r_save, -1, have_start);
                        try m.jmp(if (negative) after_lbl else ctx.backtrack_dispatch);
                        m.bind(have_start);
                    }

                    try emitPushLookBarrier(m, after_lbl, @intFromBool(negative), ctx.err_exit);
                    try m.mov64(.r_pos, .r_save);
                },

                .LOOKBEHIND, .NEGATIVE_LOOKBEHIND => {
                    const negative = inst.opcode == .NEGATIVE_LOOKBEHIND;
                    ctx.look_depth += 1;
                    const end_pc = findLookEnd(ctx.input.bt_meta.look_ends, pc_u32) orelse return false;
                    const after_lbl = labelForPc(end_pc + 1, ctx.pc_to_idx, ctx.labels) orelse return false;
                    const flags: u8 = @as(u8, @intFromBool(negative)) | types.CHOICE_FLAG_LOOK_BWD;
                    try emitPushLookBarrier(m, after_lbl, flags, ctx.err_exit);
                },

                .LOOKAHEAD_END => {
                    if (ctx.look_depth > 0) ctx.look_depth -= 1;
                    try m.jmp(ctx.lookahead_end_stub);
                },

                .LOOKBEHIND_END => {
                    if (ctx.look_depth > 0) ctx.look_depth -= 1;
                    try m.jmp(ctx.lookbehind_end_stub);
                },
                else => unreachable,
            }
            return true;
        }

        noinline fn emitLazyStubs(comptime Unit: type, ctx: *EmitCtx) masm_mod.Error!bool {
            const m = ctx.m;
            for (ctx.lazy_stubs.items) |spec| {
                m.bind(spec.stub_label);
                const atom_inst = format.decodeInstruction(ctx.input.bytecode, spec.pc_atom) catch return false;
                try m.load64(.r_pos, .r_save, CH_POS);
                try m.branchCmp64(.u_ge, .r_pos, .r_len, ctx.lazy_pop);
                try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                switch (atom_inst.opcode) {
                    .CHAR => {
                        try m.branchCmpImm32(.u_ge, .t0, 0x80, ctx.lazy_slow);
                        try m.branchCmpImm32(.eq, .t0, '\n', ctx.lazy_pop);
                        try m.branchCmpImm32(.eq, .t0, '\r', ctx.lazy_pop);
                    },
                    .CHAR_ANY => {
                        const fast_limit: u32 = if (Unit == u8) 0x80 else 0xD800;
                        try m.branchCmpImm32(.u_ge, .t0, fast_limit, ctx.lazy_slow);
                    },
                    .CHAR32 => try m.branchCmpImm32(.ne, .t0, atom_inst.operands[0], ctx.lazy_pop),
                    .CHAR_RANGE => {
                        const lo = atom_inst.operands[0];
                        const hi = atom_inst.operands[1];
                        if (lo > 0) try m.sub32Imm(.t0, lo);
                        try m.branchCmpImm32(.u_gt, .t0, hi - lo, ctx.lazy_pop);
                    },
                    .CHAR_CLASS => {
                        const table = ctx.input.bytecode[spec.pc_atom + 1 ..][0..32];
                        const bmp_id = try m.addData(table, 16);
                        try m.branchCmpImm32(.u_ge, .t0, 128, ctx.lazy_pop);
                        try m.branchBitTestData(bmp_id, .t0, false, ctx.lazy_pop);
                    },
                    else => unreachable,
                }
                try m.addImm64(.r_pos, 1);
                if (spec.skip_until_ascii) |target_c| {
                    try emitLazyAsciiSkip(Unit, m, atom_inst.opcode == .CHAR_ANY, target_c, ctx.step_limit_exit);
                }
                try m.store64(.r_save, CH_POS, .r_pos);
                try m.jmp(spec.rest_label);
            }
            return true;
        }

        noinline fn emitLazyAsciiSkip(comptime Unit: type, m: *M, dot_all: bool, target_c: u8, step_limit_exit: Label) masm_mod.Error!void {
            const loop_lbl = try m.newLabel();
            const done_lbl = try m.newLabel();
            m.bind(loop_lbl);
            try m.branchCmp64(.u_ge, .r_pos, .r_len, done_lbl);
            try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
            try m.branchCmpImm32(.eq, .t0, target_c, done_lbl);
            try m.branchCmpImm32(.u_ge, .t0, 0x80, done_lbl);
            if (!dot_all) {
                try m.branchCmpImm32(.eq, .t0, '\n', done_lbl);
                try m.branchCmpImm32(.eq, .t0, '\r', done_lbl);
            }
            try m.branchSubStepZero(.r_steps, step_limit_exit);
            try m.addImm64(.r_pos, 1);
            try m.jmp(loop_lbl);
            m.bind(done_lbl);
        }

        noinline fn emitLookEndStubs(ctx: *EmitCtx) masm_mod.Error!void {
            const m = ctx.m;
            const S = abi.SharedHelpers;
            const look_end_common = try m.newLabel();
            const look_end_neg = try m.newLabel();
            const look_end_pos_guards_done = try m.newLabel();
            const look_end_neg_trail_loop = try m.newLabel();
            const look_end_neg_trail_done = try m.newLabel();
            const look_end_neg_guards_done = try m.newLabel();

            m.bind(ctx.lookahead_end_stub);
            try m.load32(.t0, .r_ctx, OFF_LOOK_TOP);
            try m.branchTestZero32(.t0, ctx.match_exit);
            try m.sub32Imm(.t0, 1);
            try m.load64(.t2, .r_ctx, OFF_CHOICES_PTR);
            try m.mulStrideAdd(.r_save, .t2, .t0, .x48);
            try m.jmp(look_end_common);

            m.bind(ctx.lookbehind_end_stub);
            try m.load32(.t0, .r_ctx, OFF_LOOK_TOP);
            try m.branchTestZero32(.t0, ctx.match_exit);
            try m.sub32Imm(.t0, 1);
            try m.load64(.t2, .r_ctx, OFF_CHOICES_PTR);
            try m.mulStrideAdd(.r_save, .t2, .t0, .x48);
            try m.load8(.t1, .r_save, CH_FLAGS);
            try m.branchTestBits32(.t1, types.CHOICE_FLAG_LOOK_BWD, true, look_end_common);
            try m.load64(.t2, .r_save, CH_POS);
            try m.branchCmp64(.ne, .r_pos, .t2, ctx.backtrack_dispatch);

            m.bind(look_end_common);
            try m.load8(.t1, .r_save, CH_FLAGS);
            try m.branchTestBits32(.t1, types.CHOICE_FLAG_LOOK_NEG, true, look_end_neg);

            try m.store32(.r_ctx, OFF_CHOICES_LEN, .t0);
            try m.load32(.t1, .r_save, CH_POS_H);
            try m.store32(.r_ctx, OFF_POS_LEN, .t1);
            try m.load32(.t1, .r_save, CH_LOOK_TOP);
            try m.store32(.r_ctx, OFF_LOOK_TOP, .t1);
            try m.load64(.r_pos, .r_save, CH_POS);
            try m.load32(.t2, .r_save, CH_GUARD_H);
            try m.load64(.r_save, .r_save, CH_TARGET);
            try m.load32(.t1, .r_ctx, OFF_GUARD_LEN);
            try m.branchCmp32(.u_le, .t1, .t2, look_end_pos_guards_done);
            try m.callC(@intFromPtr(&S.truncateGuards), &.{
                .{ .reg = .r_ctx },
                .{ .reg = .t2 },
            });
            m.bind(look_end_pos_guards_done);
            try m.jmpReg(.r_save);

            m.bind(look_end_neg);
            try m.store32(.r_ctx, OFF_CHOICES_LEN, .t0);
            try m.load32(.t1, .r_ctx, OFF_TRAIL_LEN);
            try m.load32(.t2, .r_save, CH_TRAIL_H);
            try m.branchCmp32(.u_le, .t1, .t2, look_end_neg_trail_done);
            try m.load64(.t3, .r_ctx, OFF_TRAIL_PTR);
            try m.load64(.t4, .r_ctx, OFF_CAPS_PTR);
            m.bind(look_end_neg_trail_loop);
            try m.sub32Imm(.t1, 1);
            try m.mulStride(.t5, .t1, .x24);
            try m.load32AtOff(.t6, .t3, .t5, TR_SLOT);
            try m.mulStride(.t6, .t6, .x16);
            try m.load64AtOff(.t0, .t3, .t5, TR_PREV_START);
            try m.store64AtOff(.t4, .t6, CAP_START, .t0);
            try m.load64AtOff(.t0, .t3, .t5, TR_PREV_END);
            try m.store64AtOff(.t4, .t6, CAP_END, .t0);
            try m.branchCmp32(.u_gt, .t1, .t2, look_end_neg_trail_loop);
            try m.store32(.r_ctx, OFF_TRAIL_LEN, .t2);
            m.bind(look_end_neg_trail_done);

            try m.load32(.t1, .r_save, CH_POS_H);
            try m.store32(.r_ctx, OFF_POS_LEN, .t1);
            try m.load32(.t1, .r_save, CH_LOOK_TOP);
            try m.store32(.r_ctx, OFF_LOOK_TOP, .t1);
            try m.load32(.t2, .r_save, CH_GUARD_H);
            try m.load32(.t1, .r_ctx, OFF_GUARD_LEN);
            try m.branchCmp32(.u_le, .t1, .t2, look_end_neg_guards_done);
            try m.callC(@intFromPtr(&S.truncateGuards), &.{
                .{ .reg = .r_ctx },
                .{ .reg = .t2 },
            });
            m.bind(look_end_neg_guards_done);
            try m.jmp(ctx.backtrack_dispatch);
        }

        noinline fn emitBacktrackStub(comptime Unit: type, ctx: *EmitCtx) masm_mod.Error!void {
            const m = ctx.m;
            const H = abi.HelpersFor(Unit);
            const S = abi.SharedHelpers;

            const bt_trail_loop = try m.newLabel();
            const bt_trail_done = try m.newLabel();
            const bt_guards_done = try m.newLabel();
            const bt_span_greedy = try m.newLabel();
            const bt_span_dec = try m.newLabel();
            const bt_star_lazy = try m.newLabel();
            const bt_alt = try m.newLabel();
            const bt_alt_back = try m.newLabel();
            const bt_star_greedy_pos = try m.newLabel();

            m.bind(ctx.backtrack_dispatch);
            try m.branchSubStepZero(.r_steps, ctx.step_limit_exit);

            m.bind(ctx.backtrack_loop);
            try m.load32(.t0, .r_ctx, OFF_CHOICES_LEN);
            try m.branchTestZero32(.t0, ctx.no_match_exit);

            try m.sub32Imm(.t0, 1);
            try m.load64(.t2, .r_ctx, OFF_CHOICES_PTR);
            try m.mulStrideAdd(.r_save, .t2, .t0, .x48);

            // 1. Undo capture trail down to top.trail_h.
            try m.load32(.t1, .r_ctx, OFF_TRAIL_LEN);
            try m.load32(.t2, .r_save, CH_TRAIL_H);
            try m.branchCmp32(.u_le, .t1, .t2, bt_trail_done);
            try m.load64(.t3, .r_ctx, OFF_TRAIL_PTR);
            try m.load64(.t4, .r_ctx, OFF_CAPS_PTR);
            m.bind(bt_trail_loop);
            try m.sub32Imm(.t1, 1);
            try m.mulStride(.t5, .t1, .x24);
            try m.load32AtOff(.t6, .t3, .t5, TR_SLOT);
            try m.mulStride(.t6, .t6, .x16);
            try m.load64AtOff(.t0, .t3, .t5, TR_PREV_START);
            try m.store64AtOff(.t4, .t6, CAP_START, .t0);
            try m.load64AtOff(.t0, .t3, .t5, TR_PREV_END);
            try m.store64AtOff(.t4, .t6, CAP_END, .t0);
            try m.branchCmp32(.u_gt, .t1, .t2, bt_trail_loop);
            try m.store32(.r_ctx, OFF_TRAIL_LEN, .t2);
            m.bind(bt_trail_done);

            // 2. Truncate loop guards if ctx.guard_len > top.guard_h.
            try m.load32(.t1, .r_ctx, OFF_GUARD_LEN);
            try m.load32(.t2, .r_save, CH_GUARD_H);
            try m.branchCmp32(.u_le, .t1, .t2, bt_guards_done);
            try m.callC(@intFromPtr(&S.truncateGuards), &.{
                .{ .reg = .r_ctx },
                .{ .reg = .t2 },
            });
            m.bind(bt_guards_done);

            // 3. Restore look_top.
            try m.load32(.t0, .r_save, CH_LOOK_TOP);
            try m.store32(.r_ctx, OFF_LOOK_TOP, .t0);

            // 4. Dispatch on top.kind.
            try m.load8(.t0, .r_save, CH_KIND);
            try m.branchCmpImm32(.eq, .t0, @backingInt(types.ChoiceKind.star_span_greedy), bt_span_greedy);
            try m.branchCmpImm32(.eq, .t0, @backingInt(types.ChoiceKind.star_lazy), bt_star_lazy);
            try m.branchCmpImm32(.eq, .t0, @backingInt(types.ChoiceKind.alt), bt_alt);
            try m.branchCmpImm32(.eq, .t0, @backingInt(types.ChoiceKind.star_greedy_pos), bt_star_greedy_pos);

            // Kind == look
            try m.load32(.t1, .r_save, CH_POS_H);
            try m.store32(.r_ctx, OFF_POS_LEN, .t1);
            try m.load64(.r_pos, .r_save, CH_POS);
            try m.load64(.t0, .r_save, CH_TARGET);
            try m.load8(.t2, .r_save, CH_FLAGS);
            try m.load32(.t1, .r_ctx, OFF_CHOICES_LEN);
            try m.sub32Imm(.t1, 1);
            try m.store32(.r_ctx, OFF_CHOICES_LEN, .t1);
            try m.branchTestBits32(.t2, types.CHOICE_FLAG_LOOK_NEG, false, ctx.backtrack_loop);
            try m.jmpReg(.t0);

            // Kind == star_span_greedy
            m.bind(bt_span_greedy);
            try m.load32(.t1, .r_save, CH_POS_H);
            try m.store32(.r_ctx, OFF_POS_LEN, .t1);
            try m.load64(.r_pos, .r_save, CH_POS);
            try m.load64(.t1, .r_save, CH_EXTRA);
            try m.load64(.t0, .r_save, CH_TARGET);
            try m.branchCmp64(.u_gt, .r_pos, .t1, bt_span_dec);
            try m.load32(.t2, .r_ctx, OFF_CHOICES_LEN);
            try m.sub32Imm(.t2, 1);
            try m.store32(.r_ctx, OFF_CHOICES_LEN, .t2);
            try m.jmpReg(.t0);
            m.bind(bt_span_dec);
            try m.leaOff(.t2, .r_pos, -1);
            try m.store64(.r_save, CH_POS, .t2);
            try m.jmpReg(.t0);

            // Kind == star_lazy
            m.bind(bt_star_lazy);
            try m.load32(.t1, .r_save, CH_POS_H);
            try m.store32(.r_ctx, OFF_POS_LEN, .t1);
            try m.load64(.t0, .r_save, CH_EXTRA);
            try m.branchTestZero64(.t0, ctx.lazy_slow);
            try m.jmpReg(.t0);

            m.bind(ctx.lazy_slow);
            try m.load32(.t1, .r_save, CH_AUX_U32);
            try m.load64(.t2, .r_save, CH_POS);
            try m.callC(@intFromPtr(&H.starLazyStepSlow), &.{
                .{ .reg = .r_ctx },
                .{ .reg = .t1 },
                .{ .reg = .t2 },
            });
            try m.branchCmpMem32Imm(.ne, .r_ctx, OFF_ERR_CODE, 0, ctx.err_exit);
            try m.branchCmpImm64(.eq, .t0, -1, ctx.lazy_pop);
            try m.mov64(.r_pos, .t0);
            try m.store64(.r_save, CH_POS, .t0);
            try m.load64(.t1, .r_save, CH_TARGET);
            try m.jmpReg(.t1);

            m.bind(ctx.lazy_pop);
            try m.load32(.t0, .r_ctx, OFF_CHOICES_LEN);
            try m.sub32Imm(.t0, 1);
            try m.store32(.r_ctx, OFF_CHOICES_LEN, .t0);
            try m.jmp(ctx.backtrack_loop);

            // Kind == alt
            m.bind(bt_alt);
            try m.load32(.t1, .r_save, CH_POS_H);
            try m.store32(.r_ctx, OFF_POS_LEN, .t1);
            try m.load64(.r_pos, .r_save, CH_POS);
            try m.load64(.t0, .r_save, CH_TARGET);
            try m.load8(.t3, .r_save, CH_FLAGS);
            try m.load32(.t2, .r_save, CH_AUX_U32);
            try m.load32(.t1, .r_ctx, OFF_CHOICES_LEN);
            try m.sub32Imm(.t1, 1);
            try m.store32(.r_ctx, OFF_CHOICES_LEN, .t1);
            try m.branchTestBits32(.t3, types.CHOICE_FLAG_BACK, true, bt_alt_back);
            try m.jmpReg(.t0);

            m.bind(bt_alt_back);
            try m.mov64(.r_save, .t0);
            try m.callC(@intFromPtr(&S.enterBackEdge), &.{
                .{ .reg = .r_ctx },
                .{ .reg = .t2 },
                .{ .reg = .r_pos },
            });
            try m.branchCmpMem32Imm(.ne, .r_ctx, OFF_ERR_CODE, 0, ctx.err_exit);
            try m.branchTestZero32(.t0, ctx.backtrack_loop);
            try m.jmpReg(.r_save);

            // Kind == star_greedy_pos
            m.bind(bt_star_greedy_pos);
            try m.load64(.r_save, .r_save, CH_TARGET);
            try m.callC(@intFromPtr(&S.popStarGreedyPos), &.{
                .{ .reg = .r_ctx },
            });
            try m.mov64(.r_pos, .t0);
            try m.jmpReg(.r_save);
        }

        noinline fn emitExitStubs(comptime Unit: type, ctx: *EmitCtx) masm_mod.Error!void {
            const m = ctx.m;
            const S = abi.SharedHelpers;

            m.bind(ctx.match_exit);
            try m.store64(.r_ctx, OFF_POS, .r_pos);
            try m.store64(.r_ctx, OFF_STEPS_LEFT, .r_steps);
            try m.movImm32(.t0, @backingInt(types.JitStatus.matched));
            try m.emitEpilog();

            const nm_trail_loop = try m.newLabel();
            const nm_trail_done = try m.newLabel();
            const nm_guards_done = try m.newLabel();
            const ret_no_match = try m.newLabel();
            const ret_advance_slow = try m.newLabel();

            m.bind(ctx.no_match_exit);
            try m.load32(.t1, .r_ctx, OFF_TRAIL_LEN);
            try m.branchTestZero32(.t1, nm_trail_done);
            try m.load64(.t3, .r_ctx, OFF_TRAIL_PTR);
            try m.load64(.t4, .r_ctx, OFF_CAPS_PTR);
            m.bind(nm_trail_loop);
            try m.sub32Imm(.t1, 1);
            try m.mulStride(.t5, .t1, .x24);
            try m.load32AtOff(.t6, .t3, .t5, TR_SLOT);
            try m.mulStride(.t6, .t6, .x16);
            try m.load64AtOff(.t0, .t3, .t5, TR_PREV_START);
            try m.store64AtOff(.t4, .t6, CAP_START, .t0);
            try m.load64AtOff(.t0, .t3, .t5, TR_PREV_END);
            try m.store64AtOff(.t4, .t6, CAP_END, .t0);
            try m.branchTestNonZero32(.t1, nm_trail_loop);
            try m.storeImm32(.r_ctx, OFF_TRAIL_LEN, 0);
            m.bind(nm_trail_done);

            try m.load32(.t1, .r_ctx, OFF_GUARD_LEN);
            try m.branchTestZero32(.t1, nm_guards_done);
            try m.callC(@intFromPtr(&S.truncateGuards), &.{
                .{ .reg = .r_ctx },
                .{ .imm32 = 0 },
            });
            m.bind(nm_guards_done);

            try m.branchCmpMem32Imm(.eq, .r_ctx, OFF_IN_JIT_SEARCH, 0, ret_no_match);

            try m.load64(.r_pos, .r_ctx, OFF_START_POS);
            try m.branchCmp64(.u_ge, .r_pos, .r_len, ret_no_match);

            switch (ctx.input.prefilter.*) {
                .none => {
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    const fast_limit: u32 = if (Unit == u8) 0x80 else 0xD800;
                    try m.branchCmpImm32(.u_ge, .t0, fast_limit, ret_advance_slow);
                    try m.addImm64(.r_pos, 1);
                },
                .word_start_ascii => {
                    const wbmp = ctx.word_bmp_id orelse blk: {
                        const id = try m.addData(&ASCII_WORD_BITMAP, 16);
                        ctx.word_bmp_id = id;
                        break :blk id;
                    };
                    const skip_word = try m.newLabel();
                    const skip_nonword = try m.newLabel();
                    const skip_nonword_next = try m.newLabel();
                    const got_cand = try m.newLabel();

                    try m.addImm64(.r_pos, 1);
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ret_no_match);

                    const neg_scale: i32 = if (Unit == u8) -1 else -2;
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, neg_scale);
                    try m.branchCmpImm32(.u_ge, .t0, 128, skip_nonword);
                    try m.branchBitTestData(wbmp, .t0, false, skip_nonword);

                    m.bind(skip_word);
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ret_no_match);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    try m.branchCmpImm32(.u_ge, .t0, 128, skip_nonword_next);
                    try m.branchBitTestData(wbmp, .t0, false, skip_nonword_next);
                    try m.addImm64(.r_pos, 1);
                    try m.jmp(skip_word);

                    m.bind(skip_nonword);
                    try m.branchCmp64(.u_ge, .r_pos, .r_len, ret_no_match);
                    try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                    try m.branchCmpImm32(.u_ge, .t0, 128, skip_nonword_next);
                    try m.branchBitTestData(wbmp, .t0, true, got_cand);
                    m.bind(skip_nonword_next);
                    try m.addImm64(.r_pos, 1);
                    try m.jmp(skip_nonword);

                    m.bind(got_cand);
                },
                .first_ascii => |f| {
                    if (f.single != null) {
                        try m.jmp(ret_no_match);
                    } else {
                        var bmp_bytes: [32]u8 = @splat(0);
                        std.mem.writeInt(u64, bmp_bytes[0..8], f.mask[0], .little);
                        std.mem.writeInt(u64, bmp_bytes[8..16], f.mask[1], .little);
                        const bmp_id = try m.addData(&bmp_bytes, 16);
                        const pf_loop = try m.newLabel();
                        const pf_next = try m.newLabel();
                        const pf_found = try m.newLabel();

                        try m.addImm64(.r_pos, 1);
                        m.bind(pf_loop);
                        try m.branchCmp64(.u_ge, .r_pos, .r_len, ret_no_match);
                        try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                        try m.branchCmpImm32(.u_ge, .t0, 128, pf_next);
                        try m.branchBitTestData(bmp_id, .t0, true, pf_found);
                        m.bind(pf_next);
                        try m.addImm64(.r_pos, 1);
                        try m.jmp(pf_loop);
                        m.bind(pf_found);
                    }
                },
                else => try m.jmp(ret_no_match),
            }

            try m.store64(.r_ctx, OFF_START_POS, .r_pos);
            try m.load64(.r_steps, .r_ctx, OFF_INIT_STEPS);
            try m.storeImm32(.r_ctx, OFF_POS_LEN, 0);
            try m.storeImm32(.r_ctx, OFF_LOOK_TOP, 0);
            try m.jmp(ctx.labels[0]);

            m.bind(ret_advance_slow);
            try m.store64(.r_ctx, OFF_STEPS_LEFT, .r_steps);
            try m.movImm32(.t0, @backingInt(types.JitStatus.advance_slow));
            try m.emitEpilog();

            m.bind(ret_no_match);
            try m.store64(.r_ctx, OFF_STEPS_LEFT, .r_steps);
            try m.movImm32(.t0, @backingInt(types.JitStatus.no_match));
            try m.emitEpilog();

            m.bind(ctx.step_limit_exit);
            try m.storeImm32(.r_ctx, OFF_ERR_CODE, @backingInt(types.JitErr.step_limit_exceeded));
            m.bind(ctx.err_exit);
            try m.store64(.r_ctx, OFF_STEPS_LEFT, .r_steps);
            try m.movImm32(.t0, @backingInt(types.JitStatus.err));
            try m.emitEpilog();
        }

        // ----------------------------------------------------- helper emitters

        noinline fn emitSlowAtomCall(comptime Unit: type, m: *M, pc: u32, backtrack_dispatch: Label, err_exit: Label) masm_mod.Error!void {
            const H = abi.HelpersFor(Unit);
            try m.callC(@intFromPtr(&H.matchSlowAtom), &.{
                .{ .reg = .r_ctx },
                .{ .imm32 = pc },
                .{ .reg = .r_pos },
            });
            try m.branchCmpMem32Imm(.ne, .r_ctx, OFF_ERR_CODE, 0, err_exit);
            try m.branchCmpImm64(.eq, .t0, -1, backtrack_dispatch);
            try m.mov64(.r_pos, .t0);
        }

        noinline fn emitAssertionSlowCall(comptime Unit: type, m: *M, kind: u32, backtrack_dispatch: Label) masm_mod.Error!void {
            const H = abi.HelpersFor(Unit);
            try m.callC(@intFromPtr(&H.checkAssertionSlow), &.{
                .{ .reg = .r_ctx },
                .{ .imm32 = kind },
                .{ .reg = .r_pos },
            });
            try m.branchTestZero32(.t0, backtrack_dispatch);
        }

        noinline fn emitIncLookEvals(m: *M) masm_mod.Error!void {
            try m.load64(.t0, .r_ctx, OFF_LOOK_EVALS_PTR);
            try m.load64(.t1, .t0, 0);
            try m.addImm64(.t1, 1);
            try m.store64(.t0, 0, .t1);
        }

        /// Allocate one `JitChoice` slot into `t4` (preserving `r_save`!) and
        /// fill common height fields (`trail_h`, `guard_h`, `pos_h`, `look_top`).
        noinline fn emitPushChoiceSlot(m: *M, err_exit: Label) masm_mod.Error!void {
            const S = abi.SharedHelpers;
            const ok_lbl = try m.newLabel();
            try m.load32(.t0, .r_ctx, OFF_CHOICES_LEN);
            try m.load32(.t1, .r_ctx, OFF_CHOICES_LIMIT);
            try m.branchCmp32(.u_lt, .t0, .t1, ok_lbl);

            try m.callC(@intFromPtr(&S.growChoices), &.{
                .{ .reg = .r_ctx },
            });
            try m.branchTestZero32(.t0, err_exit);
            try m.load32(.t0, .r_ctx, OFF_CHOICES_LEN);

            m.bind(ok_lbl);
            try m.leaOff(.t2, .t0, 1);
            try m.store32(.r_ctx, OFF_CHOICES_LEN, .t2);
            try m.load64(.t2, .r_ctx, OFF_CHOICES_PTR);
            try m.mulStrideAdd(.t4, .t2, .t0, .x48);

            try m.load32(.t1, .r_ctx, OFF_TRAIL_LEN);
            try m.store32(.t4, CH_TRAIL_H, .t1);
            try m.load32(.t1, .r_ctx, OFF_GUARD_LEN);
            try m.store32(.t4, CH_GUARD_H, .t1);
            try m.load32(.t1, .r_ctx, OFF_POS_LEN);
            try m.store32(.t4, CH_POS_H, .t1);
            try m.load32(.t1, .r_ctx, OFF_LOOK_TOP);
            try m.store32(.t4, CH_LOOK_TOP, .t1);
        }

        noinline fn emitPushLookBarrier(m: *M, after_lbl: Label, flags: u8, err_exit: Label) masm_mod.Error!void {
            try emitPushChoiceSlot(m, err_exit);
            try m.leaLabel(.t0, after_lbl);
            try m.store64(.t4, CH_TARGET, .t0);
            try m.store64(.t4, CH_POS, .r_pos);
            try m.storeImm64(.t4, CH_EXTRA, 0);
            try m.storeImm8(.t4, CH_KIND, @backingInt(types.ChoiceKind.look));
            try m.storeImm8(.t4, CH_FLAGS, flags);
            try m.storeImm32(.t4, CH_AUX_U32, 0);
            try m.load32(.t0, .r_ctx, OFF_CHOICES_LEN);
            try m.store32(.r_ctx, OFF_LOOK_TOP, .t0);
        }

        noinline fn emitTrailAndWriteCap(m: *M, slot: u32, op: Opcode, err_exit: Label) masm_mod.Error!void {
            const S = abi.SharedHelpers;
            const ok_lbl = try m.newLabel();
            try m.load32(.t0, .r_ctx, OFF_TRAIL_LEN);
            try m.load32(.t1, .r_ctx, OFF_TRAIL_LIMIT);
            try m.branchCmp32(.u_lt, .t0, .t1, ok_lbl);

            try m.callC(@intFromPtr(&S.growTrail), &.{
                .{ .reg = .r_ctx },
            });
            try m.branchTestZero32(.t0, err_exit);
            try m.load32(.t0, .r_ctx, OFF_TRAIL_LEN);

            m.bind(ok_lbl);
            try m.leaOff(.t2, .t0, 1);
            try m.store32(.r_ctx, OFF_TRAIL_LEN, .t2);
            try m.load64(.t2, .r_ctx, OFF_TRAIL_PTR);
            try m.mulStrideAdd(.t4, .t2, .t0, .x24);

            const slot_off: i32 = @intCast(@as(usize, slot) * 16);
            try m.load64(.t3, .r_ctx, OFF_CAPS_PTR);
            try m.load64(.t1, .t3, slot_off + CAP_START);
            try m.load64(.t2, .t3, slot_off + CAP_END);
            try m.storeImm32(.t4, TR_SLOT, slot);
            try m.store64(.t4, TR_PREV_START, .t1);
            try m.store64(.t4, TR_PREV_END, .t2);

            switch (op) {
                .SAVE_START => try m.store64(.t3, slot_off + CAP_START, .r_pos),
                .SAVE_END => try m.store64(.t3, slot_off + CAP_END, .r_pos),
                .CLEAR_CAPTURE => {
                    try m.storeImm64(.t3, slot_off + CAP_START, -1);
                    try m.storeImm64(.t3, slot_off + CAP_END, -1);
                },
                .REPEAT_MARK => {
                    try m.store64(.t3, slot_off + CAP_START, .r_pos);
                    try m.storeImm64(.t3, slot_off + CAP_END, -1);
                },
                else => unreachable,
            }
            try m.storeImm32(.r_ctx, OFF_CAPS_DIRTY, 1);
        }

        noinline fn emitGreedyStar(
            comptime Unit: type,
            m: *M,
            bytecode: []const u8,
            pc_atom: u32,
            pc_rest: u32,
            atom_inst: format.Instruction,
            rest_lbl: Label,
            is_possessive: bool,
            step_limit_exit: Label,
            err_exit: Label,
        ) masm_mod.Error!void {
            const H = abi.HelpersFor(Unit);

            if (try classifyGuaranteedAsciiAtom(m, bytecode, pc_atom, atom_inst)) |ascii_atom| {
                const auto_poss = if (is_possessive) .match_follow else checkAutoPossessive(bytecode, pc_atom, atom_inst, pc_rest);
                const loop_lbl = try m.newLabel();
                const done_lbl = try m.newLabel();
                try m.mov64(.r_save, .r_pos);
                m.bind(loop_lbl);
                try m.branchCmp64(.u_ge, .r_pos, .r_len, done_lbl);
                try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                try emitTestAsciiAtomJumpIfMismatch(m, ascii_atom, .t0, done_lbl);
                try m.addImm64(.r_pos, 1);
                try m.jmp(loop_lbl);

                m.bind(done_lbl);
                switch (auto_poss) {
                    .match_follow => {},
                    .disjoint_follow => {
                        try m.mov64(.t0, .r_pos);
                        try m.sub64(.t0, .r_save);
                        try m.branchCmp64(.u_le, .r_steps, .t0, step_limit_exit);
                        try m.sub64(.r_steps, .t0);
                    },
                    .none => {
                        try m.branchCmp64(.u_le, .r_pos, .r_save, rest_lbl);
                        try emitPushChoiceSlot(m, err_exit);
                        try m.leaLabel(.t0, rest_lbl);
                        try m.store64(.t4, CH_TARGET, .t0);
                        try m.leaOff(.t0, .r_pos, -1);
                        try m.store64(.t4, CH_POS, .t0);
                        try m.store64(.t4, CH_EXTRA, .r_save);
                        try m.storeImm8(.t4, CH_KIND, @backingInt(types.ChoiceKind.star_span_greedy));
                        try m.storeImm8(.t4, CH_FLAGS, 0);
                        try m.storeImm32(.t4, CH_AUX_U32, 0);
                    },
                }
                try m.jmp(rest_lbl);
                return;
            }

            if (atom_inst.opcode == .CHAR or atom_inst.opcode == .CHAR_ANY) {
                const loop_lbl = try m.newLabel();
                const done_ascii_lbl = try m.newLabel();
                const non_ascii_lbl = try m.newLabel();
                const dot_all = atom_inst.opcode == .CHAR_ANY;

                try m.mov64(.r_save, .r_pos);
                m.bind(loop_lbl);
                try m.branchCmp64(.u_ge, .r_pos, .r_len, done_ascii_lbl);
                try m.loadUnit(Unit, .t0, .r_in, .r_pos, 0);
                const fast_limit: u32 = if (dot_all and Unit == u16) 0xD800 else 0x80;
                try m.branchCmpImm32(.u_ge, .t0, fast_limit, non_ascii_lbl);
                if (!dot_all) {
                    try m.branchCmpImm32(.eq, .t0, '\n', done_ascii_lbl);
                    try m.branchCmpImm32(.eq, .t0, '\r', done_ascii_lbl);
                }
                try m.addImm64(.r_pos, 1);
                try m.jmp(loop_lbl);

                m.bind(done_ascii_lbl);
                if (!is_possessive) {
                    try m.branchCmp64(.u_le, .r_pos, .r_save, rest_lbl);
                    try emitPushChoiceSlot(m, err_exit);
                    try m.leaLabel(.t0, rest_lbl);
                    try m.store64(.t4, CH_TARGET, .t0);
                    try m.leaOff(.t0, .r_pos, -1);
                    try m.store64(.t4, CH_POS, .t0);
                    try m.store64(.t4, CH_EXTRA, .r_save);
                    try m.storeImm8(.t4, CH_KIND, @backingInt(types.ChoiceKind.star_span_greedy));
                    try m.storeImm8(.t4, CH_FLAGS, 0);
                    try m.storeImm32(.t4, CH_AUX_U32, 0);
                }
                try m.jmp(rest_lbl);

                m.bind(non_ascii_lbl);
                const flags: u64 = (@as(u64, @intFromBool(is_possessive)) | 2) << 32;
                try m.callC(@intFromPtr(&H.consumeAllSlow), &.{
                    .{ .reg = .r_ctx },
                    .{ .imm64 = @as(u64, pc_atom) | flags },
                    .{ .reg = .r_save },
                    .{ .reg = .r_pos },
                });
                try m.branchCmpMem32Imm(.ne, .r_ctx, OFF_ERR_CODE, 0, err_exit);
                try m.mov64(.r_pos, .t0);
                if (!is_possessive) {
                    try m.load64(.t0, .r_ctx, OFF_TMP1);
                    try m.branchCmpImm64(.eq, .t0, -1, rest_lbl);
                    try emitPushChoiceSlot(m, err_exit);
                    try m.leaLabel(.t0, rest_lbl);
                    try m.store64(.t4, CH_TARGET, .t0);
                    try m.load64(.t0, .r_ctx, OFF_TMP1);
                    try m.store64(.t4, CH_POS, .t0);
                    try m.load64(.t0, .r_ctx, OFF_TMP0);
                    try m.store64(.t4, CH_EXTRA, .t0);
                    try m.storeImm8(.t4, CH_KIND, @backingInt(types.ChoiceKind.star_greedy_pos));
                    try m.storeImm8(.t4, CH_FLAGS, 0);
                    try m.storeImm32(.t4, CH_AUX_U32, 0);
                }
                try m.jmp(rest_lbl);
                return;
            }

            const flags: u64 = @as(u64, @intFromBool(is_possessive)) << 32;
            try m.callC(@intFromPtr(&H.consumeAllSlow), &.{
                .{ .reg = .r_ctx },
                .{ .imm64 = @as(u64, pc_atom) | flags },
                .{ .reg = .r_pos },
                .{ .reg = .r_pos },
            });
            try m.branchCmpMem32Imm(.ne, .r_ctx, OFF_ERR_CODE, 0, err_exit);
            try m.mov64(.r_pos, .t0);
            if (!is_possessive) {
                try m.load64(.t0, .r_ctx, OFF_TMP1);
                try m.branchCmpImm64(.eq, .t0, -1, rest_lbl);
                try emitPushChoiceSlot(m, err_exit);
                try m.leaLabel(.t0, rest_lbl);
                try m.store64(.t4, CH_TARGET, .t0);
                try m.load64(.t0, .r_ctx, OFF_TMP1);
                try m.store64(.t4, CH_POS, .t0);
                try m.load64(.t0, .r_ctx, OFF_TMP0);
                try m.store64(.t4, CH_EXTRA, .t0);
                try m.storeImm8(.t4, CH_KIND, @backingInt(types.ChoiceKind.star_greedy_pos));
                try m.storeImm8(.t4, CH_FLAGS, 0);
                try m.storeImm32(.t4, CH_AUX_U32, 0);
            }
            try m.jmp(rest_lbl);
        }

        fn classifyGuaranteedAsciiAtom(m: *M, bytecode: []const u8, pc: usize, inst: format.Instruction) masm_mod.Error!?AsciiAtomKind {
            return switch (inst.opcode) {
                .CHAR32 => if (inst.operands[0] < 0x80) .{ .char32 = @intCast(inst.operands[0]) } else null,
                .CHAR_RANGE => if (inst.operands[1] < 0x80 and inst.operands[0] <= inst.operands[1])
                    .{ .range = .{ .lo = @intCast(inst.operands[0]), .hi = @intCast(inst.operands[1]) } }
                else
                    null,
                .CHAR_CLASS => blk: {
                    if (pc + 33 > bytecode.len) break :blk null;
                    const table = bytecode[pc + 1 ..][0..32];
                    if (!isAsciiOnlyBitmap(table)) break :blk null;
                    break :blk .{ .class_bmp = try m.addData(table, 16) };
                },
                else => null,
            };
        }

        noinline fn emitTestAsciiAtomJumpIfMatch(m: *M, atom: AsciiAtomKind, reg: Reg, target: Label) masm_mod.Error!void {
            switch (atom) {
                .char32 => |c| try m.branchCmpImm32(.eq, reg, c, target),
                .range => |r| {
                    try m.mov32(.t2, reg);
                    if (r.lo > 0) try m.sub32Imm(.t2, r.lo);
                    try m.branchCmpImm32(.u_le, .t2, r.hi - r.lo, target);
                },
                .class_bmp => |bmp_id| {
                    const skip = try m.newLabel();
                    try m.branchCmpImm32(.u_ge, reg, 128, skip);
                    try m.branchBitTestData(bmp_id, reg, true, target);
                    m.bind(skip);
                },
            }
        }

        noinline fn emitTestAsciiAtomJumpIfMismatch(m: *M, atom: AsciiAtomKind, reg: Reg, target: Label) masm_mod.Error!void {
            switch (atom) {
                .char32 => |c| try m.branchCmpImm32(.ne, reg, c, target),
                .range => |r| {
                    if (r.lo > 0) try m.sub32Imm(reg, r.lo);
                    try m.branchCmpImm32(.u_gt, reg, r.hi - r.lo, target);
                },
                .class_bmp => |bmp_id| {
                    try m.branchCmpImm32(.u_ge, reg, 128, target);
                    try m.branchBitTestData(bmp_id, reg, false, target);
                },
            }
        }

        fn matchDotStarAsciiLookahead(
            m: *M,
            bytecode: []const u8,
            star_splits: []const StarSplit,
            body_pc: usize,
            end_pc: usize,
        ) masm_mod.Error!?DotStarLookahead {
            if (body_pc >= end_pc) return null;
            const split_inst = format.decodeInstruction(bytecode, body_pc) catch return null;
            if (split_inst.opcode != .SPLIT_GREEDY and split_inst.opcode != .SPLIT) return null;
            const star = findStarSplit(star_splits, @intCast(body_pc)) orelse return null;
            const star_atom = format.decodeInstruction(bytecode, star.pc_atom) catch return null;
            if (star_atom.opcode != .CHAR and star_atom.opcode != .CHAR_ANY) return null;
            const rest_pc: usize = star.pc_rest;
            if (rest_pc >= end_pc) return null;
            const x_inst = format.decodeInstruction(bytecode, rest_pc) catch return null;
            if (rest_pc + x_inst.size != end_pc) return null;
            const ascii_x = (try classifyGuaranteedAsciiAtom(m, bytecode, rest_pc, x_inst)) orelse return null;
            return .{
                .dot_all = star_atom.opcode == .CHAR_ANY,
                .atom = ascii_x,
            };
        }

        fn matchSingleAsciiLookbehind(m: *M, bytecode: []const u8, body_pc: usize, end_pc: usize) masm_mod.Error!?AsciiAtomKind {
            if (body_pc >= end_pc) return null;
            const inst = format.decodeInstruction(bytecode, body_pc) catch return null;
            if (body_pc + inst.size != end_pc) return null;
            return classifyGuaranteedAsciiAtom(m, bytecode, body_pc, inst);
        }

        fn labelForPc(pc: usize, pc_to_idx: []const u32, labels: []const Label) ?Label {
            if (pc >= pc_to_idx.len) return null;
            const idx = pc_to_idx[pc];
            if (idx == INVALID_IDX) return null;
            return labels[idx];
        }
    };
}

// -------------------------------------------------------------- Pure analysis helpers

fn checkAutoPossessive(
    bytecode: []const u8,
    pc_atom: u32,
    atom_inst: format.Instruction,
    pc_rest: u32,
) AutoPossessiveKind {
    var pc: usize = pc_rest;
    var hops: usize = 0;
    while (pc < bytecode.len and hops < 8) : (hops += 1) {
        const inst = format.decodeInstruction(bytecode, pc) catch return .none;
        switch (inst.opcode) {
            .SAVE_START, .SAVE_END => pc += inst.size,
            .MATCH => return .match_follow,
            .STRING_END => return .disjoint_follow,
            .CHAR32 => {
                const c = inst.operands[0];
                if (c >= 0x80) return .none;
                const b: u8 = @intCast(c);
                const matches_atom: bool = switch (atom_inst.opcode) {
                    .CHAR32 => atom_inst.operands[0] == b,
                    .CHAR_RANGE => b >= atom_inst.operands[0] and b <= atom_inst.operands[1],
                    .CHAR_CLASS => blk: {
                        if (pc_atom + 33 > bytecode.len) break :blk true;
                        const tbl = bytecode[pc_atom + 1 ..][0..32];
                        break :blk (tbl[b >> 3] & (@as(u8, 1) << @as(u3, @truncate(b & 7)))) != 0;
                    },
                    else => true,
                };
                return if (!matches_atom) .disjoint_follow else .none;
            },
            else => return .none,
        }
    }
    return .none;
}

fn isAsciiOnlyBitmap(table: *const [32]u8) bool {
    for (table[16..32]) |b| if (b != 0) return false;
    return true;
}

fn isInlinableLazyAtom(bytecode: []const u8, pc: usize, inst: format.Instruction) bool {
    return switch (inst.opcode) {
        .CHAR, .CHAR_ANY => true,
        .CHAR32 => inst.operands[0] < 0x80,
        .CHAR_RANGE => inst.operands[1] < 0x80 and inst.operands[0] <= inst.operands[1],
        .CHAR_CLASS => pc + 33 <= bytecode.len and isAsciiOnlyBitmap(bytecode[pc + 1 ..][0..32]),
        else => false,
    };
}

fn jumpTarget(pc: usize, operand: u32) ?usize {
    const offset: i32 = @bitCast(operand);
    const dst: i64 = @as(i64, @intCast(pc)) + offset;
    if (dst < 0) return null;
    return @intCast(dst);
}

fn findStarSplit(list: []const StarSplit, pc: u32) ?StarSplit {
    if (list.len == 0) return null;
    if (list.len <= 8) {
        for (list) |s| if (s.pc == pc) return s;
        return null;
    }
    const i = std.sort.binarySearch(StarSplit, list, pc, struct {
        fn order(key: u32, s: StarSplit) std.math.Order {
            return std.math.order(key, s.pc);
        }
    }.order) orelse return null;
    return list[i];
}

fn findLookEnd(list: []const LookEnd, pc: u32) ?u32 {
    if (list.len == 0) return null;
    if (list.len <= 8) {
        for (list) |l| if (l.pc == pc) {
            if (l.end == std.math.maxInt(u32)) return null;
            return l.end;
        };
        return null;
    }
    const i = std.sort.binarySearch(LookEnd, list, pc, struct {
        fn order(key: u32, l: LookEnd) std.math.Order {
            return std.math.order(key, l.pc);
        }
    }.order) orelse return null;
    const end = list[i].end;
    if (end == std.math.maxInt(u32)) return null;
    return end;
}

fn findLinearSiteIdx(list: []const LinearSite, pc: u32) ?u32 {
    if (list.len == 0) return null;
    const i = std.sort.binarySearch(LinearSite, list, pc, struct {
        fn order(key: u32, s: LinearSite) std.math.Order {
            return std.math.order(key, s.pc);
        }
    }.order) orelse return null;
    return @intCast(i);
}

// -------------------------------------------------------------- Cross-ISA smoke test

test "compiler: emits valid u8+u16 machine code for all 3 backends (x86_64, aarch64, riscv64)" {
    const gpa = std.testing.allocator;
    // Minimal synthetic T2 bytecode: SAVE_START(1), CHAR32('a'), SAVE_END(1), BACK_REF(1), MATCH.
    const bytecode = [_]u8{
        @backingInt(Opcode.SAVE_START), 1,   0,
        @backingInt(Opcode.CHAR32),     'a', 0,
        0,                              0,   @backingInt(Opcode.SAVE_END),
        1,                              0,   @backingInt(Opcode.BACK_REF),
        1,                              0,   @backingInt(Opcode.MATCH),
    };
    const meta = try program_mod.buildMeta(gpa, &bytecode);
    defer meta.deinit(gpa);
    const pf: program_mod.T2Prefilter = .none;
    const input: CompileInput = .{
        .bytecode = &bytecode,
        .bt_meta = meta,
        .linear = &.{},
        .capture_slots = 2,
        .mark_slots = 0,
        .mode = .code_unit,
        .word_fold = false,
        .prefilter = &pf,
    };

    inline for (.{ Backend.x86_64, Backend.aarch64, Backend.riscv64 }) |b| {
        const raw = (try compileForBackend(b, gpa, &input)) orelse return error.TestUnexpectedResult;
        defer gpa.free(raw.code);
        try std.testing.expect(raw.entry_u16_off > raw.entry_u8_off);
        try std.testing.expect(raw.code.len > raw.entry_u16_off);
    }
}
