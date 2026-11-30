# Language recipes

Use the closest backend below. Merge its fragments into the scaffold's existing tables and replace the placeholder tool and build step. For each supported host add an official, SHA-256-verified download or pinned installation steps. The [C example](../assets/reference/c-pack/wasdon-language.toml) includes six real download entries for the Zig toolchain used by C, C++, Zig and the Faust harness.

## Fill the scalar tables

Each snippet below shows representative `[types]` entries. Fill the rest from this table. Use the `SystemInt32`, `SystemInt64`, `SystemSingle` and `SystemDouble` spellings for `[wasm]` `i32`, `i64`, `f32` and `f64`, respectively. Even a typed Boolean crosses the raw ABI as `i32`.

| Udon scalar | C / C++ / Faust harness | Zig / Rust | Go | Swift |
|---|---|---|---|---|
| SystemBoolean | bool | bool | bool | Bool |
| SystemByte | uint8_t | u8 | uint8 | UInt8 |
| SystemSByte | int8_t | i8 | int8 | Int8 |
| SystemChar | uint16_t | u16 | uint16 | UInt16 |
| SystemInt16 | int16_t | i16 | int16 | Int16 |
| SystemUInt16 | uint16_t | u16 | uint16 | UInt16 |
| SystemInt32 | int32_t | i32 | int32 | Int32 |
| SystemUInt32 | uint32_t | u32 | uint32 | UInt32 |
| SystemInt64 | int64_t | i64 | int64 | Int64 |
| SystemUInt64 | uint64_t | u64 | uint64 | UInt64 |
| SystemSingle | float | f32 | float32 | Float |
| SystemDouble | double | f64 | float64 | Double |

## C

Use `__attribute__((import_module("wasdon.v1"), import_name("…")))` on raw declarations and `__attribute__((export_name("_start")))` on the event. Zig ships clang and the WASM linker. Take the complete header templates, tool pin, download hashes and flags from the [worked example](../assets/reference/c-pack/).

```toml
[types]
SystemBoolean = "bool"
SystemInt32 = "int32_t"

[convert]
call = "{{symbol}}({{args}})"
to_raw.value = "({{raw_type}}){{expr}}"
to_raw.handle = "{{expr}}.h"
to_raw.cell = "{{expr}}.h"
from_raw.value = "({{type}}){{expr}}"
from_raw.SystemBoolean = "({{expr}}) != 0"
from_raw.handle = "({{type}}){ {{expr}} }"

[[tools]]
name = "zig"
command = "zig"
version = "0.16.0"
released = 2026-04-13
version_args = ["version"]

[build]
output = "{{out}}/program.wasm"
steps = [{ run = ["{{tools.zig}}", "cc", "-target", "wasm32-freestanding", "-mcpu=mvp+bulk_memory",
  "-std=gnu11", "-nostdlib", "-ffreestanding", "-Wl,--no-entry", "-I", "{{project}}",
  "{{#release}}-Oz{{/release}}", "{{#debug}}-O1{{/debug}}", "-o", "{{out}}/program.wasm",
  { glob = "**/*.c", exclude = ["bindings/**", ".wasdon/**"] }] }]
```

Freestanding builds need definitions for any runtime functions the compiler emits. Bulk memory can lower copies inline. The example's `UDON_BEHAVIOUR` macro generates field imports and metadata in one declaration. Its `UDON_EVENT` macro exports the event label.

## C++

Start with the C manifest's native scalar and WASM tables, Zig downloads and `import_module`/`export_name` attributes. Use `extern "C"` on raw imports, one-field handle structs, and inline typed wrappers. Use unique member names if different Udon overloads collapse onto the same C++ parameter types.

```toml
[types]
SystemBoolean = "bool"
SystemInt64 = "int64_t"

[convert]
call = "::{{symbol}}({{args}})"
to_raw.value = "static_cast<{{raw_type}}>({{expr}})"
to_raw.handle = "{{expr}}.h"
to_raw.cell = "{{expr}}.h"
from_raw.value = "static_cast<{{type}}>({{expr}})"
from_raw.handle = "{{type}}{ {{expr}} }"

[[tools]]
name = "zig"
command = "zig"
version = "0.16.0"
released = 2026-04-13
version_args = ["version"]

[build]
output = "{{out}}/program.wasm"
steps = [{ run = ["{{tools.zig}}", "c++", "-target", "wasm32-freestanding", "-mcpu=mvp+bulk_memory",
  "-std=c++20", "-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics", "-nostdlib", "-ffreestanding",
  "-Wl,--no-entry", "-I", "{{project}}", "{{#release}}-Oz{{/release}}", "{{#debug}}-O1{{/debug}}",
  "-o", "{{out}}/program.wasm", { glob = "**/*.cpp", exclude = [".wasdon/**"] }] }]
```

Keep the library freestanding. Templates can express `Cell<T>` and handle casts. Use a macro or `constexpr` metadata rather than dynamic initialization.

## Rust

Use a Cargo library with `crate-type = ["cdylib"]`, `#![no_std]`, a panic handler and `panic = "abort"` in both profiles. Import from `#[link(wasm_import_module = "wasdon.v1")] unsafe extern "C"` with a `#[link_name = "…"]` per function. Export events with `#[unsafe(no_mangle)] pub extern "C" fn _start()`. Newtype handles wrap one `i32`. Keep methods for scalar owners in a local namespace or generate free functions.

```toml
[types]
SystemBoolean = "bool"
SystemUInt32 = "u32"

[convert]
call = "unsafe { sys::{{symbol}}({{args}}) }"
to_raw.value = "{{expr}} as {{wasm}}"
to_raw.handle = "{{expr}}.0"
to_raw.cell = "{{expr}}.0"
from_raw.SystemBoolean = "({{expr}}) != 0"
from_raw.value = "({{expr}}) as {{type}}"
from_raw.handle = "{{type}}({{expr}})"

[[tools]]
name = "rustup"
command = "rustup"
version = "1.29.0"
released = 2026-03-12
check = [{ run = ["{{tools.rustup}}", "--version"], expect = "rustup 1.29.0 " }]

# Insert the cargo tool from manifest.md here. It resolves cargo and installs
# and checks the wasm32v1-none target for the pinned Rust distribution.
[build]
env = { RUSTC = "{{tool_dirs.cargo}}/rustc{{exe}}" }
output = ".wasdon/cargo-target/wasm32v1-none/{{profile}}/*.wasm"
depfiles = [".wasdon/cargo-target/wasm32v1-none/{{profile}}/*.d"]
steps = [{ run = ["{{tools.cargo}}", "build", "--target", "wasm32v1-none",
  "--target-dir", "{{project}}/.wasdon/cargo-target", "{{#release}}--release{{/release}}"] }]
```

Use a `#[repr(transparent)]` `struct Name(i32)` with an accessible constructor. Add the optional `+bulk-memory` target feature when beneficial. Add the complete Cargo tool entry and a verified rustup download for each host. [Tool lookup and Cargo target install](manifest.md#tools-and-release-age) · [Rustup release](https://blog.rust-lang.org/2026/03/12/Rustup-1.29.0/)

## Zig

Use `@extern(*const fn (…) callconv(.c) …, .{ .library_name = "wasdon.v1", .name = "…" })` for a raw symbol and `export fn _start() void` for an event. One non-exhaustive `enum(i32) { _ }` per handle gives a distinct type without storing a struct in memory. For the initial ABI proof, remove the module arguments and pass `main.zig` as the only input. Add the named module below once `bindings/root.zig` exists.

```toml
[types]
SystemBoolean = "bool"
SystemChar = "u16"
handle = "t.{{name}}"

[convert]
call = "sys.{{symbol}}({{args}})"
to_raw.value = "toRaw({{raw_type}}, {{expr}})"
to_raw.handle = "@intFromEnum({{expr}})"
to_raw.cell = "@intFromEnum({{expr}})"
from_raw.value = "fromRaw({{type}}, {{expr}})"
from_raw.handle = "@as({{type}}, @enumFromInt({{expr}}))"

[[tools]]
name = "zig"
command = "zig"
version = "0.16.0"
released = 2026-04-13
version_args = ["version"]

[build]
output = "{{out}}/program.wasm"
steps = [{ run = ["{{tools.zig}}", "build-exe", "-target", "wasm32-freestanding",
  "-mcpu=mvp+bulk_memory", "-fno-entry", "-rdynamic", "{{#release}}-OReleaseSmall{{/release}}",
  "{{#debug}}-OReleaseSafe{{/debug}}", "-femit-bin={{out}}/program.wasm",
  "--dep", "wasdon", "-Mroot=main.zig", "-Mwasdon=bindings/root.zig"] }]
```

These two inline functions use the Zig scalar types in the table above. Put them in the same file as the typed wrappers.

```zig
inline fn toRaw(comptime R: type, v: anytype) R {
    const T = @TypeOf(v);
    if (T == bool) return @intFromBool(v);
    if (T == u32 or T == u64) return @bitCast(v);
    return v;
}
inline fn fromRaw(comptime T: type, v: anytype) T {
    if (T == @TypeOf(v)) return v;
    if (T == bool) return v != 0;
    if (T == u32 or T == u64) return @bitCast(v);
    return @intCast(v);
}
```

Use `comptime` for fields and metadata. The [bare ABI project](../assets/reference/abi.zig) shows import syntax and an implementation without any generated files.

## Swift (Embedded)

Use a swift.org toolchain containing the Embedded wasm32 standard library and sibling `wasm-ld`. Pair `@_extern(c)` with `@_extern(wasm, module: "wasdon.v1", name: "…")` to avoid hidden parameters. Export events with `@_expose(wasm, "_start") @_cdecl("_start")`. Keep generated declarations internal so whole-module optimization can remove unused ones. [Toolchain release](https://github.com/swiftlang/swift/releases/tag/swift-6.4.3-RELEASE)

```toml
[types]
SystemBoolean = "Bool"
SystemSingle = "Float"

[convert]
call = "{{symbol}}({{args}})"
to_raw.value = "{{raw_type}}({{expr}})"
to_raw.handle = "{{expr}}.rawHandle"
to_raw.cell = "{{expr}}.rawHandle"
to_raw.SystemBoolean = "{{#cell}}{{expr}}.rawHandle{{/cell}}{{^cell}}({{expr}} ? Int32(1) : Int32(0)){{/cell}}"
to_raw.SystemUInt32 = "{{#cell}}{{expr}}.rawHandle{{/cell}}{{^cell}}Int32(bitPattern: {{expr}}){{/cell}}"
to_raw.SystemUInt64 = "{{#cell}}{{expr}}.rawHandle{{/cell}}{{^cell}}Int64(bitPattern: {{expr}}){{/cell}}"
from_raw.value = "{{type}}({{expr}})"
from_raw.SystemBoolean = "({{expr}} != 0)"
from_raw.SystemUInt32 = "UInt32(bitPattern: {{expr}})"
from_raw.SystemUInt64 = "UInt64(bitPattern: {{expr}})"
from_raw.handle = "{{type}}(rawHandle: {{expr}})"

[[tools]]
name = "swiftc"
command = "swiftc"
version = "6.4.3"
released = 2026-11-20
check = [{ run = ["{{tools.swiftc}}", "--version"], expect = "Swift version 6.4.3 " },
         { run = ["{{tool_dirs.swiftc}}/wasm-ld{{exe}}", "--version"], expect = "LLD" }]

[build]
output = "{{out}}/program.wasm"

[[build.steps]]
run = ["{{tools.swiftc}}", "-target", "wasm32-unknown-none-wasm", "-enable-experimental-feature", "Embedded",
       "-enable-experimental-feature", "Extern", "-wmo", "-parse-as-library", "-module-name", "WasdonProgram",
       "{{#release}}-O{{/release}}", "{{#debug}}-Osize{{/debug}}", "-Xfrontend", "-disable-stack-protector",
       "-Xcc", "-mcpu=mvp", "-Xcc", "-mbulk-memory", "-Xcc", "-msign-ext", "-Xcc", "-mnontrapping-fptoint",
       "-c", "-o", "{{out}}/program.o", { glob = "**/*.swift", exclude = [".wasdon/**"] }]

[[build.steps]]
run = ["{{tool_dirs.swiftc}}/wasm-ld{{exe}}", "--no-entry", "--gc-sections",
       "-o", "{{out}}/program.wasm", "{{out}}/program.o"]
```

Use `[names].shadowed` for `String`, `Array` and other standard types the generated owners could hide. Keep the exported symbol set small to avoid linking allocator/runtime helpers. If generating fields from a sidecar, render native field declarations before compilation and include the result in the swiftc argv only when present. Use wrapping multiplication for the Julia checksum.

## Go (TinyGo)

With TinyGo, put `//go:wasmimport wasdon.v1 <exact-name>` immediately above a bodyless raw declaration. Export an event with `//export _start` above its function. Declare `type GameObject int32` and analogous distinct handle types. Keep packages importable via the project's `go.mod`. Use Pascal-case exported names across package boundaries.

```toml
[types]
SystemBoolean = "bool"
SystemDouble = "float64"

[convert]
call = "sys.{{symbol}}({{args}})"
to_raw.value = "{{raw_type}}({{expr}})"
to_raw.handle = "int32({{expr}})"
to_raw.cell = "int32({{expr}})"
to_raw.SystemBoolean = "{{#cell}}int32({{expr}}){{/cell}}{{^cell}}boolToI32({{expr}}){{/cell}}"
from_raw.value = "{{type}}({{expr}})"
from_raw.SystemBoolean = "({{expr}} != 0)"
from_raw.handle = "{{type}}({{expr}})"

[[tools]]
name = "go"
command = "go"
version = "1.27.4"
released = 2026-11-10
check = [{ run = ["{{tools.go}}", "version"], expect = "go1.27.4 " }]

[[tools]]
name = "wasmopt"
command = "wasm-opt"
version = "133"
released = 2026-09-21
check = [{ run = ["{{tools.wasmopt}}", "--version"], expect = "wasm-opt version 133" }]

[[tools]]
name = "tinygo"
command = "tinygo"
version = "0.44.0"
released = 2026-10-28
check = [{ run = ["{{tools.tinygo}}", "version"], expect = "tinygo version 0.44.0 " }]

[build]
env = { GOROOT = "{{tool_dirs.go}}/..", WASMOPT = "{{tools.wasmopt}}" }
output = "{{out}}/program.wasm"
steps = [{ run = ["{{tools.tinygo}}", "build", "-target=wasm-unknown", "-opt=z", "-no-debug",
  "-panic=trap", "-scheduler=none", "-gc=leaking", "-o", "{{out}}/program.wasm", "."] }]
```

Provide `boolToI32` in Go (return 1 for true, 0 otherwise). TinyGo needs the compatible Go installation and Binaryen's optimizer. Ensure its subprocesses find the resolved executables in clean consumer directories. To generate field accessors, render metadata or run a helper as `["{{tools.go}}", "run", "{{pack}}/tools/fields.go", …]`. The standard Go WASI target has a larger runtime. [Go release history](https://go.dev/doc/devel/release) · [TinyGo release](https://github.com/tinygo-org/tinygo/releases/tag/v0.44.0) · [Binaryen release](https://github.com/WebAssembly/binaryen/releases/tag/version_133)

## Faust (DSP with a C backend)

Compile each DSP to a header. A freestanding C harness owns the event exports, fields, string handles and Udon calls, and invokes the generated DSP kernel. Use identifier-safe, unique DSP stems. Include the Zig tool entry, the remaining C scalar/conversion rules and the C binding/probe templates from the [worked example](../assets/reference/c-pack/).

```toml
[types]
SystemSingle = "float"
SystemInt32 = "int32_t"

[convert]
call = "{{symbol}}({{args}})"
to_raw.value = "({{raw_type}}){{expr}}"
to_raw.cell = "{{expr}}.h"
to_raw.handle = "{{expr}}.h"
from_raw.handle = "({{type}}){ {{expr}} }"
from_raw.value = "({{type}}){{expr}}"
from_raw.SystemBoolean = "({{expr}}) != 0"

[[tools]]
name = "faust"
command = "faust"
version = "2.81.2"
released = 2025-07-01
check = [{ run = ["{{tools.faust}}", "--version"], expect = "2.81.2" }]

[build]
output = "{{out}}/program.wasm"

[[build.steps]]
each = "*.dsp"
run = ["{{tools.faust}}", "-lang", "c", "-cn", "{{stem}}_dsp", "-o", "{{out}}/{{stem}}_dsp.h", "{{file}}"]

[[build.steps]]
run = ["{{tools.zig}}", "cc", "-target", "wasm32-freestanding", "-mcpu=mvp+bulk_memory", "-O2",
       "-ffreestanding", "-nostdlib", "-I", "{{out}}", "-I", "{{project}}", "-I", "{{project}}/bindings",
       "-I", "{{project}}/bindings/faust_shim", "-Wl,--no-entry", "-o", "{{out}}/program.wasm",
       { glob = "*.c" }]
```

Ship shim headers for freestanding `math.h` and `stdlib.h`. Allocate DSP state statically. `ffunction` imports can bridge Faust numeric code to native helpers. Keep the kernel in Faust where possible and document which parts need the C backend. [Faust release](https://github.com/grame-cncm/faust/releases/tag/2.81.2)

For another language, identify its backend first. A C backend can reuse the raw C ABI. AssemblyScript can declare `@external("wasdon.v1", "…")` imports and export `_start`. A backend requiring WasmGC needs an alternative MVP-compatible compilation path before it can run on Wasdon.
