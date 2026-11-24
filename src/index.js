// Public API.
export { compile } from './compiler/compile.js';
export { CompileError } from './compiler/lexer.js';
export { assemble, disassemble, AsmError } from './asm.js';
export { encodeModule, decodeModule, FormatError } from './module.js';
export { verify, VerifyError } from './verify.js';
export { Runtime, RunError, run } from './vm.js';
export { Source } from './source.js';
export { encode, decode, DECODE_ERRORS } from './wire.js';
export { encodeJson, decodeJson } from './json.js';
export { Trap } from './values.js';
export * as types from './types.js';
export * as std from './std.js';
