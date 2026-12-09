# The `wasdon.v1` ABI

How a WebAssembly module talks to Udon after Wasdon translates it. Every
rule here is checked by the translator (`wasdon translate --strict`) or by
the conformance programs.

## 1. The model

- The Udon VM has no locals, no call stack and no arithmetic: every
  operation is an `EXTERN` call of a .NET method. Wasdon turns each WASM
  instruction into Udon instructions and EXTERNs. An Udon behaviour is one
  instance of your module.
- Your module **imports** Udon methods (externs) and Udon variables
  (fields) as functions, and **exports** functions that become Udon events.
- The translator reads metadata (`__udon_meta`) at translation time only:
  which imports are variables, their types, sync, defaults.

## 2. Calling an extern

Import a function from module **`wasdon.v1`** whose import name is the
**exact node name** from the catalog, e.g.
`UnityEngineTransform.__get_position__UnityEngineVector3`. Its WASM
parameters are the node's ports with role `receiver`, `argument` and
`generic`, in catalog order (receiver first); the `result` port, if any, is
the return value. `wasdon nodes show <name> --json` prints the ports.

| port `passing` | WASM type | what you pass / get |
|---|---|---|
| `value` | per type below | the number itself |
| `handle` | `i32` | an opaque reference to a .NET object (§4) |
| `cell` | `i32` | a handle to a **one-element managed array** for a C# `ref`/`out` parameter (§5) |

| Udon type | WASM | notes |
|---|---|---|
| `SystemInt32` | `i32` | |
| `SystemInt64` | `i64` | |
| `SystemSingle` | `f32` | |
| `SystemDouble` | `f64` | |
| `SystemBoolean` | `i32` | 0 or 1; results are 0 or 1 |
| `SystemByte`, `SystemSByte`, `SystemInt16`, `SystemUInt16`, `SystemChar` | `i32` | converted with a range check: stay in range |
| `SystemUInt32` / `SystemUInt64` | `i32` / `i64` | same bits, unsigned meaning |
| everything else (strings, `UnityEngineVector3`, arrays, enums, Unity objects, …) | `i32` | handle |

A port with role `generic` is the hidden `System.Type` argument of a
generic method (`GetComponent<T>` is
`UnityEngineComponent.__GetComponent__T`): pass a `SystemType` handle, for
example `SystemObject.__GetType__SystemType` of an existing object or
`SystemType.__GetType__SystemString__SystemType`.

An instance method takes its receiver first, passed according to the receiver
port. For an object this is a handle:
`UnityEngineGameObject.__SetActive__SystemBoolean__SystemVoid(go, 1)`.
Constructors (`__ctor__`) and operators (`__op_…`) are static.

## 3. Strings

String parameters and results in `wasdon.v1` are **handles**. Create one
from UTF-8 bytes in linear memory with this one import (note the module):

```
module "udon.static", name "SystemString.__Copy__SystemString__SystemString"
params (i32 pointer, i32 byteLength) -> i32 string handle
```

Build longer text on the Udon side, which is cheap: one EXTERN per
`SystemString.__Concat__SystemString_SystemString__SystemString`,
`SystemInt32.__ToString__SystemString` (receiver is the `i32` value) or
`SystemString.__Format__…`. To read a string back into memory:
`SystemTextEncoding.__get_UTF8__SystemTextEncoding`, then
`SystemTextEncoding.__GetBytes__SystemString__SystemByteArray`, then copy the
`byte[]` into memory (§6).

`UnityEngineDebug.__Log__SystemObject__SystemVoid` takes a `SystemObject`:
pass the string handle. Its log line in the emulator is `[info] <text>`.

## 4. Handles

A handle is an index of an Udon heap slot that holds the object. Rules:

- **Never** do arithmetic or comparisons on a handle, and never make one
  from an integer you computed (0 is a real slot, not null).
- **Never store a handle in linear memory** (struct field, array, global
  variable in memory, anything whose address is taken). Keep handles in
  locals and parameters, return them, or store them in an Udon field (§6)
  when they must outlive the event.
- Test for null / destroyed objects with
  `VRCSDKBaseUtilities.__IsValid__SystemObject__SystemBoolean`.
- Each handle-passed Udon type has its own nominal type in your typed layer; any handle
  converts to `SystemObject` for parameters of that type.

Compilers keep handle-typed locals in WASM locals when they are plain
`i32` values; avoid features that spill locals to the shadow stack
(taking the address of a handle variable, large structs containing handles).

## 5. Cells (`ref` / `out`)

For a port with `passing: "cell"` of type `T`, create a one-element array
`<T>Array.__ctor__SystemInt32__<T>Array(1)`, pass its handle, and read
element 0 after the call with `<T>Array.__Get__SystemInt32__<T>(cell, 0)`
(`__Set__…` to provide an input value for `ref`). Wasdon copies element 0 in
and out around the call. Example: `SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32(31, 4, cell)`
returns 7 and leaves 3 in the cell. The same works for structs such as
`UnityEngineRaycastHit` (`UnityEngineRaycastHitArray`). A few cell element
types have no matching array type in the catalog (ref-to-array ports, some
particle-system structs). The context still supplies a nominal array handle
for each cell. Pass an existing compatible managed array when the catalog
lacks its constructor.

## 6. Fields: Udon variables

An Udon variable is declared in the metadata (§8) and accessed through
imported functions. Convention: module **`wasdon.field`**, getter import
name = field name, setter import name = `set_<name>`.

```
import "wasdon.field" "count"      : () -> i32     reads  the Udon variable count
import "wasdon.field" "set_count"  : (i32) -> ()   writes it
```

| metadata `type` | WASM |
|---|---|
| `bool` | `i32` 0/1 |
| `int`, `SystemInt32` | `i32` |
| `float`, `SystemSingle` | `f32` |
| `SystemInt64` / `SystemDouble` | `i64` / `f64` |
| anything else (`string`, `gameobject`, `transform`, `VRCUdonUdonBehaviour`, `SystemByteArray`, any Udon type name) | `i32` handle |

A getter call costs nothing and a setter is one copy, so fields are the
place for handles that must survive between events (`target`, textures,
arrays) and for state that Unity, other behaviours or the network see.

Special fields:

- **The behaviour itself**: `"type": "VRCUdonUdonBehaviour", "default": "this"`
  (also `gameobject`/`transform` with `"default": "this"`).
- **Linear memory as `byte[]`**: `"udonName": "__G__memory", "type": "SystemByteArray"`.
  Its getter returns the memory array, so
  `SystemBuffer.__BlockCopy__SystemArray_SystemInt32_SystemArray_SystemInt32_SystemInt32__SystemVoid(memory, ptr, dst, 0, n)`
  copies `n` bytes at address `ptr` into another `byte[]` in one EXTERN
  (and the other way round).
- **Event arguments**: standard events deliver their arguments in variables
  you declare as fields, e.g. `onPlayerJoinedPlayer` of type
  `VRCSDKBaseVRCPlayerApi` for `_onPlayerJoined`. `wasdon nodes events --json`
  lists every event's label and variable names.

## 7. Events, and calls in both directions

- Every exported function with no parameters and no results whose name is a
  valid Udon label is an event (unless the metadata has a `functions`
  section, which then lists them).
- Standard events: `_start`, `_update`, `_lateUpdate`, `_fixedUpdate`,
  `_interact`, `_onDeserialization`, `_onPlayerJoined`, `_onPickup`, … —
  the label is `_` + the event name with a lower-case first letter.
- Custom events: any name not starting with `_` (`Ping`, `Run`, `Read`).
- **Udon → your code**: other behaviours, UdonSharp scripts, UI buttons and
  animations call `SendCustomEvent("Ping")`, `SetProgramVariable`,
  `GetProgramVariable` on the Wasdon behaviour. Exported fields appear in
  the Inspector.
- **Your code → Udon**:
  `VRCUdonCommonInterfacesIUdonEventReceiver.__SendCustomEvent__SystemString__SystemVoid(behaviour, name)`,
  `…__SetProgramVariable__SystemString_SystemObject__SystemVoid`,
  `…__GetProgramVariable__SystemString__SystemObject`,
  `…__SendCustomNetworkEvent__…`, `…__RequestSerialization__SystemVoid`.
- An event must finish within Udon's 10 seconds; split long work over
  `_update` or repeated custom events.
- Initialization (data segments, the WASM start function, field defaults)
  runs once before the first event.

## 8. Metadata (`__udon_meta`)

UTF-8 JSON, version 1:

```json
{
  "version": 1,
  "behaviour": {"syncMode": "none | manual | continuous"},
  "fields": {
    "<key>": {
      "source": {"kind": "import", "module": "wasdon.field", "name": "<getter>", "setter": "<setter>"},
      "udonName": "<variable name, default: key>",
      "type": "bool | int | uint | float | string | object | gameobject | transform | udonBehaviour | <Udon type>",
      "export": false,
      "sync": {"enabled": true, "mode": "none | linear | smooth"},
      "default": null
    }
  },
  "functions": {"<key>": {"source": {"kind": "export", "name": "<export>"}, "label": "_start"}},
  "options": {"recursion": "stack", "callStackSize": 1024, "memory": {"initialPages": 1, "maxPages": 256}}
}
```

`default` can be an integer for SystemInt32/SystemUInt32, a number for
SystemSingle, a string for SystemString, or `"this"` for UnityEngineGameObject,
UnityEngineTransform, VRCUdonUdonBehaviour or UnityEngineObject. Use null
or omit the default for other types. Enum-typed
fields cannot have a numeric default: a never-assigned one holds the enum's
zero value (`VRCUdonCommonInterfacesNetworkEventTarget` → `All`); any other
value comes from the Inspector. Synced
behaviours with `"syncMode": "manual"` call `RequestSerialization` on the
owner and apply state in `_onDeserialization`.

Two ways to deliver it:

1. **Sidecar file.** The CLI automatically uses the project's
   `wasdon.meta.json` when present. A manifest can set `[build].metadata`
   to another path, including a file generated by a build step. A supplied
   sidecar takes precedence over embedded metadata.
2. **Embedded**: put the JSON in a data segment and export
   `__udon_meta_ptr` and `__udon_meta_len`, each either an exported `i32`
   global with a constant initializer or an exported nullary function whose
   whole body is one `i32.const` (or one `global.get` of such a global). The
   byte range must lie inside one active data segment. Memory64 also accepts
   `i64` constants for these locators. This is what macros should produce; check with `wasdon inspect program.wasm`.

## 9. What WebAssembly is accepted

Core 1 (MVP) plus bulk memory (`memory.copy`/`fill`, passive segments,
`memory.init`, `data.drop`), sign-extension, non-trapping float-to-int,
mutable globals, multi-value functions and blocks, `call_indirect`,
`return_call`, `return_call_indirect`, `br_table`, the start function, and WASI
preview 1 imports (linked: stdout/stderr lines go to the Unity log, clocks
work, files and sockets answer "not available"). Atomics are rewritten for
the one thread there is. Memory64 pointers and table64 indices use `i64`.
Linear memory is capped at 32767 pages on Udon.

**Rejected**: GC types, relaxed SIMD and multiple threads. Toolchains that default to these need flags to turn them
off (languages.md). Languages that only target WasmGC (Kotlin/Wasm, Dart,
wasm_of_ocaml) cannot be used.

## 10. Cost model

Udon time is the number of instructions, dominated by EXTERNs. Hot code:
`i32` arithmetic, values in locals, `switch` over `if` chains, bulk memory
for copies, speed-optimized builds for kernels. Avoid 8/16-bit arithmetic,
heavy runtimes (GC, schedulers, reflection, formatting) and string building
in linear memory. Recursion works (frames are saved; small self-recursive
functions are unrolled 64 levels). The heap size is computed for you.

## 11. Tools

```sh
wasdon inspect program.wasm [--meta file.json]     # size, imports, unsupported features
wasdon translate program.wasm --strict --meta wasdon.meta.json -o program.uasm --stats
wasdon check program.uasm                          # Udon Assembly rules, node list, heap
wasdon run program.uasm --events "_start,_interact*3,Ping" --profile   # emulator
```

The emulator runs `Debug.Log`, strings, math, arrays, networking stubs
(`IsOwner`, `SetOwner`, `RequestSerialization`), `SendCustomEvent` on the
same behaviour and more; it stops with a clear error on an extern it does
not implement.
