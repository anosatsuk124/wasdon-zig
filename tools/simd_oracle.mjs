// Regenerate the SIMD differential fixture with Node and wasm-tools on PATH.
// wasm-tools assembles the mnemonics. The host WebAssembly engine supplies
// the expected bytes. The Zig suite consumes the fixture without either tool.
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { gzipSync } from 'node:zlib'
import { fileURLToPath } from 'node:url'
import { execFileSync } from 'node:child_process'

const src = new URL('../src/wasm/opcode.zig', import.meta.url)
const table = readFileSync(src, 'utf8').split('pub const SimdOp =')[1]
const ops = [...table.matchAll(/^    (\w+) = (0x\w+),/gm)]
const ramp = Array.from({ length: 16 }, (_, i) => i)
const bytes = (...values) =>
  Buffer.from(Array.from({ length: 16 }, (_, i) => values[i % values.length]))
function lanes(width, values, floating = false) {
  const result = Buffer.alloc(16)
  for (let i = 0; i < 16 / width; i++) {
    const value = values[i % values.length]
    if (floating && width === 4) result.writeFloatLE(value, i * width)
    else if (floating) result.writeDoubleLE(value, i * width)
    else if (width === 8)
      result.writeBigUInt64LE(BigInt.asUintN(64, BigInt(value)), i * width)
    else result.writeUIntLE(value >>> 0, i * width, width)
  }
  return result
}
const pairs = [
  [bytes(...ramp), bytes(31, 16, 15, 8, 7, 0, 255, 128)],
  [
    bytes(0x80, 0x7f, 0xff, 0, 1, 0xfe, 0x81, 2),
    bytes(0xff, 2, 0x7f, 0x80, 1, 0xfe, 0, 0x81),
  ],
  [
    lanes(2, [0x8000, 0x7fff, 0xffff, 0, 1, 0x4000, 0xeeee, 0x0101]),
    lanes(2, [0x8000, 0x7fff, 1, 0xffff]),
  ],
  [
    lanes(4, [0x80000000, 0x7fffffff, 0xffffffff, 0]),
    lanes(4, [0xffffffff, 2, 0x80000000, 0]),
  ],
  [
    lanes(8, [-(1n << 63n), (1n << 63n) - 1n]),
    lanes(8, [-1n, 0x1234abcd1234abcdn]),
  ],
  [lanes(4, [-0, +0, NaN, Infinity], true), lanes(4, [+0, -0, 1, NaN], true)],
  [
    lanes(4, [-Infinity, -1.5, 2.5, 3.5], true),
    lanes(4, [-0.5, 1.5, 0, -3.5], true),
  ],
  [
    lanes(4, [2147483648, 4294967296, 4294967040, -2147483904], true),
    lanes(4, [0, -2, Infinity, -Infinity], true),
  ],
  [lanes(8, [-0, +0], true), lanes(8, [+0, -0], true)],
  [lanes(8, [NaN, -Infinity], true), lanes(8, [1, NaN], true)],
  [lanes(8, [-1.5, 2.5], true), lanes(8, [0.5, -3.5], true)],
  [
    lanes(8, [4294967296, -2147483649], true),
    lanes(8, [Infinity, 4294967295.75], true),
  ],
  [lanes(8, [-0.375, -0.5], true), lanes(8, [0.5, -0], true)],
  [bytes(0xff), bytes(0xff)],
]
// For each integer width cover every ordered pair of the eight edge values.
// Lane rotations put different values in the two words of each operand.
for (const size of [1, 2, 4, 8]) {
  const bits = 8 * size
  const sign = 1n << BigInt(bits - 1)
  const edges = [0n, 1n, -1n, -sign, sign - 1n, 0x7fn, 0x80n, 0xffn]
    .map((x) => BigInt.asUintN(bits, x))
    .map((x) => (size === 8 ? x : Number(x)))
  for (let offset = 0; offset < edges.length; offset++) {
    for (let start = 0; start < edges.length; start += 16 / size) {
      const operand = (delta) =>
        lanes(
          size,
          edges.map((_, i) => edges[(i + start + delta) % edges.length]),
        )
      pairs.push([operand(0), operand(offset)])
    }
  }
}
for (const size of [4, 8]) {
  const edges = [-0, 0, -0.5, 1.5, -Infinity, Infinity, NaN, 4294967296]
  for (let offset = 0; offset < edges.length; offset++) {
    for (let start = 0; start < edges.length; start += 16 / size) {
      const operand = (delta) =>
        lanes(
          size,
          edges.map((_, i) => edges[(i + start + delta) % edges.length]),
          true,
        )
      pairs.push([operand(0), operand(offset)])
    }
  }
}
pairs.push(
  [
    lanes(4, [0x7f800001, 0xffa00001, 0x7fc12345, 0x80000000]),
    lanes(4, [0x7fc00002, 0x7f800000, 0x80000000, 0]),
  ],
  [
    lanes(8, [0x7ff0000000000001n, 0xfff8123456789abcn]),
    lanes(8, [0xfff0000000000001n, 0n]),
  ],
)
const inputs = pairs.map(([a, b]) =>
  Buffer.concat([a, b, bytes(0xc3, 0x3c, 0x0f, 0xf0, 0x55, 0xaa)]),
)
const records = [Buffer.of(inputs.length), ...inputs]
const u32 = (x) => {
  const b = Buffer.alloc(4)
  b.writeUInt32LE(x)
  return b
}
const dir = mkdtempSync(join(tmpdir(), 'wasdon-simd-'))
const out = new URL(
  '../src/translator/testdata/simd-oracle.gz',
  import.meta.url,
)
const get = (type, addr) => `i32.const ${addr} ${type}.load`
try {
  for (const [, name, hex] of ops) {
    const code = Number(hex),
      split = name.indexOf('_'),
      shape = name.slice(0, split),
      op = name.slice(split + 1)
    const mnemonic = shape + '.' + op
    const width = Number(shape.match(/^[if](\d+)/)?.[1] ?? 0)
    const scalar = shape.startsWith('f')
      ? 'f' + width
      : width === 64
        ? 'i64'
        : 'i32'
    let variants = 1
    if (op.includes('lane'))
      variants = 128 / (width || Number(op.match(/\d+/)[0]))
    let wat = '(module (memory (export "memory") 1) (func (export "init"))'
    const arithmetic =
      shape.startsWith('f') &&
      /^(min|max|ceil|floor|sqrt|div|trunc|nearest|add|sub|mul|demote_f64x2_zero|promote_low_f32x4)$/.test(
        op,
      )
    for (let lane = 0; lane < variants; lane++) {
      let body,
        result = 'v128'
      if (op.startsWith('store')) {
        body = `i32.const 64 ${get('v128', 0)} ${mnemonic} offset=1 ${variants > 1 ? lane : ''}`
        result = null
      } else if (op.startsWith('load')) {
        body = `i32.const 0 ${variants > 1 ? get('v128', 16) : ''} ${mnemonic} offset=1 ${variants > 1 ? lane : ''}`
      } else if (op === 'const') {
        body = 'v128.const i8x16 ' + [...ramp].reverse().join(' ')
      } else if (op === 'splat') body = get(scalar, 0) + ' ' + mnemonic
      else if (op.startsWith('extract')) {
        body = get('v128', 0) + ' ' + mnemonic + ' ' + lane
        result = scalar
      } else if (op.startsWith('replace'))
        body =
          get('v128', 0) + ' ' + get(scalar, 16) + ' ' + mnemonic + ' ' + lane
      else {
        const unary =
          /^(abs|neg|popcnt|all_true|bitmask|not|any_true|ceil|floor|trunc|nearest|sqrt|extadd_|extend_|demote_|promote_|convert_|trunc_sat_)/.test(
            op,
          )
        body = get('v128', 0) + ' '
        if (!unary)
          body += get(/^(shl|shr)/.test(op) ? 'i32' : 'v128', 16) + ' '
        if (op === 'bitselect') body += get('v128', 32) + ' '
        body += mnemonic
        if (op === 'shuffle')
          body += ' 31 0 8 16 15 23 7 2 30 17 9 14 24 1 5 28'
        if (/^(all_true|bitmask|any_true)$/.test(op)) result = 'i32'
      }
      wat += ` (func (export "v${lane}") ${result ? 'i32.const 64 ' : ''}${body} ${result ? result + '.store' : ''})`
    }
    const file = join(dir, 'op.wasm')
    execFileSync(
      process.env.WASM_TOOLS || 'wasm-tools',
      ['parse', '-', '-o', file],
      { input: wat + ')' },
    )
    const binary = readFileSync(file)
    const { instance } = await WebAssembly.instantiate(binary)
    const mem = new Uint8Array(instance.exports.memory.buffer)
    records.push(
      Buffer.of(code, variants, arithmetic ? width / 8 : 0),
      u32(binary.length),
      binary,
    )
    for (let v = 0; v < variants; v++)
      for (const input of inputs) {
        mem.set(input)
        mem.fill(0x5a, 64, 84)
        instance.exports['v' + v]()
        records.push(Buffer.from(mem.subarray(64, 84)))
      }
  }
  writeFileSync(out, gzipSync(Buffer.concat(records), { level: 9 }))
  execFileSync(process.env.WASM_TOOLS || 'wasm-tools', [
    'parse',
    fileURLToPath(
      new URL('../src/translator/testdata/simd-control.wat', import.meta.url),
    ),
    '-o',
    fileURLToPath(
      new URL('../src/translator/testdata/simd-control.wasm', import.meta.url),
    ),
  ])
} finally {
  rmSync(dir, { recursive: true, force: true })
}
