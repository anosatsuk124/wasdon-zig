# WebAssembly exceptions on Udon

Wasdon implements legacy `try` handlers and modern `try_table` handlers in the same module. A throw in either format can reach a handler in the other, including through direct calls, table calls and recursive calls. Handler lookup follows WebAssembly control flow. A .NET fault raised by an Udon extern remains a VM fault.

## Tags and handlers

The tag section (ID 13) comes between memory and globals. Each entry encodes attribute zero and the index of a function type with zero results. Its parameters give the payload types in declaration order. Imported tags precede defined tags in the module's tag index space. Tag imports and exports use descriptor 4. Within the translated behaviour, matching compares tag indices, so two definitions with identical payload signatures remain distinct. Udon has no host tag object to pass between separately instantiated behaviours.

| Instruction | Normal and exceptional control flow |
|---|---|
| `try` | Normal completion yields the declared results. On a throw, visit the catch clauses in source order. A matching tagged catch receives the payload. A catch-all receives an empty stack above the surrounding operands. |
| `delegate d` | Terminates the protected body. Resume handler lookup at enclosing label `d`, counting from the parent of the delegated try. A target at function scope propagates to the caller. |
| `rethrow d` | Reactivate the exception saved by the catch at control-label depth `d`. Intervening blocks and loops count toward the depth. Execution resumes handler lookup at the rethrow site. |
| `try_table` | On a match, branch to a label in the scope enclosing the table. A tagged clause passes its payload. A catch-all passes no payload. The `_ref` variants append the exception reference as the final branch argument. |
| `throw tag` | Consume the tag's arguments, create a fresh exception and enter the innermost active handler. |
| `throw_ref` | A non-null operand raises the same exception again. A null operand traps, including inside a catch-all. |

Both forms of try accept block parameters and multiple results. A tail call inside a try exits the current function and its handlers before entering the callee. An exception from that callee propagates to the caller that supplied the continuation.

Handlers run outside the protected body of their own try. A new throw in a handler searches outward. Normal branches, returns and loop backedges can leave the protected scope without updating any runtime handler stack. [Legacy exception instructions](https://github.com/WebAssembly/exception-handling/blob/main/proposals/exception-handling/legacy/Exceptions.md) · [Modern exception instructions](https://github.com/WebAssembly/exception-handling/blob/main/proposals/exception-handling/Exceptions.md)

## Exception identity and payload

Each `throw` allocates one `SystemObjectArray`. Its first two elements hold the tag and a sequence number. The remaining elements hold the original payload values in declaration order, including 64-bit integers, floating-point values and references. A `v128` payload occupies two consecutive elements, low word first. The translator never mutates a finished record. A fresh array gives each throw a distinct identity even if the 32-bit sequence counter wraps. There is no table retaining every exception ever thrown.

A nullable `exnref` (binary `0x69`) holds this array or null. A `catch_ref` or `catch_all_ref` branch supplies a non-null `(ref exn)`, which can be stored in a nullable local, global or exception-reference table. A legacy catch containing a rethrow saves its record in a function temporary. Nested catches can therefore replace the active exception without changing any saved reference.

During propagation, `__exn_active` is true and `__exn_record`, `__exn_tag` and `__exn_id` describe the exception. A matching handler extracts its arguments and clears these slots before executing user code. The inactive tag is `-1`. The runtime keeps the sequence counter separately.

## Calls and recursive frames

The call graph marks a function when it encounters `throw`, `rethrow` or `throw_ref` in its body and propagates that mark to callers. Strongly connected components include the dispatch nodes used for indirect-call signatures. This analysis runs on the rewritten module, so recursive copies created by unrolling receive their own results. A function that catches every exception it throws can still receive the mark.

1. A callee with an unhandled exception uses its normal return address. A function using the Udon stack pops its own parked address.
2. The caller restores its saved frame, including live locals, pending operands, return-address slots where applicable and any saved catch records.
3. At a potentially throwing call site, `PUSH __exn_active` and `JUMP_IF_FALSE normal` resume normal execution when the callee succeeds. The exceptional path enters the caller's lexical handler or returns to its caller. Return-value registers are read only on the normal path.

Liveness includes the exceptional successors of throwing calls. For example, a recursive call followed by an assignment normally kills the old local value. If the enclosing catch reads that local, its old value must be saved across the call. Each activation restores its own slots before its handler runs. [Calling convention and frames](spec_call_return_conversion.md)

Calls to functions known to be unable to throw use the ordinary calling sequence. Modules without reachable exception handling emit zero exception-state slots and zero exception tests. Entering a try requires no runtime handler allocation.

## Traps at event boundaries

An exception escaping a Udon event or the module start function logs a WebAssembly trap and faults the behaviour. A null `throw_ref` propagates an uncatchable failure through the same return paths so that recursive frames and parked return addresses are released first. At the boundary, Udon's ordinary halt address would return successfully from the event. The generated error path therefore logs the diagnostic and invokes an array member on a known-null receiver to produce a VM fault.
