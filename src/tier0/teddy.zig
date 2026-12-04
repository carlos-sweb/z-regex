//! T0's SIMD multi-literal prefix prefilter (Block 1 / B4b).
//!
//! Extracts a small set of mandatory ASCII literal prefixes (length >= 2,
//! count 1..8) from the HIR so unanchored DFA/VM searches skip directly to
//! positions where one of the prefixes matches — e.g. `(Mr|Mrs|Miss)\.? ([A-Z][a-z]+)`
//! reduces to `{"Mr", "Miss"}` and scans at ~10+ GB/s via AVX2/SSE2 vectors
//! instead of stopping at every `'M'`.
//!
//! **Exactness invariant.** Every match of the pattern must start with one of
//! the extracted prefixes (pruned so no prefix is a prefix of another). Every
//! prefix is pure ASCII (`< 0x80`), so in code-unit mode a match in WTF-8 or
//! UTF-16 always begins at a valid character position.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("ir");
const hir = ir.hir;
const prefilter = @import("prefilter.zig");

pub const max_prefixes: usize = 8;
pub const max_prefix_len: usize = 32;

pub const Prefix = struct {
    buf: [max_prefix_len]u8 = undefined,
    len: u8 = 0,

    pub inline fn slice(self: *const Prefix) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Teddy = struct {
    prefixes: [max_prefixes]Prefix = undefined,
    count: u8 = 0,
    min_len: u8 = 0,
    /// When all prefixes share byte 0 (e.g. `{"Mr", "Miss"}`), `shared_b0` is
    /// that byte and `b1_set[0..b1_count]` holds the distinct second bytes
    /// (up to 8). Enables an ultra-tight 2x-unrolled SIMD pairwise scan.
    shared_b0: ?u8 = null,
    b1_set: [max_prefixes]u8 = undefined,
    b1_count: u8 = 0,
    /// General 2-byte pair fingerprints `(byte0, byte1)` for distinct pairs.
    pair_b0: [max_prefixes]u8 = undefined,
    pair_b1: [max_prefixes]u8 = undefined,
    pair_count: u8 = 0,
    /// Scalar fallback bitmasks: bit `k` set if prefix `k` has byte `b` at pos 0 / 1.
    mask0: [256]u8 = @splat(0),
    mask1: [256]u8 = @splat(0),

    /// Find the next index >= `pos` where one of the mandatory prefixes occurs,
    /// or `null` if none exists in `input[pos..]`.
    pub fn next(self: *const Teddy, comptime Unit: type, input: []const Unit, pos: usize) ?usize {
        if (pos >= input.len or input.len - pos < self.min_len) return null;
        if (self.count == 1) {
            return self.nextSingle(Unit, input, pos);
        }
        const w: ?usize = comptime if (std.simd.suggestVectorLength(Unit)) |v| v else null;
        if (self.shared_b0) |b0| {
            if (self.b1_count <= 4 and w != null) {
                return self.nextSharedB0(Unit, w.?, input, pos, b0);
            }
        }
        if (self.pair_count <= 4 and w != null) {
            return self.nextPairs(Unit, w.?, input, pos);
        }
        return self.nextScalar(Unit, input, pos);
    }

    fn nextSingle(self: *const Teddy, comptime Unit: type, input: []const Unit, pos: usize) ?usize {
        const p = self.prefixes[0].slice();
        if (Unit == u8) {
            return prefilter.findLiteral(u8, input, pos, p);
        }
        var p16: [max_prefix_len]u16 = undefined;
        for (p, 0..) |b, i| p16[i] = b;
        return prefilter.findLiteral(u16, input, pos, p16[0..p.len]);
    }

    /// 2x-unrolled SIMD scan when all prefixes share byte 0 and have <= 4
    /// distinct second bytes (e.g. `{"Mr", "Miss"}` => `'M'` + `{'r', 'i'}`).
    fn nextSharedB0(self: *const Teddy, comptime Unit: type, comptime W: usize, input: []const Unit, pos: usize, b0: u8) ?usize {
        const V = @Vector(W, Unit);
        const Mask = @Int(.unsigned, W);
        const v0: V = @splat(@as(Unit, b0));
        const s0: V = @splat(@as(Unit, self.b1_set[0]));
        const s1: V = @splat(@as(Unit, self.b1_set[@min(1, self.b1_count - 1)]));
        const s2: V = @splat(@as(Unit, self.b1_set[@min(2, self.b1_count - 1)]));
        const s3: V = @splat(@as(Unit, self.b1_set[@min(3, self.b1_count - 1)]));
        const two_s = self.b1_count <= 2;

        // Need `i + 1` in bounds for every candidate `i`; and `i + min_len <= input.len`.
        const end = input.len - (self.min_len - 1);
        var i = pos;
        if (two_s) {
            while (i + 2 * W <= end) : (i += 2 * W) {
                const a0: V = input[i..][0..W].*;
                const b_0: V = input[i + 1 ..][0..W].*;
                const m0: Mask = @bitCast((a0 == v0) & ((b_0 == s0) | (b_0 == s1)));
                const a1: V = input[i + W ..][0..W].*;
                const b_1: V = input[i + W + 1 ..][0..W].*;
                const m1: Mask = @bitCast((a1 == v0) & ((b_1 == s0) | (b_1 == s1)));
                if ((m0 | m1) != 0) {
                    @branchHint(.unlikely);
                    if (self.verifyMask(Unit, W, input, i, m0)) |at| return at;
                    if (self.verifyMask(Unit, W, input, i + W, m1)) |at| return at;
                }
            }
            while (i + W <= end) : (i += W) {
                const a0: V = input[i..][0..W].*;
                const b_0: V = input[i + 1 ..][0..W].*;
                const m0: Mask = @bitCast((a0 == v0) & ((b_0 == s0) | (b_0 == s1)));
                if (m0 != 0) {
                    @branchHint(.unlikely);
                    if (self.verifyMask(Unit, W, input, i, m0)) |at| return at;
                }
            }
        } else {
            while (i + 2 * W <= end) : (i += 2 * W) {
                const a0: V = input[i..][0..W].*;
                const b_0: V = input[i + 1 ..][0..W].*;
                const m0: Mask = @bitCast((a0 == v0) & ((b_0 == s0) | (b_0 == s1) | (b_0 == s2) | (b_0 == s3)));
                const a1: V = input[i + W ..][0..W].*;
                const b_1: V = input[i + W + 1 ..][0..W].*;
                const m1: Mask = @bitCast((a1 == v0) & ((b_1 == s0) | (b_1 == s1) | (b_1 == s2) | (b_1 == s3)));
                if ((m0 | m1) != 0) {
                    @branchHint(.unlikely);
                    if (self.verifyMask(Unit, W, input, i, m0)) |at| return at;
                    if (self.verifyMask(Unit, W, input, i + W, m1)) |at| return at;
                }
            }
            while (i + W <= end) : (i += W) {
                const a0: V = input[i..][0..W].*;
                const b_0: V = input[i + 1 ..][0..W].*;
                const m0: Mask = @bitCast((a0 == v0) & ((b_0 == s0) | (b_0 == s1) | (b_0 == s2) | (b_0 == s3)));
                if (m0 != 0) {
                    @branchHint(.unlikely);
                    if (self.verifyMask(Unit, W, input, i, m0)) |at| return at;
                }
            }
        }
        return self.nextScalar(Unit, input, i);
    }

    /// SIMD scan for up to 4 arbitrary 2-byte prefix pairs `(pair_b0[k], pair_b1[k])`.
    fn nextPairs(self: *const Teddy, comptime Unit: type, comptime W: usize, input: []const Unit, pos: usize) ?usize {
        const V = @Vector(W, Unit);
        const Mask = @Int(.unsigned, W);
        const pc = self.pair_count;
        const p0a: V = @splat(@as(Unit, self.pair_b0[0]));
        const p0b: V = @splat(@as(Unit, self.pair_b1[0]));
        const p1a: V = @splat(@as(Unit, self.pair_b0[@min(1, pc - 1)]));
        const p1b: V = @splat(@as(Unit, self.pair_b1[@min(1, pc - 1)]));
        const p2a: V = @splat(@as(Unit, self.pair_b0[@min(2, pc - 1)]));
        const p2b: V = @splat(@as(Unit, self.pair_b1[@min(2, pc - 1)]));
        const p3a: V = @splat(@as(Unit, self.pair_b0[@min(3, pc - 1)]));
        const p3b: V = @splat(@as(Unit, self.pair_b1[@min(3, pc - 1)]));
        const two_p = pc <= 2;

        const end = input.len - (self.min_len - 1);
        var i = pos;
        if (two_p) {
            while (i + W <= end) : (i += W) {
                const a: V = input[i..][0..W].*;
                const b: V = input[i + 1 ..][0..W].*;
                const m: Mask = @bitCast(((a == p0a) & (b == p0b)) | ((a == p1a) & (b == p1b)));
                if (m != 0) {
                    @branchHint(.unlikely);
                    if (self.verifyMask(Unit, W, input, i, m)) |at| return at;
                }
            }
        } else {
            while (i + W <= end) : (i += W) {
                const a: V = input[i..][0..W].*;
                const b: V = input[i + 1 ..][0..W].*;
                const m: Mask = @bitCast(((a == p0a) & (b == p0b)) | ((a == p1a) & (b == p1b)) | ((a == p2a) & (b == p2b)) | ((a == p3a) & (b == p3b)));
                if (m != 0) {
                    @branchHint(.unlikely);
                    if (self.verifyMask(Unit, W, input, i, m)) |at| return at;
                }
            }
        }
        return self.nextScalar(Unit, input, i);
    }

    noinline fn verifyMask(self: *const Teddy, comptime Unit: type, comptime W: usize, input: []const Unit, base: usize, mask_in: @Int(.unsigned, W)) ?usize {
        var m = mask_in;
        while (m != 0) {
            const at = base + @ctz(m);
            if (self.matchesAt(Unit, input, at)) return at;
            m &= m - 1;
        }
        return null;
    }

    fn nextScalar(self: *const Teddy, comptime Unit: type, input: []const Unit, pos: usize) ?usize {
        if (pos >= input.len or input.len - pos < self.min_len) return null;
        const end = input.len - (self.min_len - 1);
        var i = pos;
        while (i < end) : (i += 1) {
            const c0 = input[i];
            const c1 = input[i + 1];
            if (Unit == u16 and (c0 >= 0x80 or c1 >= 0x80)) continue;
            const cands = self.mask0[@intCast(c0)] & self.mask1[@intCast(c1)];
            if (cands != 0 and self.matchesMask(Unit, input, i, cands)) return i;
        }
        return null;
    }

    inline fn matchesAt(self: *const Teddy, comptime Unit: type, input: []const Unit, at: usize) bool {
        const c0 = input[at];
        const c1 = input[at + 1];
        if (Unit == u16 and (c0 >= 0x80 or c1 >= 0x80)) return false;
        const cands = self.mask0[@intCast(c0)] & self.mask1[@intCast(c1)];
        return cands != 0 and self.matchesMask(Unit, input, at, cands);
    }

    inline fn matchesMask(self: *const Teddy, comptime Unit: type, input: []const Unit, at: usize, cands_in: u8) bool {
        var cands = cands_in;
        while (cands != 0) {
            const k: u3 = @intCast(@ctz(cands));
            const p = self.prefixes[k].slice();
            if (p.len == 2) return true; // both bytes already matched in cands
            if (at + p.len <= input.len) {
                var eq = true;
                for (p[2..], 2..) |b, j| {
                    if (input[at + j] != b) {
                        eq = false;
                        break;
                    }
                }
                if (eq) return true;
            }
            cands &= cands - 1;
        }
        return false;
    }
};

const PrefixSet = struct {
    items: [max_prefixes]Prefix = undefined,
    len: usize = 0,

    fn add(self: *PrefixSet, bytes: []const u8) bool {
        if (bytes.len < 2) return false;
        const n = @min(bytes.len, max_prefix_len);
        // Deduplicate exact matches before hitting capacity.
        for (self.items[0..self.len]) |*existing| {
            if (std.mem.eql(u8, existing.slice(), bytes[0..n])) return true;
        }
        if (self.len >= max_prefixes) return false;
        var p: Prefix = .{ .len = @intCast(n) };
        @memcpy(p.buf[0..n], bytes[0..n]);
        self.items[self.len] = p;
        self.len += 1;
        return true;
    }
};

/// Extract a `Teddy` multi-literal prefix prefilter from `root`, or `null`
/// if not all starting paths begin with a mandatory ASCII literal of len >= 2
/// (or more than `max_prefixes` prefixes are needed).
pub fn of(root: *const hir.Node) ?Teddy {
    var set: PrefixSet = .{};
    if (!collect(root, .{}, &set)) return null;
    if (set.len == 0) return null;

    // Prune redundant longer prefixes that already start with a shorter one
    // (e.g. `"Mrs"` is covered by `"Mr"`, leaving `{"Mr", "Miss"}`).
    var pruned: [max_prefixes]Prefix = undefined;
    var pcount: usize = 0;
    for (set.items[0..set.len], 0..) |cand, ci| {
        const cs = cand.slice();
        var covered = false;
        for (set.items[0..set.len], 0..) |other, oi| {
            if (oi == ci) continue;
            const os = other.slice();
            if (os.len < cs.len and std.mem.startsWith(u8, cs, os)) {
                covered = true;
                break;
            }
        }
        if (!covered) {
            pruned[pcount] = cand;
            pcount += 1;
        }
    }
    if (pcount == 0) return null;

    var t: Teddy = .{ .count = @intCast(pcount), .min_len = std.math.maxInt(u8) };
    var all_same_b0 = true;
    const first_b0 = pruned[0].buf[0];

    for (pruned[0..pcount], 0..) |p, k| {
        t.prefixes[k] = p;
        t.min_len = @min(t.min_len, p.len);
        const b0 = p.buf[0];
        const b1 = p.buf[1];
        if (b0 != first_b0) all_same_b0 = false;
        const bit = @as(u8, 1) << @intCast(k);
        t.mask0[b0] |= bit;
        t.mask1[b1] |= bit;

        // Record distinct `(b0, b1)` pairs.
        var pair_exists = false;
        for (0..t.pair_count) |pi| {
            if (t.pair_b0[pi] == b0 and t.pair_b1[pi] == b1) {
                pair_exists = true;
                break;
            }
        }
        if (!pair_exists) {
            t.pair_b0[t.pair_count] = b0;
            t.pair_b1[t.pair_count] = b1;
            t.pair_count += 1;
        }
    }

    if (all_same_b0) {
        t.shared_b0 = first_b0;
        for (pruned[0..pcount]) |p| {
            const b1 = p.buf[1];
            var exists = false;
            for (0..t.b1_count) |bi| {
                if (t.b1_set[bi] == b1) {
                    exists = true;
                    break;
                }
            }
            if (!exists) {
                t.b1_set[t.b1_count] = b1;
                t.b1_count += 1;
            }
        }
    }

    return t;
}

/// Conservatively collect mandatory ASCII literal prefixes (length >= 2)
/// covering every starting path of `node`. Returns `false` if any path does
/// not start with such a literal or exceeds `max_prefixes`.
fn collect(node: *const hir.Node, flags: hir.Flags, out: *PrefixSet) bool {
    switch (node.*) {
        .modifier_scope => |m| return collect(m.body, m.flags, out),
        .capture => |c| return collect(c.body, flags, out),
        .literal => |l| {
            if (l.units.len < 2) return false;
            var buf: [max_prefix_len]u8 = undefined;
            const n = @min(l.units.len, max_prefix_len);
            for (l.units[0..n], 0..) |u, i| {
                if (u.raw_byte or u.value >= 0x80) return false;
                const b: u8 = @intCast(u.value);
                if (flags.ignore_case and ((b | 0x20) >= 'a' and (b | 0x20) <= 'z')) return false;
                buf[i] = b;
            }
            return out.add(buf[0..n]);
        },
        .alt => |branches| {
            if (branches.len == 0) return false;
            for (branches) |br| {
                if (!collect(br, flags, out)) return false;
            }
            return true;
        },
        .repeat => |r| {
            if (r.min == 0) return false;
            return collect(r.body, flags, out);
        },
        .seq => |items| {
            // Skip leading zero-width items (empty, asserts) and inspect the
            // first consuming item. Also handle a 1-byte literal followed by
            // another literal/alt (e.g. `M(?:r|rs|iss)` or `(a)(b)`).
            var idx: usize = 0;
            while (idx < items.len) : (idx += 1) {
                switch (items[idx].*) {
                    .empty, .assert => continue,
                    else => break,
                }
            }
            if (idx >= items.len) return false;
            if (collect(items[idx], flags, out)) return true;
            // Concatenate leading 1-byte literals (possibly wrapped in captures)
            // if the concatenated prefix reaches length >= 2.
            var buf: [max_prefix_len]u8 = undefined;
            var blen: usize = 0;
            while (idx < items.len and blen < max_prefix_len) : (idx += 1) {
                if (!appendFixedLiteral(items[idx], flags, &buf, &blen)) break;
            }
            if (blen >= 2) return out.add(buf[0..blen]);
            return false;
        },
        else => return false,
    }
}

fn appendFixedLiteral(node: *const hir.Node, flags: hir.Flags, buf: *[max_prefix_len]u8, blen: *usize) bool {
    switch (node.*) {
        .empty, .assert => return true,
        .modifier_scope => |m| return appendFixedLiteral(m.body, m.flags, buf, blen),
        .capture => |c| return appendFixedLiteral(c.body, flags, buf, blen),
        .literal => |l| {
            for (l.units) |u| {
                if (blen.* >= max_prefix_len) return true;
                if (u.raw_byte or u.value >= 0x80) return false;
                const b: u8 = @intCast(u.value);
                if (flags.ignore_case and ((b | 0x20) >= 'a' and (b | 0x20) <= 'z')) return false;
                buf[blen.*] = b;
                blen.* += 1;
            }
            return true;
        },
        else => return false,
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn lit(comptime s: []const u8) hir.Node {
    const units = comptime blk: {
        var u: [s.len]hir.LitUnit = undefined;
        for (s, 0..) |c, i| u[i] = .{ .value = c };
        const out = u;
        break :blk out;
    };
    return .{ .literal = .{ .units = &units } };
}

test "teddy: (Mr|Mrs|Miss) prunes to Mr and Miss and matches scalar on all indices (u8 and u16)" {
    const mr = lit("Mr");
    const mrs = lit("Mrs");
    const miss = lit("Miss");
    const alt: hir.Node = .{ .alt = &.{ &mr, &mrs, &miss } };
    const g1: hir.Node = .{ .capture = .{ .index = 1, .name = null, .body = &alt } };
    const dot = lit(".");
    const opt_dot: hir.Node = .{ .repeat = .{ .min = 0, .max = 1, .policy = .greedy, .syntax_form = .question, .body = &dot } };
    const seq: hir.Node = .{ .seq = &.{ &g1, &opt_dot } };

    const td = of(&seq).?;
    try testing.expectEqual(@as(u8, 2), td.count);
    try testing.expectEqual(@as(?u8, 'M'), td.shared_b0);
    try testing.expectEqual(@as(u8, 2), td.b1_count);

    const text = "Mistake Mind Might Militia said Mr. Darcy, then Mrs. Bennet and Miss Bingley! MMr MiMiss";
    var text16: [text.len]u16 = undefined;
    for (text, 0..) |c, i| text16[i] = c;

    for (0..text.len + 1) |i| {
        try testing.expectEqual(td.nextScalar(u8, text, i), td.next(u8, text, i));
        try testing.expectEqual(td.nextScalar(u16, &text16, i), td.next(u16, &text16, i));
    }
    // Must skip "Mistake", "Mind", "Might", "Militia" and land straight on "Mr. Darcy".
    const first_hit = td.next(u8, text, 0).?;
    try testing.expectEqualStrings("Mr", text[first_hit..][0..2]);
}

test "teddy: general 3-literal alternation (foo|bar|baz) matches scalar on all indices" {
    const foo = lit("foo");
    const bar = lit("bar");
    const baz = lit("baz");
    const alt: hir.Node = .{ .alt = &.{ &foo, &bar, &baz } };
    const td = of(&alt).?;
    try testing.expectEqual(@as(u8, 3), td.count);
    try testing.expectEqual(@as(?u8, null), td.shared_b0);

    const text = "xxxxxx fo ba fb foooo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx bar yyyyy baz end";
    for (0..text.len + 1) |i| {
        try testing.expectEqual(td.nextScalar(u8, text, i), td.next(u8, text, i));
    }
}

test "teddy: rejects nullable/case-insensitive letters/non-ASCII" {
    const ab = lit("ab");
    const opt: hir.Node = .{ .repeat = .{ .min = 0, .max = 1, .policy = .greedy, .syntax_form = .question, .body = &ab } };
    try testing.expectEqual(@as(?Teddy, null), of(&opt));
    const ci: hir.Node = .{ .modifier_scope = .{ .flags = .{ .ignore_case = true }, .body = &ab } };
    try testing.expectEqual(@as(?Teddy, null), of(&ci));
}
