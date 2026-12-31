// Source lexer. Produces tokens { t, v, line, col } where t is one of
// id, kw, int, str, bytes, op, nl, eof. A str token's value is a list of
// parts: plain strings and token arrays for `\(expr)` interpolations.

export class CompileError extends Error {
  constructor(message, pos) {
    super(pos ? `${pos.line}:${pos.col}: ${message}` : message);
    this.pos = pos;
  }
}

export const KEYWORDS = new Set(('fn task enum record object newtype where let mut if else loop for in match wait spawn defer ' +
  'return break continue true false').split(' '));
const PUNCT = ['->', '=>', '==', '!=', '<=', '>=', '&&', '||', ...'+-*/%<>=!.,:;(){}[]?@'];
// A newline directly after one of these continues the current construct.
// `>` is not among them: it also closes type arguments, as in a record's
// `items: List<Item>`, where the line ends. The parser skips a newline after
// any binary operator, so a comparison still continues.
const CONTINUES = new Set(['+', '-', '*', '/', '%', '==', '!=', '<', '<=', '>=', '&&', '||', '!', ',', '->', '=>', '=', ':', '.']);
const SIMPLE_ESC = { '\\': 92, '"': 34, n: 10, r: 13, t: 9, 0: 0 };

export function lex(src, line0 = 1, col0 = 1) {
  const toks = [];
  const open = []; // delimiter stack; newlines are whitespace inside ( and [
  let p = 0, line = line0, col = col0;
  const pos = () => ({ line, col });
  const err = (msg, at = pos()) => { throw new CompileError(msg, at); };
  const adv = (n = 1) => { for (let i = 0; i < n; i++) { if (src[p++] === '\n') { line++; col = 1; } else col++; } };
  const char = () => (p < src.length ? String.fromCodePoint(src.codePointAt(p)) : ''); // whole, for a message
  const push = (t, v, at) => toks.push({ t, v, line: at.line, col: at.col });

  const escape = (bytesMode) => {
    // src[p] is the character after the backslash; returns a code point / byte
    const c = src[p], at = pos();
    if (c in SIMPLE_ESC) { adv(); return SIMPLE_ESC[c]; }
    if (bytesMode && c === 'x') {
      const h = src.slice(p + 1, p + 3);
      if (!/^[0-9a-fA-F]{2}$/.test(h)) err('\\x needs two hex digits', at);
      adv(3);
      return parseInt(h, 16);
    }
    if (!bytesMode && c === 'u') {
      const m = /^u\{([0-9a-fA-F]{1,6})\}/.exec(src.slice(p, p + 9));
      const cp = m ? parseInt(m[1], 16) : -1;
      if (cp < 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) err('invalid \\u{...} escape', at);
      adv(m[0].length);
      return cp;
    }
    return err(`unknown escape \\${char()}`, at);
  };

  while (p < src.length) {
    const c = src[p], at = pos();
    if (c === ' ' || c === '\t' || c === '\r') { adv(); continue; }
    if (c === '/' && src[p + 1] === '/') { while (p < src.length && src[p] !== '\n') adv(); continue; }
    if (c === '\n') {
      adv();
      const top = open[open.length - 1], prev = toks[toks.length - 1];
      if (top === '(' || top === '[' || !prev || prev.t === 'nl') continue;
      if (prev.t === 'op' && CONTINUES.has(prev.v)) continue;
      push('nl', '\n', at);
      continue;
    }
    if (c === 'b' && src[p + 1] === '"') {
      adv(2);
      const out = [];
      for (;;) {
        if (p >= src.length || src[p] === '\n') err('unterminated byte literal', at);
        const ch = src[p];
        if (ch === '"') { adv(); break; }
        if (ch === '\\') { adv(); out.push(escape(true)); continue; }
        if (ch.charCodeAt(0) > 126 || ch.charCodeAt(0) < 32) err('byte literals hold ASCII characters; use \\xHH');
        out.push(ch.charCodeAt(0));
        adv();
      }
      push('bytes', Uint8Array.from(out), at);
      continue;
    }
    if (c === '"') {
      adv();
      const parts = [];
      let cur = '';
      for (;;) {
        if (p >= src.length || src[p] === '\n') err('unterminated string literal', at);
        const ch = src[p];
        if (ch === '"') { adv(); break; }
        if (ch !== '\\') { const cp = src.codePointAt(p); cur += String.fromCodePoint(cp); adv(cp > 0xffff ? 2 : 1); continue; }
        adv();
        if (src[p] === '(') {
          // interpolation: find the matching parenthesis, skipping nested strings
          const start = p + 1, startPos = (adv(), pos());
          let depth = 1;
          while (depth > 0) {
            if (p >= src.length || src[p] === '\n') err('unterminated interpolation', at);
            if (src[p] === '"') { adv(); while (p < src.length && src[p] !== '"') { if (src[p] === '\\') adv(); adv(); } }
            else if (src[p] === '(') depth++;
            else if (src[p] === ')') depth--;
            adv();
          }
          if (cur) parts.push(cur);
          cur = '';
          parts.push(lex(src.slice(start, p - 1), startPos.line, startPos.col));
        } else cur += String.fromCodePoint(escape(false));
      }
      if (cur || parts.length === 0) parts.push(cur);
      push('str', parts, at);
      continue;
    }
    if (/[0-9]/.test(c)) {
      const m = /^(?:0x[0-9a-fA-F]+(?:_[0-9a-fA-F]+)*|[0-9]+(?:_[0-9]+)*)/.exec(src.slice(p));
      adv(m[0].length);
      if (/[A-Za-z0-9_]/.test(src[p] ?? '')) err('malformed integer literal', at);
      push('int', BigInt(m[0].replaceAll('_', '')), at);
      continue;
    }
    if (/[A-Za-z_]/.test(c)) {
      const m = /^[A-Za-z_][A-Za-z0-9_]*/.exec(src.slice(p));
      adv(m[0].length);
      push(KEYWORDS.has(m[0]) ? 'kw' : 'id', m[0], at);
      continue;
    }
    const op = PUNCT.find((s) => src.startsWith(s, p));
    if (!op) err(`unexpected character ${JSON.stringify(char())}`);
    adv(op.length);
    if ('([{'.includes(op)) open.push(op);
    else if (')]}'.includes(op)) open.pop();
    push('op', op, at);
  }
  push('eof', null, pos());
  return toks;
}

/** Parse a standalone `b"..."` literal (used by the assembler's CONST). */
export function parseBytesLiteral(text) {
  const toks = lex(text);
  if (toks.length !== 2 || toks[0].t !== 'bytes') throw new CompileError(`not a byte literal: ${text}`);
  return toks[0].v;
}
