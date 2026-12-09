# Host Import Conversion

## 1. Problem

A WASM module reaches its host through function imports, each a
`(module, name)` pair with a WASM function type. The Udon VM reaches .NET
only through `EXTERN` with a signature string (`docs/udon_specs.md` §7).
The translator has to turn the first into the second without a per-import
table that would need editing for every new extern.

SDK language packs import exact node names from `wasdon.v1`. The translator
reads receiver, argument and result slots from the Worlds SDK port definitions
in `Library/Wasdon/udon_nodes.txt`. The pack receives the same slots as JSON. A generic
type argument is an explicit `SystemType` handle. Each `ref` or `out` argument
is a handle to a one-element array of its SDK element type. The translator
passes element zero to Udon and writes the updated value back after the call.
The following sections also describe imports from older producers using
`env`. [Language pack ABI](language-packs.md)

## 2. The import name is the extern signature

An import whose **name** is an Udon extern signature is called as that
extern. Nothing else is declared anywhere.

```zig
extern "env" fn @"UnityEngineTransform.__set_position__UnityEngineVector3__SystemVoid"(self: i32, pos: i32) void;
```

```rust
#[link(wasm_import_module = "env")]
unsafe extern "C" {
    #[link_name = "UnityEngineTransform.__set_position__UnityEngineVector3__SystemVoid"]
    fn transform_set_position(this: i32, pos: i32);
}
```

The signature grammar is `<Type>.__<method>__<arg>_<arg>…__<ret>`, with the
argument list omitted or `SystemVoid` for no arguments; see
`src/udon/nodes.zig` (`parseSignature`). An import that is neither a
signature nor bound by `__udon_meta` (§6) is a translation error.

**Existence check.** The signature is looked up in the node list
(`Library/Wasdon/udon_nodes.txt`). A missing node would make the program load and
then silently never run (`docs/udon_specs.md` §7.4), so the translator
warns, or fails with `options.strict` / `--strict`.

**String overloads.** Udon sometimes exposes only the `SystemObject`
overload of a method commonly called with a string (`Debug.Log`). A
signature written with `SystemString` that is not in the node list is
redirected to the same signature with `SystemObject` if that exists; the
argument is still marshalled as a string.

## 3. Mapping WASM parameters to extern operands

The WASM parameters are matched to the signature left to right.

### Receiver

A signature does not say whether the method is static. Instance methods
take the receiver as an extra **leading** WASM parameter. The translator
decides from the parameter count: with *A* signature arguments, *A* WASM
parameters means static and *A* + 1 means instance. Constructors (`ctor`)
and operators (`op_*`) are always static.

### Argument types

| Signature type | WASM parameter(s) | Passed as |
|---|---|---|
| `SystemInt32`, `SystemInt64`, `SystemSingle`, `SystemDouble` | `i32`, `i64`, `f32`, `f64` | the slot itself |
| `SystemBoolean` | `i32` | the `Boolean` if the value is a comparison result, else `Convert.ToBoolean(Int32)` |
| `SystemByte`, `SystemSByte`, `SystemInt16`, `SystemUInt16`, `SystemChar` | `i32` | `Convert.To<T>(Int32)` (range-checked) |
| `SystemUInt32`, `SystemUInt64` | `i32`, `i64` | bit reinterpretation (`BitConverter.GetBytes` + `ToUInt32/64`) |
| `SystemString` | pointer and length (see below) | `Encoding.UTF8.GetString(memory, ptr, len)` |
| `SystemString` | `i32` | a string handle (see below) |
| `<T>Ref` (`ref` / `out`) of a 32/64-bit scalar | address of the memory index type | a temporary loaded from that address before the call and stored back after |
| other host types | `externref` or `i32` | an object reference or an opaque handle |

**Strings.** A pointer has the memory index type. The length is i32 in memory32
and may be i32 or i64 in Memory64. Both values must fit the byte array.
If the parameter count fits "every `SystemString` is a
(pointer, length) pair", strings are marshalled from linear memory — one
extern each. If it fits "one parameter per argument", they are handles.
With exactly one string argument the two readings can collide (*A* + 1
parameters is both "static, marshalled" and "instance, handle"); the
marshalled reading wins. Importing from module `udon.instance` or
`udon.static` forces the receiver convention and removes the ambiguity.

**Generic methods** (`T` / `TArray` in the signature) take hidden
`SystemType` operands. Extra trailing WASM parameters are passed through
unchanged so the producer can supply them (for example from
`SystemType.__GetType__SystemString__SystemType`).

### Results

| Signature return | WASM result | |
|---|---|---|
| `SystemVoid` | none | |
| `SystemInt32`, `SystemInt64`, `SystemSingle`, `SystemDouble` | `i32`, `i64`, `f32`, `f64` | written straight to its destination |
| `SystemBoolean` | `i32` | stays a `Boolean` until used as a number; `if (extern())` is one extern |
| narrow integers | `i32` | `Convert.ToInt32` |
| `SystemUInt32`, `SystemUInt64` | `i32`, `i64` | bit reinterpretation |
| other host types | `externref` or `i32` | an object reference or an opaque handle |

A WASM import may declare no result for a method that returns one; the
result is discarded.

## 4. Handles

Producers with reference-type support can pass an object receiver or argument
as `externref` and receive an object result in a `SystemObject` slot. This
preserves object identity through Wasm locals, globals, calls and tables.
For example, `SystemObjectArray.__Get__SystemInt32__SystemObject` has
the Wasm signature `(externref, i32) -> externref` including its receiver.

The legacy ABI carries Udon objects and structs in **opaque `i32` handles**.
The Wasm value refers to a heap slot that holds the host value. This works because Udon slots are dynamically typed and `COPY`
carries the type along (`docs/udon_vm.md` §3).

Rules for producers:

- **Never do arithmetic or comparisons on a handle.** It is not a number;
  reading it as `Int32` halts the behaviour. Test for null with an extern
  (`VRCSDKBaseUtilities.__IsValid__SystemObject__SystemBoolean`).
- **Never store a handle in linear memory** — not in a struct, an array, a
  `static`, or anything whose address is taken. Memory holds bytes; the
  object would be lost and the store would fault. Keep handles in locals,
  pass them as arguments, return them, or keep them in an Udon variable
  (§6).

Results of handle type are written to temporaries declared with the Udon
type the signature names, so each slot keeps one type.

**Strings are handles too** when they are not marshalled: a `SystemString`
result, or a string argument in the one-parameter-per-argument form, is a
.NET string held by Udon. A program can build text entirely on the Udon
side — `String.Concat(a, b)`, `Int32.ToString()`, `Debug.Log(object)` — at
one extern per operation, which is how UdonSharp code does it and is far
cheaper than assembling bytes in linear memory. `String.Copy(ptr, len)`
turns bytes into such a handle.

## 5. Enum arguments

Udon Assembly cannot create a non-zero enum value: the assembler only
initializes enum variables to `null` (the default, 0), and Udon exposes no
conversion from integer to enum. Three ways around it:

- an overload without the enum parameter (`Texture2D(int, int)`);
- **the enum's zero value**, from a variable that is never assigned: a
  field of the enum's type bound to a getter import
  (`"type": "UnityEngineFilterMode"` reads as `FilterMode.Point`);
- **a value read from an object that has it**: `Texture2D.format` of a
  texture made by the two-argument constructor is `RGBA32`, which can then
  be passed to the four-argument one.

`examples/udon/udon.zig` (`newTexture`) uses the last two to make an
RGBA32, mipmap-free, point-filtered texture at run time. Failing all that,
receive the value in an Udon variable assigned in the Inspector.

## 6. Udon variables as imports

`__udon_meta.fields` can bind a function import to an Udon variable instead
of an extern (`docs/spec_udonmeta_conversion.md`):

```json
"texture": {
  "source": { "kind": "import", "module": "env", "name": "udon.texture", "setter": "udon.set_texture" },
  "udonName": "_texture", "type": "UnityEngineTexture2D", "export": true
}
```

```zig
extern "env" fn @"udon.texture"() i32;          // read  _texture
extern "env" fn @"udon.set_texture"(t: i32) void; // write _texture
```

- A call to the getter emits no code; the variable is read where the value
  is used. A call to the setter is a `COPY`, or nothing at all when the
  value was just computed (the computation writes the variable).
- The variable has a real Udon type, so it can be exported to the Inspector,
  synced, initialized to `this`, and read by other behaviours.
- This is where handles that must outlive a function call are kept.
- A field whose `udonName` is the linear memory's variable name yields the
  memory `byte[]` itself (`docs/spec_linear_memory.md` §10).

`Boolean` fields read as a condition and are written from one; `Int32`,
`Int64`, `Single` and `Double` fields map to the matching WASM type; every
other type is a handle.

## 7. Worked example

```zig
extern "env" fn @"UnityEngineDebug.__Log__SystemString__SystemVoid"(ptr: [*]const u8, len: usize) void;

export fn _interact() void {
    const msg = "hi";
    @"UnityEngineDebug.__Log__SystemString__SystemVoid"(msg.ptr, msg.len);
}
```

```
PUSH, __utf8
PUSH, __G__memory
PUSH, __c_i32_65536          # ptr
PUSH, __c_i32_2              # len
PUSH, ___interact_T1__       # SystemString temporary
EXTERN, "SystemTextEncoding.__GetString__SystemByteArray_SystemInt32_SystemInt32__SystemString"
PUSH, ___interact_T1__
EXTERN, "UnityEngineDebug.__Log__SystemObject__SystemVoid"
```

## 8. Imports of a module with its own host

Everything above is for modules written with Udon in mind: their imports
*are* extern signatures. A module built for some other host — a browser,
a custom runtime — imports that host's functions, by that host's names,
and often cannot be rebuilt. `__udon_meta.imports`
(`docs/spec_udonmeta_conversion.md`), usually given as a sidecar file,
binds such imports by name to one of the few things a host function
typically is:

| Binding | Import type | What the function does |
|---|---|---|
| `{ "as": "write" }` | `(pointer, length)` with or without an `i32` result | Console output. The bytes are UTF-8 text for the log, shown a line at a time (`Debug.Log`), in the same buffer as WASI's stdout; white space at the end of a line — the `\r` of a terminal's `\r\n` — is dropped. Returns `length`. |
| `{ "as": "clock" }` | `() → i64` | Nanoseconds since the application started. |
| `{ "as": "panic" }` | `(message)` | The NUL-terminated string at `message` goes to the error log; pending console output is shown first; the event ends. |
| `{ "as": "halt" }` | any | `Debug.LogError("<module>.<name> was called: this host does not have it, and the event ends here")`; the event ends. For functions that cannot be given a meaning: starting a thread, loading code. |
| `{ "returns": n }` | any parameters; no result, `i32` or `i64` | The constant `n`. For functions whose "not available" answer is a number. |

A key is `module.name`; a trailing `*` matches any rest. Bindings are
tried in the order written and the first match applies, so specific names
go before patterns:

```json
"imports": {
  "env.console_put": { "as": "write" },
  "env.sys_*":       { "returns": -38 },
  "env.*":           { "as": "halt" }
}
```

Like WASI (`docs/spec_wasi_preview_1.md` §2), these are *linked*, not
lowered: before translation each bound import is replaced by a function
defined in the module, its body WebAssembly over Udon externs
(`src/translator/wasi.zig`). The message of a halting import is the
default value of an Udon string variable, `__import{n}`. An import whose
type is not the bound function's is an error. Imports that match no
binding are treated as before: an extern signature, or an error.

`wasdon-zig inspect module.wasm --meta sidecar.json` shows how many
imports the metadata covers and names the ones left over.

