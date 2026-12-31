// Recursive-descent parser for the source grammar. Every node carries `pos`.
import { lex, CompileError } from './lexer.js';

/** How tightly each binary operator binds. */
const BINDS = new Map([['||', 1], ['&&', 2], ['==', 3], ['!=', 3], ['<', 4], ['<=', 4], ['>', 4], ['>=', 4], ['+', 5], ['-', 5], ['*', 6], ['/', 6], ['%', 6]]);
const isUpper = (s) => s >= 'A' && s < '[';

export function parse(source) {
  return new Parser(lex(source)).module();
}

class Parser {
  constructor(toks) { this.toks = toks; this.i = 0; }

  get tok() { return this.toks[this.i]; }
  err(msg, tok = this.tok) { throw new CompileError(msg, tok); }
  is(v, t = 'op') { return this.tok.t === t && this.tok.v === v; }
  kw(v) { return this.is(v, 'kw'); }
  eat(v, t = 'op') { if (this.is(v, t)) { this.i++; return true; } return false; }
  expect(v, t = 'op') {
    if (!this.eat(v, t)) this.err(`expected "${v}" but found ${this.describe()}`);
  }
  describe() {
    const NAMES = { eof: 'end of input', nl: 'a newline', str: 'a string', bytes: 'a byte string', int: 'a number' };
    return NAMES[this.tok.t] ?? `"${this.tok.v}"`;
  }
  ident(what = 'an identifier') {
    if (this.tok.t !== 'id') this.err(`expected ${what} but found ${this.describe()}`);
    return this.toks[this.i++].v;
  }
  /** Skip separators; returns true when an explicit semicolon was among them. */
  seps() {
    let semi = false;
    for (;;) {
      if (this.tok.t === 'nl') this.i++;
      else if (this.is(';')) { this.i++; semi = true; } else return semi;
    }
  }
  nl() { while (this.tok.t === 'nl') this.i++; }

  // ------------------------------------------------------------ declarations

  module() {
    const decls = [];
    this.seps();
    while (this.tok.t !== 'eof') {
      decls.push(this.declaration());
      if (this.tok.t !== 'eof' && this.tok.t !== 'nl' && !this.is(';')) this.err(`expected a new line after the declaration, found ${this.describe()}`);
      this.seps();
    }
    return decls;
  }

  declaration() {
    const pos = this.tok;
    let wire = false;
    if (this.eat('@')) {
      if (this.ident('"wire"') !== 'wire') this.err('the only attribute is @wire', pos);
      wire = true;
      this.nl();
    }
    if (this.eat('enum', 'kw')) {
      const name = this.ident();
      const variants = this.braced(() => {
        const vpos = this.tok, vname = this.ident('a case name');
        const fields = this.eat('(') ? this.list(')', () => this.type()) : [];
        let tag = null;
        if (this.eat('=')) {
          if (this.tok.t !== 'int') this.err('expected a numeric tag');
          tag = this.toks[this.i++].v;
        }
        return { name: vname, fields, tag, pos: vpos };
      });
      return { k: 'enum', name, wire, variants, pos };
    }
    if (this.eat('record', 'kw')) {
      const name = this.ident();
      return { k: 'record', name, wire, fields: this.braced(() => this.kw('mut') ? this.err('the fields of a record do not change: declare it as an object to have `mut` ones') : this.field()), pos };
    }
    if (this.eat('newtype', 'kw')) {
      const name = this.ident();
      this.expect('(');
      const base = this.type();
      this.expect(')');
      this.expect('where', 'kw');
      return { k: 'newtype', name, wire, base, pred: this.ident('a predicate function'), pos };
    }
    if (wire) this.err('@wire applies to enum, record and newtype declarations');
    if (this.eat('object', 'kw')) {
      const name = this.ident();
      return { k: 'object', name, wire, pos, fields: this.braced(() => { const mut = this.eat('mut', 'kw'); return { ...this.field(), mut }; }) };
    }
    if (this.kw('fn') || this.kw('task')) {
      const task = this.toks[this.i++].v === 'task';
      const name = this.ident();
      this.expect('(');
      const params = this.list(')', () => this.field());
      this.expect('->');
      const ret = this.type();
      return { k: 'routine', task, name, params, ret, body: this.block(), pos };
    }
    return this.err(`expected a declaration but found ${this.describe()}`);
  }

  /** The `by 2` or `by -1` of a `for`, if it has one. `by` is a name anywhere else. */
  step() {
    if (!this.eat('by', 'id')) return null;
    const pos = this.tok, down = this.eat('-');
    if (this.tok.t !== 'int') this.err(`expected a whole number to step by but found ${this.describe()}`);
    const v = this.toks[this.i++].v;
    return { k: 'int', v: down ? -v : v, pos };
  }

  field() {
    const pos = this.tok, name = this.ident('a field name');
    this.expect(':');
    return { name, type: this.type(), pos };
  }
  /** `{ item sep item ... }` with optional leading and trailing separators. */
  braced(item) {
    this.expect('{');
    const out = [];
    this.seps();
    while (!this.is('}')) {
      out.push(item());
      if (!this.is('}') && this.tok.t !== 'nl' && !this.is(';')) this.err(`expected a separator or "}" but found ${this.describe()}`);
      this.seps();
    }
    this.i++;
    return out;
  }
  /** Comma list up to `close` (the opening delimiter is already consumed). */
  list(close, item) {
    const out = [];
    this.nl();
    while (!this.is(close)) {
      out.push(item());
      this.nl();
      if (!this.eat(',')) break;
      this.nl();
    }
    this.expect(close);
    return out;
  }

  type() {
    const pos = this.tok;
    if (this.eat('(')) {
      if (this.eat(')')) return { k: 'named', name: 'Unit', args: [], pos };
      const a = this.type();
      this.expect(',');
      const b = this.type();
      this.expect(')');
      return { k: 'pair', a, b, pos };
    }
    const name = this.ident('a type');
    return { k: 'named', name, args: this.eat('<') ? this.list('>', () => this.type()) : [], pos };
  }

  // -------------------------------------------------------------- statements

  block() {
    const pos = this.tok;
    this.expect('{');
    const items = [];
    let discard = this.seps() && false;
    while (!this.is('}')) {
      items.push(this.item());
      if (!this.is('}') && this.tok.t !== 'nl' && !this.is(';')) this.err(`expected a separator or "}" but found ${this.describe()}`);
      discard = this.seps();
    }
    this.i++;
    return { k: 'block', items, discard, pos };
  }

  item() {
    const pos = this.tok;
    if (this.eat('let', 'kw')) {
      const mut = this.eat('mut', 'kw');
      let binding;
      if (this.eat('(')) {
        const a = this.ident(); this.expect(','); const b = this.ident(); this.expect(')');
        binding = [a, b];
      } else binding = this.ident('a binding name');
      const type = this.eat(':') ? this.type() : null;
      this.expect('=');
      return { k: 'let', mut, binding, type, value: this.expr(), pos };
    }
    if (this.eat('defer', 'kw')) return { k: 'defer', call: this.expr(), pos };
    if (this.tok.t === 'id' && this.toks[this.i + 1].t === 'op' && this.toks[this.i + 1].v === '=') {
      const name = this.ident();
      this.i++;
      return { k: 'assign', name, value: this.expr(), pos };
    }
    const e = this.expr();
    if ((e.k === 'index' || e.k === 'member') && this.eat('=')) return { k: 'put', target: e, value: this.expr(), pos: e.pos };
    return e;
  }

  // ------------------------------------------------------------- expressions

  expr() { return this.binary(1); }

  /** An expression of operators that bind at least as tightly as `least`. */
  binary(least) {
    let left = this.unary();
    for (;;) {
      const pos = this.tok, binds = pos.t === 'op' ? BINDS.get(pos.v) : undefined;
      if (binds === undefined || binds < least) return left;
      this.i++;
      this.nl();
      left = { k: 'binary', op: pos.v, left, right: this.binary(binds + 1), pos };
      if ((binds === 3 || binds === 4) && this.tok.t === 'op' && BINDS.get(this.tok.v) === binds) {
        this.err('comparisons cannot be chained without parentheses');
      }
    }
  }

  unary() {
    const pos = this.tok;
    if (this.eat('!')) return { k: 'unary', op: '!', value: this.unary(), pos };
    if (this.eat('-')) return { k: 'unary', op: '-', value: this.unary(), pos };
    return this.postfix();
  }

  postfix() {
    let e = this.primary();
    for (;;) {
      const pos = this.tok;
      if (this.eat('.')) {
        // keywords are ordinary names after a dot, e.g. process.spawn
        if (this.tok.t === 'kw') this.tok.t = 'id';
        e = { k: 'member', obj: e, name: this.ident('a member name'), pos };
      }
      else if (this.eat('(')) {
        const args = this.list(')', () => {
          if (this.tok.t === 'id' && this.toks[this.i + 1].t === 'op' && this.toks[this.i + 1].v === '=') {
            const name = this.ident();
            this.i++;
            return { name, value: this.expr() };
          }
          return { name: null, value: this.expr() };
        });
        e = { k: 'call', callee: e, args, pos };
      } else if (this.eat('[')) { // on the same line: a newline is a token of its own
        this.nl();
        const at = this.expr();
        this.nl();
        this.expect(']');
        e = { k: 'index', obj: e, at, pos };
      } else if (this.eat('?')) e = { k: 'try', value: e, pos };
      else return e;
    }
  }

  /** `<types>` after an uppercase name counts as type arguments only when `.` or `(` follows. */
  typeArgs() {
    const save = this.i;
    try {
      this.expect('<');
      const args = this.list('>', () => this.type());
      if (this.is('.') || this.is('(')) return args;
    } catch (e) {
      if (!(e instanceof CompileError)) throw e;
    }
    this.i = save;
    return null;
  }

  primary() {
    const pos = this.tok, t = pos.t, v = pos.v;
    if (t === 'int') { this.i++; return { k: 'int', v, pos }; }
    if (t === 'bytes') { this.i++; return { k: 'bytes', v, pos }; }
    if (t === 'str') {
      this.i++;
      const parts = v.map((part) => {
        if (typeof part === 'string') return part;
        const sub = new Parser(part);
        const e = sub.expr();
        if (sub.tok.t !== 'eof') sub.err('unexpected token in interpolation');
        return e;
      });
      return { k: 'str', parts, pos };
    }
    if (t === 'id') {
      this.i++;
      const targs = isUpper(v) && this.is('<') ? this.typeArgs() : null;
      return { k: 'name', name: v, targs, pos };
    }
    if (t === 'op') {
      if (v === '(') {
        this.i++;
        if (this.eat(')')) return { k: 'unit', pos };
        const a = this.expr();
        if (this.eat(',')) {
          const b = this.expr();
          this.expect(')');
          return { k: 'pair', a, b, pos };
        }
        this.expect(')');
        return a;
      }
      if (v === '[') { this.i++; return { k: 'list', items: this.list(']', () => this.expr()), pos }; }
      if (v === '{') return this.block();
    }
    if (t === 'kw') {
      this.i++;
      switch (v) {
        case 'true': case 'false': return { k: 'bool', v: v === 'true', pos };
        case 'if': return this.ifExpr(pos);
        case 'loop': return { k: 'loop', body: this.block(), pos };
        case 'for': {
          const name = this.ident('a loop variable');
          this.expect('in', 'kw');
          return { k: 'for', name, iter: this.expr(), by: this.step(), body: this.block(), pos };
        }
        case 'match': {
          const subject = this.expr();
          const arms = this.braced(() => {
            const apos = this.tok, pattern = this.pattern();
            this.expect('=>');
            this.nl();
            return { pattern, body: this.expr(), pos: apos };
          });
          return { k: 'match', subject, arms, pos };
        }
        case 'wait': {
          const arms = this.braced(() => {
            const apos = this.tok, source = this.ident('a source local');
            this.expect('.');
            const kind = this.ident('an event kind');
            let binding = null;
            if (this.eat('(')) { binding = this.ident('a binding'); this.expect(')'); }
            this.expect('=>');
            this.nl();
            return { source, kind, binding: binding === '_' ? null : binding, body: this.expr(), pos: apos };
          });
          if (arms.length === 0) this.err('wait needs at least one arm', pos);
          return { k: 'wait', arms, pos };
        }
        case 'spawn': return { k: 'spawn', call: this.postfix(), pos };
        case 'return': {
          const k = this.tok;
          const bare = k.t === 'nl' || k.t === 'eof' || (k.t === 'op' && [';', '}', ')', ',', ']'].includes(k.v));
          return { k: 'return', value: bare ? null : this.expr(), pos };
        }
        case 'break': return { k: 'break', pos };
        case 'continue': return { k: 'continue', pos };
      }
      this.i--;
    }
    return this.err(`expected an expression but found ${this.describe()}`);
  }

  ifExpr(pos) {
    const cond = this.expr();
    const then = this.block();
    let otherwise = null;
    const save = this.i;
    this.nl(); // `else` may follow the closing brace across a newline
    if (this.eat('else', 'kw')) {
      const epos = this.tok;
      otherwise = this.eat('if', 'kw') ? this.ifExpr(epos) : this.block();
    } else this.i = save;
    return { k: 'if', cond, then, otherwise, pos };
  }

  pattern() {
    const pos = this.tok, t = pos.t, v = pos.v;
    if (t === 'op' && v === '(') {
      this.i++;
      if (this.eat(')')) return { k: 'unit', pos };
      const a = this.pattern();
      this.expect(',');
      const b = this.pattern();
      this.expect(')');
      return { k: 'tuple', args: [a, b], pos };
    }
    if (t === 'op' && v === '-' && this.toks[this.i + 1].t === 'int') { this.i += 2; return { k: 'lit', lit: 'int', v: -this.toks[this.i - 1].v, pos }; }
    if (t === 'int') { this.i++; return { k: 'lit', lit: 'int', v, pos }; }
    if (t === 'bytes') { this.i++; return { k: 'lit', lit: 'bytes', v, pos }; }
    if (t === 'str') {
      this.i++;
      if (v.length !== 1 || typeof v[0] !== 'string') this.err('string patterns cannot interpolate', pos);
      return { k: 'lit', lit: 'str', v: v[0], pos };
    }
    if (t === 'kw' && (v === 'true' || v === 'false')) { this.i++; return { k: 'lit', lit: 'bool', v: v === 'true', pos }; }
    if (t === 'id') {
      this.i++;
      if (v === '_') return { k: 'wild', pos };
      let qualifier = null, name = v;
      if (this.eat('.')) { qualifier = v; name = this.ident('a case name'); }
      if (!isUpper(name)) {
        if (qualifier) this.err('expected a case name', pos);
        return { k: 'bind', name, pos };
      }
      const args = this.eat('(') ? this.list(')', () => this.pattern()) : [];
      return { k: 'case', qualifier, name, args, pos };
    }
    return this.err(`expected a pattern but found ${this.describe()}`);
  }
}
