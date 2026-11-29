# Language notes

Starting points for common languages. Toolchains change: confirm flags and
download URLs against the language's current documentation, pin a version,
and record its SHA-256 in `lang/toolchain.py`.

General rule: pick the **freestanding / minimal-runtime** flavour (no GC
runtime, no scheduler, no exceptions), target `wasm32`, disable SIMD,
multi-value, reference types, tail calls and exceptions, enable bulk memory
if possible, build without an entry point and export only events.

## Import and export syntax

| language | import from `wasdon.v1` | export an event |
|---|---|---|
| C / C++ (clang, `zig cc`) | `__attribute__((import_module("wasdon.v1"), import_name("Owner.__m__…"))) extern int32_t sym(int32_t);` | `__attribute__((export_name("_start"))) void start(void) {…}` |
| Rust | `#[link(wasm_import_module = "wasdon.v1")] unsafe extern "C" { #[link_name = "Owner.__m__…"] fn sym(p0: i32) -> i32; }` | `#[unsafe(no_mangle)] pub extern "C" fn _start() {…}` |
| Zig | `const sym = @extern(*const fn (i32) callconv(.c) i32, .{ .library_name = "wasdon.v1", .name = "Owner.__m__…" });` | `export fn _start() void {…}` |
| Swift (Embedded) | `@_extern(c) @_extern(wasm, module: "wasdon.v1", name: "Owner.__m__…") func sym(_ p0: Int32) -> Int32` (needs `-enable-experimental-feature Extern`; without `@_extern(c)` Swift's calling convention adds hidden parameters) | `@_expose(wasm, "_start") @_cdecl("_start") public func start() {…}` |
| Go (TinyGo) | `//go:wasmimport wasdon.v1 Owner.__m__…` above `func sym(p0 int32) int32` | `//export _start` (TinyGo) or `//go:wasmexport _start` (Go ≥ 1.24) |
| AssemblyScript | `@external("wasdon.v1", "Owner.__m__…") declare function sym(p0: i32): i32;` | `export function _start(): void {…}` |

Names contain dots and double underscores: every syntax above takes the
import name as a string, so the local identifier can be `node.symbol`.
Languages that compile through C (Nim, V, Odin's C output, …) emit the C
attribute form. Check the module with `wasdon inspect program.wasm`: the
import list must show module `wasdon.v1` and the exact names.

## C

`zig cc -target wasm32-freestanding -mcpu=mvp -Oz -nostdlib` compiles and
links (Zig ships `wasm-ld`; Apple's clang has no wasm linker). Link with
`-Wl,--no-entry -Wl,--export-dynamic` (or `-Wl,--export=_start …`). Add
`-mbulk-memory` for `memcpy`/`memset` as single instructions. No libc in
freestanding mode: provide what you use (`memcpy`, `memset` are emitted by
the compiler for struct copies — implement them or enable bulk memory).
Macros: X-macros and `#define` for fields/events; `static const char
meta[]` + exported `__udon_meta_ptr/len` functions for embedded metadata.

## C++

Same toolchain (`zig c++`), plus `-fno-exceptions -fno-rtti
-fno-threadsafe-statics`, no standard library beyond freestanding headers
(`<cstdint>`, `<type_traits>`, `<utility>` usually work; anything that
allocates or throws does not). Classes with one `int32_t` member make
zero-cost handle types; templates give `Cell<T>`, `cast<T>()`; `constexpr`
string concatenation or a macro builds the metadata.

## Rust

Target `wasm32v1-none` (MVP features only; `rustup target add
wasm32v1-none`), `crate-type = ["cdylib"]`, `#![no_std]`, a
`#[panic_handler]` that loops or calls an abort import, profile
`panic = "abort"`, `opt-level = "s"` (or `3` for kernels), `lto = true`.
Add `-C target-feature=+bulk-memory` for `memory.copy`. 33k `extern`
declarations compile fine. `macro_rules!` can generate field imports and a
`concat!`-built metadata string; a proc-macro crate can do attributes but
must be built for the host.

## Zig

`zig build-exe -target wasm32-freestanding -mcpu=mvp -OReleaseSmall
-fno-entry -rdynamic` with the bindings as a module (`--dep wasdon
-Mroot=main.zig -Mwasdon=bindings/root.zig`). Do not use the default
`generic` CPU (it enables multi-value). `comptime` can build the metadata
JSON and the field accessors from one struct declaration.

## Swift

Use **Embedded Swift** for wasm (`-target wasm32-unknown-none-wasm
-enable-experimental-feature Embedded -wmo -Osize -parse-as-library`,
link with `-Xlinker --no-entry` and export events with `@_expose(wasm, …)`).
It needs a swift.org toolchain (Xcode's Swift has no wasm standard library);
install it without sudo (swiftly or the toolchain archive) into
`data_dir()`, or a Swift SDK for WebAssembly that includes the embedded
variant. Embedded Swift has no existentials or reflection; generics are
specialized, which is ideal for zero-cost handle structs. Swift macros need
a host-built compiler plugin; prefer plain code or result builders for
Layer 3. Integer overflow traps: use `&+`, `&*` where wrapping is intended.

Flags that turned out to be required with Swift 6.4: `-Xcc -mcpu=mvp -Xcc
-mbulk-memory -Xcc -msign-ext -Xcc -mnontrapping-fptoint` (otherwise
swiftc enables multi-value and reference types), `-Xfrontend
-disable-stack-protector` (stack buffers otherwise need
`__stack_chk_guard`), and linking with `--gc-sections` but without
`--export-dynamic` (which pulls in allocator symbols). Keep the 33k Layer
1/2 declarations `internal` so whole-module optimization drops unused ones
before code generation. On macOS the swift.org toolchain `.pkg` can be
unpacked without sudo (`pkgutil --expand` + extract the payload) into
`data_dir()`. Swift macros need a host-built plugin; a build step that
generates field accessors from `wasdon.meta.json` works instead.

## Go

**TinyGo** (`tinygo build -target=wasm-unknown -opt=z -no-debug
-panic=trap -scheduler=none -gc=leaking`, or `-target=wasip1`) produces small
modules with `//go:wasmimport` and `//export`. Install the release archive
into `data_dir()` (it bundles its LLVM; it needs a Go toolchain of a
supported version on PATH or installed alongside). The standard Go compiler
(`GOOS=wasip1 GOARCH=wasm`, `//go:wasmexport`) works in principle but brings
a large runtime (GC, goroutine scheduler) that costs far more EXTERNs; use
it only if TinyGo cannot. Go has no macros: generate the metadata and field
accessors in `lang/build.py` (a `go generate`-like step) or keep
`wasdon.meta.json`. Go `int` is 32-bit on wasm in TinyGo; use `int32`
explicitly in bindings.

TinyGo's `wasm-unknown` target runs Binaryen's `wasm-opt` even with
`-scheduler=none -gc=leaking`: install a pinned Binaryen release as part of
`setup` and pass it with `WASMOPT=/path/to/wasm-opt`.

## Faust (and other DSP / domain-specific languages)

Faust compiles a `.dsp` signal processor to C or C++ (`faust -lang c
-cn mydsp`), not to a standalone program. Make the pack's project a Faust
file plus a C (or C++) harness generated or provided by the pack: the
harness owns events, fields and logging through your C-level bindings, and
calls the generated `computemydsp` to fill a sample buffer that is copied to
an Udon `float[]` (`SystemSingleArray`) or used as data. Faust
`ffunction(float udonSin(float), "udon.h", "")` can reach numeric externs
from DSP code. The conformance programs may be mostly harness code where the
DSP language cannot express strings or events; say so in the pack README,
and keep the Julia kernel or an audio kernel in Faust where it can (a
stateful iterator built with Faust's `~` recursion operator works for it;
Faust's `/` is floating point, so integer truncating division needs an
`ffunction`). Faust's generated C includes `<math.h>` and `<stdlib.h>`:
with `-nostdlib` ship small shim headers in the pack's library. Do not name
the generated class `dsp` (`-cn dsp` collides with a local variable of that
name in Faust's output); derive it from the file stem, e.g. `<stem>_dsp`.
Allocate DSP structs statically (there is no heap).

## WasmGC-only languages

Kotlin/Wasm, Dart, wasm_of_ocaml and Java via WasmGC emit GC types and
reference types, which Wasdon rejects. Languages with an LLVM or C backend
(Nim, D, Odin, V, Crystal via C) work like C.
