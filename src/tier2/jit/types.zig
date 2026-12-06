//! Shared POD `extern struct` layouts for the Tier 2 native JIT.
//!
//! Kept dependency-free so `executor/core.zig` (`Scratch`), `jit/abi.zig`,
//! and `jit/compiler.zig` can share exact machine-code layouts without any
//! circular imports.

const std = @import("std");

/// Sentinel for an unset capture boundary or failed helper position.
pub const NO_CAP: u64 = std.math.maxInt(u64);

/// Compact 16-byte capture slot (`start`, `end`; `NO_CAP` = unset).
/// Indexed in x86-64 by `shl idx, 4`.
pub const JitCap = extern struct {
    start: u64 = NO_CAP,
    end: u64 = NO_CAP,

    pub inline fn isValid(self: JitCap) bool {
        return self.start != NO_CAP and self.end != NO_CAP;
    }
};

/// 24-byte capture undo record (`SAVE_START` / `SAVE_END` / `CLEAR_CAPTURE` / `REPEAT_MARK`).
/// Indexed in x86-64 by `lea r, [idx + idx*2]; shl r, 3`.
pub const JitTrail = extern struct {
    slot: u32,
    _pad: u32 = 0,
    prev_start: u64,
    prev_end: u64,
};

pub const ChoiceKind = enum(u8) {
    alt = 0,
    /// Greedy star/plus over guaranteed 1-unit ASCII span (no `positions` array!).
    star_span_greedy = 1,
    /// Greedy star/plus backed by `Scratch.positions` (non-ASCII / multi-unit atoms).
    star_greedy_pos = 2,
    /// Lazy star (`*?`) with optional native fast-step stub in `extra`.
    star_lazy = 3,
    /// Lookaround barrier (`LOOKAHEAD` / `NEGATIVE_LOOKAHEAD` / `LOOKBEHIND*`).
    look = 4,
};

/// Flags stored in `JitChoice.flags`.
pub const CHOICE_FLAG_BACK: u8 = 1 << 0; // `alt`: backward jump (calls enterBackEdge)
pub const CHOICE_FLAG_LOOK_NEG: u8 = 1 << 0; // `look`: negative lookaround
pub const CHOICE_FLAG_LOOK_BWD: u8 = 1 << 1; // `look`: backward variable lookbehind (may end anywhere)

/// 48-byte backtrack choicepoint stored in `Scratch.jit_choices`.
/// Indexed in x86-64 by `lea r, [idx + idx*2]; shl r, 4`.
pub const JitChoice = extern struct {
    /// Native machine-code continuation address to jump to on backtrack.
    target_addr: u64,
    /// `alt`: saved pos. `star_span_greedy`: next pos to try.
    /// `star_greedy_pos`: next index in `positions`. `star_lazy`: current pos.
    /// `look`: pos where lookaround stands.
    pos: u64,
    /// `star_span_greedy`: `min_pos`. `star_greedy_pos`: `mark` in `positions`.
    /// `star_lazy`: native step-stub address (0 => use C helper).
    extra: u64,
    trail_h: u32,
    guard_h: u32,
    pos_h: u32,
    look_top: u32,
    kind: u8,
    flags: u8 = 0,
    _pad: u16 = 0,
    /// `alt` (when `CHOICE_FLAG_BACK` set): target bytecode PC for `enterBackEdge`.
    /// `star_lazy`: bytecode PC of the starred atom (for slow-path fallback).
    aux_u32: u32 = 0,
};

pub const JitStatus = enum(u32) {
    no_match = 0,
    matched = 1,
    err = 2,
    /// In-JIT unanchored search hit a non-single unit at `ctx.start_pos`;
    /// caller should advance via `Subject.advanceIndex` and re-enter.
    advance_slow = 3,
};

pub const JitErr = enum(u32) {
    none = 0,
    out_of_memory = 1,
    step_limit_exceeded = 2,
    backtrack_stack_exhausted = 3,
    invalid_charset = 4,
    unexpected_end_of_bytecode = 5,
    unknown_opcode = 6,
};

comptime {
    std.debug.assert(@sizeOf(JitCap) == 16);
    std.debug.assert(@sizeOf(JitTrail) == 24);
    std.debug.assert(@sizeOf(JitChoice) == 48);
}
