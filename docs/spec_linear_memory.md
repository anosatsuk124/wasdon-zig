# Linear Memory Conversion

## 1. Problem

WebAssembly linear memory is a growable array of bytes that any load or store
may address at any offset, with any width, aligned or not. Udon has no raw
memory: only typed heap slots, .NET arrays, and externs.

Every memory access in translated code therefore becomes one or more `EXTERN`
calls, and `EXTERN` is the expensive instruction on the Udon VM
(`docs/udon_vm.md`). The model is chosen to minimize externs per access.

## 2. Model

Linear memory is **one `SystemByteArray`**.

```
__G__memory:            %SystemByteArray, null     # allocated by the init routine
__G__memory_size_pages: %SystemInt32, <initial pages>
```

- Addresses are array indices; no decomposition, no alignment cases, no
  page-straddling cases.
- Multi-byte reads use `System.BitConverter`, which reads little-endian at
  any index — exactly WASM's byte order.
- Multi-byte writes use `System.Buffer.BlockCopy`, which copies raw bytes
  between arrays of primitive types.
- An out-of-range access raises a .NET exception inside the extern, which
  halts the UdonBehaviour. The array checks the access width. Address
  conversions and bulk range checks are described in §§5–6.

`__udon_meta.options.memory.udonName` renames the array; the size variable
is `<name>_size_pages`.

## 3. Loads

`mem` is the memory array, `a` the effective address (§5).

| Instruction | Externs |
|---|---|
| `i32.load` | `BitConverter.ToInt32(mem, a)` |
| `i64.load` | `BitConverter.ToInt64(mem, a)` |
| `f32.load` | `BitConverter.ToSingle(mem, a)` |
| `f64.load` | `BitConverter.ToDouble(mem, a)` |
| `i32.load8_u` | `SystemByteArray.Get(mem, a)` → `Convert.ToInt32(Byte)` |
| `i32.load8_s` | `ByteArray.Get` → `Byte.op_LeftShift(b, 24)` → arithmetic `Int32 >> 24` |
| `i32.load16_u` | `BitConverter.ToUInt16` → `Convert.ToInt32(UInt16)` |
| `i32.load16_s` | `BitConverter.ToInt16` → `Convert.ToInt32(Int16)` |
| `i64.load8_u` | `SystemByteArray.Get` → `Convert.ToInt64(Byte)` |
| `i64.load8_s` | as `i32.load8_s`, then `Convert.ToInt64(Int32)` |
| `i64.load16_u` / `_s` | `BitConverter.ToUInt16` / `ToInt16` → `Convert.ToInt64` |
| `i64.load32_u` | `BitConverter.ToUInt32` → `Convert.ToInt64(UInt32)` |
| `i64.load32_s` | `BitConverter.ToInt32` → `Convert.ToInt64(Int32)` |

The intermediate value of a two-step load lives in a temporary of its own
.NET type (`SystemByte`, `SystemUInt16`, …): slots are never read as a type
other than the one last written (`docs/udon_vm.md` §3).

Full-width integer loads feeding unsigned operations can read with
`BitConverter.ToUInt32` or `ToUInt64`. An unsigned byte or halfword can
widen directly to the requested unsigned word type. When a load must be
materialized early, it uses the representation selected for its result
by the integer domain analysis. An unsigned store writes the same bytes
through a one-element `UInt32[]` or `UInt64[]` and `Buffer.BlockCopy`.
Both representations use the same address and access width, so their
bounds checks are identical. The signed byte shift returns `Int32`,
including when the original byte has its high bit set.

### Pending loads

A load is not emitted when its instruction is lowered. It stays on the
translation-time operand stack as a *pending* entry — "the value at this
address" — and is emitted only when something needs the value. That lets
the consumer do better than "read, then use":

| The loaded value is… | Emitted instead | Externs |
|---|---|---:|
| stored straight back (`load` then `store` of the same width) | `Buffer.BlockCopy(mem, src, mem, dst, n)` | 1, not 3–4 |
| a byte tested for zero (`if`, `br_if`, `select`, `eqz`, `== 0`, `!= 0`) | `BitConverter.ToBoolean(mem, a)` | 1, not 3 |
| a byte combined with another byte or a constant 0–255 by `+ - * & \| ^ << >>` or a comparison | `SystemByteArray.Get` then the `SystemByte` operator | 2, not 3 |
| a signed or unsigned halfword combined with a halfword of the same type or a constant in its range | `BitConverter.ToInt16` or `ToUInt16` then the halfword operator | one fewer widening call per load |
| anything else | the load from the table above | |

`SystemByte` operators take two bytes and return `Int32` (or `Boolean`), as
C# computes them on `int`s; they are the i32 results, and they absorb the
`Convert.ToInt32` each operand would otherwise need. Byte constants cannot
be literals, so each one used is converted from an `Int32` constant during
initialization (`__c_u8_{value}`).

Halfword comparisons return `Boolean`, while addition, subtraction,
multiplication and bitwise operations return the widened `Int32`. A
signed halfword comparison can implement signed order or equality.
Unsigned halfwords can implement either ordering because they are
nonnegative as `i32` values. Unsigned halfword multiplication uses the
native operator when its operands guarantee the product fits in
`Int32`. Other products use the ordinary wrapping `i32.mul` lowering.
Halfword constants are read from the packed constant pool during
initialization. `--without short_operators` disables this specialization.

An i32 local can use a `SystemByte` slot if all assignments fit in a byte
and its uses justify the conversion cost. Sources include unsigned byte
loads, byte constants, copies from byte-valued locals and byte masks. Byte comparisons and `i32.store8` use that
slot directly, including across basic blocks. An i32 consumer widens the
byte on demand. Parameters and locals with mixed-width assignments retain
their WASM representation.

A pending load must still read memory as it was when the load instruction
ran. It is emitted before anything that could change the answer:

- any store, `memory.copy`, `memory.fill`, `memory.grow`;
- any call, direct, indirect or to an extern (an extern can write memory
  through the array, `docs/spec_host_import_conversion.md`);
- the start of a `block`, `loop` or `if`;
- an assignment to the local its address is based on.

Its address must be stable for it to stay pending at all: a constant, a
local, or a temporary the entry owns. A load from any other address (a
global, say) is emitted at once.

Pending loads whose values are discarded (`drop`, constant-condition
`select`, or values left below a `br`/`return`/`br_table`) and wider loads
feeding a narrower truncating store are materialized first so out-of-bounds
reads still trap as WebAssembly requires.

An address computed in a loop preheader stays immutable for the lifetime
of that loop. It can support the same pending Boolean reads, byte
operators and memory copies as a stable local address.

## 4. Stores

.NET has no "write these four bytes" call that takes an `int`. The
translator keeps one single-element array per value type,

```
__st_i32: %SystemInt32Array     __st_f32: %SystemSingleArray
__st_i64: %SystemInt64Array     __st_f64: %SystemDoubleArray
```

allocated once by the init routine and declared only if used. A store is

```
SystemInt32Array.Set(__st_i32, 0, value)
Buffer.BlockCopy(__st_i32, 0, mem, a, n)        # n = 1, 2, 4 or 8
```

Because the element is little-endian in memory, copying its first `n` bytes
is exactly `store8` / `store16` / `store32`. The staging sequence takes two
externs and allocates nothing.

**Constant stores are one extern.** Single-byte constant stores use
`SystemByteArray.Set(mem, a, __c_u8_v)` directly (`--without
scalar_addressing`). Wider constant stores copy their bytes from the
constant pool (`docs/spec_numeric_conversion.md` §5):

```
Buffer.BlockCopy(__kpool, <offset>, mem, a, n)
```

Adjacent modular `i32`/`i64` constant additions `(x + c1) + c2` are
reassociated (`--without scalar_addressing`, kept strictly separate from
33-bit and 65-bit effective addresses), and repeated `local + constant` expressions in a
basic block share a synthetic local (`--without address_cse`). When a
loop preheader computes that address, its consumers can read the hoisted
slot directly.

Unsigned stores use a one-element `UInt32[]` or `UInt64[]` and copy the
requested low bytes. Consecutive constant stores to adjacent addresses
can share a single `Array.Clear` for zeros or a single copy from the
packed constant pool. Adjacent load/store pairs with constant addresses
can share a copy when their complete ranges are disjoint and in bounds.
The bulk-copy coalescer can track consecutive transfers across pure
address calculations. A descending run with a dynamic source and a
constant destination still needs a proof that the combined source and
destination are disjoint. If the ranges can overlap, the earlier copy
may supply bytes read by a later copy.

Stores staged in a primitive array can also share a transfer across
intervening linear-memory reads. Each skipped read must have a stable,
private destination, fit in initialized memory or have a dominating bounds
witness, and be disjoint from every deferred store. Bounds and staging
liveness still govern the combined store. Disable this lookahead with
`--without load_skipping_store_packing`.

Four consecutive byte swaps can share two four-byte copies when both
four-byte ranges are in bounds and their starts are congruent modulo four.
The compiler meets the trailing-zero facts from each slot's initial value
and all reachable writes. This preserves alignment on a loop back edge
whose updates maintain the same low zero bits. Address expressions can
also share a low-bit residue when they use the same version of a base with
offsets that agree modulo four. Equal starts and disjoint ranges are both
safe to swap in bulk. Disable these additional proofs with
`--without relative_aligned_swaps`.

A fused operation must preserve earlier writes if a later store would
trap. A proven bound permits the bulk operation directly. Longer runs
with a dynamic base can guard the bulk operation and execute the original
stores outside the proven range. Use `--without store_coalescing` to
measure the individual stores.

### Fixed shadow-stack slots

For memory32, the Wasm pass controlled by `--without sroa` recognizes a frame of 1 to
65,536 bytes subtracted from a stack-pointer global and saved in a local.
The local must keep that address through the function, and restoration must
add the frame size back. The pass checks every use of the frame address.
A full-width i32, i64, f32 or f64 slot qualifies when all accesses to its
bytes agree on the address calculation, width and type. Overlapping slots
and fixed ranges passed to `memory.fill` stay in memory. If the frame
address escapes or participates in unclassified arithmetic, stores write
through to memory. A matching read can still use a known local value until
a possible alias writes to memory.

A masked index or an unsigned 8- or 16-bit load can bound an array
subscript. Constant additions and shifts can extend that bound when the
index arithmetic fits in 32 bits. The pass includes the memory immediate
and access width in the resulting byte range. For example, a byte store
at `frame + (i & 7)` can touch offsets 0 through 7, so a four-byte slot at
offset 12 can retain its cached value across the store. A mask of 15 makes
that slot overlap and keeps it in memory.

A successful access establishes the bounds of exactly that slot and
initializes its Wasm local. The first read therefore sees bytes left by
earlier calls. An unavoidable first access in a loop can establish the slot
at loop entry. Conditional accesses keep their original execution path.
Explicit address additions wrap at 32 bits, while the memory immediate
retains its unsigned, nonwrapping addition.

Subsequent reads use the local. Stores can update it through internal
branches and backedges. Before a possible trap, an access through an
unknown address, a call, or a return can observe those bytes, pending
writes reach linear memory. An unknown write invalidates cached values.
This also preserves accesses by callees that obtain the frame address from
the stack-pointer global. A trap exposes the stack-pointer value at the
faulting instruction.

### Repeated loads in a four-copy loop

A straight-line loop over private memory32 can read overlapping
windows through one advancing pointer and store through another.
The translator traces explicit i32 displacements, local assignments,
memory immediates and access widths. It emits two loop bodies when the
four copies have at least two redundant loads and at most 32 distinct
typed loads. Different load types and signed extensions retain separate
values.

The preheader computes half-open byte intervals for the entire grouped
run, including all four copies of its last group. It checks the lower
bound of the explicit i32 address before the memory immediate is added.
Both high endpoints must fit within `memory.size * 65536`, and one
interval must end at or before the other begins. Widened arithmetic represents a 4 GiB exclusive endpoint
exactly. In the disjoint version, each unique load runs once per group
before its stores. Overlapping or out-of-bounds spans execute the copies
in scalar memory order. A trap therefore exposes the stores completed
before the faulting access. Shared memories keep the original loads.

## 5. Effective address

`a = base + memarg.offset` uses unsigned 33-bit arithmetic for memory32
and unsigned 65-bit arithmetic for memory64. Both target the same CLR
array. The last byte of the access must fit in that array.

- Constant addresses fold at translation time. A sum above `Int32.MaxValue`
  becomes the invalid index `-1`. An immediate above that limit makes
  every possible base invalid.
- For a dynamic memory64 base, `Convert.ToInt32(Int64)` checks the signed
  range. With a zero offset this one conversion suffices. Values outside
  the range throw, and a negative result fails the array access.
  [.NET checked conversion](https://github.com/dotnet/runtime/blob/v8.0.0/src/libraries/System.Private.CoreLib/src/System/Convert.cs#L970-L974)
- For a positive offset, `Convert.ToUInt32(Int32)` checks a base whose
  sign is unknown before the `Int32` addition. Adding two nonnegative
  `Int32` values yields a negative index whenever the sum exceeds the
  signed range. A checked local retains its sign information within the
  straight-line block. For example, base `-1i64` with immediate `1`
  traps even though an ordinary Wasm `i64.add` would wrap to zero.

Pending loads hold the checked CLR index, including when the consumer
copies their bytes directly into another address. All load and store
widths use this address calculation.

For memory32, the lowering also uses range information.

- When `offset == 0`, the base slot is passed directly (a negative `Int32`,
  i.e., `base >= 2^31`, fails the array bounds check on its own).

- When `offset > Int32.MaxValue` or a constant `base + offset > Int32.MaxValue`,
  the effective address is `-1`, which always traps.
- When `0 < offset <= Int32.MaxValue` and `base` is dynamic and not already
  known to be non-negative, the translator emits a checked
  `SystemConvert.ToUInt32(Int32)` before the addition so a negative CLR base
  cannot wrap back into a valid index. With a
  non-negative base and positive `Int32` offset, any 32-bit signed overflow
  produces a negative `Int32`, which always traps.

For memory32, after a load or store through a local, normal execution proves that its
unsigned base lies in `[0, Int32.MaxValue - offset]`. This also applies to
offset zero. A later access can reuse this proof across branches when it
holds on every incoming path. Assigning a new base replaces the proof.

Udon forward analysis also records that a successful typed access checked
its index for non-negativity. A direct signed comparison against a constant
can establish the same fact on a successor entered through a single edge.
When such a proof reaches a checked `Int32`-to-`UInt32` conversion, the
optimizer can remove it if its result is dead. Assignments and opaque
calls invalidate the affected facts. Disable this pass with
`--without guard_elimination`.

A call-free loop may check an invariant base once before its header.
The eligible access must be unavoidable on entry. Pure integer operations
may precede it. A conditional branch, earlier memory access, possible trap
or observable write ends the eligible prefix. An access inside a conditional
arm keeps its check on that arm. The array operation still checks the
effective index on every access. Both `dataflow` and `loop_invariants`
must be enabled for guard hoisting.

**Derived values are remembered.** When the base is a local, the sum goes
to one of eight shared slots (`__derived0` … `__derived7`) together with a
note of which local and offset it is. A later access to the same field —
the store of `p.x += v` after its load, say — finds the note and reuses the
slot. The same cache holds `local ^ 0x80000000`, the operand of an unsigned
comparison (`docs/spec_numeric_conversion.md` §3). A note is dropped when
its local is assigned — *after* the assigned value has been produced, since
that value may be a pending load through the local itself (`p = p.next`
computes `p + 8` from the old `p`) — and all of them at every label (other paths lead
there) and after every call (the callee uses the same slots, and an extern
may run another event of the behaviour).

Executed EXTERN counts against `2f65ad7` use the stock fixture scenarios.

| Pass | Workload | Baseline externs | Enabled externs | Externs with pass disabled |
|---|---|---:|---:|---:|
| `guard_elimination` | `wasm-bench-alloc-rs` | 113,047 | 113,045 | 113,047 |
| `load_skipping_store_packing` | `bench-clbg-nbody` | 151,664 | 149,664 | 151,664 |
| `relative_aligned_swaps` | `bench-algo-sort` | 106,716 | 84,778 | 106,716 |

[Full benchmark results](benchmarks.md#address-guards-memory-transfers-and-halfword-locals)

## 6. Bulk memory

| Instruction | Lowering |
|---|---|
| `memory.copy` | `Buffer.BlockCopy(mem, src, mem, dst, n)` — overlap-safe, as required |
| `memory.fill` with constant 0 | `Array.Clear(mem, dst, n)` |
| `memory.fill` otherwise | runtime routine: write one byte, then double the filled prefix with `BlockCopy` (⌈log₂ n⌉ + 2 externs) |
| `memory.init s` | `Buffer.BlockCopy(__seg_{s}, src, mem, dst, n)` — one extern |
| `data.drop s` | `COPY` of an empty `byte[]` into `__seg_{s}` |

For a nonzero fill value and a nonpositive signed count, the routine calls
`Buffer.BlockCopy(mem, dst, mem, dst, count)`. With zero bytes this accepts
positions through the end of memory, inclusive. A negative count represents
an unsigned length of at least 2³¹ and faults. A `data.drop` segment index
must exist even when the module declares no segments.

For memory64, `memory.copy` takes three `i64` operands and `memory.fill`
takes an `i64` destination, an `i32` value and an `i64` count.
`memory.init` takes an `i64` destination and two `i32` segment operands.
The lowering narrows the wide operands with checked conversions. Even an
empty range must start at or before the end of the array. A nonzero fill
checks its last byte before the first write, so a fault leaves the
destination untouched.

**Passive data segments** are not copied into memory at startup. Each one
that some `memory.init` names becomes a `byte[]` variable `__seg_{s}`,
decoded from Base64 by the init routine; `memory.init` copies from it, and
an out-of-range source or destination makes `BlockCopy` throw where the
instruction traps. `data.drop` replaces the variable with an empty array,
so that — as WebAssembly requires — a later `memory.init` of zero bytes
still succeeds and any other traps. A passive segment no `memory.init`
uses is not emitted at all.

Producers should enable bulk memory (`docs/producer_guide.md` §1): without
it `memcpy` / `memset` are byte loops costing several externs per byte.

## 7. `memory.size` and `memory.grow`

`memory.size` reads `__G__memory_size_pages`. For memory64 it widens
the page count to `i64`. The grow routine checks its `i64` delta against
zero and the effective page maximum before converting it to `Int32`.
Both the previous page count and the failure result `-1` are returned as
`i64`. A rejected growth leaves the memory and its size intact.

`memory.grow` calls a runtime routine, emitted once if any function uses it:

```
new = pages + delta
if new > max_pages or new < pages: return -1
arr = new byte[new << 16]
Buffer.BlockCopy(mem, 0, arr, 0, pages << 16)
mem = arr; old = pages; pages = new; return old
```

Growth copies the existing contents once; .NET zero-fills the new part.

## 8. Initialization

The init routine (`docs/spec_call_return_conversion.md` §7):

1. `mem = new byte[initial_pages << 16]`.
2. Copy each active data segment in declaration order. Leading and
   trailing zero bytes can be trimmed in fresh memory.

   ```
   __data_N: %SystemString, "<Base64 of the bytes>"
   Convert.FromBase64String(__data_N) → __data_bytes
   Buffer.BlockCopy(__data_bytes, 0, mem, <offset>, <length>)
   ```

   Two externs per segment regardless of its size.
3. The module's start function runs. For a module built with threads
   this is where its data arrives: such a module keeps all of it in
   passive segments and copies them in itself (`memory.init`, §6).
4. Memory-backed fields (`docs/spec_udonmeta_conversion.md`) are written
   last, over whatever defaults steps 2 and 3 put there.

Active data offsets must evaluate to the memory index type. A memory64
offset can be an `i64.const` or a `global.get` of a global initialized
with an `i64.const`. Its complete segment must fit the initial memory.
Active element offsets use the table index type independently.

## 9. Sizing

- `initial pages` = max(module minimum, `options.memory.initialPages`, pages
  needed to hold every data segment for memory32).
- `max pages` = `options.memory.maxPages`, else the module's declared
  maximum, else `Options.default_max_pages` (1024 = 64 MiB); never below the
  initial size, and at most 32767 (the array is indexed by `Int32`).

For memory64, the module's declared maximum also caps the configured maximum.

`maxPages` only bounds `memory.grow`; nothing is preallocated for it.

## 10. Passing memory to externs

A `__udon_meta` field with `source.kind = "import"` whose `udonName` is the
memory variable's name yields the `byte[]` itself as a handle
(`docs/spec_host_import_conversion.md` §6). WASM code can then hand regions
of its memory to externs without per-element copies — for example
`Buffer.BlockCopy(memory, ptr, pixels, 0, n)` followed by
`Texture2D.LoadRawTextureData(pixels)`.

`SystemString` arguments are decoded straight out of memory with
`Encoding.UTF8.GetString(mem, ptr, len)` — one extern.

## 11. History: the two-level `uint[]` model

Until commit `7d44799` memory was an `object[]` of 64 KiB `uint[]` pages.
That design assumed `SystemByteArray` and `BitConverter` were unavailable;
both are in the node list. It needed address decomposition (shift, mask,
shift), two array reads, an alignment/straddle dispatch, and — because slots
are strictly typed — a `BitConverter.GetBytes` + `ToInt32` round trip to move
each loaded `UInt32` into an `Int32` slot.

| Access | two-level `uint[]` | `byte[]` |
|---|---:|---:|
| aligned `i32.load` | 8 externs | 1 |
| `i32.load8_u` | 9 | 2 |
| `i32.store` | 9 | 2 (1 for a constant) |
| `i32.store8` | 14 | 2 |
| data segment of *n* bytes | ≈ *n*/4 × 2 | 2 |
| `memcpy` of *n* bytes | ≈ 20 *n* | 1 (bulk memory) |

Measured effect on whole programs is in `docs/benchmarks.md`.

## 12. Shared memory and atomics

A module built for threads (`-matomics`; in Rust and C, any target with
`+atomics`) declares its memory `shared` and uses the instructions of the
0xFE prefix. The default for a module without a spawn import is the
single-thread fast path. Nothing can come between an atomic read and its
write. `threads.singleThread` rewrites the instructions into plain
WebAssembly before translation.

| Instruction | Becomes |
|---|---|
| `T.atomic.load*`, `T.atomic.store*` | the plain load (zero-extending) or store of that width |
| `T.atomic.rmw*.{add,sub,and,or,xor}` | `old = load; store(old op operand); old` |
| `T.atomic.rmw*.xchg` | `old = load; store(operand); old` |
| `T.atomic.rmw*.cmpxchg` | `old = load; store(old == expected ? replacement : old); old` — for a narrow access `expected` is masked to its width first |
| `atomic.fence` | nothing |
| `memory.atomic.notify` | check the addressed word and return `0` |
| `memory.atomic.wait32/64` | `1` ("not equal") if the cell differs from the expected value; otherwise `2` ("timed out") — or, with no timeout, a trap: nobody can wake it |

The rewriting uses seven scratch locals appended to each function that
needs them. The address local matches the memory index type. Atomic
accesses check the natural alignment of the effective address as well as
the full width of the access. The page limit in §13 also applies to shared memory.

Importing `wasi.thread-spawn` or `wasdon.thread_spawn`, or selecting
`options.threads = "cooperative"`, enables the scheduler. All workers
address the same byte array, including after `memory.grow`. Each atomic
operation checks natural alignment and completes before another thread
can run. Waits block on effective addresses, and notifications wake
matching threads. [Cooperative threading](spec_multithreading.md)

## 13. Limits

- One linear memory with `i32` or `i64` addresses and at most 32767 pages
  (2 GiB minus 64 KiB).
- Shared memory supports both execution modes described in §12.
