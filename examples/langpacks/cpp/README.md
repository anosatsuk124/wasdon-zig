# C++ for Wasdon

Build VRChat Udon behaviours in freestanding C++20. A new project starts with a networked switch that transfers ownership on interaction, synchronizes its boolean state and updates a target GameObject on each client.

## Install and build

From the consumer directory, register the pack and create a project. Use Wasdon 0.3.0 or later.

```sh
wasdon language add /path/to/cpp
wasdon language setup cpp
wasdon init MyWorld --lang cpp
wasdon build MyWorld --json
```

Setup reuses Zig 0.16.0 or installs its official SHA-256-verified archive in the per-user Wasdon toolchain cache. The pack includes pins for arm64 and x86-64 on macOS, Linux and Windows. The driver is `zig c++`, with bundled Clang and wasm-ld. Builds target wasm32 MVP with bulk memory and size optimization. Commit the consumer’s `wasdon.lock.json`. In Unity, open **Tools → Wasdon → Setup** and assign the starter’s exported `target` in the Inspector.

Edit `MyWorld/main.cpp`, and include project-local headers from it. The build compiles this single translation unit. `wasdon.json` selects the language. The generated `bindings/wasdon_sys.hpp` declares every raw extern, `wasdon_types.hpp` wraps them as typed members, and `wasdon.hpp` adds the hand-written library. All three are headers. The pack is declarative (interface version 2): `wasdon-language.toml`, `templates/`, `library/` and `template/`. Regenerate bindings for a directory with `wasdon language bindings /path/to/cpp --output <dir>`.

## Declare a behaviour

This example exposes a synchronized counter. A UI button or another behaviour can send the custom event `Increment` and read `count` with `GetProgramVariable`.

```cpp
#include "wasdon.hpp"
using namespace wasdon;

#define FIELDS(X) \
    X(RO, GameObject, go, gameobject, WD_DEFAULT("this")) \
    X(RO, IUdonEventReceiver, self, VRCUdonUdonBehaviour, WD_DEFAULT("this")) \
    X(RW, int, count, int, WD_DEFAULT(0) WD_EXPORT WD_SYNC(none))
#define EVENTS(X) X(start, _start) X(increment, Increment) X(received, _onDeserialization)
WD_BEHAVIOUR(manual, FIELDS, EVENTS)

void start() { log("Counter ready"); }
void increment() {
    takeOwnership(field::go());
    if (isOwner(field::go())) {
        field::set_count(field::count() + 1);
        requestSerialization(field::self());
    }
}
void received() { log(concat(str("count="), toString(field::count()))); }
```

Each field lists its access mode, C++ type, getter name, Udon type and options. `RW` adds a setter. `WD_EXPORT` exposes the variable. `WD_NAME(name)` overrides its Udon name. Use `""` for empty options. `WD_DEFAULT` accepts a JSON literal. `WD_SYNC(none)` enables syncing without interpolation, and `linear` or `smooth` select interpolation. The behaviour mode is `manual`, `continuous` or `none`. Store persistent handles in these fields. A transform for the behaviour itself uses `X(RO, Transform, transform, transform, WD_DEFAULT("this"))`.

Each event maps a C++ function to its Udon label, e.g. `X(tick, _update)`, `X(interact, _interact)` or `X(ping, Ping)`. Define its body as a parameterless void function. Event arguments arrive in named fields. The starter reads `field::onPlayerJoinedPlayer()` in `_onPlayerJoined`. Use `wasdon nodes events PlayerJoined --json` to look up event arguments. The macros emit field imports, accessors, event exports and embedded metadata at compile time. A separate project `wasdon.meta.json` overrides that embedded description.

## Library and catalog calls

| Task | C++ API |
|---|---|
| Strings and logging | `str("hello")` or `str(ptr, byteLength)` copies UTF-8. Use `concat(a,b)` and `toString(n)` for int, long long, float and double. `log`, `warn` and `error` accept literals and managed objects. |
| Handles | Native scalar parameters use C++ arithmetic types. Each managed type wraps one wasm32 integer, converts to `SystemObject`, and provides `.raw`, `.isValid()` and unchecked `.cast<T>()`. `typeOf(obj)` yields a managed type handle for generic calls. |
| Typed methods | `go.setActive(true)`, `Mathf::sqrt(x)`, `deltaTime()`, `Int32::toString(42)`. Overloads share camelCase names when their C++ parameter types differ (e.g. `SystemMath::divRem(31, 4, remainder)`); ambiguous overloads keep their catalog disambiguated suffix. Owners lacking a catalog type use their full name, e.g. `SystemMath`. |
| Local and network calls | `sendCustomEvent(self,str("Ping"))`, `sendCustomNetworkEvent(self,group,str("Ping"))`, `setProgramVariable(self,name,obj)`, `getProgramVariable(self,name)`. Use `takeOwnership(go)`, `isOwner(go)` and `requestSerialization(self)` for manual sync. |
| Ref/out parameters | `auto r = Cell<int>::make();` allocates a managed one-element array. `r.set(value)` initializes a ref argument. Pass `r` to the typed method and read `r.value()` afterward. |
| Copy memory | Declare `X(RO, ByteArray, memory, SystemByteArray, WD_NAME(__G__memory))`. Use `copyToArray(field::memory(), ptr, length, dst, offset)` or `copyFromArray(field::memory(), ptr, length, src, offset)`. Offset defaults to zero. Check validity and bounds. |

For a network event to all players, declare `X(RO, NetworkEventTarget, all, VRCUdonCommonInterfacesNetworkEventTarget, "")` and pass `field::all()` as the group. Other enum values can come from an Inspector-assigned field. Udon rejects numeric defaults on enum fields.

`conformance/abi/main.cpp` exercises recursion, typed math, cells, strings, fields and custom event dispatch. `conformance/julia/main.cpp` illustrates persistent numeric state, fixed-point math, a managed output array and bulk copying. Verify all six cases with `wasdon language conformance /path/to/cpp --coverage all --json`.

## Limits

Use locals, parameters, return values and Udon fields for handles. Taking the address of a handle, storing one in a C++ array or keeping one in a C++ global can spill it into linear memory. Zero is a real heap slot. Test validity with `.isValid()`. Catalog types carry no inheritance information, so the caller must check that a cast makes sense. Generic placeholders map to `SystemObject`. Automatic cell allocation needs a catalog-managed array type with constructor and element accessors. When the SDK lacks that array type, the typed cell can wrap an existing compatible managed array handle.

The build provides no C++ runtime, exceptions, RTTI, heap allocator or allocating standard library. Use fixed-size scalar buffers for data in linear memory. Split long-running event work across frames, as in Julia's `Load`, `Step` and `Read` events.
