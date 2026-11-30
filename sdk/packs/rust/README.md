# Rust behaviours for Wasdon

Write VRChat world behaviours in freestanding Rust. The starter is a manually synchronized switch. Assign its exported `target` in Unity's Inspector. Interacting takes ownership, toggles the target and requests serialization. Late joiners apply the same state on deserialization.

## Install and build

Run these commands in the directory that will contain your world, using a Wasdon CLI with the bundled interface-2 Rust pack.

```sh
wasdon language setup rust
wasdon init MyWorld --lang rust
wasdon build MyWorld --json
```

Setup reuses a complete Rust 1.94.0 toolchain when available. Otherwise it installs the minimal toolchain and `wasm32v1-none` target in Wasdon’s per-user toolchain directory. When rustup 1.29.0 is unavailable, it downloads rustup 1.29.0 from the Rust distribution server and verifies the pinned host SHA-256. Rustup verifies the compiler and target component hashes. Bootstrap supports Apple Silicon and Intel macOS, ARM64 and x86-64 GNU/Linux, and ARM64 and x86-64 Windows. Cargo uses the rustc executable next to it in the selected toolchain, including when the user's default rustup toolchain differs.

Edit `MyWorld/main.rs`. A project is an ordinary Cargo package: `Cargo.toml` declares a `cdylib` whose `[lib] path` is `main.rs`, depends on the generated `wasdon` crate in `bindings/`, and is built by `cargo build --target wasm32v1-none` — with `--release` for `wasdon build --profile release` (the default; optimization level 3, LTO, aborting panics) and without it for `--profile debug`. Unity's Debug/Release setting on the program asset selects the same profile and rebuilds on save. Cargo's build cache lives in `MyWorld/.wasdon/cargo-target`. Wasdon renders bindings from the catalog and the pack's Mustache templates. The generated `MyWorld/bindings/` crate contains the raw Wasm imports in `sys.rs`, nominal Rust types and their methods in `typed.rs`, and the Udon library in `mod.rs`, `fields.rs` and `cell_elements.rs`.

### Using crates

Any `no_std` crate that compiles for `wasm32v1-none` works as a normal dependency:

```toml
[dependencies]
wasdon = { path = "bindings" }
libm = "0.2"
```

```rust
if libm::sqrtf(1764.0) as i32 == 42 { log("libm sqrtf(1764) = 42"); }
```

Every source file Cargo compiles (including registry crates) is reported as a dependency, so Unity rebuilds when any of them changes. Crates that need `std`, threads, SIMD or exceptions do not translate; `wasdon inspect` names the first unsupported construct.

## Declare fields and events

This complete behaviour exposes a synchronized counter and a custom event.

```rust
#![no_std]
use wasdon::*;

behaviour! {
    sync "manual";
    fields {
        behaviour: Behaviour [default="this"];
        gameObject: GameObject [default="this"];
        count: i32 => set_count [export=true, default=0, sync="none"];
    }
    events {
        fn _interact() {
            let go = gameObject::get();
            take_ownership(go);
            if is_owner(go) {
                count::set(count::get() + 1);
                behaviour::get().request_serialization();
                send_event(behaviour::get(), "ShowCount");
            }
        }
        fn ShowCount() { log(count::get().udon_text()); }
        fn _onDeserialization() { ShowCount(); }
    }
}
```

The field identifier supplies the getter import and Udon variable name. An optional `=> setter_name` adds the setter import and Rust `field::set(value)`. Options accept JSON-compatible Rust literals. Use `export=true` for Inspector and program-variable access, `udonName="..."` for a different VM variable name, and `default="this"` for the behaviour, game object or transform. Use the scalar Rust types, `Behaviour`, `GameObject`, `Transform`, or full catalog handle names. A field's `sync="none"` synchronizes without interpolation. Also available are `"linear"` and `"smooth"`. The outer `sync` selects the behaviour's serialization mode.

Declare standard event labels such as `_start`, `_update`, `_interact` and `_onPlayerJoined` as argument-free functions. Read event arguments through their named fields, such as `onPlayerJoinedPlayer: VRCSDKBaseVRCPlayerApi [];`. Use `wasdon nodes events --json` to find the names. Custom labels such as `ShowCount` can be called by UI or another behaviour. For the example above a UdonSharp caller can use `target.SendCustomEvent("ShowCount")` or `target.GetProgramVariable("count")`.

The macro emits field imports, typed accessors, event exports and the embedded metadata exports `__udon_meta_ptr` and `__udon_meta_len`. A project-level `wasdon.meta.json` overrides these definitions during translation.

## Call Udon from Rust

| Operation | Rust API |
|---|---|
| Strings and logging | `text("hello")` copies UTF-8 into a managed string. `concat(a, b)` joins strings. Call `.udon_text()` on i32, i64, f32 or f64. `log`, `warn`, and `error` accept Rust string slices or managed handles. |
| Unity and math | Call generated instance members such as `target::get().set_active(true)` and associated functions such as `Mathf::sqrt(9.0)`. `delta_time()` reads Unity's frame duration. |
| Ownership and events | Use `take_ownership(go)`, `is_owner(go)`, `b.request_serialization()`, `send_event(b, "Ping")` and `send_network_event(b, audience, "Ping")`. Supply a catalog network-event-target handle from a field. Its unassigned zero value means All. |
| Program variables | `get_variable(b, "target")` returns a SystemObject. `set_variable(b, "target", go)` accepts a handle. Read and write local scalar fields through their generated accessors. |
| Handles and generics | `Handle::is_valid(h)` tests validity, `h.object()` converts to SystemObject, `h.cast::<UnityEngineComponent>()` performs an unchecked cast and `type_of(h)` returns the SystemType argument used by generic methods. |
| Byte arrays | Declare `memory: SystemByteArray [udonName="__G__memory"];`. Use `copy_to_array(memory::get(), &bytes, dest, offset)` or `copy_from_array(memory::get(), source, offset, &mut bytes)`. Validate the managed array and its bounds first. |
| Ref/out arguments | `Cell::<i32>::new()` allocates a managed one-element array. Pass `cell.0` to the typed extern, use `cell.set(v)` for ref inputs and `cell.value()` to read the result. |

For example, the ABI program calls the managed two-result division operation this way.

```rust
let remainder = Cell::<i32>::new();
let quotient = SystemMath::div_rem(
    31, 4, remainder.0,
);
log(concat(quotient.udon_text(), concat(text(","), remainder.value().udon_text())));
```

The SDK 3.10.6 bindings cover 33,291 externs. Look up an import with `wasdon nodes search DivRem --lang rust` and its Rust method in `bindings/typed.rs`. The primary overload uses the snake-case member name (such as `div_rem` for i32), and other overloads append short parameter types (such as `div_rem_int64_int64_int64_ref`). Each generated member documents its managed signature and exact Udon node. Native scalar owners such as `SystemInt32` expose associated functions taking the value as their first argument. Advanced callers can use the unsafe raw functions in `wasdon::sys`.

## Runtime limits and verification

Keep managed handles in locals, parameters, returns and Udon fields. Their integer representation identifies a VM heap slot. Arithmetic, numeric null tests and storing handles in Wasm linear memory can produce invalid references. The catalog supplies no inheritance hierarchy, so the caller must know the managed type before casting. For UTF-16 Char cells use `SystemCharArray` directly, because Rust's `u16` cell represents SystemUInt16. Where the SDK lacks a managed array constructor or indexer, use a suitable existing array handle for the ref/out parameter.

The runtime is single-threaded. Split expensive work across events. The Julia example exposes `Load`, `Step`, `Run`, `Read` and `SelfTest` and uses a fixed pixel buffer with no heap allocator. The ABI example exercises recursion, both widths of integer and floating-point arithmetic, cells, strings, fields, and custom events in both directions.

Run `wasdon language conformance /path/to/rust --coverage all --json` to regenerate, compile and translate the full extern probe and execute the switch, ABI and Julia scenarios in the emulator. For Unity integration, open **Tools → Wasdon → Setup** in your Unity project.
