//! Tier 2 native JIT entry point: compilation and execution for both `u8` (WTF-8)
//! and `u16` (UTF-16) subjects.

const std = @import("std");
const jit = @import("jit");
const subject_mod = @import("subject");
const Subject = subject_mod.Subject;
const Mode = subject_mod.Mode;

pub const types = @import("types.zig");
pub const abi = @import("abi.zig");
pub const compiler = @import("compiler.zig");

pub const CompiledJit = compiler.CompiledJit;
pub const CompileInput = compiler.CompileInput;
pub const compile = compiler.compile;
pub const enabled: bool = jit.enabled;
pub const activeLiveAllocations = jit.code_memory.activeSlabLiveAllocations;
pub const purgeEmptySlabs = jit.code_memory.purgeEmptySlabs;

const core_mod = @import("../executor/core.zig");
const backtrack_mod = @import("../executor/backtrack.zig");
const program_mod = @import("../program.zig");
const Scratch = core_mod.Scratch;
const ExecLimits = backtrack_mod.ExecLimits;
const T2Prefilter = program_mod.T2Prefilter;
const LinearSite = program_mod.LinearSite;
const CharSet = @import("ir").charset.CharSet;
const tier0 = @import("tier0");

const INLINE_JIT_CAPS = 16;

pub const ExecParams = struct {
    bytecode: []const u8,
    charsets: []const CharSet,
    linear: []const LinearSite,
    linear_programs: []const tier0.Program,
    prefilter: T2Prefilter,
    capture_slots: usize,
    mark_slots: usize,
    mode: Mode,
    word_fold: bool,
};

pub const MatchError = backtrack_mod.BacktrackerFor(u8).MatchError;

/// Execute a JIT-compiled Tier 2 regex over `input` (`u8` WTF-8 or `u16` UTF-16).
/// Caller has already validated `slots.len`, `index <= input.len`, `isPosition(index)`,
/// and acquired `scratch`. Marked `noinline` so `Matcher.exec` keeps a minimal
/// Debug stack frame (`D14`/`D15` 64 KiB thread-stack safety).
pub noinline fn exec(
    comptime Unit: type,
    compiled: *const CompiledJit,
    params: ExecParams,
    input: []const Unit,
    index: usize,
    sticky: bool,
    scratch: *Scratch,
    slots: []?usize,
    limits: ExecLimits,
) MatchError!bool {
    comptime std.debug.assert(Unit == u8 or Unit == u16);

    const total_slots = params.capture_slots + params.mark_slots;
    var inline_caps: [INLINE_JIT_CAPS]types.JitCap = @splat(.{});
    const caps_slice: []types.JitCap = if (total_slots <= INLINE_JIT_CAPS)
        inline_caps[0..total_slots]
    else blk: {
        if (scratch.jit_caps.len < total_slots) {
            scratch.gpa.free(scratch.jit_caps);
            scratch.jit_caps = &.{};
            scratch.jit_caps = try scratch.gpa.alloc(types.JitCap, total_slots);
        }
        const s = scratch.jit_caps[0..total_slots];
        @memset(s, .{});
        break :blk s;
    };

    // Invalidate LookLinear memo for this execution (exact mirror of backtrack.zig).
    if (params.linear.len > 0) {
        scratch.look_gen +%= 1;
        if (scratch.look_gen == 0) {
            for (scratch.look_memo.items) |*m| m.begin(0);
            scratch.look_gen = 1;
        }
    }

    // Ensure scratch auxiliary stacks start clean and always leave clean.
    scratch.loop_guard.clearRetainingCapacity();
    scratch.guard_set.clearRetainingCapacity();
    scratch.positions.clearRetainingCapacity();
    defer {
        abi.truncateGuardsRaw(scratch, 0);
        scratch.positions.clearRetainingCapacity();
        scratch.jit_choices.clearRetainingCapacity();
        scratch.jit_trail.clearRetainingCapacity();
    }

    const rt: abi.RuntimeView = .{
        .bytecode = params.bytecode,
        .charsets = params.charsets,
        .linear = params.linear,
        .linear_programs = params.linear_programs,
        .mode = params.mode,
        .word_fold = params.word_fold,
        .limits = limits,
    };

    const use_in_jit_search: bool = !sticky and switch (params.prefilter) {
        .none, .word_start_ascii => true,
        .first_ascii => |f| f.single == null,
        else => false,
    };

    const init_steps: u64 = if (limits.max_steps > 0) limits.max_steps else std.math.maxInt(u64);
    var ctx: abi.JitCtx = .{
        .input_ptr = @intFromPtr(input.ptr),
        .input_len = input.len,
        .pos = index,
        .steps_left = init_steps,
        .choices_ptr = scratch.jit_choices.items.ptr,
        .trail_ptr = scratch.jit_trail.items.ptr,
        .caps_ptr = caps_slice.ptr,
        .look_evals_ptr = &scratch.look_evals,
        .choices_len = 0,
        .choices_limit = 0,
        .trail_len = 0,
        .trail_limit = 0,
        .caps_len = @intCast(total_slots),
        .look_top = 0,
        .guard_len = 0,
        .pos_len = 0,
        .caps_dirty = 0,
        .err_code = 0,
        .start_pos = index,
        .init_steps = init_steps,
        .tmp0 = 0,
        .tmp1 = types.NO_CAP,
        .in_jit_search = @intFromBool(use_in_jit_search),
        .scratch = scratch,
        .runtime = &rt,
        .max_steps = limits.max_steps,
        .mode_u8 = @backingInt(params.mode),
        .word_fold = @intFromBool(params.word_fold),
    };
    abi.computeLimits(&ctx, scratch, &rt);

    const entry = compiled.entryFor(Unit);
    const subj: Subject = if (Unit == u8) .{ .wtf8 = input } else .{ .utf16 = input };

    var pos = index;
    while (pos <= input.len) {
        if (!sticky) {
            pos = params.prefilter.next(Unit, input, pos) orelse break;
        }
        ctx.choices_len = 0;
        ctx.trail_len = 0;
        ctx.look_top = 0;
        ctx.pos_len = 0;
        ctx.err_code = 0;
        ctx.steps_left = init_steps;
        ctx.start_pos = pos;
        ctx.pos = pos;

        const status: types.JitStatus = @fromBackingInt(@intCast(entry(&ctx)));
        switch (status) {
            .matched => {
                slots[0] = @intCast(ctx.start_pos);
                slots[1] = @intCast(ctx.pos);
                var g: usize = 1;
                while (g < params.capture_slots) : (g += 1) {
                    const c = caps_slice[g];
                    slots[2 * g] = if (c.start == types.NO_CAP) null else @intCast(c.start);
                    slots[2 * g + 1] = if (c.end == types.NO_CAP) null else @intCast(c.end);
                }
                return true;
            },
            .no_match => {
                if (sticky or use_in_jit_search) break;
                if (pos < input.len and isSingleUnit(Unit, input[pos])) {
                    pos += 1;
                } else {
                    pos = subj.advanceIndex(params.mode, pos);
                }
            },
            .advance_slow => {
                pos = subj.advanceIndex(params.mode, @intCast(ctx.start_pos));
            },
            .err => return mapError(@fromBackingInt(@intCast(ctx.err_code))),
        }
    }

    return false;
}

inline fn isSingleUnit(comptime Unit: type, u: Unit) bool {
    return if (Unit == u8) u < 0x80 else (u < 0xD800 or u > 0xDFFF);
}

fn mapError(code: types.JitErr) MatchError {
    return switch (code) {
        .out_of_memory => error.OutOfMemory,
        .step_limit_exceeded => error.StepLimitExceeded,
        .backtrack_stack_exhausted => error.BacktrackStackExhausted,
        .invalid_charset => error.InvalidCharSet,
        .unexpected_end_of_bytecode => error.UnexpectedEndOfBytecode,
        .unknown_opcode => error.UnknownOpcode,
        .none => error.UnknownOpcode,
    };
}

test {
    _ = types;
    _ = abi;
    _ = compiler;
}
