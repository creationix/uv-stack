// One small function of the UVStack compiler at every stage of being compiled, for the figures of
// blog/compiler.md. test/site.test.js checks the source, the tokens and the stack code against the
// compiler. The register code is what the VM made of that stack code when the article was written.

export const SOURCE = `fn word_end(src: Bytes, from: Int) -> Int {
  let mut end = from
  loop {
    if !is_word(byte(src, end)) { break }
    end = end + 1
  }
  end
}`

export const TREE = `word_end(src: Bytes, from: Int) -> Int
├ let mut end
│ └ from
├ loop
│ ├ if
│ │ ├ not
│ │ │ └ call is_word
│ │ │   └ call byte
│ │ │     ├ src
│ │ │     └ end
│ │ └ break
│ └ end =
│   └ +
│     ├ end
│     └ 1
└ end`

/** As generated: `p0` is src, `p1` is from, `l0` is end. */
export const RAW = ['GET 1', 'SET 2', 'GETR 0', 'GET 2', 'CALL byte', 'CALL is_word', 'NOT', 'JFALSE 9', 'JMP 14', 'GET 2', 'INT 1', 'IADD', 'SET 2', 'JMP 2', 'GET 2', 'RET']

/** The stack code of the module: what `word_end` runs, with the two functions it calls. */
export const STACK = {
  word_end: ['GET 1', 'SET 1', 'GETR 0', 'GET 1', 'CALL byte', 'CALL is_word', 'JFALSE 9', 'INC 1 1', 'JMP 2', 'GET 1', 'RET'],
  byte: ['GETR 0', 'GET 1', 'NATIVE core.bytes.get', 'SWITCH 6 4', 'NATIVE core.byte.to_int', 'JMP 7', 'INT -1', 'RET'],
  is_word: ['GET 0', 'INT 97', 'JILT 7', 'GET 0', 'INT 122', 'ILE', 'JMP 26', 'GET 0', 'INT 65', 'JILT 14', 'GET 0', 'INT 90', 'ILE', 'JMP 15', 'BOOL 0', 'JTRUE 20', 'GET 0', 'INT 95', 'EQ', 'JMP 21', 'BOOL 1', 'JTRUE 25', 'GET 0', 'CALL is_digit', 'JMP 26', 'BOOL 1', 'RET'],
  is_digit: ['GET 0', 'INT 48', 'JILT 7', 'GET 0', 'INT 57', 'ILE', 'JMP 8', 'BOOL 0', 'RET'],
}

/** Register code: operation, a, b, c, as native/src/lower.zig defines them. `s` are scalars and `r` references. */
export const REGISTERS = {
  word_end: [
    ['byte_at', 2, 0, 0, 4, 3], ['ext'], ['jmp', 4], ['loadi', 2, -1], ['mov', 1, 2], ['call', 'is_word', 1, 1], ['ext'],
    ['jeqi', 1, 0, 10], ['addi', 0, 0, 1], ['loop', 0], ['ret', 0],
  ],
  is_word: [
    ['jlti', 0, 97, 4], ['loadi', 2, 122], ['le', 1, 0, 2], ['ret', 1], ['jlti', 0, 65, 8], ['loadi', 2, 90], ['le', 1, 0, 2],
    ['jmp', 9], ['loadi', 1, 0], ['jnei', 1, 0, 13], ['loadi', 2, 95], ['eq', 1, 0, 2], ['jmp', 14], ['loadi', 1, 1],
    ['jnei', 1, 0, 22], ['jlti', 0, 48, 19], ['loadi', 3, 57], ['le', 2, 0, 3], ['jmp', 20], ['loadi', 2, 0], ['mov', 1, 2],
    ['ret', 1], ['loadi', 1, 1], ['ret', 1],
  ],
}
