# z-regex v0.9.5: Native Tier 2 Backtracker JIT (`x86_64`, `aarch64`, `riscv64`)

Performance release on Zig 0.17.0 introducing a zero-dependency native JIT compiler
for the Tier 2 backtracker across **`x86_64`** (Linux/macOS/Windows), **`aarch64`**
(Linux/macOS/Windows), and **`riscv64`** (Linux LP64D), with a clean `-Djit=false`
compile-time opt-out back to the bytecode interpreter. The public Zig API (19 root
declarations), 40-symbol C ABI (`include/zregex.h`), and bytecode snapshot remain
unchanged.

## Highlights

- **Self-contained 3-architecture JIT leaf layer (`src/jit/`):**
  - `code_memory.zig`: thread-safe W^X executable memory manager with 64 KiB `memfd`
    dual-mapped (`rw`/`rx`) slabs on Linux, `MAP_JIT` + `pthread_jit_write_protect_np`
    on macOS ARM64, `VirtualAlloc`/`VirtualProtect` on Windows, `CTR_EL0`-sized
    `dc cvau`/`ic ivau` on Linux AArch64, and `riscv_flush_icache` + `fence.i` on
    Linux RISC-V 64.
  - `x64_asm.zig` (SysV AMD64 & Win64), `a64_asm.zig` (ARMv8-A AAPCS64 & Apple ARM64),
    `rv64_asm.zig` (RV64I LP64D), and `masm.zig` (`MasmFor(Backend)` portable
    macro-assembler with 1:1 register mapping on `x86_64`).
- **Unified `u8` (WTF-8) + `u16` (UTF-16) Tier 2 JIT (`src/tier2/jit/`):**
  - Emits both `entry_u8` and `entry_u16` into a single `CodeAllocation` sharing one
    deduplicated inline 32-byte ASCII bitmap pool.
  - Compiles ASCII literals, ranges, classes, word boundaries, capture trail,
    greedy/lazy/possessive star loops, auto-possessified loops, `.*?<lit>` fast-skip,
    inlined `(?=.*X)` / `(?<=X)` lookarounds, ASCII backreferences, and in-JIT
    unanchored search with prefilters; delegates full Unicode, `LookLinear`, and
    backward lookbehind atoms cleanly to C-ABI helpers (`abi.zig`).
  - Preserves 64 KiB thread-stack safety (`D14`/`D15`) in Debug builds and compiles
    99.98% (`14,730 / 14,733`) of real-world T2 corpus patterns.

## Benchmarks (`ReleaseFast`, `x86_64_v3`, 10 interleaved rounds)

Full tables and competitor comparisons are in [docs/BENCHMARKS.md](BENCHMARKS.md).

| Case | Metric | v0.9.4 | v0.9.5 | Speedup | vs V8 (warm) | vs PCRE2 (JIT) |
|---|---|---:|---:|---:|---:|---:|
| `(?=.*[a-z])(?=.*[A-Z]).{8,}` | `execAt` MB/s | 12.9 | **116.3** | **8.98×** | **1.79× ahead** | **1.35× ahead** |
| `(?<=\$)\d+` | `execAt` MB/s | 673.4 | **1,424.9** | **2.12×** | even (0.92×) | **1.22× ahead** |
| `book: \b(\w+) \1\b` | `execAt` MB/s | 31.2 | **127.7** | **4.09×** | 1.38× behind | even (0.91×) |
| `<(\w+)>.*?<\/\1>` | `execAt` MB/s | 64.2 | **222.4** | **3.46×** | 1.30× behind | 1.41× behind |
| `[a-z]+` (backtracker) | `execAt` MB/s | 67.1 | **107.1** | **1.60×** | n/a | n/a |

Short-input latencies on T2 dropped `1.91×–3.64×`: `216 → 59 ns` (`(?=.*[a-z])(?=.*[A-Z]).{8,}`),
`120 → 48 ns` (`(?<=\$)\d+`), `182 → 67 ns` (`<(\w+)>.*?<\/\1>`), `132 → 69 ns`
(`book: \b(\w+) \1\b`). T0 and T1 stay unchanged (`\p{RGI_Emoji}+ /v` **453.0 MB/s**,
**11.86×** ahead of V8 warm).

## Validation

- **3-architecture live JIT differential (`jitdiff`, `u8` + `u16`, `14,733` patterns, `5,893,200` runs each):**
  - `x86_64` (native): `compiled_jit 14730, fallback 3; runs 5893200; live_jit 0; DIFFERENCES 0`
  - `aarch64-linux-musl` (QEMU live): `compiled_jit 14730, fallback 3; runs 5893200; live_jit 0; DIFFERENCES 0` (+ `test-unit` & `test-integration` 100% pass)
  - `riscv64-linux-musl` (QEMU live): `compiled_jit 14730, fallback 3; runs 5893200; live_jit 0; DIFFERENCES 0`
- **19-stage release gate (`bash scripts/gate.sh`):** **`GATE-PASS`**
  - `zig build test` (Debug, ReleaseSafe, `-Djit=false`): pass
  - `zig build check-layers`: `71 files, 0 violation(s)`
  - `test262` (UTF-16 & WTF-8): `3383/3387 pass`, `0 regressions`
  - `differential-v8`: `11,057/11,057 same`, `0 differentResult` (`gone 1`, down from 2 to 1 step-limit error)
  - `lbdiff-v8`: `improved 1, new 0, changed 0`; `lbdiff`: `853,470 runs, DISCREPANCIES 0`
  - `pfdiff` (`35.9M` runs), `t1diff` (`7.28M` runs), `lldiff` (`672k` runs), `dfadiff` (`82.4M` runs): `0 differences`
  - Shared C library: `40` exported symbols unchanged (`ReleaseSmall = 941,344 B`).

## Consumption

Update the dependency tag to `v0.9.5` with Zig 0.17.0:

```sh
zig fetch --save https://github.com/carlos-sweb/z-regex/archive/refs/tags/v0.9.5.tar.gz
```
