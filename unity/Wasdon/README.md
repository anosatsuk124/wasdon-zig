# Wasdon for Unity

Editor support for running wasdon-zig output in a VRChat world, and the
repository's examples as ready-made assets.

> [!NOTE]
> Wasdon is an independent development tool for VRChat worlds. Wasdon's original code is
> licensed under Apache-2.0. The Worlds SDK is installed separately under the
> [VRChat Materials License Agreement](https://hello.vrchat.com/legal/sdk).

After Unity finishes importing, Wasdon caches the installed SDK’s node definitions in
`Library/Wasdon/udon_nodes.txt`. This works automatically and refreshes on SDK updates.
Run `wasdon nodes search UnityEngineDebug.__Log__ --limit 1` from the project directory to verify the CLI can read it.

Add the community repository below in ALCOM's **Packages → Add Repository**
or VCC's **Settings → Packages → Add Repository**. In the project's package
list, install **Wasdon Worlds SDK** (`io.github.anosatsuk124.wasdon`).

```text
https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/vpm.json
```

Unity installs all package skills, including their scripts and references, into
`.claude/skills/` for Claude Code and `.agents/skills/` for Codex. Use
`wasdon-worlds` from the project root. **Tools → Wasdon → Install Agent Skills**
refreshes both copies and lists changed files. Each installed skill's
`.wasdon-managed.json` records the package version and SHA-256 of each
managed file. Package upgrades preserve local edits and skip symbolic links.

On first opening a project without a working CLI, Unity offers to install the
matching release into `Library/Wasdon/SDK`. The prompt is remembered under
`Library/Wasdon/`. For an unattended install, set `WASDON_AUTO_INSTALL=1`
before starting batch mode. **Tools → Wasdon → Setup** shows the CLI version
and path, offers **Install release CLI** again, and accepts a local build via
**Choose CLI**. `WASDON_CLI` overrides the selection. Unity records the working
executable's absolute path in `Library/Wasdon/cli-path.txt` for agents.

Select a language, name the project and create the world
behaviour. The window reads `wasdon language list --json`. New packs can be
added here using a development directory or distribution ZIP URL.

Setup creates a project manifest, sources and editable bindings under
`Assets/<name>`. To use a project you already have, choose **Assets → Create
→ Wasdon → Program from Project…**, pick the folder containing `wasdon.json`
(anywhere on disk) and save the program asset inside Assets. This works with
every bundled or added language pack. Unity stores relative paths when the
project and the asset are on the same volume. The CLI resolves packs from
the project's registry or the Unity project's registry.
On `Program.asset`, choose the **Build profile** (Release by default).
Saving a source or dependency rebuilds through `wasdon build --profile debug`
or `--profile release`. The language pack selects the compiler command and
returns its dependency list, including inputs outside Assets. The Inspector
shows the CLI command, UTC timestamp and elapsed time. Compiler diagnostics
appear on the asset and in the Console. A world build rechecks its program
sources and stops on a compilation or assembly error. Existing assembly text
assets retain their GUIDs and can still be assigned as Assembly Source.

If you previously copied the SDK into `Assets/Wasdon`, move your own program
assets and sources to another folder inside Unity first. Close the Editor,
move the old SDK folder and its `.meta` outside the project, and install the
VPM package before reopening the project. Existing scene references resolve
to the same script and example GUIDs in the package.

### Test the shared switch

The starter cube controls the sphere above it. You can assign your own
GameObject to its public `target` field in the Inspector. Open
VRChat SDK **Build & Test** with two clients in the same instance. Interact as
the first player and check the target on both clients. Interact as the second
player to exercise ownership transfer. Switch it on, restart one client and
join the same instance again. The target should reflect the current owner’s
synced value as soon as deserialization runs. [VRChat Build & Test](https://creators.vrchat.com/worlds/udon/using-build-test/)

## Wasdon Assembly Program Asset

`Create > VRChat > Udon > Wasdon Assembly Program Asset`, or pick "Wasdon
Assembly Program Asset" in an UdonBehaviour's "New Program" list.

Wasdon sizes the Udon heap from the program, including programs that exceed
the stock assembler's 512-slot heap. Existing projects can keep using
**Assembly Text** as the source kind. Assign a `.uasm.txt` file to **Assembly
Source** to reassemble it on save. The Inspector also supports loading,
reassembling and copying assembly text. [Heap sizing](../../docs/spec_heap_size.md)

### Importing WebAssembly

Drop `foo.wasm` into `Assets/`, or use **Assets → Create → Wasdon → Program from WASM file…** and select the module. Assign the imported asset directly as an UdonBehaviour's
**Program Source**. Unity runs `wasdon translate` and `wasdon check`, then
assembles the result. Translation supports WASI preview 1. To override or
supply module metadata, put `foo.udon_meta.json` beside the module. Saving
either file reimports the same program. Import errors appear on the asset
and in the Console. After fixing the input or installing a missing CLI, use
**Translate and check again** in the Inspector.

For a compiler output outside Assets, the same menu creates a program asset
linked to the file. You can also change **Source** to **Wasm File** on a
Wasdon program asset and choose the file or set **External module path**. Paths can be
absolute or relative to the Unity project root, for example
`../crate/target/wasm32v1-none/release/world.wasm`. With the Editor open,
Wasdon watches the module and its adjacent sidecar and refreshes that asset
when either changes. The Inspector shows the translation and check commands, the module’s compiled profile status, build time and errors. Assign the asset to an UdonBehaviour as usual.

In UdonSharp, hold a reference to the UdonBehaviour. For the Julia interface,
`worker.SetProgramVariable("side", 64)` sets an exported field,
`worker.SendCustomEvent("Load")` invokes an exported event, and
`(int)worker.GetProgramVariable("finished")` reads the result after `Run`.

## Examples

`Examples/` holds, for each example under the repository's `examples/`:

| File | What it is |
|---|---|
| `<name>.wasm` | the compiled WebAssembly module, imported with the project CLI |
| `<name>.udon_meta.json` | translation metadata when the module needs a sidecar |
| `<name>.asset` | a program asset referencing that module, with the same GUID as earlier releases |

`Tools > Wasdon > Create Example Objects` adds one object per example to the
open scene, wired up and ready to enter Play mode or build:

| Example | In the scene | Interaction |
|---|---|---|
| `pi` | a text panel filling with digits of π, four per frame | interact to restart |
| `mandelbrot` | a quad; the set renders two rows per frame | interact to zoom in |
| `image-codec` | a quad; QOI pictures decode onto it, are re-encoded and compared | interact for the next picture |
| `ragdoll` | sixteen joint spheres and a line renderer: a figure that walks about | interact to knock it over |
| `blockfall` | a quad showing the well, a score line, five UI buttons | the buttons; synced for everyone in the instance |
| Julia Gallery | one image, source view and program statistics per language, alongside UdonSharp | interact for the next preset, animate, resize, reset or benchmark |
| Linux Boot | live Linux WASM console output on a panel | prepare the kernel locally to enable Start and Reload. Both are network events. |
| Sort Benchmark | three animated bar charts and timings for Rust, Zig and UdonSharp | Visualize, Benchmark and Reset run locally |
| Grid Benchmarks | live images and elapsed times for Zig, Rust and UdonSharp on each panel | Visualize steps the workers, Benchmark measures full runs, Reset restores the input |

The other examples have assets too, without scene objects of their own:
`wasm-bench` and `wasi-hello` only log (put them on any UdonBehaviour and
read the console); `bench-zig` runs a workload for each of the custom
events `Fib`, `Mandel`, `Str`, `Tak` and `Ack`; `udon-orbit` needs an object to orbit and
a prefab to clone (see the comments in `examples/udon-orbit/main.zig`).

### Linux Boot

**Tools → Wasdon → Prepare Linux Boot Example** downloads the tested
`vmlinux.wasm`, verifies SHA-256
`3fa6b28252b0d72c826991a8e2e95a9919a9e8ea46d2d38a6d28b91011353d39`,
and runs the installed CLI to generate `Assets/Wasdon Generated/linux-boot.uasm.txt`
and its program asset. The menu connects existing Linux panels in the open
scenes. **Create Example Objects** also offers preparation when the kernel
is missing. Choose **Later** to leave a panel with instructions and disabled
buttons. For offline use, point `WASDON_LINUX_WASM` at the same verified
image before starting Unity. The kernel and generated assembly stay local.

**Start** boots an idle console and **Reload** restarts it at any point.
The button starts the local request immediately and broadcasts the command
to other clients once the network object is ready. The panel shows when
it is waiting for the local kernel and counts boot steps while the
console initializes. The first kernel line appears late in the boot.
The panel then streams the console up to the first task switch. A late
joiner starts in the ready state until the next command. The kernel
allocates about 512 MiB of guest memory per client.
The generated program is large and is built locally.

### Julia gallery

**Tools → Wasdon → Create Julia Gallery** discovers the package's
`Examples/Julia/julia-<id>.asset` lanes. Each ships a compiled `.wasm` and a
`.source.txt` file. The gallery displays the lane's escape-count image,
scrollable source, EXTERN instruction count and heap size. The reference
and UdonSharp baseline implement the same integer kernel. Pick one of five
presets, or interact with a lane image to cycle them. Select **64**, **128**
or **256** pixels per side. **Animate** moves the complex parameter around a
circle, rendering a band of rows per frame through `Step`.

**Benchmark** measures each lane's `Load` and `Run` together using Stopwatch.
Each lane gets a warm-up and nine timed renders. The displayed ratio is the
UdonSharp median divided by the lane median. Pixel comparison, texture
upload and UI updates happen outside the timer. **Reset** restores the
initial size and first preset.

To change a lane, select its `julia-<id>.asset` in the package and choose
**Create editable Julia lane from installed pack…**. With that pack
installed, Unity stages its `conformance/julia` sources and fresh bindings
in `Assets/Wasdon Generated/Julia/<id>/`. Select Debug or Release on the new
`Program.asset`. Newly created galleries use that local program. Existing
galleries can use it by assigning it to the lane's UdonBehaviour.

### Sort Benchmark

Set **Sample Size** on the scene's `WasdonSortBenchmark` component
(2–65,536, default 511). **Visualize** runs one merge pass per lane at
each **Pass Interval** and plots 48 equally spaced positions from the
actual output. Each lane displays the accumulated time spent in its
`Step` events. It then starts the full benchmark. **Benchmark** starts
the full-sort trials immediately. Each implementation sorts the same
input after a warm-up. The panel checks every byte against a reference,
displays each sample as it completes, and reports the median of nine
runs and the ratio to the fastest median.
Input preparation, array transfers, validation and UI updates are outside
the measured event. The UdonSharp program is built from
[`UdonSharpMergeSort.cs`](Examples/UdonSharp/UdonSharpMergeSort.cs) by the Unity editor.

### Grid benchmarks

`Tools > Wasdon > Create Grid Benchmarks` creates panels at 256, 512 or
1,024 cells per side. The largest setting has 1,048,576 output cells per
worker. Each panel operates independently.

| Panel | What the image shows |
|---|---|
| Julia set | Escape iteration of each pixel for `z² − 0.75 + 0.125i`, up to 64 iterations. Each step completes eight rows. |
| Prime sieve | Odd candidates arranged in an outward square spiral. Gold points survive the factors processed so far. The largest grid tests odd numbers through 2,097,151. |
| Manhattan distance | Distance to the nearest of 24 seeded points, capped at 255. The Zig and Rust workers first resolve the occupied columns. The UdonSharp worker sweeps the raster forward and backward. |

**Visualize** updates point-sampled images from the workers'
current output each frame and then starts the trials. **Benchmark** starts
the trials directly. Every lane receives the same starting bytes before
every run. The controller clocks the full `Run` event through 512 × 512.
At 1,024 × 1,024 all lanes accumulate timed `Step` events across frames
to fit the SDK's per-event time limit. It checks every output byte against
a reference baked by the editor and shows the median of nine
trials after a warm-up. A ratio above 1 means the Wasdon worker finished
faster. Previously saved two-lane panels continue to run their original
workers. Create a new panel from the menu for the three-way comparison.
The [measurement record](../../docs/benchmarks.md#large-grid-benchmarks)
describes the implementations and includes the batch command.

Notes:

- Each program's Inspector fields (digits, rows per frame, seed, …) are
  described at the top of its `examples/<name>/main.zig`.
- `blockfall` needs its UdonBehaviour's *Synchronization* set to **Manual**;
  the menu command does that.
- The textures are created at run time (RGBA32, no mipmaps, point filtered),
  so no texture assets are involved.

## Regenerating the examples

The WebAssembly examples were built with Zig 0.16.0 and Rust 1.94.0. The
UdonSharp sources were checked with Unity 2022.3.22f1 and Worlds SDK 3.10.6.
From the repository root, with Zig 0.16.0 on `PATH`:

```sh
rustup toolchain install 1.94.0
rustup target add --toolchain 1.94.0 wasm32v1-none wasm32-wasip1
RUSTUP_TOOLCHAIN=1.94.0 zig build unity -Drust -Doptimize=ReleaseFast
RUSTUP_TOOLCHAIN=1.94.0 zig build test -Drust -Doptimize=ReleaseFast
```

Add `-Dlinux=/path/to/vmlinux.wasm` to both commands to generate and test
Linux using the image with the SHA-256 listed in
[`examples/linux/`](../../examples/linux/#reproducing-it).
The first Unity import assembles the Linux program. Unity stores the
resulting SDK program and reuses it when the source file is unchanged.

To generate Julia lanes, run `zig build unity -Dlangpacks=all` or select
IDs with `zig build unity -Dlangpacks=c,cpp,rust`. Both commands discover
packs in `sdk/packs` and `examples/langpacks`. Include extra packs
with `-Dlangpack-dirs=/path/to/pack` (a pack directory, a directory
of packs, or a comma-separated list). The step stages each pack's
`conformance/julia`, generates fresh bindings and executes the checked Udon
program against the reference pixels before writing its assets. The base
`zig build unity` always regenerates the reference lane. Pass the same pack flags to
`zig build test` to compare the packaged binaries, sidecars and display sources
against a fresh build.
