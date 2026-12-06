# Benchmarks: z-regex against V8, Rust regex and PCRE2

**v0.9.5: Native Tier 2 Backtracker JIT (`x86_64`, `aarch64`, `riscv64`).** This
publication measures v0.9.5 against v0.9.4 (same Zig 0.17.0 compiler, same 10
interleaved rounds), Rust `regex` 1.13.1, V8 `14.6.202.34-node.24` and PCRE2
`10.49` (JIT and interpreter). The public Zig API (19 root declarations) and
40-symbol C ABI are unchanged.

All four Tier 2 benchmarks accelerate **2.12×–8.98×** over v0.9.4:
`(?=.*[a-z])(?=.*[A-Z]).{8,}` reaches **116.3 MB/s** (**8.98×** over v0.9.4,
**1.79×** ahead of V8 warm, **1.35×** ahead of PCRE2 JIT; short **216 → 59 ns**),
`(?<=\$)\d+` reaches **1,424.9 MB/s** (**2.12×** over v0.9.4, **1.22×** ahead of
PCRE2 JIT, 92% of V8 warm; short **120 → 48 ns**), `book: \b(\w+) \1\b` reaches
**127.7 MB/s** (**4.09×** over v0.9.4, 91% of PCRE2 JIT; short **132 → 69 ns**),
and `<(\w+)>.*?<\/\1>` reaches **222.4 MB/s** (**3.46×** over v0.9.4; short
**182 → 67 ns**). Combined with v0.9.4's `StringTrie` fast path
(`\p{RGI_Emoji}+ /v` **453.0 MB/s**, **11.86×** ahead of V8 warm), z-regex wins
or ties **24/26** warm `execAt` cases against V8 (11/11 T0, 11/11 T1, 2/4 T2)
and **14/15** against Rust `regex`.

## Setup

Aggregated `2026-12-05T05:28:33.632Z`; 10 complete, interleaved rounds.

| Item | Configuration |
|---|---|
| CPU | Intel(R) Core(TM) i3-10100F CPU @ 3.60GHz; 4 physical cores, 8 logical CPUs, SMT 2 threads/core |
| Frequency scaling | intel_pstate; governor powersave; configuration unchanged during measurement |
| RAM | 31.18 GiB usable reported memory (33,483,886,592 bytes) |
| OS | Fedora Linux 44 (Workstation Edition); kernel 7.3.6-200.fc44.x86_64 |
| Execution | CPU affinity 0-7; no explicit core pinning; container marker present: false |
| z-regex | 0.9.5, Zig 0.17.0, ReleaseFast, x86_64_v3 (AVX2), native T2 JIT enabled |
| Baseline | 0.9.4, tag v0.9.4 (`14cca08`), Zig 0.17.0, ReleaseFast, x86_64_v3 |
| V8 | 14.6.202.34-node.24, Node v26.5.0 |
| Rust regex | 1.13.1; rustc 1.100.0 (0ef1bc386 2026-11-09) (Fedora 1.100.0-1.fc44); release, LTO |
| PCRE2 | 10.49; 8-bit library, JIT and interpreter |
| C compiler | cc (GCC) 16.2.1 20261029 (Red Hat 16.2.1-3) |

The full metadata, binary SHA-256 values and corpus SHA-256 values are in
[`bench/results.json`](../bench/results.json). The benchmark binary was built
from the v0.9.5 release working tree before bumping `build.zig.zon`. A post-port
`xbench` verification after adding the `aarch64` and `riscv64` `Masm` backends
confirmed identical `x86_64` throughput (`119.0 / 1,412.9 / 213.6 / 132.8 MB/s`
on the four T2 cases).

## Method

The engine order rotates across ten rounds. Within a round, throughput uses
the median of up to five timed passes after warm-up. Tables show the **best
round**, with the **minimum–maximum range** in parentheses: highest throughput,
lowest latency, compile time or size. JSON also retains medians and sample counts.
Compare engines within the same case and metric; do not combine tiers or hosts.

**Metrics.**
- *findAll MB/s*: every match through each engine's allocating convenience API (z-regex
  `Regex.findAll`, JS `String.prototype.matchAll`, Rust `find_iter`/`captures_iter` collected,
  PCRE2 ovectors copied to the heap).
- *execAt MB/s*: the engine's own search loop from an index, with no per-match allocation
  where the API allows (z-regex `execAt` with a warm `Scratch`; Rust `find_at` /
  `captures_read_at` with reused locations; PCRE2 `pcre2_match` with reused match data). V8
  has no allocation-free API: its "execAt" is a `RegExp.prototype.exec` loop.
- *V8 (warm)*: after warm-up, when V8 has compiled the regexp to native code. *V8 (cold)*: a
  fresh Node process per case, `new RegExp` plus the first findAll pass timed together — what
  a script that runs a regexp once pays.
- *ns per exec*: one search on a short input (< 64 B). *µs per compile* and *bytes per
  compiled pattern* (z-regex: live allocations of the compiled object; PCRE2:
  `PCRE2_INFO_SIZE` plus the JIT code). Rust regex exposes no size.
- Throughput is over the corpus's UTF-8 bytes, the same count for every engine.
  Tables retain the historical MB/s label; the harness divides by 1024², so
  these values are MiB/s.

**Semantics check.** Every engine that runs a case finds the same number of matches on it
(checked by `analyze.mjs` on every run). For T0, Rust regex runs with `regex::bytes` and
`unicode(false)`, so `\d`, `\w` and classes are ASCII as in ECMAScript without `u`.

## Corpora

- **Synthetic**: 1 MiB per input, from a fixed-seed xorshift32 generator
  (`bench/compare/gen_corpus.mjs`; seeds 1–11: prose, prose with rare "hello", sparse phone
  numbers, dense digits, e-mails, `a`/`b` runs, mixed-script Unicode, HTML, prices,
  password-like lines, and words with RGI emoji). Byte-identical on every run and machine.
- **Realistic**: *Pride and Prejudice* (Project Gutenberg #1342, public domain, 724,725 bytes,
  UTF-8 with CRLF), sha256
  `48e0522844402a86a3ea98f0947ba85ea54838db3c59022299298ed968a5a163`.
- **Adversarial**: `a` × n followed by `c` (no match) or by `cb` (defeats PCRE2's required-char
  shortcut). Each run in its own process, killed after 5 s.

## Headline: warm execAt

Ratios use the best rounds in the tables below. “even” means within ±10%.

| Case | Tier | vs v0.9.4 | vs V8 (warm) | vs Rust regex | vs PCRE2 (JIT / interp.) |
|---|---|---|---|---|---|
| literal hello | T0 | even (0.95×) | 8.81× ahead | even (0.91×) | n/a |
| [a-z]+ | T0 | even (0.99×) | 2.24× ahead | 2.75× ahead | n/a |
| [a-z]+ (z-regex: generic VM, no fast path) | T0 | even (1.07×) | n/a | n/a | n/a |
| [a-z]+ (z-regex: backtracker) | T0 | 1.60× ahead | n/a | n/a | n/a |
| \d{3}-\d{4} (sparse) | T0 | even (1.00×) | 2.89× ahead | 2.04× ahead | n/a |
| \d{3}-\d{4} (dense) | T0 | even (0.99×) | 1.91× ahead | 4.32× ahead | n/a |
| email | T0 | even (1.00×) | 9.68× ahead | even (0.96×) | n/a |
| (\d{3})-(\d{4}) (sparse) | T0 | even (1.00×) | 1.40× ahead | 1.30× ahead | n/a |
| (\d{3})-(\d{4}) (dense) | T0 | even (1.00×) | 1.24× ahead | 2.93× ahead | n/a |
| (?:(a)\|b)*c | T0 | even (1.00×) | 2.57× ahead | 1.57× ahead | n/a |
| book: Darcy | T0 | even (0.99×) | 1.46× ahead | even (0.90×) | n/a |
| book: [A-Z][a-z]+ | T0 | even (1.00×) | even (1.05×) | 1.89× ahead | n/a |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) | T0 | even (1.00×) | 3.02× ahead | 1.32× behind | n/a |
| \p{L}+ /u | T1 | even (1.00×) | 1.78× ahead | 1.33× ahead | n/a |
| \p{Script=Greek}+ /u | T1 | even (0.99×) | 1.54× ahead | even (0.91×) | n/a |
| \p{General_Category=Lu} /u | T1 | even (1.03×) | 1.59× ahead | even (0.98×) | n/a |
| [\p{L}--[a-z]] /v | T1 | even (1.00×) | 1.72× ahead | n/a | n/a |
| book: \p{L}+ /u | T1 | even (1.01×) | 1.98× ahead | 1.38× ahead | n/a |
| \p{Script=Greek}{3,} /v | T1 | even (0.97×) | 1.41× ahead | n/a | n/a |
| [\p{L}--[a-z]]{4} /v | T1 | even (1.00×) | 3.67× ahead | n/a | n/a |
| \b\p{Lu}{5}\b /v | T1 | even (1.00×) | 1.38× ahead | n/a | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v | T1 | even (1.00×) | 18.05× ahead | n/a | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v | T1 | even (1.00×) | 2.63× ahead | n/a | n/a |
| \p{RGI_Emoji}+ /v | T1 | even (1.00×) | 11.86× ahead | n/a | n/a |
| <(\w+)>.*?<\/\1> | T2 | 3.46× ahead | 1.30× behind | n/a | 1.41× behind / 2.46× ahead |
| (?=.*[a-z])(?=.*[A-Z]).{8,} | T2 | 8.98× ahead | 1.79× ahead | n/a | 1.35× ahead / 8.09× ahead |
| (?<=\$)\d+ | T2 | 2.12× ahead | even (0.92×) | n/a | 1.22× ahead / 2.29× ahead |
| book: \b(\w+) \1\b | T2 | 4.09× ahead | 1.38× behind | n/a | even (0.91×) / 3.35× ahead |

## Tables

Rounds: 10 interleaved; each cell: the best round (highest MB/s, lowest ns, µs or ms) and the min–max band over the rounds.

#### T0: findAll MB/s (allocating wrapper; V8 cold: new RegExp + first pass)

| Case | z-regex | V8 (warm) | V8 (cold) | Rust regex |
|---|---|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 18735.7 (15931.7–18735.7) | 2510.4 (2255.2–2510.4) | 2146.5 (1903.9–2146.5) | 24175.6 (16906.2–24175.6) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 97.8 (92.7–97.8) | 107.7 (101.9–107.7) | 73.6 (70.3–73.6) | 91.4 (88.4–91.4) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 46.0 (41.6–46.0) | n/a | n/a | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 60.5 (57.2–60.5) | n/a | n/a | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 2615.2 (2414.2–2615.2) | 1785.8 (1592.8–1785.8) | 227.9 (213.3–227.9) | 2588.7 (2488.9–2588.7) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 307.9 (292.5–307.9) | 250.6 (238.6–250.6) | 202.5 (110.1–202.5) | 113.7 (108.1–113.7) |
| email <sub>(z-regex: DFA)</sub> | 790.9 (768.5–790.9) | 105.7 (100.5–105.7) | 94.7 (71.3–94.7) | 1053.8 (990.2–1053.8) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 1286.3 (1203.9–1286.3) | 1571.3 (1459.5–1571.3) | 505.9 (194.9–505.9) | 1183.2 (1147.6–1183.2) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 193.8 (181.8–193.8) | 216.5 (210.3–216.5) | 170.0 (109.4–170.0) | 85.9 (83.3–85.9) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 82.3 (79.5–82.3) | 42.1 (39.7–42.1) | 38.4 (33.5–38.4) | 57.7 (56.5–57.7) |
| book: Darcy <sub>(z-regex: VM)</sub> | 11326.3 (9216.2–11326.3) | 12855.5 (10915.9–12855.5) | 4269.4 (3323.7–4269.4) | 22549.8 (20866.2–22549.8) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 514.3 (501.7–514.3) | 671.2 (650.7–671.2) | 134.0 (125.9–134.0) | 409.7 (395.9–409.7) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 1737.8 (1623.1–1737.8) | 696.8 (555.5–696.8) | 519.4 (459.8–519.4) | 2236.8 (2216.8–2236.8) |

#### T0: execAt MB/s (engine loop, no per-match allocation where the API allows)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 22333.9 (20873.3–22333.9) | 2536.4 (2424.7–2536.4) | 24533.3 (17256.3–24533.3) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 269.3 (257.9–269.3) | 120.4 (115.7–120.4) | 97.9 (92.2–97.9) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 66.9 (58.8–66.9) | n/a | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 107.1 (102.3–107.1) | n/a | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 5654.2 (5428.3–5654.2) | 1954.0 (1793.9–1954.0) | 2769.8 (2575.5–2769.8) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 500.0 (479.0–500.0) | 261.7 (249.3–261.7) | 115.7 (109.5–115.7) |
| email <sub>(z-regex: DFA)</sub> | 1031.8 (978.7–1031.8) | 106.6 (101.7–106.6) | 1069.2 (1005.2–1069.2) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 2264.5 (2207.4–2264.5) | 1621.7 (1498.5–1621.7) | 1737.1 (1606.3–1737.1) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 286.6 (277.8–286.6) | 230.5 (223.5–230.5) | 97.7 (94.3–97.7) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 110.5 (98.9–110.5) | 43.0 (42.2–43.0) | 70.3 (69.4–70.3) |
| book: Darcy <sub>(z-regex: VM)</sub> | 21231.6 (20541.9–21231.6) | 14536.2 (12632.3–14536.2) | 23558.2 (22509.4–23558.2) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 783.8 (759.6–783.8) | 749.4 (698.6–749.4) | 415.8 (399.8–415.8) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 2104.4 (2025.3–2104.4) | 696.2 (634.6–696.2) | 2787.0 (2755.2–2787.0) |

#### T0: z-regex iterator MB/s (Regex.iterator: every match, warm Scratch, no allocation)

| Case | z-regex |
|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 22478.5 (21070.4–22478.5) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 270.3 (260.2–270.3) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 66.9 (59.1–66.9) |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 107.2 (102.8–107.2) |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 5663.3 (5371.2–5663.3) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 506.2 (479.7–506.2) |
| email <sub>(z-regex: DFA)</sub> | 1032.6 (979.6–1032.6) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 2261.8 (2193.0–2261.8) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 287.2 (276.1–287.2) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 110.4 (98.4–110.4) |
| book: Darcy <sub>(z-regex: VM)</sub> | 21213.3 (20337.6–21213.3) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 783.8 (755.5–783.8) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 2102.8 (2031.9–2102.8) |

#### T0: ns per exec on a short input (< 64 B)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 20 (20–21) | 48 (48–52) | 16 (16–16) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 14 (14–15) | 39 (39–44) | 52 (52–55) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 76 (76–85) | n/a | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 48 (48–51) | n/a | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 20 (20–21) | 47 (47–50) | 49 (49–52) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 20 (20–21) | 49 (49–52) | 49 (49–52) |
| email <sub>(z-regex: DFA)</sub> | 51 (51–54) | 88 (88–92) | 55 (55–58) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 76 (76–80) | 66 (66–67) | 87 (87–91) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 76 (76–78) | 65 (65–68) | 87 (87–89) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 70 (70–76) | 44 (44–44) | 102 (102–104) |
| book: Darcy <sub>(z-regex: VM)</sub> | 20 (20–20) | 44 (44–46) | 15 (15–16) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 42 (42–47) | 42 (42–43) | 57 (57–63) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 180 (180–185) | 61 (61–63) | 128 (128–133) |

#### T0: µs per compile

| Case | z-regex | Rust regex |
|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 1.22 (1.22–1.29) | 1.85 (1.85–2.71) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 0.96 (0.96–1.05) | 5.16 (5.16–5.52) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 0.92 (0.92–0.96) | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 6.18 (6.18–6.46) | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 1.63 (1.63–1.69) | 122.83 (122.83–126.92) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 1.64 (1.64–1.72) | 122.20 (122.20–126.95) |
| email <sub>(z-regex: DFA)</sub> | 9.13 (9.13–9.45) | 13.50 (13.50–14.82) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 3.54 (3.54–3.67) | 126.47 (126.47–132.14) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 3.54 (3.54–3.62) | 126.82 (126.82–129.45) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 6.47 (6.47–6.62) | 8.64 (8.64–9.27) |
| book: Darcy <sub>(z-regex: VM)</sub> | 1.17 (1.17–1.21) | 1.66 (1.66–1.92) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 3.63 (3.63–3.73) | 6.51 (6.51–7.15) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 19.99 (19.99–20.60) | 17.85 (17.85–19.12) |

#### T0: bytes per compiled pattern

| Case | z-regex |
|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 185 (185–185) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 135 (135–135) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 135 (135–135) |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 71 (71–71) |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 1349 (1349–1349) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 1349 (1349–1349) |
| email <sub>(z-regex: DFA)</sub> | 2181 (2181–2181) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 2621 (2621–2621) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 2621 (2621–2621) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 2393 (2393–2393) |
| book: Darcy <sub>(z-regex: VM)</sub> | 185 (185–185) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 1192 (1192–1192) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 4106 (4106–4106) |

#### T1: findAll MB/s (allocating wrapper; V8 cold: new RegExp + first pass)

| Case | z-regex | V8 (warm) | V8 (cold) | Rust regex |
|---|---|---|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 82.8 (81.3–82.8) | 77.4 (72.8–77.4) | 58.5 (49.1–58.5) | 108.3 (101.2–108.3) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 253.1 (243.5–253.1) | 201.6 (191.7–201.6) | 99.5 (91.5–99.5) | 342.5 (320.7–342.5) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 160.2 (152.3–160.2) | 147.8 (140.3–147.8) | 83.5 (80.2–83.5) | 242.9 (232.9–242.9) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 42.0 (40.5–42.0) | 49.6 (47.4–49.6) | 37.5 (35.8–37.5) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 62.7 (60.0–62.7) | 56.4 (55.8–56.4) | 42.2 (35.2–42.2) | 82.4 (78.0–82.4) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 249.0 (243.6–249.0) | 214.7 (202.8–214.7) | 98.0 (90.3–98.0) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 162.1 (154.4–162.1) | 66.1 (65.3–66.1) | 55.3 (46.0–55.3) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 444.5 (435.5–444.5) | 334.1 (319.9–334.1) | 273.2 (259.6–273.2) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 349.7 (337.2–349.7) | 19.4 (19.2–19.4) | 18.6 (18.4–18.6) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 472.4 (460.4–472.4) | 181.1 (176.9–181.1) | 156.6 (151.6–156.6) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 272.6 (261.0–272.6) | 37.8 (36.9–37.8) | 13.8 (12.9–13.8) | n/a |

#### T1: execAt MB/s (engine loop, no per-match allocation where the API allows)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 146.1 (143.8–146.1) | 82.2 (78.4–82.2) | 109.5 (105.1–109.5) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 319.5 (303.8–319.5) | 206.9 (198.7–206.9) | 350.2 (327.7–350.2) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 254.1 (243.9–254.1) | 160.3 (153.2–160.3) | 259.4 (246.1–259.4) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 96.0 (92.2–96.0) | 55.9 (53.7–55.9) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 119.3 (109.9–119.3) | 60.4 (59.4–60.4) | 86.3 (79.3–86.3) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 310.6 (300.5–310.6) | 219.8 (212.9–219.8) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 248.2 (239.1–248.2) | 67.7 (66.3–67.7) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 462.7 (445.4–462.7) | 335.5 (326.0–335.5) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 350.0 (340.9–350.0) | 19.4 (19.2–19.4) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 475.2 (461.4–475.2) | 181.0 (176.3–181.0) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 453.0 (441.6–453.0) | 38.2 (37.9–38.2) | n/a |

#### T1: z-regex iterator MB/s (Regex.iterator: every match, warm Scratch, no allocation)

| Case | z-regex |
|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 146.8 (144.0–146.8) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 323.1 (306.8–323.1) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 255.6 (244.3–255.6) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 95.8 (92.9–95.8) |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 119.7 (111.5–119.7) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 314.6 (304.5–314.6) |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 248.1 (241.7–248.1) |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 464.6 (446.4–464.6) |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 350.0 (337.6–350.0) |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 473.4 (454.4–473.4) |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 453.9 (442.4–453.9) |

#### T1: ns per exec on a short input (< 64 B)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 45 (45–46) | 78 (78–82) | 65 (65–68) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 49 (49–50) | 77 (77–81) | 68 (68–71) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 31 (31–33) | 53 (53–56) | 37 (37–39) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 31 (31–33) | 80 (80–85) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 28 (28–29) | 36 (36–39) | 49 (49–51) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 48 (48–49) | 73 (73–75) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 44 (44–46) | 119 (119–123) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 40 (40–45) | 47 (47–49) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 52 (52–54) | 236 (236–238) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 93 (93–96) | 54 (54–58) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 39 (39–41) | 209 (209–210) | n/a |

#### T1: µs per compile

| Case | z-regex | Rust regex |
|---|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 29.05 (29.05–29.77) | 221.22 (221.22–228.73) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 4.58 (4.58–4.82) | 36.63 (36.63–38.45) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 28.87 (28.87–30.43) | 129.68 (129.68–137.82) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 32.96 (32.96–34.17) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 29.17 (29.17–30.18) | 221.07 (221.07–231.51) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 6.31 (6.31–6.50) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 101.07 (101.07–105.67) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 174.17 (174.17–179.82) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 44.57 (44.57–48.38) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 151.96 (151.96–163.83) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 3369.72 (3369.72–3483.56) | n/a |

#### T1: bytes per compiled pattern

| Case | z-regex |
|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 26708 (26708–26708) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 5972 (5972–5972) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 25727 (25727–25727) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 32106 (32106–32106) |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 26708 (26708–26708) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 6079 (6079–6079) |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 32265 (32265–32265) |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 28442 (28442–28442) |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 36104 (36104–36104) |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 56904 (56904–56904) |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 137537 (137537–137537) |

#### T2: findAll MB/s (allocating wrapper; V8 cold: new RegExp + first pass)

| Case | z-regex | V8 (warm) | V8 (cold) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 151.5 (148.0–151.5) | 278.8 (263.4–278.8) | 159.6 (106.2–159.6) | 298.4 (280.0–298.4) | 89.8 (85.3–89.8) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 92.9 (90.9–92.9) | 63.3 (62.1–63.3) | 55.6 (47.1–55.6) | 84.7 (81.7–84.7) | 14.3 (14.0–14.3) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 791.6 (768.6–791.6) | 1410.8 (1264.7–1410.8) | 456.6 (190.3–456.6) | 1146.8 (1080.9–1146.8) | 610.2 (579.8–610.2) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 127.6 (126.9–127.6) | 174.4 (169.8–174.4) | 165.1 (155.2–165.1) | 136.1 (131.1–136.1) | 38.1 (33.8–38.1) |

#### T2: execAt MB/s (engine loop, no per-match allocation where the API allows)

| Case | z-regex | V8 (warm) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 222.4 (209.5–222.4) | 290.0 (275.1–290.0) | 313.7 (294.6–313.7) | 90.3 (85.9–90.3) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 116.3 (93.4–116.3) | 64.9 (63.0–64.9) | 86.0 (82.4–86.0) | 14.4 (14.0–14.4) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 1424.9 (1359.8–1424.9) | 1552.6 (1407.5–1552.6) | 1171.9 (1099.3–1171.9) | 621.3 (602.0–621.3) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 127.7 (126.2–127.7) | 175.7 (171.2–175.7) | 140.3 (131.3–140.3) | 38.1 (33.8–38.1) |

#### T2: z-regex iterator MB/s (Regex.iterator: every match, warm Scratch, no allocation)

| Case | z-regex |
|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 222.1 (211.4–222.1) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 117.2 (114.8–117.2) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 1424.3 (1360.7–1424.3) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 127.6 (126.6–127.6) |

#### T2: ns per exec on a short input (< 64 B)

| Case | z-regex | V8 (warm) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 67 (67–69) | 39 (39–41) | 43 (43–46) | 132 (132–137) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 59 (59–63) | 67 (67–70) | 51 (51–54) | 227 (227–232) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 48 (48–50) | 36 (36–40) | 36 (36–40) | 75 (75–78) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 69 (69–70) | 50 (50–53) | 45 (45–50) | 91 (91–95) |

#### T2: µs per compile

| Case | z-regex | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 13.09 (13.09–13.68) | 6.18 (6.18–6.47) | 0.59 (0.59–0.62) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 21.85 (21.85–22.09) | 5.17 (5.17–5.29) | 0.80 (0.80–0.84) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 7.26 (7.26–7.37) | 3.19 (3.19–7.26) | 0.41 (0.41–0.54) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 10.71 (10.71–11.02) | 5.58 (5.58–5.82) | 0.53 (0.53–0.56) |

#### T2: bytes per compiled pattern

| Case | z-regex | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 156 (156–156) | 1232 (1232–1232) | 184 (184–184) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 1928 (1928–1928) | 930 (930–930) | 247 (247–247) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 782 (782–782) | 650 (650–650) | 172 (172–172) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 111 (111–111) | 1168 (1168–1168) | 176 (176–176) |

#### Adversarial: ms until the engine answers or gives up (best round; outcome)

| Case | n | z-regex | V8 (warm) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|---|
| (a+)+b on a^n c | 20 | 0.004 (no match) | 108.158 (no match) | 0.003 (no match) | 0.002 (no match) |
| (a+)+b on a^n c | 25 | 0.004 (no match) | 3406.874 (no match) | 0.004 (no match) | 0.002 (no match) |
| (a+)+b on a^n c | 30 | 0.004 (no match) | 5001.000 (timeout (> 5 s, killed)) | 0.004 (no match) | 0.002 (no match) |
| (a+)+b on a^n c | 40 | 0.004 (no match) | 5002.000 (timeout (> 5 s, killed)) | 0.004 (no match) | 0.002 (no match) |
| (a+)+b on a^n cb | 20 | 0.004 (no match) | 106.575 (no match) | 8.098 (no match) | 75.128 (no match) |
| (a+)+b on a^n cb | 25 | 0.004 (no match) | 3401.760 (no match) | 19.372 (match limit) | 143.524 (match limit) |
| (a+)+b on a^n cb | 30 | 0.004 (no match) | 5001.000 (timeout (> 5 s, killed)) | 19.337 (match limit) | 143.321 (match limit) |
| (a+)+b on a^n cb | 40 | 0.004 (no match) | 5001.000 (timeout (> 5 s, killed)) | 19.272 (match limit) | 145.149 (match limit) |
| (?=(a+)+b) on a^n c | 20 | 9.635 (StepLimitExceeded) | 107.832 (no match) | 0.004 (no match) | 0.002 (no match) |
| (?=(a+)+b) on a^n c | 25 | 9.874 (StepLimitExceeded) | 3399.661 (no match) | 0.003 (no match) | 0.002 (no match) |
| (?=(a+)+b) on a^n c | 30 | 9.842 (StepLimitExceeded) | 5006.000 (timeout (> 5 s, killed)) | 0.004 (no match) | 0.002 (no match) |
| (?=(a+)+b) on a^n c | 40 | 9.882 (StepLimitExceeded) | 5002.000 (timeout (> 5 s, killed)) | 0.004 (no match) | 0.002 (no match) |

#### z-regex 0.9.5 against z-regex 0.9.4, same rounds (best round; ratio > 1: better now)

| Case | Tier | execAt MB/s now | 0.9.4 | ratio | findAll MB/s now | 0.9.4 | ratio | ns short now | 0.9.4 | ratio |
|---|---|---|---|---|---|---|---|---|---|---|
| literal hello | T0 | 22333.9 | 23412.6 | 0.95 | 18735.7 | 18619.5 | 1.01 | 20 | 21 | 1.01 |
| [a-z]+ | T0 | 269.3 | 271.6 | 0.99 | 97.8 | 96.4 | 1.01 | 14 | 14 | 1.01 |
| [a-z]+ (z-regex: generic VM, no fast path) | T0 | 66.9 | 62.5 | 1.07 | 46.0 | 45.3 | 1.02 | 76 | 80 | 1.05 |
| [a-z]+ (z-regex: backtracker) | T0 | 107.1 | 67.1 | 1.60 | 60.5 | 45.0 | 1.34 | 48 | 84 | 1.75 |
| \d{3}-\d{4} (sparse) | T0 | 5654.2 | 5665.9 | 1.00 | 2615.2 | 2406.0 | 1.09 | 20 | 20 | 1.00 |
| \d{3}-\d{4} (dense) | T0 | 500.0 | 503.9 | 0.99 | 307.9 | 310.6 | 0.99 | 20 | 20 | 1.00 |
| email | T0 | 1031.8 | 1036.8 | 1.00 | 790.9 | 778.9 | 1.02 | 51 | 50 | 0.98 |
| (\d{3})-(\d{4}) (sparse) | T0 | 2264.5 | 2264.4 | 1.00 | 1286.3 | 1289.4 | 1.00 | 76 | 76 | 1.00 |
| (\d{3})-(\d{4}) (dense) | T0 | 286.6 | 286.5 | 1.00 | 193.8 | 192.2 | 1.01 | 76 | 76 | 1.00 |
| (?:(a)\|b)*c | T0 | 110.5 | 110.4 | 1.00 | 82.3 | 82.0 | 1.00 | 70 | 76 | 1.09 |
| book: Darcy | T0 | 21231.6 | 21382.0 | 0.99 | 11326.3 | 12540.2 | 0.90 | 20 | 20 | 1.00 |
| book: [A-Z][a-z]+ | T0 | 783.8 | 785.8 | 1.00 | 514.3 | 516.7 | 1.00 | 42 | 42 | 1.00 |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) | T0 | 2104.4 | 2114.3 | 1.00 | 1737.8 | 1578.9 | 1.10 | 180 | 180 | 1.00 |
| \p{L}+ /u | T1 | 146.1 | 146.3 | 1.00 | 82.8 | 82.0 | 1.01 | 45 | 45 | 1.00 |
| \p{Script=Greek}+ /u | T1 | 319.5 | 321.3 | 0.99 | 253.1 | 248.7 | 1.02 | 49 | 49 | 1.00 |
| \p{General_Category=Lu} /u | T1 | 254.1 | 247.6 | 1.03 | 160.2 | 154.9 | 1.03 | 31 | 33 | 1.04 |
| [\p{L}--[a-z]] /v | T1 | 96.0 | 96.3 | 1.00 | 42.0 | 41.7 | 1.01 | 31 | 31 | 1.01 |
| book: \p{L}+ /u | T1 | 119.3 | 118.0 | 1.01 | 62.7 | 60.9 | 1.03 | 28 | 28 | 1.01 |
| \p{Script=Greek}{3,} /v | T1 | 310.6 | 318.9 | 0.97 | 249.0 | 247.6 | 1.01 | 48 | 47 | 1.00 |
| [\p{L}--[a-z]]{4} /v | T1 | 248.2 | 249.2 | 1.00 | 162.1 | 161.5 | 1.00 | 44 | 44 | 1.00 |
| \b\p{Lu}{5}\b /v | T1 | 462.7 | 462.4 | 1.00 | 444.5 | 447.2 | 0.99 | 40 | 40 | 1.00 |
| [\p{L}\p{N}_]+\u{1F600} /v | T1 | 350.0 | 350.0 | 1.00 | 349.7 | 350.4 | 1.00 | 52 | 51 | 0.99 |
| (\p{Lu})(\p{Ll}+)\.$ /v | T1 | 475.2 | 474.1 | 1.00 | 472.4 | 471.3 | 1.00 | 93 | 93 | 1.00 |
| \p{RGI_Emoji}+ /v | T1 | 453.0 | 451.3 | 1.00 | 272.6 | 274.6 | 0.99 | 39 | 39 | 0.99 |
| <(\w+)>.*?<\/\1> | T2 | 222.4 | 64.2 | 3.46 | 151.5 | 56.2 | 2.70 | 67 | 182 | 2.72 |
| (?=.*[a-z])(?=.*[A-Z]).{8,} | T2 | 116.3 | 12.9 | 8.98 | 92.9 | 12.5 | 7.42 | 59 | 216 | 3.64 |
| (?<=\$)\d+ | T2 | 1424.9 | 673.4 | 2.12 | 791.6 | 481.8 | 1.64 | 48 | 120 | 2.48 |
| book: \b(\w+) \1\b | T2 | 127.7 | 31.2 | 4.09 | 127.6 | 31.2 | 4.09 | 69 | 132 | 1.91 |

| Adversarial | n | now | 0.9.4 |
|---|---|---|---|
| (a+)+b on a^n c | 20 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n c | 25 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n c | 30 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n c | 40 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 20 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 25 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 30 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 40 | 0.004 (no match) | 0.001 (no match) |
| (?=(a+)+b) on a^n c | 20 | 9.635 (StepLimitExceeded) | 12.991 (StepLimitExceeded) |
| (?=(a+)+b) on a^n c | 25 | 9.874 (StepLimitExceeded) | 12.989 (StepLimitExceeded) |
| (?=(a+)+b) on a^n c | 30 | 9.842 (StepLimitExceeded) | 13.179 (StepLimitExceeded) |
| (?=(a+)+b) on a^n c | 40 | 9.882 (StepLimitExceeded) | 13.071 (StepLimitExceeded) |

Match counts: identical across every engine that runs a case.

## Interpretation

V8's exec loop allocates JavaScript match arrays; z-regex uses caller-owned
slots and a reusable `Scratch`. `findAll` includes convenience-wrapper allocation.
Rust `regex` does not implement ECMAScript `v` or T2 features, so those cells
are not direct competitors. PCRE2 JIT and interpreter are separate modes.
A T2 step-limit outcome bounds the work but is not a successful match answer.
