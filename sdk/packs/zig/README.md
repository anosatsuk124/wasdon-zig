# Zig for Wasdon

Build VRChat Udon behaviours in Zig 0.16.0. The starter is a networked switch. Assign a GameObject to its public `target` field in Unity. Interaction takes ownership, toggles the target and serializes the new state. Late joiners apply that state on deserialization.

## Installation

Run these commands in the directory that will contain your world. Use the path to this pack in the first command.

```sh
wasdon language add /path/to/zig
wasdon language setup zig
wasdon language doctor zig
wasdon init MyWorld --lang zig
wasdon build MyWorld --json
```

Use Wasdon CLI 0.3.0 or later. Setup reuses a real Zig 0.16.0 executable from the Wasdon toolchain cache, mise/asdf installations or PATH. Otherwise it downloads the pinned official archive for macOS, Linux or Windows on ARM64 or x86-64, verifies its SHA-256 and extracts it under the current user's Wasdon toolchain cache. Keep the consumer's `wasdon.lock.json` with the project. Unity lists the pack under **Tools → Wasdon → Setup**.

Edit `MyWorld/main.zig`. The project manifest is `wasdon.json`. In `bindings/`, `root.zig` exposes the library, `behaviour.zig` implements the declarations, `typed.zig` contains typed members and `sys.zig` contains raw imports. The pack includes a generated snapshot for Worlds SDK 3.10.6. Regenerate from the active CLI catalog with `wasdon language bindings zig --output MyWorld/bindings`.

## Fields and events

This complete behaviour exposes an integer to the Inspector and a custom event to other behaviours. An UdonSharp caller can call `SendCustomEvent("Increment")` and read `GetProgramVariable("count")`.

```zig
const w = @import("wasdon");
const B = w.Behaviour(.none, .{
    .count = w.Field{ .T = i32, .public = true, .writable = true,
        .initial = .{ .integer = 3 } },
}, .{ .Increment = increment });

comptime { B.install(); }

fn increment() void {
    const count = B.field("count");
    count.set(count.get() + 1);
    w.log(w.concat(w.str("count="), w.intString(count.get())));
}
```

The field key becomes the import and variable name. `.udon_name` overrides the Udon variable name. Set `.public = true` for Inspector exposure and `.writable = true` for a Zig setter. Defaults include `.this` for the behaviour, its GameObject or Transform, and tagged integer, number, boolean and text literals. Use `w.Self`, `w.GameObject` and `w.Transform` for those three object types. The library embeds the field definitions, event labels and sync settings as JSON in the WASM. A project-level `wasdon.meta.json` overrides these declarations.

Map standard events such as `._start`, `._update` or `._interact` and custom events such as `.Increment` to zero-argument void functions. For event arguments, declare the SDK field, e.g. `.onPlayerJoinedPlayer = w.Field{ .T = w.types.VRCSDKBaseVRCPlayerApi }`, and read it in `._onPlayerJoined`. Query labels and argument names with `wasdon nodes events PlayerJoined --json`.

For a synced switch, use `w.Behaviour(.manual, ...)` and declare the state as `w.Field{ .T = bool, .public = true, .writable = true, .sync = .none }`. The presence of `.sync` enables replication. Its value controls interpolation (`.none`, `.linear`, `.smooth`). The owner calls `w.requestSerialization(self)` after updating state. The complete starter includes ownership checks and the receiving handler. Behaviour sync modes are `.none`, `.manual` and `.continuous`.

## Calling Udon

| Operation | Zig API |
|---|---|
| Strings and logging | `w.str(bytes)` copies UTF-8 to a managed string. Join handles with `w.concat(a, b)`. Format numbers with `w.intString(n)`, `w.floatString(x)` or a typed numeric ToString member. `w.log(x)`, `w.warn(x)` and `w.err(x)` accept UTF-8 text or any handle. |
| Objects and math | Use `target.isValid()`, `target.asObject()`, `target.cast(T)`, `w.typeOf(target)`, `w.deltaTime()` and `w.Mathf.sqrt(value)`. Casts are unchecked. |
| Ownership and events | `w.takeOwnership(go)`, `w.isOwner(go)`, `w.requestSerialization(self)`, `w.sendCustomEvent(receiver, w.str("Increment"))`, `w.sendCustomNetworkEvent(receiver, audience, name)`. Obtain the NetworkEventTarget handle from an enum field. Its unassigned value means All. Choose other values in the Inspector. |
| Other behaviours' fields | `w.setProgramVariable(receiver, name, value.asObject())` and `w.getProgramVariable(receiver, name)`. Names are managed strings. A returned object can be cast to the known handle type. |
| Managed arrays and memory | Add `.memory = w.memoryField` to the fields. `w.memory(B)` returns the backing byte array. Use `w.copyToArray(B, srcSlice, dstArray, dstOffset)` or `w.copyFromArray(B, dstSlice, srcArray, srcOffset)`. Supply ranges inside both arrays. |
| Ref/out | Allocate `const rem = w.Cell(i32).init();`, pass `rem.array` to the typed DivRem member, then read `rem.get()`. For a ref parameter initialize element zero with `rem.set(value)`. |

The typed layer exposes members under the full owner name, e.g. `w.types.UnityEngineGameObject`. Methods use lower camel case and retain catalog overload suffixes. Scalar and static-only owners expose namespace functions. Generic methods accept a SystemType handle. `w.sys` exposes exact catalog symbols with WASM scalar signatures for ABI-level code. The ABI example demonstrates typed strings, scalar conversions, recursion, cells and custom events. The Julia project demonstrates incremental processing and byte-array output.

## Runtime limits and verification

The compiler targets freestanding wasm32 MVP with ReleaseSmall and no entry point. Managed objects are opaque i32 handles. Keep them in parameters, local values and return values, or use Udon fields to persist them across events. Taking a handle's address or storing it in a Zig global or array can spill it into linear memory. Zero is a real handle slot. Use `isValid()` to check a reference. Udon events must finish within the runtime time limit. Split long operations across events, as Julia's `Step` does.

From the pack's parent directory, run `wasdon language conformance ./zig --coverage all --json`. The suite builds the generated imports, exercises the two-player switch, checks the ABI logs and verifies the Julia checksum `0xb24c8a2f`.
