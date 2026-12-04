# z-regex v0.9.4: `StringTrie` fast path and `code_point` `First` skip

Performance release on Zig 0.17.0 targeting large `/u` and `/v` patterns (especially
Unicode properties of strings such as `\p{RGI_Emoji}`). The public Zig API (19 root
declarations), 40-symbol C ABI (`include/zregex.h`) and bytecode snapshot remain
unchanged.

## Performance improvements

- **Nivel 2 — Compact CSR `StringTrie` fast path (`src/tier0/string_trie.zig`,
  `src/tier0/compile.zig`, `src/tier0/pikevm.zig`):**
  - Recognizes standalone greedy `T`, `T+`, `T*`, `T?` (optionally start-anchored
    with `^` under `!m`) over priority-compatible string classes with ≥ 8
    multi-code-point sequences (`\p{RGI_Emoji}`, `\p{Emoji_Keycap_Sequence}`, etc.),
    rejecting any shorter-before-longer priority inversion.
  - Compiles directly into a flat sorted CSR trie (`Node` 8 B + `Edge` 8 B) without
    emitting 10,000+ NFA instructions or closure tables, and executes with zero
    `VmScratch` allocations and an AVX2 ASCII-band candidate skip.
  - **`\p{RGI_Emoji}+ /v` (`t1_v_rgi`, ReleaseFast `x86_64_v3`):**
    - `execAt`: `0.9 → 415.2 MB/s` (**461× faster**, **10.9× ahead of V8 warm** `38.1 MB/s`)
    - `short_ns`: `10,994 → 41.1 ns` (**267× faster**, **5.1× ahead of V8 warm** `210 ns`)
    - Compile time: `9,247 → 3,698 µs` (**2.50× faster**)
    - Pattern memory: `528,637 → 137,537 B` (**3.84× smaller**)
- **Nivel 1 — HIR `First` & `anchored` skip in `code_point` mode (`src/tier0/prefilter.zig`,
  `src/tier0/compile.zig`, `src/tier0/pikevm.zig`):**
  - Computes `firstOfHir()` and `anchoredOfHir()` directly from the HIR (without
    `max_scan` instruction limits) whenever a large `/u` or `/v` program exceeds
    `max_insts_for_dfa` and falls back to the Pike VM (e.g. `^\p{RGI_Emoji}+$`,
    `\p{RGI_Emoji}+!`, `x\p{RGI_Emoji}+`).
  - Adds SIMD skipping in `Vm(u8).skip` for non-ASCII-only and narrow-ASCII-band
    first-byte tables.

## Validation

- `zig build test` (Debug) & `zig build test -Doptimize=ReleaseSafe`: pass (including
  `StringTrie` WTF-8/UTF-16 differential tests, priority-inversion rejection,
  `checkAllAllocationFailures` OOM test, and `RGI_Emoji` Nivel 1 + Nivel 2 tests).
- `zig build check-layers`: `61 files, 0 violation(s)`.
- `zig build t1diff`: `7,280,454` runs, `diffs wtf8 0 utf16 0`.
- `zig build udiff-v8`: `51,000` runs, `0 different, 0 utf16/wtf8 diffs, 0 errors`.

## Consumption

Update the dependency tag to `v0.9.4` with Zig 0.17.0:

```sh
zig fetch --save https://github.com/carlos-sweb/z-regex/archive/refs/tags/v0.9.4.tar.gz
```
