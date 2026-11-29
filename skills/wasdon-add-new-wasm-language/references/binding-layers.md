# Binding layers

A pack gives users three layers. Layers 1 and 2 are **generated** by
`lang/bindings.py` from the catalog on every `bindings generate`; Layer 3 is
**hand-written** in `library/` and copied over the generated files. Users
normally write against Layer 3 and drop to Layer 2 for anything else.

```
bindings/               (= the generate output directory, inside each project)
  <raw file>            Layer 1: 33,291 imports, one per extern
  <typed file(s)>       Layer 2: one handle type per Udon type, members per extern
  <library files>       Layer 3: copied from the pack's library/
  <package manifest>    whatever the language needs (Cargo.toml, Package.swift, go.mod, build.zig.zon, …)
```

Generate deterministically (same catalog → byte-identical files) and in one
pass over the nodes; write each file once (`wasdon_pack.write`). Large files
are expected: if the compiler struggles with one huge file, split by owner
type initial or by namespace, but keep every symbol name stable.

## Layer 1 — raw (`-sys`)

For **every** `node in catalog.externs`, declare one imported function:

| aspect | value |
|---|---|
| import module | `"wasdon.v1"` |
| import name | `node.name`, byte for byte |
| local identifier | `node.symbol` (escape keywords with a trailing `_`) |
| parameters | `node.wasm_params` in order (`i32`/`i64`/`f32`/`f64`) |
| result | `node.wasm_result`, or none |

Name parameters `p0, p1, …` or after the ports (`sanitize(port.name)`; empty
names exist). Do not change types: `bool` in Layer 1 would make some
compilers emit different code; booleans are `i32` here.

Also declare, once, the string constructor of abi.md §3 (module
`udon.static`) and helpers for field imports if the language needs them to
be declared per field by users (see Layer 3).

The probe and coverage check call Layer 1 directly, so every node must be
callable from it.

## Layer 2 — typed

1. **Handle types.** For every `t in catalog.types` with `t.is_handle`,
   declare a distinct nominal type wrapping one `i32` (Rust/Swift/C++
   struct/newtype, Zig `enum(i32)`, Go named type, C `typedef struct
   { int32_t h; }`). Name it `t.names["pascal"]` (`VRCPlayerApi`) or the
   style your language uses for types (or `t.name` if you prefer explicit
   namespaces). Short names can shadow your standard library (`String`,
   `Array`, `Type`, `Object`): use the full name (`SystemString`) for those. Give every handle type:
   - construction from and access to the raw `i32` (for Layer 1 interop),
   - conversion to the `SystemObject` handle type (implicitly where the
     language allows, else a method `object()` / `asObject()`),
   - an unchecked cast to any other handle type (`cast<T>()`, `as(T)`) —
     Udon's catalog has no inheritance data, so upcasts and downcasts are the
     user's responsibility,
   - `isValid()` via `VRCSDKBaseUtilities.__IsValid__SystemObject__SystemBoolean`
     (three types — `UnityEnginePhysicsScene`, `UnityEnginePhysicsScene2D`,
     `VRCSDKBaseVRCPlayerApi` — already have an `IsValid` member; let the
     generated member win there).
   Scalars (`passing: value`) are native types: `SystemInt32` → 32-bit int,
   `SystemInt64` → 64-bit, `SystemSingle` → 32-bit float, `SystemDouble` →
   64-bit float, `SystemBoolean` → bool, `SystemUInt32/64` → unsigned
   32/64-bit, narrow ints → the narrow native type or 32-bit int.

2. **Members.** For every node, add a member to its owner type
   `catalog.type(node.owner)`. If the owner is not a handle type (scalars
   such as `SystemInt32`) or has no `Type_` entry at all (34 owners), put
   static members in a namespace/struct named after the owner (`Int32Ops`,
   `SystemMath`, `UnityEngineMathf`). Some of those 34 owners also have
   instance members (`VRCSDKBaseVRCShader`, `VRCSDKBaseVRCRenderTexture`
   inherit `System.Object` methods): give such an owner a handle type too.
   - name: take it from the names the CLI computed — do not invent a
     scheme. Pick the style of your language's conventions (`"snake"`,
     `"camel"` or `"pascal"`), then:
     - languages that overload on parameter types (C++, Swift, C#,
       Kotlin, D…): `node.plain[style]` (`GetValue`, `getValue`) and let
       the parameter types tell the overloads apart;
     - languages without overloading (C, Zig, Rust, Go, Nim…):
       `node.unique[style]` — the primary overload (fewest, simplest
       parameters) keeps the plain name (`get_value`), the others add
       their parameter types (`get_value_int32_int32_int32`), unique
       within the owner;
     - escape your keywords with a trailing `_`; for C-style free
       functions prefix the owner's `type.names[style]`.
     `wasdon nodes names --style snake` prints the whole table, so users
     can look names up. Every generated member gets a doc comment with
     `node.signature` (`Array.GetValue(Int32 index1, Int32 index2) ->
     Object`) and the exact Udon node name.
   - properties: where the language has computed properties, a non-overloaded
     getter/setter pair may become `node.property`; otherwise keep
     `get_x`/`set_x` methods. Never let a property shadow a method.
   - static vs instance: `node.static` → static member / free function;
     otherwise an instance member whose receiver is `self`.
   - parameter types from each port of `node.arguments`:
     `value` → the native scalar; `handle` → `catalog.handle_type(port.type)`
     or your Object type when that is `None` (generic placeholders);
     `cell` → your `Cell<T>` (or the `<T>Array` handle type); role
     `generic` → the `SystemType` handle type.
   - result: same mapping; `None` → void.
   - body: convert each argument to its raw form and call the Layer 1
     symbol; convert the result back (i32 → bool for SystemBoolean, i32 →
     handle wrapper).
   Mark everything inline / always-inline so the typed layer costs nothing.

3. **Arrays.** `t.element` tells you `SystemInt32Array` holds `SystemInt32`.
   Add `Get`/`Set`/`Length` convenience only through the generated members
   (`SystemInt32Array.__Get__SystemInt32__SystemInt32` exists as a node).

## Layer 3 — the Udon library (`library/`)

Hand-written, idiomatic, small. It must cover, with documentation comments
and an example in the pack README:

| capability | minimum API (adapt names to the language) |
|---|---|
| strings | `str("text")` → String handle (via `udon.static` Copy); `concat`; int/float → String via the generated `ToString` members |
| logging | `log(x)`, `warn(x)`, `error(x)` accepting a string literal or any handle |
| fields | declare an Udon variable with getter/setter imports from module `wasdon.field` (`name`, `set_name`); typed accessors |
| metadata | either (a) a declarative macro/DSL that defines fields/events and emits `__udon_meta` (embedded or as a generated `wasdon.meta.json`), or (b) documented use of `wasdon.meta.json` |
| events | how to export `_start`, `_update`, `_interact`, custom events; event-argument variables (`onPlayerJoinedPlayer`) |
| behaviour | `self`/`this` behaviour, game object and transform handles (fields with `"default": "this"`) |
| networking | `takeOwnership(go)`, `isOwner(go)`, `requestSerialization(self)`, `sendCustomEvent(target, name)`, `sendCustomNetworkEvent`, `setProgramVariable`/`getProgramVariable` |
| memory | `memory()` (the `__G__memory` field), `copyToArray(ptr, len, byteArray, offset)`, `copyFromArray(...)` via `SystemBuffer.BlockCopy` |
| cells | `Cell<T>`: allocate a one-element array, pass it, read `.value` |
| types | `typeOf(handle)` (`SystemObject.__GetType__SystemType`) for generic ports |
| math/time | thin wrappers the starter needs (`Time.deltaTime`, `Mathf`), all from Layer 2 |

**Macros.** If the language has macros, compile-time evaluation or
annotations (Rust `macro_rules!`/proc macros, Zig `comptime`, C/C++ X-macros
and `constexpr`, Swift macros, Nim templates, D mixins), use them so that a
user declares a field or event once and gets the import declarations, the
typed accessors **and** the metadata entry. The metadata can be embedded
(`__udon_meta_ptr`/`__udon_meta_len`, abi.md §8) or written by the build.
Languages without macros (Go, C) may generate code in `build` (a `go
generate`-style step in `lang/build.py`) or keep `wasdon.meta.json`.

Keep Layer 3 free of heap allocation, formatting runtimes and global
handles in memory (abi.md §4). Everything it does is an EXTERN at run time.

## `describe(node, catalog)`

Return the one-line Layer 2 (preferred) or Layer 1 declaration for the
node, e.g. `func GameObject.getComponent_SystemType(_ type: SystemType) -> Component`.
It is shown to users and agents by `wasdon nodes search --lang <id>`.

## `probe(catalog, project)`

`project` is a copy of `template/` with `bindings/` (without
`wasdon.meta.json`). Overwrite its entry source(s) so that:

- the module exports an empty `_start` and functions `Probe0`, `Probe1`, …
  (about 64 calls each — huge functions slow some compilers);
- each `node in catalog.externs` is called once through Layer 1 with zero
  arguments (`0`, `0.0`) and its result discarded;
- nothing is optimized away (the calls are imports, so compilers keep them;
  if yours does not, store results into a volatile sink).

The CLI only translates the probe program; it is never executed.
