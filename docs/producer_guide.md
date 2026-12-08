# Producer guide: writing WASM that wasdon-zig can translate

Audience: anyone writing the WASM module the translator consumes. The
`spec_*.md` files describe what the translator does; this guide describes
what your program must look like, and what makes it fast on the Udon VM.

Working examples that follow every rule below live under `examples/`.

---

## 1. Target features

The translator accepts WebAssembly Core 1 (MVP) plus:

| Proposal | Why you want it |
|---|---|
| **bulk memory** (`memory.copy`, `memory.fill`) | `memcpy`/`memset` become **one extern** instead of a byte loop costing several externs per byte. The single biggest producer-side win. |
| sign-extension operators | two instructions each |
| non-trapping float-to-int | supported |
| mutable-global import/export | supported |
| multi-value | Functions, blocks, loops and ifs can take and return tuples of numeric, vector and reference values. A loop backedge supplies the loop parameters. |
| tail calls | `return_call` and `return_call_indirect` reuse the caller's continuation, including across mutual recursion. |
| fixed-width SIMD (`simd128`) | All 236 operations on 128-bit vectors, including unaligned lane memory accesses |
| exception handling | legacy `try` / `catch` / `delegate` and modern `try_table`, including saved exception references |
| memory64 and table64 | `i64` memory addresses and table indices |

Passive data segments support `memory.init` and `data.drop`. Reference types
support `funcref`, `externref`, typed `select`, multiple tables and all table
operations. Both `call_indirect` and `return_call_indirect` name their table and expected signature.
Use a passive element segment to initialize entries on demand and
`elem.drop` when the segment is no longer needed. After a drop, only a
zero-length read from source offset zero is valid. [Reference types and tables](spec_reference_types.md)

Enable fixed-width SIMD with `-msimd128` in Clang or
`-C target-feature=+simd128` in Rust. A vector can cross Wasm function
boundaries, including indirect calls. At an Udon extern boundary, pass
two `i64` words or an address into linear memory. Udon executes the lane
operations through scalar externs, so profile the translated event when
choosing between vector and scalar kernels. [SIMD representation and costs](spec_simd.md)

To run workers, import `wasi.thread-spawn(i32) -> i32` and export
`wasi_thread_start(i32 tid, i32 arg)` with no result. Pass a pointer to
the worker's startup record in shared memory. Give each worker its own
linear-memory stack and TLS region. Check for a negative spawn result
before joining. The default pool accommodates main and seven workers.
Use naturally aligned futex words in shared memory, publish the completion
flag, and notify waiters on that word. Loop on the flag when joining.
The workers run during the current Udon event and share its time budget.
[Thread options and scheduling](spec_multithreading.md)

Shared memory or atomic instructions alone use the single-thread lowering.
Explicitly select `"threads": "cooperative"` under `options` to use the
scheduler in a module without a spawn import. [Linear memory §12](spec_linear_memory.md#12-shared-memory-and-atomics)

Exception tags may be defined, imported or exported. Both handler formats can
catch a throw from a direct or indirect callee. An exception escaping an event
faults the behaviour. [Exception handling](spec_exceptions.md)

Relaxed SIMD remains outside the supported feature set.
`wasdon_zig inspect` lists what a given module uses.

| Toolchain | Setup |
|---|---|
| Zig | The examples use `wasm32-freestanding`, CPU model `mvp` plus `bulk_memory_opt`, `sign_ext`, `nontrapping_fptoint` and `mutable_globals`. Producers can also enable `multivalue` and `tail_call`. |
| Rust | `wasm32v1-none` (MVP only) works as is; the examples in this repository use it. Add `-C target-feature=+bulk-memory` to get `memory.copy` / `memory.fill` in your own code (the precompiled standard library keeps its software `memcpy` unless rebuilt with `-Zbuild-std`). |
| C / other | Equivalent `-m` flags; check the output with the translator, which names the first unsupported construct. |

---

## 2. Project layout (Rust)

```toml
# Cargo.toml (workspace root)
[profile.release]
opt-level = "z"
lto = true
codegen-units = 1
panic = "abort"
strip = "symbols"
```

```toml
# .cargo/config.toml
[build]
target = "wasm32v1-none"
```

```toml
# examples/<name>-rs/Cargo.toml
[lib]
crate-type = ["cdylib"]
```

- `opt-level = "z"` + `lto` + `codegen-units = 1` make the
  `__udon_meta_ptr` / `_len` functions fold to constants (§6).
- `panic = "abort"`: there is no unwinder.
- Cargo turns hyphens into underscores: `udon-orbit-rs` builds
  `target/wasm32v1-none/release/udon_orbit_rs.wasm`.

---

## 3. `no_std` skeleton (Rust)

```rust
#![no_std]

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    core::arch::wasm32::unreachable()
}
```

Prefer `unreachable()` to `loop {}`: `unreachable` becomes a logged trap
that ends the event, while an infinite loop runs until Udon's 10-second
watchdog halts the behaviour.

`alloc` works with any `#[global_allocator]`; see
`examples/wasm-bench-alloc-rs` for a bump allocator over a static arena.

---

## 4. Calling Udon (host imports)

An import whose **name** is an Udon extern signature from
`Library/Wasdon/udon_nodes.txt` is called as that extern. Full rules:
`docs/spec_host_import_conversion.md`.

```zig
extern "env" fn @"UnityEngineDebug.__Log__SystemString__SystemVoid"(ptr: [*]const u8, len: usize) void;
extern "env" fn @"UnityEngineTransform.__set_position__UnityEngineVector3__SystemVoid"(self: i32, pos: i32) void;
```

```rust
#[link(wasm_import_module = "env")]
unsafe extern "C" {
    #[link_name = "UnityEngineDebug.__Log__SystemString__SystemVoid"]
    fn debug_log(ptr: *const u8, len: usize);
}
```

- Instance methods take the receiver as an extra first parameter.
- `SystemString` parameters are a `(pointer, length)` pair of UTF-8 bytes.
- `SystemBoolean` is an `i32` 0/1; `SystemSingle` an `f32`; and so on.
- Object arguments and results can use `externref` or an opaque `i32` handle.
  Use an `externref` table to retain host objects and `ref.is_null` to test for null.

### Handles

A handle is not a number. **Never compute with it, compare it, or store it
in memory** (a struct field, an array, a `static`). Keep it in a local, pass
it on, or put it in an Udon variable (§5). Rust and Zig keep such values in
WASM locals as long as their address is not taken.

### Cost

Each extern call costs the same on the Udon VM regardless of what it does,
so prefer coarse calls:

- one `Buffer.BlockCopy` + `Texture2D.LoadRawTextureData` instead of
  per-pixel `SetPixel`;
- `Transform.SetPositionAndRotation` instead of two property sets;
- computing in WASM and handing over the result once.

---

## 5. Sharing state with Udon (`__udon_meta.fields`)

Three kinds of field, by where the value lives
(`docs/spec_udonmeta_conversion.md`):

| `source.kind` | Value lives in | Use it for |
|---|---|---|
| `import` | the Udon heap; WASM reads/writes through a getter/setter import pair | anything Udon-typed: object references, synced values, values other behaviours read, event parameters |
| `symbol` | linear memory, at an exported address | Inspector-tunable inputs for ordinary `static`/`var` variables (copied in once at startup) |
| `global` | a WASM global | hand-written WAT |

```zig
export var radius: f32 = 1.5;                       // kind: symbol
extern "env" fn @"udon.self"() i32;                  // kind: import, type transform, default "this"
extern "env" fn @"udon.score"() i32;                 // kind: import, getter
extern "env" fn @"udon.set_score"(v: i32) void;      //               setter
```

`examples/udon-orbit` uses all of them.

---

## 6. `__udon_meta` discovery

The translator finds the JSON through two exports: `__udon_meta_ptr`
(address) and `__udon_meta_len` (byte length). Each must be an exported
constant global, or an exported nullary function whose body is exactly one
integer constant or one `global.get` of such a global. Use `i32.const`
for memory32. Memory64 accepts `i64.const` pointers and either width
for a byte length. The JSON must fit in one active data segment.

```zig
const udon_meta_json = \\{ "version": 1, ... };
export fn __udon_meta_ptr() [*]const u8 { return udon_meta_json.ptr; }
export fn __udon_meta_len() u32 { return @intCast(udon_meta_json.len); }
```

```rust
const UDON_META_JSON: &[u8] = br#"{ "version": 1, ... }"#;
#[unsafe(no_mangle)] pub extern "C" fn __udon_meta_ptr() -> *const u8 { UDON_META_JSON.as_ptr() }
#[unsafe(no_mangle)] pub extern "C" fn __udon_meta_len() -> u32 { UDON_META_JSON.len() as u32 }
```

| Error | Cause |
|---|---|
| `NonConstMetaLocator` | The locator function did not fold to a constant. Build optimized (§2). |
| `MetaSpansMultipleSegments` | The JSON crosses a data-segment boundary. Keep it one literal. |
| `MetaRangeOutOfData` | The address is covered by no data segment. |
| Defaults used silently | One of the two exports is missing. |

Metadata is optional. Without it, every exported function with no
parameters and no results becomes an event named after its export
(`export fn _start()`, `export fn _update()`).

---

## 7. Events and time

- Udon gives each event **10 seconds**; exceeding it halts the behaviour
  permanently. Split long work across `_update` calls and keep the state in
  ordinary variables (`examples/pi`, `examples/mandelbrot`).
- Initialization (memory, data segments, the WASM start function) runs
  before the first event delivered, whichever that is, and only once.
- An event function takes no parameters.

---

## 8. Recursion

Every function has one static frame. Functions on a call-graph cycle save
and restore live values around an ordinary recursive call automatically
(`docs/spec_call_return_conversion.md` §6). Only what is still needed after
the call is saved, at two externs per value plus two per call.

A small function that only calls *itself* does better: its first 64 levels
are separate copies with slots of their own and save nothing, so a call
costs no extern at all. The recursive Fibonacci, Takeuchi and Ackermann
functions of `examples/bench` run 3 to 11 times fewer externs than the same
code in UdonSharp that way. The copies are code and heap slots — set
`"options": { "recursionUnroll": 16 }` (or `0`) if that matters more, and
raise it for a function known to recurse deeper.

To recurse in constant stack space, emit `return_call` or
`return_call_indirect` in tail position. The callee must return the same
result types as its caller. Direct self calls, mutual tail recursion and
tail calls through a function pointer can all exceed `callStackSize` in
iteration count. The limit applies to simultaneously saved frames from
ordinary calls.

A program whose only "cycles" come from function pointers that never
actually recurse can set `"options": { "recursion": "disabled" }`.

---

## 9. Memory

- Linear memory is one .NET `byte[]`; loads are 1–2 externs, stores 2, at
  any alignment (`docs/spec_linear_memory.md`).
- Memory64 uses `i64` addresses, page counts and growth deltas. A single
  Udon array holds at most 32767 pages (2 GiB minus 64 KiB). Growth
  beyond this limit returns `-1i64`; out-of-range accesses trap.
- For memory64, give active data segments `i64` offsets. For table64,
  use `i64` offsets for active element segments and `i64` indices for
  table operations, indirect calls and indirect tail calls. The memory and table widths are independent.
- The initial size is the module's declared minimum. Zig reserves 1 MiB of
  stack by default (17 pages); lower it if you instantiate many behaviours.
- `memory.grow` reallocates and copies; grow rarely and in large steps.
- Values that live in WASM locals cost nothing to read. Values in memory
  cost an extern per access — keep hot state in locals where the compiler
  allows it.

---

## 9a. What is cheap and what is not

On the Udon VM time is the number of externs executed. What that means for
source code, from the examples' optimization log (`docs/benchmarks.md`):

- **Use 32-bit fields and variables.** A word is read with one extern, a
  byte with two; `u8`/`i8` arithmetic needs masking and sign extension that
  `i32` does not. Keep bytes for bulk data (pixels, a board), not for
  counters and coordinates.
- **Do not iterate arrays by value.** Zig's `for (a.xs, a.ys) |x, y|`
  copies both arrays to the stack first; index them, or iterate pointers.
- **Keep hot values in locals.** A local is free; a field in memory costs
  an extern per access, and after every store the compiler must reload
  anything a pointer might alias — including a slice's own pointer. Copy
  such things into locals before a loop and write them back after it.
- **Tables beat tests.** A lookup indexed by a byte is two or three
  externs; each `if` in front of it is at least one more.
- **Draw only what changed**, and let the GPU scale: a 10 × 12 texture with
  point filtering is a crisp board.
- **Strings Udon will consume are best built by Udon.** One
  `String.Concat` extern concatenates any two strings; doing it in linear
  memory costs an allocator and a copy. `examples/udon/udon.zig` has
  `udon.str` for this. Handles to strings live in locals like any handle.
- **Speed over size for hot code.** `-O ReleaseFast` / `opt-level = 3`
  unrolls and inlines, which removes loop-control externs; the code grows.
  The benchmark is built that way, the other examples for size.
- **A `switch` / `match` is cheap at any size.** With five or more cases
  it compiles to `br_table`, which is a bounds test and an indexed jump —
  two or three externs whichever case is taken
  (`docs/spec_call_return_conversion.md` §5). A chain of `if`/`else if`
  costs one extern per test passed.
- **Interpreters work, at interpreter cost.** `examples/rhai-bench` and
  `examples/mruby-bench` run whole scripting engines; they spend about 1 100
  and 240 times the externs of the same workloads compiled ahead of time.
  Step such a thing over many frames.
- **Recursion is affordable, loops are cheaper** (§8).

## 9b. WASI programs

A module built for `wasm32-wasi` / `wasm32-wasip1` translates as it is:
`println!`, `printf`, `String`, clocks and `exit` work, files and sockets
answer "not available" (`docs/spec_wasi_preview_1.md`).

```sh
cargo build --release --target wasm32-wasip1
wasdon_zig translate target/wasm32-wasip1/release/app.wasm -o app.uasm --stats
wasdon_zig run app.uasm --events _start
```

- `main` runs inside the Start event and so under Udon's ten-second limit.
- Each line written to stdout is one `Debug.Log`; stderr lines are
  warnings. End the last line with a newline.
- A portable runtime costs externs — formatting an integer for `println!`
  is thousands — so use this for code that has to stay portable, and the
  direct style of §4 for code that only targets Udon.
- Options without touching the program: `--meta app.udon_meta.json`.
- **C:** `zig cc -target wasm32-wasi` is a complete toolchain (compiler and
  wasi-libc). For exception-based `setjmp` / `longjmp`, compile with
  `-mexception-handling -mllvm -wasm-enable-sjlj` and link the matching
  wasi-libc runtime helpers. Zig 0.16.0's Clang emits legacy handlers by
  default for this configuration. Adding `-mllvm -wasm-use-legacy-eh=false`
  selects `try_table`. Both encodings preserve the value returned by `longjmp`.

## 9c. Modules you cannot rebuild

A WebAssembly module made for another host imports that host's functions.
A sidecar file can stand in for the host without touching the module
(`docs/spec_host_import_conversion.md` §8):

```json
{
  "version": 1,
  "fields": {
    "commandLine": { "source": { "kind": "symbol", "name": "boot_command_line" }, "type": "string", "default": "console=hvc" }
  },
  "imports": {
    "env.console_put": { "as": "write" },
    "env.now":         { "as": "clock" },
    "env.sys_*":       { "returns": -38 },
    "env.*":           { "as": "halt" }
  }
}
```

```sh
wasdon_zig inspect   module.wasm --meta module.udon_meta.json   # what is still unbound
wasdon_zig translate module.wasm --meta module.udon_meta.json -o module.uasm
```

`examples/linux` does this with a Linux kernel.

---

## 10. Build, translate, check, run

```sh
zig build                      # the translator: zig-out/bin/wasdon_zig
zig build examples             # example modules: zig-out/wasm/*.wasm

wasdon_zig inspect app.wasm --imports --json    # full import list / machine-readable report
wasdon_zig translate app.wasm -o app.uasm --stats
wasdon_zig translate app.wasm --stub-unknown-imports --stats -o /dev/null  # preview size before binding host imports
wasdon_zig check app.uasm      # Udon Assembly rules + node list + heap size
wasdon_zig run app.uasm --events "_start,_update*60,_interact" --set mode=1 --set-bytes data=payload.bin --profile
```

`run` executes the program in the bundled Udon VM emulator
(`docs/udon_vm.md`) and reports instructions and externs executed per
event; `--profile` lists the externs by execution count, which is where to
look when optimizing.

In Unity, use a **Wasdon Assembly Program Asset** (`unity/Wasdon/`), which
sizes the Udon heap from the program (`docs/spec_heap_size.md`). The stock
Udon Assembly Program Asset only holds programs of up to 512 heap slots.

---

## Checklist

- [ ] Enable bulk memory for efficient copies and check the module's target features with `wasdon inspect`.
- [ ] Every extern import name appears verbatim in `Library/Wasdon/udon_nodes.txt`
      (`translate --strict` checks).
- [ ] Handles never stored in memory or used as numbers.
- [ ] `__udon_meta_ptr` / `_len` fold to constants (or no metadata at all).
- [ ] No event runs longer than its share of a frame, let alone 10 s.
- [ ] `wasdon_zig check` reports 0 errors; `wasdon_zig run` behaves.
