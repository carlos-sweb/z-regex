# z-regex v0.9.3: AOT & SIMD performance wave (no JIT)

Performance release on Zig 0.17.0. The public Zig API (19 root declarations),
the 40-symbol C ABI (`include/zregex.h`) and the bytecode snapshot remain frozen
and unchanged. All three Zig 0.17 upgrade gaps documented in v0.9.1 are closed
and surpassed.

## Performance improvements

- **Anchored `Shift-And` (`src/tier0/shiftand.zig`):** selects the rarest mandatory
  single-byte anchor in a fixed-length ASCII sequence and scans ahead with SIMD
  `std.mem.indexOfScalarPos` before running the bit-parallel window (`\d{3}-\d{4}`
  sparse: **4.67×**, `1,209 → 5,649 MB/s`, `2.04×` ahead of Rust `regex`).
- **BMP `0x80..0x7FF` direct lookup in `Dfa` (`src/tier0/dfa.zig`):** adds a
  1,920-entry `u16` class table (`3.84 KiB`) for `code_point` DFAs with non-ASCII
  cuts, removing binary searches on Latin-1, Greek, Cyrillic, Hebrew and Arabic
  code points (`\p{L}+ /u`: **1.38×** throughput / **2.25×** short, `\p{Script=Greek}+ /u`:
  **1.36×** / **1.64×** short, `[\p{L}--[a-z]]{4} /v`: **1.61×** / **2.03×** short).
- **One-Pass DFA & linear Bounded Backtracker for captures (`src/tier0/onepass.zig`,
  `src/tier0/bounded_bt.zig`, `src/tier0/pikevm_tagged.zig`):** three-tier pass-2
  capture dispatch (`OnePass` → `BoundedBt` → `execTagged`). Eligible patterns run
  capture extraction in strict linear time with stack slots and **0 allocations**
  even on a cold `Scratch` (`(\d{3})-(\d{4})` sparse: **4.49×** / **2.99×** short;
  dense: **2.38×** / **3.00×** short; `(?:(a)|b)*c`: **3.61×** / **4.48×** short;
  `(\p{Lu})(\p{Ll}+)\.$ /v`: **1.66×** / **2.43×** short).
- **2-rare-byte 2×-unrolled SIMD `memmem`, `Teddy` multi-literal prefilter &
  `memchr2`/`memchr3` (`src/tier0/prefilter.zig`, `src/tier0/teddy.zig`,
  `src/tier0/pikevm.zig`):** eliminates Zig 0.17 stack spills in literal verification
  and adds SIMD multi-prefix scanning (`literal hello`: **1.60×**, `23,428.5 MB/s`;
  `book: Darcy`: **1.48×**, `21,068.5 MB/s`; `book: (Mr|Mrs|Miss)\.? ([A-Z][a-z]+)`:
  **1.83×** / **2.04×** short).
- **T2 backtracker prefilters, `BtMeta` side-table & fast interpreter loops
  (`src/tier2/prefilter.zig`, `src/tier2/program.zig`, `src/tier2/executor/`):**
  conservative HIR start-position prefilters (`.anchored`, `.start_literal`,
  `.lookbehind_literal`, `.word_start_ascii`, `.first_ascii`), pre-resolved
  `StarSplit`/`LookEnd` metadata without altering bytecode bytes, inline opcode
  decode in `exec1`, lazy capture resets (`caps_dirty`), specialized ASCII loops
  in `consumeAll` and fast ASCII `checkBackRef` (`(?<=\$)\d+`: **27.41×**,
  `23.9 → 655.6 MB/s`, ahead of PCRE2 interpreter; `book: \b(\w+) \1\b`: **1.92×**;
  `<(\w+)>.*?<\/\1>`: **1.42×**; `[a-z]+` backtracker: **1.51×**).

## Benchmarks

10 interleaved rounds on Fedora 44 (`x86_64_v3`, Zig 0.17.0, ReleaseFast) against
v0.9.2, Rust `regex` 1.13.1, V8 (`14.6.202.34-node.24`) and PCRE2 `10.49`
([docs/BENCHMARKS.md](BENCHMARKS.md), [bench/results.json](../bench/results.json)):

- Wins or ties **12 of 15** shared `execAt` cases against Rust `regex` 1.13.1
  (up from 7 of 15 in v0.9.2), while compiling **1.5×–75×** faster.
- Match counts are identical across every engine on every case.

## Validation

Full 18-stage release gate (`bash scripts/gate.sh`) finished with **`GATE-PASS`**:
formatting, Debug and ReleaseSafe tests (including 64 KiB stack `D14`/`D15` and
`checkAllAllocationFailures`), module layers (`60 files, 0 violation(s)`), fuzz
stress (Debug and ReleaseSafe), `meta.test.mjs`, test262 UTF-16 and WTF-8
(`3383/3387`, `0` regressions), V8 differentials (`dv8`, `lbv8`, `lbdiff`, `ivdiff`,
`udiff`), internal corpus differentials (`pfdiff` 23.3M + `pfdiff --slots` 12.6M
`SLOTS-IDENTICAL`, `t1diff` 7.28M `T1-NONE`, `lldiff` 672K, `dfadiff` 82.4M:
**>127M runs, 0 discrepancies**), and stripped shared library (`40` `zregex_*`
symbols in ReleaseFast `1,346,048 B` and ReleaseSmall `835,504 B`).

## Consumption

Update the dependency tag to `v0.9.3` with Zig 0.17.0:

```sh
zig fetch --save https://github.com/carlos-sweb/z-regex/archive/refs/tags/v0.9.3.tar.gz
```
