//! Pre-1.0 hardening tests (H1, H2, H4):
//! - H1: OOM resilience during execution with a cold `Scratch` (`execAt`,
//!   `MatchIterator`, facade `find`/`findAll`/`replace`/`replaceAll`),
//!   post-OOM recovery and `scratch.in_use` invariants.
//! - H2: Exact internal limit boundaries (DFA `max_states`/`max_cells`/
//!   `max_insts_for_dfa`, tagged VM `max_slot_cells`, 65,535 groups executed
//!   through `execAt`, `NestingTooDeep` at 256 vs 257 for groups and `v`
//!   nested classes, `ExecLimits` memo degradation and per-start-position
//!   `max_steps`).
//! - H4: Deterministic generated differential fuzzing: routed T0 (fast paths +
//!   DFA) vs plain T0 VM vs T2 backtracker across WTF-8 and UTF-16, every
//!   valid index and both stickinesses, plus `two_pass_fallbacks == 0`.

const std = @import("std");
const zregex = @import("zregex");
const testing = std.testing;
const tier0 = zregex.internal.tier0;
const subject_mod = zregex.internal.subject;
const Subject = zregex.Subject;

fn repeatComptime(comptime s: []const u8, comptime n: usize) [s.len * n]u8 {
    return @bitCast(@as([n][s.len]u8, @splat(s[0..s.len].*)));
}

// =============================================================================
// H1: Execution OOM with a cold Scratch, MatchIterator, and facade
// =============================================================================

fn runColdExec(gpa: std.mem.Allocator, re: *const zregex.Regex, subj: Subject, limits: zregex.ExecLimits) !void {
    var scratch = zregex.Scratch.init(gpa);
    defer scratch.deinit();
    var buf: [16]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = buf[0..re.slotCount()] };
    const res = re.execAt(subj, 0, &scratch, &out, limits) catch |err| {
        try testing.expect(!scratch.in_use);
        return err;
    };
    try testing.expect(!scratch.in_use);
    try testing.expect(res);
}

test "H1: execAt with cold Scratch never leaks or leaves in_use set on OOM" {
    // Disable backing-allocator resizing so failure indices stay deterministic
    // under Zig 0.17's checkAllAllocationFailures.
    var backing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    const Case = struct {
        pattern: []const u8,
        opts: zregex.CompileOptions,
        input: []const u8,
    };
    const long_ab = comptime repeatComptime("ab", 80) ++ "x".*;
    const cases = [_]Case{
        // T0 plain Pike VM (prefilters & DFA off so VmScratch allocates).
        .{ .pattern = "(?:a|b)+c", .opts = .{ .t0_prefilters = false }, .input = "xxabbbabbbc" },
        // T0 tagged VM (two-pass captures, VmScratch capture tables).
        .{ .pattern = "(\\d{3})-(\\d{4})", .opts = .{}, .input = "call 555-1234" },
        .{ .pattern = "(?:(a)|b)*c", .opts = .{}, .input = "abababac" },
        // T2 backtracker: backreference + capture trail.
        .{ .pattern = "<(\\w+)>.*?<\\/\\1>", .opts = .{}, .input = "x <tag>body</tag> y" },
        // T2 backtracker: loop guard_set (> 64 iterations).
        .{ .pattern = "(?:ab)*x", .opts = .{ .force_tier = .expert }, .input = &long_ab },
        // T2 backtracker: LookLinear delegated VM + memo table.
        .{ .pattern = "(?=.*[a-z])(?=.*[A-Z]).{8,}", .opts = .{}, .input = "abcDEF1234" },
        // T2 backtracker: backward lookbehind with captures.
        .{ .pattern = "(?<=\\$)(\\d+)", .opts = .{}, .input = "price $420" },
    };

    for (cases) |c| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, c.pattern, c.opts);
        defer re.deinit();
        const s16 = try subject_mod.utf16FromWtf8(testing.allocator, c.input);
        defer testing.allocator.free(s16);

        try testing.checkAllAllocationFailures(backing.allocator(), runColdExec, .{ &re, Subject{ .wtf8 = c.input }, zregex.ExecLimits{} });
        try testing.checkAllAllocationFailures(backing.allocator(), runColdExec, .{ &re, Subject{ .utf16 = s16 }, zregex.ExecLimits{} });
    }
}

test "H1: MatchIterator marks itself done on OOM and Scratch stays clean" {
    var re = try zregex.Regex.compileWithOptions(testing.allocator, "(?:a|b)+c", .{ .t0_prefilters = false });
    defer re.deinit();

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var scratch = zregex.Scratch.init(failing.allocator());
    defer scratch.deinit();
    var buf: [2]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = &buf };

    var it = re.iterator(.{ .wtf8 = "ababc" }, &scratch, &out, .{});
    try testing.expectError(error.OutOfMemory, it.next());
    try testing.expect(!scratch.in_use);
    // Once an error occurred, the iterator must remain terminated.
    try testing.expectEqual(@as(?zregex.MatchIterator.Match, null), try it.next());
    try testing.expect(!scratch.in_use);
}

test "H1: facade find/findAll/replace/replaceAll never leak on execution OOM" {
    var backing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var re = try zregex.Regex.compile(testing.allocator, "(?<k>[a-z]+)=(\\d+)");
    defer re.deinit();
    const input = "a=1 b=22 c=333";

    try testing.checkAllAllocationFailures(backing.allocator(), struct {
        fn run(gpa: std.mem.Allocator, base: zregex.Regex, text: []const u8) !void {
            var r = base;
            r.allocator = gpa;
            if (try r.find(text)) |m| m.deinit();
            var all = try r.findAll(text);
            defer {
                for (all.items) |m| m.deinit();
                all.deinit(gpa);
            }
            const rep1 = try r.replace(gpa, text, "$<k>:$2 ($&)");
            gpa.free(rep1);
            const rep_all = try r.replaceAll(gpa, text, "[$1/$2]");
            gpa.free(rep_all);
        }
    }.run, .{ re, input });
}

// =============================================================================
// H2: Exact internal limit boundaries
// =============================================================================

fn expectRouteParity(pattern: []const u8, opts: zregex.CompileOptions, input: []const u8) !void {
    var routed = try zregex.Regex.compileWithOptions(testing.allocator, pattern, opts);
    defer routed.deinit();
    var bt_opts = opts;
    bt_opts.force_tier = .expert;
    var bt = try zregex.Regex.compileWithOptions(testing.allocator, pattern, bt_opts);
    defer bt.deinit();

    const s16 = try subject_mod.utf16FromWtf8(testing.allocator, input);
    defer testing.allocator.free(s16);

    const n = routed.slotCount();
    const b1 = try testing.allocator.alloc(?usize, n);
    defer testing.allocator.free(b1);
    const b2 = try testing.allocator.alloc(?usize, n);
    defer testing.allocator.free(b2);
    var o1: zregex.MatchSlots = .{ .slots = b1 };
    var o2: zregex.MatchSlots = .{ .slots = b2 };
    var sc1 = zregex.Scratch.init(testing.allocator);
    defer sc1.deinit();
    var sc2 = zregex.Scratch.init(testing.allocator);
    defer sc2.deinit();

    for ([_]Subject{ .{ .wtf8 = input }, .{ .utf16 = s16 } }) |subj| {
        const m1 = try routed.execAt(subj, 0, &sc1, &o1, .{});
        const m2 = try bt.execAt(subj, 0, &sc2, &o2, .{});
        try testing.expectEqual(m2, m1);
        if (m1) try testing.expectEqualSlices(?usize, b2, b1);
    }
}

test "H2: DFA max_states boundary (plain, asserts Ctx, and Unicode code_point)" {
    if (zregex.internal.force_backtracker) return;

    // `(?:a|b)*a(?:a|b){k}` has nclass=3 and exponential forward states, so it
    // crosses `max_states=1024` well before `max_cells=32768`. Sweep `k` to
    // locate the exact boundary (`k_max` builds a DFA, `k_max + 1` drops it)
    // and verify full parity on both sides in plain, `Ctx` (`\b`) and `u` modes.
    const input = "bbabababbbaaaabbababa";
    const modes = [_]struct { suffix: []const u8, opts: zregex.CompileOptions }{
        .{ .suffix = "", .opts = .{} },
        .{ .suffix = "\\b", .opts = .{} },
        .{ .suffix = "", .opts = .{ .unicode = true } },
    };
    for (modes) |m| {
        var last_under: ?usize = null;
        var first_over: ?usize = null;
        for (3..12) |k| {
            const pat = try std.fmt.allocPrint(testing.allocator, "(?:a|b)*a(?:a|b){{{d}}}{s}", .{ k, m.suffix });
            defer testing.allocator.free(pat);
            var re = try zregex.Regex.compileWithOptions(testing.allocator, pat, m.opts);
            defer re.deinit();
            try testing.expect(re.t0 != null);
            if (re.t0.?.dfa) |d| {
                try testing.expect(d.fstates + d.rstates <= tier0.dfa.max_states);
                last_under = k;
            } else {
                first_over = k;
                break;
            }
        }
        const k_under = last_under orelse return error.TestExpectedEqual;
        const k_over = first_over orelse return error.TestExpectedEqual;
        try testing.expectEqual(k_under + 1, k_over);

        const pat_under = try std.fmt.allocPrint(testing.allocator, "(?:a|b)*a(?:a|b){{{d}}}{s}", .{ k_under, m.suffix });
        defer testing.allocator.free(pat_under);
        const pat_over = try std.fmt.allocPrint(testing.allocator, "(?:a|b)*a(?:a|b){{{d}}}{s}", .{ k_over, m.suffix });
        defer testing.allocator.free(pat_over);

        try expectRouteParity(pat_under, m.opts, input);
        try expectRouteParity(pat_over, m.opts, input);
    }
}

test "H2: DFA max_cells boundary without exceeding max_states" {
    if (zregex.internal.force_backtracker) return;

    // Build a prefix of distinct non-ASCII code points (\u0100..\u014F) so the
    // alphabet has >= 80 equivalence classes, followed by `(?:a|b)*a(?:a|b){k}`.
    // With k=4 it fits; with k=8, states * nclass > 32768 while states < 1024.
    var pat_under: std.ArrayListUnmanaged(u8) = .empty;
    defer pat_under.deinit(testing.allocator);
    var pat_over: std.ArrayListUnmanaged(u8) = .empty;
    defer pat_over.deinit(testing.allocator);
    var subj_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer subj_buf.deinit(testing.allocator);

    for (0..80) |i| {
        const cp: u21 = @intCast(0x0100 + i);
        var u8buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &u8buf) catch unreachable;
        if (i < 48) try pat_under.appendSlice(testing.allocator, u8buf[0..len]);
        try pat_over.appendSlice(testing.allocator, u8buf[0..len]);
        try subj_buf.appendSlice(testing.allocator, u8buf[0..len]);
    }
    try pat_under.appendSlice(testing.allocator, "(?:a|b)*a(?:a|b){4}");
    try pat_over.appendSlice(testing.allocator, "(?:a|b)*a(?:a|b){8}");
    try subj_buf.appendSlice(testing.allocator, "bbbabababababab");

    var re_under = try zregex.Regex.compile(testing.allocator, pat_under.items);
    defer re_under.deinit();
    const d = re_under.t0.?.dfa orelse return error.TestExpectedEqual;
    try testing.expect(d.nclass >= 48);
    try testing.expect((d.fstates + d.rstates) * d.nclass <= tier0.dfa.max_cells);

    var re_over = try zregex.Regex.compile(testing.allocator, pat_over.items);
    defer re_over.deinit();
    try testing.expect(re_over.t0 != null);
    try testing.expectEqual(@as(?*const tier0.dfa.Dfa, null), re_over.t0.?.dfa);

    try expectRouteParity(pat_over.items, .{}, subj_buf.items);
}

test "H2: tagged VM max_slot_cells boundary falls back cleanly to backtracker" {
    if (zregex.internal.force_backtracker) return;

    // Each `(a)` is ~3 insts and 2 slots; N copies use ~6 * N^2 slot-cells.
    // N=200 (~240k <= 1<<20) stays on tagged T0; N=450 (~1.21M > 1<<20) falls
    // back to T2 backtracker.
    const small = comptime repeatComptime("(a)", 200);
    var re_small = try zregex.Regex.compile(testing.allocator, &small);
    defer re_small.deinit();
    try testing.expect(re_small.t0 != null);

    const large = comptime repeatComptime("(a)", 450);
    var re_large = try zregex.Regex.compile(testing.allocator, &large);
    defer re_large.deinit();
    try testing.expect(re_large.t0 == null);

    const input_small = comptime repeatComptime("a", 200);
    const input_large = comptime repeatComptime("a", 450);
    try expectRouteParity(&small, .{}, &input_small);
    try expectRouteParity(&large, .{}, &input_large);
}

test "H2: 65535 capture groups execute cleanly through execAt" {
    const gpa = testing.allocator;
    const n_groups: usize = 65535;
    const pattern = try gpa.alloc(u8, n_groups * 2);
    defer gpa.free(pattern);
    for (0..n_groups) |i| {
        pattern[2 * i] = '(';
        pattern[2 * i + 1] = ')';
    }

    var re = try zregex.Regex.compile(gpa, pattern);
    defer re.deinit();
    try testing.expectEqual(@as(u32, n_groups), re.groupCount());
    try testing.expectEqual(2 * (n_groups + 1), re.slotCount());

    const slots = try gpa.alloc(?usize, re.slotCount());
    defer gpa.free(slots);
    var out: zregex.MatchSlots = .{ .slots = slots };
    var scratch = zregex.Scratch.init(gpa);
    defer scratch.deinit();

    try testing.expect(try re.execAt(.{ .wtf8 = "" }, 0, &scratch, &out, .{}));
    try testing.expectEqual(@as(?usize, 0), slots[0]);
    try testing.expectEqual(@as(?usize, 0), slots[1]);
    try testing.expectEqual(@as(?usize, 0), slots[2 * n_groups]);
    try testing.expectEqual(@as(?usize, 0), slots[2 * n_groups + 1]);
}

test "H2: NestingTooDeep exact boundary (256 vs 257) for groups and v nested classes" {
    const gpa = testing.allocator;

    // 256 nested groups compile and match; 257 fail with NestingTooDeep.
    const g256 = comptime repeatComptime("(", 256) ++ "a".* ++ repeatComptime(")", 256);
    const g257 = comptime repeatComptime("(", 257) ++ "a".* ++ repeatComptime(")", 257);
    var re_g = try zregex.Regex.compile(gpa, &g256);
    defer re_g.deinit();
    try testing.expect(try re_g.test_("a"));
    try testing.expectError(error.NestingTooDeep, zregex.Regex.compile(gpa, &g257));

    // Under flag `v`, nested character classes `[[[...a...]]]` obey the same 256 cap.
    const c256 = comptime repeatComptime("[", 256) ++ "a".* ++ repeatComptime("]", 256);
    const c257 = comptime repeatComptime("[", 257) ++ "a".* ++ repeatComptime("]", 257);
    var re_c = try zregex.Regex.compileWithOptions(gpa, &c256, .{ .v = true });
    defer re_c.deinit();
    try testing.expect(try re_c.test_("a"));
    try testing.expectError(error.NestingTooDeep, zregex.Regex.compileWithOptions(gpa, &c257, .{ .v = true }));
}

test "H2: ExecLimits memo degradation, per-start-position max_steps, and post-limit Scratch reuse" {
    const gpa = testing.allocator;

    // 1. max_memo_bytes too small (1 byte for a 100-byte subject): never an
    //    error; silently runs without memo and produces the exact same match.
    {
        var re = try zregex.Regex.compile(gpa, "(?:(?=a)[ab])*c");
        defer re.deinit();
        const input = comptime repeatComptime("a", 60) ++ "b".* ++ repeatComptime("a", 40) ++ "c".*;
        var s_full: [2]?usize = undefined;
        var s_tiny: [2]?usize = undefined;
        var o_full: zregex.MatchSlots = .{ .slots = &s_full };
        var o_tiny: zregex.MatchSlots = .{ .slots = &s_tiny };
        var scratch = zregex.Scratch.init(gpa);
        defer scratch.deinit();

        try testing.expect(try re.execAt(.{ .wtf8 = &input }, 0, &scratch, &o_full, .{ .max_memo_bytes = 1 << 20 }));
        try testing.expect(try re.execAt(.{ .wtf8 = &input }, 0, &scratch, &o_tiny, .{ .max_memo_bytes = 1 }));
        try testing.expectEqualSlices(?usize, &s_full, &s_tiny);
    }

    // 2. D11: max_steps counts per start position, not across the whole subject.
    //    Each non-matching prefix char costs only a few steps (< 50), so even
    //    across 200 positions (total steps > 50) the match at the end succeeds.
    {
        var re = try zregex.Regex.compileWithOptions(gpa, "(a)\\1", .{ .force_tier = .expert });
        defer re.deinit();
        const input = comptime repeatComptime("x", 200) ++ "aa".*;
        var slots: [4]?usize = undefined;
        var out: zregex.MatchSlots = .{ .slots = &slots };
        var scratch = zregex.Scratch.init(gpa);
        defer scratch.deinit();
        try testing.expect(try re.execAt(.{ .wtf8 = &input }, 0, &scratch, &out, .{ .max_steps = 50 }));
        try testing.expectEqualSlices(?usize, &.{ 200, 202, 200, 201 }, &slots);
    }

    // 3. Reusing the same Scratch after StepLimitExceeded and BacktrackStackExhausted.
    {
        var re = try zregex.Regex.compileWithOptions(gpa, "(a+)+\\1b", .{ .force_tier = .expert });
        defer re.deinit();
        var slots: [4]?usize = undefined;
        var out: zregex.MatchSlots = .{ .slots = &slots };
        var scratch = zregex.Scratch.init(gpa);
        defer scratch.deinit();

        try testing.expectError(error.StepLimitExceeded, re.execAt(.{ .wtf8 = "aaaaaaaaaaaac" }, 0, &scratch, &out, .{ .max_steps = 100 }));
        try testing.expect(!scratch.in_use);
        try testing.expectError(error.BacktrackStackExhausted, re.execAt(.{ .wtf8 = "aaaaaaaaaaaac" }, 0, &scratch, &out, .{ .max_backtrack_stack_bytes = 64 }));
        try testing.expect(!scratch.in_use);
        try testing.expect(try re.execAt(.{ .wtf8 = "aab" }, 0, &scratch, &out, .{}));
        try testing.expectEqualSlices(?usize, &.{ 0, 3, 0, 1 }, &slots);
    }
}

// =============================================================================
// H4: Deterministic generated differential fuzz (DFA vs plain VM vs backtracker)
// =============================================================================

fn genT0Pattern(rng: std.Random, buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, unicode: bool) !void {
    const atoms_cu = [_][]const u8{ "a", "b", "c", "1", ".", "\\d", "\\w", "[ab]", "[^a]", "[a-z]", "\\b", "\\B", "^", "$" };
    const atoms_cp = [_][]const u8{ "a", "b", "é", "😀", "𐐀", ".", "\\d", "\\w", "[a-z]", "[^a]", "\\p{Lu}", "\\b", "\\B", "^", "$" };
    const quants = [_][]const u8{ "", "", "", "?", "*", "+", "*?", "+?", "{1,2}" };
    const atoms = if (unicode) &atoms_cp else &atoms_cu;

    const terms = rng.intRangeAtMost(usize, 1, 4);
    for (0..terms) |t| {
        if (t > 0 and rng.intRangeAtMost(u8, 0, 3) == 0) try buf.append(gpa, '|');
        const roll = rng.intRangeAtMost(u8, 0, 9);
        if (roll < 2) {
            try buf.appendSlice(gpa, "(");
            try buf.appendSlice(gpa, atoms[rng.uintLessThan(usize, atoms.len)]);
            if (rng.boolean()) try buf.appendSlice(gpa, atoms[rng.uintLessThan(usize, atoms.len)]);
            try buf.appendSlice(gpa, ")");
            try buf.appendSlice(gpa, quants[rng.uintLessThan(usize, quants.len)]);
        } else if (roll == 2) {
            try buf.appendSlice(gpa, "(?:");
            try buf.appendSlice(gpa, atoms[rng.uintLessThan(usize, atoms.len)]);
            try buf.append(gpa, '|');
            try buf.appendSlice(gpa, atoms[rng.uintLessThan(usize, atoms.len)]);
            try buf.append(gpa, ')');
            try buf.appendSlice(gpa, quants[rng.uintLessThan(usize, quants.len)]);
        } else {
            const atom = atoms[rng.uintLessThan(usize, atoms.len)];
            try buf.appendSlice(gpa, atom);
            const is_assert = std.mem.eql(u8, atom, "^") or std.mem.eql(u8, atom, "$") or std.mem.eql(u8, atom, "\\b") or std.mem.eql(u8, atom, "\\B");
            if (!is_assert) try buf.appendSlice(gpa, quants[rng.uintLessThan(usize, quants.len)]);
        }
    }
}

test "H4: generated differential fuzz — routed T0 (DFA/fast paths) == plain VM == backtracker" {
    if (zregex.internal.force_backtracker) return;

    const gpa = testing.allocator;
    const subjects = [_][]const u8{
        "",
        "ab1c\nAb",
        "a\rb\u{2028}c\u{2029}d",
        "é😀𐐀𐐨 a_1",
        "a\xED\xA0\x80b\xFFc",
    };
    var subjects16: [subjects.len][]u16 = undefined;
    var n16: usize = 0;
    defer for (subjects16[0..n16]) |s| gpa.free(s);
    for (subjects, 0..) |s, i| {
        subjects16[i] = try subject_mod.utf16FromWtf8(gpa, s);
        n16 = i + 1;
    }

    var prng = std.Random.DefaultPrng.init(0x5A_2026_1000);
    const rng = prng.random();
    var pat: std.ArrayListUnmanaged(u8) = .empty;
    defer pat.deinit(gpa);

    var sc_routed = zregex.Scratch.init(gpa);
    defer sc_routed.deinit();
    var sc_plain = zregex.Scratch.init(gpa);
    defer sc_plain.deinit();
    var sc_bt = zregex.Scratch.init(gpa);
    defer sc_bt.deinit();

    var checked_patterns: usize = 0;
    var dfa_patterns: usize = 0;
    const fallbacks_before = zregex.internal.two_pass_fallbacks.load(.monotonic);

    for (0..200) |_| {
        pat.clearRetainingCapacity();
        const unicode = rng.intRangeAtMost(u8, 0, 2) == 0;
        const opts: zregex.CompileOptions = .{
            .case_insensitive = rng.boolean(),
            .multiline = rng.boolean(),
            .dot_all = rng.boolean(),
            .unicode = unicode,
        };
        try genT0Pattern(rng, &pat, gpa, unicode);

        var re_routed = zregex.Regex.compileWithOptions(gpa, pat.items, opts) catch continue;
        defer re_routed.deinit();
        if (re_routed.t0 == null) continue;

        var plain_opts = opts;
        plain_opts.t0_prefilters = false;
        var re_plain = try zregex.Regex.compileWithOptions(gpa, pat.items, plain_opts);
        defer re_plain.deinit();

        var bt_opts = opts;
        bt_opts.force_tier = .expert;
        var re_bt = try zregex.Regex.compileWithOptions(gpa, pat.items, bt_opts);
        defer re_bt.deinit();

        checked_patterns += 1;
        if (re_routed.t0.?.dfa != null) dfa_patterns += 1;

        const n = re_routed.slotCount();
        const b_routed = try gpa.alloc(?usize, n);
        defer gpa.free(b_routed);
        const b_plain = try gpa.alloc(?usize, n);
        defer gpa.free(b_plain);
        const b_bt = try gpa.alloc(?usize, n);
        defer gpa.free(b_bt);
        var o_routed: zregex.MatchSlots = .{ .slots = b_routed };
        var o_plain: zregex.MatchSlots = .{ .slots = b_plain };
        var o_bt: zregex.MatchSlots = .{ .slots = b_bt };

        for (subjects, subjects16) |s8, s16| {
            for ([_]Subject{ .{ .wtf8 = s8 }, .{ .utf16 = s16 } }) |subj| {
                for ([_]bool{ false, true }) |sticky| {
                    re_routed.sticky = sticky;
                    re_plain.sticky = sticky;
                    re_bt.sticky = sticky;

                    var idx: usize = 0;
                    while (idx <= subj.len()) : (idx = re_routed.advanceIndex(subj, idx)) {
                        const r1 = try re_routed.execAt(subj, idx, &sc_routed, &o_routed, .{});
                        const r2 = try re_plain.execAt(subj, idx, &sc_plain, &o_plain, .{});
                        try testing.expectEqual(r2, r1);
                        if (r1) try testing.expectEqualSlices(?usize, b_plain, b_routed);

                        const r3 = re_bt.execAt(subj, idx, &sc_bt, &o_bt, .{ .max_steps = 50_000 }) catch |err| switch (err) {
                            error.StepLimitExceeded, error.BacktrackStackExhausted => continue,
                            else => return err,
                        };
                        try testing.expectEqual(r3, r1);
                        if (r1) try testing.expectEqualSlices(?usize, b_bt, b_routed);
                    }
                }
            }
        }
    }

    try testing.expect(checked_patterns >= 100);
    try testing.expect(dfa_patterns >= 40);
    try testing.expectEqual(fallbacks_before, zregex.internal.two_pass_fallbacks.load(.monotonic));
}

test "H3 regression: {0,1} (?) over nullable body enforces RepeatMatcher step 2.b in T0" {
    const gpa = testing.allocator;
    const Case = struct {
        pattern: []const u8,
        opts: zregex.CompileOptions = .{},
        input: []const u8,
        start: usize = 0,
        want: [2]usize,
    };
    const cases = [_]Case{
        .{ .pattern = "(?:a*?)?", .input = "a", .want = .{ 0, 1 } },
        .{ .pattern = "(?:\\*{0,1}?)?", .input = "*", .want = .{ 0, 1 } },
        .{ .pattern = "(?:a?b??)?x", .input = "abx", .want = .{ 0, 3 } },
        .{ .pattern = "(?:)?a", .input = "ba", .want = .{ 1, 2 } },
        .{ .pattern = "(?:(?:\\p{Ll}*?[\\u{10400}-\\u{10428}]*?)|^\\B)?", .opts = .{ .unicode = true, .case_insensitive = true }, .input = "kK", .want = .{ 0, 1 } },
        .{ .pattern = "\\p{Ll}*?[\\uDC00-\\uDFFF]*?(?:\\u{10400}*?s*)?", .opts = .{ .unicode = true, .case_insensitive = true, .multiline = true }, .input = "😀x𐐀𐐨", .start = 5, .want = .{ 5, 9 } },
    };
    var scratch = zregex.Scratch.init(gpa);
    defer scratch.deinit();
    var buf: [2]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = &buf };

    for (cases) |c| {
        var re = try zregex.Regex.compileWithOptions(gpa, c.pattern, c.opts);
        defer re.deinit();
        if (!zregex.internal.force_backtracker) try testing.expect(re.t0 != null);
        try testing.expect(try re.execAt(.{ .wtf8 = c.input }, c.start, &scratch, &out, .{}));
        try testing.expectEqual(@as(?usize, c.want[0]), buf[0]);
        try testing.expectEqual(@as(?usize, c.want[1]), buf[1]);
        try expectRouteParity(c.pattern, c.opts, c.input);
    }
}
