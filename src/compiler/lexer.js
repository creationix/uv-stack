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
const PUNCT2 = new Set(['->', '=>', '==', '!=', '<=', '>=', '&&', '||']);
const PUNCT1 = new Set('+-*/%<>=!.,:;(){}[]?@');
const NUMBER = /0x[0-9a-fA-F]+(?:_[0-9a-fA-F]+)*|[0-9]+(?:_[0-9]+)*/y, WORD = /[A-Za-z_][A-Za-z0-9_]*/y, COMMENT = /[^\n]*/y;
// A newline directly after one of these continues the current construct.
// `>` is not among them: it also closes type arguments, as in a record's
// `items: List<Item>`, where the line ends. The parser skips a newline after
// any binary operator, so a comparison still continues.
const CONTINUES = new Set(['+', '-', '*', '/', '%', '==', '!=', '<', '<=', '>=', '&&', '||', '!', ',', '->', '=>', '=', ':', '.']);
const SIMPLE_ESC = { '\\': 92, '"': 34, n: 10, r: 13, t: 9, 0: 0 };

export function lex(src, line0 = 1, col0 = 1) {
  const toks = [];
  const open = []; // delimiter stack; newlines are whitespace inside ( and [
  // Only a newline starts a line, so a column is the distance from where its line began.
  let p = 0, line = line0, base = 1 - col0;
  const pos = () => ({ line, col: p - base + 1 });
  const err = (msg, at = pos()) => { throw new CompileError(msg, at); };
  const adv = (n = 1) => { p += n; };
  /** The match of a sticky expression here, stepped over. */
  const take = (re) => { re.lastIndex = p; const text = re.exec(src)[0]; p += text.length; return text; };
  const skip = () => { if (src[p++] === '\n') { line++; base = p; } };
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
    if (c === '/' && src[p + 1] === '/') { take(COMMENT); continue; }
    if (c === '\n') {
      adv();
      line++;
      base = p;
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
        if (ch !== '\\') {
          const from = p;
          while (p < src.length && src[p] !== '"' && src[p] !== '\\' && src[p] !== '\n') p++;
          cur += src.slice(from, p);
          continue;
        }
        adv();
        if (src[p] === '(') {
          // interpolation: find the matching parenthesis, skipping nested strings
          const start = p + 1, startPos = (adv(), pos());
          let depth = 1;
          while (depth > 0) {
            if (p >= src.length || src[p] === '\n') err('unterminated interpolation', at);
            if (src[p] === '"') { // only here can the scan step over a newline: the inner source is refused below
              adv();
              while (p < src.length && src[p] !== '"') { if (src[p] === '\\') skip(); skip(); }
            }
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
    if (c >= '0' && c <= '9') {
      const digits = take(NUMBER);
      if (/[A-Za-z0-9_]/.test(src[p] ?? '')) err('malformed integer literal', at);
      push('int', BigInt(digits.replaceAll('_', '')), at);
      continue;
    }
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c === '_') {
      const word = take(WORD);
      push(KEYWORDS.has(word) ? 'kw' : 'id', word, at);
      continue;
    }
    const two = src.slice(p, p + 2), op = PUNCT2.has(two) ? two : c;
    if (op === c && !PUNCT1.has(c)) err(`unexpected character ${JSON.stringify(char())}`);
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
