# Benchmarks: z-regex against V8, Rust regex and PCRE2

**v0.9.3: AOT & SIMD performance wave (no JIT).** This publication measures
v0.9.3 against v0.9.2 (same Zig 0.17.0 compiler, same interleaved rounds),
Rust `regex` 1.13.1, V8 `14.6.202.34-node.24` and PCRE2 `10.49` (JIT and interpreter).
The public Zig API (19 root declarations) and 40-symbol C ABI are unchanged.

All three Zig 0.17 upgrade gaps documented in v0.9.1 (`literal hello`,
`book: Darcy`, and `\b\p{Lu}{5}\b /v`) are now closed and surpassed:
`literal hello` reaches **23,428.5 MB/s** (`1.60×` over v0.9.2, `+35.8%` over
v0.9.0 / Zig 0.16), `book: Darcy` reaches **21,068.5 MB/s** (`1.48×` over
v0.9.2, `+25.6%` over v0.9.0 / Zig 0.16), and `\b\p{Lu}{5}\b /v` reaches
**464.6 MB/s** (`1.67×` over v0.9.2, `42 ns` short).

## Setup

Aggregated `2026-12-04T19:13:48.921Z`; 10 complete, interleaved rounds.

| Item | Configuration |
|---|---|
| CPU | Intel(R) Core(TM) i3-10100F CPU @ 3.60GHz; 4 physical cores, 8 logical CPUs, SMT 2 threads/core |
| Frequency scaling | intel_pstate; governor powersave; configuration unchanged during measurement |
| RAM | 31.18 GiB usable reported memory (33,483,886,592 bytes) |
| OS | Fedora Linux 44 (Workstation Edition); kernel 7.3.6-200.fc44.x86_64 |
| Execution | CPU affinity 0-7; no explicit core pinning; container marker present: false |
| z-regex | 0.9.3, Zig 0.17.0, ReleaseFast, x86_64_v3 (AVX2) |
| Baseline | 0.9.2, tag v0.9.2 (`7557c09`), Zig 0.17.0, ReleaseFast, x86_64_v3 |
| V8 | 14.6.202.34-node.24, Node v26.5.0 |
| Rust regex | 1.13.1; rustc 1.100.0 (0ef1bc386 2026-11-09) (Fedora 1.100.0-1.fc44); release, LTO |
| PCRE2 | 10.49; 8-bit library, JIT and interpreter |
| C compiler | cc (GCC) 16.2.1 20261029 (Red Hat 16.2.1-3) |

The full metadata, binary SHA-256 values and corpus SHA-256 values are in
[`bench/results.json`](../bench/results.json). The benchmark binary reports
`0.9.3`; it was built from the release working tree before the release commit.
Pinned Zig 0.16 competitors (`zig-regex` and `zoptia0regex`) are omitted on this
Zig 0.17-only host (see the v0.9.1 publication for their historical numbers).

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

| Case | Tier | vs v0.9.2 | vs V8 (warm) | vs Rust regex | vs PCRE2 (JIT / interp.) |
|---|---|---|---|---|---|
| literal hello | T0 | 1.60× ahead | 9.17× ahead | even (0.98×) | n/a |
| [a-z]+ | T0 | even (0.98×) | 2.17× ahead | 2.73× ahead | n/a |
| [a-z]+ (z-regex: generic VM, no fast path) | T0 | even (1.08×) | n/a | n/a | n/a |
| [a-z]+ (z-regex: backtracker) | T0 | 1.51× ahead | n/a | n/a | n/a |
| \d{3}-\d{4} (sparse) | T0 | 4.67× ahead | 2.90× ahead | 2.04× ahead | n/a |
| \d{3}-\d{4} (dense) | T0 | 1.54× behind | 1.89× ahead | 4.37× ahead | n/a |
| email | T0 | even (1.09×) | 9.47× ahead | even (0.97×) | n/a |
| (\d{3})-(\d{4}) (sparse) | T0 | 4.49× ahead | 1.37× ahead | 1.29× ahead | n/a |
| (\d{3})-(\d{4}) (dense) | T0 | 2.38× ahead | 1.24× ahead | 2.95× ahead | n/a |
| (?:(a)\|b)*c | T0 | 3.61× ahead | 2.48× ahead | 1.53× ahead | n/a |
| book: Darcy | T0 | 1.48× ahead | 1.51× ahead | even (0.90×) | n/a |
| book: [A-Z][a-z]+ | T0 | even (0.96×) | even (1.04×) | 1.89× ahead | n/a |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) | T0 | 1.83× ahead | 3.03× ahead | 1.33× behind | n/a |
| \p{L}+ /u | T1 | 1.38× ahead | 1.78× ahead | 1.32× ahead | n/a |
| \p{Script=Greek}+ /u | T1 | 1.36× ahead | 1.56× ahead | even (0.94×) | n/a |
| \p{General_Category=Lu} /u | T1 | 1.39× ahead | 1.60× ahead | even (1.00×) | n/a |
| [\p{L}--[a-z]] /v | T1 | 1.34× ahead | 1.74× ahead | n/a | n/a |
| book: \p{L}+ /u | T1 | even (1.05×) | 2.02× ahead | 1.42× ahead | n/a |
| \p{Script=Greek}{3,} /v | T1 | 1.29× ahead | 1.45× ahead | n/a | n/a |
| [\p{L}--[a-z]]{4} /v | T1 | 1.61× ahead | 3.71× ahead | n/a | n/a |
| \b\p{Lu}{5}\b /v | T1 | 1.67× ahead | 1.38× ahead | n/a | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v | T1 | 1.50× ahead | 18.21× ahead | n/a | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v | T1 | 1.66× ahead | 2.62× ahead | n/a | n/a |
| \p{RGI_Emoji}+ /v | T1 | even (1.00×) | 42.25× behind | n/a | n/a |
| <(\w+)>.*?<\/\1> | T2 | 1.42× ahead | 4.48× behind | n/a | 4.91× behind / 1.41× behind |
| (?=.*[a-z])(?=.*[A-Z]).{8,} | T2 | even (0.96×) | 5.74× behind | n/a | 7.59× behind / 1.27× behind |
| (?<=\$)\d+ | T2 | 27.41× ahead | 2.37× behind | n/a | 1.79× behind / even (1.06×) |
| book: \b(\w+) \1\b | T2 | 1.92× ahead | 5.63× behind | n/a | 4.53× behind / 1.23× behind |

## Notable trade-off

- `\d{3}-\d{4}` (dense digits): anchoring Shift-And with `memchr('-')`
  accelerates the sparse corpus **4.67×** (`1,209 → 5,649 MB/s`, `2.04×` ahead of
  Rust `regex`), while dense synthetic digits (a `'-'` every ~10 bytes) drop from
  `776.5 → 503.9 MB/s` — still **4.37× ahead of Rust `regex`** (`115.2 MB/s`) and
  **1.89× ahead of V8 warm** (`267.0 MB/s`).

## Reproduction

```sh
node bench/compare/gen_corpus.mjs zig-out/xbench/corpus
bash bench/compare/fetch_book.sh zig-out/xbench/corpus
zig build xbench -Doptimize=ReleaseFast -Dcpu=x86_64_v3
# Build v0.9.2 into zig-out/xbench/bin/zregex_base_xbench, plus rust_xbench and pcre2_xbench.
XBENCH_ENGINES=zregex,zregex_base,rust,v8,v8_cold,pcre2 node bench/compare/run.mjs 10
XBENCH_BASE_ZIG=0.17.0 node bench/compare/analyze.mjs
```

## Results

“n/a” means the engine does not run that case; “unsupported” means it rejects
the pattern.

Rounds: 10 interleaved; each cell: the best round (highest MB/s, lowest ns, µs or ms) and the min–max band over the rounds.

#### T0: findAll MB/s (allocating wrapper; V8 cold: new RegExp + first pass)

| Case | z-regex | V8 (warm) | V8 (cold) | Rust regex |
|---|---|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 19085.8 (16525.4–19085.8) | 2504.0 (1954.8–2504.0) | 2124.7 (1993.5–2124.7) | 23679.3 (17519.0–23679.3) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 97.1 (89.6–97.1) | 107.7 (82.1–107.7) | 94.4 (65.4–94.4) | 90.9 (73.3–90.9) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 45.0 (39.1–45.0) | n/a | n/a | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 45.0 (39.9–45.0) | n/a | n/a | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 2633.6 (2259.2–2633.6) | 1780.4 (1198.1–1780.4) | 222.2 (163.3–222.2) | 2580.4 (2130.2–2580.4) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 315.0 (274.7–315.0) | 253.3 (173.0–253.3) | 205.4 (102.0–205.4) | 113.5 (90.2–113.5) |
| email <sub>(z-regex: DFA)</sub> | 781.6 (710.2–781.6) | 109.2 (91.4–109.2) | 93.7 (67.3–93.7) | 1047.8 (966.8–1047.8) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 1427.4 (1226.6–1427.4) | 1540.6 (1305.9–1540.6) | 204.6 (186.7–204.6) | 1188.7 (1011.5–1188.7) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 194.3 (171.5–194.3) | 216.5 (155.7–216.5) | 141.8 (101.4–141.8) | 85.5 (77.3–85.5) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 79.1 (72.3–79.1) | 41.7 (37.3–41.7) | 38.7 (26.9–38.7) | 57.4 (51.6–57.4) |
| book: Darcy <sub>(z-regex: VM)</sub> | 11386.0 (9126.5–11386.0) | 12492.8 (2700.8–12492.8) | 4208.8 (2349.4–4208.8) | 22115.4 (15424.0–22115.4) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 514.2 (481.9–514.2) | 669.7 (318.4–669.7) | 298.4 (99.1–298.4) | 402.2 (376.2–402.2) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 1551.0 (1231.4–1551.0) | 692.7 (471.7–692.7) | 502.4 (423.7–502.4) | 2230.7 (1710.5–2230.7) |

#### T0: execAt MB/s (engine loop, no per-match allocation where the API allows)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 23428.5 (21493.4–23428.5) | 2555.5 (2015.9–2555.5) | 23934.9 (17343.6–23934.9) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 265.6 (243.0–265.6) | 122.4 (78.7–122.4) | 97.2 (61.8–97.2) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 66.7 (60.4–66.7) | n/a | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 67.3 (55.2–67.3) | n/a | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 5649.2 (5459.7–5649.2) | 1947.3 (1713.7–1947.3) | 2768.2 (2459.8–2768.2) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 503.9 (457.2–503.9) | 267.0 (189.2–267.0) | 115.2 (83.9–115.2) |
| email <sub>(z-regex: DFA)</sub> | 1032.6 (941.2–1032.6) | 109.1 (93.0–109.1) | 1067.4 (981.4–1067.4) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 2228.1 (2004.0–2228.1) | 1621.3 (1403.7–1621.3) | 1729.5 (1533.6–1729.5) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 286.2 (258.4–286.2) | 230.9 (131.4–230.9) | 97.0 (86.1–97.0) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 106.7 (98.7–106.7) | 42.9 (29.9–42.9) | 69.6 (64.3–69.6) |
| book: Darcy <sub>(z-regex: VM)</sub> | 21068.5 (19448.8–21068.5) | 13992.3 (5033.0–13992.3) | 23322.1 (21720.7–23322.1) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 779.4 (602.6–779.4) | 746.2 (352.2–746.2) | 412.2 (371.7–412.2) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 2092.7 (1459.9–2092.7) | 690.0 (608.6–690.0) | 2781.2 (2243.6–2781.2) |

#### T0: z-regex iterator MB/s (Regex.iterator: every match, warm Scratch, no allocation)

| Case | z-regex |
|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 23537.7 (19578.3–23537.7) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 270.6 (253.9–270.6) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 65.9 (59.0–65.9) |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 67.1 (57.1–67.1) |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 5659.3 (4303.3–5659.3) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 511.3 (412.5–511.3) |
| email <sub>(z-regex: DFA)</sub> | 1032.7 (971.1–1032.7) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 2225.8 (2027.6–2225.8) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 286.6 (251.5–286.6) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 106.4 (97.9–106.4) |
| book: Darcy <sub>(z-regex: VM)</sub> | 21010.2 (19825.4–21010.2) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 784.1 (711.6–784.1) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 2090.1 (1970.4–2090.1) |

#### T0: ns per exec on a short input (< 64 B)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 21 (21–23) | 48 (48–59) | 16 (16–19) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 15 (15–16) | 39 (39–53) | 53 (53–60) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 76 (76–86) | n/a | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 85 (85–99) | n/a | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 21 (21–22) | 47 (47–58) | 50 (50–55) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 21 (21–30) | 47 (47–60) | 50 (50–74) |
| email <sub>(z-regex: DFA)</sub> | 51 (51–59) | 88 (88–104) | 55 (55–59) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 77 (77–83) | 66 (66–76) | 87 (87–97) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 76 (76–84) | 67 (67–102) | 87 (87–96) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 74 (74–79) | 44 (44–55) | 102 (102–111) |
| book: Darcy <sub>(z-regex: VM)</sub> | 20 (20–22) | 45 (45–95) | 15 (15–16) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 42 (42–47) | 42 (42–80) | 58 (58–64) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 179 (179–197) | 62 (62–71) | 129 (129–140) |

#### T0: µs per compile

| Case | z-regex | Rust regex |
|---|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 1.23 (1.23–1.28) | 1.84 (1.84–1.93) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 0.95 (0.95–1.03) | 5.26 (5.26–7.46) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 0.95 (0.95–0.97) | n/a |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 0.77 (0.77–0.97) | n/a |
| \d{3}-\d{4} (sparse) <sub>(z-regex: VM)</sub> | 1.63 (1.63–1.71) | 123.33 (123.33–152.83) |
| \d{3}-\d{4} (dense) <sub>(z-regex: VM)</sub> | 1.63 (1.63–1.72) | 123.04 (123.04–132.80) |
| email <sub>(z-regex: DFA)</sub> | 9.08 (9.08–9.66) | 13.67 (13.67–14.54) |
| (\d{3})-(\d{4}) (sparse) <sub>(z-regex: tagged VM)</sub> | 3.52 (3.52–3.73) | 126.96 (126.96–146.34) |
| (\d{3})-(\d{4}) (dense) <sub>(z-regex: tagged VM)</sub> | 3.53 (3.53–3.72) | 127.36 (127.36–162.94) |
| (?:(a)\|b)*c <sub>(z-regex: DFA, tagged VM)</sub> | 6.36 (6.36–6.78) | 8.85 (8.85–9.49) |
| book: Darcy <sub>(z-regex: VM)</sub> | 1.19 (1.19–1.26) | 1.75 (1.75–2.66) |
| book: [A-Z][a-z]+ <sub>(z-regex: DFA)</sub> | 3.55 (3.55–3.77) | 6.51 (6.51–6.92) |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) <sub>(z-regex: DFA, tagged VM)</sub> | 18.91 (18.91–20.36) | 18.14 (18.14–19.93) |

#### T0: bytes per compiled pattern

| Case | z-regex |
|---|---|
| literal hello <sub>(z-regex: VM)</sub> | 185 (185–185) |
| [a-z]+ <sub>(z-regex: VM)</sub> | 135 (135–135) |
| [a-z]+ (z-regex: generic VM, no fast path) <sub>(z-regex: VM)</sub> | 135 (135–135) |
| [a-z]+ (z-regex: backtracker) <sub>(z-regex: backtracker)</sub> | 31 (31–31) |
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
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 81.0 (74.1–81.0) | 75.7 (66.5–75.7) | 50.9 (46.5–50.9) | 108.9 (93.7–108.9) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 251.5 (227.4–251.5) | 202.3 (174.4–202.3) | 99.0 (88.2–99.0) | 342.6 (270.6–342.6) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 158.7 (144.9–158.7) | 150.0 (131.5–150.0) | 110.2 (75.6–110.2) | 244.7 (198.5–244.7) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 41.3 (38.3–41.3) | 49.5 (42.3–49.5) | 42.6 (33.7–42.6) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 61.5 (57.4–61.5) | 56.1 (49.9–56.1) | 43.2 (32.7–43.2) | 82.5 (73.0–82.5) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 241.5 (218.3–241.5) | 210.5 (151.8–210.5) | 99.8 (77.1–99.8) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 164.1 (150.3–164.1) | 65.4 (58.8–65.4) | 54.9 (43.2–54.9) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 446.2 (416.2–446.2) | 331.7 (268.5–331.7) | 274.5 (215.0–274.5) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 346.4 (327.0–346.4) | 19.2 (17.2–19.2) | 18.6 (16.5–18.6) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 464.4 (429.1–464.4) | 180.8 (164.6–180.8) | 156.0 (142.6–156.0) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 0.9 (0.8–0.9) | 37.5 (32.9–37.5) | 13.6 (11.8–13.6) | n/a |

#### T1: execAt MB/s (engine loop, no per-match allocation where the API allows)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 146.9 (130.4–146.9) | 82.5 (71.2–82.5) | 111.1 (95.9–111.1) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 324.7 (294.2–324.7) | 208.8 (188.7–208.8) | 347.1 (312.1–347.1) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 257.2 (243.5–257.2) | 161.0 (142.7–161.0) | 257.1 (219.9–257.1) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 97.4 (88.3–97.4) | 55.9 (48.4–55.9) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 120.9 (108.5–120.9) | 60.0 (50.9–60.0) | 84.9 (76.2–84.9) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 316.4 (290.4–316.4) | 219.0 (158.0–219.0) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 248.7 (232.7–248.7) | 67.1 (56.7–67.1) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 464.6 (429.7–464.6) | 336.2 (276.6–336.2) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 349.9 (251.6–349.9) | 19.2 (16.6–19.2) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 474.8 (430.5–474.8) | 181.2 (164.5–181.2) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 0.9 (0.8–0.9) | 38.1 (34.5–38.1) | n/a |

#### T1: z-regex iterator MB/s (Regex.iterator: every match, warm Scratch, no allocation)

| Case | z-regex |
|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 145.7 (128.2–145.7) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 318.7 (283.6–318.7) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 254.9 (233.2–254.9) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 96.4 (87.7–96.4) |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 120.9 (108.8–120.9) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 315.4 (289.3–315.4) |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 246.8 (224.8–246.8) |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 463.8 (425.9–463.8) |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 350.1 (320.6–350.1) |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 476.4 (438.9–476.4) |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 0.9 (0.8–0.9) |

#### T1: ns per exec on a short input (< 64 B)

| Case | z-regex | V8 (warm) | Rust regex |
|---|---|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 45 (45–48) | 78 (78–87) | 66 (66–75) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 49 (49–54) | 77 (77–88) | 68 (68–87) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 31 (31–33) | 53 (53–84) | 37 (37–44) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 31 (31–33) | 81 (81–91) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 27 (27–31) | 36 (36–69) | 49 (49–59) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 48 (48–57) | 74 (74–85) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 44 (44–48) | 120 (120–142) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 42 (42–46) | 46 (46–57) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 51 (51–55) | 237 (237–277) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 95 (95–103) | 54 (54–65) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 10994 (10994–12781) | 210 (210–235) | n/a |

#### T1: µs per compile

| Case | z-regex | Rust regex |
|---|---|---|
| \p{L}+ /u <sub>(z-regex: DFA)</sub> | 29.44 (29.44–32.04) | 220.50 (220.50–253.45) |
| \p{Script=Greek}+ /u <sub>(z-regex: DFA)</sub> | 4.58 (4.58–4.80) | 37.27 (37.27–50.64) |
| \p{General_Category=Lu} /u <sub>(z-regex: DFA)</sub> | 29.20 (29.20–30.90) | 131.24 (131.24–173.75) |
| [\p{L}--[a-z]] /v <sub>(z-regex: DFA)</sub> | 32.87 (32.87–35.56) | n/a |
| book: \p{L}+ /u <sub>(z-regex: DFA)</sub> | 29.36 (29.36–30.95) | 222.21 (222.21–243.78) |
| \p{Script=Greek}{3,} /v <sub>(z-regex: DFA)</sub> | 6.31 (6.31–6.54) | n/a |
| [\p{L}--[a-z]]{4} /v <sub>(z-regex: DFA)</sub> | 101.04 (101.04–109.08) | n/a |
| \b\p{Lu}{5}\b /v <sub>(z-regex: DFA)</sub> | 174.73 (174.73–184.50) | n/a |
| [\p{L}\p{N}_]+\u{1F600} /v <sub>(z-regex: DFA)</sub> | 44.46 (44.46–54.91) | n/a |
| (\p{Lu})(\p{Ll}+)\.$ /v <sub>(z-regex: DFA, tagged VM)</sub> | 151.99 (151.99–159.26) | n/a |
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 9246.95 (9246.95–10279.51) | n/a |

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
| \p{RGI_Emoji}+ /v <sub>(z-regex: VM)</sub> | 528637 (528637–528637) |

#### T2: findAll MB/s (allocating wrapper; V8 cold: new RegExp + first pass)

| Case | z-regex | V8 (warm) | V8 (cold) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 55.6 (46.4–55.6) | 274.6 (218.6–274.6) | 180.0 (101.5–180.0) | 302.7 (180.6–302.7) | 89.2 (74.4–89.2) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 11.2 (9.6–11.2) | 63.1 (54.7–63.1) | 55.0 (43.4–55.0) | 85.5 (77.7–85.5) | 14.2 (12.7–14.2) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 486.4 (391.4–486.4) | 1343.3 (1000.6–1343.3) | 491.1 (158.3–491.1) | 1146.1 (1044.2–1146.1) | 609.0 (545.8–609.0) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 30.9 (25.3–30.9) | 173.9 (130.7–173.9) | 164.9 (141.5–164.9) | 135.9 (95.4–135.9) | 38.1 (34.3–38.1) |

#### T2: execAt MB/s (engine loop, no per-match allocation where the API allows)

| Case | z-regex | V8 (warm) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 64.2 (39.5–64.2) | 287.9 (186.9–287.9) | 315.4 (184.9–315.4) | 90.5 (80.9–90.5) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 11.2 (10.0–11.2) | 64.3 (57.0–64.3) | 85.1 (78.9–85.1) | 14.2 (13.0–14.2) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 655.6 (582.1–655.6) | 1550.7 (1016.8–1550.7) | 1170.9 (1038.6–1170.9) | 620.4 (562.5–620.4) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 30.9 (24.0–30.9) | 174.0 (127.2–174.0) | 140.0 (108.3–140.0) | 38.0 (33.1–38.0) |

#### T2: z-regex iterator MB/s (Regex.iterator: every match, warm Scratch, no allocation)

| Case | z-regex |
|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 64.2 (55.4–64.2) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 11.2 (9.5–11.2) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 656.6 (577.5–656.6) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 30.9 (25.6–30.9) |

#### T2: ns per exec on a short input (< 64 B)

| Case | z-regex | V8 (warm) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 183 (183–201) | 40 (40–47) | 43 (43–49) | 132 (132–150) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 230 (230–294) | 67 (67–103) | 52 (52–58) | 228 (228–255) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 124 (124–142) | 36 (36–45) | 37 (37–45) | 75 (75–81) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 132 (132–151) | 50 (50–61) | 44 (44–51) | 91 (91–110) |

#### T2: µs per compile

| Case | z-regex | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 2.43 (2.43–2.55) | 6.19 (6.19–6.43) | 0.60 (0.60–1.29) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 3.46 (3.46–3.65) | 5.08 (5.08–5.47) | 0.83 (0.83–1.25) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 1.41 (1.41–1.95) | 3.29 (3.29–5.39) | 0.41 (0.41–0.44) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 1.75 (1.75–2.89) | 5.57 (5.57–9.00) | 0.54 (0.54–0.57) |

#### T2: bytes per compiled pattern

| Case | z-regex | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|
| <(\w+)>.*?<\/\1> <sub>(z-regex: backtracker)</sub> | 116 (116–116) | 1232 (1232–1232) | 184 (184–184) |
| (?=.*[a-z])(?=.*[A-Z]).{8,} <sub>(z-regex: backtracker)</sub> | 1888 (1888–1888) | 930 (930–930) | 247 (247–247) |
| (?<=\$)\d+ <sub>(z-regex: backtracker)</sub> | 742 (742–742) | 650 (650–650) | 172 (172–172) |
| book: \b(\w+) \1\b <sub>(z-regex: backtracker)</sub> | 71 (71–71) | 1168 (1168–1168) | 176 (176–176) |

#### Adversarial: ms until the engine answers or gives up (best round; outcome)

| Case | n | z-regex | V8 (warm) | PCRE2 (JIT) | PCRE2 (interp.) |
|---|---|---|---|---|---|
| (a+)+b on a^n c | 20 | 0.004 (no match) | 107.725 (no match) | 0.003 (no match) | 0.002 (no match) |
| (a+)+b on a^n c | 25 | 0.004 (no match) | 3425.605 (no match) | 0.003 (no match) | 0.002 (no match) |
| (a+)+b on a^n c | 30 | 0.004 (no match) | 5001.000 (timeout (> 5 s, killed)) | 0.003 (no match) | 0.002 (no match) |
| (a+)+b on a^n c | 40 | 0.004 (no match) | 5001.000 (timeout (> 5 s, killed)) | 0.004 (no match) | 0.002 (no match) |
| (a+)+b on a^n cb | 20 | 0.004 (no match) | 108.190 (no match) | 8.168 (no match) | 75.480 (no match) |
| (a+)+b on a^n cb | 25 | 0.004 (no match) | 3420.376 (no match) | 19.538 (match limit) | 144.843 (match limit) |
| (a+)+b on a^n cb | 30 | 0.004 (no match) | 5001.000 (timeout (> 5 s, killed)) | 19.327 (match limit) | 144.518 (match limit) |
| (a+)+b on a^n cb | 40 | 0.004 (no match) | 5001.000 (timeout (> 5 s, killed)) | 19.227 (match limit) | 146.865 (match limit) |
| (?=(a+)+b) on a^n c | 20 | 13.124 (StepLimitExceeded) | 108.323 (no match) | 0.003 (no match) | 0.002 (no match) |
| (?=(a+)+b) on a^n c | 25 | 13.387 (StepLimitExceeded) | 3427.543 (no match) | 0.004 (no match) | 0.002 (no match) |
| (?=(a+)+b) on a^n c | 30 | 13.318 (StepLimitExceeded) | 5006.000 (timeout (> 5 s, killed)) | 0.004 (no match) | 0.002 (no match) |
| (?=(a+)+b) on a^n c | 40 | 13.380 (StepLimitExceeded) | 5004.000 (timeout (> 5 s, killed)) | 0.004 (no match) | 0.002 (no match) |

#### z-regex 0.9.3 against z-regex 0.9.2, same rounds (best round; ratio > 1: better now)

| Case | Tier | execAt MB/s now | 0.9.2 | ratio | findAll MB/s now | 0.9.2 | ratio | ns short now | 0.9.2 | ratio |
|---|---|---|---|---|---|---|---|---|---|---|
| literal hello | T0 | 23428.5 | 14653.5 | 1.60 | 19085.8 | 13094.8 | 1.46 | 21 | 20 | 0.98 |
| [a-z]+ | T0 | 265.6 | 269.8 | 0.98 | 97.1 | 94.6 | 1.03 | 15 | 15 | 1.00 |
| [a-z]+ (z-regex: generic VM, no fast path) | T0 | 66.7 | 61.6 | 1.08 | 45.0 | 45.2 | 1.00 | 76 | 81 | 1.07 |
| [a-z]+ (z-regex: backtracker) | T0 | 67.3 | 44.4 | 1.51 | 45.0 | 33.6 | 1.34 | 85 | 112 | 1.33 |
| \d{3}-\d{4} (sparse) | T0 | 5649.2 | 1209.2 | 4.67 | 2633.6 | 919.4 | 2.86 | 21 | 19 | 0.90 |
| \d{3}-\d{4} (dense) | T0 | 503.9 | 776.5 | 0.65 | 315.0 | 402.2 | 0.78 | 21 | 19 | 0.92 |
| email | T0 | 1032.6 | 943.2 | 1.09 | 781.6 | 726.1 | 1.08 | 51 | 55 | 1.08 |
| (\d{3})-(\d{4}) (sparse) | T0 | 2228.1 | 496.0 | 4.49 | 1427.4 | 424.4 | 3.36 | 77 | 230 | 2.99 |
| (\d{3})-(\d{4}) (dense) | T0 | 286.2 | 120.0 | 2.38 | 194.3 | 100.0 | 1.94 | 76 | 230 | 3.00 |
| (?:(a)\|b)*c | T0 | 106.7 | 29.6 | 3.61 | 79.1 | 26.6 | 2.97 | 74 | 331 | 4.48 |
| book: Darcy | T0 | 21068.5 | 14213.9 | 1.48 | 11386.0 | 10007.8 | 1.14 | 20 | 20 | 0.97 |
| book: [A-Z][a-z]+ | T0 | 779.4 | 811.7 | 0.96 | 514.2 | 542.6 | 0.95 | 42 | 40 | 0.96 |
| book: (Mr\|Mrs\|Miss)\.? ([A-Z][a-z]+) | T0 | 2092.7 | 1141.5 | 1.83 | 1551.0 | 953.4 | 1.63 | 179 | 365 | 2.04 |
| \p{L}+ /u | T1 | 146.9 | 106.5 | 1.38 | 81.0 | 67.3 | 1.20 | 45 | 100 | 2.25 |
| \p{Script=Greek}+ /u | T1 | 324.7 | 239.4 | 1.36 | 251.5 | 194.9 | 1.29 | 49 | 79 | 1.64 |
| \p{General_Category=Lu} /u | T1 | 257.2 | 184.5 | 1.39 | 158.7 | 126.1 | 1.26 | 31 | 47 | 1.51 |
| [\p{L}--[a-z]] /v | T1 | 97.4 | 72.8 | 1.34 | 41.3 | 36.4 | 1.13 | 31 | 46 | 1.51 |
| book: \p{L}+ /u | T1 | 120.9 | 115.4 | 1.05 | 61.5 | 61.1 | 1.01 | 27 | 29 | 1.06 |
| \p{Script=Greek}{3,} /v | T1 | 316.4 | 245.5 | 1.29 | 241.5 | 198.9 | 1.21 | 48 | 79 | 1.65 |
| [\p{L}--[a-z]]{4} /v | T1 | 248.7 | 154.5 | 1.61 | 164.1 | 115.9 | 1.42 | 44 | 90 | 2.03 |
| \b\p{Lu}{5}\b /v | T1 | 464.6 | 278.3 | 1.67 | 446.2 | 271.2 | 1.65 | 42 | 44 | 1.04 |
| [\p{L}\p{N}_]+\u{1F600} /v | T1 | 349.9 | 233.3 | 1.50 | 346.4 | 232.7 | 1.49 | 51 | 51 | 1.01 |
| (\p{Lu})(\p{Ll}+)\.$ /v | T1 | 474.8 | 285.7 | 1.66 | 464.4 | 285.9 | 1.62 | 95 | 230 | 2.43 |
| \p{RGI_Emoji}+ /v | T1 | 0.9 | 0.9 | 1.00 | 0.9 | 0.9 | 1.01 | 10994 | 11225 | 1.02 |
| <(\w+)>.*?<\/\1> | T2 | 64.2 | 45.3 | 1.42 | 55.6 | 40.5 | 1.37 | 183 | 286 | 1.57 |
| (?=.*[a-z])(?=.*[A-Z]).{8,} | T2 | 11.2 | 11.6 | 0.96 | 11.2 | 11.2 | 1.01 | 230 | 270 | 1.18 |
| (?<=\$)\d+ | T2 | 655.6 | 23.9 | 27.41 | 486.4 | 22.6 | 21.57 | 124 | 368 | 2.96 |
| book: \b(\w+) \1\b | T2 | 30.9 | 16.1 | 1.92 | 30.9 | 16.0 | 1.93 | 132 | 233 | 1.76 |

| Adversarial | n | now | 0.9.2 |
|---|---|---|---|
| (a+)+b on a^n c | 20 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n c | 25 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n c | 30 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n c | 40 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 20 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 25 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 30 | 0.004 (no match) | 0.001 (no match) |
| (a+)+b on a^n cb | 40 | 0.004 (no match) | 0.001 (no match) |
| (?=(a+)+b) on a^n c | 20 | 13.124 (StepLimitExceeded) | 20.885 (StepLimitExceeded) |
| (?=(a+)+b) on a^n c | 25 | 13.387 (StepLimitExceeded) | 21.189 (StepLimitExceeded) |
| (?=(a+)+b) on a^n c | 30 | 13.318 (StepLimitExceeded) | 21.066 (StepLimitExceeded) |
| (?=(a+)+b) on a^n c | 40 | 13.380 (StepLimitExceeded) | 20.954 (StepLimitExceeded) |

Match counts: identical across every engine that runs a case.

## Interpretation

V8's exec loop allocates JavaScript match arrays; z-regex uses caller-owned
slots and a reusable `Scratch`. `findAll` includes convenience-wrapper allocation.
Rust `regex` does not implement ECMAScript `v` or T2 features, so those cells
are not direct competitors. PCRE2 JIT and interpreter are separate modes.
A T2 step-limit outcome bounds the work but is not a successful match answer.
