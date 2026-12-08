# Fixed-width WebAssembly SIMD

Wasdon accepts all 236 fixed-width SIMD instructions in the WebAssembly
`0xFD` opcode space. A `v128` is a 128-bit value. The instruction selects
the lane shape, so the same value can be written as sixteen bytes and read
as two doubles without a conversion. The binary decoder reads the
subopcode as a `u32` LEB128, including for opcodes above 127. A lane index
must fit its shape, and each shuffle selector must be in the range 0–31.
Reserved and relaxed-SIMD subopcodes produce `UnknownOpcode`.
[WebAssembly binary instructions](https://webassembly.github.io/spec/core/binary/instructions.html)

## Values, calls and constant initialization

Each vector owns two adjacent `SystemInt64` heap slots. The first holds
bytes 0–7 in little-endian order and the second holds bytes 8–15. The
symbol for the high word has the low word's name followed by `<hi>`.
A vector copy takes two Udon `COPY` instructions. Immutable constants
reuse a slot pair. The init routine decodes their nonzero words from
`__kpool_b64`, including constants in global initializers. Zero words
use the default `Int64` value.

A vector occupies one Wasm stack position throughout lowering. Locals,
globals, block results, select operands, parameters and return registers
all carry the pair together. Both untyped and explicitly typed `select`
work. Indirect dispatch compares the original Wasm signatures, including
the distinction between one vector and two integer arguments. Saving a
live vector for recursion adds two words to the frame. The default
typed-frame pass stores them in `SystemInt64Array` columns allocated at
initialization. Normal vector operations allocate no managed arrays.

Function imports that call a Udon extern use its scalar ABI. To exchange
a vector with a host import, pass two `i64` words or pass its address in
linear memory. Blocks and loops accept vector parameters and results in tuples
with scalar and reference values. Direct and indirect tail calls preserve both
words of each vector argument and result. [Calls and returns](spec_call_return_conversion.md)

## Memory32

| Operation | Bytes checked | Effect |
|---|---:|---|
| Full load or store | 16 | Read or write both little-endian words |
| Extending load | 8 | Sign- or zero-extend each source lane to twice its width |
| Splat load | 1, 2, 4 or 8 | Repeat the loaded lane across the vector |
| Zero load | 4 or 8 | Load the low bits and clear the remaining bits |
| Lane load or store | 1, 2, 4 or 8 | Replace one vector lane or write that lane to memory |

Memory32 adds the unsigned base and offset in 33 bits. For Memory64 the
effective start is their unsigned 65-bit sum. A base or offset above the
managed array limit traps before the addition. The bounds check compares the exclusive end with the
current page count times 65,536 in `i64`. Only after that check does the
translator narrow the address for the byte array. The final valid
unaligned access succeeds. A failed check enters the Wasm trap path
before any bytes are written. A full load uses two
`BitConverter.ToInt64` reads. Full stores reuse the scalar store array
and `Buffer.BlockCopy`. [Linear memory](spec_linear_memory.md)

## Lane operations

Wordwise logic, `i64x2.add` and `i64x2.sub` operate directly on the two
halves. Lane extracts and replacements use shifts and masks. Other
multi-lane arithmetic is expanded into module-local scalar Wasm helpers
before call-graph analysis. Reachable uses of the same opcode share its
helper, even when shuffle masks differ. The shuffle mask is the third
vector argument. Extending loads reuse the corresponding low-half
widening helper. All the arithmetic uses existing scalar Udon externs.

- Integer add, subtract, multiply, negate and absolute value wrap to the
  lane width. Shift counts use their low 3, 4, 5 or 6 bits.
- Saturating operations compute before clamping. Both narrow variants
  read signed source lanes. The unsigned variant clamps to the unsigned
  destination range. Rounded Q15 multiplication maps the product of two
  `-32768` inputs to `32767`.
- Comparisons produce all-zero or all-one lanes. Bitmask places the sign
  bit of lane zero in bit zero. Swizzle produces zero for indices at
  least 16.
- Float absolute value and negation operate on the sign bit. Pseudo-min
  and pseudo-max select the first operand for ties and unordered
  comparisons, preserving its bits. Ordinary min and max propagate NaNs
  and order negative zero below positive zero. Rounding uses ties to even
  for `nearest`. Arithmetic results quiet signaling NaNs, including when
  the underlying method returns a NaN operand unchanged. [Mono Math implementation](https://github.com/mono/mono/blob/main/mcs/class/referencesource/mscorlib/system/math.cs)
- Saturating float-to-integer conversion produces zero for NaN and
  clamps out-of-range inputs. Demotion and truncation with the
  `_zero` suffix clear the upper lanes.

[WebAssembly execution semantics](https://webassembly.github.io/spec/core/exec/instructions.html)

## Conformance and cost

The test corpus contains a Wasm module for every fixed-width opcode.
The suite runs 370 opcode and immediate combinations on 128 input sets,
for 47,360 comparisons with a native WebAssembly engine. The cases include the ordered pairs of integer edge
values, signed zeros, infinities, signaling and quiet NaNs, shift counts
above the lane width and values beyond the float conversion limits.
Every module goes through the binary parser, translator, Udon checker
and VM. Run `node tools/simd_oracle.mjs` with `wasm-tools` on the path to
regenerate the fixtures. The regular Zig suite reads the checked-in
fixtures.

The dot-product test compares the reduction of 32 signed 16-bit products
with a scalar reference. On Udon the cost depends on the scalar externs
needed to unpack and reduce the lanes. [Dot-product measurements](benchmarks.md#fixed-width-simd-dot-product)
