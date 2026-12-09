# Architecture

How `z-regex` compiles and executes ECMA-262 regular expressions.

## Overview

```
pattern ──► frontend ─────────────────► HIR ──┬─► tier0 (linear time, O(n·m))
            lexer → parser → lower            │     ├─ fast paths: literal (SIMD memmem), class run,
                                              │     │  Shift-And, Teddy, StringTrie, First/Inner skip
                                              │     ├─ forward + reverse DFA (code-unit & code-point)
                                              │     ├─ OnePass DFA / BoundedBt (fast captures)
                                              │     └─ Pike VM (plain & tagged)
                                              │
                                              └─► tier2 (backreferences & lookaround)
                                                    ├─ bytecode + BtMeta + T2Prefilter
                                                    ├─ native JIT (x86_64, aarch64, riscv64)
                                                    ├─ explicit-stack bytecode interpreter
                                                    └─ LookLinear ──► delegates capture-free
                                                                      lookarounds to tier0
```

- **Unified front end:** one lexer, parser, and lowering pipeline produces an arena-allocated HIR (`src/ir/hir.zig`). Character classes, shorthands, `\p{…}` properties, `v` set operations, and case folding are all resolved into sorted `CharSet` range tables before backend codegen. The AST and HIR are freed once compilation finishes.
- **Automatic compile-time routing (`src/compile.zig`):**
  - **Tier 0 (linear):** patterns without backreferences or lookarounds — including Unicode `u`/`v`, `\p{…}`, properties of strings, case folding, and ES2025 `(?ims-ims:...)` modifiers — compile to a Thompson NFA program plus compile-time fast paths, DFAs, and capture extractors.
  - **Tier 2 (backtracking + JIT):** patterns with backreferences, lookarounds, or large counted repeats run on the explicit-stack backtracker (never using native stack recursion), accelerated by a zero-dependency native JIT on `x86_64`, `aarch64`, and `riscv64`.

## Modules and layers

Each directory under `src/` is a Zig module. `build.zig` defines the allowed import DAG and `zig build check-layers` (`tools/check_layers.zig`) enforces it:

| Module | Imports | Responsibility |
|---|---|---|
| `ir` | — | HIR (`hir.zig`), `CharSet` algebra (`charset.zig`), word-character tables (`word.zig`, `word_fold.zig`) |
| `unicode` | — | Generated UCD 17.0.0 tables (`tables.zig`), `\p{…}`/`\P{…}` lookup (`properties.zig`), Canonicalize case folding (`casefold.zig`) |
| `utils` | — | Bitsets, dynamic buffers, pools, shared step `Budget`, config |
| `subject` | — | `Subject` (WTF-8 bytes or UTF-16 code units), boundary validation, forward/backward decoding |
| `frontend` | `ir`, `unicode` | Lexer (`lexer.zig`), recursive-descent parser (`parser.zig`, `ast.zig`), AST→HIR lowering & folding (`lower.zig`, `fold.zig`) |
| `jit` | `build_options` | Target-specific assemblers (`x64_asm.zig`, `a64_asm.zig`, `rv64_asm.zig`), macro-assembler (`masm.zig`), W^X executable slabs (`code_memory.zig`) |
| `tier0` | `ir`, `utils`, `subject` | Thompson NFA compiler, SIMD prefilters (`prefilter.zig`, `shiftand.zig`, `teddy.zig`, `string_trie.zig`), forward/reverse `Dfa`, `OnePass` DFA, `BoundedBt`, plain & tagged `PikeVM` |
| `tier1` | `ir`, `unicode`, `utils`, `subject`, `tier0` | Reserved module layer (Unicode patterns run directly on `tier0` in code-point mode or `tier2`) |
| `tier2` | `ir`, `unicode`, `utils`, `subject`, `tier0`, `jit`, `build_options` | Bytecode format/opcodes, HIR→bytecode `CodeGenerator`, `BtMeta`, `T2Prefilter`, explicit-stack backtracker (`backtrack.zig`, `core.zig`, `matcher.zig`), native Tier 2 JIT (`tier2/jit/`) |
| `zregex` (`src/main.zig`) | all above | Public Zig API (`regex.zig`, `compile.zig`, `analysis/classify.zig`). `c_api.zig` builds on `zregex` to export `include/zregex.h`. |

`tier0` never imports `unicode` or `frontend`: it consumes only HIR nodes and `CharSet` ranges.

## Compilation pipeline

`Regex.compileWithOptions` → `compile.compileTiers`:

1. **Flag validation:** `u` and `v` together return `error.IncompatibleFlags`.
2. **Front end:** lex (strict under `u`/`v`, Annex B otherwise) → parse (256-level nesting cap) → lower to HIR (resolving `CharSet`s, `v` set operations, `modifier_scope` bitmasks, and case-folding closures).
3. **Classification & routing (`analysis/classify.zig`):** determines whether the pattern qualifies for T0 (plain or tagged) or requires T2.
4. **Tier 2 bytecode + metadata (`tier2/codegen/generator.zig`, `tier2/program.zig`):**
   - Emits bytecode (capped at 16 MiB) and builds `BtMeta` (`star_splits`, `look_ends`), `T2Prefilter`, and `LinearSite` tables (delegating capture-free lookarounds to T0).
   - When running on T2 with `-Djit=true` on a supported architecture, compiles unified `u8` (WTF-8) and `u16` (UTF-16) native machine-code entry points into W^X memory.
5. **Tier 0 program (`tier0/compile.zig`), when routed to T0:**
   - Builds the Thompson NFA preserving ECMA-262 leftmost-first priority.
   - Extracts fast paths (anchored, SIMD literal, class run, Shift-And, Teddy multi-literal, StringTrie for properties of strings, `First`/`Inner` skips).
   - Builds compile-time forward & reverse DFAs (within state/cell caps) in both code-unit and code-point modes, plus `OnePass` DFA for unambiguous capture extraction.

## Execution

`Regex.execAt(subject, index, scratch, out, limits)` is the single primitive used by `iterator`, the byte-offset facade, and the C API.

- **Tier 0:**
  1. Fast paths (literal, class run, Shift-And, Teddy, StringTrie) when applicable.
  2. Forward + reverse DFA (using `First`/`Inner` skips when idle) to find exact match bounds.
  3. Plain Pike VM fallback if the DFA cap was exceeded.
  4. For patterns with captures, `OnePass` DFA → `BoundedBt` → tagged Pike VM fills capture slots over the matched span.
- **Tier 2:**
  - Runs the native JIT entry point (or the bytecode backtracker when `-Djit=false` or on unsupported targets).
  - Maintains explicit heap stacks in `Scratch` (choicepoints, capture undo trail, zero-progress loop guards, lookaround barriers) bounded by `ExecLimits`.
  - **Lookbehind:** fixed-length capture-free bodies run forward from `L` characters back (`LOOKBEHIND_FIXED`); all other bodies (variable length, captures, backreferences, nested lookarounds, in any mode including `u`/`v`) emit reversed sequences/literals and backward atom/backref opcodes (`*_B`), while nested lookarounds preserve their own direction.
  - **LookLinear:** capture-free lookarounds delegate to T0 (`tier0.existsAnchoredMatch`) with a 2-bit per-position memo in `Scratch`.

## Memory model

- **Compilation** frees AST, parser, and HIR before returning; `Regex.deinit()` frees bytecode, `CharSet`s, T0 program, and JIT slabs.
- **Execution** allocates only inside `Scratch`, which retains capacity across calls so warm `execAt` / `iterator` loops perform zero heap allocations.

## Verification

| Check | Command |
|---|---|
| Unit, integration (routed + forced backtracker), C header, bytecode snapshot | `zig build test` |
| Interpreter-only T2 (no JIT) | `zig build test -Djit=false` |
| Module layering enforcement | `zig build check-layers` |
| Parser fuzz stress | `zig build test-fuzz-stress` |
| Internal differentials (prefilter, T1, LookLinear, lookbehind, DFA) | `zig build pfdiff` / `t1diff` / `lldiff` / `lbdiff` / `dfadiff` |
| Test262 & V8 differentials | `zig build test262`, `zig build differential-v8`, `zig build lbdiff-v8`, `zig build ivdiff` |
| Performance baseline | `zig build bench` |
