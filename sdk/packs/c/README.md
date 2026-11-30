# C language pack for Wasdon

Write VRChat Udon behaviours in plain C11. The pack compiles C to a
freestanding `wasm32` module with **Zig 0.16.0's `zig cc`** (clang + wasm-ld,
no libc), and Wasdon translates the module to Udon Assembly.

- Layer 1 (`bindings/udon_sys.h`): all 33,291 Udon externs as `wasdon.v1` imports.
- Layer 2 (`bindings/udon_types.h`, `bindings/udon_typed.h`): one nominal handle type
  per Udon type and one zero-cost `static inline` function per extern.
- Layer 3 (`bindings/udon.h`): the hand-written library: strings, logging,
  events, X-macro field/sync/metadata declarations, networking, memory and cells.

## Installation

```sh
wasdon language setup c            # installs the toolchain if missing
wasdon language doctor c           # ready and tools.zig give the status and executable
wasdon init MyWorld --lang c
wasdon build MyWorld --json
```

`setup` looks for Zig **0.16.0** in the pack's own install folder
(`~/.local/share/wasdon/toolchains/c/zig/0.16.0/`), then in mise/asdf installs
(not shims), then on `PATH`. If none is exactly 0.16.0, it downloads the official
`ziglang.org` release archive for your OS/CPU (macOS, Linux and Windows on
aarch64 or x86_64), verifies its pinned SHA-256 and unpacks it there. No sudo,
no system packages, no wasi-sdk.

The release flags in `wasdon-language.toml` include
`zig cc -target wasm32-freestanding -mcpu=mvp+bulk_memory+sign_ext+nontrapping_fptoint -Oz -std=gnu11 -nostdlib -ffreestanding -fno-builtin -Wl,--no-entry -Wl,--gc-sections`.
Debug builds use `-O1 -fno-sanitize=undefined`. The compiler links every
`*.c` file outside `bindings/`, `build/` and `.wasdon/` together. Include
`"bindings/udon.h"` from the project root.

## Project layout

```
MyWorld/
  main.c          your behaviour (any number of .c files)
  bindings/       installed by `wasdon init`; regenerate with `wasdon language bindings`
    udon_sys.h    Layer 1
    udon_types.h  Layer 2 handle types
    udon_typed.h  Layer 2 functions
    udon.h        Layer 3 library
  wasdon.json
```

No `wasdon.meta.json` is needed: `UDON_BEHAVIOUR` embeds `__udon_meta` in
the module. (A `wasdon.meta.json` in the project, if present, is passed to
the translator as well; do not use both.)

## The starter (`wasdon init --lang c`)

```c
#include "bindings/udon.h"

#define FIELDS(F)                                                                    \
  F(gameObject,           GameObject,    "gameobject",             UDON_THIS)        \
  F(behaviour,            UdonBehaviour, "VRCUdonUdonBehaviour",   UDON_THIS)        \
  F(target,               GameObject,    "gameobject",             UDON_EXPORT)      \
  F(switchOn,             bool,          "bool",                   UDON_EXPORT UDON_SYNC) \
  F(onPlayerJoinedPlayer, VRCPlayerApi,  "VRCSDKBaseVRCPlayerApi", UDON_PRIVATE)
UDON_BEHAVIOUR(UDON_SYNC_MANUAL, FIELDS)

static void apply(void) {
  GameObject t = target();
  if (udon_valid(t)) GameObject_set_active(t, switchOn());
}

UDON_EVENT(_start) { udon_log("Hello from Wasdon"); apply(); }

UDON_EVENT(_interact) {
  udon_take_ownership(gameObject());
  if (udon_is_owner(gameObject())) {
    set_switchOn(!switchOn());
    apply();
    udon_request_serialization(behaviour());
  }
}

UDON_EVENT(_onDeserialization) { apply(); }

UDON_EVENT(_onPlayerJoined) {
  VRCPlayerApi player = onPlayerJoinedPlayer();
  if (udon_valid(player)) udon_log(VRCPlayerApi_get_display_name(player));
}
```

## Declaring fields, sync and metadata (X-macros)

A behaviour lists its Udon variables once, in an X-macro, and passes it to
`UDON_BEHAVIOUR(syncMode, LIST)` **once per program**:

```c
#define FIELDS(F) \
  F(name, CType, "udon type", options) \
  ...
UDON_BEHAVIOUR(UDON_SYNC_MANUAL, FIELDS)   /* UDON_SYNC_NONE | _MANUAL | _CONTINUOUS */
```

For every entry this expands to:

- `CType name(void)`: the getter, imported as `wasdon.field` `"name"`,
- `void set_name(CType)`: the setter, imported as `wasdon.field` `"set_name"`,
- a table that keeps both imports alive even when unused (the translator
  requires every metadata field to have its import),
- the field's entry in the `__udon_meta` JSON. The JSON is assembled at compile
  time by string-literal concatenation and exported through `__udon_meta_ptr` /
  `__udon_meta_len`. Check it with `wasdon inspect program.wasm`.

| part | values |
|---|---|
| `CType` | `int32_t`, `bool`, `float`, `int64_t`, `double`, or any handle type (`GameObject`, `UdonBehaviour`, `ByteArray`, `VRCPlayerApi`, …) |
| `"udon type"` | metadata type: `"int"`, `"bool"`, `"float"`, `"string"`, `"gameobject"`, `"transform"`, `"VRCUdonUdonBehaviour"`, or any Udon type name (`"SystemByteArray"`) |
| options | adjacent fragments, combinable: `UDON_PRIVATE` (none), `UDON_EXPORT` (Inspector), `UDON_SYNC` / `UDON_SYNC_LINEAR` / `UDON_SYNC_SMOOTH`, `UDON_THIS` (self GameObject/Transform/behaviour), `UDON_DEFAULT(3)`, `UDON_DEFAULT_STRING("hi")`, `UDON_UDON_NAME("__G__memory")` |

Ready-made entry: `UDON_MEMORY_FIELD(F, memory)` declares the linear memory as a
`byte[]` (`__G__memory`) with the getter `memory()`.

Event arguments are ordinary fields with the variable name Udon uses (for
`_onPlayerJoined`: `onPlayerJoinedPlayer`; `wasdon nodes events --json` lists
all of them).

Synced variables: declare with `UDON_SYNC`, choose `UDON_SYNC_MANUAL`, change them
on the owner, call `udon_request_serialization(behaviour())`, and apply the new
state in `_onDeserialization`.

## Events (being called from Udon)

```c
UDON_EVENT(_start)   { ... }    /* standard events: _update, _interact, _onDeserialization, ... */
UDON_EVENT(Ping)     { ... }    /* custom event: SendCustomEvent("Ping") from any behaviour/UI */
UDON_EVENT_AS(Run, run_kernel) { ... }   /* Udon label differs from the C name */
```

`UDON_EVENT(x)` defines and exports `void x(void)`, so C code may call it
directly too (`Load(); Run();`). Other behaviours read and write your exported
fields with `GetProgramVariable` / `SetProgramVariable`.

## Library reference (`bindings/udon.h`)

Handles (any handle value; most also take C text, which becomes a String):

| API | meaning |
|---|---|
| `udon_obj(x)` | as `SystemObject` (for `System.Object` parameters) |
| `udon_cast(T, x)` | unchecked cast to another handle type |
| `udon_raw(x)` | the raw `int32_t` slot (for Layer 1) |
| `udon_valid(x)` | `VRCSDKBase.Utilities.IsValid` (null / destroyed check) |
| `udon_type_of(x)` | `System.Type` of an object, for generic ports |

Strings and logging:

| API | meaning |
|---|---|
| `udon_str("lit")` | String from a literal (length constant) |
| `udon_string(ptr, n)`, `udon_cstr(s)` | String from bytes / NUL-terminated text in memory |
| `udon_concat(a, b)`, `udon_concat3`, `udon_concat4` | `String.Concat`; arguments are Strings or C text |
| `udon_itos`, `udon_ltos`, `udon_ftos`, `udon_dtos`, `udon_btos`, `udon_to_string(v)` | Udon `ToString` of a number / bool |
| `udon_string_length(s)`, `udon_string_equals(a, b)`, `udon_string_utf8(s)` | length, `==`, UTF-8 `byte[]` |
| `udon_log(x)`, `udon_warn(x)`, `udon_error(x)` | `Debug.Log*` of C text, a String or any handle |

Networking and behaviour calls (`b` is any behaviour handle; names are C text or Strings):

| API | meaning |
|---|---|
| `udon_local_player()`, `udon_is_master()` | `Networking.LocalPlayer`, `IsMaster` |
| `udon_take_ownership(go)`, `udon_is_owner(go)` | `SetOwner(LocalPlayer, go)`, `IsOwner(go)` |
| `udon_request_serialization(b)` | manual sync |
| `udon_send_custom_event(b, "Name")` | call an event on a behaviour (also your own) |
| `udon_send_custom_event_delayed_seconds(b, "Name", s, timing)` | delayed event |
| `udon_send_custom_network_event(b, target, "Name")` | network event (`target`: a `NetworkEventTarget` handle) |
| `udon_set_program_variable(b, "name", value)`, `udon_get_program_variable(b, "name")` | other behaviours' variables |

Memory, cells, math:

| API | meaning |
|---|---|
| `udon_copy_to_array(memory(), ptr, n, dst, off)` | linear memory → `byte[]` (one `Buffer.BlockCopy`) |
| `udon_copy_from_array(memory(), src, off, ptr, n)` | `byte[]` → linear memory |
| `udon_byte_array_length(a)` | `byte[].Length` |
| `udon_cell_new(Int32Array)`, `udon_cell_get(Int32Array, c)`, `udon_cell_set(...)` | one-element array for `ref`/`out` ports, any `<T>Array` |
| `udon_delta_time()`, `udon_time()`, `udon_sqrtf`, `udon_round_to_int`, `udon_sqrt` | `Time` / `Mathf` / `Math` |

### Example: cells, numbers and custom events

```c
#include "bindings/udon.h"

#define FIELDS(F) \
  F(count,     int32_t,       "int",                  UDON_EXPORT UDON_DEFAULT(3)) \
  F(behaviour, UdonBehaviour, "VRCUdonUdonBehaviour", UDON_THIS)
UDON_BEHAVIOUR(UDON_SYNC_NONE, FIELDS)

UDON_EVENT(_start) {
  Int32Array rem = udon_cell_new(Int32Array);
  int32_t q = SystemMath_div_rem(31, 4, rem);
  udon_log(udon_concat4("divrem=", udon_itos(q), ",", udon_itos(udon_cell_get(Int32Array, rem))));
  udon_log(udon_concat("count=", udon_itos(count())));
  udon_send_custom_event(behaviour(), "Ping");
}

UDON_EVENT(Ping) { set_count(count() + 1); udon_log("ping"); }
```

## The typed layer (Layer 2)

Every Udon handle type is `typedef struct { int32_t h; } Name;` with the
catalog's short name (`GameObject`, `Transform`, `String`, `Int32Array`,
`VRCPlayerApi`, `IUdonEventReceiver`, …; ambiguous names keep their namespace,
for example `SystemObject` and `UnityEngineObject`). Every extern is a
`static inline` function `<Type>_<member>`; instance members take the receiver
first:

```c
GameObject_set_active(go, true);
Vector3 p = Transform_get_position(GameObject_get_transform(go));
float dt = Time_get_delta_time();
```

The primary overload keeps the catalog's plain snake-case name
(`Int32_to_string`). Other overloads carry a suffix such as
`String_concat_string_string`. Find a declaration with
`wasdon nodes search <text> --lang c`. Scalars are native (`int32_t`, `bool`,
`float`, `int64_t`, `double`, `uint32_t`, …); generic placeholders (`T`) are
`SystemObject`; `ref`/`out` ports take the `<T>Array` handle (a cell).

Layer 1 (`udon_sys.h`) declares the raw import of every extern under the
catalog's `symbol`, for example
`UnityEngineGameObject_SetActive__SystemBoolean__SystemVoid(int32_t, int32_t)`.

## Rules and limitations

- **Never store a handle in linear memory**: no globals, `static` locals,
  arrays or structs whose address is taken with handle members. Keep handles in
  locals/parameters/return values, or in fields (`UDON_BEHAVIOUR`).
- No libc: there is no `printf`, `malloc` or `strlen`. Format numbers with
  `udon_itos` and friends. `memcpy`/`memset` become bulk-memory instructions.
- `UDON_BEHAVIOUR` must appear exactly once per program and list at least one field.
- Field option arguments must be string-literal fragments (the macros above).
  `UDON_DEFAULT` accepts numbers; handle types can only default to `UDON_THIS` or nothing.
- Udon cannot create enum constants from numbers, and no extern returns a
  `NetworkEventTarget`. Pass one into the behaviour via an exported field set in
  the Inspector, or use `udon_send_custom_event` locally.
- `udon_log("text")` with a non-literal `char *` measures the text with a loop
  at run time; literals are measured at compile time.
- The `bindings/` headers are large (Layer 2 is ~8 MB) but compile in about a second.
- An event must finish within Udon's 10-second limit; split long work over
  `_update` or repeated custom events.

## Pack development

```sh
wasdon language conformance ./c --coverage all --json   # bindings, template, switch, abi, julia, coverage
wasdon language bindings ./c --output /tmp/c-bindings   # inspect generated headers
```

| path | purpose |
|---|---|
| `wasdon-language.toml` | native names and type conversions, verified Zig downloads and build arguments |
| `templates/bindings/`, `templates/partials/` | Layers 1 and 2 and the declaration shown by node search |
| `templates/probe/` | coverage program |
| `library/udon.h` | Layer 3 |
| `template/`, `conformance/` | starter, ABI program, Julia benchmark |
