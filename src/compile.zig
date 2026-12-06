//! Main compiler API
//!
//! This module provides the high-level compiler interface,
//! orchestrating the lexer, parser and code generator.

const std = @import("std");
const Allocator = std.mem.Allocator;

const generator_mod = @import("tier2").generator;
const bytecode_writer = @import("tier2").writer;
const format_mod = @import("tier2").format;
const charset_mod = @import("ir").charset;
const lower_mod = @import("frontend").lower;
const program_mod = @import("tier2").program;
const t2_prefilter = @import("tier2").prefilter;
const jit_t2 = @import("tier2").jit;
const tier0 = @import("tier0");
const classify = @import("analysis/classify.zig");
const Tier = classify.Tier;
const build_options = @import("build_options");

const CodeGenerator = generator_mod.CodeGenerator;
const BytecodeWriter = bytecode_writer.BytecodeWriter;
pub const NamedGroup = format_mod.NamedGroup;
pub const CharSet = charset_mod.CharSet;

/// Compilation result: the backtracker's program (`tier2/program.zig`).
pub const CompileResult = program_mod.CompileResult;
const freeCharSets = program_mod.freeCharSets;
const LinearSite = program_mod.LinearSite;
const hir = @import("ir").hir;

/// Compiler options
pub const CompileOptions = struct {
    /// Case insensitive matching
    case_insensitive: bool = false,

    /// Multiline mode (^ and $ match line boundaries)
    multiline: bool = false,

    /// Dot matches newline
    dot_all: bool = false,

    /// Sticky mode (JS `y` flag): `find`/`findAll` only match starting
    /// exactly at the current position, never scanning ahead. Doesn't
    /// affect bytecode generation — read by `Regex.find`/`findAll`.
    sticky: bool = false,

    /// Unicode mode (JS `u` flag): a character is a code point (a surrogate
    /// pair is one), and the syntax is ECMA-262's strict one, without Annex B:
    /// an unknown escape (`\q`), a malformed `\x`, `\u`, `\c`, `\k` or `\p`, a
    /// `\N` past the last group, a lone `]` or `{`, a quantified lookahead
    /// and a class escape as a range endpoint are SyntaxErrors (since F1a/F1b).
    /// Read by the lexer (`Lexer.unicode_mode`, set by `lower.Frontend`).
    /// What `u` doesn't implement: `docs/LIMITATIONS.md`.
    unicode: bool = false,

    /// Unicode Sets mode (JS `v` flag): `u`'s strict syntax (since E0) plus
    /// class set operations, one per class: `[A--B]` (difference) or `[A&&B]`
    /// (intersection), each operand one character, shorthand, `\p{...}` or
    /// nested class. Mixing `--` and `&&`, or a list or range as an operand,
    /// is a SyntaxError (F7c-4b); a chain of one operator, a bare right
    /// operand, a union with a nested class, `\q{...}` and properties of
    /// strings are `error.UnsupportedFeature`. Read by the lexer
    /// (`Lexer.v_mode`), where `--`, `&&` and `[` inside a class become their
    /// own tokens. Together with `unicode` it is `error.IncompatibleFlags`, a
    /// SyntaxError in ECMA-262. The full list: `docs/LIMITATIONS.md`.
    v: bool = false,

    /// Opt-in extension, not ECMA-262 (D8, F1b): read `*+`, `++` and `?+` as
    /// possessive quantifiers (match greedily, never give back). Off by
    /// default, where `a*+` is a SyntaxError as in JS. Before F1b this was
    /// always on.
    possessive: bool = false,

    // Diagnostic fields: tests and bench only, outside the stable API (F7c-3):
    // `force_tier`, `tier_diagnostic`, `t0_prefilters`, `t2_look_linear`
    // may change or go away in any release.

    /// Diagnostic, tests and bench only (plan §4.2): which executor runs the
    /// pattern. Null: the dispatcher decides (T0's VM when the pattern is
    /// eligible, the backtracker otherwise). `.regular`: T0's VM, or
    /// `error.TierUnavailable` when the pattern can't run on it. `.expert`:
    /// the backtracker. `.unicode`: T0's VM for a T0 pattern or a T1 one
    /// the VM takes (F5a: `u` and `\p` without Unicode case folding),
    /// `error.TierUnavailable` otherwise.
    force_tier: ?Tier = null,

    /// Diagnostic, tests and bench only: where `compile` writes why it
    /// failed with `error.TierUnavailable` (`zregex.internal.TierUnavailable`).
    tier_diagnostic: ?*TierUnavailable = null,

    /// Diagnostic, tests and bench only: T0's prefilters and fast paths
    /// (`tier0/prefilter.zig`). Off, the VM runs plain, to measure it and to
    /// compare the two.
    t0_prefilters: bool = true,

    /// Diagnostic, tests and bench only: LookLinear (F6a), the backtracker
    /// handing lookaheads without captures to T0's VM. Off, it evaluates
    /// them itself, to measure it and to compare the two.
    t2_look_linear: bool = true,

    /// Diagnostic, tests and bench only: T2 start-position prefilters (B5).
    /// Off, the backtracker tries every position, to compare the two.
    t2_prefilters: bool = true,

    /// Diagnostic, tests and bench only: native x86-64 JIT for the T2
    /// backtracker (J1). Off, runs on the bytecode interpreter (differential
    /// testing and benchmarking).
    t2_jit: bool = true,
};

/// Why `force_tier` can't be honored.
pub const TierUnavailable = union(enum) {
    /// `analyze()` gives the pattern no tier (a known deviation; also a
    /// parse error, which fails compilation before this).
    not_classifiable: classify.Unclassifiable,
    /// The pattern needs this tier (T1 or T2), above T0.
    tier_too_high: Tier,
    /// T0, but not what the VM takes (F4b: a raw pattern byte, or a
    /// tagged program over the slot bound).
    not_eligible: tier0.Ineligible,
    /// What this tier needs isn't built yet: T1's counted repeats above the
    /// unroll budget stay on the backtracker (Unicode case folding runs on
    /// the VM since F5b, `v` since F5c 2c-b).
    not_built: Tier,
};

/// Both programs of a pattern (F4a): the backtracker's, always, and T0's
/// when the dispatcher routes the pattern to the VM: F4a's program when the
/// pattern has no groups and no iterated nullable body, the tagged one
/// (F4b, `nslots > 2` or phase products) otherwise.
pub const Compiled = struct {
    bt: CompileResult,
    t0: ?tier0.Program,
};

/// Compile a regex pattern to bytecode
pub fn compile(allocator: Allocator, pattern: []const u8, options: CompileOptions) !CompileResult {
    // Phases 1-3: lex, parse and lower to the HIR (F2c), through the front
    // end `analyze()` shares (F2d). The HIR holds no pointer into the AST;
    // both, and the parser, die when this function returns.
    const fe = try frontend(allocator, pattern, options);
    defer fe.deinit();
    return generate(allocator, fe, options, true);
}

/// Both programs, from one front end (F4a): the dispatcher classifies the
/// HIR with `analyzeFrontend` (the same answer `analyze()` gives) and,
/// when the pattern is T0 and the VM takes it, compiles T0's `Program` too:
/// F4a's when `tier0.check` accepts the HIR, the tagged one when only
/// `checkTagged` does (F4b). `force_tier` overrides the choice (see there).
pub fn compileTiers(allocator: Allocator, pattern: []const u8, options: CompileOptions) !Compiled {
    const fe = try frontend(allocator, pattern, options);
    defer fe.deinit();
    const program = try route(fe, options);
    // LookLinear, BtMeta and T2 prefilters only when the backtracker runs the pattern.
    const bt = try generate(allocator, fe, options, program == .backtracker);
    errdefer bt.deinit();
    // `route` ran the check `compileAccepted` asserts. The VM uses the
    // prefilters in code-unit mode only (`tier0.exec`), so a `u`/`v` pattern
    // (code-point mode, F5a) doesn't pay for their analysis.
    // A `u`/`v` pattern gets the DFA in code-point mode (A phase 3).
    const code_point = options.unicode or options.v;
    const t0_options: tier0.compile_mod.Options = .{ .prefilters = options.t0_prefilters and !code_point, .code_point = code_point, .dfa = options.t0_prefilters };
    const t0: ?tier0.Program = switch (program) {
        .backtracker => null,
        .plain => try tier0.compileAccepted(allocator, fe.root, t0_options),
        .tagged => try tier0.compileAccepted(allocator, fe.root, blk: {
            var o = t0_options;
            o.tagged = true;
            break :blk o;
        }),
    };
    return .{ .bt = bt, .t0 = t0 };
}

/// Where the dispatcher runs a pattern.
const Route = enum { backtracker, plain, tagged };

fn frontend(allocator: Allocator, pattern: []const u8, options: CompileOptions) !*lower_mod.Frontend {
    // ECMA-262: `u` and `v` together are a SyntaxError (the same check as
    // `analysis.Flags.parse`).
    if (options.unicode and options.v) return error.IncompatibleFlags;
    const fe = try lower_mod.Frontend.init(allocator, pattern, .{
        .unicode = options.unicode,
        .v = options.v,
        .possessive = options.possessive,
    }, .{
        .ignore_case = options.case_insensitive,
        .multiline = options.multiline,
        .dot_all = options.dot_all,
    });
    // B′ and F6b(1)-(3): the backtracker runs a lookbehind of fixed length
    // without captures, and outside `u`/`v` any other without a lookaround
    // inside; any other is a valid
    // pattern this engine can't run yet (not a SyntaxError: the parser's
    // errors came first).
    if (!hir.lookbehindsSupported(fe.root, options.unicode or options.v)) {
        fe.deinit();
        return error.UnsupportedFeature;
    }
    return fe;
}

/// Where the pattern runs, or `error.TierUnavailable` when `force_tier`
/// asks for what it can't have.
fn route(fe: *const lower_mod.Frontend, options: CompileOptions) error{TierUnavailable}!Route {
    // The build's `force_backtracker` (the second integration test run,
    // F4a(5)) makes `.expert` the default; an explicit `force_tier` wins.
    const force = options.force_tier orelse if (build_options.force_backtracker) Tier.expert else null;
    if (force == .expert) return .backtracker;
    const analysis = classify.analyzeFrontend(fe, .{
        .i = options.case_insensitive,
        .m = options.multiline,
        .s = options.dot_all,
        .u = options.unicode,
        .v = options.v,
        .y = options.sticky,
    });
    const why: TierUnavailable = if (analysis.min_tier) |tier| blk: {
        switch (tier) {
            .regular => {},
            // F5a: T1 without folding runs on T0's VM, in code-point mode;
            // `.regular` still asks for T0 itself.
            .unicode => if (force == .regular) break :blk .{ .tier_too_high = tier } else if (!vmTakesUnicode(analysis)) break :blk .{ .not_built = tier },
            .expert => break :blk .{ .tier_too_high = tier },
        }
        // F4a's program when it takes the pattern (no groups, no iterated
        // nullable body): the same as the tagged one then, and cheaper.
        if (tier0.check(fe.root) == null) return .plain;
        const r = tier0.compile_mod.checkTagged(fe.root) orelse return .tagged;
        break :blk .{ .not_eligible = r };
    } else .{ .not_classifiable = analysis.unclassifiable.? };
    if (force == .regular or force == .unicode) return unavailable(options, why);
    return .backtracker;
}

/// Whether T0's VM takes a T1 pattern (F5a): its T1 features are only `u`
/// mode, `\p{...}` and, since F5b, Unicode case folding (the lowering
/// folds every set; `\b` and backreferences fold at run time), which are
/// HIR sets the VM already matches. Since F5c 2c-b `v` too: the lowering
/// leaves set operations as sets and `\q{...}` and the properties of
/// strings as alternations of sequences, which the VM matches like any
/// other. Large counted repeats stay on the backtracker.
fn vmTakesUnicode(analysis: classify.Analysis) bool {
    var it = analysis.reasons().iterator();
    while (it.next()) |f| switch (f) {
        // F5b: `i`'s Unicode folding is in the HIR's sets, which the VM
        // matches as they are.
        .unicode_mode, .property_escape, .ignore_case_unicode, .unicode_sets_mode, .class_set_operation => {},
        else => return false,
    };
    return true;
}

fn unavailable(options: CompileOptions, reason: TierUnavailable) error{TierUnavailable} {
    if (options.tier_diagnostic) |d| d.* = reason;
    return error.TierUnavailable;
}

/// Phases 4-5 over the HIR: the backtracker's bytecode.
fn generate(allocator: Allocator, fe: *const lower_mod.Frontend, options: CompileOptions, is_backtracker: bool) !CompileResult {
    const parser = &fe.parser;

    // Phase 4: Code generation, from the HIR only
    var writer = BytecodeWriter.init(allocator);
    defer writer.deinit();

    var generator = CodeGenerator.init(allocator, &writer);
    defer generator.deinit();
    // RepeatMatcher step 2.b (F7a(4)): every pattern runs on the
    // explicit-stack backtracker since B′ (F6b step 1).
    generator.empty_check = true;
    try generator.generate(fe.root);

    // The bytecode is the writer's own (`takeBytecode`); the no-op
    // `Optimizer` of phase 5 is gone (F7b stopped running it, F7c-2 removed
    // it).
    const bytecode = try writer.takeBytecode();
    errdefer allocator.free(bytecode);

    // Copy named-group names out of the parser's pattern-borrowed slices so
    // they outlive this function (the pattern itself may not outlive the
    // returned CompileResult).
    var named_groups: std.ArrayListUnmanaged(NamedGroup) = .empty;
    errdefer {
        for (named_groups.items) |ng| allocator.free(ng.name);
        named_groups.deinit(allocator);
    }
    for (parser.group_names.items) |entry| {
        const name_copy = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name_copy);
        try named_groups.append(allocator, .{ .name = name_copy, .index = entry.index });
    }

    const charsets = try generator.takeCharSets();
    errdefer freeCharSets(allocator, charsets);

    var linear: std.ArrayListUnmanaged(LinearSite) = .empty;
    errdefer linear.deinit(allocator);
    var programs: std.ArrayListUnmanaged(tier0.Program) = .empty;
    errdefer {
        for (programs.items) |p| p.deinit(allocator);
        programs.deinit(allocator);
    }
    if (is_backtracker and options.t2_look_linear) {
        try linearSites(allocator, generator.look_sites.items, options, &linear, &programs);
    }
    const linear_owned = try linear.toOwnedSlice(allocator);
    errdefer allocator.free(linear_owned);
    const programs_owned = try programs.toOwnedSlice(allocator);
    errdefer {
        for (programs_owned) |p| p.deinit(allocator);
        allocator.free(programs_owned);
    }
    const bt_meta = if (is_backtracker) try program_mod.buildMeta(allocator, bytecode) else program_mod.BtMeta{};
    errdefer bt_meta.deinit(allocator);
    const code_point = options.unicode or options.v;
    const word_fold = options.case_insensitive and code_point;
    const pf = if (is_backtracker and options.t2_prefilters)
        t2_prefilter.analyze(fe.root, code_point, word_fold)
    else
        t2_prefilter.T2Prefilter.none;

    const mode: @import("subject").Mode = if (code_point) .code_point else .code_unit;
    const compiled_jit = if (is_backtracker and options.t2_jit and bt_meta.present)
        try compileJit(allocator, bytecode, bt_meta, linear_owned, @as(usize, parser.group_counter) + 1, generator.marks, mode, word_fold, &pf)
    else
        null;
    errdefer if (compiled_jit) |j| j.destroy(allocator);

    return CompileResult{
        .bytecode = bytecode,
        .named_groups = try named_groups.toOwnedSlice(allocator),
        .group_count = parser.group_counter,
        .charsets = charsets,
        .mode = mode,
        .mark_count = generator.marks,
        .word_fold = word_fold,
        .linear = linear_owned,
        .linear_programs = programs_owned,
        .bt_meta = bt_meta,
        .prefilter = pf,
        .jit = compiled_jit,
        .allocator = allocator,
    };
}

/// Out-of-line JIT compile wrapper so `generate()` keeps a minimal Debug stack
/// frame during recursive `CodeGenerator.generate` (`D14` 64 KiB thread stack).
noinline fn compileJit(
    allocator: Allocator,
    bytecode: []const u8,
    bt_meta: program_mod.BtMeta,
    linear: []const LinearSite,
    capture_slots: usize,
    mark_slots: usize,
    mode: @import("subject").Mode,
    word_fold: bool,
    prefilter: *const t2_prefilter.T2Prefilter,
) Allocator.Error!?*const jit_t2.CompiledJit {
    const input: jit_t2.CompileInput = .{
        .bytecode = bytecode,
        .bt_meta = bt_meta,
        .linear = linear,
        .capture_slots = capture_slots,
        .mark_slots = mark_slots,
        .mode = mode,
        .word_fold = word_fold,
        .prefilter = prefilter,
    };
    return jit_t2.compile(allocator, &input);
}

/// LookLinear (F6a, docs/REGEX_TIERS_PLAN.md §4.4 D-B): the lookaheads
/// whose body T0's VM answers, and their programs. A body qualifies when
/// `tier0.check` takes it with the flags in effect there (no captures,
/// backreferences, lookarounds or iterated nullable bodies), outside `v`
/// (F5c); `i` in code-point mode too since F7b (the lowering folds its sets,
/// F5b). Sites that are
/// copies of one HIR node with the same flags share a program. The
/// generator's sites are in bytecode order, so `linear` is sorted by pc.
fn linearSites(allocator: Allocator, sites: []const CodeGenerator.LookSite, options: CompileOptions, linear: *std.ArrayListUnmanaged(LinearSite), programs: *std.ArrayListUnmanaged(tier0.Program)) !void {
    if (options.v) return;
    const Key = struct { body: *const hir.Node, flags: hir.Flags };
    var keys: std.ArrayListUnmanaged(Key) = .empty;
    defer keys.deinit(allocator);
    for (sites) |site| {
        const key: Key = .{ .body = site.body, .flags = site.flags };
        const index = for (keys.items, 0..) |k, i| {
            if (k.body == key.body and std.meta.eql(k.flags, key.flags)) break i;
        } else blk: {
            const scope: hir.Node = .{ .modifier_scope = .{ .flags = site.flags, .body = site.body } };
            if (tier0.check(&scope) != null) continue;
            const prog = try tier0.compileAccepted(allocator, &scope, .{ .prefilters = false });
            programs.append(allocator, prog) catch |err| {
                prog.deinit(allocator);
                return err;
            };
            try keys.append(allocator, key);
            break :blk keys.items.len - 1;
        };
        try linear.append(allocator, .{ .pc = site.pc, .end = site.end, .program = @intCast(index) });
    }
}

/// Compile with default options
pub fn compileSimple(allocator: Allocator, pattern: []const u8) !CompileResult {
    return compile(allocator, pattern, .{});
}

// =============================================================================
// Tests
// =============================================================================

test "compile: simple character" {
    const result = try compileSimple(std.testing.allocator, "a");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: sequence" {
    const result = try compileSimple(std.testing.allocator, "abc");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: alternation" {
    const result = try compileSimple(std.testing.allocator, "a|b");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: quantifiers" {
    {
        const result = try compileSimple(std.testing.allocator, "a*");
        defer result.deinit();
        try std.testing.expect(result.bytecode.len > 0);
    }

    {
        const result = try compileSimple(std.testing.allocator, "a+");
        defer result.deinit();
        try std.testing.expect(result.bytecode.len > 0);
    }

    {
        const result = try compileSimple(std.testing.allocator, "a?");
        defer result.deinit();
        try std.testing.expect(result.bytecode.len > 0);
    }

    {
        const result = try compileSimple(std.testing.allocator, "a{2,5}");
        defer result.deinit();
        try std.testing.expect(result.bytecode.len > 0);
    }
}

test "compile: groups" {
    const result = try compileSimple(std.testing.allocator, "(abc)");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: character classes" {
    const result = try compileSimple(std.testing.allocator, "[abc]");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: anchors" {
    const result = try compileSimple(std.testing.allocator, "^hello$");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: complex pattern" {
    const result = try compileSimple(std.testing.allocator, "(a|b)+c*");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: empty pattern" {
    const result = try compileSimple(std.testing.allocator, "");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: dot" {
    const result = try compileSimple(std.testing.allocator, ".");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: escaped characters" {
    const result = try compileSimple(std.testing.allocator, "\\n\\t");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}

test "compile: word boundaries" {
    const result = try compileSimple(std.testing.allocator, "\\bword\\b");
    defer result.deinit();

    try std.testing.expect(result.bytecode.len > 0);
}
