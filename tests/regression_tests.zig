//! Historical bugs as permanent regression tests (docs/REGEX_TIERS_PLAN.md,
//! F0d; §8.2 "bugs históricos → tests permanentes"). These are the bugs a
//! parser/matcher rewrite (F1 onward) is most likely to reintroduce.
//!
//! Bugs that already had a dedicated test are *not* duplicated here; this
//! index points at them so the full list lives in one place:
//!
//! | Bug (origin)                                                        | Existing test |
//! |---------------------------------------------------------------------|---------------|
//! | `/(a*)b\1+/` on "baaac" segfaulted (Phase 6)                        | tests/tier2_pipeline_tests.zig: "backtracker: quantified backreference to an empty capture doesn't crash" |
//! | `/[a-z]+/i` ignored case in ranges (Phase 6)                         | src/regex.zig: "Regex: case_insensitive character ranges match both cases (test262 S15.10.2.8_A5_T1)" |
//! | `/[^o]/i` negated class ignored case (Phase 6)                       | src/regex.zig: "Regex: case_insensitive negated character class matches both cases (test262 S15.10.2.6_A3_T7)" |
//! | `/(123){1,}/` lost its last iteration's capture (Phase 6)           | src/regex.zig: "Regex: a quantified capturing group retains its last iteration's capture (test262 S15.10.2.7_A6_T4)" |
//! | `/(a)*/` was not greedy (Phase 6)                                    | src/regex.zig: "Regex: `*` on a capturing group is greedy (test262-style, was matching zero reps)" |
//! | `/^.*?$/` lazy star stuck after one iteration (Phase 6)              | src/regex.zig: "Regex: lazy star `.*?` can expand across multiple iterations (was stuck after one)" |
//! | stale capture across outer iterations (Phase 6)                      | src/regex.zig: "Regex: an optional group nested in a repeated group doesn't leak a stale capture across iterations (test262 S15.10.2.5_A1_T4)" |
//! | backref to a non-participating group failed (Phase 6)                | src/regex.zig: "Regex: a backreference to a group that never participated matches empty (spec, not a failure)" |
//! | negative lookahead's captures leaked (Phase 6)                       | src/regex.zig: "Regex: a negative lookahead's own captures don't leak out, whether it succeeds or fails (test262 S15.10.2.8_A2_T1)" |
//! | metacharacters in a class (`[*&$]`, `[.]`) (Phase 6)                 | src/regex.zig: "Regex: regex metacharacters are literal inside a character class" |
//! | shorthand classes as class members (`[a-c\d]`) (Phase 6)             | src/regex.zig: "Regex: shorthand classes as character class members" |
//! | `[^]` (Phase 6)                                                      | src/regex.zig: "Regex: [^] (negated empty class) matches any character" |
//! | `\s`/`\S` missing `\f`/`\v` (Phase 6)                                | src/regex.zig: "Regex: \\s and \\S include form feed and vertical tab" |
//! | nullable quantifier stack overflow (ce885bf)                        | tests/integration_tests.zig: "Integration: nullable star does not stack-overflow and matches" |
//! | multiline / dot_all / escapes / `{2,1}` (Phase 0)                    | src/regex.zig: "Regex: multiline flag ...", "Regex: dot excludes newline unless dot_all is set", "Regex: \\xHH, \\uHHHH, \\u{...}, \\0 and \\cX escapes", "Regex: invalid quantifier range {n,m} with n > m is rejected" |
//! | duplicate names in exclusive branches (Phase 2)                     | src/regex.zig: "Regex: duplicate named groups in mutually exclusive alternation branches are allowed" (+ the neighbouring duplicate-name tests) |
//!
//! New tests below cover the historical bugs that had no test yet.

const std = @import("std");
const zregex = @import("zregex");
const testing = std.testing;

fn expectFind(pattern: []const u8, input: []const u8, expected: []const u8) !void {
    var re = try zregex.Regex.compile(testing.allocator, pattern);
    defer re.deinit();
    const m = (try re.find(input)) orelse return error.TestExpectedMatch;
    defer m.deinit();
    try testing.expectEqualStrings(expected, m.group(input));
}

// Phase 6: `?` on a capturing group tried "skip" before "consume", so
// `/(a)?a/` on "aa" matched only "a".
test "regression: `?` on a capturing group is greedy (Phase 6)" {
    try expectFind("(a)?a", "aa", "aa");
    var re = try zregex.Regex.compile(testing.allocator, "(a)?a");
    defer re.deinit();
    const m = (try re.find("aa")).?;
    defer m.deinit();
    try testing.expectEqualStrings("a", m.getCapture(1, "aa").?);
}

// a30acf8: `{n}` counts near 2**53-1 overflowed the u32 count accumulator
// (a safety-check panic) before counts were saturated and bounded. What
// matters here is "no panic, no overflow": today such a count compiles
// (min clamped, D10); from F5 it may instead be error.PatternTooLarge.
// Either outcome is acceptable, a crash is not.
test "regression: astronomically large quantifier counts don't overflow (a30acf8)" {
    const patterns = [_][]const u8{
        "b{9007199254740991}",
        "b{9007199254740991,}",
        "b{0,9007199254740991}",
        "b{99999999999999999999999999999999}",
    };
    for (patterns) |p| {
        if (zregex.Regex.compile(testing.allocator, p)) |re| {
            re.deinit();
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {}, // a defined compile error is fine; a panic is not
        }
    }
}

// 7d36074: a WTF-8 lone surrogate (here U+DC00, bytes ED B0 80) was walked
// one raw byte at a time instead of as the single code point it encodes.
test "regression: a WTF-8 lone surrogate is one code point (7d36074)" {
    const lone = "\xED\xB0\x80";
    var re = try zregex.Regex.compile(testing.allocator, "^.$");
    defer re.deinit();
    const m = (try re.find(lone)) orelse return error.TestExpectedMatch;
    defer m.deinit();
    try testing.expectEqual(@as(usize, 3), m.end);

    var two = try zregex.Regex.compile(testing.allocator, "^..$");
    defer two.deinit();
    try testing.expect((try two.find(lone)) == null);
}

// F3b: `^` with `m` looked for a LineTerminator ending at `pos` by also
// testing the byte at `pos - 3` (for the 3-byte LS/PS), which was true for a
// lone LF/CR there too: `/^x/m` matched in "\nabx". Found by the F3b
// old-vs-new comparison.
test "regression: ^ with m needs a LineTerminator right before (F3b)" {
    var re = try zregex.Regex.compileWithOptions(testing.allocator, "^x", .{ .multiline = true });
    defer re.deinit();
    try testing.expect((try re.find("\nabx")) == null);
    try testing.expect((try re.find("\r\nax")) == null);
    const m = (try re.find("ab\u{2028}x")) orelse return error.TestExpectedMatch;
    defer m.deinit();
    try testing.expectEqual(@as(usize, 5), m.start);
}

// F3b: a literal above U+007F is one code point, so it never matches an
// ill-formed byte with the same value, and a raw pattern byte (BYTE) only
// matches that byte.
test "regression: a non-ASCII literal doesn't match a lone byte of its value (F3b)" {
    var re = try zregex.Regex.compile(testing.allocator, "\\u00e9");
    defer re.deinit();
    try testing.expect((try re.find("\xE9")) == null);
    const m = (try re.find("a\u{E9}")) orelse return error.TestExpectedMatch;
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.start);
    try testing.expectEqual(@as(usize, 3), m.end);

    var raw = try zregex.Regex.compile(testing.allocator, "\xE9");
    defer raw.deinit();
    const r = (try raw.find("a\xE9")) orelse return error.TestExpectedMatch;
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), r.start);
    try testing.expect((try raw.find("\u{E9}")) == null);
}

// F0a: AST constructors leaked the new node when appending its child failed
// (found by checkAllAllocationFailures on analyze). Same check on the full
// compile path, over the constructors that append a child.
test "regression: compile doesn't leak on any allocation failure (F0a)" {
    // Disable backing-allocator resizing so failure indices remain deterministic.
    var backing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    const patterns = [_][]const u8{ "(a)b", "(?:ab)*c", "a{2,3}?", "a|b|c", "(?=a)b", "(?<!x)y", "(?<n>a)\\k<n>" };
    for (patterns) |p| {
        try testing.checkAllAllocationFailures(backing.allocator(), struct {
            fn run(gpa: std.mem.Allocator, pattern: []const u8) !void {
                var re = try zregex.Regex.compile(gpa, pattern);
                re.deinit();
            }
        }.run, .{p});
    }
}

// D14: the recursive matcher bounded recursion depth, not stack bytes, so
// whether this pattern answered or crashed depended on the caller's stack.
// Closed in F6a (the explicit-stack backtracker). The pattern is T0, so it
// is forced onto the backtracker here.
const d14_html = "<html>\n<body onXXX=\"alert(event.type);\">\n<p>Kibology for all</p>\n<p>All for Kibology</p>\n</body>\n</html>";
const d14_pattern = "<body.*>((.*\\n?)*?)<\\/body>";

fn runD14(result: *?[2]usize) void {
    var re = zregex.Regex.compileWithOptions(std.heap.page_allocator, d14_pattern, .{ .case_insensitive = true, .force_tier = .expert }) catch return;
    defer re.deinit();
    const m = (re.find(d14_html) catch return) orelse return;
    defer m.deinit();
    result.* = .{ m.start, m.end };
}

fn d14OnStack(stack_size: usize) !?[2]usize {
    var result: ?[2]usize = null;
    const t = try std.Thread.spawn(.{ .stack_size = stack_size }, runD14, .{&result});
    t.join();
    return result;
}

test "regression: D14 pattern answers on an 8 MiB stack (test262 S15.10.2.8_A3_T17)" {
    const r = (try d14OnStack(8 << 20)) orelse return error.TestExpectedMatch;
    try testing.expectEqual(@as(usize, 7), r[0]);
    try testing.expectEqual(@as(usize, 96), r[1]);
}

test "regression: D14 pattern answers on a 1 MiB stack" {
    // Crashed until F1c (D14): the recursive matcher needed more than 1 MiB
    // here. D9's smaller MatchResult (captures out of every frame) brought
    // it to ~103 KiB in ReleaseSafe and ~615 KiB in Debug, so it answers on
    // 1 MiB in both. F6a closed D14 itself (see the 64 KiB test).
    const r = (try d14OnStack(1 << 20)) orelse return error.TestExpectedMatch;
    try testing.expectEqual(@as(usize, 7), r[0]);
    try testing.expectEqual(@as(usize, 96), r[1]);
}

test "regression: D14 pattern answers on a 64 KiB stack (F6a)" {
    // Since F6a the backtracker keeps its choicepoints on the heap: the
    // caller's stack no longer decides whether a match answers.
    const r = (try d14OnStack(64 << 10)) orelse return error.TestExpectedMatch;
    try testing.expectEqual(@as(usize, 7), r[0]);
    try testing.expectEqual(@as(usize, 96), r[1]);
}

// D15, found by the parser fuzzer (F0d, tests/fuzz_stress.zig; original
// input `\2{9007199254740991}\[*`). The recursive matcher spent a stack
// frame per instruction, so the 1000 empty backreferences crashed (Debug,
// or 1 MiB stacks) or hit its depth limit of 1000 (ReleaseSafe, 8 MiB)
// instead of giving the spec's answer. F6a's explicit stack gives it.
test "regression: a chain of empty backreferences matches empty (fuzz, D15)" {
    var re = try zregex.Regex.compile(testing.allocator, "()\\1{1000}");
    defer re.deinit();
    const m = (try re.find("")) orelse return error.TestExpectedMatch;
    defer m.deinit();
    try testing.expectEqual(@as(usize, 0), m.end);
    try testing.expectEqual(@as(usize, 0), m.getCaptureIndices(1).?.end);
}

test "regression: D15 on a 64 KiB stack (F6a)" {
    const Ctx = struct {
        end: ?usize = null,
        fn run(ctx: *@This()) void {
            var re = zregex.Regex.compile(std.heap.page_allocator, "()\\1{1000}") catch return;
            defer re.deinit();
            const m = (re.find("") catch return) orelse return;
            defer m.deinit();
            ctx.end = m.end;
        }
    };
    var ctx: Ctx = .{};
    const t = try std.Thread.spawn(.{ .stack_size = 64 << 10 }, Ctx.run, .{&ctx});
    t.join();
    try testing.expectEqual(@as(?usize, 0), ctx.end);
}

/// `pattern` (flags: `i` only) on `input` with the backtracker forced
/// (`force_tier = .expert`), against V8's `indices` (`null` = unset).
fn expectExpert(pattern: []const u8, ignore_case: bool, input: []const u8, expected: []const ?usize) !void {
    return expectExpertLimits(pattern, ignore_case, input, expected, .{});
}

fn expectExpertLimits(pattern: []const u8, ignore_case: bool, input: []const u8, expected: ?[]const ?usize, limits: zregex.ExecLimits) !void {
    const a = testing.allocator;
    var re = try zregex.Regex.compileWithOptions(a, pattern, .{ .case_insensitive = ignore_case, .force_tier = .expert });
    defer re.deinit();
    var scratch = zregex.Scratch.init(a);
    defer scratch.deinit();
    const slots = try a.alloc(?usize, re.slotCount());
    defer a.free(slots);
    var out: zregex.MatchSlots = .{ .slots = slots };
    const found = try re.execAt(.{ .wtf8 = input }, 0, &scratch, &out, limits);
    const want = expected orelse return testing.expect(!found);
    try testing.expect(found);
    try testing.expectEqualSlices(?usize, want, slots);
}

// Bugs of the backtracker's Phase 6 (docs/ECMASCRIPT_COMPATIBILITY_PLAN.md,
// index at the top of this file), each on the backtracker itself (F6a):
// the tests listed in the index run on T0's VM since F4a when the pattern
// is T0. Expected values are V8's.
test "regression: Phase 6 bugs on the backtracker (F6a)" {
    try expectExpert("(a*)b\\1+", false, "baaac", &.{ 0, 1, 0, 0 });
    try expectExpert("[a-z]+", true, "xABCz", &.{ 0, 5 });
    try expectExpert("[^o]", true, "Oa", &.{ 1, 2 });
    try expectExpert("(123){1,}", false, "123123", &.{ 0, 6, 3, 6 });
    try expectExpert("(a)*", false, "aaa", &.{ 0, 3, 2, 3 });
    try expectExpert("^.*?$", false, "abc", &.{ 0, 3 });
    try expectExpert("(z)((a+)?(b+)?(c))*", false, "zaacbbbcac", &.{ 0, 10, 0, 1, 8, 10, 8, 9, null, null, 9, 10 });
    try expectExpert("(a)?\\1b", false, "b", &.{ 0, 1, null, null });
    try expectExpert("(.*?)a(?!(a+)b\\2c)\\2(.*)", false, "baaabaac", &.{ 0, 8, 0, 2, null, null, 3, 8 });
    try expectExpert("[*&$]", false, "a*b", &.{ 1, 2 });
    try expectExpert("[a-c\\d]+", false, "x1a2", &.{ 1, 4 });
    try expectExpert("[^]", false, "\n", &.{ 0, 1 });
    try expectExpert("\\s\\S", false, "\x0c\x0bx", &.{ 1, 3 });
    try expectExpert("(a)?a", false, "aa", &.{ 0, 2, 0, 1 });
}

// A loop whose body isn't a single atom cost the recursive matcher a stack
// frame per instruction: past ~330 iterations it hit its depth limit (or
// crashed on a small stack). V8's answers.
test "regression: long non-simple loops on the backtracker (F6a)" {
    const a = testing.allocator;
    const xs = try std.mem.concat(a, u8, &.{ "x", &@as([10000]u8, @bitCast(@as([5000][2]u8, @splat("ab".*)))), "x" });
    defer a.free(xs);
    try expectExpert("(x)(?:ab)*\\1", false, xs, &.{ 0, 10002, 0, 1 });
    try expectExpert("(?:(a)|b)*\\1", false, &@as([2000]u8, @splat('b')), &.{ 0, 2000, null, null });
}

test "regression: the backtracker's limits are errors, not crashes (F6a)" {
    // One choicepoint (and one loop guard) per iteration of `(?:ab)*`.
    try testing.expectError(error.BacktrackStackExhausted, expectExpertLimits("(x)(?:ab)*\\1", false, "x" ++ @as([200]u8, @bitCast(@as([100][2]u8, @splat("ab".*)))) ++ "x", null, .{ .max_backtrack_stack_bytes = 1024 }));
    try expectExpertLimits("(x)(?:ab)*\\1", false, "x" ++ @as([200]u8, @bitCast(@as([100][2]u8, @splat("ab".*)))) ++ "x", &.{ 0, 202, 0, 1 }, .{ .max_backtrack_stack_bytes = 64 << 10 });
    try testing.expectError(error.StepLimitExceeded, expectExpertLimits("(a+)+b", false, &@as([41]u8, @splat('a')), null, .{}));
    try testing.expectError(error.StepLimitExceeded, expectExpertLimits("(a|aa)*c", false, &@as([41]u8, @splat('a')), null, .{}));
    // 0 lifts each limit.
    try expectExpertLimits("()\\1{1000}", false, "", &.{ 0, 0, 0, 0 }, .{ .max_backtrack_stack_bytes = 0 });
}

// Bug F (docs/F6A_PRECHECK.md): once a positive lookahead succeeded, its
// captures survived a later backtrack past it (the recursive matcher kept
// them outside any rollback). The trail undoes them (F6a). V8's indices;
// the last three pin the lookahead capture rules that don't change.
test "regression: a positive lookahead's captures are undone when backtracking past it (bug F, F6a)" {
    try expectExpert("(?:(?=(a))ab|ac)", false, "ac", &.{ 0, 2, null, null });
    try expectExpert("(?=(a))?.b|..", false, "ac", &.{ 0, 2, null, null });
    try expectExpert("(?:(?=(a+))a*x|a*)", false, "aay", &.{ 0, 2, null, null });
    try expectExpert("(?=(a+))a*b\\1", false, "baaabac", &.{ 3, 6, 3, 4 });
    try expectExpert("(?=(a))a", false, "a", &.{ 0, 1, 0, 1 });
    try expectExpert("(?!(a)b)a", false, "ac", &.{ 0, 1, null, null });
    try expectExpert("(?!(a))\\1b", false, "b", &.{ 0, 1, null, null });
}

/// B′ (F6b step 1): the first match of `pattern` (flags: i, u) from 0 in
/// UTF-16 units, run on UTF-16 and on WTF-8 (converted), with LookLinear on
/// and off: all four must agree with `want` (V8's, `null`: no match).
fn expectLookbehind(pattern: []const u8, flags: []const u8, input: []const u8, want: ?[]const i64) !void {
    const a = testing.allocator;
    const s16 = try zregex.internal.subject.utf16FromWtf8(a, input);
    defer a.free(s16);
    for ([_]bool{ true, false }) |linear| {
        var re = try zregex.Regex.compileWithOptions(a, pattern, .{
            .case_insensitive = std.mem.indexOfScalar(u8, flags, 'i') != null,
            .unicode = std.mem.indexOfScalar(u8, flags, 'u') != null,
            .v = std.mem.indexOfScalar(u8, flags, 'v') != null,
            .t2_look_linear = linear,
        });
        defer re.deinit();
        var scratch = zregex.Scratch.init(a);
        defer scratch.deinit();
        const slots = try a.alloc(?usize, re.slotCount());
        defer a.free(slots);
        var out: zregex.MatchSlots = .{ .slots = slots };
        for ([_]zregex.Subject{ .{ .utf16 = s16 }, .{ .wtf8 = input } }) |subj| {
            const found = try re.execAt(subj, 0, &scratch, &out, .{});
            const ok = if (want) |w| found and w.len == slots.len and for (w, slots) |x, g| {
                const u: i64 = if (g) |v| @intCast(if (subj == .wtf8) try zregex.internal.subject.wtf8ToUtf16Index(input, v) else v) else -1;
                if (u != x) break false;
            } else true else !found;
            if (!ok) {
                std.debug.print("/{s}/{s} on \"{s}\" ({s}, look_linear {}): want {any}, got {any} (found {})\n", .{ pattern, flags, input, @tagName(subj), linear, want, slots, found });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "B′: a lookbehind of fixed length runs on the explicit-stack backtracker (V8's values)" {
    try expectLookbehind("(?<!\\$)\\d+", "", "$12 34", &.{ 2, 3 });
    try expectLookbehind("(?<=\\$)\\d+", "", "$12 34", &.{ 1, 3 });
    try expectLookbehind("(?<=ab)c", "", "abc", &.{ 2, 3 });
    try expectLookbehind("(?<!ab)c", "", "abc", null);
    try expectLookbehind("(?<=^)a", "", "a", &.{ 0, 1 });
    try expectLookbehind("(?<!^a)b", "", "ab", null);
    // Fewer than L characters before: positive fails, negative holds.
    try expectLookbehind("(?<!a)b", "", "b", &.{ 0, 1 });
    try expectLookbehind("(?<=a)", "", "a", &.{ 1, 1 });
    try expectLookbehind("(?<=[a-c]{2})d", "", "abcd", &.{ 3, 4 });
    // L counts code units without `u` (WTF-8's b+2 is a position), code
    // points with it.
    try expectLookbehind("(?<=\u{1F600})x", "", "\u{1F600}x", &.{ 2, 3 });
    try expectLookbehind("(?<=\u{1F600})x", "u", "\u{1F600}x", &.{ 2, 3 });
    try expectLookbehind("(?<=.)x", "u", "\u{1F600}x", &.{ 2, 3 });
    try expectLookbehind("(?<=.)x", "", "\u{1F600}x", &.{ 2, 3 });
    try expectLookbehind("(?<=..)x", "", "\u{1F600}x", &.{ 2, 3 });
    try expectLookbehind("(?<=..)x", "u", "\u{1F600}x", null);
    // Case folding inside the body.
    try expectLookbehind("(?<=\u{DF})a", "iu", "\u{1E9E}a", &.{ 1, 2 });
    try expectLookbehind("(?<=K)x", "iu", "\u{212A}x", &.{ 1, 2 });
    // RepeatMatcher step 2.b now applies to patterns with a lookbehind.
    try expectLookbehind("(?<=x)(a*)*", "", "xaa", &.{ 1, 3, 1, 3 });
}

// F7c-4: the API contract (docs/API.md). These lists are the contract: a
// new stable symbol or error, or one gone, fails here until docs/API.md and
// the list change together (the freeze: no new error in a public set).
fn expectNames(comptime names: []const []const u8, comptime actual: anytype) !void {
    @setEvalBranchQuota(100_000);
    try testing.expectEqual(names.len, actual.len);
    inline for (actual) |a| {
        const found = inline for (names) |n| {
            if (comptime std.mem.eql(u8, n, a)) break true;
        } else false;
        if (!found) {
            std.debug.print("not in the contract: {s}\n", .{a});
            return error.TestUnexpectedResult;
        }
    }
}

test "F7c-4: the stable root is exactly the 19 declarations of docs/API.md" {
    try expectNames(&.{
        "version", "Regex",      "CompileOptions", "RegexError", "MatchResult", "CaptureIndices", "Subject",
        "Scratch", "MatchSlots", "MatchIterator",  "ExecLimits", "ExecError",   "test_",          "find",
        "findAll", "replace",    "replaceAll",     "unicode",    "internal",
    }, @typeInfo(zregex).@"struct".decl_names);
}

test "F7c-4b: mixed operators and non-atom operands in a v class are a SyntaxError" {
    const v: zregex.CompileOptions = .{ .v = true };
    const Case = struct { []const u8, anyerror };
    // V8 (Node 22) throws a SyntaxError on each.
    for ([_]Case{
        // A list or a range as the left operand: `[ab&&[c]]` and
        // `[a-z&&[b]]` compiled until F7c-4b, the others were
        // UnsupportedFeature.
        .{ "[ab&&[c]]", error.InvalidClassSetOperand },
        .{ "[a-z&&[b]]", error.InvalidClassSetOperand },
        .{ "[a-z--\\p{Lu}]", error.InvalidClassSetOperand },
        .{ "[a-z--b]", error.InvalidClassSetOperand },
        .{ "[a\\-\\-b&&c]", error.InvalidClassSetOperand },
        // `--` and `&&` in one class: the first three were
        // UnsupportedFeature (the bare operand stopped the parse first).
        .{ "[a--b&&c]", error.MixedClassSetOperators },
        .{ "[a&&b--c]", error.MixedClassSetOperators },
        .{ "[\\w&&\\d--x]", error.MixedClassSetOperators },
        .{ "[[a]--[b]--[c]&&[d]]", error.MixedClassSetOperators },
        .{ "[[a]&&[b]--[c]]", error.MixedClassSetOperators },
    }) |c| {
        try testing.expectError(c[1], zregex.Regex.compileWithOptions(testing.allocator, c[0], v));
    }
    // V8 accepts these. One operation between nested classes compiles; a
    // range as an operand is written nested.
    for ([_][]const u8{ "[[a]--[b]]", "[[a]&&[b]]", "[[a-z]--[b]]" }) |p| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, p, v);
        re.deinit();
    }
    // A bare character or shorthand as the right operand (bug B) and a
    // chain of one operator: UnsupportedFeature until F5c 1.1.
    for ([_][]const u8{ "[a--b]", "[a&&b]", "[[a]&&b]", "[\\p{L}--a]", "[\\w--\\d]", "[[a-z]--b]", "[a--b--c]" }) |p| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, p, v);
        re.deinit();
    }
}

test "F5c 1.1: bare operands, chained operators and nested unions under v" {
    const v: zregex.CompileOptions = .{ .v = true };
    const In = struct { []const u8, bool };
    // Each row: whole-input matches as V8 (Node 22) gives them.
    const cases = [_]struct { []const u8, []const In }{
        // A bare character or shorthand operand (bug B).
        .{ "[\\p{L}--a]", &.{ .{ "a", false }, .{ "b", true }, .{ "5", false } } },
        .{ "[\\w--\\d]", &.{ .{ "a", true }, .{ "5", false }, .{ "_", true }, .{ "-", false } } },
        .{ "[a--b]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[\\d--5]", &.{ .{ "4", true }, .{ "5", false }, .{ "6", true } } },
        .{ "[a&&a]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[\\w&&\\d]", &.{ .{ "a", false }, .{ "7", true } } },
        .{ "[_&&_]", &.{ .{ "_", true }, .{ "a", false } } },
        .{ "[[a-z]--a]", &.{ .{ "a", false }, .{ "b", true } } },
        .{ "[[a-z]&&\\d]", &.{ .{ "a", false }, .{ "1", false } } },
        .{ "[^\\w--\\d]", &.{ .{ "a", false }, .{ "5", true }, .{ "-", true } } },
        .{ "[\\d--\\b]", &.{ .{ "1", true }, .{ "\x08", false } } },
        .{ "[a&&\\&]", &.{ .{ "a", false }, .{ "&", false } } },
        .{ "[\\&&&\\&]", &.{ .{ "&", true }, .{ "a", false } } },
        .{ "[a--\\-]", &.{ .{ "a", true }, .{ "-", false } } },
        // A chain of one operator, from left to right.
        .{ "[a--b--c]", &.{ .{ "a", true }, .{ "b", false }, .{ "c", false } } },
        .{ "[\\w&&\\d&&[0-5]]", &.{ .{ "3", true }, .{ "7", false }, .{ "a", false } } },
        .{ "[\\p{L}--[a-z]--\\p{Lu}]", &.{ .{ "a", false }, .{ "B", false }, .{ "\u{e9}", true } } },
        .{ "[[a-z]--[b]--[c]--d]", &.{ .{ "a", true }, .{ "b", false }, .{ "c", false }, .{ "d", false }, .{ "e", true } } },
        // A union with nested classes.
        .{ "[[a][b]]", &.{ .{ "a", true }, .{ "b", true }, .{ "c", false } } },
        .{ "[[a]b]", &.{ .{ "a", true }, .{ "b", true }, .{ "c", false } } },
        .{ "[a[b]]", &.{ .{ "a", true }, .{ "b", true }, .{ "c", false } } },
        .{ "[[a]]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[^[a]]", &.{ .{ "a", false }, .{ "b", true } } },
        .{ "[[^a]]", &.{ .{ "a", false }, .{ "b", true } } },
        .{ "[^[^a]]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[a-z[0-9]_]", &.{ .{ "Z", false }, .{ "_", true }, .{ "9", true }, .{ "a", true }, .{ "-", false } } },
        .{ "[[a--b]]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[\\d[a]]", &.{ .{ "1", true }, .{ "a", true }, .{ "b", false } } },
        .{ "[\\p{Lu}[a]]", &.{ .{ "A", true }, .{ "a", true }, .{ "b", false } } },
        .{ "[[[a]]]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[[a][^a]]", &.{ .{ "a", true }, .{ "b", true } } },
        // A nested operation as an operand: InvalidPattern before F5c 1.1.
        .{ "[[[a]--[b]]--[c]]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[[a]--[[b]--[c]]]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[[a]&&[[a]&&[a]]]", &.{ .{ "a", true }, .{ "b", false } } },
        .{ "[[[a-z]--[b]]&&[a-c]]", &.{ .{ "a", true }, .{ "b", false }, .{ "c", true }, .{ "d", false } } },
        .{ "[[a-c]--[[b][c]]]", &.{ .{ "a", true }, .{ "b", false }, .{ "c", false } } },
    };
    for (cases) |c| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, c[0], v);
        defer re.deinit();
        for (c[1]) |in| {
            if (try re.matchFull(in[0]) != in[1]) {
                std.debug.print("/{s}/v on \"{s}\": expected {}\n", .{ c[0], in[0], in[1] });
                return error.TestUnexpectedResult;
            }
        }
    }
    // Still a SyntaxError (V8 too): `&&` followed by `&`, an operand that
    // is a list or a range, a union before an operator, a mix.
    const Bad = struct { []const u8, anyerror };
    for ([_]Bad{
        .{ "[a&&&b]", error.InvalidClassSetOperand },
        .{ "[[a]&&&[b]]", error.InvalidClassSetOperand },
        .{ "[_&&_&&]", error.InvalidClassSetOperand },
        .{ "[a&&&]", error.InvalidClassSetOperand },
        .{ "[\\d&&&]", error.InvalidClassSetOperand },
        .{ "[a--b-c]", error.InvalidClassSetOperand },
        .{ "[a&&b-c]", error.InvalidClassSetOperand },
        .{ "[[a]--b[c]]", error.InvalidClassSetOperand },
        .{ "[a--[b]c]", error.InvalidClassSetOperand },
        .{ "[a--b--]", error.InvalidClassSetOperand },
        .{ "[a---b]", error.InvalidClassSetOperand },
        .{ "[[a][b]--[c]]", error.InvalidClassSetOperand },
        .{ "[[a-z--b]c]", error.InvalidClassSetOperand },
        .{ "[a--b&&c--d]", error.MixedClassSetOperators },
        .{ "[[a]&&[b]&&[c]--[d]]", error.MixedClassSetOperators },
        .{ "[[a]-b]", error.InvalidClassSetOperand },
        .{ "[a--b", error.UnexpectedToken },
    }) |c| {
        try testing.expectError(c[1], zregex.Regex.compileWithOptions(testing.allocator, c[0], v));
    }
    // Under `iv` operands fold before set ops (`MaybeSimpleCaseFolding`).
    const iv: zregex.CompileOptions = .{ .v = true, .case_insensitive = true };
    {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, "[a--b]", iv);
        defer re.deinit();
        try testing.expect(try re.matchFull("A"));
        try testing.expect(!try re.matchFull("B"));
    }
    {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, "[[a]b]", iv);
        defer re.deinit();
        try testing.expect(try re.matchFull("A"));
        try testing.expect(try re.matchFull("B"));
    }
    {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, "[\\w--\\d]", iv);
        defer re.deinit();
        try testing.expect(try re.matchFull("A"));
        try testing.expect(try re.matchFull("\u{212A}"));
        try testing.expect(!try re.matchFull("5"));
    }
    {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, "[\\d--5]", iv);
        defer re.deinit();
        try testing.expect(try re.matchFull("4"));
        try testing.expect(!try re.matchFull("5"));
    }
    // A chain of 10,000 operands: the node is n-ary, so neither the parser,
    // the lowering nor `deinit` recurses per operand.
    {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try buf.appendSlice(testing.allocator, "[\\p{L}");
        for (0..10_000) |i| {
            try buf.appendSlice(testing.allocator, "--");
            try buf.append(testing.allocator, @intCast('a' + i % 26));
        }
        try buf.append(testing.allocator, ']');
        var re = try zregex.Regex.compileWithOptions(testing.allocator, buf.items, v);
        defer re.deinit();
        try testing.expect(try re.matchFull("A"));
        try testing.expect(!try re.matchFull("q"));
    }
}

test "F7c-4: RegexError and ExecError are the error sets of docs/API.md" {
    try expectNames(&.{
        "OutOfMemory",             "BufferTooSmall",    "TierUnavailable",        "InvalidGroupName",
        "UnsupportedFeature",      "UnmatchedBracket",  "InvalidRepeat",          "UnterminatedRepeat",
        "InvalidEscape",           "UnexpectedToken",   "UnexpectedEOF",          "UnmatchedParen",
        "InvalidCharRange",        "InvalidQuantifier", "EmptyGroup",             "EmptyAlternation",
        "DuplicateGroupName",      "UnknownGroupName",  "UnknownUnicodeProperty", "InvalidClassSetOperand",
        "MixedClassSetOperators",  "NestingTooDeep",    "TooManyCaptures",        "InvalidPattern",
        "UnsupportedNode",         "TooManyGroups",     "UnknownOpcode",          "PatternTooLarge",
        "UnexpectedEndOfBytecode", "UnresolvedLabels",  "RecursionLimitExceeded", "StepLimitExceeded",
        "BacktrackStackExhausted", "InvalidCharSet",    "IncompatibleFlags",
    }, @typeInfo(zregex.RegexError).error_set.error_names.?);
    try expectNames(&.{
        "OutOfMemory",             "UnknownOpcode",  "UnexpectedEndOfBytecode", "StepLimitExceeded",
        "BacktrackStackExhausted", "InvalidCharSet", "InvalidIndex",            "SlotsTooSmall",
    }, @typeInfo(zregex.ExecError).error_set.error_names.?);
}

// F7c-3: the root of the module is the stable API; the engine's pieces are
// in `zregex.internal`, without stability guarantee.
test "F7c-3: internal symbols live in zregex.internal, not at the root" {
    const moved = [_][]const u8{
        "DynBuf",      "BitSet256",         "DynBitSet",      "Pool",          "Pooled",         "debug",
        "Budget",      "Opcode",            "OpcodeCategory", "Instruction",   "BytecodeWriter", "BytecodeReader",
        "disassemble", "Token",             "TokenType",      "Lexer",         "Node",           "NodeType",
        "Parser",      "ParseError",        "lower",          "CodeGenerator", "CodegenError",   "MAX_PROGRAM_BYTES",
        "compile",     "compileSimple",     "CompileResult",  "compileTiers",  "Compiled",       "TierUnavailable",
        "NamedGroup",  "force_backtracker", "CharSet",        "hir",           "subject",        "tier2",
        "tier0",       "Capture",           "Matcher",        "analysis",      "analyze",        "two_pass_fallbacks",
    };
    inline for (moved) |name| {
        try testing.expect(!@hasDecl(zregex, name));
        try testing.expect(@hasDecl(zregex.internal, name));
    }
    inline for (.{ "placeholder", "zig_version_required", "Optimizer", "OptLevel" }) |name| {
        try testing.expect(!@hasDecl(zregex, name) and !@hasDecl(zregex.internal, name));
    }
    inline for (.{ "version", "Regex", "CompileOptions", "RegexError", "MatchResult", "CaptureIndices", "Subject", "Scratch", "MatchSlots", "MatchIterator", "ExecLimits", "ExecError", "test_", "find", "findAll", "replace", "replaceAll", "unicode" }) |name| {
        try testing.expect(@hasDecl(zregex, name));
    }
}

fn compileOrError(pattern: []const u8) zregex.RegexError!void {
    const re = try zregex.Regex.compile(testing.allocator, pattern);
    re.deinit();
}

test "F7c-3: RegexError names compile's errors" {
    try compileOrError("a+");
    try testing.expectError(error.InvalidCharRange, compileOrError("[z-a]"));
    const e: zregex.RegexError = error.UnsupportedFeature;
    try testing.expect(e == error.UnsupportedFeature);
}

test "F7c-3: replace and replaceAll one-shot functions (V8's results)" {
    const a = testing.allocator;
    const one = try zregex.replace(a, "(\\d+)-(\\d+)", "10-20 and 30-40", "$2-$1");
    defer a.free(one);
    try testing.expectEqualStrings("20-10 and 30-40", one);
    const all = try zregex.replaceAll(a, "(\\d+)-(\\d+)", "10-20 and 30-40", "$2-$1");
    defer a.free(all);
    try testing.expectEqualStrings("20-10 and 40-30", all);
}

// F7c-2: CHAR2 (0x02) and LOOP (0x16) were never emitted; their values are
// reserved (`RESERVED_02`, `RESERVED_16`). No pattern's bytecode holds them.
test "F7c-2: the reserved opcodes 0x02 and 0x16 are never emitted" {
    const a = testing.allocator;
    const Opcode = zregex.internal.tier2.opcodes.Opcode;
    const cases = [_]struct { p: []const u8, o: zregex.CompileOptions = .{} }{
        .{ .p = "abc" },                                    .{ .p = "a|b|cd" },
        .{ .p = "a*b+c?d{2,5}e{3}f{2,}?" },                 .{ .p = "(a)(?<n>b)\\1\\k<n>" },
        .{ .p = "[a-z\u{E9}]\\d\\w\\s." },                  .{ .p = "(?=a)(?!b)(?<=c)(?<!d)" },
        .{ .p = "(?<=a+(b)\\1)c" },                         .{ .p = "^a$\\b\\B" },
        .{ .p = "(?:ab){2,3}" },                            .{ .p = "[^abc]+?" },
        .{ .p = "ab", .o = .{ .case_insensitive = true } }, .{ .p = "\\p{L}+\\u{1F600}", .o = .{ .unicode = true } },
        .{ .p = "[[a-z]--[q]]", .o = .{ .v = true } },      .{ .p = "[a-z]k", .o = .{ .v = true, .case_insensitive = true } },
        .{ .p = "a*+", .o = .{ .possessive = true } },
    };
    for (cases) |c| {
        const r = try zregex.internal.compile(a, c.p, c.o);
        defer r.deinit();
        var pc: usize = 0;
        while (pc < r.bytecode.len) {
            const inst = try zregex.internal.tier2.format.decodeInstruction(r.bytecode, pc);
            try testing.expect(inst.opcode != Opcode.RESERVED_02 and inst.opcode != Opcode.RESERVED_16);
            pc += inst.size;
        }
    }
}

// v with i (ECMA-262 MaybeSimpleCaseFolding): every operand folds before
// negation ([^...], \P{...}) and set operations (--, &&).
test "F7c-0: v with i MaybeSimpleCaseFolding (properties, negated classes, set operations)" {
    const a = testing.allocator;
    try expectLookbehind("[a-z]", "iv", "\u{212A}", &.{ 0, 1 });
    try expectLookbehind("[a-z]", "iv", "\u{17F}", &.{ 0, 1 });
    try expectLookbehind("k", "iv", "\u{212A}", &.{ 0, 1 });
    try expectLookbehind("\u{3C3}", "iv", "\u{3C2}", &.{ 0, 1 });
    try expectLookbehind("\u{DF}", "iv", "\u{1E9E}", &.{ 0, 1 });
    try expectLookbehind("[\\w]", "iv", "\u{17F}", &.{ 0, 1 });
    try expectLookbehind("[\\W]", "iv", "\u{212A}", null);
    try expectLookbehind("[^\\W]", "iv", "\u{212A}", &.{ 0, 1 });
    // Closed set ops.
    try expectLookbehind("[[0-9]--[5]]", "iv", "7", &.{ 0, 1 });
    try expectLookbehind("[[0-9]--[5]]", "iv", "5", null);
    // Open set ops, properties, and negated classes under iv.
    try expectLookbehind("[[a-z]--[q]]", "iv", "Q", null);
    try expectLookbehind("[[a-z]--[q]]", "iv", "q", null);
    try expectLookbehind("[[a-z]--[q]]", "iv", "R", &.{ 0, 1 });
    try expectLookbehind("[\\p{Lu}--[A-Z]]", "iv", "a", null);
    try expectLookbehind("[\\p{Lu}--[A-Z]]", "iv", "\u{00E9}", &.{ 0, 1 });
    try expectLookbehind("\\p{Lu}", "iv", "a", &.{ 0, 1 });
    try expectLookbehind("\\P{Lu}", "iv", "a", null);
    try expectLookbehind("\\P{Lu}", "iv", "A", null);
    try expectLookbehind("\\P{Lu}", "iv", "1", &.{ 0, 1 });
    try expectLookbehind("[^a-z]", "iv", "A", null);
    try expectLookbehind("[^a-z]", "iv", "\u{212A}", null);
    try expectLookbehind("[^a-z]", "iv", "1", &.{ 0, 1 });
    try expectLookbehind("[\\q{aB}--\\q{Ab}]", "iv", "ab", null);
    try expectLookbehind("(?i:\\P{Lu})", "v", "a", null);
    try expectLookbehind("(?-i:\\P{Lu})", "iv", "a", &.{ 0, 1 });
    // Without `i`, or with `u` instead of `v`, nothing changes.
    for ([_][]const u8{ "\\p{Lu}", "[^a-z]", "[[a-z]--[q]]" }) |p| {
        var re = try zregex.Regex.compileWithOptions(a, p, .{ .v = true });
        re.deinit();
    }
    var ru = try zregex.Regex.compileWithOptions(a, "[^a-z]\\P{Lu}", .{ .unicode = true, .case_insensitive = true });
    ru.deinit();
}

test "B′: other lookbehinds are error.UnsupportedFeature, after syntax errors" {
    const a = testing.allocator;
    // F6b(1): variable length without captures, backreferences or
    // lookarounds inside runs outside `u`/`v` (V8's results).
    try expectLookbehind("(?<=a+)b", "", "aaab", &.{ 3, 4 });
    try expectLookbehind("(?<=a|bc)d", "", "bcd", &.{ 2, 3 });
    try expectLookbehind("(?<!(?:x|yz))", "", "yz", &.{ 0, 0 });
    try expectLookbehind("(?<=a?)b", "", "b", &.{ 0, 1 });
    try expectLookbehind("(?=(?<=a*))b", "", "ab", &.{ 1, 2 });
    // F6b(2): captures inside, saved right to left (the second group is
    // matched first and takes all it can).
    try expectLookbehind("(?<=(a))b", "", "ab", &.{ 1, 2, 0, 1 });
    try expectLookbehind("(?<=(a+))b", "", "aaab", &.{ 3, 4, 0, 3 });
    try expectLookbehind("(?<=(\\d+)(\\d+))$", "", "1053", &.{ 4, 4, 0, 1, 1, 4 });
    try expectLookbehind("(?<!(^|[ab]))\\w{2}", "", "abcdef", &.{ 3, 5, -1, -1 });
    // F6b(3): backreferences inside, compared right to left against the
    // text before the position; a group to the right is matched first.
    try expectLookbehind("(a)(?<=\\1)b", "", "aab", &.{ 1, 3, 1, 2 });
    try expectLookbehind("(?<=\\1(a))b", "", "aab", &.{ 2, 3, 1, 2 });
    try expectLookbehind("(?<=\\1(a))b", "", "ab", null);
    try expectLookbehind("(?<=(\\w)\\1)x", "", "aax", &.{ 2, 3, 1, 2 }); // \1 not set yet: empty
    try expectLookbehind("(?<=\\1(\\w+))x", "", "abcabcx", &.{ 6, 7, 3, 6 });
    try expectLookbehind("(?<=\\1\\1(a))b", "", "aaab", &.{ 3, 4, 2, 3 });
    try expectLookbehind("(?<!\\1(a))b", "", "aab", null);
    // Under `i`, equal characters of different lengths in WTF-8 (U+2C65 is
    // three bytes, U+023A two).
    try expectLookbehind("(?<=\\1(\u{2C65}))x", "i", "\u{23A}\u{2C65}x", &.{ 2, 3, 1, 2 });
    try expectLookbehind("(?<=\\1(\u{23A}))x", "i", "\u{2C65}\u{23A}x", &.{ 2, 3, 1, 2 });
    // Nested lookarounds inside a backward lookbehind (test262 lookBehind/nested-lookaround.js).
    try expectLookbehind("(?<=ab(?=c)\\wd)\\w\\w", "", "abcdef", &.{ 4, 6 });
    try expectLookbehind("(?<=a(?=([^a]{2})d)\\w{3})\\w\\w", "", "abcdef", &.{ 4, 6, 1, 3 });
    try expectLookbehind("(?<=a(?=([bc]{2}(?<!a{2}))d)\\w{3})\\w\\w", "", "abcdef", &.{ 4, 6, 1, 3 });
    try expectLookbehind("^faaao?(?<=^f[oa]+(?=o))", "", "faaao", &.{ 0, 4 });
    try expectLookbehind("(?<=a(?=([bc]{2}(?<!a*))d)\\w{3})\\w\\w", "", "abcdef", null);
    try expectLookbehind("(?<=(?=a)b+)c", "", "abbc", null);
    try expectLookbehind("(?<=a+(?!b))c", "", "aac", &.{ 2, 3 });
    // Backward lookbehinds under `u` and `v` (test262 named-groups/lookbehind.js).
    try expectLookbehind("(?<=a+)b", "u", "aaab", &.{ 3, 4 });
    try expectLookbehind("(?<=a+)b", "v", "aaab", &.{ 3, 4 });
    try expectLookbehind("(?<=(?<a>\\w){3})f", "u", "abcdef", &.{ 5, 6, 2, 3 });
    try expectLookbehind("(?<=(?<a>\\w){4})f", "u", "abcdef", &.{ 5, 6, 1, 2 });
    try expectLookbehind("(?<=(?<a>\\w)+)f", "u", "abcdef", &.{ 5, 6, 0, 1 });
    try expectLookbehind("(?<=(?<a>\\w){6})f", "u", "abcdef", null);
    try expectLookbehind("(?<!(?<a>\\d){3})f", "u", "abcdef", &.{ 5, 6, -1, -1 });
    try expectLookbehind("(?<!(?<a>\\D){3})f", "u", "abcdef", null);
    try expectLookbehind("(?<=\\1(a))b", "u", "aab", &.{ 2, 3, 1, 2 });
    // `(?<=\u{1F600}|ab)`: two and two code units without `u`, one and two
    // code points with it. Both compile and match.
    try expectLookbehind("(?<=\u{1F600}|ab)c", "", "\u{1F600}c", &.{ 2, 3 });
    try expectLookbehind("(?<=\u{1F600}|ab)c", "u", "\u{1F600}c", &.{ 2, 3 });
    try expectLookbehind("(?<=\u{1F600}|ab)c", "u", "abc", &.{ 2, 3 });
    // `[a--z]` is InvalidCharRange outside `v` mode (test262 S15.10.4.1_A9_T3.js).
    try testing.expectError(error.InvalidCharRange, zregex.Regex.compile(a, "[a--z]"));
    try testing.expectError(error.InvalidCharRange, zregex.Regex.compileWithOptions(a, "[a--z]", .{ .unicode = true }));
    try expectLookbehind("[!--z]", "", "'", &.{ 0, 1 });
    try expectLookbehind("[!--z]", "u", "-", &.{ 0, 1 });
    try expectLookbehind("[---]", "", "-", &.{ 0, 1 });
    // A quantified lookbehind is a SyntaxError, not an unsupported feature.
    if (zregex.Regex.compile(a, "a(?<=b)*")) |re| {
        re.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expect(err != error.UnsupportedFeature);
}

// Found by the F1c long fuzz run (reduced from
// `(?<n>A\u{1F600}{9007199254740991}){9007199254740991}`): nested
// counted repeats are unrolled, so the counts multiply (here 2^32 copies);
// the codegen built bytecode past 2 GiB and panicked on an i32 jump offset.
// It is now error.PatternTooLarge past MAX_PROGRAM_BYTES. Reachable only
// since F1b, when `\10{` stopped rejecting the pattern that contained it.
test "regression: nested counted repeats past the program cap are PatternTooLarge, not a panic (F1c fuzz)" {
    for ([_][]const u8{ "(?:a{65536}){65536}", "(?:(?:a{1000}){1000}){1000}", "(\\u{1F600}{70000}){70000}" }) |p| {
        try testing.expectError(error.PatternTooLarge, zregex.Regex.compile(testing.allocator, p));
    }
    // Large but reasonable unrolling still compiles.
    var re = try zregex.Regex.compile(testing.allocator, "(?:a{100}){100}");
    re.deinit();
}

test "PatternTooLarge is exactly MAX_PROGRAM_BYTES (16 MiB) of bytecode" {
    const max = zregex.internal.MAX_PROGRAM_BYTES;
    try testing.expectEqual(@as(usize, 16 << 20), max);
    // `a{65536}` is 327680 bytes of copies (5 per `a`) plus MATCH: 51 copies
    // fit the cap, 52 don't.
    const at_cap = try zregex.internal.compile(testing.allocator, "(?:a{65536}){51}", .{});
    defer at_cap.deinit();
    try testing.expect(at_cap.bytecode.len <= max);
    try testing.expect(at_cap.bytecode.len > max - 327680);
    try testing.expectError(error.PatternTooLarge, zregex.internal.compile(testing.allocator, "(?:a{65536}){52}", .{}));
}

// F3c: a lone surrogate written in WTF-8 inside the pattern (bytes ED A0 80),
// and `\` before a non-ASCII character, were split into raw bytes (BYTE),
// which only a WTF-8 subject can match and which a quantifier binds to the
// last byte of. Found by the fuzz's WTF-8 vs UTF-16 comparison.
test "regression: a WTF-8 surrogate or an escaped non-ASCII character in the pattern is one character (F3c)" {
    const a = testing.allocator;
    var lone = try zregex.Regex.compile(a, "^\xED\xA0\x80+$");
    defer lone.deinit();
    const m = (try lone.find("\xED\xA0\x80\xED\xA0\x80")) orelse return error.TestExpectedMatch;
    m.deinit();
    var scratch = zregex.Scratch.init(a);
    defer scratch.deinit();
    var buf: [2]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = &buf };
    const units = [_]u16{ 0xD800, 0xD800 };
    try testing.expect(try lone.execAt(.{ .utf16 = &units }, 0, &scratch, &out, .{}));
    try testing.expectEqualSlices(?usize, &.{ 0, 2 }, &buf);

    var esc = try zregex.Regex.compile(a, "^\\\u{E9}+$");
    defer esc.deinit();
    const e = (try esc.find("\u{E9}\u{E9}")) orelse return error.TestExpectedMatch;
    e.deinit();
}

/// One `execAt` of `pattern` on the backtracker (`force_tier = .expert`),
/// with LookLinear on or off: the slots, how many delegated sites the
/// pattern has and how often the VM and the memo answered.
const LookRun = struct { found: bool, slots: [4]?usize, sites: usize, evals: u64, memo_hits: u64 };

fn lookRun(pattern: []const u8, input: []const u8, look_linear: bool, limits: zregex.ExecLimits) !LookRun {
    const a = testing.allocator;
    var re = try zregex.Regex.compileWithOptions(a, pattern, .{ .force_tier = .expert, .t2_look_linear = look_linear });
    defer re.deinit();
    var scratch = zregex.Scratch.init(a);
    defer scratch.deinit();
    var r: LookRun = .{ .found = false, .slots = @splat(null), .sites = re.compiled.linear.len, .evals = 0, .memo_hits = 0 };
    var out: zregex.MatchSlots = .{ .slots = r.slots[0..re.slotCount()] };
    r.found = try re.execAt(.{ .wtf8 = input }, 0, &scratch, &out, limits);
    r.evals = scratch.bt.look_evals;
    r.memo_hits = scratch.bt.look_memo_hits;
    return r;
}

// LookLinear (F6a, docs/REGEX_TIERS_PLAN.md §4.4 D-B): the switch, both
// ways. On, the lookahead is a delegated site and T0's VM answers it; off,
// there is no site and the VM never runs. Same answer (V8's) either way.
test "LookLinear: t2_look_linear on delegates the lookahead to T0's VM" {
    const r = try lookRun("(?=\\d{3})\\d+", "ab12x12345", true, .{});
    try testing.expect(r.found);
    try testing.expectEqual(@as(usize, 1), r.sites);
    try testing.expect(r.evals > 0);
    try testing.expectEqualSlices(?usize, &.{ 5, 10 }, r.slots[0..2]);
}

test "LookLinear: t2_look_linear off leaves the lookahead to the backtracker" {
    const r = try lookRun("(?=\\d{3})\\d+", "ab12x12345", false, .{});
    try testing.expect(r.found);
    try testing.expectEqual(@as(usize, 0), r.sites);
    try testing.expectEqual(@as(u64, 0), r.evals);
    try testing.expectEqualSlices(?usize, &.{ 5, 10 }, r.slots[0..2]);
}

test "LookLinear: which lookaheads are delegated" {
    const Case = struct { pattern: []const u8, input: []const u8, sites: usize, want: ?[2]usize };
    const cases = [_]Case{
        .{ .pattern = "(?=foo)\\w+", .input = "a foobar", .sites = 1, .want = .{ 2, 8 } },
        .{ .pattern = "(?!\\$)\\d+", .input = "$12 34", .sites = 1, .want = .{ 1, 3 } },
        // A capture, a backreference or a nested lookaround in the body:
        // the backtracker (only the inner, capture-free lookahead goes).
        .{ .pattern = "(?=(a))a", .input = "ba", .sites = 0, .want = .{ 1, 2 } },
        .{ .pattern = "(a)(?=\\1)a", .input = "aa", .sites = 0, .want = .{ 0, 2 } },
        .{ .pattern = "(?=(?=a)a)a", .input = "ba", .sites = 1, .want = .{ 1, 2 } },
        // A lookbehind of fixed length (B′): delegated from `L` back.
        .{ .pattern = "(?<!\\$)\\d+", .input = "$12 34", .sites = 1, .want = .{ 2, 3 } },
        .{ .pattern = "(?<=ab)c|(?<!b)d", .input = "abd abc", .sites = 2, .want = .{ 6, 7 } },
    };
    for (cases) |c| {
        const on = try lookRun(c.pattern, c.input, true, .{});
        const off = try lookRun(c.pattern, c.input, false, .{});
        try testing.expectEqual(c.sites, on.sites);
        try testing.expectEqual(on.found, off.found);
        try testing.expectEqualSlices(?usize, &on.slots, &off.slots);
        const want = c.want orelse {
            try testing.expect(!on.found);
            continue;
        };
        try testing.expect(on.found);
        try testing.expectEqualSlices(?usize, &.{ want[0], want[1] }, on.slots[0..2]);
    }
}

test "LookLinear: the memo answers repeated positions, and off gives the same" {
    // Every start position re-walks the `a`s, asking the lookahead at the
    // same positions again (V8: no match; with the `c`, [2, 6]).
    for ([_][]const u8{ "aaaaaaaab", "abaaac" }) |input| {
        const memo = try lookRun("(?:(?=a)[ab])*c", input, true, .{});
        const no_memo = try lookRun("(?:(?=a)[ab])*c", input, true, .{ .max_memo_bytes = 0 });
        try testing.expect(memo.memo_hits > 0);
        try testing.expectEqual(@as(u64, 0), no_memo.memo_hits);
        try testing.expect(no_memo.evals > memo.evals);
        try testing.expectEqual(memo.found, no_memo.found);
        try testing.expectEqualSlices(?usize, &memo.slots, &no_memo.slots);
    }
    const hit = try lookRun("(?:(?=a)[ab])*c", "abaaac", true, .{});
    try testing.expectEqualSlices(?usize, &.{ 2, 6 }, hit.slots[0..2]);
}

test "LookLinear: the step budget covers the VM too" {
    const long = &@as([2000]u8, @splat('a'));
    try testing.expectError(error.StepLimitExceeded, lookRun("(?=a+b)", long, true, .{ .max_steps = 500 }));
    try testing.expectError(error.StepLimitExceeded, lookRun("(?=a+b)", long, false, .{ .max_steps = 500 }));
    const r = try lookRun("(?=a+b)", long, true, .{});
    try testing.expect(!r.found);
}

// F5b(1b): backreferences under `i` compare with ECMA-262's Canonicalize
// (unicode.casefold, the tables the lowering folds with), not ASCII
// folding; `\b`/`\B` count the extended WordCharacters under `u` + `i`
// (ir.word), in all three executors. Every expected value is V8's.

/// Whether `pattern` with `flags` (`i`, `u`) finds a match in `input`
/// (UTF-16, so astral characters are whole under `u`).
fn v8Test(pattern: []const u8, flags: []const u8, input: []const u8) !bool {
    const a = testing.allocator;
    var re = try zregex.Regex.compileWithOptions(a, pattern, .{
        .case_insensitive = std.mem.indexOfScalar(u8, flags, 'i') != null,
        .unicode = std.mem.indexOfScalar(u8, flags, 'u') != null,
        .v = std.mem.indexOfScalar(u8, flags, 'v') != null,
    });
    defer re.deinit();
    var scratch = zregex.Scratch.init(a);
    defer scratch.deinit();
    const slots = try a.alloc(?usize, re.slotCount());
    defer a.free(slots);
    var out: zregex.MatchSlots = .{ .slots = slots };
    const s16 = try zregex.internal.subject.utf16FromWtf8(a, input);
    defer a.free(s16);
    const found16 = try re.execAt(.{ .utf16 = s16 }, 0, &scratch, &out, .{});
    // The same answer over WTF-8.
    const found8 = try re.execAt(.{ .wtf8 = input }, 0, &scratch, &out, .{});
    if (found16 != found8) {
        std.debug.print("/{s}/{s} on \"{s}\": UTF-16 {}, WTF-8 {}\n", .{ pattern, flags, input, found16, found8 });
        return error.TestUnexpectedResult;
    }
    return found16;
}

test "F7a: \\u{...} is a code point escape only with u or v (bug E, V8)" {
    const Case = struct { []const u8, []const u8, []const u8, bool };
    // Values checked with Node 22 (V8). Without `u`/`v`, Annex B reads `\u`
    // as the letter and `{...}` as a quantifier when it forms one, text
    // otherwise; inside a class the braces and digits are members.
    const cases = [_]Case{
        .{ "\\u{1F600}", "", "u{1F600}", true },
        .{ "\\u{1F600}", "", "\u{1F600}", false },
        .{ "^\\u{2}$", "", "uu", true },
        .{ "^\\u{2}$", "", "\u{2}", false },
        .{ "^\\u{2,3}$", "", "uuu", true },
        .{ "^\\u{41}$", "", "u{41}", false },
        .{ "^[\\u{1F600}]$", "", "u", true },
        .{ "^[\\u{1F600}]$", "", "{", true },
        .{ "^[\\u{1F600}]$", "", "F", true },
        .{ "^[\\u{1F600}]$", "", "}", true },
        .{ "^[\\u{1F600}]$", "", "\u{1F600}", false },
        .{ "\\u{1F600}", "u", "\u{1F600}", true },
        .{ "\\u{1F600}", "v", "\u{1F600}", true },
        .{ "^[\\u{1F600}]$", "u", "\u{1F600}", true },
    };
    for (cases) |c| {
        const got = try v8Test(c[0], c[1], c[2]);
        if (got != c[3]) {
            std.debug.print("/{s}/{s} on \"{s}\": got {}, V8 {}\n", .{ c[0], c[1], c[2], got, c[3] });
            return error.TestUnexpectedResult;
        }
    }
}

test "F7a: an index inside a surrogate pair with u starts at the pair (bug D, V8)" {
    const a = testing.allocator;
    // pattern, flags (g is implied: a search; y makes it sticky), subject,
    // lastIndex in UTF-16 units, and V8's `indices[0]` (null: no match).
    // Values checked with Node 22. The spec starts matching at the pair
    // too (RegExpBuiltinExec); its reported index would be lastIndex, V8's
    // is the pair's, as here.
    const Case = struct { []const u8, []const u8, []const u8, usize, ?[2]usize };
    const cases = [_]Case{
        .{ ".", "u", "\u{1F600}x", 1, .{ 0, 2 } },
        .{ "\\ude00", "u", "\u{1F600}x", 1, null },
        .{ "(?:)", "u", "\u{1F600}x", 1, .{ 0, 0 } },
        .{ "x", "u", "\u{1F600}x", 1, .{ 2, 3 } },
        .{ ".", "uy", "\u{1F600}x", 1, .{ 0, 2 } },
        .{ "(.)", "u", "a\u{1F600}", 2, .{ 1, 3 } },
        .{ "\\ud83d", "u", "\u{1F600}", 1, null },
        .{ "[\\ude00]", "u", "\u{1F600}", 1, null },
        // Without u the index between the halves is a character boundary.
        .{ "\\ude00", "", "\u{1F600}x", 1, .{ 1, 2 } },
        .{ ".", "", "\u{1F600}x", 1, .{ 1, 2 } },
    };
    for (cases) |c| {
        const flags = c[1];
        var re = try zregex.Regex.compileWithOptions(a, c[0], .{
            .unicode = std.mem.indexOfScalar(u8, flags, 'u') != null,
            .sticky = std.mem.indexOfScalar(u8, flags, 'y') != null,
        });
        defer re.deinit();
        var scratch = zregex.Scratch.init(a);
        defer scratch.deinit();
        const slots = try a.alloc(?usize, re.slotCount());
        defer a.free(slots);
        var out: zregex.MatchSlots = .{ .slots = slots };
        const s16 = try zregex.internal.subject.utf16FromWtf8(a, c[2]);
        defer a.free(s16);
        const found16 = try re.execAt(.{ .utf16 = s16 }, c[3], &scratch, &out, .{});
        const got16: ?[2]usize = if (found16) .{ slots[0].?, slots[1].? } else null;
        // WTF-8: the same lastIndex as a byte position (`b+2` between the
        // halves), the same answer mapped back to UTF-16 units.
        const idx8 = try zregex.internal.subject.utf16ToWtf8Index(c[2], c[3]);
        const found8 = try re.execAt(.{ .wtf8 = c[2] }, idx8, &scratch, &out, .{});
        const got8: ?[2]usize = if (found8) .{ try zregex.internal.subject.wtf8ToUtf16Index(c[2], slots[0].?), try zregex.internal.subject.wtf8ToUtf16Index(c[2], slots[1].?) } else null;
        if (!std.meta.eql(got16, c[4]) or !std.meta.eql(got8, c[4])) {
            std.debug.print("/{s}/{s} lastIndex {d}: UTF-16 {any}, WTF-8 {any}, V8 {any}\n", .{ c[0], c[1], c[3], got16, got8, c[4] });
            return error.TestUnexpectedResult;
        }
    }
}

test "F7a: long loops through the loop-guard set agree with the VM (guard)" {
    // The backtracker mirrors its loop guards in a set past 64 of them
    // (F7a(3)). Loops with nullable bodies that iterate, backtrack and cut
    // across that threshold: the forced backtracker must give the VM's
    // slots (T0 patterns, where the VM is right by construction; with
    // `-Dforce-backtracker` both are the backtracker, and still agree).
    const a = testing.allocator;
    const patterns = [_][]const u8{ "(?:a|b|)*c", "(?:(a)|b|)*$", "(?:ab|a|)*?b$", "^(?:(a)|(ab)|)*", "(?:(ab)|b|)*x", "^(?:a|b|)*?a$" };
    var input: [300]u8 = undefined;
    for (&input, 0..) |*ch, i| ch.* = if (i % 7 == 3) 'b' else 'a';
    for (patterns) |p| {
        var vm = try zregex.Regex.compile(a, p);
        defer vm.deinit();
        var bt = try zregex.Regex.compileWithOptions(a, p, .{ .force_tier = .expert });
        defer bt.deinit();
        var scratch = zregex.Scratch.init(a);
        defer scratch.deinit();
        const n = vm.slotCount();
        const s1 = try a.alloc(?usize, n);
        defer a.free(s1);
        const s2 = try a.alloc(?usize, n);
        defer a.free(s2);
        var o1: zregex.MatchSlots = .{ .slots = s1 };
        var o2: zregex.MatchSlots = .{ .slots = s2 };
        for ([_]usize{ 40, 63, 64, 65, 66, 100, 200, 300 }) |len| {
            for ([_]u8{ 'c', 'x', 'a' }) |last| {
                var buf: [301]u8 = undefined;
                @memcpy(buf[0..len], input[0..len]);
                buf[len] = last;
                const subj: zregex.Subject = .{ .wtf8 = buf[0 .. len + 1] };
                const f1 = try vm.execAt(subj, 0, &scratch, &o1, .{});
                const f2 = try bt.execAt(subj, 0, &scratch, &o2, .{ .max_steps = 100_000_000 });
                if (f1 != f2 or (f1 and !std.mem.eql(?usize, s1, s2))) {
                    std.debug.print("/{s}/ len {d} last '{c}': VM {} {any}, backtracker {} {any}\n", .{ p, len, last, f1, s1, f2, s2 });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

/// Every slot of the forced backtracker (the explicit-stack one, no
/// lookbehind) against V8's `indices` (-1: undefined; null: no match).
fn expectBacktrackerSlots(pattern: []const u8, input: []const u8, v8: ?[]const i64) !void {
    const a = testing.allocator;
    var re = try zregex.Regex.compileWithOptions(a, pattern, .{ .force_tier = .expert });
    defer re.deinit();
    var scratch = zregex.Scratch.init(a);
    defer scratch.deinit();
    const slots = try a.alloc(?usize, re.slotCount());
    defer a.free(slots);
    var out: zregex.MatchSlots = .{ .slots = slots };
    const found = try re.execAt(.{ .wtf8 = input }, 0, &scratch, &out, .{});
    const ok = if (v8) |want| found and want.len == slots.len and for (want, slots) |w, g| {
        if (w != if (g) |x| @as(i64, @intCast(x)) else -1) break false;
    } else true else !found;
    if (!ok) {
        std.debug.print("/{s}/ on \"{s}\": backtracker {} {any}, V8 {any}\n", .{ pattern, input, found, slots, v8 });
        return error.TestUnexpectedResult;
    }
}

test "F7a: each iteration starts with its captures undefined (RepeatMatcher step 4, V8)" {
    // Values checked with Node 22.
    try expectBacktrackerSlots("(?:(a)|b)*", "ab", &.{ 0, 2, -1, -1 });
    try expectBacktrackerSlots("(?:(a)|b)+", "ab", &.{ 0, 2, -1, -1 });
    try expectBacktrackerSlots("(?:a|(b))*c", "bac", &.{ 0, 3, -1, -1 });
    try expectBacktrackerSlots("(?:a|(b)|)*c", "bac", &.{ 0, 3, -1, -1 });
    try expectBacktrackerSlots("^(?:a|(b)|)*?a$", "abaa", &.{ 0, 4, -1, -1 });
    try expectBacktrackerSlots("(?:(a)|b){2}", "ab", &.{ 0, 2, -1, -1 });
    try expectBacktrackerSlots("(?:(a)|b){1,3}", "ab", &.{ 0, 2, -1, -1 });
    // The last iteration's capture stays.
    try expectBacktrackerSlots("(?:(a)|b)*", "ba", &.{ 0, 2, 1, 2 });
    try expectBacktrackerSlots("(?:(a)|(b))*", "ab", &.{ 0, 2, -1, -1, 1, 2 });
}

test "F7a: an empty iteration above the minimum fails (RepeatMatcher step 2.b, V8)" {
    // Values checked with Node 22; the forced backtracker, every slot.
    try expectBacktrackerSlots("(?:(?=(abc)))?a", "abc", &.{ 0, 1, -1, -1 });
    try expectBacktrackerSlots("(a*)*", "b", &.{ 0, 0, -1, -1 });
    try expectBacktrackerSlots("(()|a)+", "a", &.{ 0, 1, 0, 1, -1, -1 });
    try expectBacktrackerSlots("(?:(?=(abc))){0,1}a", "abc", &.{ 0, 1, -1, -1 });
    try expectBacktrackerSlots("(?:(?=(abc)))??a", "abc", &.{ 0, 1, -1, -1 });
    try expectBacktrackerSlots("(a*)*?b", "b", &.{ 0, 1, -1, -1 });
    // The iterations up to the minimum may be empty.
    try expectBacktrackerSlots("(a*){1,}", "b", &.{ 0, 0, 0, 0 });
    try expectBacktrackerSlots("(a*)+?b", "b", &.{ 0, 1, 0, 0 });
    try expectBacktrackerSlots("(a*)+", "b", &.{ 0, 0, 0, 0 });
    try expectBacktrackerSlots("(a*){1,3}", "b", &.{ 0, 0, 0, 0 });
    try expectBacktrackerSlots("(?:(a)|b|)*c", "bac", &.{ 0, 3, 1, 2 });
    try expectBacktrackerSlots("(?:(a)|)*x", "ax", &.{ 0, 2, 0, 1 });
    try expectBacktrackerSlots("(?:a|())*x", "ax", &.{ 0, 2, -1, -1 });
    try expectBacktrackerSlots("(?:a|())+x", "ax", &.{ 0, 2, -1, -1 });
    try expectBacktrackerSlots("(?:()|a){2,}x", "ax", &.{ 0, 2, -1, -1 });
}

test "F7a: a pattern with a lookbehind gets empty-iteration marks too (B′)" {
    // Since B′ it runs on the explicit-stack backtracker, like any other.
    const a = testing.allocator;
    var re = try zregex.Regex.compileWithOptions(a, "(?<=x)(a*)*", .{ .force_tier = .expert });
    defer re.deinit();
    try testing.expect(re.compiled.mark_count > 0);
    var plain = try zregex.Regex.compileWithOptions(a, "(a*)*", .{ .force_tier = .expert });
    defer plain.deinit();
    try testing.expect(plain.compiled.mark_count > 0);
}

test "F7b: a lookahead under iu is delegated to T0's VM and answers the same (LookLinear)" {
    // Before F7b(3) LookLinear skipped `i` in code-point mode. Values
    // checked with Node 22 (V8): Kelvin sign and long s fold with k and s.
    const a = testing.allocator;
    const Case = struct { []const u8, []const u8, ?[2]usize };
    const cases = [_]Case{
        .{ "(?=k)\\w", "\u{212A}", .{ 0, 3 } },
        .{ "(?=s\\b)\\w+", "\u{17F}", .{ 0, 2 } },
        .{ "(?![a-z])\\w", "\u{212A}", null },
        .{ "x(?=\\p{Lu})", "xa", .{ 0, 1 } },
    };
    for (cases) |c| {
        for ([_]bool{ true, false }) |linear| {
            var re = try zregex.Regex.compileWithOptions(a, c[0], .{ .case_insensitive = true, .unicode = true, .force_tier = .expert, .t2_look_linear = linear });
            defer re.deinit();
            try testing.expectEqual(linear, re.compiled.linear.len > 0);
            var scratch = zregex.Scratch.init(a);
            defer scratch.deinit();
            var buf: [2]?usize = undefined;
            var out: zregex.MatchSlots = .{ .slots = &buf };
            const found = try re.execAt(.{ .wtf8 = c[1] }, 0, &scratch, &out, .{});
            const got: ?[2]usize = if (found) .{ buf[0].?, buf[1].? } else null;
            if (!std.meta.eql(got, c[2])) {
                std.debug.print("/{s}/iu linear={} on \"{s}\": {any}, V8 {any}\n", .{ c[0], linear, c[1], got, c[2] });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "F5b: backreferences under i canonicalize (V8)" {
    const Case = struct { []const u8, []const u8, []const u8, bool };
    const cases = [_]Case{
        .{ "(\u{E9})\\1", "i", "\u{E9}\u{C9}", true },
        .{ "(k)\\1", "iu", "k\u{212A}", true },
        .{ "^(\u{DF})\\1$", "i", "\u{DF}\u{DF}", true },
        .{ "^(\u{DF})\\1$", "i", "\u{DF}SS", false },
        .{ "^(\u{FB01})\\1$", "i", "\u{FB01}\u{FB01}", true },
        .{ "^(\u{FB01})\\1$", "i", "\u{FB01}FI", false },
        // Without `u`, the Kelvin sign doesn't fold; σ/ς/Σ is one class;
        // ᾀ's full uppercase is two characters, so it only matches itself.
        .{ "(k)\\1", "i", "k\u{212A}", false },
        .{ "(\u{3C3})\\1", "i", "\u{3C3}\u{3C2}", true },
        .{ "(\u{1F80})\\1", "i", "\u{1F80}\u{1F88}", false },
        .{ "(\u{1F80})\\1", "iu", "\u{1F80}\u{1F88}", true },
        // An astral character canonicalizes whole under `u` only.
        .{ "(\u{10400})\\1", "iu", "\u{10400}\u{10428}", true },
        .{ "(\u{10400})\\1", "i", "\u{10400}\u{10428}", false },
        // Without `i`, no folding.
        .{ "(\u{E9})\\1", "", "\u{E9}\u{C9}", false },
    };
    for (cases) |c| {
        const got = try v8Test(c[0], c[1], c[2]);
        if (got != c[3]) {
            std.debug.print("/{s}/{s} on \"{s}\": got {}, V8 {}\n", .{ c[0], c[1], c[2], got, c[3] });
            return error.TestUnexpectedResult;
        }
    }
}

test "F5b: \\b and \\B count the extended WordCharacters under u + i (V8)" {
    const Case = struct { []const u8, []const u8, []const u8, bool };
    const cases = [_]Case{
        .{ "a\\b", "iu", "a\u{17F}", false },
        .{ "a\\b", "iu", "a\u{212A}", false },
        .{ "^\u{17F}\\B", "iu", "\u{17F}a", true },
        .{ "\u{17F}\\b", "iu", "\u{17F}!", true },
        .{ "\u{17F}\\b", "iu", "\u{17F}a", false },
        // Anchored at the `s`/`k`: the next character (ſ, K) is a word
        // character. (Unanchored, V8 matches `s`/`k` on that second
        // character, which needs the literals folded: F5b's Part 2.)
        .{ "^s\\b", "iu", "s\u{17F}", false },
        .{ "^k\\b", "iu", "k\u{212A}", false },
        // Without `i`, or without `u`, no extension.
        .{ "a\\b", "u", "a\u{17F}", true },
        .{ "a\\b", "i", "a\u{17F}", true },
        .{ "^s\\b", "u", "s\u{17F}", true },
        .{ "^s\\b", "i", "s\u{17F}", true },
    };
    for (cases) |c| {
        const got = try v8Test(c[0], c[1], c[2]);
        if (got != c[3]) {
            std.debug.print("/{s}/{s} on \"{s}\": got {}, V8 {}\n", .{ c[0], c[1], c[2], got, c[3] });
            return error.TestUnexpectedResult;
        }
    }
}

/// `pattern` (flags `i`, `u`) on `input` from index 0: the match's [start,
/// end] in UTF-16 units, or null.
fn spanOf(pattern: []const u8, input: []const u8, unicode: bool) !?[2]usize {
    const a = testing.allocator;
    var re = try zregex.Regex.compileWithOptions(a, pattern, .{ .case_insensitive = true, .unicode = unicode });
    defer re.deinit();
    var scratch = zregex.Scratch.init(a);
    defer scratch.deinit();
    const slots = try a.alloc(?usize, re.slotCount());
    defer a.free(slots);
    var out: zregex.MatchSlots = .{ .slots = slots };
    const s16 = try zregex.internal.subject.utf16FromWtf8(a, input);
    defer a.free(s16);
    if (!try re.execAt(.{ .utf16 = s16 }, 0, &scratch, &out, .{})) return null;
    return .{ slots[0].?, slots[1].? };
}

// Backreferences never run on T0 (tier0.check rejects them), so there is
// no T0/T2 cross for them. Until B′ a pattern with a lookbehind ran on the
// recursive matcher and one without on the explicit-stack backtracker (the
// two shared checkBackRef); since B′ both run on the latter, and the same
// backreference still gives the same span with and without a lookbehind
// (and V8's).
test "F5b: backreferences under i agree with and without a lookbehind" {
    try testing.expectEqual(@as(?[2]usize, .{ 1, 3 }), try spanOf("(?<=x)(\u{E9})\\1", "x\u{E9}\u{C9}", false));
    try testing.expectEqual(@as(?[2]usize, .{ 1, 3 }), try spanOf("(\u{E9})\\1", "x\u{E9}\u{C9}", false));
    try testing.expectEqual(@as(?[2]usize, .{ 1, 3 }), try spanOf("(?<=x)(k)\\1", "xk\u{212A}", true));
    try testing.expectEqual(@as(?[2]usize, .{ 1, 3 }), try spanOf("(k)\\1", "xk\u{212A}", true));
}

// F5b(2): literals, ranges, classes, \w/\W and properties fold at compile
// time under `i`; each case with and without `u`, V8's answers (F5b's
// pre-check table), on whatever executor the dispatcher picks.
test "F5b: literals, classes and properties fold under i (V8)" {
    const Case = struct { pattern: []const u8, subject: []const u8, i: bool, iu: bool };
    const cases = [_]Case{
        .{ .pattern = "k", .subject = "\u{212A}", .i = false, .iu = true },
        .{ .pattern = "\u{212A}", .subject = "k", .i = false, .iu = true },
        .{ .pattern = "s", .subject = "\u{17F}", .i = false, .iu = true },
        .{ .pattern = "\u{DF}", .subject = "\u{1E9E}", .i = false, .iu = true },
        .{ .pattern = "\u{1E9E}", .subject = "\u{DF}", .i = false, .iu = true },
        .{ .pattern = "\u{DF}", .subject = "ss", .i = false, .iu = false },
        .{ .pattern = "\u{FB00}", .subject = "ff", .i = false, .iu = false },
        .{ .pattern = "\u{FB01}", .subject = "FI", .i = false, .iu = false },
        .{ .pattern = "\u{FB05}", .subject = "\u{FB06}", .i = false, .iu = true },
        .{ .pattern = "\u{3C3}", .subject = "\u{3C2}", .i = true, .iu = true },
        .{ .pattern = "\u{3C2}", .subject = "\u{3A3}", .i = true, .iu = true },
        .{ .pattern = "\u{390}", .subject = "\u{1FD3}", .i = false, .iu = true },
        .{ .pattern = "\u{1F80}", .subject = "\u{1F88}", .i = false, .iu = true },
        .{ .pattern = "\u{E9}", .subject = "\u{C9}", .i = true, .iu = true },
        .{ .pattern = "\u{345}", .subject = "\u{1FBE}", .i = true, .iu = true },
        .{ .pattern = "\u{130}", .subject = "i", .i = false, .iu = false },
        .{ .pattern = "\u{131}", .subject = "I", .i = false, .iu = false },
        .{ .pattern = "\\u{10400}", .subject = "\u{10428}", .i = false, .iu = true },
        .{ .pattern = "\\w", .subject = "\u{17F}", .i = false, .iu = true },
        .{ .pattern = "\\w", .subject = "\u{212A}", .i = false, .iu = true },
        .{ .pattern = "\\W", .subject = "\u{17F}", .i = true, .iu = false },
        .{ .pattern = "\\W", .subject = "\u{212A}", .i = true, .iu = false },
        .{ .pattern = "[\\W]", .subject = "\u{17F}", .i = true, .iu = false },
        .{ .pattern = "[\\W]", .subject = "s", .i = false, .iu = false },
        .{ .pattern = "[^\\w]", .subject = "\u{17F}", .i = true, .iu = false },
        .{ .pattern = "\\W", .subject = "S", .i = false, .iu = false },
        .{ .pattern = "[a-z]", .subject = "\u{212A}", .i = false, .iu = true },
        .{ .pattern = "[\u{C0}-\u{D6}]", .subject = "\u{E0}", .i = true, .iu = true },
        .{ .pattern = "[\u{C0}-\u{D6}]", .subject = "\u{212B}", .i = false, .iu = true },
        .{ .pattern = "[^k]", .subject = "\u{212A}", .i = true, .iu = false },
        // `\b` on the second character, which `s`/`k` now match.
        .{ .pattern = "s\\b", .subject = "s\u{17F}", .i = true, .iu = true },
        .{ .pattern = "k\\b", .subject = "k\u{212A}", .i = true, .iu = true },
    };
    for (cases) |c| {
        for ([_]struct { []const u8, bool }{ .{ "i", c.i }, .{ "iu", c.iu } }) |mode| {
            const got = try v8Test(c.pattern, mode[0], c.subject);
            if (got != mode[1]) {
                std.debug.print("/{s}/{s} on \"{s}\": got {}, V8 {}\n", .{ c.pattern, mode[0], c.subject, got, mode[1] });
                return error.TestUnexpectedResult;
            }
        }
    }
    // Properties (only with `u`: without it `\p` is the letter p).
    const props = [_]struct { []const u8, []const u8, bool }{
        .{ "\\p{Lu}", "a", true },
        .{ "\\P{Lu}", "A", true },
        .{ "[\\p{Lu}]", "a", true },
        .{ "[^\\p{Lu}]", "a", false },
        .{ "\\p{Script=Greek}", "\u{3C3}", true },
        .{ "\\p{ASCII}", "\u{212A}", true },
        .{ "\\p{Nd}", "a", false },
    };
    for (props) |c| {
        const got = try v8Test(c[0], "iu", c[1]);
        if (got != c[2]) {
            std.debug.print("/{s}/iu on \"{s}\": got {}, V8 {}\n", .{ c[0], c[1], got, c[2] });
            return error.TestUnexpectedResult;
        }
    }
}

test "F7b(6): the VM's set cache doesn't mix the letters of an i literal" {
    // Under `i` each ASCII letter is a two-member set allocated and freed
    // in turn: the allocator hands the next letter the same address, so
    // the cache of `char_set` sets (keyed by that address) must not see
    // them. `smp_allocator` reuses freed memory as a release build does;
    // the testing allocator never does and would hide it. Values from V8.
    const a = std.heap.smp_allocator;
    const cases = [_]struct { []const u8, []const u8, ?[2]usize }{
        .{ "(?:ab|cd)+|ef", "ab", .{ 0, 2 } },
        .{ "(?:ab|cd)+|ef", "aAb", .{ 1, 3 } },
        .{ "ab", "AB", .{ 0, 2 } },
        .{ "ab", "aa", null },
        .{ "xy+", "XYYy", .{ 0, 4 } },
        .{ "[a-c]+b", "CAB", .{ 0, 3 } },
    };
    for (cases) |c| {
        // The VM, also in the `-Dforce-backtracker` run.
        var re = try zregex.Regex.compileWithOptions(a, c[0], .{ .case_insensitive = true, .force_tier = .regular });
        defer re.deinit();
        var scratch = zregex.Scratch.init(a);
        defer scratch.deinit();
        var buf: [2]?usize = undefined;
        var out: zregex.MatchSlots = .{ .slots = buf[0..re.slotCount()] };
        const found = try re.execAt(.{ .wtf8 = c[1] }, 0, &scratch, &out, .{});
        if (c[2]) |want| {
            try testing.expect(found);
            try testing.expectEqual(want[0], out.slots[0].?);
            try testing.expectEqual(want[1], out.slots[1].?);
        } else try testing.expect(!found);
    }
}

test "v: class set syntax the spec forbids, and the reserved-punctuator escapes" {
    const v: zregex.CompileOptions = .{ .v = true };
    const u: zregex.CompileOptions = .{ .unicode = true };
    // test262's breaking-change-from-u-to-v 01-28 but 03 and 09 (already
    // errors), and the lone hyphens of the corpora: a SyntaxError under `v`
    // (ClassSetSyntaxCharacter, ClassSetReservedDoublePunctuator), valid
    // with `u` and without flags.
    const rejected = [_][]const u8{
        "[(]",  "[)]",  "[{]",  "[}]",  "[/]",   "[-]",   "[|]",  "[!!]", "[##]",   "[$$]",
        "[%%]", "[**]", "[++]", "[,,]", "[..]",  "[::]",  "[;;]", "[<<]", "[==]",   "[>>]",
        "[??]", "[@@]", "[``]", "[~~]", "[^^^]", "[_^^]", "[-a]", "[a-]", "[\\d-]", "[a-z-]",
    };
    // Inside a nested operand too (not valid with `u`: the `]` after `[[(]`).
    try testing.expectError(error.InvalidClassSetOperand, zregex.Regex.compileWithOptions(testing.allocator, "[[(]--[a]]", v));
    for (rejected) |p| {
        try testing.expectError(error.InvalidClassSetOperand, zregex.Regex.compileWithOptions(testing.allocator, p, v));
        for ([_]zregex.CompileOptions{ .{}, u }) |o| {
            var re = try zregex.Regex.compileWithOptions(testing.allocator, p, o);
            re.deinit();
        }
    }
    // A ClassSetReservedPunctuator escaped is the character under `v`; with
    // `u` it stays InvalidEscape, without flags an identity escape.
    const punct = "&!#%,:;<=>@`~";
    for (punct) |c| {
        const p = [_]u8{ '[', '\\', c, ']' };
        var re = try zregex.Regex.compileWithOptions(testing.allocator, &p, v);
        defer re.deinit();
        const s = [_]u8{c};
        try testing.expect(try re.matchFull(&s));
        try testing.expect(!try re.matchFull("x"));
        try testing.expectError(error.InvalidEscape, zregex.Regex.compileWithOptions(testing.allocator, &p, u));
        var plain = try zregex.Regex.compileWithOptions(testing.allocator, &p, .{});
        plain.deinit();
    }
    // Still valid under `v`.
    for ([_][]const u8{ "[a-z]", "[[a]&&[b]]", "[!]", "[a!b]", "[^^]", "[&]", "[a&b]", "[\\(]", "[\\-]", "[a^b]", "[;]", "[\\{\\}]" }) |p| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, p, v);
        re.deinit();
    }
}

test "F5c 2a/2b: \\q{...} strings and Emoji_Keycap_Sequence under v" {
    const v: zregex.CompileOptions = .{ .v = true };
    const iv: zregex.CompileOptions = .{ .v = true, .case_insensitive = true };
    // Each row: the first match as V8 (Node 22) gives it, null for none. A
    // class with strings tries them longest first, then its single code
    // points, then the empty string (ECMA-262's CompileAtom).
    const cases = [_]struct { []const u8, zregex.CompileOptions, []const u8, ?[]const u8 }{
        .{ "[\\q{ab}]", v, "xabx", "ab" },
        .{ "[\\q{ab|abc}]", v, "abc", "abc" },
        .{ "[\\q{abc|ab}]", v, "abd", "ab" },
        .{ "[\\q{ab|a}]b", v, "ab", "ab" },
        .{ "[\\q{}]", v, "x", "" },
        .{ "^[\\q{}]$", v, "", "" },
        .{ "[\\q{}a]", v, "ba", "" },
        .{ "[\\q{}a]", v, "a", "a" },
        .{ "[\\q{ab|}]", v, "ab", "ab" },
        .{ "[\\q{ab|}--\\q{}]", v, "x", null },
        .{ "[\\q{AB}--\\q{ab}]", iv, "ab", null },
        .{ "[\\q{AB}&&\\q{ab}]", iv, "aB", "aB" },
        .{ "[\\q{abc}]+", v, "abcabcab", "abcabc" },
        .{ "[\\q{a|abc|ab}x]", v, "abcx", "abc" },
        .{ "[\\q{AB}]", iv, "xab", "ab" },
        .{ "[\\q{ab|Abc}]", iv, "ABC", "ABC" },
        .{ "[[\\q{abc|ab}]--\\q{abc}]", v, "abc", "ab" },
        .{ "[\\q{abc}&&a]", v, "abc", null },
        .{ "[\\q{abc|x}&&\\q{abc}]", v, "xabc", "abc" },
        .{ "[\\q{a|ab}--\\q{ab}]+", v, "aab", "aa" },
        .{ "[\\q{ab|}&&\\q{|cd}]", v, "ab", "" },
        .{ "[^\\q{a}]", v, "ab", "b" },
        .{ "[^[\\q{ab}&&a]]", v, "ab", "a" },
        .{ "[\\q{a\\|b}]", v, "a|b", "a|b" },
        .{ "[\\q{\u{1f600}a|\u{1f600}}]", v, "\u{1f600}\u{1f600}a", "\u{1f600}" },
        .{ "[\\q{abc|abd|ab|a}]", v, "abd", "abd" },
        .{ "[\\q{ab}[cd]]", v, "xcab", "c" },
        .{ "(?<=[\\q{ab}])c", v, "abc", "c" },
        .{ "x[\\q{}]*y", v, "xy", "xy" },
        .{ "^(?:[\\q{ab}]|c)+$", v, "abcab", "abcab" },
        .{ "\\p{Emoji_Keycap_Sequence}", v, "a1\u{fe0f}\u{20e3}", "1\u{fe0f}\u{20e3}" },
        .{ "[\\d--\\p{Emoji_Keycap_Sequence}]", v, "1\u{fe0f}\u{20e3}", "1" },
        .{ "[\\p{Emoji_Keycap_Sequence}--\\q{1\\uFE0F\\u20E3}]", v, "1\u{fe0f}\u{20e3}2\u{fe0f}\u{20e3}", "2\u{fe0f}\u{20e3}" },
        .{ "[\\p{Emoji_Keycap_Sequence}\\d]+", v, "71\u{fe0f}\u{20e3}x", "71\u{fe0f}\u{20e3}" },
        .{ "\\p{Emoji_Keycap_Sequence}", iv, "#\u{fe0f}\u{20e3}", "#\u{fe0f}\u{20e3}" },
        // The Kelvin sign under `iv`: `\q{K}` is the character K, so it
        // matches U+212A like `[K]` (ECMA-262). V8 (Node 22) matches it with
        // `[K]` but not with `[\q{K}]` (docs/LIMITATIONS.md).
        .{ "[\\q{K}]", iv, "\u{212a}", "\u{212a}" },
        .{ "[K]", iv, "\u{212a}", "\u{212a}" },
    };
    for (cases) |c| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, c[0], c[1]);
        defer re.deinit();
        const m = try re.find(c[2]);
        defer if (m) |mm| mm.deinit();
        const got: ?[]const u8 = if (m) |mm| mm.group(c[2]) else null;
        if (c[3] == null and got == null) continue;
        if (c[3] == null or got == null or !std.mem.eql(u8, c[3].?, got.?)) {
            std.debug.print("/{s}/ on \"{s}\": expected {?s}, got {?s}\n", .{ c[0], c[2], c[3], got });
            return error.TestUnexpectedResult;
        }
    }
    // The 12 strings of Emoji_Keycap_Sequence (Unicode 17.0), each whole.
    {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, "^\\p{Emoji_Keycap_Sequence}$", v);
        defer re.deinit();
        for ("#*0123456789") |c| {
            var s: [7]u8 = undefined;
            s[0] = c;
            @memcpy(s[1..], "\u{fe0f}\u{20e3}");
            try testing.expect(try re.matchFull(&s));
            try testing.expect(!try re.matchFull(&[_]u8{c}));
        }
        try testing.expect(!try re.matchFull("a\u{fe0f}\u{20e3}"));
    }
    // SyntaxErrors (V8 too). MayContainStrings: a negated class whose
    // contents may contain strings, `InvalidClassSetOperand`.
    const Bad = struct { []const u8, zregex.CompileOptions, anyerror };
    for ([_]Bad{
        .{ "[^\\q{ab}]", v, error.InvalidClassSetOperand },
        .{ "[^\\q{}]", v, error.InvalidClassSetOperand },
        .{ "[^\\q{ab}--\\q{ab}]", v, error.InvalidClassSetOperand },
        .{ "[^[[\\q{ab}]]]", v, error.InvalidClassSetOperand },
        .{ "[^\\p{Emoji_Keycap_Sequence}]", v, error.InvalidClassSetOperand },
        .{ "[^[\\p{Emoji_Keycap_Sequence}&&\\q{ab}]]", v, error.InvalidClassSetOperand },
        .{ "[\\q{(}]", v, error.InvalidClassSetOperand },
        .{ "[\\q{a-b}]", v, error.InvalidClassSetOperand },
        .{ "[\\q{\\d}]", v, error.InvalidClassSetOperand },
        .{ "[\\q{a!!}]", v, error.InvalidClassSetOperand },
        .{ "[\\q{\\q{a}}]", v, error.InvalidClassSetOperand },
        .{ "[\\q{a}-b]", v, error.InvalidClassSetOperand },
        .{ "[\\q{a|b", v, error.UnmatchedBracket },
        .{ "\\q{ab}", v, error.InvalidEscape },
        .{ "[\\q{ab}]", .{ .unicode = true }, error.InvalidEscape },
        .{ "\\P{Emoji_Keycap_Sequence}", v, error.UnknownUnicodeProperty },
        .{ "\\p{Emoji_Keycap_Sequence}", .{ .unicode = true }, error.UnknownUnicodeProperty },
    }) |c| {
        try testing.expectError(c[2], zregex.Regex.compileWithOptions(testing.allocator, c[0], c[1]));
    }
    // Valid (V8 too): a `\q{...}` of single characters, an intersection
    // with an operand that can't hold strings, `\q` without `v`.
    for ([_]struct { []const u8, zregex.CompileOptions }{
        .{ "[^\\q{a}]", v },
        .{ "[^\\q{a|b}]", v },
        .{ "[^[\\q{ab}&&a]]", v },
        .{ "[^[a--\\q{ab}]]", v },
        .{ "[^[\\p{Emoji_Keycap_Sequence}&&\\q{a}]]", v },
        .{ "[\\q{ab}]", .{} },
    }) |c| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, c[0], c[1]);
        re.deinit();
    }
    // A long `\q{a|aa|aaa|...}` nests one trie level per string; past
    // `max_trie_depth` the rest is listed flat, longest first.
    {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try buf.appendSlice(testing.allocator, "^[\\q{");
        for (1..301) |n| {
            if (n > 1) try buf.append(testing.allocator, '|');
            try buf.appendNTimes(testing.allocator, 'a', n);
        }
        try buf.appendSlice(testing.allocator, "}]$");
        var re = try zregex.Regex.compileWithOptions(testing.allocator, buf.items, v);
        defer re.deinit();
        try testing.expect(try re.matchFull(&@as([300]u8, @splat('a'))));
        try testing.expect(try re.matchFull(&@as([150]u8, @splat('a'))));
        try testing.expect(!try re.matchFull(&@as([301]u8, @splat('a'))));
    }
}

test "F5c 2c-a: the properties of strings under v" {
    const v: zregex.CompileOptions = .{ .v = true };
    const iv: zregex.CompileOptions = .{ .v = true, .case_insensitive = true };
    // Each row: the first match as V8 (Node 22) gives it, null for none.
    const cases = [_]struct { []const u8, zregex.CompileOptions, []const u8, ?[]const u8 }{
        .{ "^\\p{Basic_Emoji}$", v, "\u{231a}", "\u{231a}" },
        .{ "^\\p{Basic_Emoji}$", v, "\u{1f170}\u{fe0f}", "\u{1f170}\u{fe0f}" },
        .{ "^\\p{Basic_Emoji}$", v, "a", null },
        .{ "^\\p{RGI_Emoji_Modifier_Sequence}$", v, "\u{1f44d}\u{1f3fd}", "\u{1f44d}\u{1f3fd}" },
        .{ "^\\p{RGI_Emoji_Modifier_Sequence}$", v, "\u{1f44d}", null },
        .{ "^\\p{RGI_Emoji_Flag_Sequence}$", v, "\u{1f1ea}\u{1f1f8}", "\u{1f1ea}\u{1f1f8}" },
        .{ "^\\p{RGI_Emoji_Flag_Sequence}$", v, "\u{1f1ea}", null },
        .{ "^\\p{RGI_Emoji_Tag_Sequence}$", v, "\u{1f3f4}\u{e0067}\u{e0062}\u{e0073}\u{e0063}\u{e0074}\u{e007f}", "\u{1f3f4}\u{e0067}\u{e0062}\u{e0073}\u{e0063}\u{e0074}\u{e007f}" },
        .{ "^\\p{RGI_Emoji_ZWJ_Sequence}$", v, "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}", "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}" },
        .{ "^\\p{RGI_Emoji_ZWJ_Sequence}$", v, "\u{1f468}", null },
        .{ "^\\p{RGI_Emoji}+$", v, "\u{231a}\u{1f1ea}\u{1f1f8}1\u{fe0f}\u{20e3}\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}", "\u{231a}\u{1f1ea}\u{1f1f8}1\u{fe0f}\u{20e3}\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}" },
        .{ "\\p{RGI_Emoji}", v, "x\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}y", "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}" },
        .{ "[\\p{RGI_Emoji}--\\p{RGI_Emoji_Flag_Sequence}]", v, "\u{1f1ea}\u{1f1f8}", null },
        .{ "[\\p{RGI_Emoji}&&\\p{RGI_Emoji_Flag_Sequence}]", v, "a\u{1f1ea}\u{1f1f8}", "\u{1f1ea}\u{1f1f8}" },
        .{ "[\\p{RGI_Emoji}--\\q{\u{1f1ea}\u{1f1f8}}]", v, "\u{1f1ea}\u{1f1f8}", null },
        // `iv`: the strings fold with the simple case folding (U+24C2 and
        // U+24DC, the circled M).
        .{ "^\\p{RGI_Emoji}$", iv, "\u{24dc}\u{fe0f}", "\u{24dc}\u{fe0f}" },
        .{ "^\\p{RGI_Emoji}$", iv, "\u{24c2}\u{fe0f}", "\u{24c2}\u{fe0f}" },
        .{ "^\\p{RGI_Emoji}$", v, "\u{24dc}\u{fe0f}", null },
        .{ "^\\p{Basic_Emoji}$", iv, "\u{24dc}\u{fe0f}", "\u{24dc}\u{fe0f}" },
        .{ "^\\p{RGI_Emoji_Tag_Sequence}$", iv, "\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}", "\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}" },
        .{ "^[\\p{RGI_Emoji}--\\q{\u{24c2}\u{fe0f}}]$", iv, "\u{24dc}\u{fe0f}", null },
        .{ "^\\p{RGI_Emoji}$", iv, "\u{1f170}\u{fe0f}", "\u{1f170}\u{fe0f}" },
    };
    for (cases) |c| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, c[0], c[1]);
        defer re.deinit();
        const m = try re.find(c[2]);
        defer if (m) |mm| mm.deinit();
        const got: ?[]const u8 = if (m) |mm| mm.group(c[2]) else null;
        if (c[3] == null and got == null) continue;
        if (c[3] == null or got == null or !std.mem.eql(u8, c[3].?, got.?)) {
            std.debug.print("/{s}/ on \"{s}\": expected {?s}, got {?s}\n", .{ c[0], c[2], c[3], got });
            return error.TestUnexpectedResult;
        }
    }
    // MayContainStrings: every property of strings may, so a negated class
    // with one is a SyntaxError; `\P{...}` and `u` are SyntaxErrors too.
    const names = [_][]const u8{ "Emoji_Keycap_Sequence", "Basic_Emoji", "RGI_Emoji_Modifier_Sequence", "RGI_Emoji_Flag_Sequence", "RGI_Emoji_Tag_Sequence", "RGI_Emoji_ZWJ_Sequence", "RGI_Emoji" };
    var buf: [64]u8 = undefined;
    for (names) |name| {
        try testing.expectError(error.InvalidClassSetOperand, zregex.Regex.compileWithOptions(testing.allocator, try std.fmt.bufPrint(&buf, "[^\\p{{{s}}}]", .{name}), v));
        try testing.expectError(error.UnknownUnicodeProperty, zregex.Regex.compileWithOptions(testing.allocator, try std.fmt.bufPrint(&buf, "\\P{{{s}}}", .{name}), v));
        try testing.expectError(error.UnknownUnicodeProperty, zregex.Regex.compileWithOptions(testing.allocator, try std.fmt.bufPrint(&buf, "\\p{{{s}}}", .{name}), .{ .unicode = true }));
    }
}

test "E0: previously UnsupportedFeature forms all compile and match" {
    const iv: zregex.CompileOptions = .{ .v = true, .case_insensitive = true };
    for ([_][]const u8{ "\\p{Lu}", "\\P{Lu}", "[^a-z]", "[[a-z]--[q]]" }) |p| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, p, iv);
        re.deinit();
    }
}

test "E0: v applies u's early errors; invalid class set syntax stays a SyntaxError" {
    // Every row: V8 12.4 throws a SyntaxError.
    const v: zregex.CompileOptions = .{ .v = true };
    const cases = [_]struct { []const u8, zregex.CompileOptions, anyerror }{
        .{ "\\q", v, error.InvalidEscape },
        .{ "[\\q]", v, error.InvalidEscape },
        .{ "\\q{a}", v, error.InvalidEscape },
        .{ "\\z", v, error.InvalidEscape },
        .{ "[a--]", v, error.InvalidClassSetOperand },
        .{ "[--a]", v, error.InvalidClassSetOperand },
        .{ "[--\\d]", v, error.InvalidClassSetOperand },
        // A lexer error right after a nested class frees it (the testing
        // allocator catches a leak): found by the fuzz stress in E0.
        .{ "[[a]\\z]", v, error.InvalidEscape },
        .{ "[[a]--[b]\\z]", v, error.InvalidEscape },
        .{ "[[a]--[b]&&[c]]", v, error.MixedClassSetOperators },
        .{ "\\P{RGI_Emoji}", v, error.UnknownUnicodeProperty },
        .{ "\\p{RGI_Emoji}", .{ .unicode = true }, error.UnknownUnicodeProperty },
        .{ "(?x:a)", .{}, error.UnexpectedToken },
        .{ "(?ii:a)", .{}, error.UnexpectedToken },
        .{ "(?-:a)", .{}, error.UnexpectedToken },
    };
    for (cases) |c| {
        try testing.expectError(c[2], zregex.Regex.compileWithOptions(testing.allocator, c[0], c[1]));
    }
    // What `v` does implement still compiles, and without `v` `\q` is the
    // letter q (Annex B).
    for ([_][]const u8{ "[\\p{L}--\\p{Lu}]", "[[a-z]&&[^aeiou]]", "[\\p{L}--[a]]" }) |p| {
        var re = try zregex.Regex.compileWithOptions(testing.allocator, p, v);
        re.deinit();
    }
    var q = try zregex.Regex.compile(testing.allocator, "^\\q$");
    defer q.deinit();
    try testing.expect(try q.test_("q"));
}

fn fullMatch(pattern: []const u8, options: zregex.CompileOptions, subject: []const u8) !bool {
    var re = try zregex.Regex.compileWithOptions(testing.allocator, pattern, options);
    defer re.deinit();
    return re.test_(subject);
}

test "E0: \\k<name> with duplicate names refers to the group that participated" {
    // `\k<x>` used to resolve to the first `x` only, so after the second `x`
    // captured it referred to an undefined group and matched empty. Values
    // from V8 (Node 24).
    const p = "^(?:(?<x>a)|(?<x>b))\\k<x>$";
    try testing.expect(try fullMatch(p, .{}, "aa"));
    try testing.expect(try fullMatch(p, .{}, "bb"));
    try testing.expect(!try fullMatch(p, .{}, "ab"));
    try testing.expect(try fullMatch(p, .{ .case_insensitive = true }, "bB"));
}

test "E0: \\1 is group 1 only; \\k<x> is every group named x" {
    // The same pattern with the numbered and the named reference. Values
    // from V8 (Node 24).
    try testing.expect(!try fullMatch("^(?:(?<x>a)|(?<x>b))\\1$", .{}, "bb"));
    try testing.expect(try fullMatch("^(?:(?<x>a)|(?<x>b))\\1$", .{}, "b"));
    try testing.expect(try fullMatch("^(?:(?<x>a)|(?<x>b))\\k<x>$", .{}, "bb"));
}

test "E0: $<name> in replace with duplicate names" {
    // Values from V8 (Node 24). The anchored pattern doesn't match "bb", so
    // nothing is replaced; over "b" the second `x` is the one that captured.
    var re = try zregex.Regex.compile(testing.allocator, "^(?:(?<x>a)|(?<x>b))$");
    defer re.deinit();
    const none = try re.replace(testing.allocator, "bb", "[$<x>]");
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("bb", none);
    const one = try re.replace(testing.allocator, "b", "[$<x>]");
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("[b]", one);
}

test "E0: test262 named-groups/duplicate-names-exec.js and -match.js" {
    // The assertions of both files (lines 14-35; the canonical harness,
    // Node 22, skips them). Each row: pattern, subject, then match, group 1
    // and group 2 (null: no match, or the group didn't participate).
    const Row = struct { []const u8, []const u8, ?[]const u8, ?[]const u8, ?[]const u8 };
    const rows = [_]Row{
        .{ "(?:(?<x>a)|(?<x>b))\\k<x>", "aa", "aa", "a", null },
        .{ "(?:(?<x>a)|(?<x>b))\\k<x>", "bb", "bb", null, "b" },
        .{ "(?:(?:(?<x>a)|(?<x>b))\\k<x>){2}", "aabb", "aabb", null, "b" },
        .{ "(?:(?:(?<x>a)|(?<x>b))\\k<x>){2}", "abab", null, null, null },
        .{ "(?:(?<x>a)|(?<x>b))\\k<x>", "abab", null, null, null },
        .{ "(?:(?<x>a)|(?<x>b))\\k<x>", "cdef", null, null, null },
        .{ "^(?:(?<a>x)|(?<a>y)|z)\\k<a>$", "xx", "xx", "x", null },
        .{ "^(?:(?<a>x)|(?<a>y)|z)\\k<a>$", "z", "z", null, null },
        .{ "^(?:(?<a>x)|(?<a>y)|z)\\k<a>$", "zz", null, null, null },
        .{ "(?<a>x)|(?:zy\\k<a>)", "zy", "zy", null, null },
        .{ "^(?:(?<a>x)|(?<a>y)|z){2}\\k<a>$", "xz", "xz", null, null },
        .{ "^(?:(?<a>x)|(?<a>y)|z){2}\\k<a>$", "yz", "yz", null, null },
        .{ "^(?:(?<a>x)|(?<a>y)|z){2}\\k<a>$", "xzx", null, null, null },
        .{ "^(?:(?<a>x)|(?<a>y)|z){2}\\k<a>$", "yzy", null, null, null },
    };
    for (rows) |r| {
        var re = try zregex.Regex.compile(testing.allocator, r[0]);
        defer re.deinit();
        const m = try re.find(r[1]);
        if (r[2]) |want| {
            const got = m orelse return error.TestUnexpectedResult;
            defer got.deinit();
            try testing.expectEqualStrings(want, got.group(r[1]));
            const want_caps = [2]?[]const u8{ r[3], r[4] };
            for (want_caps, 1..) |want_cap, g| {
                const cap = got.getCapture(g, r[1]);
                if (want_cap) |w| try testing.expectEqualStrings(w, cap.?) else try testing.expect(cap == null);
            }
        } else {
            if (m) |got| got.deinit();
            try testing.expect(m == null);
        }
    }
}
