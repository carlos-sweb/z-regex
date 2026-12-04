//! T0's One-Pass DFA for capture extraction (Block 1 / B3).
//!
//! Used as pass 2 of `pikevm_tagged.execCaptures` once pass 1 (fast path,
//! DFA, or plain VM) has already determined the exact leftmost-first match
//! span `[s, e]`.
//!
//! A Thompson NFA `Program` is *one-pass* when, from every reachable NFA
//! state `pc` (single instruction index after a consuming instruction, or
//! `0` at the start) and for every input equivalence class `c`, there is at
//! most one consuming transition (with a single deterministic `(clear, save,
//! asserts)` action) and at most one path to `.match`.
//!
//! **Algebraic monoid for slot updates at a single position.** All `save`
//! and `clear` instructions along one epsilon transition execute at the
//! exact same `pos`, so their net effect on every slot `k` is solely the
//! last operation applied to `k`:
//! - `save(k)`  => `save |= 1 << k`
//! - `clear(r)` => `clear |= mask(r); save &= ~mask(r)`
//! At runtime, clearing `clear` first and setting `save` second reproduces
//! any arbitrary sequence of `clear`/`save` instructions at `pos` with zero
//! ordering conflicts.
//!
//! **Zero `VmScratch` usage.** Capture slots live in a 32-element stack
//! array during execution (`nslots <= 32`), so One-Pass runs in strict
//! `O(e - s)` with zero heap allocations and zero scratch pressure.

const std = @import("std");
const Allocator = std.mem.Allocator;
const subject_mod = @import("subject");
const Subject = subject_mod.Subject;
const Decoded = subject_mod.Decoded;
const Mode = subject_mod.Mode;
const program = @import("program.zig");
const Program = program.Program;
const Assert = program.Assert;
const dfa_mod = @import("dfa.zig");
const pikevm = @import("pikevm.zig");

/// Maximum capture slots supported by `OnePass` (fits in `u32` bitmasks).
pub const max_slots: u32 = 32;
/// Construction caps (states and transition cells). Above either: no OnePass.
pub const max_states: u32 = 512;
pub const max_cells: usize = 16_384;
/// Skip attempting One-Pass on huge NFAs (matches `dfa.max_insts_for_dfa`).
pub const max_insts: usize = dfa_mod.max_insts_for_dfa;

const bmp_low_start: u32 = 0x80;
const bmp_low_end: u32 = 0x800;
const none: usize = std.math.maxInt(usize);

/// One deterministic transition on `(state, class)`:
/// - `next_and_asserts == 0` means dead (no transition).
/// - Low 24 bits: next state ID premultiplied by `nclass` (`>= nclass` for live states).
/// - Top 8 bits: bitmask of `Assert` predicates that must hold at `pos`.
pub const Trans = struct {
    next_and_asserts: u32 = 0,
    clear: u32 = 0,
    save: u32 = 0,

    pub inline fn isDead(self: Trans) bool {
        return self.next_and_asserts == 0;
    }

    pub inline fn nextState(self: Trans) u32 {
        return self.next_and_asserts & 0x00FF_FFFF;
    }

    pub inline fn asserts(self: Trans) u8 {
        return @intCast(self.next_and_asserts >> 24);
    }
};

/// Deterministic action on reaching `.match` at `pos == e`.
pub const MatchAction = struct {
    ok: bool = false,
    asserts: u8 = 0,
    clear: u32 = 0,
    save: u32 = 0,
};

pub const OnePass = struct {
    cuts: []const u32,
    valid: []const u32,
    bad: []const u32,
    ascii: [128]u32,
    bmp_low: []const u16 = &.{},
    nclass: u32,
    mode: Mode,
    nslots: u32,
    /// Flat transition table: `trans[state_off + class]`, where state 0 is dead
    /// and state 1 (`nclass`) is the start state.
    trans: []const Trans,
    /// Per-state match actions indexed by raw state ID (`state_off / nclass`).
    match_act: []const MatchAction,
    /// Number of live states (excluding dead state 0), for tests/diagnostics.
    nstates: u32,

    pub fn deinit(self: *const OnePass, gpa: Allocator) void {
        if (self.bmp_low.len != 0) gpa.free(self.bmp_low);
        gpa.free(self.cuts);
        gpa.free(self.valid);
        gpa.free(self.bad);
        gpa.free(self.trans);
        gpa.free(self.match_act);
        gpa.destroy(self);
    }

    pub inline fn classOf(self: *const OnePass, d: Decoded) u32 {
        if (!d.invalid) {
            if (d.value < 0x80) return self.ascii[d.value];
            if (d.value < bmp_low_end and self.bmp_low.len != 0) return self.bmp_low[d.value - bmp_low_start];
        }
        return self.classOfSlow(d.value, d.invalid);
    }

    fn classOfSlow(self: *const OnePass, v: u32, invalid: bool) u32 {
        var lo: usize = 0;
        var hi: usize = self.cuts.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (self.cuts[mid] <= v) lo = mid else hi = mid;
        }
        return if (invalid) self.bad[lo] else self.valid[lo];
    }

    /// Fill `slots[0..self.nslots]` for the match anchored at `s` ending at `e`.
    /// Returns `false` if no valid path reaches `.match` at `e` (caller treats
    /// that as `TwoPassMismatch`).
    pub fn exec(self: *const OnePass, prog: *const Program, comptime Unit: type, input: []const Unit, s: usize, e: usize, slots: []?usize) bool {
        const ns = self.nslots;
        var raw: [max_slots]usize = undefined;
        @memset(raw[0..ns], none);
        raw[0] = s;

        const vm: pikevm.Vm(Unit) = .{ .prog = prog, .input = input, .mode = self.mode };
        const nclass = self.nclass;
        var st: u32 = nclass; // state 1 (start), premultiplied by nclass
        var pos = s;

        while (pos < e) {
            const u = input[pos];
            var cls: u32 = undefined;
            var next_pos: usize = undefined;
            if (u < 0x80) {
                cls = self.ascii[u];
                next_pos = pos + 1;
            } else {
                const d = dfa_mod.Dfa.decodeFwd(self.mode, Unit, input, pos);
                cls = self.classOf(d);
                next_pos = d.pos;
            }
            if (next_pos > e) return false;
            const t = self.trans[st + cls];
            if (t.isDead()) return false;
            const am = t.asserts();
            if (am != 0 and !holdsMask(Unit, vm, am, pos)) return false;
            applySlots(&raw, t.clear, t.save, pos);
            st = t.nextState();
            pos = next_pos;
        }

        const ma = self.match_act[st / nclass];
        if (!ma.ok) return false;
        if (ma.asserts != 0 and !holdsMask(Unit, vm, ma.asserts, e)) return false;
        applySlots(&raw, ma.clear, ma.save, e);
        raw[1] = e;

        for (slots[0..ns], raw[0..ns]) |*o, v| o.* = if (v == none) null else v;
        return true;
    }
};

inline fn applySlots(raw: *[max_slots]usize, clear: u32, save: u32, pos: usize) void {
    if (clear != 0) {
        var m = clear;
        while (m != 0) {
            const bit: u5 = @intCast(@ctz(m));
            raw[bit] = none;
            m &= m - 1;
        }
    }
    if (save != 0) {
        var m = save;
        while (m != 0) {
            const bit: u5 = @intCast(@ctz(m));
            raw[bit] = pos;
            m &= m - 1;
        }
    }
}

fn holdsMask(comptime Unit: type, vm: pikevm.Vm(Unit), mask: u8, pos: usize) bool {
    var m = mask;
    while (m != 0) {
        const bit: u3 = @intCast(@ctz(m));
        const a: Assert = @fromBackingInt(@intCast(bit));
        if (!vm.holds(a, pos)) return false;
        m &= m - 1;
    }
    return true;
}

inline fn assertBit(a: Assert) u8 {
    return @as(u8, 1) << @intCast(@backingInt(a));
}

inline fn rangeMask(lo: u32, hi: u32) u32 {
    if (lo >= hi) return 0;
    const count: u6 = @intCast(hi - lo);
    const ones: u32 = if (count == 32) std.math.maxInt(u32) else (@as(u32, 1) << @intCast(count)) - 1;
    return ones << @intCast(lo);
}

const Action = struct {
    clear: u32 = 0,
    save: u32 = 0,
    asserts: u8 = 0,

    fn eql(a: Action, b: Action) bool {
        return a.clear == b.clear and a.save == b.save and a.asserts == b.asserts;
    }
};

const Pending = struct {
    pc: u32,
    act: Action,
};

const RawTrans = struct {
    target_pc: u32 = std.math.maxInt(u32),
    act: Action = .{},
};

/// Build a `OnePass` DFA for `prog` in `mode`, or `null` if `prog` is not
/// strictly one-pass or exceeds the slot/state/cell caps.
pub fn build(gpa: Allocator, prog: *const Program, mode: Mode) Allocator.Error!?*const OnePass {
    if (prog.nslots <= 2 or prog.nslots > max_slots) return null;
    if (prog.insts.len == 0 or prog.insts.len > max_insts) return null;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const n = prog.insts.len;

    // --- 1. Build equivalence classes over consuming instructions (same sweep as `dfa.build`).
    const cons_index = try a.alloc(u32, n);
    var ncons: u32 = 0;
    var cut_list: std.ArrayListUnmanaged(u32) = .empty;
    try cut_list.append(a, 0);
    for (prog.insts, 0..) |inst, pc| switch (inst) {
        .char => |c| {
            cons_index[pc] = ncons;
            ncons += 1;
            try cut_list.appendSlice(a, &.{ c, c + 1 });
        },
        .set => |i| {
            cons_index[pc] = ncons;
            ncons += 1;
            for (prog.sets[i].set.ranges) |r| try cut_list.appendSlice(a, &.{ r.lo, r.hi + 1 });
        },
        else => {},
    };
    std.mem.sort(u32, cut_list.items, {}, std.sort.asc(u32));
    var cuts: std.ArrayListUnmanaged(u32) = .empty;
    for (cut_list.items) |c| {
        if (c > 0x10FFFF) continue;
        if (cuts.items.len != 0 and cuts.items[cuts.items.len - 1] == c) continue;
        try cuts.append(a, c);
    }

    var sigs: std.ArrayListUnmanaged(u8) = .empty;
    var sig_ids: std.StringHashMapUnmanaged(u32) = .empty;
    const valid = try a.alloc(u32, cuts.items.len);
    const bad = try a.alloc(u32, cuts.items.len);
    const sig = try a.alloc(u8, ncons);
    const cons_pc = try a.alloc(u32, ncons);
    for (prog.insts, 0..) |inst, pc| if (inst == .char or inst == .set) {
        cons_pc[cons_index[pc]] = @intCast(pc);
    };
    const at = try a.alloc(usize, ncons);
    @memset(at, 0);
    for (cuts.items, 0..) |v, k| {
        var has_char = false;
        for (cons_pc, 0..) |pc, ci| switch (prog.insts[pc]) {
            .char => |c| {
                sig[ci] = @intFromBool(c == v);
                has_char = has_char or c == v;
            },
            .set => |i| {
                const ranges = prog.sets[i].set.ranges;
                while (at[ci] < ranges.len and ranges[at[ci]].hi < v) at[ci] += 1;
                sig[ci] = @intFromBool(at[ci] < ranges.len and ranges[at[ci]].lo <= v);
            },
            else => unreachable,
        };
        for ([_]bool{ false, true }) |is_bad| {
            if (is_bad) {
                if (!has_char) {
                    bad[k] = valid[k];
                    break;
                }
                for (cons_pc, 0..) |pc, ci| if (prog.insts[pc] == .char) {
                    sig[ci] = 0;
                };
            }
            const g = try sig_ids.getOrPut(a, sig);
            if (!g.found_existing) {
                g.key_ptr.* = try a.dupe(u8, sig);
                g.value_ptr.* = @intCast(sig_ids.count() - 1);
                try sigs.appendSlice(a, sig);
            }
            (if (is_bad) bad else valid)[k] = g.value_ptr.*;
        }
    }
    const nclass: u32 = sig_ids.count();
    if (nclass == 0 or nclass > max_cells) return null;

    // --- 2. BFS over singleton NFA pcs (state 0 = dead, state 1 = pc 0).
    // `pc_to_state[pc]` holds the 1-based state ID, or 0 if not yet discovered.
    const pc_to_state = try a.alloc(u32, n);
    @memset(pc_to_state, 0);
    var state_pcs: std.ArrayListUnmanaged(u32) = .empty;
    try state_pcs.append(a, std.math.maxInt(u32)); // state 0: dead
    try state_pcs.append(a, 0); // state 1: pc 0
    pc_to_state[0] = 1;

    var raw_trans: std.ArrayListUnmanaged(Trans) = .empty;
    var match_acts: std.ArrayListUnmanaged(MatchAction) = .empty;
    try match_acts.append(a, .{}); // dead state 0

    // Per-state scratch for epsilon closure and conflict detection.
    const row = try a.alloc(RawTrans, nclass);
    const seen_gen = try a.alloc(u32, n);
    @memset(seen_gen, 0);
    const seen_act = try a.alloc(Action, n);
    var stack: std.ArrayListUnmanaged(Pending) = .empty;
    var gen: u32 = 0;

    var si: usize = 1;
    while (si < state_pcs.items.len) : (si += 1) {
        if (state_pcs.items.len - 1 > max_states) return null;
        if ((state_pcs.items.len - 1) * @as(usize, nclass) > max_cells) return null;

        const start_pc = state_pcs.items[si];
        @memset(row, .{});
        var ma: MatchAction = .{};
        gen += 1;
        stack.clearRetainingCapacity();
        try stack.append(a, .{ .pc = start_pc, .act = .{} });

        while (stack.pop()) |item| {
            var pc = item.pc;
            var act = item.act;
            while (true) {
                if (seen_gen[pc] == gen) {
                    // Already reached this pc in the same state's closure:
                    // identical action is harmless (same future), anything else
                    // means two distinct capture/assert paths collide => not one-pass.
                    if (!seen_act[pc].eql(act)) return null;
                    break;
                }
                seen_gen[pc] = gen;
                seen_act[pc] = act;

                switch (prog.insts[pc]) {
                    .jmp => |t| pc = t,
                    .split => |sp| {
                        // Push `y` first so `x` (higher priority) is explored first.
                        try stack.append(a, .{ .pc = sp.y, .act = act });
                        pc = sp.x;
                    },
                    .save => |slot| {
                        if (slot >= max_slots) return null;
                        act.save |= @as(u32, 1) << @intCast(slot);
                        pc += 1;
                    },
                    .clear => |c| {
                        if (c.hi > max_slots) return null;
                        const cm = rangeMask(c.lo, c.hi);
                        act.clear |= cm;
                        act.save &= ~cm;
                        pc += 1;
                    },
                    .assert => |as| {
                        act.asserts |= assertBit(as);
                        pc += 1;
                    },
                    .fail => break,
                    .match => {
                        if (!ma.ok) {
                            ma = .{ .ok = true, .asserts = act.asserts, .clear = act.clear, .save = act.save };
                        } else {
                            // Two paths to match with different captures or asserts: not one-pass.
                            if (ma.clear != act.clear or ma.save != act.save or ma.asserts != act.asserts) return null;
                        }
                        break;
                    },
                    .char, .set => {
                        const ci = cons_index[pc];
                        const target_pc: u32 = pc + 1;
                        if (target_pc >= n) return null;
                        for (0..nclass) |c| {
                            if (sigs.items[c * ncons + ci] == 0) continue;
                            if (row[c].target_pc == std.math.maxInt(u32)) {
                                row[c] = .{ .target_pc = target_pc, .act = act };
                            } else if (row[c].target_pc != target_pc or !row[c].act.eql(act)) {
                                // Two distinct consuming transitions on the same class: not one-pass.
                                return null;
                            }
                        }
                        break;
                    },
                }
            }
        }

        // Intern target states and emit this state's row.
        try match_acts.append(a, ma);
        for (row) |rt| {
            if (rt.target_pc == std.math.maxInt(u32)) {
                try raw_trans.append(a, .{});
                continue;
            }
            var dst = pc_to_state[rt.target_pc];
            if (dst == 0) {
                dst = @intCast(state_pcs.items.len);
                if (dst > max_states or @as(usize, dst) * nclass > max_cells) return null;
                pc_to_state[rt.target_pc] = dst;
                try state_pcs.append(a, rt.target_pc);
            }
            const next_off: u32 = dst * nclass;
            std.debug.assert(next_off <= 0x00FF_FFFF);
            try raw_trans.append(a, .{
                .next_and_asserts = next_off | (@as(u32, rt.act.asserts) << 24),
                .clear = rt.act.clear,
                .save = rt.act.save,
            });
        }
    }

    const total_states: usize = state_pcs.items.len; // includes dead state 0
    if ((total_states - 1) * @as(usize, nclass) > max_cells) return null;

    // --- 3. Materialize immutable tables on `gpa`.
    const op = try gpa.create(OnePass);
    errdefer gpa.destroy(op);
    const out_cuts = try gpa.dupe(u32, cuts.items);
    errdefer gpa.free(out_cuts);
    const out_valid = try gpa.dupe(u32, valid);
    errdefer gpa.free(out_valid);
    const out_bad = try gpa.dupe(u32, bad);
    errdefer gpa.free(out_bad);
    const out_trans = try gpa.alloc(Trans, total_states * nclass);
    errdefer gpa.free(out_trans);
    @memset(out_trans[0..nclass], .{});
    @memcpy(out_trans[nclass..], raw_trans.items);
    const out_match = try gpa.dupe(MatchAction, match_acts.items);
    errdefer gpa.free(out_match);
    const bmp_low = try dfa_mod.buildBmpLow(gpa, out_cuts, out_valid, mode, nclass);
    errdefer if (bmp_low.len != 0) gpa.free(bmp_low);

    op.* = .{
        .cuts = out_cuts,
        .valid = out_valid,
        .bad = out_bad,
        .ascii = undefined,
        .bmp_low = bmp_low,
        .nclass = nclass,
        .mode = mode,
        .nslots = prog.nslots,
        .trans = out_trans,
        .match_act = out_match,
        .nstates = @intCast(total_states - 1),
    };
    for (0..128) |v| op.ascii[v] = op.classOfSlow(@intCast(v), false);
    return op;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const ir = @import("ir");
const hir = ir.hir;
const compile_mod = @import("compile.zig");
const pikevm_tagged = @import("pikevm_tagged.zig");

fn lit(comptime s: []const u8) hir.Node {
    const units = comptime blk: {
        var u: [s.len]hir.LitUnit = undefined;
        for (s, 0..) |c, i| u[i] = .{ .value = c };
        const out = u;
        break :blk out;
    };
    return .{ .literal = .{ .units = &units } };
}

fn setNode(ranges: []const ir.charset.Range) hir.Node {
    return .{ .char_set = .{ .set = .{ .ranges = ranges }, .inverted = false, .encoding_hint = .set } };
}

fn rep(body: *const hir.Node, min: u32, max: ?u32) hir.Node {
    return .{ .repeat = .{ .min = min, .max = max, .policy = .greedy, .syntax_form = .counted, .body = body } };
}

fn group(index: u16, body: *const hir.Node) hir.Node {
    return .{ .capture = .{ .index = index, .name = null, .body = body } };
}

fn expectMatchesTaggedVm(root: *const hir.Node, mode: Mode, input: []const u8) !void {
    const p = try compile_mod.compileWith(testing.allocator, root, .{ .prefilters = false, .dfa = false, .code_point = mode == .code_point, .tagged = true });
    defer p.deinit(testing.allocator);
    const op = (try build(testing.allocator, &p, mode)).?;
    defer op.deinit(testing.allocator);

    var scratch = pikevm.VmScratch.init(testing.allocator);
    defer scratch.deinit();
    var want: [32]?usize = undefined;
    var got: [32]?usize = undefined;
    const ns = p.nslots;

    for (0..input.len + 1) |i| for ([_]bool{ false, true }) |sticky| {
        const vm_r = pikevm_tagged.execTagged(&p, u8, input, mode, i, sticky, null, &scratch, want[0..ns]) catch |err| {
            try testing.expectEqual(error.InvalidIndex, err);
            continue;
        };
        if (!vm_r) continue;
        const ok = op.exec(&p, u8, input, want[0].?, want[1].?, got[0..ns]);
        try testing.expect(ok);
        try testing.expectEqualSlices(?usize, want[0..ns], got[0..ns]);
    };
}

test "onepass: phone (\\d{3})-(\\d{4}) and iterated capture (?:(a)|b)*c" {
    const digit = setNode(&.{.{ .lo = '0', .hi = '9' }});
    const d3 = rep(&digit, 3, 3);
    const d4 = rep(&digit, 4, 4);
    const g1 = group(1, &d3);
    const g2 = group(2, &d4);
    const dash = lit("-");
    const phone: hir.Node = .{ .seq = &.{ &g1, &dash, &g2 } };
    try expectMatchesTaggedVm(&phone, .code_unit, "tel 555-1234 and 99-888-7777");

    // `(?:(a)|b)*c`: tests clear + save monoid across iterations.
    const a = lit("a");
    const b = lit("b");
    const c = lit("c");
    const ga = group(1, &a);
    const alt: hir.Node = .{ .alt = &.{ &ga, &b } };
    const star = rep(&alt, 0, null);
    const ab_c: hir.Node = .{ .seq = &.{ &star, &c } };
    try expectMatchesTaggedVm(&ab_c, .code_unit, "c ac bc abc bac ababc bbaac");
}

test "onepass: asserts (\\p{Lu})(\\p{Ll}+)\\.$ in code-point mode" {
    const upper = setNode(&.{ .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 0x391, .hi = 0x3A9 } });
    const lower = setNode(&.{ .{ .lo = 'a', .hi = 'z' }, .{ .lo = 0x3B1, .hi = 0x3C9 } });
    const lower_p = rep(&lower, 1, null);
    const g1 = group(1, &upper);
    const g2 = group(2, &lower_p);
    const dot = lit(".");
    const dollar: hir.Node = .{ .assert = .dollar };
    const seq: hir.Node = .{ .seq = &.{ &g1, &g2, &dot, &dollar } };
    try expectMatchesTaggedVm(&seq, .code_point, "abc Done.");
    try expectMatchesTaggedVm(&seq, .code_point, "abc \u{3A9}\u{3BC}\u{3AD}\u{3B3}\u{3B1}.");
}

test "onepass: rejects ambiguous patterns cleanly" {
    // `(a+)(a+)` has two consuming transitions on 'a'.
    const a = lit("a");
    const ap = rep(&a, 1, null);
    const g1 = group(1, &ap);
    const g2 = group(2, &ap);
    const ambig: hir.Node = .{ .seq = &.{ &g1, &g2 } };
    const p1 = try compile_mod.compileWith(testing.allocator, &ambig, .{ .prefilters = false, .dfa = false, .tagged = true });
    defer p1.deinit(testing.allocator);
    try testing.expectEqual(@as(?*const OnePass, null), try build(testing.allocator, &p1, .code_unit));

    // `(Mr|Mrs|Miss)` shares 'M' across 3 branches.
    const mr = lit("Mr");
    const mrs = lit("Mrs");
    const miss = lit("Miss");
    const title_alt: hir.Node = .{ .alt = &.{ &mr, &mrs, &miss } };
    const gt = group(1, &title_alt);
    const p2 = try compile_mod.compileWith(testing.allocator, &gt, .{ .prefilters = false, .dfa = false, .tagged = true });
    defer p2.deinit(testing.allocator);
    try testing.expectEqual(@as(?*const OnePass, null), try build(testing.allocator, &p2, .code_unit));
}

test "onepass: no leak on allocation failure" {
    const a = lit("a");
    const b = lit("b");
    const c = lit("c");
    const ga = group(1, &a);
    const alt: hir.Node = .{ .alt = &.{ &ga, &b } };
    const star = rep(&alt, 0, null);
    const ab_c: hir.Node = .{ .seq = &.{ &star, &c } };
    const p = try compile_mod.compileWith(testing.allocator, &ab_c, .{ .prefilters = false, .dfa = false, .tagged = true });
    defer p.deinit(testing.allocator);
    var backing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(backing.allocator(), struct {
        fn f(gpa: Allocator, prog: *const Program) !void {
            const op = (try build(gpa, prog, .code_unit)).?;
            op.deinit(gpa);
        }
    }.f, .{&p});
}
