# The binding layers

The CLI joins each node's ABI ports to your manifest before rendering. `wasdon nodes names SetActive --style snake --markdown` shows the catalog naming table. `wasdon language context . --output ../context.json` gives the final spellings, calls and conversions for this pack. For example, follow `UnityEngineGameObject.__SetActive__SystemBoolean__SystemVoid` from the raw `externs` array to the `UnityEngineGameObject` owner and its typed member.

## Layer 1 — raw imports

Render `templates/bindings/` over `externs`. Each row declares an import from `wasdon.v1` named exactly `{{name}}`, locally named `{{symbol}}`. Emit `params` in order using `raw_type`, including the receiver and generic arguments. A present `result` holds the raw return type. Use the inverted result section to emit `void` in C.

```mustache
{{#externs}}
__attribute__((import_module("wasdon.v1"), import_name("{{name}}")))
{{#result}}{{raw_type}}{{/result}}{{^result}}void{{/result}} {{symbol}}({{#params}}{{raw_type}} {{name}}{{^last}}, {{/last}}{{/params}}{{^params}}void{{/params}});
{{/externs}}
```

In this example `SetActive` has two `int32_t` arguments (object handle and Boolean). Raw floats and wide integers use their actual WASM types. Add the special `udon.static` string-copy declaration once, taking a pointer and UTF-8 byte length and returning an `i32` handle. [Complete raw header template](../assets/reference/c-pack/templates/bindings/udon_sys.h.mustache)

## Layer 2 — handles and typed wrappers

1. Iterate `handles` to declare a distinct native type `{{type}}` around an `i32` for every handle. `[types].handle` controls use-site qualification. Provide conversions between compatible handles, including conversion to `SystemObject`. Keep the value in a WASM local, parameter, return value or Udon field.
2. Iterate `owners` then `members`. Use `function` for free functions, or `owner_type` and `name` for methods. Free functions list `params` (receiver first). Native instance methods bind `receiver.name` to the implicit receiver and declare the remaining `arguments`. Scalar owners also have instance members (e.g. Int32.ToString). Use free/static functions where the language cannot add methods to scalars.
3. The CLI chooses each typed parameter and result, including scalar `bool`, managed array handles for `ref`/`out` cells, `SystemType` for generic arguments and `SystemObject` for unknown handle placeholders. `{{call}}` has all arguments converted. `{{value}}` wraps its result, or is just the call for void. Emit each once inside the body.
4. Put the native signature in `templates/partials/signature.mustache`. Set `describe = "{{> signature}}"` inside `[bindings]` and include that partial in the definition. For an array owner's optional `array`, `ctor`, `get` and `set` give the native member names for operations on its `element`.

```mustache
{{#owners}}
{{#members}}
static inline {{> signature}} { {{#result}}return {{/result}}{{value}}; }
{{/members}}
{{/owners}}
```

For the C manifest, this produces `GameObject_set_active(GameObject self, bool value)` with a raw call that unwraps the receiver's `.h` and converts the Boolean. After rendering, inspect a sampled declaration with `wasdon nodes search SetActive --lang <registered-id>`. The `bindings` conformance case checks every extern's description. Compile a program that imports the bindings to check the native source. [Types template](../assets/reference/c-pack/templates/bindings/udon_types.h.mustache) · [Signature partial](../assets/reference/c-pack/templates/partials/signature.mustache)

## Layer 3 — library

`library/` is copied over the rendered bindings, preserving relative paths. Choose public filenames distinct from generated files. Implement the API in the pack's language and use it in the three projects. The [C library](../assets/reference/c-pack/library/udon.h) shows how a pack can expose the following operations.

| Capability | Implement against the typed API |
|---|---|
| Strings and logs | UTF-8 bytes → String handle via `udon.static` Copy, concatenate, scalar `ToString`, log/warn/error via Debug |
| Fields and events | Imports from `wasdon.field` for getters and setters, matching metadata, nullary void exports for standard and custom events, event-argument fields |
| Behavior and networking | Self behaviour/game object/transform via `"default": "this"`, take/test ownership, request serialization, send local and network events, get/set program variables |
| Memory | Access `__G__memory` as `SystemByteArray`, then `SystemBuffer.BlockCopy` for copies between WASM memory and Udon arrays |
| Cells and generic types | Construct a managed array of length one, set/get element zero, pass it as the cell. `Object.GetType` supplies a SystemType handle. |
| Math and time | Expose typed calls needed by the starter and ABI test (e.g. Mathf, Time) |

Use native macros/compile-time facilities when they can emit both field declarations and metadata from one definition. Alternatively keep `wasdon.meta.json` beside project sources, or render its `fields.@entries` into native source during the build. For transformations requiring code, invoke a pack-language helper. A metadata sidecar overrides embedded `__udon_meta`. Keep handles out of WASM linear memory. [Fields, metadata and event ABI](abi.md)

## Coverage probe

`templates/probe/` renders into a staged starter with the complete bindings and its top-level `wasdon.meta.json` removed. `[probe].remove` applies to files in the *whole staged project*, including `bindings/`. Use exact starter paths when bindings share the source extension. Retain the project/package manifest and module structure needed to import Layer 1.

Write a replacement entry file with an empty exported `_start`. In `{{#probe_chunks}}` export a nullary void `Probe{{index}}` function. Inside `{{#externs}}` call `{{symbol}}({{zero_args}})` in the raw namespace and discard non-void results as the language requires. `zero_args` contains one `0` or `0.0` per raw parameter. Only the probe uses dummy handles. The CLI builds and translates each shard and compares emitted EXTERN names. It never executes these functions. [Complete C probe](../assets/reference/c-pack/templates/probe/main.c.mustache)

```sh
wasdon language conformance . --case coverage --coverage 128
wasdon language conformance . --case coverage --coverage all
```
