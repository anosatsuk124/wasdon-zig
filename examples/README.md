# Examples

Programs written for the Udon VM in Zig and Rust, translated by
wasdon-zig. Every one is translated, checked and executed by `zig build
test`; `zig build stats` prints what each costs (`docs/benchmarks.md`).

| Example | What it shows |
|---|---|
| [`pi`](pi/) | A long computation cut into per-frame steps: digits of π by an integer spigot. |
| [`mandelbrot`](mandelbrot/) | Floating point, and pixels computed in linear memory and uploaded to a texture with three externs per frame. |
| [`image-codec`](image-codec/) | Byte-level parsing: a complete, incremental QOI decoder and encoder, with pictures shipped in the program's data. |
| [`ragdoll`](ragdoll/) | A humanoid of sixteen point masses: Verlet physics, an animated pose, and a wander / knocked-down / get-up state machine. |
| [`blockfall`](blockfall/) | World logic: a falling-block puzzle shared by everyone in the instance — custom events, ownership, manual sync of the whole state as one `byte[]`. |
| [`bench`](bench/) | The same three workloads in UdonSharp, Zig and Rust, measured against each other. |
| [`sort-bench`](sort-bench/) | Stable bottom-up merge sort in Zig and Rust, with a Unity-compiled [UdonSharp implementation](../unity/Wasdon/Examples/UdonSharp/UdonSharpMergeSort.cs) for comparison. |
| [`grid-bench`](grid-bench/) | [Zig](grid-bench/core.zig) and [Rust](grid-bench/rs/src/kernels.rs) compute Julia escape times, an odd-only prime sieve and Manhattan distances alongside a Unity-compiled [UdonSharp worker](../unity/Wasdon/Examples/UdonSharp/UdonSharpGridKernels.cs). |
| [`wasi-hello`](wasi-hello/), [`bench/wasi-rs`](bench/wasi-rs/) | Ordinary programs with a `main`, built for WASI: Zig's and Rust's `std`, nothing Udon-specific in the source. |
| [`rhai-bench`](rhai-bench/) | A whole scripting engine (Rhai, Rust `std`) interpreting the benchmark's workloads: the translator's largest test, built with `-Drhai`. |
| [`mruby-bench`](mruby-bench/) | Ruby: mruby, 60 000 lines of C built with `zig cc`, running the same workloads from bytecode. Built with `-Dmruby`. |
| [`udon-orbit`](udon-orbit/), [`udon-orbit-rs`](udon-orbit-rs/) | The basics, in Zig and Rust: Inspector fields, object handles, instantiating a prefab. |
| [`wasm-bench`](wasm-bench/), [`wasm-bench-rs`](wasm-bench-rs/), [`wasm-bench-alloc-rs`](wasm-bench-alloc-rs/) | A self-checking tour of the WebAssembly instruction set; the last one with a heap allocator. |
| [`linux`](linux/) | The Linux kernel built for WebAssembly: translated whole, it boots through `start_kernel` in the emulator and prints its log. Needs a `vmlinux.wasm` (`-Dlinux=<path>`). |

Layout of the Zig examples:

- `core.zig` — the logic, with no Udon in it. The tests also compile it
  natively and compare the Udon run with it, bit for bit.
- `main.zig` — the events, the Udon variables (`__udon_meta`) and the
  externs that show the result.
- [`udon/udon.zig`](udon/udon.zig) — the Udon bindings they share.

The Unity package ships the example programs as importable WebAssembly.
**Tools → Wasdon → Create Example Objects** adds the demonstration panels,
including the interactive Julia gallery. **Prepare Linux Boot Example**
downloads and translates the kernel locally. [Unity examples](../unity/Wasdon/README.md#examples)
