//! Start-position prefilters for T2's backtracker (Block 1 / B5).
//!
//! Analyzed once from the HIR when a pattern routes to the backtracker in
//! code-unit mode (`!unicode and !v`). Skips start positions where no match
//! can possibly begin before invoking `BacktrackerFor.run(0, pos)` — e.g.:
//! - `(?<=\$)\d+` jumps directly to positions after `'$'` via SIMD `memchr`;
//! - `<(\w+)>.*?<\/\1>` jumps directly to `'<'` via SIMD `memchr`;
//! - `\b(\w+) \1\b` jumps directly to ASCII word-start boundaries.
//!
//! Every rule is strictly conservative (zero false negatives) and leaves
//! `StepLimitExceeded` semantics untouched for patterns starting with a
//! lookahead.

const std = @import("std");
const hir = @import("ir").hir;
const tier0_pf = @import("tier0").prefilter;

pub const max_lit_len: usize = 32;

pub const T2Prefilter = union(enum) {
    none,
    /// Root starts with unmultiline `^`: only position 0 can match.
    anchored,
    /// Every match starts with this pure ASCII literal (len >= 1).
    start_literal: Lit,
    /// Every match is preceded by this fixed-length pure ASCII literal
    /// (from a leading positive lookbehind `(?<=L)`): search for `L` and
    /// try `found + L.len`.
    lookbehind_literal: Lit,
    /// Every match starts with `\b` followed immediately by an ASCII `\w`
    /// character (`[0-9A-Za-z_]`, when `!word_fold`): only positions where
    /// `isAsciiWord(input[pos]) and (pos == 0 or !isAsciiWord(input[pos - 1]))`.
    word_start_ascii,
    /// Selective ASCII first-byte set (<= 32 allowed bytes, no non-ASCII).
    first_ascii: FirstAscii,

    pub const Lit = struct {
        buf: [max_lit_len]u8 = undefined,
        len: u8 = 0,
        rare: [2]u8 = .{ 0, 0 },

        pub inline fn slice(self: *const Lit) []const u8 {
            return self.buf[0..self.len];
        }
    };

    pub const FirstAscii = struct {
        mask: [2]u64 = .{ 0, 0 },
        single: ?u8 = null,

        pub inline fn has(self: *const FirstAscii, b: u8) bool {
            return (self.mask[b >> 6] & (@as(u64, 1) << @as(u6, @intCast(b & 63)))) != 0;
        }
    };

    /// Next candidate start position `>= pos` in `input` (code-unit mode,
    /// `!sticky`), or `null` if no match can start at or after `pos`.
    pub fn next(self: *const T2Prefilter, comptime Unit: type, input: []const Unit, pos: usize) ?usize {
        return switch (self.*) {
            .none => pos,
            .anchored => if (pos == 0) 0 else null,
            .start_literal => |*l| findAsciiLit(Unit, input, pos, l),
            .lookbehind_literal => |*l| blk: {
                const len: usize = l.len;
                if (input.len < len) break :blk null;
                const search_from = if (pos >= len) pos - len else 0;
                const at = findAsciiLit(Unit, input, search_from, l) orelse break :blk null;
                const cand = at + len;
                break :blk if (cand <= input.len) cand else null;
            },
            .word_start_ascii => blk: {
                var i = pos;
                while (i < input.len) : (i += 1) {
                    if (isAsciiWord(Unit, input[i]) and (i == 0 or !isAsciiWord(Unit, input[i - 1]))) {
                        break :blk i;
                    }
                }
                break :blk null;
            },
            .first_ascii => |*f| blk: {
                if (f.single) |b| break :blk std.mem.indexOfScalarPos(Unit, input, pos, @as(Unit, b));
                var i = pos;
                while (i < input.len) : (i += 1) {
                    const u = input[i];
                    if (u < 0x80 and f.has(@intCast(u))) break :blk i;
                }
                break :blk null;
            },
        };
    }
};

inline fn isAsciiWord(comptime Unit: type, u: Unit) bool {
    if (u >= 0x80) return false;
    const b: u8 = @intCast(u);
    return (b >= '0' and b <= '9') or (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or b == '_';
}

fn findAsciiLit(comptime Unit: type, input: []const Unit, start: usize, l: *const T2Prefilter.Lit) ?usize {
    const s = l.slice();
    if (s.len == 1) return std.mem.indexOfScalarPos(Unit, input, start, @as(Unit, s[0]));
    const rare: [2]usize = .{ l.rare[0], l.rare[1] };
    if (Unit == u8) return tier0_pf.findLiteralPair(u8, input, start, s, rare);
    var buf16: [max_lit_len]u16 = undefined;
    for (s, 0..) |b, i| buf16[i] = b;
    return tier0_pf.findLiteralPair(u16, input, start, buf16[0..s.len], rare);
}

/// Analyze `root` (HIR) in code-unit mode and return a conservative start
/// prefilter for the backtracker. Returns `.none` under `code_point` mode.
pub fn analyze(root: *const hir.Node, code_point: bool, word_fold: bool) T2Prefilter {
    if (code_point) return .none;
    return analyzeNode(root, .{}, word_fold);
}

fn analyzeNode(node: *const hir.Node, flags: hir.Flags, word_fold: bool) T2Prefilter {
    switch (node.*) {
        .modifier_scope => |m| return analyzeNode(m.body, m.flags, word_fold),
        .capture => |c| return analyzeNode(c.body, flags, word_fold),
        .assert => |a| {
            if (a == .caret and !flags.multiline) return .anchored;
            return .none;
        },
        .literal => |l| {
            if (extractLit(l, flags)) |lit| return .{ .start_literal = lit };
            return .none;
        },
        .char_set => |cs| {
            if (extractFirstAscii(cs)) |fa| return .{ .first_ascii = fa };
            return .none;
        },
        .repeat => |r| {
            if (r.min == 0) return .none;
            return analyzeNode(r.body, flags, word_fold);
        },
        .look => |lk| {
            if (lk.behind and !lk.negated) {
                if (extractPureLitNode(lk.body, flags)) |lit| {
                    return .{ .lookbehind_literal = lit };
                }
            }
            return .none;
        },
        .seq => |items| {
            if (items.len == 0) return .none;
            var saw_wb = false;
            for (items) |item| {
                switch (item.*) {
                    .empty => continue,
                    .assert => |a| {
                        if (a == .caret and !flags.multiline) return .anchored;
                        if (a == .word_boundary) saw_wb = true;
                        continue;
                    },
                    .look => |lk| {
                        if (lk.behind and !lk.negated) {
                            if (extractPureLitNode(lk.body, flags)) |lit| {
                                return .{ .lookbehind_literal = lit };
                            }
                        }
                        // Conservative: do not skip past arbitrary lookarounds
                        // so `StepLimitExceeded` behavior on leading lookaheads
                        // stays unchanged.
                        return .none;
                    },
                    else => {
                        if (saw_wb and !word_fold and startsWithAsciiWord(item, flags)) {
                            return .word_start_ascii;
                        }
                        return analyzeNode(item, flags, word_fold);
                    },
                }
            }
            return .none;
        },
        else => return .none,
    }
}

fn extractLit(l: hir.Literal, flags: hir.Flags) ?T2Prefilter.Lit {
    if (l.units.len == 0) return null;
    const n = @min(l.units.len, max_lit_len);
    var out: T2Prefilter.Lit = .{ .len = @intCast(n) };
    for (l.units[0..n], 0..) |u, i| {
        if (u.raw_byte or u.value >= 0x80) return null;
        const b: u8 = @intCast(u.value);
        if (flags.ignore_case and ((b | 0x20) >= 'a' and (b | 0x20) <= 'z')) return null;
        out.buf[i] = b;
    }
    const rare = tier0_pf.rarePair(u8, out.buf[0..n]);
    out.rare = .{ @intCast(rare[0]), @intCast(rare[1]) };
    return out;
}

/// Extract a full pure ASCII literal from `node` (used for fixed positive
/// lookbehind bodies like `(?<=\$)` or `(?<=foo)`).
fn extractPureLitNode(node: *const hir.Node, flags: hir.Flags) ?T2Prefilter.Lit {
    switch (node.*) {
        .modifier_scope => |m| return extractPureLitNode(m.body, m.flags),
        .literal => |l| {
            // Must cover the entire lookbehind body without truncation.
            if (l.units.len == 0 or l.units.len > max_lit_len) return null;
            return extractLit(l, flags);
        },
        .seq => |items| {
            var out: T2Prefilter.Lit = .{};
            var blen: usize = 0;
            for (items) |it| {
                if (it.* == .empty) continue;
                const sub = extractPureLitNode(it, flags) orelse return null;
                if (blen + sub.len > max_lit_len) return null;
                @memcpy(out.buf[blen..][0..sub.len], sub.slice());
                blen += sub.len;
            }
            if (blen == 0) return null;
            out.len = @intCast(blen);
            const rare = tier0_pf.rarePair(u8, out.buf[0..blen]);
            out.rare = .{ @intCast(rare[0]), @intCast(rare[1]) };
            return out;
        },
        else => return null,
    }
}

fn extractFirstAscii(cs: hir.CharSetNode) ?T2Prefilter.FirstAscii {
    if (cs.inverted) return null;
    const ranges = cs.set.ranges;
    if (ranges.len == 0 or ranges[ranges.len - 1].hi >= 0x80) return null;
    var count: usize = 0;
    for (ranges) |r| count += r.hi - r.lo + 1;
    if (count == 0 or count > 32) return null;
    var fa: T2Prefilter.FirstAscii = .{};
    var single: u8 = 0;
    for (ranges) |r| {
        for (r.lo..r.hi + 1) |c| {
            const b: u8 = @intCast(c);
            fa.mask[b >> 6] |= @as(u64, 1) << @as(u6, @intCast(b & 63));
            single = b;
        }
    }
    if (count == 1) fa.single = single;
    return fa;
}

/// Whether every match of `node` must begin with an ASCII `\w` character.
fn startsWithAsciiWord(node: *const hir.Node, flags: hir.Flags) bool {
    switch (node.*) {
        .modifier_scope => |m| return startsWithAsciiWord(m.body, m.flags),
        .capture => |c| return startsWithAsciiWord(c.body, flags),
        .repeat => |r| return r.min >= 1 and startsWithAsciiWord(r.body, flags),
        .seq => |items| {
            for (items) |it| {
                if (it.* == .empty or it.* == .assert) continue;
                return startsWithAsciiWord(it, flags);
            }
            return false;
        },
        .literal => |l| {
            if (l.units.len == 0) return false;
            const u = l.units[0];
            return !u.raw_byte and u.value < 0x80 and isAsciiWord(u8, @intCast(u.value));
        },
        .char_set => |cs| {
            if (cs.inverted) return false;
            const ranges = cs.set.ranges;
            if (ranges.len == 0 or ranges[ranges.len - 1].hi >= 0x80) return false;
            for (ranges) |r| {
                for (r.lo..r.hi + 1) |c| {
                    if (!isAsciiWord(u8, @intCast(c))) return false;
                }
            }
            return true;
        },
        else => return false,
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn litNode(comptime s: []const u8) hir.Node {
    const units = comptime blk: {
        var u: [s.len]hir.LitUnit = undefined;
        for (s, 0..) |c, i| u[i] = .{ .value = c };
        const out = u;
        break :blk out;
    };
    return .{ .literal = .{ .units = &units } };
}

test "t2 prefilter: lookbehind_literal, start_literal, word_start_ascii, anchored" {
    const dollar = litNode("$");
    const lb: hir.Node = .{ .look = .{ .behind = true, .negated = false, .body = &dollar } };
    const d_set = [_]@import("ir").charset.Range{.{ .lo = '0', .hi = '9' }};
    const d_node: hir.Node = .{ .char_set = .{ .set = .{ .ranges = &d_set }, .inverted = false, .encoding_hint = .set } };
    const d_plus: hir.Node = .{ .repeat = .{ .min = 1, .max = null, .policy = .greedy, .syntax_form = .plus, .body = &d_node } };
    const lb_seq: hir.Node = .{ .seq = &.{ &lb, &d_plus } };
    const pf_lb = analyze(&lb_seq, false, false);
    try testing.expectEqual(.lookbehind_literal, std.meta.activeTag(pf_lb));
    try testing.expectEqual(@as(?usize, 6), pf_lb.next(u8, "cost $450", 0));
    try testing.expectEqual(@as(?usize, 6), pf_lb.next(u8, "cost $450", 6));
    try testing.expectEqual(@as(?usize, null), pf_lb.next(u8, "cost $450", 7));

    // Overlapping lookbehind literal `(?<=aa)`:
    const aa = litNode("aa");
    const lb_aa: hir.Node = .{ .look = .{ .behind = true, .negated = false, .body = &aa } };
    const seq_aa: hir.Node = .{ .seq = &.{ &lb_aa, &d_node } };
    const pf_aa = analyze(&seq_aa, false, false);
    try testing.expectEqual(@as(?usize, 2), pf_aa.next(u8, "aaa9", 0));
    try testing.expectEqual(@as(?usize, 3), pf_aa.next(u8, "aaa9", 3));

    // Start literal `<(\w+)>`:
    const lt = litNode("<");
    const seq_lt: hir.Node = .{ .seq = &.{ &lt, &d_plus } };
    const pf_lt = analyze(&seq_lt, false, false);
    try testing.expectEqual(.start_literal, std.meta.activeTag(pf_lt));
    try testing.expectEqual(@as(?usize, 4), pf_lt.next(u8, "abc <123>", 0));

    // Word start `\b(\w+)`:
    const wb: hir.Node = .{ .assert = .word_boundary };
    const g1: hir.Node = .{ .capture = .{ .index = 1, .name = null, .body = &d_plus } };
    const seq_wb: hir.Node = .{ .seq = &.{ &wb, &g1 } };
    const pf_wb = analyze(&seq_wb, false, false);
    try testing.expectEqual(.word_start_ascii, std.meta.activeTag(pf_wb));
    try testing.expectEqual(@as(?usize, 0), pf_wb.next(u8, "that that", 0));
    try testing.expectEqual(@as(?usize, 5), pf_wb.next(u8, "that that", 1));
    try testing.expectEqual(@as(?usize, null), pf_wb.next(u8, "that that", 6));

    // Code-point mode disables prefilter conservatively.
    try testing.expectEqual(.none, std.meta.activeTag(analyze(&lb_seq, true, false)));
}
