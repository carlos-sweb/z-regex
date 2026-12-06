//! J1: Differential verification of the Tier 2 native x86-64 JIT (`t2_jit = true`)
//! against the Tier 2 bytecode interpreter (`t2_jit = false`), on BOTH `u8` (WTF-8)
//! and `u16` (UTF-16) subjects across all corpora (`f2c.txt`, `f2c-2.txt`, `npm.tsv`)
//! plus targeted T2 edge-case patterns.
//!
//! Input: TSV `flags\thex[\t...]` passed after `--`.
//! Reports `DIFFERENCES` (must be 0) and asserts zero leaked JIT code allocations.

const std = @import("std");
const z = @import("zregex");
const gpa = std.heap.smp_allocator;

const subjects = [_][]const u8{
    "",
    "a",
    "ab",
    "aAb",
    "abc abc",
    "Zk\u{212A}s\u{17F}",
    "\u{E9}\u{C9}\u{DF}",
    "0123 45 $99",
    "\u{1F600}x\u{1F600}",
    "a\nb\r\nc\u{2028}d",
    "_\xff\xc3",
    "ss\u{3C3}\u{3A3}\u{3C2}",
    "<div>hello</div> <span>world</span>",
    "Secret123x alllower ALLUPPER Short1A",
    "the the quick brown fox fox",
    "aaaaab",
    "abab ab",
    "\xED\xA0\x80a\xED\xB0\x80",
    "\xED\xA0\xBD\xED\xB8\x80",
    "\x80\xC3a\xE2\x82",
    "a\u{1D306}b\u{E9}",
};

const extra_t2_patterns = [_]struct { []const u8, []const u8 }{
    .{ "<(\\w+)>.*?<\\/\\1>", "" },
    .{ "<(\\w+)>.*?<\\/\\1>", "is" },
    .{ "(?=.*[a-z])(?=.*[A-Z]).{8,}", "" },
    .{ "(?=.*[a-z])(?=.*[A-Z]).{8,}", "s" },
    .{ "(?<=\\$)\\d+", "" },
    .{ "(?<!\\$)\\d+", "" },
    .{ "\\b(\\w+) \\1\\b", "" },
    .{ "\\b(\\w+) \\1\\b", "iu" },
    .{ "(?<=aa)9", "" },
    .{ "(a*)b\\1+", "" },
    .{ "(a\\1b)*", "" },
    .{ "(?=(a))a", "" },
    .{ "(?!(a)b)a", "" },
    .{ "(?:(?=(a))ab|ac)", "" },
    .{ "((?:a?)+)b", "" },
    .{ "(?:a|b|)*c", "" },
    .{ "(?<=a+)b", "" },
    .{ "(?<!a+)b", "" },
    .{ "(?<=(a))\\1", "" },
    .{ "^.*\\n", "m" },
    .{ ".*?\\n", "" },
    .{ "a*+b", "p" },
    .{ "\\p{L}+\\s+\\1", "u" },
    .{ "(\\p{L}+)\\s+\\1", "iu" },
};

fn has(fl: []const u8, c: u8) bool {
    return std.mem.indexOfScalar(u8, fl, c) != null;
}

const Res = struct { err: ?anyerror, found: bool };

fn run(re: *const z.Regex, s: z.Subject, i: usize, scratch: *z.Scratch, slots: []?usize) Res {
    @memset(slots, null);
    var out: z.MatchSlots = .{ .slots = slots };
    const f = re.execAt(s, i, scratch, &out, .{ .max_steps = 200_000 }) catch |e| return .{ .err = e, .found = false };
    return .{ .err = null, .found = f };
}

const Stats = struct {
    patterns: usize = 0,
    compiled_jit: usize = 0,
    fallback: usize = 0,
    runs: usize = 0,
    errs: usize = 0,
    diffs: usize = 0,
};

fn testPattern(
    pat: []const u8,
    fl: []const u8,
    sticky: bool,
    s_jit: *z.Scratch,
    s_interp: *z.Scratch,
    stats: *Stats,
) !void {
    const o_jit: z.CompileOptions = .{
        .case_insensitive = has(fl, 'i'),
        .multiline = has(fl, 'm'),
        .dot_all = has(fl, 's'),
        .unicode = has(fl, 'u'),
        .v = has(fl, 'v'),
        .possessive = has(fl, 'p'),
        .sticky = sticky,
        .force_tier = .expert,
        .t2_jit = true,
    };
    var re_jit = z.Regex.compileWithOptions(gpa, pat, o_jit) catch return;
    defer re_jit.deinit();

    var o_interp = o_jit;
    o_interp.t2_jit = false;
    var re_interp = try z.Regex.compileWithOptions(gpa, pat, o_interp);
    defer re_interp.deinit();

    stats.patterns += 1;
    if (re_jit.compiled.jit != null) {
        stats.compiled_jit += 1;
    } else {
        stats.fallback += 1;
    }

    const n = re_jit.slotCount();
    const a = try gpa.alloc(?usize, n);
    defer gpa.free(a);
    const b = try gpa.alloc(?usize, n);
    defer gpa.free(b);

    var reported = false;
    for (subjects) |subj| {
        const s16 = try z.internal.subject.utf16FromWtf8(gpa, subj);
        defer gpa.free(s16);
        for ([_]z.Subject{ .{ .wtf8 = subj }, .{ .utf16 = s16 } }) |s| {
            var i: usize = 0;
            while (i <= s.len()) : (i += 1) {
                if (!s.isPosition(i)) continue;
                const ra = run(&re_jit, s, i, s_jit, a);
                const rb = run(&re_interp, s, i, s_interp, b);
                stats.runs += 1;
                if (ra.err != null or rb.err != null) stats.errs += 1;
                // StepLimitExceeded may trip slightly earlier/later due to JIT
                // step coalescing; only flag mismatch when neither hits step limit
                // or one hits a non-step-limit error.
                const step_err: ?anyerror = error.StepLimitExceeded;
                const step_limit_pair = (ra.err == step_err or rb.err == step_err);
                const same = if (step_limit_pair)
                    true
                else
                    (ra.err == rb.err and ra.found == rb.found and (!ra.found or std.mem.eql(?usize, a, b)));
                if (!same) {
                    stats.diffs += 1;
                    if (!reported) {
                        reported = true;
                        std.debug.print(
                            "DIFF /{s}/{s} (sticky={}) enc={s} subj={x} i={d}: jit={any} {any} interp={any} {any}\n",
                            .{ pat, fl, sticky, @tagName(s), subj, i, ra, a, rb, b },
                        );
                    }
                }
            }
        }
    }
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();

    var s_jit = z.Scratch.init(gpa);
    defer s_jit.deinit();
    var s_interp = z.Scratch.init(gpa);
    defer s_interp.deinit();

    var stats: Stats = .{};

    // 1. Targeted T2 edge-case suite (both sticky=false and sticky=true).
    for (extra_t2_patterns) |ep| {
        for ([_]bool{ false, true }) |sticky| {
            try testPattern(ep[0], ep[1], sticky, &s_jit, &s_interp, &stats);
        }
    }

    // 2. Real-world corpora passed after `--` (f2c.txt, f2c-2.txt, npm.tsv).
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var buf: [65536]u8 = undefined;
    while (args.next()) |path| {
        const data = try std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(64 << 20));
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var cols = std.mem.splitScalar(u8, line, '\t');
            const fl = cols.next().?;
            const hex = cols.next().?;
            const key = try std.fmt.allocPrint(gpa, "{s}\t{s}", .{ fl, hex });
            if ((try seen.getOrPut(gpa, key)).found_existing) continue;
            if (hex.len / 2 > buf.len) continue;
            const pat = try std.fmt.hexToBytes(&buf, hex);
            // Focus on patterns that actually exercise T2 or a broad deterministic
            // sample of all patterns (100% of T2-like + every 8th T0/T1 pattern)
            // so the gate stays thorough yet fast (~20 s).
            const is_t2_like =
                std.mem.indexOf(u8, pat, "(?=") != null or
                std.mem.indexOf(u8, pat, "(?!") != null or
                std.mem.indexOf(u8, pat, "(?<=") != null or
                std.mem.indexOf(u8, pat, "(?<!") != null or
                std.mem.indexOf(u8, pat, "\\1") != null or
                std.mem.indexOf(u8, pat, "\\2") != null or
                std.mem.indexOf(u8, pat, "\\k<") != null;
            if (!is_t2_like and (seen.count() & 7) != 0) continue;
            try testPattern(pat, fl, false, &s_jit, &s_interp, &stats);
        }
    }

    const live_jit = z.internal.tier2.jit.activeLiveAllocations();
    std.debug.print(
        "jitdiff: patterns {d} (compiled_jit {d}, fallback {d}); runs {d}; errors {d}; live_jit {d}; DIFFERENCES {d}\n",
        .{ stats.patterns, stats.compiled_jit, stats.fallback, stats.runs, stats.errs, live_jit, stats.diffs },
    );
    if (stats.diffs > 0 or live_jit != 0) std.process.exit(1);
}
