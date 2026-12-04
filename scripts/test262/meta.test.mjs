// Unit tests for scripts/test262/meta.mjs (parse-negative literal extraction).
// Run with: node --test scripts/test262/meta.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { extractRegexLiteral, inspectParseNegativeLiteral } from './meta.mjs';

const wrap = (stmt) => `/*---\nnegative:\n  phase: parse\n  type: SyntaxError\n---*/\n\n$DONOTEVALUATE();\n\n${stmt}\n`;

test('extractRegexLiteral parses valid regex literals including escapes and classes', () => {
  assert.deepEqual(extractRegexLiteral(wrap('/a{2,1}/u;')), { body: 'a{2,1}', flags: 'u' });
  assert.deepEqual(extractRegexLiteral(wrap('/[a/b]\\/c/v')), { body: '[a/b]\\/c', flags: 'v' });
  assert.deepEqual(extractRegexLiteral(wrap('// leading comment\n/\\p{Foo}/u; /* tail */')), {
    body: '\\p{Foo}',
    flags: 'u',
  });
});

test('inspectParseNegativeLiteral classifies backslash + LineTerminator as host_lexer', () => {
  for (const lt of ['\n', '\r', '\u2028', '\u2029']) {
    for (const prefix of ['', 'a']) {
      const src = wrap(`/${prefix}\\${lt}/`);
      assert.equal(extractRegexLiteral(src), null);
      const r = inspectParseNegativeLiteral(src);
      assert.equal(r.kind, 'host_lexer');
    }
  }
});

test('inspectParseNegativeLiteral classifies raw LineTerminators as host_lexer', () => {
  for (const lt of ['\n', '\r', '\u2028', '\u2029']) {
    const src = wrap(`/a${lt}/`);
    assert.equal(extractRegexLiteral(src), null);
    assert.equal(inspectParseNegativeLiteral(src).kind, 'host_lexer');
  }
});

test('inspectParseNegativeLiteral classifies JS comment/delimiter literal errors as host_lexer', () => {
  for (const stmt of ['/*/', '/\\/', '///\n.source;', '//\n.source;', '/a\\/', '/a//.source;']) {
    const src = wrap(stmt);
    assert.equal(extractRegexLiteral(src), null);
    assert.equal(inspectParseNegativeLiteral(src).kind, 'host_lexer');
  }
});

test('inspectParseNegativeLiteral classifies unicode escape in flags as host_flags', () => {
  const src = wrap('/./\\u0067;');
  assert.equal(extractRegexLiteral(src), null);
  assert.equal(inspectParseNegativeLiteral(src).kind, 'host_flags');
});

test('inspectParseNegativeLiteral leaves non-literal scripts as unextracted', () => {
  assert.equal(inspectParseNegativeLiteral('/a/').kind, 'unextracted');
  assert.equal(inspectParseNegativeLiteral(wrap('var x = /a/;')).kind, 'unextracted');
  assert.equal(inspectParseNegativeLiteral(wrap('/a/; /b/;')).kind, 'unextracted');
});
