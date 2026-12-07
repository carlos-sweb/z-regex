# z-regex

An ECMA-262 regular expression engine in Zig, independent of the JavaScript engine that uses it.

[Benchmark results](https://carlos-sweb.github.io/z-regex/) against V8, the regex crate, and PCRE2.

[![Zig 0.17+](https://img.shields.io/badge/zig-0.17%2B-orange)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![test262](https://img.shields.io/badge/test262-3383%2F3387%20run%2C%20451%20skipped-blue)](#compatibility)
[![T0](https://img.shields.io/badge/T0-complete-green)](docs/REGEX_TIERS_PLAN.md)

## What it is

- A regex engine that follows ECMA-262's syntax and semantics, Annex B included, with the
  gaps listed under [Limitations](#limitations).
- It does **not** implement the `RegExp` object. It gives a host the primitives to build one:
  `Regex.execAt` (one search from an index, into caller-owned `MatchSlots`),
  `Regex.advanceIndex` (the `lastIndex` step for empty matches), a reusable `Scratch`, and
  subjects in WTF-8 or UTF-16 (`Subject`). `lastIndex`, flags objects, `exec` arrays and
  `Symbol.replace` stay in the host.
- Engine-agnostic: no dependency on a JS engine's values, objects or garbage collector.
- A convenience facade for plain Zig use: `find`, `findAll`, `test_`, `replace`,
  `replaceAll`, and `Regex.iterator` (every match without allocating).
- A C ABI (`src/c_api.zig`, declared in `include/zregex.h`, `zig build shared`): 40
  `zregex_*` symbols, stable for C and FFI consumers such as the test262 harness
  ([docs/API.md](docs/API.md)). `zig build` installs `zig-out/include/zregex.h` alongside
  the shared library, and `zig build test-c-header` verifies the header against all 40
  exported symbols.

## Status

- **T0 (regular patterns): complete.** Linear in the input: fast paths (literal, class run,
  Shift-And), a forward and a reverse DFA built at compile time within a cap (since 0.8.0),
  and a Pike VM without captures and a tagged VM with captures for the rest and for groups.
- **T1 (Unicode: `u`/`v`, `\p{…}`, full case folding): in development (F5).** Since F5a, `u`
  and `\p{…}` run on T0 in code-point mode (the DFA too since 0.8.0); since F5b, so does
  case folding under `i` (with and without `u`); since F5c 2c-b, `v`.
- **T2 (backreferences, lookaround): on the explicit-stack backtracker with a native JIT
  (`x86_64`, `aarch64`, `riscv64`, opt-out `-Djit=false`)**, bounded by a step budget.
  Lookbehind: fixed length without captures (F6b step 1), and outside `u`/`v` any other
  without a lookaround inside, captures and backreferences included (F6b(1)-(3)); the rest
  is `error.UnsupportedFeature`.
- **test262: 3383 of the 3387 engine entries that run (99.9%); 451 are skipped**, most of
  them RegExp modifiers and host-only cases: see Compatibility.
- **Divergences from V8** in the differential: 0 different results; 1 pattern hits the step
  limit (T2).

## What runs where

| Feature | Tier | Status |
|---|---|---|
| Literals, quantifiers, classes, anchors | T0 | OK |
| Capturing groups (numbered and named) | T0 | OK |
| `.` and the `s` flag | T0 | OK |
| `^` `$` `\b` `\B` | T0 | OK |
| Alternation, prefilters, fast paths | T0 | OK |
| `u`, `\p{…}` | T1 | OK (T0's linear VM, F5a) |
| Unicode case folding under `i` (with and without `u`) | T1 | OK (T0's linear VM, F5b) |
| `v`, `\q{…}`, properties of strings | T1 | OK (T0's VMs and DFA, F5c); `v` with `i`: see LIMITATIONS |
| Case folding under `v` (`iv`) | T1 | Literals and classes as `iu` (F7c-0); properties, negated foldable classes and set operations on open operands: `error.UnsupportedFeature` |
| Backreferences | T2 | OK (backtracker) |
| Lookahead | T2 | OK (backtracker) |
| Lookbehind: fixed length without captures (any mode), or variable length, captures and backreferences inside (no `u`/`v`) | T2 | OK (backtracker; backward atoms since v0.6.0, F6b) |
| Lookbehind with a lookaround inside a backward body, or matched backward under `u`/`v` | T2 | `error.UnsupportedFeature` (lookaround inside: 1.x) |

"OK" means it works and passes the tests. It does **not** mean optimized. Which executor runs a
pattern is decided at compile time from the pattern (`zregex.internal.analyze`); the results are the
same whichever runs it.

## Quick start

With Zig 0.17. Add the dependency (this writes the hash into `build.zig.zon`):

```sh
zig fetch --save https://github.com/carlos-sweb/z-regex/archive/refs/tags/v0.9.5.tar.gz
```

In `build.zig`:

```zig
const zregex = b.dependency("zregex", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zregex", zregex.module("zregex"));
```

The facade: find a match and its groups.

```zig
const std = @import("std");
const zregex = @import("zregex");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const re = try zregex.Regex.compile(allocator, "(\\d{3})-(\\d{4})");
    defer re.deinit();

    const text = "Call 555-1234 or 555-9876";
    if (try re.find(text)) |match| {
        defer match.deinit();
        std.debug.print("match: {s}\n", .{match.group(text)}); // 555-1234
        std.debug.print("group 1: {s}\n", .{match.getCapture(1, text).?}); // 555
    }
}
```

What a host (a JS engine's `RegExp`) uses: `execAt` into caller-owned slots, a reused
`Scratch`, `advanceIndex` for empty matches, and WTF-8 or UTF-16 subjects.

```zig
const std = @import("std");
const zregex = @import("zregex");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const re = try zregex.Regex.compile(allocator, "(\\d{3})-(\\d{4})");
    defer re.deinit();

    // One Scratch per thread, reused across calls: 0 allocations once warm.
    var scratch = zregex.Scratch.init(allocator);
    defer scratch.deinit();

    // slots[2g], slots[2g + 1]: start and end of group g (group 0 = match).
    var buf: [6]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = buf[0..re.slotCount()] };

    // Every match, as a host's `lastIndex` loop would do it.
    const subject: zregex.Subject = .{ .wtf8 = "Call 555-1234 or 555-9876" };
    var index: usize = 0;
    while (try re.execAt(subject, index, &scratch, &out, .{})) {
        const start = buf[0].?;
        const end = buf[1].?;
        std.debug.print("[{d}, {d}) group 2 at [{d}, {d})\n", .{ start, end, buf[4].?, buf[5].? });
        index = if (end == start) re.advanceIndex(subject, end) else end;
    }

    // The same regex on a UTF-16 subject (a JS string's code units):
    // indices are UTF-16 code units.
    const units = std.unicode.utf8ToUtf16LeStringLiteral("tel 555-1234");
    if (try re.execAt(.{ .utf16 = units }, 0, &scratch, &out, .{})) {
        std.debug.print("utf16: [{d}, {d})\n", .{ buf[0].?, buf[1].? });
    }
}
```

Every match without allocating, as `findAll` finds them: `Regex.iterator` runs the same
`execAt` loop over your `Scratch` and `MatchSlots`.

```zig
const std = @import("std");
const zregex = @import("zregex");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const re = try zregex.Regex.compile(allocator, "(\\d{3})-(\\d{4})");
    defer re.deinit();
    var scratch = zregex.Scratch.init(allocator);
    defer scratch.deinit();
    var buf: [6]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = buf[0..re.slotCount()] };

    // Every match, as findAll finds them, without allocating: `m.slots`
    // is `out`, overwritten by the next call.
    const text = "Call 555-1234 or 555-9876";
    var it = re.iterator(.{ .wtf8 = text }, &scratch, &out, .{});
    while (try it.next()) |m| {
        std.debug.print("{s} (group 1: {s})\n", .{ text[m.start..m.end], text[m.slots[2].?..m.slots[3].?] });
    }
}
```

Flags are compile options; resource limits (for patterns on the backtracker) are per
execution:

```zig
const re = try zregex.Regex.compileWithOptions(allocator, "^hello$", .{
    .case_insensitive = true,
    .multiline = true,
});
defer re.deinit();
const limits: zregex.ExecLimits = .{ .max_steps = 100_000, .max_backtrack_stack_bytes = 1 << 20 };
const found = try re.execAt(.{ .wtf8 = "say\nHELLO" }, 0, &scratch, &out, limits);
```

These examples are compiled and run against the library (`zig build`, Zig 0.17).

## API stability

The root of the `zregex` module and the C API are the stable API; the contract is
[docs/API.md](docs/API.md): the 19 stable declarations, the errors and their C codes, what
is a breaking change and how a symbol is deprecated.

- **Not covered:** `zregex.internal` (the engine's pieces, for this repository's tests,
  tools and bench) and the diagnostic fields of `CompileOptions` (`force_tier`,
  `tier_diagnostic`, `t0_prefilters`, `t2_look_linear`). They can change in any release.
- **The error rule (the freeze):** valid syntax that zregex doesn't implement is
  `error.UnsupportedFeature` (C: `ZREGEXP_ERROR_UNSUPPORTED`, 9), never a wrong result. A
  later release only removes such cases; it never adds an error to `RegexError` or
  `ExecError`.

## Performance

T0 runs in O(n·m), without ReDoS. See [docs/BENCHMARKS.md](docs/BENCHMARKS.md) for numbers
against V8, Rust regex, PCRE2, zig-regex and zoptia0regex.

## Compatibility

- **test262: 3383 of the 3387 engine entries that run (99.9%)**, the same status with UTF-16
  and WTF-8 subjects. Baseline: `scripts/test262/baseline.json`. The only 4 entries that run
  and don't pass are lookbehinds rejected as `UnsupportedFeature` (2 with a lookaround inside
  a backward lookbehind, `nested-lookaround`, a 1.x decision; 2 under `u`,
  `named-groups/lookbehind`).
- **451 test262 entries are skipped** and are not in 3383/3387:

  | Skipped | Entries | Why |
  |---|---|---|
  | `v` flag | 1 | The 311 entries that pass run (`scripts/test262/v-subset.json`); the other is the host's |
  | RegExp modifiers (ES2025) | 377 | Not implemented, pending until further notice; the harness excludes this unsupported engine feature |
  | Legacy RegExp (Annex B statics) | 52 | Host |
  | JS regex literal lexer / flag escapes | 19 | Host (`RegularExpressionLiteral` lexical grammar: `/*`, `//`, unescaped `/` or `\`, raw/`\` + LineTerminator, `\uXXXX` in flags; verified rejected by V8 at parse time) |
  | Fail in V8 itself / host flag validation | 2 | Host |

  Node 26 enables 78 additional passing entries compared with the Node 22 baseline
  (including duplicate named groups and host `RegExp.escape` tests). Both v0.9.0
  built with Zig 0.16 and v0.9.1 built with Zig 0.17 produce the same statuses;
  this is a harness coverage change, not a matching capability change.
- **`differential-v8`** against `tests/differential/reference/diff-F7a.json`: 0 new, 1 gone,
  0 changed. It has no different result; 1 T2 pattern hits the step limit.
- **Internal differential** (every capture slot, V8 as the arbiter where the executors
  disagree): 0 crashes and 0 two-pass mismatches in 12.76 M runs over the real corpora and
  14.16 M over the iteration corpus (`tests/corpus/`).
- 0 divergences from V8 on T0.

## Architecture

- **Three tiers:** T0 (linear VMs), T1 (Unicode, F5), T2 (backtracker). A pattern's tier comes
  from `zregex.internal.analyze`.
- **One parser, one HIR, several executors:** every executor runs the same HIR, so a pattern
  means the same thing wherever it runs.
- **Layers as build modules:** the table in `build.zig` says which module may import which
  (`tier0` never sees Unicode data or the backtracker); `zig build check-layers` enforces it.
- How it works: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Design and phases:
  [docs/REGEX_TIERS_PLAN.md](docs/REGEX_TIERS_PLAN.md).

## Building and testing

```sh
zig build                  # shared library with the C ABI (zig-out/lib)
zig build test             # unit and integration tests (also -Doptimize=ReleaseSafe)
zig build test -Djit=false # verify interpreter-only build without native JIT
zig build check-layers     # module layering: lint, forced analysis, canaries
zig build bench            # performance baseline (ReleaseFast)
```

### Tier 2 native JIT

The Tier 2 backtracker JIT is **enabled by default** (`-Djit=true`) on supported targets:

- **`x86_64`**: Linux, macOS, Windows
- **`aarch64`**: Linux, macOS (Apple Silicon), Windows
- **`riscv64`**: Linux

On any other target (such as `wasm32` or BSDs), JIT emission is compiled out automatically
and Tier 2 runs on the portable bytecode interpreter with identical semantics. Consumers do
not need to pass any option to enable the JIT; to opt out explicitly, pass `-Djit=false` on
the command line or `.jit = false` to `b.dependency("zregex", .{ .target = target, .optimize = optimize, .jit = false })`.

The Zig 0.16 → 0.17 migration has three documented performance gaps;
no experimental performance workaround is retained. See
[Zig 0.17 upgrade gaps](docs/ZIG_0.17_UPGRADE_GAPS.md) for the investigations
and the remaining performance gaps. The v0.9.1 benchmark includes the Zig 0.16 baseline.

test262 needs Node and the harness's dependencies:

```sh
bash scripts/test262/fetch.sh
npm ci --prefix scripts/test262
zig build test262          # UTF-16 subjects; test262-wtf8 for WTF-8
```

The cross-engine benchmark: `bench/compare/prepare.sh`, then `node bench/compare/run.mjs 10`
(see [bench/README.md](bench/README.md)).

## Limitations

- **T1 is incomplete (F5):** `v` with `i` is `UnsupportedFeature` where `v`'s
  MaybeSimpleCaseFolding differs from `iu` (LIMITATIONS). `u`, `\p{…}`, case folding and `v`
  run on T0's VMs.
- **T2 uses the current backtracker**, bounded by a step budget: a pathological pattern stops
  with `error.StepLimitExceeded` instead of an answer.
- **Lookbehind (F6b, v0.6.0):** of fixed length without captures or
  backreferences inside (29 of the 34 lookbehind patterns in the npm corpus), or outside
  `u`/`v` any other without a lookaround inside (captures saved and backreferences compared
  right to left); any other is `error.UnsupportedFeature` (C API
  `ZREGEXP_ERROR_UNSUPPORTED`). A lookaround inside a backward lookbehind is a 1.x decision.
  The old 100-character window (D7) is gone.
- **Valid syntax that isn't implemented is `error.UnsupportedFeature`** (C API
  `ZREGEXP_ERROR_UNSUPPORTED`), never a wrong result: a lookbehind matched backward (variable
  length, captures or backreferences inside) under `u`/`v` or with a lookaround inside,
  and, in a build with `-Dproperties_of_strings=false`, the properties of strings other
  than `Emoji_Keycap_Sequence`. The table: [docs/LIMITATIONS.md](docs/LIMITATIONS.md).
- **RegExp modifiers (ES2025)**, `(?i:…)`, `(?-m:…)`: not implemented, pending until further
  notice; `(?i:a)` is `error.UnsupportedFeature`.
- Patterns with a raw, non-UTF-8 byte (WTF-8 only) stay on the backtracker, as does a tagged
  program over the slot bound.

The full list: [docs/LIMITATIONS.md](docs/LIMITATIONS.md); how each phase got here, with its
measurements: [docs/HISTORY.md](docs/HISTORY.md). How the engine works:
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Roadmap

- **T0: done** (F4a, F4b; v0.3.0; v0.3.1 adds the SIMD literal search; v0.3.2 adds `Regex.iterator`).
- **v0.4.0:** F5a, F6a and F5b (T1 without `v` on the VM, explicit-stack backtracker,
  full case folding under `i`; test262 2978/3017).
- **v0.5.0:** F7a, F7b, B′ and C API error names (RepeatMatcher steps 4 and 2.b, compile
  cost, fixed-length lookbehind on the explicit-stack backtracker; test262 2968/3017;
  [release notes](docs/RELEASE_NOTES_v0.5.0.md)).
- **v0.5.1 (E0):** honest errors: valid syntax that isn't implemented is
  `UnsupportedFeature`; `v` applies `u`'s early errors
  ([release notes](docs/RELEASE_NOTES_v0.5.1.md)).
- **v0.6.0 (E1, F6b):** lookbehind matched backward outside `u`/`v`: variable length,
  captures and backreferences inside; test262 2994/3017
  ([release notes](docs/RELEASE_NOTES_v0.6.0.md)).
- **v0.7.0 (F7c): the API freeze.** The stable API and its contract
  ([docs/API.md](docs/API.md)), `zregex.internal`, honest errors for `v` with `i` and for
  invalid `v` set operations, C error codes, documentation and benchmarks re-measured
  ([release notes](docs/RELEASE_NOTES_v0.7.0.md)).
- **v0.7.1: T0 throughput (J+C+B).** `x+` without a duplicated body, a Shift-And path for
  fixed ASCII sequences and a skip to the run before a required inner literal; API and
  results unchanged ([release notes](docs/RELEASE_NOTES_v0.7.1.md)).
- **v0.8.0: T0-A, the DFA on T0.** A forward and a reverse DFA built at compile time, within a
  cap, for T0's programs: without asserts, with `^`/`$`/`\b`/`\B`, and in code-point mode
  (`u`/`v`); API and results unchanged ([release notes](docs/RELEASE_NOTES_v0.8.0.md)).
- **v0.9.0: F5c, `v` on T0.** `v` complete but for `v` with `i`'s MaybeSimpleCaseFolding:
  invalid class set syntax rejected, bare operands, chained operators, nested unions,
  `\q{…}` strings and the seven properties of strings; `v` patterns run on T0's VMs and DFA;
  test262 3305/3328; API unchanged ([release notes](docs/RELEASE_NOTES_v0.9.0.md)).
- **v0.9.1: migrate Zig 0.16 to 0.17.** Zig 0.17 is the minimum compiler;
  the public API and C ABI remain unchanged. Three performance gaps are documented,
  with no experimental workaround retained. Benchmarks were rerun against v0.9.0
  and all competitors ([release notes](docs/RELEASE_NOTES_v0.9.1.md)).
- **v0.9.2: pre-1.0 hardening, C header and two bug fixes.** Adds `include/zregex.h`
  with a strict C11 verification test (`zig build test-c-header`), fixes `RepeatMatcher`
  step 2.b for `{0,1}` over nullable bodies on plain T0 and an OOM leak in `Regex.findAll`,
  adds execution-OOM/limit-boundary/fuzz hardening (`tests/hardening_tests.zig`), the
  `u`/`v` execution differential against V8 (`zig build udiff-v8`), `examples/zero_alloc_host.zig`,
  and fixes the test262 literal extractor (`3383/3387` engine entries pass, `GATE-PASS`;
  [release notes](docs/RELEASE_NOTES_v0.9.2.md)).
- **v0.9.3: AOT & SIMD performance wave (no JIT).** Adds `memchr`-anchored `Shift-And`,
  BMP `0x80..0x7FF` direct lookup in `Dfa`, a zero-allocation `OnePass` DFA + linear
  `BoundedBt` for T0/T1 capture extraction, 2-rare-byte 2×-unrolled SIMD `memmem`,
  `Teddy` multi-literal prefix prefilter + SIMD `memchr2`/`memchr3`, and T2 start-position
  prefilters + `BtMeta` side-table + direct opcode dispatch + ASCII loops; closes all three
  Zig 0.17 upgrade gaps, wins or ties 12/15 shared cases against Rust `regex` 1.13.1, and
  passes the 18-stage release gate (`GATE-PASS`; [release notes](docs/RELEASE_NOTES_v0.9.3.md),
  [benchmarks](docs/BENCHMARKS.md)).
- **v0.9.4: `StringTrie` fast path and `code_point` `First` skip for `/u` and `/v`.**
  Adds a compact CSR `StringTrie` fast path with AVX2 ASCII-band skipping for standalone
  Unicode properties of strings (`\p{RGI_Emoji}+ /v`: `0.9 → 415.2 MB/s` / **461×**,
  `10,994 → 41.1 ns` / **267×**, **10.9× ahead of V8 warm**) and an HIR-based `First`
  skip for large `/u`/`/v` patterns that exceed the DFA cap
  ([release notes](docs/RELEASE_NOTES_v0.9.4.md)).
- **v0.9.5: Native Tier 2 Backtracker JIT (`x86_64`, `aarch64`, `riscv64`).**
  Adds a zero-dependency native JIT compiler (`src/jit/`, `src/tier2/jit/`) emitting unified
  `u8` (WTF-8) and `u16` (UTF-16) entry points into W^X dual-mapped slabs (`-Djit=false`
  compiles cleanly out to the bytecode interpreter), achieving **2.12×–8.98×** speedups on
  all T2 benchmarks (`(?=.*[a-z])(?=.*[A-Z]).{8,}` **8.98×**, ahead of V8 warm and PCRE2
  JIT; `(?<=\$)\d+` **2.12×**, ahead of PCRE2 JIT; `book: \b(\w+) \1\b` **4.09×**;
  `<(\w+)>.*?<\/\1>` **3.46×**), validated with `5,893,200` differential JIT runs and
  `DIFFERENCES 0` on all three architectures plus the 19-stage release gate (`GATE-PASS`;
  [release notes](docs/RELEASE_NOTES_v0.9.5.md), [benchmarks](docs/BENCHMARKS.md)).
- **To 1.0** ([docs/plans/ROADMAP_1.0.md](docs/plans/ROADMAP_1.0.md)): E0 (v0.5.1) → E1, full
  F6b (v0.6.0) → F7c: API freeze and documentation (v0.7.0, done) → T0 throughput
  (v0.7.1, done) → a DFA for T0 ([docs/plans/T0-A.md](docs/plans/T0-A.md)) and the full
  benchmark (v0.8.0, done) → F5c, `v` on T0 (v0.9.0, done) → 1–3 months of production use →
  v1.0.0 with the same API. RegExp modifiers: pending until further notice.
- **F5, T1 (Unicode):** F5a done (`u` and `\p{…}` on the VM, every UCD property name);
  F5b done (full case folding under `i`); F5c done in v0.9.0 but for `v` with `i`'s
  MaybeSimpleCaseFolding (`UnsupportedFeature` where it differs from `iu`).
- **F6a, T2 without lookbehind: done** (explicit-stack backtracker, capture trail,
  LookLinear; F6a(1)–(3)).
- **F6b, lookbehind: closed in v0.6.0.** B′ (fixed length without captures, forward) and
  matching backward outside `u`/`v` (variable length, captures, backreferences). Not
  covered, `UnsupportedFeature`: a lookaround inside a backward lookbehind (1.x) and any
  backward lookbehind under `u`/`v`.

No dates. Phases and exit criteria: [docs/REGEX_TIERS_PLAN.md](docs/REGEX_TIERS_PLAN.md).


## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Behavior changes are judged against test262 and V8
(`zig build differential-v8`).

## License

MIT, see [LICENSE](LICENSE).
