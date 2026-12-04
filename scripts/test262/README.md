# test262 harness for zregex

Runs the RegExp parts of [test262](https://github.com/tc39/test262) against
zregex, as the semantic verdict of `docs/REGEX_TIERS_PLAN.md` (phase F0b).
This is tooling only: the library itself has no Node dependency.

## How it works

- Every test runs in a fresh `vm` context whose `RegExp.prototype.exec` is
  replaced by `host-exec.js`, an implementation of `RegExpBuiltinExec` whose
  matching goes to zregex through `koffi` (`zregex.mjs`). Every RegExp
  method that matches (`test`, `@@match`, `@@matchAll`, `@@replace`,
  `@@search`, `@@split`) reaches the matcher through `RegExpExec`, so V8
  supplies the language and the algorithms around matching, zregex the
  matching.
- Subjects cross the FFI in one of two encodings (F3c, `--encoding` or
  `ZREGEX_ENCODING`), through `zregex_exec_wtf8` / `zregex_exec_utf16`:
  - `utf16`: the string's own code units; indices need no mapping.
  - `wtf8`: WTF-8 bytes; UTF-16 indices map to byte offsets, with `b+2`
    for the point between the two halves of a 4-byte character (the
    `subject` module's convention), so any `lastIndex` is expressible.
- **Default and baselines (since F3d):** the default is `utf16` (what JS
  uses inside, so what a real host sees) and `baseline.json` is measured
  with it (`zig build test262`). `wtf8` is a cross-check against its own
  `baseline-wtf8.json` (`zig build test262-wtf8`), run at each phase's
  closing gate rather than on every commit. The two must hold the same
  status for every test: a test that passes with WTF-8 and fails with
  UTF-16 is an engine bug, the other way round a harness bug. (Until F3d
  the default was `wtf8`.)
- Parse-phase negative tests (`negative: phase: parse`) never run: the
  regex literal is extracted and zregex must reject it.
- A pool of child processes runs one test per IPC message, so a crash
  (e.g. a segfault inside zregex) is attributed to the test that caused it.

## Usage

```bash
bash scripts/test262/fetch.sh                  # pinned revision -> .test262/
npm ci --prefix scripts/test262                # installs koffi
zig build -Doptimize=ReleaseSafe               # safety checks on: bugs surface as crashes
node scripts/test262/run.mjs                   # full run -> zig-out/test262/results.json
node scripts/test262/run.mjs --sample 100      # stratified, reproducible sample
node scripts/test262/run.mjs --filter lookBehind
node scripts/test262/run.mjs --encoding wtf8   # the subject as WTF-8 (default: utf16)

zig build test262                              # the gate: ReleaseSafe build + --check-baseline (UTF-16)
zig build test262-wtf8                         # phase gate: WTF-8 against baseline-wtf8.json
node scripts/test262/run.mjs --update-baseline-improvements scripts/test262/baseline.json  # record improvements only
node scripts/test262/run.mjs --update-baseline scripts/test262/baseline.json   # new test262 revision only
```

## The baseline gate

`baseline.json` holds the engine suite's status per entry (host suite and
skipped tests excluded; crashes included as expected states).
`--check-baseline` fails the run on:

- a **regression**: an entry that passed and no longer does;
- a **new** entry the baseline doesn't know;
- an entry that **disappeared**, unless the pinned test262 revision changed.

An entry that starts passing is reported as an improvement and doesn't fail
the run; record it with `--update-baseline-improvements` in an explicit
commit. That flag runs the check first and refuses to write anything if it
fails, then flips only not-pass -> pass entries, so a regression can never be
absorbed into the baseline. `--update-baseline` rewrites every entry and is
only for a new pinned test262 revision. With
`--filter`/`--sample` the check is scoped to the selected tests.

| Variable | Default | Meaning |
|---|---|---|
| `ZREGEX_LIB` | `zig-out/lib/libzregex.so` | library under test |
| `ZREGEX_TEST262_DIR` | `.test262` | test262 checkout |
| `ZREGEX_TEST_TIMEOUT_MS` | `20000` | per-test timeout, enforced by the parent |
| `ZREGEX_TEST_RECYCLE` | `1000` | tests per worker before it is replaced |
| `ZREGEX_TEST_WORKERS` | `min(os.availableParallelism(), 8)` | worker processes |
| `ZREGEX_NATIVE_STACK_MB` | `8` | native stack for FFI calls; koffi's own default is 1 MiB, on which zregex's recursive matcher overflows |

The pinned test262 revision is in `TEST262_SHA`.

### test262-wtf8 at a phase gate

`zig build test262-wtf8` has three outcomes:

- **No status differs between the encodings:** green.
- **Differences that are documented and justified:** accepted. They are recorded in
  `docs/LIMITATIONS.md` and `baseline-wtf8.json` is updated.
- **Undocumented differences:** they block the phase.

A test that passes with WTF-8 and fails with UTF-16 is an engine bug; the other way
round, a harness bug.

## The V8 differential reference

`zig build differential-v8` (`differential.mjs`) is compared against a committed
reference run, not against zero:

- **Current reference:** `tests/differential/reference/diff-F7a.json` (F7a), generated
  with UTF-16 subjects. It has 0 different results and 2 `StepLimitExceeded` (T2
  patterns on the backtracker). Against `diff-F5b.json` (now in `archive/`), the 470
  different results and 15 of the 17 `StepLimitExceeded` are gone: RepeatMatcher steps 4
  and 2.b on the backtracker (F7a(4)); none appeared, none changed.
- **Lifecycle:**
  - The current reference is the entry reference of the next phase. `diff-F3d.json` was
    F4a's, and F4a closed identical to it (0 gone, 0 appeared, 0 changed, in both
    encodings), so no `diff-F4a.json` was generated: `diff-F3d.json` was also F4b's
    entry reference. F4b changed results (the 59 T0 divergences), so it closed with
    `diff-F4b.json`, the entry reference of F5. F5a changed results (6 T1
    divergences gone), so it closed with `diff-F5a.json`, F5b (1 gone) with
    `diff-F5b.json`, and F7a (all 470 different results gone) with `diff-F7a.json`.
  - A phase that changes the executor but not the semantics (F4a) must not add any
    divergence against it. That is its gate.
  - When the phase closes, a new reference (`diff-F4a.json`, ...) is generated only if
    something changed. Otherwise the current one stays in force (until F4b, for F4a).
  - A replaced reference moves to `tests/differential/reference/archive/`.
- **Comparing:** group divergences by (flags, pattern, subject), counting repeats, and
  classify each one as gone, appeared or changed. Every appeared or changed entry is
  explained one by one before a phase closes.

## Statuses

| Status | Meaning |
|---|---|
| `pass` | test passed |
| `fail` | assertion failed, wrong exception, or zregex hit a resource limit |
| `zregex_compile_error` | zregex rejected a pattern V8 accepted |
| `crash` | the worker died while running the test |
| `timeout` | the parent's timeout expired |
| `unextracted` | parse-negative test whose literal couldn't be extracted |
| `harness_error` | runner problem (missing include, unsupported metadata) |
| `skipped_host` | not zregex's to pass; the `reason` field says why (see below) |
| `skipped_feature` | feature zregex doesn't implement yet (`features.json`, with the phase that re-enables it) |

**Feature subsets (`v-subset.json`).** A test of a skipped feature runs anyway when its
file is listed under that feature in `v-subset.json`. For `regexp-v-flag` (F5c)
the list holds the 181 files (311 entries) that pass whole, measured with
`run.mjs --with-feature regexp-v-flag` (which runs all of a skipped feature's tests and
writes no baseline). Of the 314 entries with the feature, at that measurement: 313 pass
(311 of the engine suite, 2 of the host suite); 1 is the host's (`uv` flags).

`skipped_host` reasons (grep `results.json` by `reason` to re-enable them on
a newer Node):

| Reason | Meaning |
|---|---|
| `v8_behind_spec` | the test fails with zregex **and** in plain V8 without zregex (control run), so the failure is V8's. `hookedStatus`/`hookedDetail` keep the zregex-side result |
| `host_feature` | a feature Node's V8 lacks (probed at startup), or V8 can't parse the test |
| `host_flags` | a parse-negative literal with invalid flags or Unicode escapes in flags: validating literal flags is the JS lexer/parser's job, not zregex's |
| `host_lexer` | a parse-negative test whose syntax error is in the JS `RegularExpressionLiteral` lexical grammar (`/*`, `//`, unescaped `/` or `\`, raw or escaped `LineTerminator` inside `/…/`), verified rejected by V8 at parse time |
| `host_runner` | `module`/`async` tests, which the vm-based runner doesn't run |
| `host_bug` | reserved for a reproducible harness/host bug left unfixed |

**Control run.** Every engine entry that doesn't pass with zregex is run a
second time in a plain V8 realm (no hook). This makes rule D-1 automatic,
at the cost of roughly doubling the time of the non-passing entries
(~300 entries x ~30 ms, about +10 s per full run).

`built-ins/RegExp/prototype/exec/` is the **host suite**: it measures
`host-exec.js`, not zregex, and is reported apart from the engine suite.

## Blind spots

- `new RegExp(src)` with a pattern V8 rejects but zregex would accept: V8
  throws first, so the test passes without measuring zregex. Only
  parse-negative tests with an extractable literal measure rejection.
- (Fixed in F3c.) A non-`u` `lastIndex` between the two halves of a
  surrogate pair couldn't be expressed in WTF-8, so a search resumed after
  the pair and a sticky attempt failed. With `b+2` it is a position, and
  `Symbol.replace/coerce-unicode.js` passes in both encodings.
- `RegExp.$1` and the other legacy statics are maintained by V8's own
  matcher, which the hook bypasses; the tests for them are `legacy-regexp`,
  which Node 22's V8 doesn't support anyway (skipped).
- Coverage is the four RegExp directories fetched by `fetch.sh`;
  `built-ins/String/prototype/{match,replace,split,...}` is not included yet.
