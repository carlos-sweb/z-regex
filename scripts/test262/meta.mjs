// test262 metadata helpers shared by the parent (run.mjs) and the workers.

/**
 * Parse the YAML frontmatter fields the harness needs. test262 uses a small
 * YAML subset; in the RegExp directories every list is inline (`[a, b]`),
 * which is all this supports -- a block list would come back empty, and
 * `readMeta` flags that as unsupported rather than guessing.
 */
export function readMeta(source) {
  const start = source.indexOf('/*---');
  const end = source.indexOf('---*/', start);
  const meta = { flags: [], includes: [], features: [], negative: null, unsupported: null };
  if (start < 0 || end < 0) return meta;
  const lines = source.slice(start + 5, end).split('\n');
  const list = (v) => {
    const m = /^\[(.*)\]\s*$/.exec(v.trim());
    return m ? m[1].split(',').map((s) => s.trim()).filter(Boolean) : null;
  };
  for (let i = 0; i < lines.length; i++) {
    const m = /^(flags|includes|features|negative):\s*(.*)$/.exec(lines[i]);
    if (!m) continue;
    const [, key, value] = m;
    if (key === 'negative') {
      const neg = {};
      for (let j = i + 1; j < lines.length && /^\s+\S/.test(lines[j]); j++) {
        const kv = /^\s+(phase|type):\s*(\S+)/.exec(lines[j]);
        if (kv) neg[kv[1]] = kv[2];
      }
      meta.negative = neg;
    } else {
      const items = list(value);
      if (items === null) meta.unsupported = `non-inline YAML list for ${key}`;
      else meta[key] = items;
    }
  }
  return meta;
}

const isLineTerminator = (c) => c === '\n' || c === '\r' || c === '\u2028' || c === '\u2029';

/**
 * Inspect the body of a parse-phase negative test after `$DONOTEVALUATE();`
 * using the JS RegularExpressionLiteral lexical grammar (ECMA-262 §12.9.5).
 *
 * Returns one of:
 *   - `{ kind: 'literal', body, flags }`: a lexically valid JS regex literal
 *     statement (possibly with invalid flags, which the caller validates).
 *   - `{ kind: 'host_lexer', detail }`: a test whose error is in the JS
 *     lexical grammar (`/*`, `//`, unescaped `/` or `\`, or a raw/escaped
 *     LineTerminator in the literal), never in the RegExp Pattern grammar.
 *   - `{ kind: 'host_flags', detail }`: a unicode escape inside the literal's
 *     flags (`RegularExpressionFlags`, validated by the JS parser).
 *   - `{ kind: 'unextracted', detail }`: the file does not match the
 *     single-regex-literal shape after `$DONOTEVALUATE();`.
 */
export function inspectParseNegativeLiteral(source) {
  const marker = source.indexOf('$DONOTEVALUATE();');
  if (marker < 0) return { kind: 'unextracted', detail: 'no $DONOTEVALUATE() marker' };
  const rest = source.slice(marker + '$DONOTEVALUATE();'.length);
  let i = 0;
  const skipSpace = () => {
    while (i < rest.length && /\s/.test(rest[i])) i++;
  };
  const skipSpaceAndComments = () => {
    for (;;) {
      skipSpace();
      if (rest.startsWith('//', i)) {
        i += 2;
        while (i < rest.length && !isLineTerminator(rest[i])) i++;
      } else if (rest.startsWith('/*', i)) {
        const close = rest.indexOf('*/', i + 2);
        if (close < 0) return false;
        i = close + 2;
      } else {
        return true;
      }
    }
  };
  skipSpace();
  if (rest.startsWith('/*', i) && rest.indexOf('*/', i + 2) < 0) {
    return { kind: 'host_lexer', detail: 'invalid RegularExpressionFirstChar "*" (starts block comment)' };
  }
  if (!skipSpaceAndComments()) {
    return { kind: 'host_lexer', detail: 'unterminated block comment in regex literal test' };
  }
  // `//\n.source;` and `///\n.source;`: the leading `//` is consumed as a
  // single-line comment by the JS lexer, leaving `.source;`.
  if (rest.startsWith('.source', i)) {
    return { kind: 'host_lexer', detail: 'empty or "/" RegularExpressionFirstChar parsed as single-line comment' };
  }
  if (rest[i] !== '/') return { kind: 'unextracted', detail: 'no single regex literal after $DONOTEVALUATE()' };
  i++;
  let body = '';
  let inClass = false;
  for (;;) {
    if (i >= rest.length) return { kind: 'host_lexer', detail: 'unterminated RegularExpressionLiteral' };
    const c = rest[i];
    if (isLineTerminator(c)) return { kind: 'host_lexer', detail: 'LineTerminator inside RegularExpressionLiteral' };
    if (c === '\\') {
      if (i + 1 >= rest.length) return { kind: 'host_lexer', detail: 'unterminated backslash in RegularExpressionLiteral' };
      // RegularExpressionBackslashSequence :: \ RegularExpressionNonTerminator
      if (isLineTerminator(rest[i + 1])) {
        return { kind: 'host_lexer', detail: 'LineTerminator in RegularExpressionBackslashSequence' };
      }
      body += c + rest[i + 1];
      i += 2;
      continue;
    }
    if (c === '[') inClass = true;
    else if (c === ']') inClass = false;
    else if (c === '/' && !inClass) break;
    body += c;
    i++;
  }
  i++; // closing '/'
  let flags = '';
  while (i < rest.length && /[A-Za-z0-9_$]/.test(rest[i])) flags += rest[i++];
  if (rest[i] === '\\') {
    return { kind: 'host_flags', detail: 'unicode escape in RegularExpressionFlags' };
  }
  if (rest[i] === '/') {
    return { kind: 'host_lexer', detail: 'unescaped "/" terminates RegularExpressionLiteral early' };
  }
  if (!skipSpaceAndComments()) return { kind: 'unextracted', detail: 'unterminated trailing comment' };
  if (rest[i] === ';') i++;
  if (!skipSpaceAndComments() || i !== rest.length) {
    return { kind: 'unextracted', detail: 'no single regex literal after $DONOTEVALUATE()' };
  }
  return { kind: 'literal', body, flags };
}

/**
 * For parse-phase negative tests: the single regex literal that follows
 * `$DONOTEVALUATE();`, e.g. `/(?-s:a)/;` -> { body: '(?-s:a)', flags: '' }.
 * Returns null unless the rest of the file is a single lexically valid JS
 * RegularExpressionLiteral statement (plus comments).
 */
export function extractRegexLiteral(source) {
  const inspected = inspectParseNegativeLiteral(source);
  return inspected.kind === 'literal' ? { body: inspected.body, flags: inspected.flags } : null;
}

/**
 * test262 features Node's V8 doesn't support: a test using one fails in
 * V8 before zregex is involved, so it is `skipped_host`. Probed at startup
 * instead of assumed.
 */
export function probeHostFeatures() {
  const probes = {
    'regexp-duplicate-named-groups': () => new RegExp('(?<a>x)|(?<a>y)'),
    'regexp-modifiers': () => new RegExp('(?i:a)'),
    'regexp-v-flag': () => new RegExp('[a--b]', 'v'),
    // Annex B legacy RegExp features proposal: RegExp.prototype.compile
    // must reject subclass instances. Without it, V8 also keeps its own
    // RegExp.$1 & co., which the zregex exec hook never updates.
    'legacy-regexp': () => {
      class Sub extends RegExp {}
      try {
        RegExp.prototype.compile.call(new Sub('a'));
      } catch (e) {
        if (e instanceof TypeError) return;
      }
      throw new Error('missing');
    },
    'RegExp.escape': () => {
      if (typeof RegExp.escape !== 'function') throw new Error('missing');
    },
  };
  const unsupported = new Set();
  for (const [feature, probe] of Object.entries(probes)) {
    try {
      probe();
    } catch {
      unsupported.add(feature);
    }
  }
  return unsupported;
}
