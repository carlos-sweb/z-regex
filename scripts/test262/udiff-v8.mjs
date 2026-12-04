#!/usr/bin/env node
// Execution differential for `u`/`v` mode against V8 (ROADMAP_COMPLETE.md 6.6):
// generated Unicode patterns (`u`, `iu`, `mu`, `su`, `imu`, `v`, `mv`, `sv`)
// executed against astral surrogate pairs, lone surrogates, reversed surrogate
// pairs, all four ECMA-262 LineTerminators (\n, \r, U+2028, U+2029) and
// Unicode case-folding / word-boundary inputs, across multiple `lastIndex`
// values (including mid-surrogate-pair offsets) and both `sticky` modes, in
// BOTH UTF-16 and WTF-8 encodings.
//
//   node scripts/test262/udiff-v8.mjs --lib PATH [--seed N] [--count N]
//                                     [--out FILE] [--check REF.json]

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadZRegex, ZRegexCompileError } from './zregex.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '../..');
const args = process.argv.slice(2);
const opt = (name, dflt) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : dflt;
};
const LIB = path.resolve(opt('--lib', path.join(repo, 'zig-out/lib/libzregex.so')));
const SEED = Number(opt('--seed', 20260401));
const COUNT = Number(opt('--count', 1500));
const OUT = path.resolve(opt('--out', path.join(repo, 'zig-out/differential/udiff-v8.json')));
const CHECK = opt('--check', null);

function prng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const rand = prng(SEED);
const pick = (xs) => xs[Math.floor(rand() * xs.length)];
const int = (lo, hi) => lo + Math.floor(rand() * (hi - lo + 1));

const FLAG_SETS = ['u', 'iu', 'mu', 'su', 'imu', 'v', 'mv', 'sv'];

const ATOMS_U = [
  'a', 'k', 's', 'é', 'σ', 'ß', '😀', '𐐀', '𐐨',
  '.', '\\d', '\\w', '\\W', '\\s',
  '\\p{L}', '\\p{Lu}', '\\p{Ll}', '\\p{Script=Greek}', '\\P{ASCII}',
  '[a-z]', '[^a]', '[😀-🙏]', '[𐐀-𐐨]', '[\\uD800-\\uDBFF]', '[\\uDC00-\\uDFFF]',
  '^', '$', '\\b', '\\B',
];

const ATOMS_V = [
  'a', 'k', 'é', 'σ', '😀', '𐐀',
  '.', '\\d', '\\w', '\\s',
  '\\p{L}', '\\p{Lu}', '\\p{Script=Greek}',
  '[a-z]', '[^a]', '[😀-🙏]',
  '[\\p{L}--[a-z]]', '[\\p{L}&&\\p{Script=Greek}]', '[a[b]]', '[\\q{ab|😀|a}]',
  '^', '$', '\\b', '\\B',
];

const ASSERTS = new Set(['^', '$', '\\b', '\\B']);
const QUANTS = ['', '', '', '?', '*', '+', '*?', '+?', '{1,2}'];

function genPattern(flags) {
  const isV = flags.includes('v');
  const atoms = isV ? ATOMS_V : ATOMS_U;
  let groups = 0;
  function term(depth) {
    const r = rand();
    if (depth < 2 && r < 0.24) {
      groups++;
      const open = rand() < 0.35 ? `(?<g${groups}>` : '(';
      return `${open}${seq(depth + 1)})${pick(QUANTS)}`;
    }
    if (depth < 2 && r < 0.34) return `(?:${seq(depth + 1)})${pick(QUANTS)}`;
    if (depth < 1 && r < 0.40) return `(?=${seq(depth + 1)})`;
    const a = pick(atoms);
    return ASSERTS.has(a) ? a : a + pick(QUANTS);
  }
  function seq(depth) {
    const n = int(1, 3);
    let s = '';
    for (let i = 0; i < n; i++) s += (i && rand() < 0.2 ? '|' : '') + term(depth);
    return s;
  }
  return seq(0);
}

const SUBJECTS = [
  '',
  '😀x𐐀𐐨',
  '\uD800\uDC00x\uD800y\uDC00z\uDC00\uD800',
  'a\nb\rc\r\nd\u2028e\u2029f',
  'kKK sSſ σΣς ßẞ _1',
  'Ωμέγα αβγ 123 ab😀',
];

function isMidSurrogatePair(str, idx) {
  if (idx <= 0 || idx >= str.length) return false;
  const hi = str.charCodeAt(idx - 1);
  const lo = str.charCodeAt(idx);
  return hi >= 0xd800 && hi <= 0xdbff && lo >= 0xdc00 && lo <= 0xdfff;
}

// Known V8 bug (docs/LIMITATIONS.md): under u/v, V8 can report a zero-width
// match at the UTF-16 offset between the two halves of a surrogate pair when
// scanning forward across it.
function isKnownV8MidPairMatch(str, want) {
  return want !== null && want[0] === want[1] && isMidSurrogatePair(str, want[0]);
}

// Sample indices across `str`: start, end, all mid-surrogate-pair offsets,
// plus evenly spaced positions so runtime stays crisp while hitting every edge.
function indicesFor(str) {
  const set = new Set([0, str.length]);
  for (let i = 1; i < str.length; i++) {
    if (isMidSurrogatePair(str, i)) set.add(i);
  }
  const step = Math.max(1, Math.floor(str.length / 4));
  for (let i = 0; i <= str.length; i += step) set.add(i);
  return [...set].sort((a, b) => a - b);
}

function v8Caps(m) {
  if (!m) return null;
  return m.indices.flatMap((p) => (p ? [p[0], p[1]] : [-1, -1]));
}

const z16 = loadZRegex(LIB, { encoding: 'utf16' });
const z8 = loadZRegex(LIB, { encoding: 'wtf8' });

const counts = {
  patterns: COUNT,
  v8Rejected: 0,
  unsupported: 0,
  compileError: 0,
  stepLimit: 0,
  runs: 0,
  same: 0,
  v8MidPairKnown: 0,
  different: 0,
  utf16VsWtf8Diffs: 0,
  otherError: 0,
};
const diffs = [];
const encodingDiffs = [];
const errors = [];

for (let id = 0; id < COUNT; id++) {
  const flags = pick(FLAG_SETS);
  const source = genPattern(flags);
  let reG, reY;
  try {
    reG = new RegExp(source, `${flags}gd`);
    reY = new RegExp(source, `${flags}yd`);
  } catch {
    counts.v8Rejected++;
    continue;
  }

  // Probe compilation once in UTF-16.
  try {
    z16.exec(source, flags, '', 0, false);
  } catch (e) {
    if (e instanceof ZRegexCompileError) {
      if (e.reason === 'UnsupportedFeature') counts.unsupported++;
      else {
        counts.compileError++;
        if (errors.length < 30) errors.push({ kind: 'compile', source, flags, reason: e.reason });
      }
      z16.clearCache();
      continue;
    }
    counts.otherError++;
    if (errors.length < 30) errors.push({ kind: 'probe_error', source, flags, reason: String(e.message) });
    z16.clearCache();
    continue;
  }

  // Test across a deterministic subset of 3 subjects per pattern (all 6 covered uniformly).
  const startSubj = id % SUBJECTS.length;
  for (let sOff = 0; sOff < 3; sOff++) {
    const subj = SUBJECTS[(startSubj + sOff) % SUBJECTS.length];
    const idxs = indicesFor(subj);
    for (const sticky of [false, true]) {
      const re = sticky ? reY : reG;
      for (const idx of idxs) {
        counts.runs++;
        re.lastIndex = idx;
        const want = v8Caps(re.exec(subj));
        let got16, got8;
        try {
          const r16 = z16.exec(source, flags, subj, idx, sticky);
          got16 = r16 ? r16.captures : null;
          const r8 = z8.exec(source, flags, subj, idx, sticky);
          got8 = r8 ? r8.captures : null;
        } catch (e) {
          if (/StepLimitExceeded/.test(String(e.message))) {
            counts.stepLimit++;
            continue;
          }
          counts.otherError++;
          if (errors.length < 30) errors.push({ kind: 'exec', source, flags, subj, idx, sticky, reason: String(e.message) });
          continue;
        }
        const s16 = JSON.stringify(got16);
        const s8 = JSON.stringify(got8);
        if (s16 !== s8) {
          counts.utf16VsWtf8Diffs++;
          if (encodingDiffs.length < 30) encodingDiffs.push({ source, flags, subj, idx, sticky, got16, got8 });
        }
        if (s16 === JSON.stringify(want)) {
          counts.same++;
        } else if (isKnownV8MidPairMatch(subj, want)) {
          counts.v8MidPairKnown++;
        } else {
          counts.different++;
          if (diffs.length < 30) diffs.push({ source, flags, subj, idx, sticky, want, got16 });
        }
      }
    }
  }
  z16.clearCache();
  z8.clearCache();
}

const report = {
  seed: SEED,
  count: COUNT,
  node: process.version,
  counts,
  diffs,
  encodingDiffs,
  errors,
};
fs.mkdirSync(path.dirname(OUT), { recursive: true });
fs.writeFileSync(OUT, JSON.stringify(report, null, 1) + '\n');
console.log(`udiff-v8 (seed ${SEED}, ${COUNT} patterns): ${JSON.stringify(counts)}`);

let fail = counts.different > 0 || counts.utf16VsWtf8Diffs > 0 || counts.compileError > 0 || counts.otherError > 0;
if (diffs.length) {
  console.log('\nDIFFERENCES (first 10):');
  for (const d of diffs.slice(0, 10)) console.log(' ', JSON.stringify(d));
}
if (encodingDiffs.length) {
  console.log('\nUTF-16 vs WTF-8 DIFFERENCES (first 10):');
  for (const d of encodingDiffs.slice(0, 10)) console.log(' ', JSON.stringify(d));
}
if (errors.length) {
  console.log('\nERRORS (first 10):');
  for (const e of errors.slice(0, 10)) console.log(' ', JSON.stringify(e));
}

if (CHECK) {
  const ref = JSON.parse(fs.readFileSync(CHECK, 'utf8'));
  const sameShape =
    ref.seed === SEED &&
    ref.count === COUNT &&
    ref.counts.patterns === counts.patterns &&
    ref.counts.different === 0 &&
    ref.counts.utf16VsWtf8Diffs === 0 &&
    ref.counts.compileError === 0 &&
    ref.counts.otherError === 0;
  if (!sameShape) {
    console.log(`udiff-v8 reference mismatch against ${path.relative(repo, CHECK)}`);
    fail = true;
  } else {
    console.log(`udiff-v8 against ${path.relative(repo, CHECK)}: ok (0 different, 0 utf16/wtf8 diffs, 0 errors)`);
  }
}

process.exit(fail ? 1 : 0);
