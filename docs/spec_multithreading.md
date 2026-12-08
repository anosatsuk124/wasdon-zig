# Cooperative WebAssembly threads on Udon

## Selecting the runtime

Importing `wasi.thread-spawn` or its alias `wasdon.thread_spawn` selects
cooperative threading. An explicit `__udon_meta.options.threads` overrides
the default. Modules with only shared memory, atomic instructions, or
`sched_yield` retain the single-thread lowering in
[Linear memory §12](spec_linear_memory.md#12-shared-memory-and-atomics).

| Metadata option | Default | Meaning |
|---|---|---|
| `threads` | `"cooperative"` with a spawn import, otherwise `"single"` | Selects the calling convention and atomic lowering |
| `maxThreads` | 8 | Pool size including main, from 1 through 64 |
| `threadQuantum` | 64 | Positive Int32 count of loop entries and atomic load, store or RMW checkpoints per turn |
| `callStackSize` | 1024 | Maximum saved frames **per thread**. The product with the pool size must fit a positive Int32 |

## Spawn, initialization and return

`thread-spawn(i32 start_arg) -> i32` reserves a worker slot and returns
its positive TID. A full pool returns `-1`, as does an explicit single-thread
configuration. The module exports `wasi_thread_start(i32 tid, i32 start_arg)`
with no results. Both imports and the worker entry have checked signatures.
A worker releases its slot when the entry returns. Use application state in
linear memory to record completion before another spawn reuses that TID.

The WASI proposal calls for a child instance with the parent's imported
objects, including shared memory. Instance-defined mutable globals therefore
start from their initializers in each child. On Udon, the scheduler models
this with one shared byte array and independent snapshots of mutable Wasm
global slots, including the slots representing imported globals. Udon fields
accessed through getter/setter function imports still belong to the behaviour.
[WASI threads proposal](https://github.com/WebAssembly/wasi-threads/blob/main/README.md#detailed-design-discussion)

Spawn installs the initial global values and replays active data segments over
shared memory. Use passive segments and guard one-time writes when several
instances initialize the same memory. Each worker starts with its own passive
segment references, runs the Wasm start function if present, then enters
`wasi_thread_start`. A pointer such as `__stack_pointer` is private. Its
initial numeric value may coincide across threads, so the producer must give
each worker a distinct stack and TLS region in shared memory.

TID 0 executes the Udon event. On its return the scheduler drains the workers
and restores main's globals for the next event. A trap or WASI `proc_exit`
ends the whole event. A synchronous nested event targeting the same
behaviour while the scheduler is active returns immediately. All threads
share the enclosing Udon event's execution time limit.

Instance-defined tables, their sizes and element segment references are private
to each worker. A spawn instantiates the child's tables, including active
element initializers. Imported tables keep their shared backing arrays. Table64
uses the same rules with 64-bit Wasm indices.

## Continuations and frames

Every reachable Wasm function returns indirectly through a UInt32 slot.
The lowering introduces ordinary calls at loop headers, before atomic
accesses, and at operations that can block. The call graph propagates
suspension back through direct callers and matching indirect-call signatures.
Consequently a caller saves its live locals, pending operands and return
address at every call that can suspend or re-enter it. Both words of a live `v128` are saved, including vector globals. A catch
clears the pending exception before its body runs. Its caught exception
reference stays in the frame across a suspension, so rethrow retains the
original payload. Constant locals can
be reconstructed using the ordinary frame machinery. Recursive unrolling
and the single-thread recursion bypass are disabled in this mode.

Each frame column has `maxThreads * callStackSize` elements. Thread `t`
owns indices from `t * callStackSize` through `(t + 1) * callStackSize - 1`.
A push checks the upper bound before writing. The saved depth is an absolute
column index. All calls, including indirect calls through the function
table, reach suspension points with an empty Udon operand stack.

The scheduler saves the native operation's return address as the resume PC.
Its Wasm caller has already spilled the leaf frame into its slice. Dispatch
restores the selected TID, globals, frame depth and wait result, then performs
a `JUMP_INDIRECT` to the ordinary post-call restore sequence. Each returning
caller unwinds another frame. Two invocations of the same function may
therefore suspend at different instructions or different recursion depths.

| Per-thread array | Element | Contents |
|---|---|---|
| `__thr_state` | Int32 | 0 free, 1 runnable, 2 waiting on i32, 3 waiting on i64, 4 done |
| `__thr_resume_pc` | UInt32 | Worker trampoline or suspended call continuation |
| `__thr_frame_depth` | Int32 | Next frame index within the thread's slice |
| `__thr_arg` | Int32 | Worker start argument |
| `__thr_wait_addr`, `__thr_wait_result` | Int32 | Effective byte address and completion code |
| `__thr_wait_deadline` | Int64 | Nanosecond deadline, negative for indefinite waits |
| `__thr_gN`, `__thr_segN` | Object | Mutable global values and droppable segment references. Object storage also preserves opaque SDK handles carried in i32 slots |

## Scheduling and futexes

Runnable threads take turns in circular TID order. Explicit
`wasi_snapshot_preview1.sched_yield() -> i32` ends a turn and returns 0
on resumption. Every Wasm loop backedge reaches a quantum check. Each
atomic load, store, read-modify-write or compare-exchange checks before
the operation. A thread whose budget reaches zero yields with its operands
preserved. A new turn starts with a full budget. The read and write of an
RMW execute together.

Wait and notify use the effective byte address including the memory offset.
Memory64 futex addresses are checked before conversion to Udon array indices.
Atomic accesses require natural address alignment. Out-of-bounds accesses
trap even when a notify count is zero. Waiting requires shared memory.
[WebAssembly threads proposal](https://github.com/WebAssembly/threads/blob/main/proposals/threads/Overview.md#wait-and-notify-operators)

| Operation or condition | Outcome |
|---|---|
| `wait32` or `wait64`, cell differs from expected | Returns 1 immediately |
| Cell matches, zero timeout | Returns 2 immediately |
| Cell matches, positive timeout | Blocks until notification (0) or deadline (2) |
| Cell matches, negative timeout | Blocks until notification (0) |
| `notify(address, count)` | Wakes matching waiters of either width in circular TID order, starting after the previous notification's last wake. The unsigned i32 count bounds the number woken, which the instruction returns |

Finite deadlines use Unity's monotonic time in nanoseconds with saturating
deadline addition. Each dispatch accounts for at least one nanosecond on
hosts with a coarse or fixed event clock. The scheduler checks expiry when
selecting a thread and when a notifier examines a matching waiter. If all
live threads are blocked, it skips directly to the earliest finite timeout
and deducts the skipped interval from the other finite waits. This keeps
deadline ordering without spending the event's time budget in a delay loop.
If every live thread waits indefinitely, the scheduler takes the Wasm trap
path and ends the event.
