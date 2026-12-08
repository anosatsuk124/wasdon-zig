# Reference types and tables

| Wasm value | Udon slot | Table and typed recursion-frame storage | Null |
|---|---|---|---|
| `funcref` | `SystemUInt32` trampoline address | `SystemUInt32Array` | Zero. Programs with function references or function tables reserve this address for the trap routine. |
| `externref` | `SystemObject` | `SystemObjectArray` | Managed null |

Wasm parameters, locals, globals, results, typed selects and block results
retain these representations across calls. A declared reference local starts
each invocation as null. A typed select takes one result type and preserves
the selected reference or numeric value. Reference constant expressions can
construct a null, name a function, or read a global.

## Function identity and dispatch

`ref.func f` produces the bytecode address of a trampoline specific to
`f`. In a program with function references or a function table the
translator emits the trap routine first, reserving bytecode address zero.
Freshly allocated `UInt32` arrays therefore contain null entries.
`ref.is_null` compares a function reference with zero and an external
reference with managed null using the catalogued object equality operator.

The caller indexes the selected function table and passes a structural
signature ID. The trampoline checks the ID before reading the caller's
argument slots. A trampoline whose signature has no matching call site
traps unconditionally. Its address still identifies a non-null function.
Moving a reference between tables, returning it from a function or
storing it in a passive segment preserves its dispatch behavior. A
function reference is meaningful within its translated program.
[Calls and returns](spec_call_return_conversion.md)

The call graph groups functions from reference-producing instructions
and initializers by signature. An indirect call reaches every member of
its signature group. Recursive calls use the same frame-saving mechanism
as direct calls. Unrolling retargets direct calls and preserves function
identity. Linking an import into the module remaps function indices in
bodies, global initializers and element segments together.

## Table instances and element segments

Imported tables occupy the first Wasm table indices, followed by defined
tables in declaration order. Each instance has a typed array
`__table_{t}` and an `Int32` length `__table_{t}_size`. A host can
provide an imported array in the exported table field before the first
event. Initialization checks its length against the declared limits. An
unassigned import receives a fresh array of the declared minimum size.
Growth replaces the array held in the field. A host using an exported
table should read the field again after a call that can grow it.
Imports bound to the same array share one table. Growth updates each
alias and observes the smallest maximum declared for those imports.

| Segment mode | Binary flags | Behavior |
|---|---|---|
| Active | 0, 2, 4, 6 | Copy into the designated table at instantiation, in segment order, then drop the segment. Flags 0 and 4 target table zero. |
| Passive | 1, 5 | Capture the entries at instantiation. Each `table.init` reads the requested range until `elem.drop`. |
| Declarative | 3, 7 | Declare function references. The runtime segment starts empty. |

Function-index vectors normalize to `ref.func` entries. Expression
vectors retain `ref.func`, `ref.null` and `global.get`. Initialization
reads globals before populating the segments. Static function vectors
can be emitted as packed, layout-resolved addresses. An active segment
whose range exceeds the table faults during initialization.

## Table operations

| Instruction | Behavior |
|---|---|
| `table.get`, `table.set` | The typed array accessor checks the index and reads or writes one entry. |
| `table.size` | Read the current length. |
| `table.grow` | Return the previous length on success. Copy the prefix, initialize the suffix with the supplied reference, then publish the new array and length. A zero delta succeeds at the maximum. |
| `table.fill` | Check the entire destination range before the first write, then fill it with the supplied value. |
| `table.copy` | Use the five-argument `System.Array.Copy` on tables of the same reference type. Both ranges are checked before copying. Overlap works in either direction. |
| `table.init` | Copy from the element segment's captured array into the table, with the same range checks. |
| `elem.drop` | Replace the segment with a shared empty array of its reference type. Repeated drops succeed. |

Table64 uses i64 for active element offsets, table indices, sizes, growth
deltas and fill counts. Indirect calls and indirect tail calls use the
selected table's index type. A mixed-width table copy uses each table's
index type for its start and i32 for its count. Segment source offsets
and counts for `table.init` are always i32.

Indices and counts are unsigned Wasm values. Managed arrays use signed
indices, so a high-bit index or count is out of range. For a fill, the
translator checks both operands are nonnegative and that
`count <= size - destination`. Growth checks `delta <= maximum - size`
before adding. A request beyond the declared maximum or the managed-array
limit of `0x7fefffff` elements returns `-1` and leaves the table intact.
Udon exposes allocation as an extern. A managed out-of-memory exception
during allocation faults the behaviour.

A zero-length operation accepts an offset equal to the corresponding
array length. After a drop, `table.init` can therefore read zero elements
at source offset zero, including when the destination is exactly at the
end of its table.
