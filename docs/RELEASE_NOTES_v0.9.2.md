# z-regex v0.9.2: pre-1.0 hardening, C header and bug fixes

Pre-1.0 hardening release on Zig 0.17.0. The public Zig API (19 root declarations)
and 40-symbol C ABI remain frozen and unchanged.

## Bug fixes

- **ECMA-262 RepeatMatcher step 2.b on `{0,1}` (`?`) over nullable bodies in T0**
  (`src/tier0/compile.zig`): plain T0 (`checkNode`) previously allowed `{0,1}` over a
  nullable body without a phase product (`max > 1` instead of `max > min`), causing
  patterns without capturing groups such as `/(?:a*?)?/` on `"a"` to return `""` instead
  of `"a"`. Those patterns now route to T0's tagged program (`emitProduct`), remaining
  linear O(n·m) with DFA support while matching V8 and the backtracker. Found by the new
  `udiff-v8` differential (28 discrepancies → 0).
- **OOM leak in `Regex.findAll`** (`src/regex.zig`): free the newly created `MatchResult`
  when `matches.append` fails with `error.OutOfMemory`. Found by the new execution-OOM
  hardening tests.

## C ABI header and verification

- Added [`include/zregex.h`](../include/zregex.h) declaring all 40 exported `zregex_*`
  symbols, `ZRegexOptions`, `ZRegexError` and `ZREGEXP_NO_CAPTURE`, installed to
  `zig-out/include/zregex.h` by `zig build` and packaged in `build.zig.zon`.
- Added [`tests/c_api_test.c`](../tests/c_api_test.c) compiled in strict C11
  (`-std=c11 -Wall -Wextra -Werror -pedantic`) and linked against `libzregex`
  (`zig build test-c-header`, wired into `zig build test`), exercising all 40 symbols.

## Hardening, differentials and examples

- **Hardening suite (`tests/hardening_tests.zig`):**
  - Cold-`Scratch` OOM coverage (`checkAllAllocationFailures`) across `execAt` (T0 plain
    VM, T0 tagged VM, T2 backtracker + `guard_set` + `LookLinear` + lookbehind, WTF-8 and
    UTF-16), `MatchIterator` and the facade (`find`, `findAll`, `replace`, `replaceAll`).
  - Exact internal limit boundaries: DFA `max_states` (plain, `Ctx` `\b`, Unicode `u`),
    DFA `max_cells` without exceeding `max_states`, tagged VM `max_slot_cells`, executing
    65,535 capture groups via `execAt`, `NestingTooDeep` at 256 vs 257 (groups and `v`
    nested classes), `max_memo_bytes` degradation, per-start-position `max_steps` (D11),
    and `Scratch` reuse after execution limits.
  - Deterministic generated differential fuzzing (200 T0/T1 patterns comparing routed T0
    against plain T0 VM and T2 backtracker across WTF-8 and UTF-16, all indices, both
    stickinesses, and `two_pass_fallbacks == 0`).
- **`u`/`v` execution differential against V8 (`zig build udiff-v8`):** 1,500 generated
  Unicode patterns (51,000 runs) over astral surrogate pairs, lone surrogates, reversed
  pairs, all four LineTerminators and Unicode case folding in both UTF-16 and WTF-8:
  **0 differences** from V8 (139 known V8 mid-surrogate-pair zero-width matches accounted
  for) and **0 UTF-16 vs WTF-8 discrepancies**.
- **test262 harness (`scripts/test262/meta.mjs`, `worker.mjs`, `meta.test.mjs`):**
  fixed `\` + `LineTerminator` handling in `extractRegexLiteral` and reclassified the 19
  JS `RegularExpressionLiteral` lexical/flag parse tests to `skipped_host`
  (`host_lexer`/`host_flags`, verified rejected by V8 at parse time). Engine suite
  baselines updated transparently to **3383/3387 (99.9%)** in UTF-16 and WTF-8 (the only
  4 remaining non-passing engine entries are the 4 `UnsupportedFeature` lookbehinds).
- **Examples:** added [`examples/zero_alloc_host.zig`](../examples/zero_alloc_host.zig)
  (`execAt` + `Scratch` + `MatchIterator` + `Subject` UTF-16/WTF-8, wired into
  `zig build examples`) and updated [`examples/README.md`](../examples/README.md) to
  Zig 0.17.

## Validation

Full release gate (`bash scripts/gate.sh`) finished with **`GATE-PASS`** across all 18
stages: formatting, Debug and ReleaseSafe tests (including `hardening_tests.zig` and
`test-c-header`), module layers (`56 files, 0 violation(s)`), fuzz stress (Debug and
ReleaseSafe), `meta.test.mjs`, test262 UTF-16 and WTF-8 (`3383/3387`, `0` regressions),
V8 differentials (`dv8`, `lbv8`, `lbdiff`, `ivdiff`, `udiff`), internal corpus
differentials (`pfdiff`, `t1diff`, `lldiff`, `dfadiff`: >126M runs, `0` discrepancies,
`SLOTS-IDENTICAL`), and stripped shared library (`40` `zregex_*` symbols in ReleaseFast
`1,276,128 B` and ReleaseSmall `792,832 B`).

## Consumption

Update the dependency tag to `v0.9.2` with Zig 0.17.0:

```sh
zig fetch --save https://github.com/carlos-sweb/z-regex/archive/refs/tags/v0.9.2.tar.gz
```
