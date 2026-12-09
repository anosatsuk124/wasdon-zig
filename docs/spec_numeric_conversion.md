# Numeric Conversion

How WASM's numeric instructions map to Udon externs. Udon has no arithmetic
of its own: every operation is an `EXTERN` on a .NET method, each slot holds
a value of one .NET type, and a slot can only be read as the type it was
last written with (`docs/udon_vm.md` §3).

## 1. Representation

| WASM type | Udon type |
|---|---|
| `i32` | `SystemInt32` |
| `i64` | `SystemInt64` |
| `f32` | `SystemSingle` |
| `f64` | `SystemDouble` |

The table gives the default representations. Locals, stack expressions, and
private direct-call parameters and single results can use `SystemUInt32` or
`SystemUInt64`. The translator models assignments, operands and call sites
as edges in a graph. A minimum cut selects where to pay for a conversion,
using loop and call weights to estimate how often an edge executes.
Constants and typed memory reads can supply either domain directly.
A local reused for loaded words and pointer arithmetic can have disjoint
live ranges. When a loaded range feeds unsigned operations, it can use
its own slot. Uses reached by both kinds of definition share a slot.

Opaque host references travel through the guest's `i32` ABI. The translator
traces host results and fields through copies, selects, structured branches
and direct or indirect calls to a fixed point. A numeric instruction starts
a fresh scalar value. Locals that can receive opaque references retain their host representation.
Independent numeric expressions can use native unsigned shifts, rotations
and comparisons.
`--without unsigned_locals` selects the signed lowering.

Unsigned constants and full-width loads can enter this representation
directly. A load followed by modular arithmetic can stay unsigned through
constant operands to a logical shift, ordering comparison or unsigned assignment.
An unsigned byte or halfword can widen directly to either unsigned word type.
The domain analysis gives eligible loads a result with no intrinsic preference
for either representation. Stores accept either domain without conversion,
so an unsigned value can stay unsigned through a memory write.
`--without unsigned_memory` disables representation selection at the load
site. Consumers can still request an unsigned pending load directly.
Wrapping to `UInt32` masks the low word before the checked conversion. A
proof that the high half is zero removes the mask.
A known nonnegative value crosses the signed boundary with one checked
conversion. An arbitrary signed `i32` widens to `Int64`, masks to 32 bits
and converts to `UInt32`. For the reverse conversion and the 64-bit pair,
the low half of the range converts directly. In the high half, the lowerer
clears the sign bit, converts and restores that bit in the destination type.
Wrapping an arbitrary `UInt64` to signed `Int32` can copy the low four bytes
through the typed staging arrays. Integer division by zero traps in either
representation. The catalog supplies native
unsigned division at both widths. A remainder can use
`a - (a / b) * b` in the unsigned representation.

Comparison results are `SystemBoolean` and stay that way until used as a
number (`docs/spec_call_return_conversion.md` §5).

An `i32` local may keep the `SystemInt16` or `SystemUInt16` representation
of a matching halfword load. Every write must fit the chosen representation,
including copies from other locals and constants. The selection pass weighs
loads and stores against consumers that need widening. Loop uses carry
more weight, and uses in conditional arms carry less weight than an
unconditional use at the same loop depth.

Native halfword comparisons, bitwise operations and eligible arithmetic
read the narrow slot directly. Numeric results still have Wasm `i32`
semantics. Unsigned ordering of a sign-extended halfword and products
that can exceed the signed `Int32` range use the wide lowering. A
branch can test a halfword directly. Stores in loops or at multiple sites
can share a typed staging array. A lone store outside a loop uses the
existing word staging array to avoid an additional initializer.
Recursive calls save the physical slot type when
the catalog supports it. Disable the local representation with
`--without short_locals`. Disabling `short_operators` or `pending_loads`
also disables it.

Executed EXTERN counts against `2f65ad7` use the stock fixture scenarios.

| Pass | Workload | Baseline externs | Enabled externs | Externs with pass disabled |
|---|---|---:|---:|---:|
| `short_locals` | `rhai-bench-rs` | 108,499,736 | 108,498,402 | 108,499,736 |
| `short_locals` | `mruby-bench` | 24,791,765 | 24,791,176 | 24,791,765 |

[Full benchmark results](benchmarks.md#address-guards-memory-transfers-and-halfword-locals)

## 2. Direct mappings

One extern each.

| WASM | Extern |
|---|---|
| `add sub mul` (all types) | `op_Addition` `op_Subtraction` `op_Multiplication` |
| `i32/i64.div_s`, `f32/f64.div` | `op_Division` |
| `and or xor` | `op_LogicalAnd` `op_LogicalOr` `op_LogicalXor` |
| `shl`, `shr_s` | `op_LeftShift`, `op_RightShift` (count is `Int32`) |
| `eq ne lt_s le_s gt_s ge_s`, float comparisons | `op_Equality` … `op_GreaterThanOrEqual` |
| `eqz` | `op_Equality` with constant 0 |
| `f32.abs neg sqrt ceil floor nearest min max` | `Math.Abs`, `op_UnaryMinus`, `Mathf.Sqrt/Ceil/Floor/Round`, `Math.Min/Max` |
| `f64.abs neg sqrt ceil floor trunc nearest min max` | `Math.Abs`, `op_UnaryMinus`, `Math.Sqrt/Ceiling/Floor/Truncate/Round/Min/Max` |
| `i64.extend_i32_s` | `Convert.ToInt64(Int32)` |
| `f32/f64.convert_i32_s/i64_s` | `Convert.ToSingle/ToDouble` |
| `f32.demote_f64`, `f64.promote_f32` | `Convert.ToSingle(Double)`, `Convert.ToDouble(Single)` |
| `reinterpret` | `BitConverter.SingleToInt32Bits`, `Int32BitsToSingle`, `DoubleToInt64Bits`, `Int64BitsToDouble` |

.NET integer operators wrap, and shift operators mask the count to the
operand width — both as WASM requires. `Math.Round` rounds half to even, as
`nearest` requires. Udon exposes no `op_OnesComplement`; compilers emit
`xor -1` for bitwise not, which maps directly.

Integer operations on two constants are folded, and operations with an
identity operand (`x + 0`, `x * 1`, `x & -1`, shifts by 0) emit nothing.

With `extern_fusions` enabled, a widened signed 32-bit product uses
`Math.BigMul`. A signed quotient and remainder on the same stable inputs
can share a `Math.DivRem` in straight-line code. If the remainder comes
first, the lowering requires proof that computing the quotient cannot
introduce a signed overflow trap. An integer comparison selecting its two
operands can use `Math.Min` or `Math.Max` in the matching representation.
For unsigned ordering in signed slots, a nonnegative operand permits a
sign test on the other operand. If its sign bit is set, that operand is
the unsigned maximum. Otherwise signed min and max give the same result.
A zero test of `x >>> n` can test `x & (-1 << n)` directly.
Power-of-two unsigned divisors use a shift or mask. Integer absorbing
identities evaluate outstanding loads before dropping their values.
Float constant arithmetic preserves signed zero and leaves arithmetic
with a NaN result to the runtime. A signed-fit proof lets a 64-bit shift
count convert to `Int32` directly because the shift masks its own count.

## 3. Unsigned operations in the signed domain

Each stack entry carries a *non-negative* flag: set for non-negative
constants, results of `load8_u` / `load16_u`, logical shifts by a constant
≥ 1, `and` with a non-negative operand, comparison results, `memory.size`.
When both operands are known non-negative the signed operation is used
unchanged.

The forward analysis in `src/translator/dataflow.zig` starts declared
locals at zero. Parameters of private direct callees inherit intervals and
known bits shared by all incoming arguments. Indirect entry points and
recursive call-graph components start with unknown parameters. The analysis
tracks exact integer bits, known-zero bits, signed non-negativity, unsigned intervals
for `i32`, and whether an `i64` fits in a signed `i32`. A literal initializer
of a private immutable global supplies an exact value. Imported and exported
globals and globals aliased by host fields retain their runtime reads.
For a private mutable global, the initializer and every reachable write
must preserve its inferred alignment. A successful memory access bounds
the base by the backing array's maximum length minus the offset and access
width. This bound can carry into later address arithmetic.

Each reachable branch contributes its locals and carried values to its
target. A join keeps constants that agree, intersects known-zero bits and
takes the smaller lower bound and larger upper bound. For example, the true edge of
`x <u 16` bounds the same local by 15. The fall-through edge of
`br_if (x <s 0)` establishes that `x` is non-negative. Assigning to
`x` invalidates comparisons still on the stack that refer to its old value.
Comparisons between two locals also refine both incoming intervals. For
example, on the true edge of `x <u y`, the maximum of `x` is at most
the maximum of `y` minus one. A write to either local invalidates the
relationship. On `x != 0`, the lower bound becomes at least one. If
`x >=u y` follows from the intervals, `x != y` makes the inequality strict.
A unit increment of a value strictly below a stable local remains at most
that local. A `select` uses the bounds of each arm on its selecting edge,
including the smaller upper bound of an unsigned minimum. For intervals
`[a,b]` and `[c,d]` with `a >= d`, subtraction yields `[a-d,b-c]`.
Modular addition retains a bound when both endpoints wrap equally often,
which also covers `x + (-1)` after a nonzero test.
Loop headers meet the initial entry with all backedges until stable.
From the third iteration, an increasing upper bound widens through the
unsigned byte, unsigned halfword, signed word and unsigned word maxima. Lowering uses the resulting facts at
reads and joins. `--without dataflow` disables this pass.

An `and` whose mask clears only known-zero bits uses the original operand.
A logical right shift of a non-negative operand uses an arithmetic shift.
Two non-negative `i32` operands use signed division or remainder directly.
A zero divisor raises the same exception. An indexed `br_table` dispatch
can omit its default-edge check when the upper bound is below the table
length. Integer addition and multiplication retain a non-negative bound
when the maximum result fits in signed `i32`.

The sign-flipped form of a local is kept in the derived-value cache
(`docs/spec_linear_memory.md` §5), so comparing the same local unsigned
several times flips it once. A comparison can also reuse a loop-invariant
unsigned view of a signed word. Widening and masking the word makes this
conversion valid even on an iteration that skips the comparison.

**Masks merge.** `(x & m) & c` with constant `m` and `c` is emitted as one
`&` with `m & c`: when the second `&` arrives and the first is still the
last instruction, its constant operand is replaced. This is what
`(x >>> k) & c` — a bit-field extraction — turns into, the logical shift
being an arithmetic shift and a mask. For commutative operators a constant
operand is moved to the right first, so `c & x` is recognized too.

| WASM | Lowering | Externs |
|---|---|---:|
| `lt_u le_u gt_u ge_u` | flip the sign bit of both operands (`xor MIN`), then the signed comparison; a constant operand is flipped at translation time | 1–3 |
| `shr_u` by nonzero constant *c* | arithmetic shift, followed by a mask if the sign bit can be set | 1–2 |
| `shr_u` by variable *n* | `(a >> n) & ~((MIN >> n) << 1)` | 5 |
| `rotl`, `rotr` | two shifts and an `or` | 4–9 |
| `i32.div_u`, `i32.rem_u` | signed `Int32` operation for two non-negative operands, otherwise zero-extend both to `Int64`, divide or use `Math.DivRem` and truncate | 1 or 5–8 |
| `i64.div_u`, `i64.rem_u` | signed division with fix-ups for operands ≥ 2⁶³ | branches |
| `i64.extend_i32_u` | `Convert.ToInt64(Int32)` then `& 0xFFFFFFFF` | 2 |
| `f32/f64.convert_i32_u` | zero-extend to `Int64`, signed convert | 3 |
| `f32/f64.convert_i64_u` | signed convert; values ≥ 2⁶³ are halved (sticky low bit), converted, doubled | branch |

## 4. Operations that need care

**`i32.wrap_i64`.** `Convert.ToInt32(Int64)` is range-checked and throws.
The low half is sign-extended in place first: `(x << 32) >> 32`, then
`Convert.ToInt32`. Three externs, no allocation.

**Float → integer.** `Convert.ToInt32(Double)` *rounds to nearest even*;
WASM truncates. Truncation is explicit: `Math.Truncate(x)`, then
`Convert.ToInt32` / `ToInt64`. `f32` sources are promoted to `f64` first
(exact). Unsigned targets go through the signed 64-bit conversion.
Out-of-range and NaN inputs make `Convert` throw, which halts the
behaviour, matching the WASM trap. The saturating forms
(`trunc_sat_*`) test for NaN and the bounds first and never throw.

**Signed remainder.** `SystemInt32.op_Remainder` exists; `Int64` has none
and uses `Math.DivRem`. .NET throws on `MIN % -1` where WASM yields 0, so a
divisor that is not a constant is compared with −1 first. A constant divisor
needs no test. A pending dividend load executes before either path can return zero.

**`i64` shift counts.** WASM passes an `i64` count; .NET takes `Int32`. A
constant count is converted at translation time; a variable one is masked to
6 bits and converted with `Convert.ToInt32(Int64)`.

**`clz`, `ctz`, `popcnt`.** No .NET counterpart is exposed. `clz` and `ctz`
read the exponent of the operand converted to `double`
(`1054 − exponent` for `clz`; the lowest set bit is isolated with `x & −x`
for `ctz`); `popcnt` is the usual parallel bit count. The 64-bit forms
split into halves.

**`copysign`, `f32.trunc`, sign-extension operators.** `copysign` combines
the reinterpreted bit patterns; `f32.trunc` goes through `f64`
(`Math.Truncate` has no `Single` overload in Udon); sign extension is a
shift left followed by an arithmetic shift right.

Everything in this section and the multi-step rows of §3 is written as a
sequence of simpler WASM instructions (`snippets` in
`src/translator/lower.zig`) and lowered through the same code as user code,
so constant folding and result retargeting apply to it too.

### Known deviations from WASM semantics

- `min` / `max` of `−0` and `+0` return whichever .NET's `Math.Min/Max`
  returns, which is not always the WASM-specified zero.
- NaN payloads follow .NET, not WASM's canonicalization rules.
- `i32.trunc_f*_u` and `i64.trunc_f*_u` accept slightly out-of-range inputs
  that WASM would trap on (they wrap instead).
- Integer division by zero and `MIN / −1` raise .NET exceptions, which halt
  the UdonBehaviour rather than only the current event.

## 5. Constants

Udon Assembly can only initialize `SystemInt32`, `SystemUInt32`,
`SystemSingle` and `SystemString` variables with literals, and reads float
literals at `float` precision (`docs/udon_specs.md` §4.7).

| Constant | Variable | Initialized by |
|---|---|---|
| `i32` | `__c_i32_{value}` | literal |
| `f32` whose decimal form is exact | `__c_f32_{bits}` | literal |
| other `f32`, `i64`, `f64` | `__c_{type}_{bits}` | the init routine |
| zero of `i64` / `f64` | `__c_i64_0`, `__c_f64_0` | `null` (the type's default) |

Constants are shared across the whole program.

**The constant pool.** All constants that cannot be literals are packed,
little-endian, into one byte string and emitted as a single Base64 literal:

```
__kpool_b64: %SystemString, "<Base64>"
```

The init routine decodes it once (`Convert.FromBase64String` → `__kpool`)
and reads each constant with `BitConverter.ToInt64 / ToSingle / ToDouble
(__kpool, offset)` — one extern per constant, bit-exact, with no dependence
on how the assembler parses numbers. Constant *stores* copy their bytes
straight from the pool (`docs/spec_linear_memory.md` §4).

An `f32` constant is written as a literal only when its shortest decimal
representation denotes exactly that float (`0.5`, `1.5`, `100`), so that
any correctly or incorrectly rounding parser reads the same value.

## 6. Counted loops

For each reachable function, the translator simplifies induction variables
and loop offsets after inlining and recursive function cloning. Affine
strength reduction and counted-loop unrolling follow. The first narrowing
pass can introduce address temporaries at this point. The lowering tracks
their local indices separately from locals introduced by inlining or
unrolling. Local projection runs next, followed by narrowing of any new
wraps. Boolean, byte and unsigned local selection and forward dataflow
therefore see the final Wasm body.

### Affine induction variables

The Wasm pass controlled by `--without iv_strength_reduction` recognizes a
local updated by a single constant nonzero i32 stride. For an affine use
`base + i * scale + displacement`, a running pointer starts at that value
and advances by `stride * scale` alongside the original update. The base can
be an unwritten local or immutable global. A constant left shift supplies
a power-of-two scale with the Wasm shift count masked to five bits. Uses
with the same base and scale share a pointer. Choosing their most frequent
displacement minimizes residual additions. A saved intermediate address can
share the bias when its definition dominates every read.

An equality-controlled loop can use one pointer as its primary counter.
The pass biases the invariant comparison bounds in the preheader. At a
normal exit the original counter equals its bound, so the pass can assign
that value to the original local before the loop once it has accounted for
every in-loop use. Each additional pointer costs one update at the IV assignment.

Derived pointers retain the original IV and comparison. Signed and
unsigned inequalities, multiple exits and nested blocks can all use this
form. For example, `(a + b) + i * 4` and `c + i` can use two pointers
when the bases are invariant throughout the loop. Both updates occur at
the IV write, including when a branch skips it. A second IV assignment
immediately followed by an exit can still supply the observable exit value.
The pass also runs after loop unrolling, when a group advances by four
strides and its copies use different displacements. A derived cursor costs
one addition on every backedge. The pass requires at least one family of
related addresses to save two operations per iteration before introducing
additional cursors that save only one.

Addition is modular, and multiplication by an odd number permutes i32
residues. An even scale needs a separate proof for a primary equality test.
With scaled stride `s`, the sequence repeats after
`2^32 / gcd(s, 2^32)` iterations. The first original exit must precede
that repetition. A bottom test can also exit exactly at the repetition
when the initial equality is never tested. Memory instructions keep their
original unsigned offsets. Their effective-address addition can overflow
32 bits and trap even when an explicit `i32.add` would wrap.

### Unrolling a counted loop

`--without loop_unroll` controls a separate pass over call-free innermost
loops with one unconditional counter update and a single backedge. For
equality bounds it solves `n * stride = limit - initial` modulo 2^32.
An unreachable residue has no finite trip count. When the initial value
equals the limit, a top test executes zero iterations and a bottom test
executes a full period. Ordered constant bounds require a positive stride
and an endpoint that fits in the signed or unsigned domain being compared.

Full unrolling allows up to 384 copied work instructions for one to six
iterations and up to 160 for seven or eight. With a constant initial counter, each copy uses literals for
the counter before and after its update. This takes precedence over creating
a running address that would still need an update per copy. Larger known
trip counts divisible by four can use groups of four
with up to 240 copied work instructions. Small dynamic loops (up to 45 work
instructions) can use a four-copy main loop followed by scalar code.

With IV strength reduction enabled, a positive power-of-two stride `s`
allows the translator to compute a group endpoint in the preheader:

```text
end4 = limit - ((limit - initial) & (4*s - 1))
```

Both subtractions use i32 modular arithmetic. A known trip count gives
`end4 = initial + (trips & ~3) * s`, including when the cursor and limit
share a runtime base. The group backedge compares the new cursor with
`end4` using one equality comparison. If fewer than four iterations fit,
execution goes directly to the scalar test. When the limit is unreachable
by the stride, the scalar loop retains the original comparison and
continues until an observable exit or trap.

A signed or unsigned ordered loop checks its original ordering before
using the modular distance. Its scalar tail retains that ordering even
when an update wraps. If the bound lies between two cursor values, the
ordered tail can take four steps. An unknown-count bottom-tested loop peels its first
iteration before computing the endpoint. Without IV strength reduction,
the local-free unroller can test the distance in the group header.

A four-copy group normally advances its counter once. It can also advance
other constant-stride cursors once when every copy reaches its end
unconditionally. Within copy `k`, uses include the appropriate multiple
of each cursor's stride as an explicit, wrapping i32 displacement.
An outward branch targets the original enclosing label and materializes
the current counter on the taken path. Conditional exits to value-carrying
labels retain individual counter updates so branch arguments stay
available. Each expansion pass has a growth budget of 4,096 Wasm
instructions per function. Unknown-length serial pointer chases keep
their scalar traversal when every load produces the next address.

### Countdown elimination and loop specialization

For an innermost i32 countdown with a second cursor advancing by one
on every iteration, the translator computes the final cursor before
the loop. Comparing against that value replaces the count update and
zero test. The identity also holds for a wrapping cursor or count.
A count read elsewhere, an early branch bypassing the latch, or an
additional write prevents this transformation.

An induction variable used only as `base + i`, in constant increments
and in equality tests against a fixed limit can hold the address
directly. The limit receives the same offset before the loop. For an
unsigned ordering comparison, the offset is instead the i32 sign bit
and the comparison uses signed order. The base receives the opposite
offset, preserving addresses modulo 2^32. The translator restores a
cursor's original representation when it is live after the loop.

For a unit-stride cursor, the translator also follows control flow with
the condition `i < limit` assumed false. If no increment is reachable
on that path and every iteration can advance the cursor at most once,
an unsigned less-than test is equivalent to inequality
against a fixed sentinel. The sentinel is initially `max_u(i, limit)`,
so a cursor that starts past the limit stays put. Both cursor and
sentinel can then use absolute addresses.

For small innermost loops the translator can generate multiple versions
of a basic block. Each entry records which numeric comparisons were
true or false on the incoming edge. Writing either operand invalidates
the fact. A repeated comparison can disappear only when its Boolean
result is a dead scratch slot and the branch is its sole consumer.
Eligible loops can also call scalar math and conversion methods, byte-array
readers, and `Buffer.BlockCopy`. Array reads and writes retain their order.
Unknown calls, escaping edges or exceeding the code-size budget leave the
original loop intact.

Nontrapping integer and floating-point operations on constants, unmodified
locals, and earlier hoisted values can execute once in a loop preheader.
These include float arithmetic, negation, absolute value, square root,
comparisons, selected numeric conversions, the sign-bit flip for unsigned
order, and constant address offsets. The outermost call-free
loop in which both operands are invariant owns the result. Integer divisions,
remainders and loads retain their execution order. A backedge skips the
preheader, while entry from an enclosing block executes it. Sibling
loops may share result slots, and nested loops use distinct slots.

An equality on a unit-stride induction variable can also stay unequal
for a bounded number of iterations. When the variable is tested before
its one possible increment, a positive modular distance of `d` to an
invariant limit guarantees at least `d` unequal tests. A counted loop
can use the minimum of these distances and its remaining trip count to
run groups of four iterations with the proven outcomes. The outer check
runs again after that group range. A short or negative distance enters
the original scalar control flow. This transformation requires a single
backedge and an unconditional update of the primary induction variable.
It makes no assumptions about the contents of linear memory.

For one to four remaining iterations an indexed jump selects the entry
of an unrolled body. Zero and negative signed trip counts retain the
scalar path, including a wrapping do-while count of 2^32. The last
unrolled iteration has no backedge. Backward liveness through that
iteration can discard unused arithmetic and copies. Array accesses and
potentially trapping arithmetic still execute in their original order.

## 7. Projecting `i64` to `i32` (`i32.wrap_i64`)

`SystemConvert.ToInt32(Int64)` is range-checked, so the portable fallback
for `i32.wrap_i64` shifts left by 32, arithmetic-shifts right by 32, and
converts (3 externs). Several passes reduce this cost while preserving
exact modulo-2^32 and trap semantics:

- **Demand-driven narrowing (`src/translator/narrow.zig`, `--without narrowing`).**
  Single-use `i64` arithmetic/bitwise trees (`add`, `sub`, `mul`, `and`, `or`,
  `xor`, and constant `shl` with masked shift `< 32`), `i64.extend_i32_{s,u}`,
  and narrow loads feeding `i32.wrap_i64` are rewritten into 32-bit operations
  in place, bounded so a wrap is never duplicated into two wide conversions.
- **Signed-range tracking (`fits_i32`) and wide-load bounds.** Values known to
  equal the sign-extension of their low 32 bits (constants in `i32` range,
  signed `i32` extensions, narrow/signed-32 loads, masks `<= Int32.MaxValue`,
  and arithmetic right shifts by `>= 32`) lower directly to one
  `Convert.ToInt32(Int64)`. A wrapped `i64.load` reads four bytes directly
  when its constant address lies inside the initial allocation, and keeps the
  8-byte read as a bounds check before reading the low 4 bytes otherwise.
- **Reusable low-word shadows (`src/translator/narrow.zig`,
  `src/translator/projections.zig`).** Straight-line duplicate projections of
  a local share a synthetic `i32` local (`--without projection_cse`); across
  basic blocks, `i64` locals whose low word is read more often than written
  maintain an `i32` shadow at definitions (`--without local_projections`).
- **Masks at control-flow joins.** If a private incoming wrapped value
  reaches only an AND with a nonnegative constant mask, the assembly
  optimizer can apply the mask to the wide input before converting it.
  This replaces both sign-extension shifts with one wide AND. The shared
  32-bit mask still handles incoming values from other producers.
  Use `--without merge_wrap_masks` to keep the sign-extension shifts on
  these incoming edges.
- **Opt-in XOR-hash target (`--target-int64-xor-hash`).** On runtimes where
  `Int64.GetHashCode()` is `low32(x) ^ high32(x)` (verified across Unity
  2022.3.22f1 Mono corelib profiles), `(x << 32).GetHashCode()` yields the
  exact low 32 bits for all 2^64 inputs in 2 externs instead of 3. Off by
  default so the portable output relies only on public CLR numeric semantics.

## 8. Folding modular integer expressions

After lowering, equality and inequality tests on a 32-bit value with a
constant offset can compare the original base against a translated constant.
For example, `(x + c) == k` becomes `x == (k - c)` modulo 2³². This works
for signed and unsigned words. The pass checks that the base is still
available. When a new literal is needed, it favors reusable scratch slots
and offset values that are dead after the comparison. An offset used only
by the rewritten comparisons can be deleted.
Use `--without offset_comparisons` to measure this rewrite.

When a bitwise AND proves that a 32-bit operand `b` is either 0 or 1,
`(0 - b) & k` becomes the wrapping product `b * k`. The subtraction
and AND must be consecutive, and the subtraction result must have no
other use. Use `--without masked_negation` to retain the original pair.
