<h1 align="center">
  <img src="docs/assets/logo.svg" alt="Wasdon — WebAssembly to Udon" width="900">
</h1>

<p align="center"><strong>Bring WebAssembly code to VRChat worlds.</strong><br>
Compile to Wasm, drop the <code>.wasm</code> into Unity, call it from UdonSharp.</p>

<p align="center">
  <a href="https://github.com/anosatsuk124/wasdon-zig/releases/latest"><img src="docs/assets/badge-release.svg" alt="Latest release"></a>
  <a href="LICENSE"><img src="docs/assets/badge-license.svg" alt="Apache License 2.0"></a>
  <a href="unity/Wasdon/package.json"><img src="docs/assets/badge-worlds.svg" alt="VRChat Worlds SDK 3.10.6 or newer"></a>
  <a href="mise.toml"><img src="docs/assets/badge-zig.svg" alt="Zig 0.16.0"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#your-first-behaviour">First behaviour</a> ·
  <a href="#language-packs">Language packs</a> ·
  <a href="examples/README.md">Examples</a> ·
  <a href="docs/benchmarks.md">Benchmarks</a>
</p>

Wasdon translates WebAssembly modules into Udon Assembly at build time. So the Rust crate, C
library or Zig code you already have can ship inside your world, and your UdonSharp scripts call
into it like any other Udon behaviour.

- **Drop in a `.wasm`.** It imports as an Udon program asset. Put it on a GameObject and it gets
  VRChat events, Inspector fields and synced state.
- **Or link a project.** A language pack builds your Rust, C, Zig (or C++, Swift, Go, Faust…)
  project, and Unity rebuilds it whenever a source file changes, in Debug or Release.
- **Check first.** Not every module works: it depends on the Wasm features and host imports it
  uses. `wasdon inspect module.wasm` tells you before you import.
  [Supported features](docs/producer_guide.md#1-target-features)

Curious how far it goes? A procedural audiovisual world runs its score in C and its instruments in
Faust DSP. The examples run the Rhai and mruby interpreters on Udon, and a Wasm build of the Linux
kernel boots far enough to print its log up to the first task switch.
[Faust DSP bindings](examples/langpacks/faust/) · [Rhai](examples/rhai-bench/) ·
[mruby](examples/mruby-bench/) · [Linux boot log](examples/linux/)

## Install

### Unity · Wasdon Worlds SDK

Add this VPM repository to your package manager, then open **Manage Project** and add
**Wasdon Worlds SDK** to a Worlds project.

```text
https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/vpm.json
```

| ALCOM | VRChat Creator Companion |
|---|---|
| **Packages → Add Repository** | **Settings → Packages → Add Repository** |

Unity offers to install the matching CLI under `Library/Wasdon/SDK` when you open the project.
**Tools → Wasdon → Setup** shows its version and lets you choose a local build.
Drop a `.wasm` into `Assets/` to import an Udon program. **Assets → Create → Wasdon** also links
modules and language-pack projects anywhere on disk. Project assets rebuild changed dependencies
using the selected Debug or Release profile. [Unity setup and migration](unity/Wasdon/README.md)

### Command line

| Environment | Install |
|---|---|
| macOS or Linux | `curl -fsSL https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/install.sh \| sh` |
| Windows PowerShell | `irm https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/install.ps1 \| iex` |
| mise | `mise use -g github:anosatsuk124/wasdon-zig@latest` |

Release archives include the CLI, its Python runtime and the bundled packs for macOS (arm64/x64),
Linux (x64, glibc) and Windows (x64). The shell and PowerShell installers verify the archive's
SHA-256. To pin a version, set `WASDON_VERSION` to a release tag or replace `latest` in the mise
command with that tag. Language-pack authoring requires CLI 0.3.0 or newer, or a build from this
checkout. [Build from source](#build-from-source)

### Set up the Udon node catalog

**In Unity**, open your Worlds project and let it finish importing. Wasdon reads the installed SDK and
saves its node list under `Library/Wasdon/udon_nodes.txt`. It refreshes the file when the SDK version changes.

**Using just the CLI?** Install the [.NET 8 SDK](https://dotnet.microsoft.com/download/dotnet/8.0), then
run these commands in your project directory. Setup downloads the official Worlds SDK 3.10.6 ZIP,
verifies its checksum and writes `.wasdon/udon_nodes.txt`. The second command should list matching nodes.

```sh
wasdon nodes setup
wasdon nodes search UnityEngineDebug.__Log__ --limit 1
```

Setup is a one-time operation. Once generated, the catalog works offline. If you already have the
official package archive, use `wasdon nodes setup --sdk-zip /path/to/com.vrchat.worlds-3.10.6.zip`.
To use an existing export from another project or SDK version, set `WASDON_NODE_CATALOG` to its
absolute path. [Catalog setup and troubleshooting](docs/language-packs.md#node-list-maintenance)

### Agent skills

| Install with | Command |
|---|---|
| skills CLI | `npx skills add anosatsuk124/wasdon-zig` |
| Claude Code plugin | `/plugin install wasdon --marketplace anosatsuk124/wasdon-zig` |
| Wasdon CLI | `wasdon skills install --agent all` |

Choose **wasdon-worlds** to build and test a world behaviour, or **wasdon-add-new-wasm-language** to
write a pack. The Unity package and the Wasdon CLI install both into the project's `.claude/skills/` and
`.agents/skills/`. [World-building skill](skills/wasdon-worlds/SKILL.md) ·
[Language-pack skill](skills/wasdon-add-new-wasm-language/SKILL.md)

## Your first behaviour

In Unity, choose a language in **Tools → Wasdon → Setup** and click **Create world behaviour**.
Interact with the starter cube to toggle a sphere for everyone in the instance. Assign another
GameObject to the cube's `target` field to control it. Saving a source file rebuilds the program
asset. [Two-client test](unity/Wasdon/README.md#test-the-shared-switch)

You can also create and build the starter from a terminal.

```sh
wasdon language list
wasdon init MyWorld --lang zig
wasdon build MyWorld --profile release --json
```

The build prints the paths to `program.wasm` and its checked `program.uasm`.
`wasdon build --profile` accepts `release` (the default) or `debug` and passes the choice to the
pack. Run `wasdon language validate zig` to check the installed Zig pack.

### Call a Wasdon program from UdonSharp

<p><img src="docs/assets/pipeline.svg" alt="A source compiler emits WebAssembly. Wasdon translates it to Udon Assembly. An UdonBehaviour runs the program and exchanges fields and events with UdonSharp." width="840"></p>

For the Julia example, give your UdonSharp script a public `UdonBehaviour julia` field and assign
the Wasdon behaviour in the Inspector. An event handler can then set the grid size, run the kernel
and read its completion flag.

```csharp
julia.SetProgramVariable("side", 64);
julia.SendCustomEvent("Load");
julia.SendCustomEvent("Run");
int finished = (int)julia.GetProgramVariable("finished");
```

The same interface works in the other direction. A Wasdon program can keep a reference to another
UdonBehaviour and send it a custom event.
[UdonSharp example with a shared pixel buffer](skills/wasdon-worlds/references/unity.md#calling-a-wasdon-behaviour-from-udonsharp)

## Language packs

The CLI bundles Zig, Rust (Cargo projects, crates.io `no_std` crates work) and C. The C++, Swift,
Go and Faust packs are examples: from a checkout run `wasdon language add examples/langpacks/swift`
(or `cpp`, `go`, `faust`), then `wasdon init MyWorld --lang swift`. Every pack builds with
`wasdon build --profile release|debug`, and the CLI names members by each language's conventions
(`wasdon nodes names --style snake|camel|pascal`).

Each measured pack passed `wasdon language conformance . --coverage all`. Its generated raw bindings
reach all **33,291 Udon externs** in translated assembly. The Julia `SelfTest` computes the same 64
× 64 image with up to 32 iterations per pixel. Every measured implementation returns the checksum
**`0xb24c8a2f`**. The two numeric columns count operations executed by the Udon emulator.
[Julia reference](sdk/conformance/reference/julia.zig) ·
[Benchmark methodology and Unity timings](docs/benchmarks.md)

| Language | Distribution | Pack author | Julia instructions | EXTERNs |
|---|---|---|---:|---:|
| Swift | [Example](examples/langpacks/swift/) (Embedded Swift 6.4) | Antigravity agy | 2,264,423 | 516,052 |
| Rust | [Bundled](sdk/packs/rust/) (Cargo) | Codex | 2,279,320 | 523,107 |
| C++ | [Example](examples/langpacks/cpp/) | Codex | 2,315,165 | 530,281 |
| Go | [Example](examples/langpacks/go/) (TinyGo) | Antigravity agy | 2,386,787 | 538,713 |
| C | [Bundled](sdk/packs/c/) | Claude Sonnet | 2,734,665 | 635,153 |
| Zig | [Bundled](sdk/packs/zig/) | Codex | 2,782,187 | 639,577 |
| Faust | [Example](examples/langpacks/faust/) | Antigravity agy | 2,785,271 | 648,210 |
| Zig reference | [Bare ABI](sdk/conformance/reference/julia.zig) | Hand-written | 2,782,187 | 639,576 |

In Unity (**Tools → Wasdon → Create Julia Gallery**) every lane renders the same pixels next to its
source; the median of nine timed runs was 53.36 ms for Rust, 57.24 ms for C++ and 57.82 ms for the
UdonSharp version of the same kernel.

### Add a language in an afternoon

Isolated agents from different vendors built packs using only the same authoring skill and CLI. All
used medium reasoning effort, with Gemini 4 Neon powering the Antigravity agy runs. The C++ pack
took about five minutes of agent time.

1. Run `wasdon language new <id>` and enter the new directory. The scaffold includes the pack
   manifest and the JSON protocol implementation.
2. In `lang/toolchain.py`, detect and set up the WASM compiler. In `lang/bindings.py`, generate a
   raw `-sys` layer covering all 33,291 externs and a typed layer with handles and methods. In
   `lang/build.py`, compile the project and report its module, metadata and dependencies.
3. Write the language's Udon API in `library/`, a synced-switch starter in `template/`, and the ABI
   and Julia programs in `conformance/`.
4. From the pack directory, run `wasdon language conformance . --coverage all`. From a consuming
   project, register the passing pack with `wasdon language add <pack-directory>`.

| Conformance case | What it verifies |
|---|---|
| `bindings` / `coverage` | Bindings generate and describe every extern. Sharded probes call the raw bindings and check that each extern reaches Udon Assembly. |
| `template` / `switch` | The starter builds and logs as expected. Two emulator instances verify ownership transfer, toggling and a late joiner's synced state. |
| `abi` / `julia` | The ABI program emits 14 expected lines covering strings, numeric types, cells, fields, events and recursion. The Julia program exports the gallery events and reproduces the reference checksum. |

The pack protocol also accepts packs distributed as ZIPs. The project lock records a ZIP's version
and SHA-256. [Pack authoring and protocol](docs/language-packs.md)

## Inside the translator

**What makes this hard?** Udon gives each behaviour a typed heap. Wasdon maps WASM locals and its
operand stack to heap slots, implements calls and returns with jumps and saved frames, and backs
linear memory with a managed `byte[]`. Arithmetic and comparisons each invoke a .NET method through
`EXTERN`, so eliminating one operation inside a hot loop matters. The Unity asset sizes the heap for
each program, beyond the stock asset's 512 slots.
[Calling convention](docs/spec_call_return_conversion.md) ·
[Memory layout](docs/spec_linear_memory.md) · [Heap sizing](docs/spec_heap_size.md)

<details>
<summary><strong>Translator status and WASM feature checklist</strong></summary>

- [x] Core 1 parsing and numeric operations on `i32`, `i64`, `f32`, `f64`, including unsigned
      operations, rotates, bit counts, conversions, sign extension and non-trapping float-to-int.
      [Numeric lowering](docs/spec_numeric_conversion.md)
- [x] Multi-value parameters and results for blocks, loops and ifs. Direct and indirect calls,
      recursion, constant-space tail calls (`return_call` and `return_call_indirect`) and module start functions.
      [Calls and returns](docs/spec_call_return_conversion.md)
- [x] All 236 fixed-width SIMD instructions, with two 64-bit words per `v128` and allocation-free vector operations.
      [SIMD lowering](docs/spec_simd.md)
- [x] `funcref` and `externref` values, typed select, multiple tables, bulk table operations
      and signature-checked indirect calls. [Reference types and tables](docs/spec_reference_types.md)
- [x] WebAssembly exceptions with typed tag payloads, legacy `try` / `catch` / `delegate`,
      and modern `try_table` / `exnref` / `throw_ref`. [Exception handling](docs/spec_exceptions.md)
- [x] All load/store widths and alignments, memory growth, bulk copy/fill and passive data segments.
      Memory64 supports 64-bit addresses up to the Udon array limit of 32767 pages.
      Table64 supports 64-bit indices for table operations and indirect calls.
      [Linear memory](docs/spec_linear_memory.md)
- [x] Cooperative WASI threads on a single Udon VM. Workers share linear memory, have private
      globals and call stacks, and synchronize with atomic waits and notifications. A spawn import
      activates the scheduler. Modules using only atomics keep the single-thread fast path.
      [Thread ABI and configuration](docs/spec_multithreading.md)
- [x] Host imports with string marshalling, opaque object handles and `ref`/`out` cells. Metadata
      binds events, Inspector fields, synced state and options.
      [Host imports](docs/spec_host_import_conversion.md) ·
      [Metadata](docs/spec_udonmeta_conversion.md)
- [x] WASI preview 1 support for programs using Rust or Zig `std` and wasi-libc, including stdout
      redirected to Unity's console. [WASI calls and limits](docs/spec_wasi_preview_1.md)
- [x] Assembly checker, VM emulator, Unity editor integration and ready-made example assets.
      [VM behaviour](docs/udon_vm.md) · [Unity examples](unity/Wasdon/README.md#examples)
- [ ] Relaxed SIMD.
      [Target features](docs/producer_guide.md#1-target-features)

</details>

## Build from source

Use Zig 0.16.0 (pinned in `mise.toml`) and Python 3.11+ for SDK commands. Run these build targets
from the repository root.

```sh
zig build            # installs zig-out/bin/wasdon and wasdon_zig
zig-out/bin/wasdon nodes setup  # once (needs .NET 8 SDK), or set WASDON_NODE_CATALOG to a Unity export
zig build test       # translates, checks and executes the test programs
zig build examples   # writes example modules under zig-out/wasm/
zig build stats      # reports sizes and executed instructions
zig build unity      # regenerates the Unity example assets
```

The tests compare emulator logs, fields and calls against expected behaviour. The Unity benchmarks
measure elapsed time on the actual VM for sorting, Julia escape times, a prime sieve and Manhattan
distance. The examples also cover digits of π, Mandelbrot rendering, QOI decoding/encoding, a
ragdoll and a networked falling-block game. [Example index](examples/README.md) ·
[Benchmark results](docs/benchmarks.md)

<details>
<summary><strong>Minimal Zig program and the translate → check → run loop</strong></summary>

This `main.zig` logs a message when a Zig pack project receives the Start event.

```zig
const wasdon = @import("wasdon");

export fn _start() void {
    wasdon.log("hello from WebAssembly");
}
```

The pack imports the Udon log extern by its signature and marshals the UTF-8 string. Supply metadata
for custom fields, sync or event bindings. A Rust program using only
`fn main() { println!("hello from Rust"); }` can compile with
`cargo build --release --target wasm32-wasip1` and send its output to the same console.
[Producer guide](docs/producer_guide.md) · [WASI examples](examples/wasi-hello/)

With `zig-out/bin` on your path, inspect the compiled module and run its Start event in the
emulator.

```sh
wasdon inspect app.wasm
wasdon translate app.wasm -o app.uasm --stats
wasdon check app.uasm
wasdon run app.uasm --events "_start" --profile
```

`inspect` reports required features and imports. `translate --stats` reports program size and
instruction counts, and `--meta file.json` supplies external metadata. `check` validates the
assembly against the VM rules and node catalog. `run` reports executed instructions and externs per
event. Use an event list such as `"_start,_update*60,_interact"` to simulate a sequence.

</details>

<details>
<summary><strong>Optional test workloads, repository layout and Zig library API</strong></summary>

| Build flag | Additional workload |
|---|---|
| `-Drust` | Rust examples. Install Cargo and the `wasm32v1-none` and `wasm32-wasip1` targets. |
| `-Drhai` | The Rhai scripting engine, roughly a megabyte of WASM. Translating, checking and running it can take most of a minute. |
| `-Dmruby` | mruby. The build uses Make, Git and Ruby with Rake. |
| `-Dlinux=/path/to/vmlinux.wasm` | Translate and boot a Linux kernel. [Kernel image and reproduction](examples/linux/#reproducing-it) |

The parser lives in `src/wasm/`, the lowering passes in `src/translator/`, and the assembler,
checker and emulator in `src/udon/`. The CLI in `src/main.zig` delegates project and pack commands
to `sdk/`. Integration tests and statistics live in `test/`, asset generation in `tools/` and the
VPM package in `unity/Wasdon/`. [Module map](CLAUDE.md#module-layout)

Zig programs can import the `wasdon_zig` library and translate a module directly from memory.

```zig
const std = @import("std");
const wasdon = @import("wasdon_zig");

// Initialize once before starting translation workers. Keep these bytes alive.
pub fn useCatalog(bytes: []const u8) !void {
    wasdon.udon.nodes.catalog = try wasdon.udon.nodes.Catalog.parse(bytes);
}

pub fn translate(gpa: std.mem.Allocator, wasm: []const u8, out: *std.Io.Writer) !void {
    const stats = try wasdon.translateBytes(gpa, wasm, out, .{});
    std.log.info("heap size {d}", .{stats.heapSize()});
}
```

The parsing, VM and lowering APIs are also available individually as `wasdon.wasm`, `wasdon.udon`
and `wasdon.translator`. [Public library surface](src/root.zig)

</details>

## License

> [!NOTE]
> Wasdon is an independent tool for developing VRChat worlds. VRChat Inc. has no affiliation
> with the project and has not endorsed it. Apache-2.0 covers Wasdon’s original contributions.
> Third-party materials retain their own licenses. [Wasdon license](LICENSE) ·
> [VRChat Materials License Agreement](https://hello.vrchat.com/legal/sdk) ·
> [UdonSharp license](https://github.com/vrchat-community/UdonSharp/blob/master/LICENSE)
