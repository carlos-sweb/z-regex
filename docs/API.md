# z-regex API Contract

The root of the `zregex` Zig module and the C ABI (`include/zregex.h`) form the stable public API. Everything under `zregex.internal` and the diagnostic fields of `CompileOptions` are internal and may change without notice. Automated tests enforce the declarations and error tables below.

## 1. Stable Zig API

The 19 declarations exported at the root of `zregex`:

| Symbol | Description |
|---|---|
| `version` | Package version string. |
| `Regex` | Compiled pattern: `compile`, `compileWithOptions`, `deinit`, `matchFull`, `test_`, `find`, `findAt`, `findFrom`, `findAll`, `execAt`, `iterator`, `advanceIndex`, `replace`, `replaceAll`, `getPattern`, `groupCount`, `slotCount`. |
| `CompileOptions` | Flags: `case_insensitive` (`i`), `multiline` (`m`), `dot_all` (`s`), `sticky` (`y`), `unicode` (`u`), `v`, and `possessive` (opt-in `*+`, `++`, `?+`). Diagnostic fields are outside the contract (Section 2). |
| `RegexError` | Compile and facade error set (35 errors, Section 3). |
| `MatchResult` | Byte-offset facade match: `start`, `end`, `group`, `getCapture`, `getNamedCapture`, `getCaptureIndices`, `getNamedCaptureIndices`, `deinit`. |
| `CaptureIndices` | `{ start, end }` byte offsets (`MatchResult.getCaptureIndices`). |
| `Subject` | Execution input for `execAt` and `iterator`: `.wtf8` (`[]const u8`) or `.utf16` (`[]const u16`). |
| `Scratch` | Reusable per-thread working memory for `execAt` and `iterator` (zero allocations once warm). |
| `MatchSlots` | Caller-owned output buffer for `execAt` (2 slots per group, group 0 first). |
| `MatchIterator` | Zero-allocation iterator over all matches (`Regex.iterator`). |
| `ExecLimits` | Backtracker budgets: `max_steps` (per start position), `max_backtrack_stack_bytes`, `max_memo_bytes`. |
| `ExecError` | Execution error set for `execAt` and `MatchIterator.next` (8 errors, Section 3). |
| `test_`, `find`, `findAll`, `replace`, `replaceAll` | One-shot convenience helpers (compile, run, free). |
| `unicode` | `isInCategory` and `UnicodeProperty` (UCD 17.0.0 General_Category tables). |
| `internal` | Internal engine modules, outside the stable contract (Section 2). |

### Usage notes

- **`test_()` is a full-string match**, not a substring search (`test_("\\d+", "Price: 42")` is `false`). Use `find()` / `findAll()` / `execAt()` to search anywhere in the input.
- **Offsets:** facade methods (`find`, `findAll`, `MatchResult`) return UTF-8/WTF-8 byte offsets; `execAt` and `iterator` return offsets in the `Subject`'s own units (bytes for `.wtf8`, `u16` code units for `.utf16`).
- **Pattern lifetime:** `Regex` borrows the pattern slice passed to `compile` without copying it; keep the slice alive if you call `getPattern()`.

## 2. Stable C API (`include/zregex.h`)

Built with `zig build` (installs `zig-out/lib/libzregex.*` and `zig-out/include/zregex.h`) and verified in strict C11 by `zig build test-c-header`:

- **40 exported `zregex_*` symbols** (`src/c_api.zig`).
- **`ZRegexOptions`** (`extern struct` with `reserved` fields for backwards-compatible additions). `max_steps` sets `ExecLimits.max_steps` (0 keeps the default); `max_recursion_depth` is reserved and ignored.
- **`ZRegexError`** error codes (Section 3).

## 3. Outside the contract

- **`zregex.internal`:** lexer, parser, HIR, codegen, tiers, and analyzer.
- **Diagnostic fields of `CompileOptions`:** `force_tier`, `tier_diagnostic`, `t0_prefilters`, `t2_look_linear`, `t2_prefilters`, `t2_jit`.
- **Executor selection, memory footprint, and performance characteristics** (as long as match results stay identical).
- **Human-readable error strings** (`zregex_error_message`).

## 4. Errors & `UnsupportedFeature` rule

Valid ECMA-262 syntax that is not implemented returns `error.UnsupportedFeature` (`ZREGEXP_ERROR_UNSUPPORTED = 9`) — never a wrong match result and never a syntax error.

Currently, `error.UnsupportedFeature` applies only to:
- `v` + `i` (`iv`) on property escapes (`\p{...}`/`\P{...}`), negated classes, or set-operation operands that are not closed under Unicode simple case folding (where `v`'s `MaybeSimpleCaseFolding` differs from `iu`).
- Builds compiled with `-Dproperties_of_strings=false` when using string properties other than `Emoji_Keycap_Sequence` (enabled by default).

### `RegexError` (35 errors) → `ZRegexError`

| Zig errors | C code |
|---|---|
| `InvalidEscape`, `InvalidQuantifier`, `IncompatibleFlags`, `UnexpectedToken`, `UnexpectedEOF`, `UnmatchedBracket`, `DuplicateGroupName`, `UnknownGroupName`, `InvalidGroupName`, `InvalidRepeat`, `UnterminatedRepeat`, `UnknownUnicodeProperty`, `InvalidClassSetOperand`, `MixedClassSetOperators` | `ZREGEXP_ERROR_SYNTAX` (1) |
| `OutOfMemory` | `ZREGEXP_ERROR_OUT_OF_MEMORY` (2) |
| `RecursionLimitExceeded`, `BacktrackStackExhausted` | `ZREGEXP_ERROR_RECURSION_LIMIT` (3) |
| `StepLimitExceeded` | `ZREGEXP_ERROR_STEP_LIMIT` (4) |
| `UnmatchedParen` | `ZREGEXP_ERROR_UNMATCHED_PAREN` (6) |
| `InvalidCharRange` | `ZREGEXP_ERROR_INVALID_RANGE` (7) |
| `UnsupportedFeature` | `ZREGEXP_ERROR_UNSUPPORTED` (9) |
| Implementation limits (`NestingTooDeep`, `TooManyCaptures`, `PatternTooLarge`), internal invariants (`InvalidPattern`, `UnknownOpcode`, `UnexpectedEndOfBytecode`, `UnresolvedLabels`, `BufferTooSmall`, `InvalidCharSet`), diagnostic (`TierUnavailable`), and reserved (`EmptyGroup`, `EmptyAlternation`, `TooManyGroups`, `UnsupportedNode`) | `ZREGEXP_ERROR_UNKNOWN` (8) |

`ZREGEXP_ERROR_INVALID_GROUP` (5) is set by the C API when a group index or name is out of range.

### `ExecError` (8 errors)

`OutOfMemory`, `StepLimitExceeded`, `BacktrackStackExhausted`, `InvalidIndex` (index inside a character or past end), `SlotsTooSmall`, plus three internal invariants (`UnknownOpcode`, `UnexpectedEndOfBytecode`, `InvalidCharSet`).

## 5. Limits & budgets

| Limit | Default | Error |
|---|---|---|
| Nesting of groups, lookarounds, and character classes | 256 levels | `NestingTooDeep` |
| Capture groups | 65,535 | `TooManyCaptures` |
| Compiled T2 bytecode size | 16 MiB | `PatternTooLarge` |
| Backtracker steps (`ExecLimits.max_steps`) | 1,000,000 **per start position** | `StepLimitExceeded` |
| Backtracker stacks (`ExecLimits.max_backtrack_stack_bytes`) | 64 MiB | `BacktrackStackExhausted` |
| LookLinear memo (`ExecLimits.max_memo_bytes`) | 1 MiB | None (falls back without memo) |

T0 executes in guaranteed linear time and never triggers `StepLimitExceeded`.

## 6. Compatibility & enforcement

- **Breaking changes** (major release only, after deprecation): removing/renaming a stable symbol or C export, changing signatures or `ZRegexOptions` layout, adding new public errors, or changing a C error code.
- **Non-breaking:** adding new symbols/methods, adding `CompileOptions`/`ExecLimits` fields with backwards-compatible defaults, removing `UnsupportedFeature` cases, and fixing ECMA-262 divergences.
- **Enforcement:** `tests/regression_tests.zig` verifies the 19 root declarations, 35 `RegexError` members, 8 `ExecError` members, and C API error mapping; `tests/c_api_test.c` verifies `include/zregex.h` against all 40 C symbols.
