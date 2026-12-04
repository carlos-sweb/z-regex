//! Compact prefix trie fast path for T0/T1 code-point string classes
//! (`\p{RGI_Emoji}`, `\p{Emoji_Keycap_Sequence}`, `\q{...}`, etc.).
//!
//! Built directly from an HIR subtree when the whole pattern is a greedy
//! `T`, `T+`, `T*`, or `T?` (optionally start-anchored with `^` under `!m`)
//! over a priority-compatible string trie with at least `min_multi_strings`
//! multi-code-point sequences.
//!
//! **Exactness invariant.** For `T`, `T+`, `T*`, and `T?` with no trailing
//! suffix or `$`, ECMA-262 never backtracks into a shorter prefix of `T`
//! once an iteration succeeds (its continuation `T*` or `MATCH` is nullable).
//! The builder rejects any alternation where a shorter prefix precedes a
//! longer extension, and keeps any trailing single-code-point `char_set` at
//! strictly lower priority than multi-code-point matches — matching
//! `lower.lowerClassStrings` bit-for-bit on both WTF-8 (`u8`) and UTF-16 (`u16`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("ir");
const hir = ir.hir;
const CharSet = ir.charset.CharSet;
const program = @import("program.zig");
const Set = program.Set;
const dfa_mod = @import("dfa.zig");
const Decoded = @import("subject").Decoded;

/// Minimum number of multi-code-point strings before `StringTrie` activates
/// (small alternations stay on the DFA; covers all Unicode properties of
/// strings from `Emoji_Keycap_Sequence` (12) up to `RGI_Emoji` (2,760)).
pub const min_multi_strings: usize = 8;

/// Maximum trie nodes accepted to bound memory on degenerate patterns.
const max_trie_nodes: usize = 32_768;

pub const StringTrie = struct {
    pub const Node = struct {
        child_start: u32,
        child_len: u16,
        accept: bool,
    };

    pub const Edge = struct {
        cp: u32,
        next: u32,
    };

    nodes: []const Node,
    edges: []const Edge,
    singles: ?Set,
    min_rep: u8,
    max_rep: ?u8,
    first_ascii: [2]u64,
    ascii_lo: u8,
    ascii_hi: u8,
    has_non_ascii: bool,
    anchored: bool = false,

    pub fn deinit(self: *const StringTrie, gpa: Allocator) void {
        gpa.free(self.nodes);
        gpa.free(self.edges);
        if (self.singles) |s| s.set.deinit(gpa);
        gpa.destroy(self);
    }

    inline fn hasAscii(self: *const StringTrie, b: u8) bool {
        return (self.first_ascii[b >> 6] & (@as(u64, 1) << @as(u6, @intCast(b & 63)))) != 0;
    }

    /// Find the first match at `index` or after (only at `index` when `sticky`)
    /// in `code_point` mode. Allocates nothing and never touches `VmScratch`.
    pub fn find(self: *const StringTrie, comptime Unit: type, input: []const Unit, index: usize, sticky: bool) ?[2]usize {
        if (self.min_rep == 0) {
            const end = self.matchRun(Unit, input, index) orelse index;
            return .{ index, end };
        }
        if (sticky) {
            const end = self.matchRun(Unit, input, index) orelse return null;
            return .{ index, end };
        }
        var pos = index;
        while (pos < input.len) {
            pos = self.nextCandidate(Unit, input, pos) orelse return null;
            if (self.matchRun(Unit, input, pos)) |end| return .{ pos, end };
            if (input[pos] < 0x80) {
                pos += 1;
            } else {
                pos = dfa_mod.Dfa.decodeFwd(.code_point, Unit, input, pos).pos;
            }
        }
        return null;
    }

    fn nextCandidate(self: *const StringTrie, comptime Unit: type, input: []const Unit, start: usize) ?usize {
        var i = start;
        if (Unit == u8) {
            if (comptime std.simd.suggestVectorLength(u8)) |w| {
                const V = @Vector(w, u8);
                const Mask = @Int(.unsigned, w);
                const v80: V = @splat(0x80);
                if (self.has_non_ascii and self.ascii_lo == 0x80) {
                    while (i + w <= input.len) : (i += w) {
                        const chunk: V = input[i..][0..w].*;
                        const m: Mask = @bitCast(chunk >= v80);
                        if (m != 0) return i + @ctz(m);
                    }
                } else if (self.has_non_ascii and self.ascii_lo <= self.ascii_hi and self.ascii_hi - self.ascii_lo < 64) {
                    const vlo: V = @splat(self.ascii_lo);
                    const vhi: V = @splat(self.ascii_hi);
                    while (i + w <= input.len) : (i += w) {
                        const chunk: V = input[i..][0..w].*;
                        const in_band = (chunk >= vlo) & (chunk <= vhi);
                        var m: Mask = @bitCast((chunk >= v80) | in_band);
                        while (m != 0) {
                            const bit = @ctz(m);
                            const c = input[i + bit];
                            if (c >= 0x80 or self.hasAscii(c)) return i + bit;
                            m &= m - 1;
                        }
                    }
                }
            }
            while (i < input.len) : (i += 1) {
                const c = input[i];
                if (c >= 0x80) {
                    if (self.has_non_ascii) return i;
                } else if (self.hasAscii(c)) {
                    return i;
                }
            }
            return null;
        } else {
            while (i < input.len) : (i += 1) {
                const u = input[i];
                if (u >= 0x80) {
                    if (self.has_non_ascii) return i;
                } else if (self.hasAscii(@intCast(u))) {
                    return i;
                }
            }
            return null;
        }
    }

    fn matchRun(self: *const StringTrie, comptime Unit: type, input: []const Unit, start: usize) ?usize {
        const first_end = self.matchOne(Unit, input, start) orelse return null;
        if (self.max_rep) |mr| {
            if (mr <= 1) return first_end;
        }
        var cur = first_end;
        while (cur < input.len) {
            const nxt = self.matchOne(Unit, input, cur) orelse break;
            cur = nxt;
        }
        return cur;
    }

    /// Longest-first match of one element of `T` starting at `pos`.
    fn matchOne(self: *const StringTrie, comptime Unit: type, input: []const Unit, pos: usize) ?usize {
        if (pos >= input.len) return null;
        const d0 = decodeAt(Unit, input, pos);
        var best: ?usize = null;
        // Single-code-point fallback (`CharSet` accepts ill-formed bytes by value,
        // matching `pikevm`/`dfa`).
        if (self.singles) |*s| {
            if (s.contains(d0.value)) best = d0.pos;
        }
        // Trie walk requires valid code points (literals reject ill-formed bytes).
        if (d0.invalid) return best;
        var node_idx = self.findEdge(0, d0.value) orelse return best;
        var cur_pos = d0.pos;
        if (self.nodes[node_idx].accept) best = cur_pos;
        while (cur_pos < input.len) {
            const nd = self.nodes[node_idx];
            if (nd.child_len == 0) break;
            const d = decodeAt(Unit, input, cur_pos);
            if (d.invalid) break;
            node_idx = self.findEdge(node_idx, d.value) orelse break;
            cur_pos = d.pos;
            if (self.nodes[node_idx].accept) best = cur_pos;
        }
        return best;
    }

    inline fn decodeAt(comptime Unit: type, input: []const Unit, pos: usize) Decoded {
        const u = input[pos];
        if (u < 0x80) return .{ .value = u, .pos = pos + 1, .invalid = false };
        return dfa_mod.Dfa.decodeFwd(.code_point, Unit, input, pos);
    }

    inline fn findEdge(self: *const StringTrie, node_idx: u32, cp: u32) ?u32 {
        const nd = self.nodes[node_idx];
        const slice = self.edges[nd.child_start..][0..nd.child_len];
        if (slice.len <= 8) {
            for (slice) |e| {
                if (e.cp == cp) return e.next;
                if (e.cp > cp) return null;
            }
            return null;
        }
        var lo: usize = 0;
        var hi: usize = slice.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = slice[mid].cp;
            if (v == cp) return slice[mid].next;
            if (v < cp) lo = mid + 1 else hi = mid;
        }
        return null;
    }
};

// ------------------------------------------------------------------ builder

const DynEdge = struct {
    cp: u32,
    next: u32,
};

const DynNode = struct {
    edges: std.ArrayListUnmanaged(DynEdge) = .empty,
    accept: bool = false,
};

const Builder = struct {
    a: Allocator,
    nodes: std.ArrayListUnmanaged(DynNode) = .empty,
    singles: ?CharSet = null,
    multi_count: usize = 0,

    fn init(a: Allocator) Allocator.Error!Builder {
        var b: Builder = .{ .a = a };
        try b.nodes.append(a, .{});
        return b;
    }

    fn stepEdge(self: *Builder, node_idx: u32, cp: u32) Allocator.Error!?u32 {
        // Priority invariant: cannot extend past a node already accepted by an
        // earlier (higher-priority) shorter alternative.
        if (self.nodes.items[node_idx].accept) return null;
        for (self.nodes.items[node_idx].edges.items) |e| {
            if (e.cp == cp) return e.next;
        }
        if (self.nodes.items.len >= max_trie_nodes) return null;
        const next_idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.a, .{});
        try self.nodes.items[node_idx].edges.append(self.a, .{ .cp = cp, .next = next_idx });
        return next_idx;
    }

    /// Recursively collect `node` into the trie at `cur_idx` (`depth` code points
    /// from root). Returns `false` if `node` is ineligible or violates the
    /// longest-first priority invariant.
    fn collect(self: *Builder, node: *const hir.Node, cur_idx: u32, depth: usize) Allocator.Error!bool {
        switch (node.*) {
            .literal => |l| {
                if (l.units.len == 0) return false;
                if (self.singles != null) return false;
                var cur = cur_idx;
                for (l.units) |u| {
                    if (u.raw_byte) return false;
                    cur = (try self.stepEdge(cur, u.value)) orelse return false;
                }
                const new_depth = depth + l.units.len;
                if (new_depth >= 2) self.multi_count += 1;
                self.nodes.items[cur].accept = true;
                return true;
            },
            .seq => |items| {
                if (items.len == 0) return false;
                if (self.singles != null) return false;
                var cur = cur_idx;
                var d = depth;
                for (items, 0..) |it, idx| {
                    switch (it.*) {
                        .empty => continue,
                        .literal => |l| {
                            if (l.units.len == 0) continue;
                            for (l.units) |u| {
                                if (u.raw_byte) return false;
                                cur = (try self.stepEdge(cur, u.value)) orelse return false;
                            }
                            d += l.units.len;
                        },
                        else => {
                            if (idx != items.len - 1) return false;
                            return self.collect(it, cur, d);
                        },
                    }
                }
                if (d == 0) return false;
                if (d >= 2) self.multi_count += 1;
                self.nodes.items[cur].accept = true;
                return true;
            },
            .alt => |items| {
                if (items.len == 0) return false;
                for (items) |it| {
                    switch (it.*) {
                        .empty => {
                            if (depth == 0) return false;
                            if (depth >= 2) self.multi_count += 1;
                            self.nodes.items[cur_idx].accept = true;
                        },
                        .char_set => |cs| {
                            if (depth != 0 or self.singles != null) return false;
                            self.singles = cs.set;
                        },
                        else => {
                            if (self.singles != null) return false;
                            if (!try self.collect(it, cur_idx, depth)) return false;
                        },
                    }
                }
                return true;
            },
            else => return false,
        }
    }
};

/// Build a compact `StringTrie` if `root` is a pure, priority-compatible
/// `T`, `T+`, `T*`, or `T?` (optionally led by `^` under `!m`) over a string
/// class with at least `min_multi_strings` multi-code-point sequences.
pub fn build(gpa: Allocator, root: *const hir.Node) Allocator.Error!?*const StringTrie {
    var node = root;
    var flags: hir.Flags = .{};
    while (node.* == .modifier_scope) {
        flags = node.modifier_scope.flags;
        node = node.modifier_scope.body;
    }
    if (flags.ignore_case) return null;

    // Allow optional leading `^` (under `!multiline`); `pf.anchored` enforces it.
    var anchored = false;
    if (node.* == .seq) {
        const items = node.seq;
        var start: usize = 0;
        while (start < items.len) : (start += 1) {
            if (items[start].* == .empty) continue;
            if (items[start].* == .assert and items[start].assert == .caret and !flags.multiline) {
                anchored = true;
                continue;
            }
            break;
        }
        if (start > 0) {
            if (start + 1 != items.len) return null;
            node = items[start];
        }
    }

    var min_rep: u8 = 1;
    var max_rep: ?u8 = 1;
    if (node.* == .repeat) {
        const r = node.repeat;
        if (r.policy != .greedy) return null;
        if (r.min > 1) return null;
        if (r.max) |mx| {
            if (mx > 1) return null;
            max_rep = @intCast(mx);
        } else {
            max_rep = null;
        }
        min_rep = @intCast(r.min);
        node = r.body;
    }

    // Must be an alternation/seq (not a plain single-code-point class).
    if (node.* != .alt and node.* != .seq) return null;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var b = try Builder.init(arena_state.allocator());
    if (!try b.collect(node, 0, 0)) return null;
    if (b.multi_count < min_multi_strings) return null;

    const total_nodes = b.nodes.items.len;
    var total_edges: usize = 0;
    for (b.nodes.items) |nd| total_edges += nd.edges.items.len;

    const out_nodes = try gpa.alloc(StringTrie.Node, total_nodes);
    errdefer gpa.free(out_nodes);
    const out_edges = try gpa.alloc(StringTrie.Edge, total_edges);
    errdefer gpa.free(out_edges);

    var edge_off: usize = 0;
    for (b.nodes.items, out_nodes) |nd, *dst| {
        const len = nd.edges.items.len;
        if (len > std.math.maxInt(u16)) {
            gpa.free(out_edges);
            gpa.free(out_nodes);
            return null;
        }
        dst.* = .{
            .child_start = @intCast(edge_off),
            .child_len = @intCast(len),
            .accept = nd.accept,
        };
        const slice = out_edges[edge_off..][0..len];
        for (nd.edges.items, slice) |e, *de| de.* = .{ .cp = e.cp, .next = e.next };
        std.mem.sort(StringTrie.Edge, slice, {}, struct {
            fn less(_: void, x: StringTrie.Edge, y: StringTrie.Edge) bool {
                return x.cp < y.cp;
            }
        }.less);
        edge_off += len;
    }

    const singles: ?Set = if (b.singles) |cs| try Set.init(gpa, cs) else null;
    errdefer if (singles) |s| s.set.deinit(gpa);

    var first_ascii: [2]u64 = .{ 0, 0 };
    var has_non_ascii = false;
    const root_edges = out_edges[out_nodes[0].child_start..][0..out_nodes[0].child_len];
    for (root_edges) |e| {
        if (e.cp < 0x80) {
            const c: u8 = @intCast(e.cp);
            first_ascii[c >> 6] |= @as(u64, 1) << @as(u6, @intCast(c & 63));
        } else {
            has_non_ascii = true;
        }
    }
    if (singles) |s| {
        first_ascii[0] |= s.ascii[0];
        first_ascii[1] |= s.ascii[1];
        for (s.set.ranges) |r| {
            if (r.hi >= 0x80) {
                has_non_ascii = true;
                break;
            }
        }
    }

    var ascii_lo: u8 = 0x80;
    var ascii_hi: u8 = 0;
    for (0..128) |c| {
        if ((first_ascii[c >> 6] & (@as(u64, 1) << @as(u6, @intCast(c & 63)))) != 0) {
            const cu: u8 = @intCast(c);
            if (ascii_lo == 0x80) ascii_lo = cu;
            ascii_hi = cu;
        }
    }

    const owned = try gpa.create(StringTrie);
    owned.* = .{
        .nodes = out_nodes,
        .edges = out_edges,
        .singles = singles,
        .min_rep = min_rep,
        .max_rep = max_rep,
        .first_ascii = first_ascii,
        .ascii_lo = ascii_lo,
        .ascii_hi = ascii_hi,
        .has_non_ascii = has_non_ascii,
        .anchored = anchored,
    };
    return owned;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const compile_mod = @import("compile.zig");
const pikevm = @import("pikevm.zig");

fn litCp(comptime cps: []const u32) hir.Node {
    const units = comptime blk: {
        var u: [cps.len]hir.LitUnit = undefined;
        for (cps, 0..) |c, i| u[i] = .{ .value = c };
        const out = u;
        break :blk out;
    };
    return .{ .literal = .{ .units = &units } };
}

test "StringTrie: agrees with plain Pike VM on multi-cp strings + singles (WTF-8 & UTF-16)" {
    const gpa = testing.allocator;
    // 10 multi-code-point sequences (including keycap ASCII base + astral ZWJ + flags)
    // plus overlapping prefix and single-code-point fallback.
    const s0 = litCp(&.{ '#', 0xFE0F, 0x20E3 });
    const s1 = litCp(&.{ '*', 0xFE0F, 0x20E3 });
    const s2 = litCp(&.{ '0', 0xFE0F, 0x20E3 });
    const s3 = litCp(&.{ '1', 0xFE0F, 0x20E3 });
    const s4 = litCp(&.{ 0x1F1EA, 0x1F1F8 }); // 🇪🇸
    const s5 = litCp(&.{ 0x1F1FA, 0x1F1F8 }); // 🇺🇸
    const s6 = litCp(&.{ 0x1F468, 0x200D, 0x1F469, 0x200D, 0x1F467 }); // 👨‍👩‍👧
    const s7 = litCp(&.{ 0x1F468, 0x200D, 0x1F469 }); // 👨‍👩
    const s8 = litCp(&.{ 0x1F44D, 0x1F3FB }); // 👍🏻
    const s9 = litCp(&.{ 0x1F44D, 0x1F3FC }); // 👍🏼
    const single_ranges = [_]ir.charset.Range{
        .{ .lo = 0x1F44D, .hi = 0x1F44D }, // 👍
        .{ .lo = 0x1F468, .hi = 0x1F468 }, // 👨
        .{ .lo = 0x1F600, .hi = 0x1F600 }, // 😀
    };
    const cs: hir.Node = .{ .char_set = .{ .set = .{ .ranges = &single_ranges }, .inverted = false, .encoding_hint = .set } };
    const alt: hir.Node = .{ .alt = &.{ &s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &cs } };
    const plus: hir.Node = .{ .repeat = .{ .min = 1, .max = null, .policy = .greedy, .syntax_form = .plus, .body = &alt } };
    const root: hir.Node = .{ .modifier_scope = .{ .flags = .{}, .body = &plus } };

    const st = (try build(gpa, &root)).?;
    defer st.deinit(gpa);
    try testing.expect(st.has_non_ascii);
    try testing.expectEqual(@as(u8, '#'), st.ascii_lo);
    try testing.expectEqual(@as(u8, '1'), st.ascii_hi);

    const vm_prog = try compile_mod.compileWith(gpa, &root, .{ .prefilters = false, .code_point = true, .dfa = false });
    defer vm_prog.deinit(gpa);
    var scratch = pikevm.VmScratch.init(gpa);
    defer scratch.deinit();

    const subjects = [_][]const u8{
        "",
        "plain ascii 123 # * hello world",
        "abc \u{1F1EA}\u{1F1F8} def",
        "mix 1\u{FE0F}\u{20E3}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{1F44D}\u{1F3FB} end",
        "partial \u{1F468}\u{200D}x and \u{1F468}\u{200D}\u{1F469}\u{200D}x and \u{1F44D}z",
        "keycap #x 0\u{FE0F}y 0\u{FE0F}\u{20E3}z",
    };

    const subject_mod = @import("subject");
    for (subjects) |s8_in| {
        const s16_in = try subject_mod.utf16FromWtf8(gpa, s8_in);
        defer gpa.free(s16_in);
        for ([_]bool{ false, true }) |sticky| {
            var p8: usize = 0;
            while (p8 <= s8_in.len) : (p8 += 1) {
                if (!(subject_mod.Subject{ .wtf8 = s8_in }).isPosition(p8)) continue;
                var want: [2]?usize = undefined;
                const ok = try pikevm.exec(&vm_prog, u8, s8_in, .code_point, p8, sticky, &scratch, &want);
                const got = st.find(u8, s8_in, p8, sticky);
                try testing.expectEqual(ok, got != null);
                if (ok) {
                    try testing.expectEqual(want[0].?, got.?[0]);
                    try testing.expectEqual(want[1].?, got.?[1]);
                }
            }
            var p16: usize = 0;
            while (p16 <= s16_in.len) : (p16 += 1) {
                if (!(subject_mod.Subject{ .utf16 = s16_in }).isPosition(p16)) continue;
                // Skip mid-surrogate-pair in code_point mode.
                if (p16 > 0 and p16 < s16_in.len and s16_in[p16] >= 0xDC00 and s16_in[p16] <= 0xDFFF and s16_in[p16 - 1] >= 0xD800 and s16_in[p16 - 1] <= 0xDBFF) continue;
                var want: [2]?usize = undefined;
                const ok = try pikevm.exec(&vm_prog, u16, s16_in, .code_point, p16, sticky, &scratch, &want);
                const got = st.find(u16, s16_in, p16, sticky);
                try testing.expectEqual(ok, got != null);
                if (ok) {
                    try testing.expectEqual(want[0].?, got.?[0]);
                    try testing.expectEqual(want[1].?, got.?[1]);
                }
            }
        }
    }
}

test "StringTrie: rejects shorter-before-longer priority inversion" {
    const gpa = testing.allocator;
    const short = litCp(&.{ 'a', 'b' });
    const long = litCp(&.{ 'a', 'b', 'c' });
    const s0 = litCp(&.{ 'c', 'd' });
    const s1 = litCp(&.{ 'd', 'e' });
    const s2 = litCp(&.{ 'e', 'f' });
    const s3 = litCp(&.{ 'f', 'g' });
    const s4 = litCp(&.{ 'g', 'h' });
    const s5 = litCp(&.{ 'h', 'i' });
    const s6 = litCp(&.{ 'i', 'j' });
    const alt: hir.Node = .{ .alt = &.{ &short, &long, &s0, &s1, &s2, &s3, &s4, &s5, &s6 } };
    const root: hir.Node = .{ .modifier_scope = .{ .flags = .{}, .body = &alt } };
    try testing.expectEqual(@as(?*const StringTrie, null), try build(gpa, &root));
}

test "StringTrie: build doesn't leak on allocation failure" {
    const s0 = litCp(&.{ '#', 0xFE0F, 0x20E3 });
    const s1 = litCp(&.{ '*', 0xFE0F, 0x20E3 });
    const s2 = litCp(&.{ '0', 0xFE0F, 0x20E3 });
    const s3 = litCp(&.{ '1', 0xFE0F, 0x20E3 });
    const s4 = litCp(&.{ '2', 0xFE0F, 0x20E3 });
    const s5 = litCp(&.{ '3', 0xFE0F, 0x20E3 });
    const s6 = litCp(&.{ '4', 0xFE0F, 0x20E3 });
    const s7 = litCp(&.{ '5', 0xFE0F, 0x20E3 });
    const alt: hir.Node = .{ .alt = &.{ &s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7 } };
    const root: hir.Node = .{ .modifier_scope = .{ .flags = .{}, .body = &alt } };
    var backing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(backing.allocator(), struct {
        fn f(gpa: Allocator, r: *const hir.Node) !void {
            const st = (try build(gpa, r)).?;
            st.deinit(gpa);
        }
    }.f, .{&root});
}
