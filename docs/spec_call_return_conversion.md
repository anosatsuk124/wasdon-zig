# Functions, Calls, Returns and Control Flow

## 1. Problem

WebAssembly has functions with parameters, locals, an operand stack,
structured control flow, direct and indirect calls, and recursion. The Udon
VM (`docs/udon_specs.md`, `docs/udon_vm.md`) has:

- three jumps — `JUMP`, `JUMP_IF_FALSE`, `JUMP_INDIRECT` — and no call or
  return;
- no local variables and no value stack: every value is a heap slot, and
  the integer stack only carries heap indices to the next instruction;
- data initializers that are literals, so a code address can only get into
  the heap as a literal the translator computed.

The translator synthesizes a calling convention on top of that. This
document defines it. The implementation is `src/translator/translate.zig`
(module level) and `src/translator/lower.zig` (function bodies).

## 2. Frames

Each reachable function owns a fixed set of heap slots:

| Slot | Name | Type |
|---|---|---|
| parameter *i* | `__{fn}_P{i}__` | by WASM type |
| declared local *i* (index continues after the parameters) | `__{fn}_L{i}__` | by WASM type |
| temporary | `__tmp_{type}_{n}` or `__{fn}_T{n}__` | whatever the value needs |
| return address (only in `indirect` mode, §4) | `__{fn}_RA__` | `SystemUInt32` |

`{fn}` is the function's export name, else its name from the `name` section,
else `f{index}`; sanitized to letters, digits and `_`.

There is exactly one frame per function, not one per activation. That is
sound as long as a function is active at most once; §6 covers the functions
for which that is not true.

**Unreachable functions get no frame and no code.** Reachability starts at
the functions bound to Udon events and the WASM start function and follows
direct and tail calls and, for both indirect call instructions, functions whose references can be
created with the requested signature. Sources include function bodies,
global initializers, and active or passive element segments.

**Locals are zero-initialized only when needed.** WASM zeroes declared
locals on every call; slots keep their previous value. A single pass finds
the locals that can be read before any assignment on some path, and only
those are reset at function entry.

## 3. The operand stack

The WASM operand stack is resolved at translation time. Each stack entry
records where the value can be *read*:

| Entry | Value is in | Becomes invalid when |
|---|---|---|
| constant | a constant slot (`docs/spec_numeric_conversion.md` §5) | never |
| local | the local's own slot | the local is assigned |
| shared | a global, a return register, a field | a call, or an assignment to it |
| temporary | a temporary owned by the entry | the entry is consumed |
| condition | a `SystemBoolean` holding a comparison result | (as temporary / shared) |

`local.get`, `global.get` and constants emit **no code**; they push an
entry. Code is emitted when a value is computed, and reads operand slots
directly:

```wat
local.get $a          ;; entry: local a
local.get $b          ;; entry: local b
i32.add               ;; PUSH a; PUSH b; PUSH T1; EXTERN add     entry: temporary T1
local.set $c          ;; retarget the add's result slot: PUSH T1 → PUSH c
```

Result: `PUSH a; PUSH b; PUSH c; EXTERN "SystemInt32.__op_Addition__…"` —
four instructions.

Three rules keep this correct:

1. **Detach before overwrite.** Before a local, global or field is
   assigned, entries that still refer to it are copied to temporaries.
   Before a call, entries that refer to shared slots are.
2. **Joins use agreed slots.** Values that flow into the end of a `block` /
   `if` from more than one place are moved into join temporaries owned by
   that block; lazy entries never cross a block entry (everything below a
   `block` / `loop` / `if` that could be invalidated inside it is detached
   first, because a write in one arm cannot be compensated in the other).
3. **Retarget only the last instruction.** An entry remembers the `PUSH`
   that named its temporary as an extern's result. The destination is
   rewritten (to a local, a parameter slot, a join slot, a return register)
   only if that extern is still the last instruction emitted.

Consumed temporaries return to a pool of their Udon type. Functions can
share a physical slot when its values die before calls. A temporary that
carries an operand across a call gets a private slot, and recursion saves
the live value in the caller's frame. Ref/out write-backs retain their
inputs across host calls. `--without shared_temps` uses private pools.

## 4. Calls and returns

### Return modes

Cooperative modules use `indirect` for every function. Calls that can
suspend save live frames in the current thread's stack slice. The following
table gives mode selection for single-thread modules. [Cooperative frames](spec_multithreading.md#continuations-and-frames)

| Mode | When | Callee returns with | Caller sets up |
|---|---|---|---|
| `halt` | only Udon events call the function | `JUMP, 0xFFFFFFFC` | nothing |
| `direct` | exactly one ordinary call site and no event, table or cross-function tail entry | `JUMP` to the label after that call site | nothing |
| `stack` | a function that needs a dynamic continuation and whose only tail transfers are direct self calls or inline host calls, with no table or cross-function tail entry | `PUSH, __return_to; COPY; JUMP_INDIRECT, __return_to` | `PUSH` a return-address constant and leave it there |
| `indirect` | everything else | `JUMP_INDIRECT, __{fn}_RA__` | `COPY` a return-address constant into `__{fn}_RA__` |

In `stack` mode the return address lives on the Udon VM's own stack — the
one place in the VM that is a stack. The caller's `PUSH` stays below
whatever the callee pushes and pops for its own instructions; at the end
the callee pushes one more operand and executes `COPY`, which pops both:
the destination `__return_to` and, as source, the address the caller left.
UdonSharp returns from every method this way. Nothing has to be saved
around a recursive call, where a per-function slot would be overwritten.
The VM's stack grows on demand (initial capacity 1024).

A **return-address constant** is a `SystemUInt32` variable `__ra_{N}` whose
initial value is the bytecode address of the label after the call. Layout
runs after all code is emitted and optimized, so the literal is always the
final address.

### Direct call

```
# arguments: caller operands → callee parameter slots
PUSH, <arg0>       PUSH, __callee_P0__     COPY
...
PUSH, __ra_7       PUSH, __callee_RA__     COPY        # indirect mode only
JUMP, <callee entry>
<return lands here>
```

The last argument is passed first; if it was just computed, its computation
writes the parameter slot directly (§3 rule 3) and no `COPY` is emitted.
A private direct callee can use unsigned integer parameter slots when the
caller and callee benefit from carrying the same representation.

### Results

A function leaves result *k* in the **return register** `__ret{k}_{type}`
(shared by all functions). After a call the result is a *shared* entry: the
next instruction usually consumes it straight from the register; it is
copied to a temporary only if another call intervenes. Returning a value
that was just computed retargets the computation to the register. When a
multi-result return places a new value in a register that a later result
still reads, the returning function copies that later value to a temporary
before overwriting the register.
A private direct callee with one unsigned result has a typed return slot.
Its callers track the slot across intervening calls using the same rules.

### `call_indirect`

The caller looks up the selected index in the instruction's `funcref`
table. It places arguments in `__ia{k}_{type}`, the return address in
`__ind_RA` and the canonical signature ID in `__ind_type`. It then jumps
through the table entry. Function signatures compare structurally, including
the reference types of parameters and results.
Table64 uses an i64 index for both indirect call instructions. The translator checks
that the index fits the managed array before dispatch.

Each referenced function has a distinct trampoline address. The trampoline
checks the expected signature before reading any arguments, copies the
arguments and return address into the callee's frame, and jumps to the
entry point. A referenced host import uses its usual operand and result
conversions. If no reachable site requests a function's signature, its
trampoline jumps directly to the trap. The function reference still tests
as non-null. Null entries jump to the trap at address zero.

For a constant slot in a private table, the translator can resolve the
final active initializer and rewrite a matching call as a direct call.
Importing or exporting that table, a runtime-dependent segment offset, or
any instruction that sets, fills, grows, copies into or initializes that
table disables this rewrite for it. The analysis scans nested bodies and
runs before call-graph construction. See [Reference types and tables](spec_reference_types.md).

### Tail calls

`return_call` and `return_call_indirect` transfer control to a callee
whose result types match the current function's results. The callee
writes directly to the same result registers. Nothing resumes in the
function that made the tail call.

- A direct self tail call snapshots arguments that still read parameter
  slots, writes the new parameters, and jumps to the function entry.
  Entry runs the usual local zero-initialization. The continuation stays
  where the original caller put it.
- A cross-function tail target uses a heap return-address slot. The
  caller copies its continuation there and jumps. A caller in `halt`
  mode supplies `__ra_halt`, one in `direct` mode supplies the address
  of its return label, and one in `indirect` mode supplies its RA slot.
  A function that must forward a dynamic continuation uses `indirect`
  mode. This keeps the value in the heap, where `COPY` can read it.
- An indirect tail call writes the continuation to `__ind_RA` and uses
  the same table lookup, signature check and trampoline as an ordinary
  indirect call. A private constant table slot can become a direct tail
  call. A table entry naming a host import uses a Wasm wrapper that
  tail-calls that import.
- A direct tail call to a host import invokes its usual binding and
  immediately returns its results. WASI shims use the same convention as
  other Wasm functions.

Tail transfers add zero saved frames and zero parked VM return addresses.
The call graph includes tail edges when testing re-entry. For example, if
`A` calls `B` and `B` tail-calls `A`, the ordinary call saves `A`'s
live slots. Repeating only tail calls uses constant stack space.

## 5. Control flow

| WASM | Udon |
|---|---|
| `block` | label at the end; branches jump to it |
| `loop` | label at the start; branches jump to it |
| `if` / `else` | `PUSH cond; JUMP_IF_FALSE else`, then arm, `JUMP end`, else arm |
| `br` | move carried values to the target's join slots, `JUMP` |
| `br_if` (no values) | `PUSH !cond; JUMP_IF_FALSE target` — or, with only `cond` at hand, `PUSH cond; JUMP_IF_FALSE skip; JUMP target; skip:` |
| `br_if` (values / return) | `PUSH cond; JUMP_IF_FALSE skip`, copy values, `JUMP target` |
| `br_table` | indexed dispatch for a small proven domain or at least five non-default cases, otherwise one equality test per non-default case |
| `return` | results to return registers, then return (§4) |
| `unreachable` | `JUMP` to the trap routine (logs an error, ends the event) |

Code after an unconditional branch is not lowered.

**Typed block parameters and results.** A block type index names the
function signature for a `block`, `loop` or `if`. Its parameters are
the top operands at entry, above the enclosing stack prefix. Each value
retains its value type and position in the tuple.

- A block or if label receives the result tuple from a branch or from
  fall-through. For an `if`, the condition sits above the inputs and is
  consumed first. Both arms start with the same captured arguments.
  Omitting `else` requires identical parameter and result types and
  forwards the inputs on the false path.
- A loop label receives its **parameters** on the initial entry and on
  every backedge. Its fall-through path produces its **results**, which
  may have a different arity and different types. Header slots are
  reserved for the loop. At the header the body takes its own operand
  copies, so writing a tuple for the next iteration can safely permute
  the previous values. Live operands survive ordinary re-entrant calls
  through the same frame mechanism as other temporaries.
- Every target of a `br_table` receives the same ordered tuple. Both
  dispatch forms prepare each distinct destination before branching.
  Loop optimizations that assume an empty signature apply only to loops
  with the empty block type.

**Comparisons stay Boolean.** A comparison produces a `SystemBoolean`
*condition* entry. `if`, `br_if` and `select` consume it directly; `i32.eqz`
of a condition only flips a flag; bitwise `and`/`or`/`xor` of two conditions
use `SystemBoolean.op_Logical*`; comparisons of a condition against 0 or 1
and complementary `0`/`1` `select`s stay Boolean (`--without boolean_ops`);
and `byte_local` or `i32.load16_u` truth tests convert directly via
`SystemConvert.ToBoolean`. Where a consumer needs the opposite sense
and the comparison is still the last instruction, the comparison's extern is
swapped for its inverse (`<` ↔ `≥`, …; for floats only `==` ↔ `!=`, because
the others differ on NaN) instead of negating at run time. A condition is
converted to `Int32` (`Convert.ToInt32(Boolean)`) only if it is used as a
number. Compare-and-branch is therefore one extern plus `PUSH` and
`JUMP_IF_FALSE`.

**Join copies can be retargeted.** When a block starts by copying a private
temporary, the assembly optimizer can redirect all incoming definitions
to the copy's destination. Each predecessor must lead exclusively to the
join and write the temporary by a copy or pure extern. The slots must share
the same type, the temporary must be dead after the entry copy, and nothing
between the definition and the copy may trap or inspect the destination.
Use `--without merge_copies` to retain the copy.

**A Boolean is never negated to branch on it.** `JUMP_IF_FALSE` jumps on
false, so each branch wants its condition in one particular sense. When the
slot holds the other sense and the comparison cannot be swapped (a float
`<`, a Boolean returned by an extern, a comparison that is no longer the
last instruction), the branch is emitted as a `JUMP_IF_FALSE` over an
unconditional `JUMP`. That is one extra cheap instruction on one of the two
paths, where `SystemBoolean.op_UnaryNegation` would be an extern on both.
A two-arm `if` or a `select` can exchange arms to use the available Boolean directly.

**A local that only holds a condition is a Boolean.** Compilers often
compute a loop's exit condition early and test it after the last statements
of the body — `c = n < 4; n -= 2; br_if c` — which stores the condition in
a local. As an `i32` that costs a conversion at the store and a comparison
with zero at the test. `liveness.boolLocals` finds the locals of which
all definitions preserve a Boolean value. Comparisons, Boolean constants,
copies, bitwise Boolean operators and selects of Booleans qualify.
`local.tee` leaves the same value on the operand stack. A corresponding
byte analysis accepts byte loads, small constants, byte copies and
masking with a byte-sized mask. Both analyses follow copies to a fixed
point. Parameters never qualify.

**A byte in memory is tested where it lies.** A condition that is an
unsigned byte load (`if (flags[i])`, `while (*p)`) becomes one
`BitConverter.ToBoolean(memory, address)` rather than a load, a conversion
and a comparison (`docs/spec_linear_memory.md` §3).

**`br_table` is an indexed jump.** A chain of equality tests costs
`i + 1` externs for case `i`, which is what makes a compiled `match` or a
bytecode interpreter's dispatch slow. With five or more non-default cases
the lowering is instead

```
<carried values → every target's join slots>
in = index <u n                  # one extern if index is known ≥ 0, else two
PUSH in; JUMP_IF_FALSE default
target = __jump{k}[index]        # SystemUInt32Array.Get
JUMP_INDIRECT target
```

two or three externs whichever case is taken. `__jump{k}` is a `uint[]` of
code addresses, one per label of the table. The addresses of all tables are
written into one Base64 string (`__jumps_b64`) when the program is
assembled; the init routine decodes it once and cuts each table out with
one constructor and one `Buffer.BlockCopy`. A case that leaves the function
points at a return sequence emitted after the jump. A constant index is
resolved at translation time and becomes a plain `br`.

For three or more labels, an index proven to lie in `[0, M]` with
`M ≤ 255` can use exactly `M + 1` entries. Unused indices map to the
default target, including a return when the default leaves the function.
This path needs one array get and one indirect jump.
`--without direct_jump_tables` disables the bounded-domain extension.

**Carried values are made ready before the paths part.** The code between
the test of a `br_if` (or the dispatch of a `br_table`) and the jump runs
only when the branch is taken, but the translation-time operand stack is
one object for both paths. Whatever a carried operand still needs — a
pending load emitted, a condition turned into a number — is therefore done
before the test, where both paths execute it.

After emission, `Asm.optimize` threads jumps to jumps, removes jumps to the
next instruction, and drops instructions no jump or fall-through can reach.

## 6. Recursion

A function on a call-graph cycle can be active more than once, and its
single frame (§2) would be overwritten. The call graph is built from direct
calls plus one virtual hub node per canonical function signature: each
function performing `call_indirect` links once to that signature's hub, and
the hub links to every table function of the same signature. This preserves
reachability and strongly connected components identically while keeping
graph size linear in call sites plus table entries (avoiding quadratic
blowup on large indirect-dispatch tables such as Asyncify-instrumented
kernels), and makes indirect re-entrancy checks O(1).

Liveness analysis (`src/translator/liveness.zig`) runs only for functions on
a call-graph cycle when recursion saving is enabled, reuses scratch bitsets,
and caches monotone loop-header lower bounds so deeply nested state-machine
loops converge cleanly.

With `options.recursion = "stack"` (the default), an ordinary call from function *f*
to a function in *f*'s own component **saves *f*'s frame around the call**:

```
for the k-th slot s to save:   __frame{k}[__frame_depth] = s
__frame_depth += 1
<pass arguments, call>
__frame_depth -= 1
for the k-th slot s:           s = __frame{k}[__frame_depth]
```

The recursion stack is stored by column: `__frame{k}` holds the *k*-th saved
slot of every active frame, indexed by one counter (`__frame_depth`). After
lowering all functions and trampolines, `src/translator/frames.zig` analyzes
`COPY` edges and `EXTERN` outputs so columns storing proven scalar value
types (`Int32`, `Int64`, `Single`, `Double`, `UInt32`, `UInt64`, and where present in
the catalog `Boolean` and `Byte`) use typed arrays (`SystemInt32Array`, …)
instead of `SystemObjectArray`, eliminating managed boxing and GC allocation
(`--without typed_frames` keeps `SystemObjectArray`). Slots that may carry
opaque SDK handles, mixed types, or dynamically typed `ref`/`out` writes stay in
`SystemObjectArray`. A concrete `Int32Ref` output, such as the remainder from
`Math.DivRem`, preserves its argument slot’s scalar type. When different callers save different types at the same
ordinal `k`, additional typed arrays `__frame{k}_{Type}` are declared. Live
locals whose reaching value is a known literal are restored with `COPY` on
return rather than spilled to frame columns (`--without frame_constants`).
Saving *n* slots is therefore *n* + 1 externs and restoring them *n* + 1 —
one `Set` or `Get` per slot plus the counter — where a single stack with a
moving top needs two per slot each way.

Consecutive re-entrant calls in straight-line code can reuse saved values.
An unchanged slot keeps its column even when the next call has a different
live set. An intervening read or call argument still needs the first
restore. A write requires a fresh save. When every intermediate array
access is redundant and the intervening instructions cannot trap, the two
calls also share the depth increment. `--without frame_coalescing`
restores independent spills.

**Only live slots are saved.** The slots are

- the parameters and locals that are *live after the call* — read again
  before being overwritten on some path (`src/translator/liveness.zig`: a
  backward pass over the structured body, iterated to a fixed point for
  loops, recording the live set at every call instruction);
- the temporaries of operands still on the stack below the call's
  arguments, and the locals such operands still refer to — `local.get`
  pushes a reference, not a copy, so a local read before the call and
  consumed after it is in use across the call even though no instruction
  after the call names it;
- `__{fn}_RA__` when the function uses `indirect` mode (§4).

Join slots of enclosing blocks and the lowering's scratch slots are never
live across a call and are not saved. For the textbook
`fib(n) = fib(n-1) + fib(n-2)` — which the compiler turns into a loop
around one recursive call — that is two slots: `n` and the running sum.

Saving is done by the caller, before the arguments are written, because a
self-recursive call writes its arguments into the very parameters being
saved. Each column is allocated by the init routine with
`options.callStackSize` entries (default 1024): that is the maximum depth
of active re-entrant calls, and exceeding it raises a .NET
`IndexOutOfRangeException`, which halts the behaviour. Columns are declared
on demand — a program without recursion has none, and one whose largest
saved frame has five slots has five. Calls to functions outside the
caller's component cost nothing extra.

`options.recursion = "disabled"` suppresses all saving. It is only correct
if no function is ever actually re-entered; it exists for programs where
indirect calls make the conservative call graph look cyclic.

### Self-tail calls and direct-call inlining

After linking WASI shims and resolving constant table calls, the translator
computes reachability from the event bindings and module start. A direct
self-call followed by a return, or at the end of an arm that returns its
result, can reuse the current activation. The arguments have already been
evaluated. Reverse-order stores assign them to the parameters, then typed
zeroes reset declared locals whose incoming values are live. A branch starts
the next iteration. A result block retains the original function label for
branches, including branch tables. This also works in functions with a mix
of tail and non-tail calls. Only the remaining recursive calls can need
frames. Use `--without tail_rec` to retain the recursive calls.

Direct-call inlining visits callees before callers. It copies a callee with
one reachable call site, up to 512 Wasm instructions, when it has no table
entry, event binding or start role. Other sites can copy up to 40 instructions,
or 80 inside a loop. For those sites the caller gets a growth allowance equal
to its initial size, clamped to 40–512 instructions. The shared duplication
allowance is 8,192 instructions. Both allowances charge for parameter and
local initialization. The inliner also caps local count and expanded site
size. Imports, recursive callees and multi-result calls retain their calls.

Each copied site has fresh typed locals. Its entry assigns parameters and
resets any declared locals that can be read before assignment, including on
repeated visits to the same site. A result-typed block replaces the implicit
function label. A return branches to that block, leaving the caller's earlier
operands and continuation intact. Recomputing reachability removes the code
and heap slots of helpers whose last call disappeared. Use
`--without inlining` to measure the effect independently.

### One level of self-recursion inlining

Before recursive function cloning, a reachable function that calls itself
directly can inline one level at each self-call. A call that immediately
reaches the base case then returns through a local block. Calls in the
copied body still use the function entry. Each site has separate parameter
and local slots, with the same initialization and return handling as
ordinary direct-call inlining.

The function must be the sole member of its recursive component, have at
most one result, and have no event binding. Functions converted by the
tail-recursion pass keep their existing loop. The pre-expansion budget
is 40 cost units. A scalar load counts as three units and a store as
four to account for their Udon address and byte operations. Other Wasm
instructions count as one. The estimated cost over all copied sites and
the final instruction count, including local initialization, must each
fit within 140. The recursive cloning budget below applies to the expanded
body. Use `--without recursion_peel` to measure this pass independently.

### The first levels save nothing

Frames are saved because both activations of a function use the same
slots. A second copy of the function has slots of its own. So before
translation (`src/translator/unroll.zig`) a small function that calls
itself is given `depth` copies:

```
callers ──► f#0 ──► f#1 ──► … ──► f#(depth-1) ──► f ──┐
                                                  ▲   │ saves its frame
                                                  └───┘
```

Every call of `f` from another function goes to the first copy; where the
original calls itself, each copy calls the next and the last calls the
original, which still calls itself and saves its frame as described above.
No copy can be active twice, so the call graph shows them as ordinary
functions: their calls are argument `COPY`s and two jumps, and they return
through a slot or straight to their single call site (§4). A recursion
deeper than the copies simply continues in the original.

A function qualifies when

- it remains reachable after inlining, calls itself directly, and is the only member of its call-graph
  component — nothing it calls, directly or through the table, can lead
  back to it;
- 16 copies of it fit in the budget of 2048 WebAssembly instructions, i.e.
  it has at most 128. Small functions are where the frame is most of the
  cost, and a few levels of a large one would not pay for the code.

`depth` is `options.recursionUnroll` (default 64) or as many as fit in the
budget, whichever is less; 0 turns the rewrite off. The cost is code and
heap: every copy has the function's instructions and its slots. The
function table and exports keep pointing at the original.

Measured on the benchmark's recursive workloads (`docs/benchmarks.md`,
step 12): `fib(20)` 142 296 → 76 626 executed externs, `tarai(8, 4, 0)`
97 682 → 22 058, and `ack(3, 4)`, which goes 123 deep, 51 292 → 38 000.

## 7. Events and initialization

A function bound to an Udon event (`docs/spec_udonmeta_conversion.md`) gets
an exported label:

```
.export _update
_update:
    PUSH, __inited
    JUMP_IF_FALSE, <init stub for this event>
    <enter the function: JUMP, or COPY __ra_halt → RA and JUMP>
```

`__ra_halt` holds `0xFFFFFFFC`, so an `indirect`-mode function bound to an
event returns straight out of the VM.

**Initialization runs before the first event, whichever it is.** Every
event entry tests `__inited` (a `SystemBoolean`, false until set) and
detours through the init routine once. Nothing depends on Udon delivering
`_onEnable` or `_start` first, and re-enabling the object does not
re-initialize. The init routine, in order:

1. allocates linear memory and copies its data segments
2. decodes the constant pool and prepares store arrays and other shared slots
3. assigns globals in declaration order, then initializes tables and element segments
4. allocates the recursion frame arrays and sets `__inited`
5. calls the WASM start function, if present
6. copies Inspector values into memory-backed fields.

Event functions must take no parameters; results are ignored.

**Nested events.** `SendCustomEvent` on the behaviour itself runs the target
event inside the current one. Because frames are static, the nested event
must not reach a function that is active in the outer one.

## 8. Limits

- `br_table` with fewer than five non-default cases is a linear chain of
  comparisons.


### Udon slot liveness

The Udon assembly optimizer computes live-out values for dead-write
elimination and for retargeting the producers of a control-flow merge.
Its graph includes direct transfers, shared nodes for indirect targets
and event entries, and edges for fallthrough.

Small programs use dense bitsets. For larger programs, the optimizer
indexes upward-exposed reads and definitions by block. To answer a
live-out query, it searches forward from the block's successors for a
read and stops following a path at a definition. An unknown-effect
extern may re-enter an event and observe any globally exposed private
slot, so the search also succeeds at the first such extern when the
slot has no earlier definition in that block. Call-scratch slots
cannot be observed this way, and a transfer that clobbers the scratch
pool ends their lifetime.

The search shares one queue and visited array across all slot queries.
A bounded cache records successful paths and exhausted searches.
`--without scalable_liveness` restores the conservative exposed-slot
fallback above the dense allocation limit.
