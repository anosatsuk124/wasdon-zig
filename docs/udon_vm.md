# Udon VM reference behaviour and the bundled emulator

`docs/udon_specs.md` describes the assembly language. This document records
how the VM that executes it actually behaves, because several translation
decisions depend on details the language description does not cover, and
describes the emulator and checker in `src/udon/` that are built on those
details.

## 1. Methodology and scope

> [!NOTE]
> These notes record the execution rules Wasdon uses to compile, test and debug programs
> targeting VRChat worlds. Sections 2–4 draw on static analysis of the VM and assembler in
> `com.vrchat.worlds` 3.10.6 and inspection of its accompanying UdonSharp sources.
> Those sections describe that SDK version. The local emulator also implements Wasdon-specific
> checks and test doubles, described in §5. [Public VM and assembly guide](https://creators.vrchat.com/worlds/udon/vm-and-assembly/) ·
> [SDK license](https://hello.vrchat.com/legal/sdk)

## 2. Interpreter

The bytecode is a `uint[]`; the program counter is a byte offset. The stack
contains `uint` heap indices.

| Opcode | # | PC advance | Behaviour |
|---|---|---|---|
| `NOP` | 0 | 4 | — |
| `PUSH` | 1 | 8 | Push the parameter. |
| `POP` | 2 | 4 | Pop; an empty stack halts the behaviour. |
| `JUMP_IF_FALSE` | 4 | 8 | Pop an index, read it as `bool`; jump if false. |
| `JUMP` | 5 | — | Jump. |
| `EXTERN` | 6 | 8 | Pop the extern's parameter count, call the delegate. |
| `ANNOTATION` | 7 | **8** | Nothing. |
| `JUMP_INDIRECT` | 8 | — | Read the parameter's heap slot as `uint`, jump. |
| `COPY` | 9 | 4 | Pop destination, pop source, copy the heap value. |

- The loop runs while `pc < 0xFFFFFFFF` and `pc + 3` is inside the bytecode.
  `JUMP, 0xFFFFFFFC` therefore ends execution normally; so does any other
  jump past the end.
- A jump target must be four-byte aligned. A misaligned jump faults.
- `EXTERN` consumes exactly the number of parameters specified by its signature. Values
  below them stay on the stack. Repeated calls can reuse the resolved signature.
- An unhandled VM exception halts the behaviour. Later events do not run.
- A program that references a signature the wrapper does not know fails when
  the behaviour loads its program, before any event runs.

### Time limit

Execution is capped at 10,000 ms (10 seconds) per event. The check runs on
`JUMP`, `JUMP_IF_FALSE`, `JUMP_INDIRECT` and `EXTERN` only, against a clock
with ~100 ms resolution. Exceeding the limit halts the behaviour. Long
computations must therefore be split across events (see the `pi` and
`mandelbrot` examples).

## 3. Heap

Each heap address identifies a slot with a current type.

- **Capacity.** The default heap has 512 slots. A requested capacity above 1,048,576 is
  clamped to that ceiling. An out-of-bounds access raises `IndexOutOfRangeException`.
  See the [heap size notes](spec_heap_size.md) for sizing an assembly program.
- **Typed read.** A null reference reads as the requested type's default. A non-null value
  must be assignable to that type. An `Int32` cannot be read as `UInt32`, `Int64` or `Boolean`.
- **Typed write.** Writing a value sets the slot's type. Changing types can allocate.
- **`COPY`.** The destination acquires the source value and type without numeric conversion.

Two consequences shape the translator:

1. A slot must only ever be read as the type it was last written with, so
   each integer local has one physical representation. Selected computation
   uses unsigned slots. Conversions at representation boundaries preserve
   the original Wasm bits.
2. Writing a different type into a slot allocates. Every slot the translator
   declares is therefore used at one type only (the checker enforces this for
   primitive types), which keeps steady-state execution allocation-free.

## 4. Assembler

- Data declarations are assigned heap addresses sequentially from 0.
- A string literal used as an instruction parameter becomes an anonymous
  heap variable. **Identical literals share one slot**, so a program's heap need is *declared variables + distinct string literals*.
  UdonSharp computes its heap size with exactly that formula.
- The assembler performs no heap-size check; overflow surfaces as the
  `IndexOutOfRangeException` above, shown in the asset's "Assembly Error" box.

## 5. The emulator (`src/udon/vm.zig`)

`Vm` executes a `Program` parsed from assembly text by `src/udon/program.zig`
(an independent reader — it shares no code with the writer the translator
uses) with the semantics above:

- typed heap values and strict typed reads, including the "null reads as
  default" rule and `COPY` retyping;
- `EXTERN` resolved once per distinct signature;
- re-entrant `run`, so `SendCustomEvent` nests as it does in Udon;
- a step limit standing in for the 10 s watchdog.

It is stricter than the real VM in one respect: by default it faults when
heap indices are left on the stack after a consuming instruction
(`Options.strict_stack`). The real VM tolerates that; translated code never
does it — with one deliberate exception, which the emulator recognizes: a
return address left standing at a `JUMP` and popped later by a `COPY` with
a single operand (`docs/spec_call_return_conversion.md` §4, `stack` mode).

An event that ends inside such calls — a trap, `proc_exit`, a host call
bound to `halt` — leaves their parked return addresses where they are. The
real VM's stack is not cleared between events, so they stay below
everything pushed later, unused; it grows by the depth of the abandoned
call chain each time that happens. The emulator accepts this (and discards
them); any *other* entry left at the end of an event is still a fault.

Udon Assembly from other compilers can be run with the check off. That is
how the UdonSharp side of the benchmark is measured
(`examples/bench/usharp`): UdonSharp parks every return address on the
stack, and sets heap defaults that have no literal form — the stack of a
`[RecursiveMethod]`, for one — directly on the heap, which the caller of
the emulator has to do as well.

Externs (`src/udon/externs.zig`):

- `System.*` primitives, `System.Convert` (checked, round-half-to-even),
  `System.BitConverter`, `System.Buffer`, `System.Array`, `System.Math`,
  `UnityEngine.Mathf`, strings, `System.Text.Encoding`, `Debug.Log` — with
  .NET semantics, because translated programs depend on them bit for bit.
- A few Unity members with real behaviour (`Vector3` math, `Time`,
  `Transform.GetChild`, `Texture2D.LoadRawTextureData`, `VRCInstantiate`,
  `SendCustomEvent`, …).
- Scene state the examples' tests assert on: textures (size, format, mip
  chain, uploaded bytes), line renderer points, child transforms, UI text,
  ownership and manual sync (`RequestSerialization` runs
  `_onPreSerialization` after the event, for the owner only), the clocks
  WASI reads.
- A .NET member with no implementation **faults** rather than returning a
  default — translated programs depend on those bit for bit, and a default
  silently changes their behaviour.
- Everything else on a Unity/VRChat type goes to a **generic object model**:
  `get_X`/`set_X` read and write a per-object property bag, arrays of any
  element type work, and other calls are recorded in `Vm.calls` and return
  the result type's default (or a fresh placeholder object). Tests drive a
  mock scene and assert on what the program did to it.

On the same behaviour, `SendCustomEvent` executes the nested event before
returning. A nested event can overwrite globals and fields. Before a host
extern call the translator copies pending reads of shared slots below the
arguments so later consumers see their original values.

A successful array access supplies range information to the translator.
For a local base with a positive memory offset, `Convert.ToUInt32(Int32)`
rejects a negative base before address addition. The array operation then
checks the resulting index. A later instruction reached after both checks
can reuse the bound. A path that bypasses the access supplies no such proof.

Statistics from `Vm.stats` include total instructions and an execution
count for each opcode. `Vm.profile()` lists EXTERN signatures by execution
count. The [benchmark methodology](benchmark_methodology.md) defines how
the statistics harness reports and weights these counts.

CLI:

```sh
wasdon-zig run program.uasm --events "_start,_interact*3,_update*60" \
    --set count=10 --set-bytes payload=data.bin --profile
```

`_update` advances the emulated clock by one frame before each run.
`--set <name>=<value>` (repeatable) parses scalar/string values according to
each variable's declared Udon type, and `--set-bytes <name>=<path>` loads a
raw file into a `SystemByteArray` variable before any event runs.

### Finding a miscompilation

A large program that faults millions of instructions in gives little to go
on. Three facilities narrow it down:

- **The jump trail.** On a fault the CLI prints the addresses of the last
  64 jumps taken (`Vm.trailSlice`), which shows the path into the faulting
  function — including through indirect calls.
- **Switching optimizations off.** `wasdon-zig translate in.wasm --without
  derived,pending_loads` disables the named lowering optimizations
  (`translate.Disable`: `unsigned_locals`, `dataflow`, `direct_jump_tables`,
  `extern_fusions`, `store_coalescing`, `shared_temps`, `frame_constants`,
  `frame_coalescing`, `typed_frames`,
  `direct_table_calls`, `inlining`, `tail_rec`, `recursion_peel`, `sroa`,
  `iv_strength_reduction`,
  `loop_unroll`, `narrowing`, `local_projections`, `projection_cse`,
  `boolean_ops`, `address_cse`, `scalar_addressing`, `induction`,
  `loop_invariants`, `loop_strip_mining`, `loop_paths`, `liveness`,
  `stack_return`, `bool_locals`, `pending_loads`, `memory_copies`,
  `byte_operators`, `derived`, `masks`, `jump_tables`, `unroll`, `assembly`). The smallest set that makes the fault disappear names the
  code to read.
- **The store digest.** The emulator keeps a running digest of every write
  to a byte array (`Vm.stores`: count and hash). `run --stop-at-store N`
  stops at the N-th write and prints the digest, so two translations of
  the same module can be bisected to the first write on which they
  disagree; the trail at that point gives the function. Scalar replacement
  can combine writes to a shadow-stack slot. Use `--without sroa` on both
  runs when comparing their byte-write sequences.

The three bugs found this way while bringing up the Rhai interpreter
(`examples/rhai-bench`) each have a small executed test in
`src/translator/tests.zig`.

## 6. The checker (`src/udon/check.zig`)

`check` validates a parsed program against `docs/udon_specs.md` and the node
list (`Library/Wasdon/udon_nodes.txt`). The translator's tests run it on every program
they produce.

| Spec | Check |
|---|---|
| §2 | Sections present, in order, exactly once. |
| §4.4 | Variable and label names; duplicates. |
| §4.6–4.7 | Literal form allowed for the declared type; `this` only on `GameObject` / `Transform` / UdonBehaviour slots; `Int32.MinValue` spelled in hex; `UInt32` above `Int32.MaxValue` carries the `u` suffix; declared types exist in the node list. |
| §4.8 | `.export` / `.sync` name declared variables; sync mode is valid. |
| §5.2 | No two labels at one address; no label after the last instruction. |
| §5.3, §8 | Exported labels are defined; a label starting with `_` is a standard event from the node list. |
| §6 | Parameters present and of the right kind; `JUMP` / `JUMP_IF_FALSE` targets are instruction boundaries or `0xFFFFFFFC`; values that flow through `COPY` into a `JUMP_INDIRECT` operand are instruction addresses; the program cannot run off its end. |
| §6.2 | Stack discipline: `COPY` finds exactly two operands, `JUMP_IF_FALSE` exactly one `SystemBoolean`, `EXTERN` exactly its operands; nothing is left on the stack at a jump or a jump target. |
| §7 | Every `EXTERN` names a node in the list; operand count matches the signature (plus one for an instance receiver); primitive argument and result types match the declared types of the operands. |
| `docs/udon_vm.md` §3 | `COPY` and extern results never retype a primitive slot; heap size within the 1,048,576-slot ceiling. |

It also reports the heap size the program needs.

```sh
wasdon-zig check program.uasm
```

## 7. Optimization before address layout

The translator runs `Asm.optimize` after binding return addresses, jump
tables and event entries. At this stage the optimizer can shorten code and
update every symbolic address before the assembler assigns byte offsets.

**Stack operations.** Each basic block groups a consumer with its preceding
`PUSH` instructions. The SDK catalog identifies receiver, input, output and
reference operands. A parked return address and its `JUMP` stay together,
including when the callee immediately follows the call. A one-operand
`COPY` still consumes the caller's parked address. Assembly with an
unrecognized stack layout passes through in its original form.

**Values and traps.** A copy between identical declared types
can supply a later input directly. A private result used only by a later
copy can be written to the copy's destination when intervening operations
cannot observe that write. Arithmetic on known primitive types can share an
earlier result while its operands and result retain their values. Integer
addition and multiplication can share results with reversed operands.
Floating-point arithmetic retains operand order to preserve signed zero and
observable NaN bits.

The first checked conversion or array read that can still trap executes even
when its result is dead. Successful completion allows a duplicate on the same
values to reuse the earlier result. A successful element store can likewise
supply a later read. Writes invalidate cached reads of arrays that could
alias the destination. For example, copying an integer scratch buffer into
linear byte memory changes the bytes while preserving the integer in the
scratch buffer. Unclassified externs discard the block's cached values.

Unsigned scalar operators, widening integer conversions and identity
conversions use the same value numbering as signed arithmetic. Unsigned
division and checked changes of signedness keep the first possible trap.
Unsigned BitConverter reads depend on writes to byte arrays, and UInt32
and UInt64 array accesses track writes to their respective array types.
`Math.BigMul` and numeric `Min` and `Max` have a single pure result.
`Math.DivRem` can trap and writes both the quotient and the reference
remainder. The optimizer retains the call and invalidates both values.

Integer literal slots and their copies supply constants for signed and
unsigned 32-bit arithmetic, bit operations, shifts and comparisons. Shift
counts use their low five bits. Additions of constant displacements wrap at
32 bits and can share the original base until that slot changes. A known
nonnegative `Int32` converts directly to a `UInt32` literal. Host fields
can change between events, so their initial values alone cannot establish
a constant. The assembler represents Boolean false with a default slot.
When a comparison yields true, a conditional branch can use that truth directly.
A Boolean value needed on the heap can use `Convert.ToBoolean(1)`. New
literal slots count toward the VM heap limit together with the distinct
EXTERN signatures. If the optimized layout exceeds that limit, the
assembler keeps the original layout.

A successful checked conversion can establish that its inverse returns the
original input. For example, `ToInt32(x: Int64)` must still execute when
`x` might overflow. Its subsequent widening back to `Int64` can reuse
`x` while that slot holds the same value. This also applies to narrowing
an `Int32` to a byte and widening it again.

For `i32.wrap_i64(x) & M`, a constant mask in `0..Int32.MaxValue`
bounds the entire result. The optimizer can mask the original `Int64` and
convert the result to `Int32`. It materializes the wide mask in the
shared initialization routine, or at event entry for assembly with separate
entry points. A signed widening from `Int32`, or an `Int64` AND with a
proven small mask, can also make the wrap's two sign-extension shifts
redundant. A constant-pool proof checks the eight little-endian bytes and
the writers of the pool and destination.

After an in-place increment `v = v + C`, a saved copy of the old value
can supply `saved + D` as `v + (D − C)`. The subtraction wraps at 32
bits. Equal offsets require only the current value of `v`. The relation
depends on the versions of both slots.

**Byte ranges.** A successful load establishes both its value and the
validity of the range it read. A store at a disjoint constant address, or
at a disjoint offset of the same unchanged base, preserves the value.
Both successful indices lie between zero and `Int32.MaxValue`, so their
signed difference is strictly within ±2³¹. For offsets of magnitude below
one million, that difference equals the difference of the offsets even if
the address additions wrapped. The pass uses this proof for ranges of
1–1,024 bytes.

A full-width copy from element zero of a typed store buffer can supply a
later `BitConverter` read of the same bytes and primitive type. This also
preserves the bit pattern of floating-point stores. A byte element store
can supply `ByteArray.Get` directly. Changing the stored value's slot,
replacing the array, or writing a possibly overlapping range invalidates
the corresponding reuse.

Within one block an exact overwrite can remove an earlier store when the
intervening operations preserve its fault behavior and cannot observe its
bytes. Adjacent clears and copies can combine in either address order.
The second operation must be in bounds whenever the first succeeds.
A fresh allocation, its known length, or successful accesses can supply
this proof. Copies also require distinct arrays or disjoint complete
source and destination ranges. For example, copying bytes 0→1 and then
1→2 in the same array propagates byte 0 twice. Both copies must execute.
Similarly, a fault in the second clear leaves the first clear visible.

Two to eight full-width stores from one typed staging array can share a
single `BlockCopy`. The addresses must cover consecutive elements. Each
`Set` stays where its value is computed and selects its element by address,
so descending and permuted field order work as well. The array constructor
uses the largest run found for that type. An overwritten address temporary
can be saved at the original low-address copy.

The combined copy validates its whole range before writing. The optimizer
therefore needs bounds from the initial allocation or from successful
dominating accesses. A highest-address-first run can also qualify if a
successful first store proves the lower addresses valid. The proof accounts
for signed-index wraparound. A guard, call, intervening memory access, or
observable assignment ends a candidate run. A later read of staging element
zero can also require the original stores, including when a fault leaves the
buffer available to the next event.

Alignment follows integer constants, shifts, sums, differences, products
and bitwise AND. Four byte swaps can become a word load, a four-byte memory
copy, and a staged word store. Both four-byte ranges must be in bounds and
both starting indices must be multiples of four. Consequently the ranges
are either identical or disjoint. The byte temporaries must be dead, and
the integer staging buffer must already be accessible. A write through the
same memory invalidates cached byte values. Its successful bounds check
remains valid for the same array and address across dominated blocks.

**Control flow and heap lifetime.** Reachability starts at exported events
and includes labels whose addresses are used by reachable code or retained
heap initializers. Direct jumps, return-address constants and address-table
entries can bypass chains of jumps. Conditional branch inversion preserves
the unordered case for floating-point comparisons. Liveness connects each
indirect jump to every symbolic indirect target. An event return can reach
any exported event, and an opaque extern can re-enter a handler that reads a
value before assigning it. Module globals, synchronized fields, exports and
shared runtime state remain observable. The lowering marks slots from the
shared temporary pool and the jumps used for guest calls and returns.
The lowerer uses a dedicated address slot for indirect dispatch so a
numeric `UInt32` temporary cannot feed a computed jump. Parked recursive
frame values live in their array columns across a call. Two consecutive
calls can reuse a column at the same depth when the caller preserves its value.
Shared temporary values die at these transfers. A computed branch inside
a function can still read its incoming temporary values. This distinction
also applies to functions with several callers that park return addresses
on the operand stack.

A Cooper–Harvey–Kennedy dominator tree scopes value numbering. A block
inherits constants, addresses, pure results, successful guards and loads
from its immediate dominator. At a join the pass walks the intervening
predecessors, including back edges. It invalidates changed slots before
using the surviving addresses to identify possibly overlapping writes.
Returning from a dominator subtree restores its parent's facts.
Independent event entries and indirect targets start with a fresh scope.

A loop with a single fall-through preheader can move its header label past
an invariant byte-array load and its address calculation. The first entry
executes the original prefix, including its bounds check. Subsequent
iterations can skip the prefix when its input slots stay fixed and every
write in the loop is disjoint from the loaded bytes. An opaque call or
another path into the loop prevents the move. Arithmetic-only loop
invariants remain under the lowering pass's existing configuration.

The optimizer computes backward liveness with bitsets of private slots.
When the three block-by-slot matrices would exceed 24 MiB, a slot read
before its first assignment in any reachable block is conservatively live
at every block exit within its lifetime. Both modes retain the local passes. Assembly that
looks up program variables by name preserves the named heap, including
slots whose only use is through reflection. Remaining read-only address
constants for the same byte offset can share a slot, and the optimizer
renumbers surviving heap references before rendering.
