# Benchmarks and optimization log

This file records Unity SDK wall-clock timings and the output of successive
translator versions. The Unity benchmarks below include their measurement
conditions. Reproduce static sizes and emulator instruction counts with
`zig build stats` as described in “How the numbers are produced” at the end.

## Reference types and mutable tables

The following fixture scenarios include one-time initialization. The earlier
measurements use commit `11fd562` and the same Zig 0.16.0 toolchain and node
catalog. Table initialization now allocates per-table storage, and a dynamic
call checks its structural signature after loading the trampoline address.

| Example | Heap slots, before → after | Code bytes, before → after | Executed instructions, before → after | Executed externs, before → after |
|---|---:|---:|---:|---:|
| `wasm-bench` | 694 → 700 | 77,252 → 77,504 | 36,870 → 36,888 | 6,952 → 6,956 |
| `image-codec` | 289 → 299 | 23,840 → 24,124 | 1,605,780 → 1,605,810 | 359,163 → 359,170 |
| `wasi-hello` | 1,548 → 1,552 | 260,872 → 261,500 | 41,403 → 41,421 | 7,537 → 7,541 |

## Language packs: the conformance Julia kernel

Every language pack must implement the same integer Julia-set kernel
(`sdk/conformance/reference/julia.zig`: 64 × 64 pixels, Q12 fixed point,
32 iterations, FNV-1a checksum `0xb24c8a2f` in every language), so the
executed Udon instructions of its `SelfTest` event compare languages and
compilers directly. `wasdon language conformance <pack>` reports them in the
`julia` case. Each pack was written by an agent in an isolated directory
that could read only the `wasdon-add-new-wasm-language` skill and the CLI.

| Pack | Written by | Compiler, release profile | Instructions | EXTERNs | Heap slots | Code bytes |
|---|---|---|---:|---:|---:|---:|
| Zig reference (bare ABI) | hand-written | Zig 0.16.0 `-OReleaseSmall` | 2,782,187 | 639,576 | 168 | 6,276 |
| Swift (example) | Antigravity, Gemini 4 Neon (medium) | Embedded Swift 6.4.3 `wasm32-unknown-none-wasm` `-O` | 2,264,423 | 516,052 | 208 | 13,500 |
| Rust (bundled) | Codex (medium) | Cargo, rustc 1.94.0 `wasm32v1-none` `--release` | 2,279,320 | 523,107 | 201 | 12,360 |
| C++ (example) | Codex (medium) | `zig c++` C++20 `-Oz` | 2,315,165 | 530,281 | 148 | 6,744 |
| C (bundled) | Claude Sonnet (medium) | `zig cc` C11 `-Oz` | 2,734,665 | 635,153 | 150 | 6,648 |
| Zig (bundled) | Codex (medium) | Zig 0.16.0 `-OReleaseSmall` | 2,782,187 | 639,577 | 171 | 6,320 |
| Go (example) | Antigravity, Gemini 4 Neon (medium) | TinyGo 0.44 `-opt=z`, Binaryen `wasm-opt` | 2,386,787 | 538,713 | 196 | 7,688 |
| Faust (example) | Antigravity, Gemini 4 Neon (medium) | Faust 2.81.2 → C, `zig cc -O2` | 2,785,271 | 648,210 | 206 | 12,940 |

With interface 2, the Rust and Zig packs execute the same Julia instruction
counts as interface 1. Rebuilding the interface-1 Rust source and bindings
with the pinned Cargo release profile also gives 201 heap slots and 12,360
code bytes.

In Unity 2022.3 (median of nine timed `Load` + `Run` at 64 × 64) the
Rust lane took 53.36 ms, C++ 57.24 ms, the UdonSharp version of the same
kernel 57.82 ms, Faust 66.67 ms, C 67.79 ms and Zig 70.92 ms
(`Tools → Wasdon → Create Julia Gallery`). The Swift, Rust and C++ packs
execute about 18 % fewer instructions than the Zig reference for the same
kernel; the reason has not been measured per
extern yet (`wasdon run … --profile` on the `julia` program shows it).
The Faust kernel is a stateful iterator written with Faust's recursion
operator and called per iteration from the C harness, and lands within
0.2 % of the Zig reference.

## Large grid benchmarks

Three Unity panels compare Wasdon-translated Zig and Rust workers with a
worker compiled by the SDK's UdonSharp compiler. Each must produce the same
byte at every grid position. The editor bakes an independent reference before
Play Mode. Only the controller receives it.

![Julia escape times, an odd-number prime spiral and a Manhattan distance field](grid-benchmark-preview.png)

The three textures above come from the Wasdon panels after their final
visual step at 512 × 512. Each shows 127 × 127 sampled output positions.

| Workload | Wasdon implementation | UdonSharp implementation | Reference |
|---|---|---|---|
| Julia escape-time image | Four iterations per loop, with an escape test at each iteration. On power-of-two grids, opposite pixels have exactly negated coordinates and share the same orbit after one step. | Iterate each pixel in `double` up to the same 64-step cap. | Direct complex quadratic recurrence at each pixel centre. |
| Odd-only prime sieve | Seed the periodic multiples of 3, 5 and 7 with a 105-word wheel. For each subsequent prime, Zig skips multipliers divisible by 3. Rust strikes the eight residues coprime to 30 per block. | Odd-only Eratosthenes sieve, striding from each prime's square. | Trial division for each odd integer. |
| Manhattan distance field | Locate occupied columns in the input mask, compute their vertical distances and fill the gaps with clipped horizontal ramps. The search and ramp generation are timed. | Two raster sweeps using `System.Math.Min` to relax the horizontal and vertical neighbours. | For each cell, take the minimum Manhattan distance to the 24 seeded points, capped at 255. |

### Unity Play Mode timings

These runs used Unity Editor 2022.3.22f1 with Worlds SDK 3.10.6 on
macOS 27.2.1 (arm64), in batch mode with graphics disabled. Each time is
the median of nine runs after one warm-up. Speedup divides the UdonSharp
median by the corresponding Wasdon median. A paired win means the Wasdon
worker finished faster than UdonSharp in the same round. The three workers
take turns running first. The ratios compare the implementations described
above on the same input. [Raw samples in milliseconds](../examples/grid-bench/measurements.csv)

| Grid | Workload | Zig (ms) | Rust (ms) | UdonSharp (ms) | U# / Zig | U# / Rust | Paired wins (Zig, Rust) |
|---|---|---:|---:|---:|---:|---:|---|
| 256 × 256 | Julia set | 319.407 | 311.315 | 687.128 | 2.15× | 2.21× | 9/9, 9/9 |
| 256 × 256 | Prime sieve | 17.665 | 19.641 | 21.673 | 1.23× | 1.10× | 9/9, 7/9 |
| 256 × 256 | Manhattan distance | 67.309 | 70.454 | 115.245 | 1.71× | 1.64× | 9/9, 9/9 |
| 512 × 512 | Julia set | 1,341.271 | 1,325.889 | 2,899.829 | 2.16× | 2.19× | 9/9, 9/9 |
| 512 × 512 | Prime sieve | 76.485 | 86.337 | 100.868 | 1.32× | 1.17× | 9/9, 8/9 |
| 512 × 512 | Manhattan distance | 172.286 | 195.857 | 459.948 | 2.67× | 2.35× | 9/9, 9/9 |
| 1,024 × 1,024 | Julia set | 5,672.041 | 5,631.201 | 12,314.300 | 2.17× | 2.19× | 9/9, 9/9 |
| 1,024 × 1,024 | Prime sieve | 380.096 | 401.861 | 473.087 | 1.24× | 1.18× | 9/9, 9/9 |
| 1,024 × 1,024 | Manhattan distance | 497.137 | 574.798 | 2,089.606 | 4.20× | 3.64× | 9/9, 9/9 |

Both Wasdon workers beat UdonSharp on all nine medians. Zig won all 81
paired rounds and Rust won 78. Rust's three slower rounds were in the
sieve. Rust had the lowest Julia median at all three sizes. Zig led on
the sieve and distance field at each size.

### Earlier measurements

The initial Zig and UdonSharp implementations both used per-pixel Julia
iteration, a plain odd-only sieve and two raster sweeps. At 256 × 256 their
respective medians were **926.435 / 802.187 ms**, **46.939 / 25.205 ms** and
**226.406 / 133.741 ms**. The table below records the optimized Zig
implementation and the same UdonSharp kernels before the Rust lane was added.

| Grid | Workload | Wasdon median (ms) | UdonSharp median (ms) | Speedup | Wins |
|---|---|---:|---:|---:|---:|
| 256 × 256 | Julia set | 362.757 | 795.019 | 2.19× | 9/9 |
| 256 × 256 | Prime sieve | 20.338 | 24.331 | 1.20× | 9/9 |
| 256 × 256 | Manhattan distance | 77.018 | 132.769 | 1.72× | 9/9 |
| 512 × 512 | Julia set | 1,472.692 | 3,521.752 | 2.39× | 9/9 |
| 512 × 512 | Prime sieve | 85.387 | 103.835 | 1.22× | 9/9 |
| 512 × 512 | Manhattan distance | 178.243 | 517.063 | 2.90× | 9/9 |
| 1,024 × 1,024 | Julia set | 5,683.250 | 12,387.657 | 2.18× | 9/9 |
| 1,024 × 1,024 | Prime sieve | 347.768 | 442.823 | 1.27× | 9/9 |
| 1,024 × 1,024 | Manhattan distance | 474.780 | 2,030.843 | 4.28× | 9/9 |

The initial Rust port used Zig's marking stride in the sieve. At 256 × 256
it took 31.747 ms against 27.993 ms for UdonSharp (0.88×). Skipping
multipliers divisible by 3 or 5 reduced redundant writes. The resulting ratio
was 1.10×. The CSV labels the first two-worker comparisons `initial` and
`optimized`, the Rust pilot `rust-initial`, and the final comparison `three-way`.

### What each run measures

The SDK's real-time clock surrounds a single complete `Run` event
through 512 × 512. At 1,024 × 1,024
the UdonSharp Julia event exceeded the SDK's 10-second execution limit.
For all three workloads above 512 cells per side, all lanes sum the time
around individual `Step` events over the full input. Each visual and timed
step processes up to eight rows, columns or odd factors. Input reset, frame
waits, progress queries, array transfers, drawing and byte-for-byte validation
are outside the intervals. The batch runner also checks that each displayed
texture reflects its live worker output. The Wasm call-graph test verifies
that `Run` and `Step` in both producers call only guest code and use scalar
memory operations. Udon executes the resulting instructions using its VM
primitives.

The emulator's 31 × 31 Julia fixture exercises initialization, a visual
step, completion and readback. Reproduce these counts with `zig build stats -Drust`.

| Worker | Wasm bytes | Udon heap slots | Executed VM instructions | Executed externs |
|---|---:|---:|---:|---:|
| Zig | 32,448 | 255 | 543,841 | 125,554 |
| Rust | 8,682 | 294 | 545,067 | 122,265 |

To reproduce, install the Wasdon Worlds SDK VPM package in a Worlds project
with UdonSharp and accept the matching CLI install. The Editor imports the
packaged WebAssembly programs. Run in a closed project with Unity 2022.3.22f1
and Worlds SDK 3.10.6. Each `WASDON_GRID` log entry lists the nine times
in measurement order and their median. The optional `-wasdonRequireFaster`
returns exit code 2 if any Wasdon median is greater than or equal to its
UdonSharp counterpart.

```sh
"$UNITY" -batchmode -nographics -burst-disable-compilation \
  -projectPath "$PROJECT" -executeMethod Wasdon.WasdonGridBenchmarkBatch.Run \
  -wasdonGridSize 512 -wasdonRequireFaster -logFile "$PWD/grid-512.log"
```

## Unity sort benchmark

The Unity sort benchmark runs the same stable bottom-up merge sort in
Rust, Zig and UdonSharp. It draws 48 positions from each merge pass and
measures a separate full sort of 511 values by default with a warm-up
and nine measured trials per implementation. Unity's real-time clock
surrounds the `Sort` event. Array transfers, drawing and the reference
comparison are outside that interval. These elapsed times measure
the Udon SDK's execution on the local client.

The scene's Sample Size accepts 2 through 65,536 values. Visualize uses
the same input and validates the final pass before beginning the full
sort trials. Pass timings exclude drawing and the delay between frames.

Unity Editor 2022.3.22f1, Worlds SDK 3.10.6, macOS, Play Mode in batch
mode. Each row is a separate run of the scene's 511-byte benchmark.
`EXTERN` counts are from `zig build stats -Drust` for the 11-byte fixture
(`Load,Step,Read,Sort,Read`).

| Translation | Rust median | Zig median | UdonSharp median | Fixture EXTERNs (Rust / Zig) |
|---|---:|---:|---:|---:|
| Before byte-local lowering | 8.218 ms | 7.824 ms | 5.223 ms | 949 / 924 |
| Preserve byte locals through comparisons and stores | 7.657 ms | 7.609 ms | 6.359 ms | 814 / 789 |
| 65,536-byte capacity, same 511-byte sample | 6.655 ms | 6.311 ms | 5.427 ms | 814 / 789 |
| Eliminate the countdown and rebase induction variables | 5.152 ms | 4.650 ms | 4.959 ms | 726 / 701 |
| Carry branch predicates around loops and use guarded induction sentinels | 4.180 ms | 4.087 ms | 4.992 ms | 668 / 655 |
| Hoist invariant integer arithmetic | 4.307 ms | 4.153 ms | 5.059 ms | 646 / 633 |
| Strip-mine unit-stride equality tests | 5.012 ms | 4.710 ms | 5.967 ms | 693 / 680 |
| Unroll short counted loops and remove dead final updates | 3.714 ms | 3.736 ms | 4.964 ms | 669 / 656 |

With 8,193 elements the branch-predicate build measured 98.947 ms (Rust),
93.756 ms (Zig) and 121.555 ms (UdonSharp). With loop-invariant
hoisting, the medians were 94.567 / 91.878 / 120.262 ms. A separate
65,536-element run validated every output byte and measured 1,080.249 /
1,146.436 / 1,542.401 ms. In the emulator, hoisting also reduced executed
externs in `blockfall` (122,632 to 119,916) and `wasm-bench-alloc-rs`
(119,025 to 115,313). `wasi-hello` increased from 9,521 to 9,523.
The two sort assets each need one additional heap slot.

With strip mining, 8,193 elements took 88.892 / 87.305 / 130.560 ms.
The 11-byte fixture pays for the guards and executes more externs.
On the scene's 511-byte input, the Zig full sort went from 232,756
instructions and 45,755 externs to 222,404 and 45,326, respectively.
Its generated bytecode grew from 9,628 to 12,716 bytes.

Dispatching short trips directly into an unrolled body reduced the
511-element Zig sort to 214,514 instructions and 43,588 externs.
At 8,193 elements the medians were 83.417 / 82.927 / 123.081 ms.
This version uses 16,212 bytes of Zig bytecode.

Column meanings:

| Column | Meaning |
|---|---|
| `data` | Named variables declared in the `.data_start` section. |
| `externs` | `EXTERN` instructions in the code section (static count). |
| `uniq` | Distinct `EXTERN` signature strings. |
| `heap` | Udon heap slots the program needs: `data + uniq` (the assembler allocates one anonymous slot per distinct string literal). |
| `instr` | Instructions in the code section (static count). |
| `code bytes` | Bytecode size (4 or 8 bytes per instruction). |
| `uasm bytes` | Size of the rendered assembly text. |

## Static size

### Baseline — commit `7d44799` (per-instruction lowering, two-level `uint[]` memory)

| Example | wasm bytes | data | externs | uniq | heap | instr | code bytes | uasm bytes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `wasm-bench` (Zig) | 12493 | 2973 | 9313 | 69 | 3042 | 47944 | 371792 | 1983977 |
| `udon-orbit` (Zig) | 2589 | 870 | 554 | 42 | 912 | 2368 | 18760 | 134157 |
| `udon-orbit-rs` (Rust) | 1899 | 577 | 385 | 43 | 620 | 1692 | 13344 | 93469 |
| `wasm-bench-rs` (Rust) | 4408 | 1310 | 2234 | 53 | 1363 | 12248 | 94212 | 516959 |
| `wasm-bench-alloc-rs` (Rust) | 11041 | 2010 | 7665 | 62 | 2072 | 41441 | 319296 | 1648314 |

Observation: every example needs more than 512 heap slots, which is the heap
size the stock `UdonAssemblyProgramAsset` assembles with. This is the root of
the "heap size" failures seen in Unity (see `docs/spec_heap_size.md`).

### Redesign — same WASM binaries as the baseline

`byte[]` linear memory, lazy operand stack, Boolean comparisons, signed-domain
integers, dead function elimination, return modes, constant pool, Base64 data
segments (`docs/spec_linear_memory.md`, `docs/spec_call_return_conversion.md`,
`docs/spec_numeric_conversion.md`). The inputs are the very `.wasm` files the
baseline was measured on.

| Example | data | externs | uniq | heap | instr | code bytes | uasm bytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| `wasm-bench` (Zig) | 674 | 1863 | 50 | 724 | 10341 | 80188 | 415 k |
| `udon-orbit-rs` (Rust) | 39 | 36 | 25 | 64 | 167 | 1320 | 9 k |
| `wasm-bench-rs` (Rust) | 357 | 419 | 35 | 392 | 2825 | 21380 | 110 k |
| `wasm-bench-alloc-rs` (Rust) | 631 | 1868 | 40 | 671 | 10231 | 79412 | 395 k |

| Example | heap: before → after | instructions: before → after | uasm text: before → after |
|---|---|---|---|
| `wasm-bench` | 3042 → 724 (−76 %) | 47944 → 10341 (−78 %) | 1984 k → 415 k |
| `udon-orbit-rs` | 620 → 64 (−90 %) | 1692 → 167 (−90 %) | 93 k → 9 k |
| `wasm-bench-rs` | 1363 → 392 (−71 %) | 12248 → 2825 (−77 %) | 517 k → 110 k |
| `wasm-bench-alloc-rs` | 2072 → 671 (−68 %) | 41441 → 10231 (−75 %) | 1648 k → 395 k |

(`udon-orbit` is not in this table: its metadata bound memory-backed
variables as WASM globals, which the old translator silently accepted and the
new one rejects. The example was corrected; see the next table.)

### Examples rebuilt with bulk memory

The Zig examples are now compiled with `bulk_memory_opt`, `sign_ext`,
`nontrapping_fptoint` and `mutable_globals` (`build.zig`), so `memcpy` /
`memset` are single externs. `zig build stats -Drust`:

| Example | wasm bytes | heap | instr | externs | code bytes | uasm bytes |
|---|---:|---:|---:|---:|---:|---:|
| `wasm-bench` | 12436 | 712 | 10338 | 1870 | 80228 | 415342 |
| `udon-orbit` | 2513 | 68 | 188 | 40 | 1484 | 11129 |
| `wasm-bench-rs` | 4408 | 392 | 2825 | 419 | 21380 | 110476 |
| `wasm-bench-alloc-rs` | 11041 | 671 | 10231 | 1868 | 79412 | 395482 |
| `udon-orbit-rs` | 1899 | 64 | 167 | 36 | 1320 | 9332 |

## Dynamic cost

Executed instruction counts in the bundled Udon VM emulator
(`docs/udon_vm.md`). `EXTERN` is the expensive instruction on the real VM —
each one is a delegate call plus one typed heap access per operand — so it is
tracked separately.

Scenarios:

- bench-style examples: `_onEnable, _start, _interact ×16, _update ×10`
- orbit examples: `_onEnable, _start, _update ×100, _interact ×2`

### Baseline — commit `7d44799`

| Example | instructions | externs | `_update` instr/frame | `_update` externs/frame |
|---|---:|---:|---:|---:|
| `wasm-bench` (Zig) | 386169 | 77567 | 105 | 21 |
| `udon-orbit` (Zig) | 47972 | 10174 | 421 | 88 |
| `udon-orbit-rs` (Rust) | 34885 | 6891 | 289 | 55 |
| `wasm-bench-rs` (Rust) | 278686 | 56129 | 151 | 31 |
| `wasm-bench-alloc-rs` (Rust) | 2315494 | 417177 | 105 | 21 |

Top externs executed by `wasm-bench` at the baseline, which is where the
redesign aims first — address arithmetic for the two-level memory, and the
`BitConverter` round trips between `Int32` and `UInt32`:

| executions | signature |
|---:|---|
| 8235 | `SystemInt32.__op_Addition__…` |
| 8184 | `SystemInt32.__op_RightShift__…` |
| 7455 | `SystemInt32.__op_LogicalAnd__…` |
| 5777 | `SystemInt32.__op_LessThan__…` |
| 4340 | `SystemObjectArray.__GetValue__…` |
| 4074 | `SystemInt32.__op_LessThanOrEqual__…` |
| 4060 | `SystemUInt32.__op_LogicalAnd__…` |
| 3804 | `SystemUInt32Array.__Get__…` |
| 3248 | `SystemInt32.__op_LeftShift__…` |
| 2666 | `SystemBitConverter.__GetBytes__SystemInt32__…` |
| 2666 | `SystemBitConverter.__ToUInt32__…` |

### Redesign — same WASM binaries as the baseline

Every example's log output is byte-identical to the baseline's.

| Example | instructions | externs | vs. baseline |
|---|---:|---:|---|
| `wasm-bench` (Zig) | 74677 | 14470 | 5.2× fewer instructions, 5.4× fewer externs |
| `udon-orbit-rs` (Rust) | 6928 | 1628 | 5.0× / 4.2× |
| `wasm-bench-rs` (Rust) | 52436 | 10977 | 5.3× / 5.1× |
| `wasm-bench-alloc-rs` (Rust) | 658023 | 128574 | 3.5× / 3.2× |

Per frame, `_update` of `udon-orbit-rs` went from 289 instructions / 55
externs to 68 / 16; the bench's trivial `_update` from 105 / 21 to 22 / 4
(the remaining cost is one memory load, add, store and the init guard).

The scenario no longer starts with `_onEnable`: initialization now runs
inside whichever event comes first (`docs/spec_call_return_conversion.md`
§7), so its cost is included in `_start` below.

### Examples rebuilt with bulk memory

| Example | instructions | externs |
|---|---:|---:|
| `wasm-bench` | 47663 | 8841 |
| `udon-orbit` | 8123 | 1926 |
| `wasm-bench-rs` | 52436 | 10977 |
| `wasm-bench-alloc-rs` | 658023 | 128574 |
| `udon-orbit-rs` | 6928 | 1628 |

`wasm-bench` drops a further 36 % (74677 → 47663) from the producer flag
alone: its formatting code copies short strings with `memcpy`.

| Example | event | instr / run | externs / run |
|---|---|---:|---:|
| `wasm-bench` | `_start` | 2871 | 577 |
| `wasm-bench` | `_interact` | 2785 | 514 |
| `wasm-bench` | `_update` | 22 | 4 |
| `udon-orbit` | `_update` | 80 | 19 |
| `wasm-bench-rs` | `_interact` | 2563 | 538 |
| `wasm-bench-alloc-rs` | `_interact` | 39963 | 7804 |
| `udon-orbit-rs` | `_update` | 68 | 16 |

## Application examples — optimization log

The examples added after the redesign (`pi`, `mandelbrot`, `image-codec`,
`ragdoll`, `blockfall`) are real workloads: long loops over linear memory,
floating point, byte parsing. They are what the optimization work is
measured on from here. Each step below is one change to the translator or to
an example; the tables give every example's numbers after that step, so any
row can be compared with any other.

Scenarios (`test/fixtures.zig`):

| Example | Scenario | What it covers |
|---|---|---|
| `pi` | `_start`, 30 frames | 100 digits: 25 spigot steps |
| `mandelbrot` | `_start`, 33 frames, `_interact`, 33 frames | two 64x64 views at 96 iterations, uploaded every frame |
| `image-codec` | `_start`, 50 frames, `_interact`, 50 frames | two 48x48 QOI pictures decoded, shown, re-encoded, compared |
| `ragdoll` | `_start`, 150 frames, `_interact`, 250 frames | 333 physics steps: walking, a hit, the fall, getting up |
| `blockfall` | `_start`, 610 frames, 28 button presses | a 13-trio game with clears and a chain, synced after every change |

### Step 0 — first working version

Every example translated and ran correctly on the first translator build it
was tried on; the only gap found was in metadata validation (a field of
type `VRCUdonUdonBehaviour` was rejected — `docs/udon_specs.md` §4.6).

Static size:

| Example | wasm bytes | heap | instr | externs | code bytes | uasm bytes |
|---|---:|---:|---:|---:|---:|---:|
| `wasm-bench` | 12436 | 712 | 10338 | 1870 | 80228 | 415374 |
| `udon-orbit` | 2513 | 68 | 188 | 40 | 1484 | 11160 |
| `pi` | 1468 | 103 | 638 | 125 | 5020 | 28129 |
| `mandelbrot` | 3491 | 212 | 1028 | 205 | 8064 | 47864 |
| `image-codec` | 17564 | 276 | 3147 | 617 | 24712 | 146204 |
| `ragdoll` | 6055 | 292 | 2783 | 562 | 21900 | 120585 |
| `blockfall` | 8059 | 376 | 4297 | 871 | 33804 | 174393 |
| `wasm-bench-rs` | 4408 | 392 | 2825 | 419 | 21380 | 110508 |
| `wasm-bench-alloc-rs` | 11041 | 671 | 10231 | 1868 | 79412 | 395514 |
| `udon-orbit-rs` | 1899 | 64 | 167 | 36 | 1320 | 9363 |

Every program fits the stock 512-slot heap except the two that carry a
formatting library (`wasm-bench`, `wasm-bench-alloc-rs`).

Executed by the scenario:

| Example | instructions | externs |
|---|---:|---:|
| `wasm-bench` | 47663 | 8841 |
| `udon-orbit` | 8123 | 1926 |
| `pi` | 317171 | 65624 |
| `mandelbrot` | 4256741 | 889572 |
| `image-codec` | 1781857 | 381012 |
| `ragdoll` | 10710170 | 2500108 |
| `blockfall` | 884123 | 186976 |
| `wasm-bench-rs` | 52436 | 10977 |
| `wasm-bench-alloc-rs` | 658023 | 128574 |
| `udon-orbit-rs` | 6928 | 1628 |

Per event (average over the scenario):

| Example | event | runs | instr / run | externs / run |
|---|---|---:|---:|---:|
| `pi` | `_start` | 1 | 11758 | 2489 |
| `pi` | `_update` | 30 | 10180 | 2104 |
| `mandelbrot` | `_start` | 1 | 11846 | 2455 |
| `mandelbrot` | `_update` | 66 | 64315 | 13440 |
| `image-codec` | `_update` | 100 | 17810 | 3808 |
| `ragdoll` | `_start` | 1 | 6356 | 1391 |
| `ragdoll` | `_update` | 400 | 26755 | 6245 |
| `ragdoll` | `_interact` | 1 | 1670 | 376 |
| `blockfall` | `_start` | 1 | 9722 | 2068 |
| `blockfall` | `_update` | 610 | 1011 | 213 |
| `blockfall` | `MoveLeft` | 7 | 6458 | 1363 |
| `blockfall` | `Rotate` | 4 | 9252 | 1966 |
| `blockfall` | `Drop` | 11 | 11846 | 2546 |

### Steps 1–3 — translator: branches, derived values, pending loads

Executed externs after each step (the scenario and the WASM are unchanged,
so every difference is the translator's):

| Example | step 0 | 1: two-jump branches | 2: derived-value cache | 3: pending loads |
|---|---:|---:|---:|---:|
| `wasm-bench` | 8841 | 8841 | 8750 | 8649 |
| `udon-orbit` | 1926 | 1926 | 1926 | 1926 |
| `pi` | 65624 | 65624 | 65624 | 65314 |
| `mandelbrot` | 889572 | 875148 | 875148 | 858749 |
| `image-codec` | 381012 | 381012 | 381012 | 380033 |
| `ragdoll` | 2500108 | 2459407 | 2411455 | 2355818 |
| `blockfall` | 186976 | 186366 | 186196 | 164988 |
| `wasm-bench-rs` | 10977 | 10977 | 10975 | 8810 |
| `wasm-bench-alloc-rs` | 128574 | 128574 | 127864 | 118484 |
| `udon-orbit-rs` | 1628 | 1628 | 1628 | 1628 |

Executed instructions:

| Example | step 0 | step 1 | step 2 | step 3 |
|---|---:|---:|---:|---:|
| `wasm-bench` | 47663 | 47663 | 47299 | 46922 |
| `pi` | 317171 | 317171 | 317171 | 316040 |
| `mandelbrot` | 4256741 | 4215879 | 4215879 | 4150286 |
| `image-codec` | 1781857 | 1781857 | 1781857 | 1778764 |
| `ragdoll` | 10710170 | 10602597 | 10410789 | 10243874 |
| `blockfall` | 884123 | 882598 | 881918 | 808892 |
| `wasm-bench-rs` | 52436 | 52436 | 52428 | 44461 |
| `wasm-bench-alloc-rs` | 658023 | 658023 | 655183 | 618262 |

Heap slots after step 3: `wasm-bench` 711, `pi` 102, `mandelbrot` 205,
`image-codec` 288, `ragdoll` 301, `blockfall` 383, `wasm-bench-rs` 389,
`wasm-bench-alloc-rs` 672 (the derived-value cache adds up to 8 shared
slots, byte constants one each).

1. **Two-jump branches.** `br_if` / `if` / `select` on a condition whose
   Boolean has the wrong sense and cannot be swapped for the opposite
   comparison (float `<`, `<=`, …: not invertible because of NaN) used to
   negate the Boolean with an extern. It is now `JUMP_IF_FALSE` over a
   `JUMP`: two cheap instructions on one path, one on the other, no extern.
2. **Derived-value cache.** `local + offset` (the address of a field) and
   `local ^ 0x80000000` (the operand of an unsigned comparison) are kept in
   eight shared slots while the local is unchanged, so a load and a store of
   the same field, or several unsigned comparisons of the same local,
   compute the value once (`docs/spec_linear_memory.md` §5).
3. **Pending loads.** A load is not emitted until its value is needed.
   A value loaded only to be stored becomes one `Buffer.BlockCopy` within
   memory (3–4 externs → 1); a byte tested for zero is one
   `BitConverter.ToBoolean`; a byte combined with another byte or a small
   constant uses the `SystemByte` operators, which return `Int32` and so
   absorb the conversion (`docs/spec_linear_memory.md` §3).

The profile at step 0 showed where the rest goes — address arithmetic
(`Int32` addition is 25–30 % of all externs in every example), the two
externs of each store, and the arithmetic itself:

| `ragdoll`, step 0 | executions |
|---|---:|
| `SystemInt32.__op_Addition__` | 640688 |
| `SystemBitConverter.__ToSingle__` (f32 load) | 409502 |
| `SystemSingle.__op_Multiplication__` | 235416 |
| `SystemSingle.__op_Subtraction__` | 210962 |
| `SystemBuffer.__BlockCopy__` (store, 2nd half) | 207977 |
| `SystemSingleArray.__Set__` (store, 1st half) | 205813 |
| `SystemSingle.__op_Addition__` | 172425 |
| `SystemInt32.__op_Multiplication__` | 59879 |
| `SystemByteArray.__Get__` + `SystemConvert.__ToInt32__` (byte load) | 2 × 56969 |
| `SystemBoolean.__op_UnaryNegation__` | 40701 |

### Steps 4–6 — masks and signs; the examples themselves

| Example | step 3 | 4: masks, non-negative locals | 5: wider fields, index loops | 6: table-driven drawing |
|---|---:|---:|---:|---:|
| `wasm-bench` | 8649 | 8649 | 8649 | 8649 |
| `pi` | 65314 | 65314 | 65314 | 65314 |
| `mandelbrot` | 858749 | 858461 | 858461 | 858461 |
| `image-codec` | 380033 | 377887 | 374798 | 374798 |
| `ragdoll` | 2355818 | 2355817 | 2355817 | 2355817 |
| `blockfall` | 164988 | 164938 | 149486 | 122632 |
| `wasm-bench-rs` | 8810 | 8778 | 8778 | 8778 |
| `wasm-bench-alloc-rs` | 118484 | 118466 | 118466 | 118466 |

(executed externs; `udon-orbit` and `udon-orbit-rs` are unchanged at 1926
and 1628.)

4. **Translator.** `(x & m) & c` narrows the constant of the first `&`
   instead of emitting a second — which is what `(x >>> k) & c` turns into,
   since the logical shift is an arithmetic shift and a mask. A local
   assigned a value known to be non-negative (a byte load, a masked value,
   a comparison) keeps that knowledge until the next label, so shifting or
   comparing it unsigned needs no mask or sign flip. Small effect on these
   programs: the patterns are in code that runs rarely.
5. **Examples.** `blockfall`'s state used `i8`/`u8` fields and iterated
   arrays by value (`for (g.dx, g.dy) |dx, dy|`), which in Zig copies the
   arrays to the stack first. With 32-bit fields and index loops a button
   press costs 1033 externs instead of 1363. The QOI decoder now keeps the
   input slice in a local, which saves reloading the pointer after every
   store. Both are recorded in `docs/producer_guide.md` §9.
6. **Examples.** `blockfall` painted each cell through two tests and a
   palette lookup, and repainted the static divider and panel every time.
   A lookup table indexed by the cell value (flash bit included) and a
   frame drawn once bring a redraw from 1033 externs to 727.

`blockfall` over the whole log: 186976 → 122632 executed externs (−34 %);
per button press 1363 → 727; per frame while a trio falls 213 → 151.

### Steps 7–9 — recursion; against UdonSharp

`examples/bench` holds one benchmark in four programs: UdonSharp, Zig,
Rust, and Rust with `std` built for WASI (`examples/bench/README.md`). The
emulator measurements use Wasdon’s reconstruction of UdonSharp’s output for these workloads.

> [!NOTE]
> The benchmark generator models the UdonSharp emission patterns used by the sample.
> The comparison can be reproduced from the [benchmark sources and methodology](../examples/bench/README.md).

The first measurement had the translated recursion *slower* than
UdonSharp's: every local, every block-result slot and the return address
were saved around a recursive call, two externs each way per slot.

Executed externs per workload:

| | UdonSharp | Zig: before | 7: live slots, columns, Boolean locals | 8: return address on the VM stack | Rust (after 8) |
|---|---:|---:|---:|---:|---:|
| `Fib` | 251748 | 317413 | 164185 | 142294 | 164185 |
| `Mandel` | 20657 | 16920 | 16920 | 16920 | 16920 |
| `Str` | 194 | 69 | 69 | 69 | 69 |
| total | 272599 | 334402 | 181174 | 159283 | 181174 |
| instructions | 1438788 | 1603224 | 1001255 | 913692 | 951694 |

7. **Frames.** A liveness pass finds, for every call, the locals read
   again before they are overwritten; only those are saved. The recursion
   stack is stored by column (`__frame{k}[depth]`), so a slot costs one
   extern to save and one to restore, plus one counter update each way.
   A local that only ever holds a condition is declared `SystemBoolean`,
   which removes a conversion at its store and a comparison at its test —
   here the loop condition LLVM computes before the last statements of the
   loop body. `Fib`: 27 externs per iteration → 14.
8. **Return addresses.** A recursive function's callers `PUSH` the return
   address and leave it on the VM stack; the function pops it to return, as
   UdonSharp's methods do. The address no longer needs a slot, so it no
   longer needs saving: 14 → 12.
9. **WASI.** `wasi_snapshot_preview1` imports are linked in as functions
   written in WebAssembly (`docs/spec_wasi_preview_1.md`). The Rust `std`
   program `examples/bench/wasi-rs` — `println!`, `String`, `Instant` — runs
   185933 externs for all three workloads and their output, and Zig's
   `examples/wasi-hello` 15437.

Effect of steps 7–8 on the other examples (executed externs): `wasm-bench`
8649 → 8122, `wasm-bench-rs` 8778 → 8251, the rest unchanged (no
recursion, no condition locals in hot code).

All examples after step 9 (`zig build stats -Drust`):

| Example | heap | instr | externs | executed instr | executed externs |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 711 | 10171 | 1829 | 44813 | 8122 |
| `udon-orbit` | 68 | 188 | 40 | 8123 | 1926 |
| `pi` | 102 | 621 | 120 | 316040 | 65314 |
| `mandelbrot` | 205 | 974 | 190 | 4149134 | 858461 |
| `image-codec` | 288 | 3097 | 603 | 1757824 | 374798 |
| `ragdoll` | 301 | 2733 | 546 | 10243870 | 2355817 |
| `blockfall` | 358 | 3154 | 574 | 595429 | 122632 |
| `wasi-hello` | 1923 | 34405 | 6286 | 79584 | 15437 |
| `bench-usharp` (UdonSharp) | 86 | 332 | 57 | 1438788 | 272599 |
| `bench-zig` | 113 | 1751 | 338 | 913692 | 159283 |
| `bench-rs` | 113 | 1755 | 341 | 951694 | 181174 |
| `bench-wasi-rs` | 2480 | 59574 | 11404 | 976631 | 185933 |
| `wasm-bench-rs` | 388 | 2741 | 398 | 42224 | 8251 |
| `wasm-bench-alloc-rs` | 670 | 9458 | 1659 | 618190 | 118466 |
| `udon-orbit-rs` | 64 | 167 | 36 | 6928 | 1628 |

Against the very first baseline (commit `7d44799`), on the examples that
existed then: `wasm-bench` 77567 → 8122 executed externs (9.6×),
`wasm-bench-rs` 56129 → 8251 (6.8×), `wasm-bench-alloc-rs` 417177 → 118466
(3.5×), `udon-orbit-rs` 6891 → 1628 (4.2×); heap 3042 → 711, 1363 → 388,
2072 → 670, 620 → 64.

### Step 10 — an interpreter; `br_table` as an indexed jump

`examples/rhai-bench` is the Rhai scripting engine (Rust `std`, WASI)
interpreting the benchmark's three workloads from source: 1 105 170 bytes
of WebAssembly, 3 360 functions. It is built and measured with `-Drhai`.

Getting it to run at all took three fixes to the lowering (a local read
before a re-entrant call and consumed after it was not saved; code emitted
on the taken path of a value-carrying `br_if` changed the operand stack for
both paths; `p = p.next` left a stale `p + offset` in the derived-value
cache). None of them changes the numbers of the other examples.

Its extern profile then showed 12.6 million `Int32 ==`: `br_table` was a
chain of equality tests, `i + 1` externs for case `i`, and an interpreter
is made of `match`es. With five or more cases it is now a bounds test and
a `uint[]` of code addresses indexed by the operand
(`docs/spec_call_return_conversion.md` §5) — two or three externs for any
case.

| Example | executed externs before | after | static externs before | after | heap before | after |
|---|---:|---:|---:|---:|---:|---:|
| `rhai-bench-rs` | 115361081 | 109765017 | 212914 | 211912 | 56183 | 56412 |
| `wasm-bench` | 8122 | 8037 | 1829 | 1820 | 711 | 716 |
| `wasm-bench-rs` | 8251 | 8211 | 398 | 398 | 388 | 395 |
| `wasm-bench-alloc-rs` | 118466 | 118426 | 1659 | 1659 | 670 | 677 |
| `wasi-hello` | 15437 | 15438 | 6286 | 6240 | 1923 | 1968 |
| `bench-wasi-rs` | 185933 | 185936 | 11404 | 11374 | 2480 | 2485 |

The two WASI programs gain one to three externs: their tables are set up
at startup (two externs each) and the formatting code that owns them runs
only a few times. The other examples have no `br_table` with five cases
and are unchanged. Each table costs one heap slot and, at most, two
constants.

What the interpreter spends its 110 million externs on, after the change
(`zig build stats -Drhai -- --profile rhai-bench-rs`): 29.0 M `Int32 +`
(addresses and the shadow stack pointer), 10.5 M `ToInt32` loads, 9.1 M
`BlockCopy` (stores and copies), 12.7 M frame saves and restores, 5.6 M
`Int32Array.Set` (the first half of a non-constant store).

For scale: the same workloads compiled ahead of time (`bench-wasi-rs`)
run 185 936 externs — interpretation costs about 590×. And translated with
every switchable optimization off (`translate --without liveness,
stack_return,bool_locals,pending_loads,memory_copies,byte_operators,
derived,masks,jump_tables`) the interpreter runs 146 642 543 externs and
787 262 061 instructions: on this program the optimizations of steps 1–10
that can be switched off are worth a quarter of the externs.

**mruby** (`examples/mruby-bench`, `-Dmruby`) is the same experiment in C:
mruby 3.3.0 built with `zig cc` for `wasm32-wasi`, running the workloads
from Ruby bytecode. It translated, passed the checker and printed the
right results at the first attempt — after the three fixes above. Its
bytecode dispatch is one `switch` with a case per opcode, so it shows what
the indexed jump is worth:

| `mruby-bench` | executed instr | executed externs |
|---|---:|---:|
| every switchable optimization off | 184702800 | 38110485 |
| all on, `br_table` as a chain of comparisons | 164739717 | 33069048 |
| all on (step 10) | 107882591 | 23789796 |

All examples after step 10 (`zig build stats -Drust -Drhai -Dmruby`):

| Example | heap | instr | externs | executed instr | executed externs |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 716 | 10093 | 1820 | 44235 | 8037 |
| `udon-orbit` | 68 | 188 | 40 | 8123 | 1926 |
| `pi` | 102 | 621 | 120 | 316040 | 65314 |
| `mandelbrot` | 205 | 974 | 190 | 4149134 | 858461 |
| `image-codec` | 287 | 3097 | 603 | 1757824 | 374798 |
| `ragdoll` | 301 | 2733 | 546 | 10243870 | 2355817 |
| `blockfall` | 358 | 3154 | 574 | 595429 | 122632 |
| `wasi-hello` | 1968 | 33918 | 6240 | 79534 | 15438 |
| `bench-usharp` (UdonSharp) | 86 | 332 | 57 | 1438788 | 272599 |
| `bench-zig` | 113 | 1751 | 338 | 913692 | 159283 |
| `bench-rs` | 113 | 1755 | 341 | 951694 | 181174 |
| `bench-wasi-rs` | 2485 | 59337 | 11374 | 976643 | 185936 |
| `wasm-bench-rs` | 395 | 2726 | 398 | 41934 | 8211 |
| `wasm-bench-alloc-rs` | 677 | 9443 | 1659 | 617900 | 118426 |
| `udon-orbit-rs` | 64 | 167 | 36 | 6928 | 1628 |
| `rhai-bench-rs` | 56412 | 1180797 | 211912 | 624933773 | 109765017 |
| `mruby-bench` | 16707 | 498255 | 99721 | 107882591 | 23789796 |

### Step 11 — the Linux kernel

`examples/linux`: the `vmlinux.wasm` of joelseverin/linux-wasm (Linux
6.4.16), 29 966 656 bytes, 9 970 functions, 6 523 atomic instructions, 96
host imports. With atomics rewritten for one thread, the imports bound in
a sidecar and the command line given through a string field, it
translates, passes the checker, and boots in the emulator through
`start_kernel` to the first context switch, printing 33 lines of kernel
log (`zig build stats -Dlinux=<path>`):

| Example | heap | instr | externs | executed instr | executed externs |
|---|---:|---:|---:|---:|---:|
| `linux` | 127370 | 3089877 | 587249 | 249565381 | 51691377 |

The translation takes under a second and the run three, in a release
build. Where the externs go: 17.3 M `Int32 +`, 13.9 M `BlockCopy` and
12.6 M `Int32Array.Set` — the kernel clearing and initializing its page
structures a word at a time — then 2.6 M `Int32 ==` and 1.0 M `ToInt32`
loads.

The existing examples are unchanged by this step: their translations are
byte for byte what they were (the Unity assets did not need regenerating).

### Step 12 — Takeuchi and Ackermann; recursion without frames

Two workloads were added to `examples/bench`, in UdonSharp, Zig and Rust:
`Tak`, the Takeuchi function `tarai(8, 4, 0)` (12 605 calls), and `Ack`,
the Ackermann function `ack(3, 4)` (10 307 calls). The inputs were chosen
for a size like `fib(20)`'s, before anything was measured.

Their first measurement, with the translator as it was after step 11
(executed externs):

| | UdonSharp | Zig | Rust | UdonSharp ÷ Zig |
|---|---:|---:|---:|---:|
| `Fib` | 251748 | 142296 | 164186 | 1.77 |
| `Mandel` | 20657 | 16920 | 16920 | 1.22 |
| `Str` | 194 | 69 | 69 | 2.81 |
| `Tak` | 248936 | 97682 | 97682 | 2.55 |
| `Ack` | 164664 | 51292 | 51292 | 3.21 |
| total | 686199 | 308259 | 330149 | 2.23 |
| mean of the ratios | | | | 2.31 (Rust 2.26) |

What was left in the recursive ones was frames: an extern per live slot
each way and the depth counter, around every call. **Unrolling** removes
them for the first levels: a small function that calls itself gets up to
64 copies, each with slots of its own, chained so that a copy never calls
itself (`docs/spec_call_return_conversion.md` §6). After it:

| | UdonSharp | Zig | Rust | UdonSharp ÷ translated |
|---|---:|---:|---:|---:|
| `Fib` | 251748 | 76626 | 76626 | 3.29 |
| `Mandel` | 20657 | 16920 | 16920 | 1.22 |
| `Str` | 194 | 69 | 69 | 2.81 |
| `Tak` | 248936 | 22058 | 22058 | 11.29 |
| `Ack` | 164664 | 38000 | 38000 | 4.33 |
| total | 686199 | 153673 | 153673 | 4.47 |
| mean of the ratios | | | | 4.59 (geometric 3.53) |
| instructions | 3656398 | 1204697 | 1097602 | 3.04, 3.33 |

`Ack` gains least because `ack(3, 4)` recurses 123 deep and only the first
64 levels are copies. `Mandel` and `Str` are where they were: arithmetic
and `String.Concat` calls cost the same from any compiler.

What it costs, and what else it changes (`zig build stats -Drust -Drhai
-Dmruby -Dlinux=…`):

| Example | instr before | after | heap before | after | executed externs before | after |
|---|---:|---:|---:|---:|---:|---:|
| `bench-zig` | 2064 | 12084 | 146 | 1297 | 308259 | 153673 |
| `bench-rs` | 2052 | 12241 | 144 | 1356 | 330149 | 153673 |
| `bench-wasi-rs` | 59337 | 67352 | 2485 | 3128 | 185936 | 98376 |
| `wasi-hello` | 33918 | 35966 | 1968 | 2224 | 15438 | 9522 |
| `wasm-bench` | 10093 | 12141 | 716 | 972 | 8037 | 7509 |
| `wasm-bench-rs` | 2726 | 4774 | 395 | 651 | 8211 | 7683 |
| `rhai-bench-rs` | 1180797 | 1275546 | 56412 | 64093 | 109765017 | 109764969 |
| `mruby-bench` | 498255 | 498255 | 16707 | 16707 | 23789796 | 23789796 |
| `linux` | 3089877 | 3101762 | 127370 | 128092 | 51691377 | 51691337 |

The interpreters show the other side: Rhai has small self-recursive
functions that this run never takes deep, so it pays 8 % more code for
nothing. A first version without a lower bound on the number of copies
cost it 13 %; requiring that 16 copies fit (functions of at most 128
instructions) is what brought that down. The examples without recursion
are unchanged.

The UdonSharp column is the reproduced assembly
(`examples/bench/README.md`), and every number here is from the emulator.

### An experiment not adopted: every example at `ReleaseFast`

Building the Zig examples for speed instead of size, measured after step 2:
`wasm-bench` 8841 → 5809 executed externs, `blockfall` 186976 → 129305,
the numeric ones 2–5 % fewer — at 1.5–3.3× the code. The benchmark is
built that way; the others stay small, and `docs/producer_guide.md` §9a
says when the trade is worth making.

## Source size

Lines of Zig, counted with `wc -l`, at the baseline commit `7d44799` and
now.

| | baseline | now | |
|---|---:|---:|---|
| `src/translator/` | 9754 | 7512 | of which tests: 1931 now. The baseline's one 7899-line `translate.zig` held its 86 tests, which matched substrings of the output; the 36 in `tests.zig` now translate, check and execute, and 11 more test the analyses |
| `src/wasm/` | 3273 | 3467 | passive segments, atomics, the body walkers; the metadata reader went from 750 lines to 637 while gaining `imports` |
| `src/udon/` | 722 | 4450 | the baseline had the assembly writer only; now also the reader, checker, emulator and its externs |

The translator proper is 5581 lines against a baseline that — with its
tests, whose share was not measured — was 9754, and it does what the
baseline did not: WASI, threads for one thread, unrolled recursion,
liveness, module inspection, and every optimization in the log above.

### A pass for redundancy

After the features were in, the code was read once more only for what
could be removed without changing what it emits — by hand, and by a
second reader with no stake in it, whose findings were each checked
before being applied. 15 source files changed, 315 lines added, 533 removed:

- Declarations nothing used: two functions, two constants, four
  re-exports, a statistics array that was written and never read, an
  emulator option nothing set, a method of the checker's report.
- Eight hand-written walks over nested instruction bodies (in the WASI
  linker, the threads and unrolling passes, and the lowering) replaced by
  four helpers in `wasm/instruction.zig`: `forEach`, `any`, `rewrite`,
  `mapCalls`.
- The `__udon_meta` reader: fifteen functions, most of them unwrapping
  and checking one JSON type each, became one small typed reader and five
  parsers.
- Things defined twice or three times, now once: the index of a value
  type, the zero initial value of a slot type, the `BlockCopy` signature,
  "declare on first use" (seven copies), the comparison used to fold
  constants (the same six-way switch for signed and unsigned).
- Comments that had become false or sat on the wrong declaration.

The check that nothing changed: the Unity assets were regenerated and are
byte for byte what they were, the statistics table for all eighteen
examples (Rhai, mruby and the Linux kernel included) is identical, and
the 251 tests pass.

## C binding generation

End-to-end wall time on macOS arm64 for `wasdon language bindings sdk/packs/c
--output <empty directory>`, including catalog loading and all four headers:

| Generator | Externs | Seconds |
|---|---:|---:|
| Interface 1, Python C pack | 33,291 | 2.43 |
| Interface 2, compiled Mustache templates | 33,291 | 2.01 |

Both runs used the same CLI binary and Worlds SDK 3.10.6 catalog. The raw
header matched byte for byte. C Julia `SelfTest` executed 2,734,665 Udon
instructions with both packs.

## Correctness fixes and post-0.3.1 passes

Measured with `zig build stats` comparing
`v0.3.1` (`5d4db12`) against the portable defaults after adding 33-bit memory
effective-address checks, runtime `call_indirect` signature checks, typed
recursion frame columns (`frames.zig`), `i32.wrap_i64` narrowing and low-word
shadows (`narrow.zig`, `projections.zig`), native Boolean consumers, modular
add reassociation, and scalar constant byte stores:

| Example | instr before | after | heap before | after | executed instr before | after | executed externs before | after |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `wasm-bench` | 12125 | 12126 | 982 | 998 | 41356 | 41949 | 7450 | 7669 |
| `udon-orbit` | 188 | 188 | 68 | 68 | 8123 | 8123 | 1926 | 1926 |
| `pi` | 621 | 624 | 102 | 106 | 316040 | 316043 | 65314 | 65317 |
| `mandelbrot` | 974 | 983 | 206 | 208 | 4149134 | 4173722 | 858461 | 866657 |
| `image-codec` | 3092 | 3121 | 289 | 295 | 1756987 | 1776984 | 374589 | 381514 |
| `ragdoll` | 2723 | 2753 | 302 | 306 | 10240339 | 10590085 | 2354751 | 2471337 |
| `blockfall` | 3141 | 3165 | 370 | 376 | 586971 | 592125 | 119916 | 122347 |
| `sort-bench-zig` | 2051 | 2040 | 128 | 127 | 3487 | 3473 | 656 | 652 |
| `grid-bench` | 4703 | 4702 | 255 | 260 | 543841 | 543844 | 125554 | 125555 |
| `julia-reference` | 1296 | 1287 | 172 | 175 | 2662620 | 2662611 | 620769 | 620767 |
| `wasi-hello` | 35935 | 37386 | 2272 | 2331 | 49956 | 50257 | 9523 | 9618 |
| `bench-zig` | 12084 | 12084 | 1297 | 1297 | 1204697 | 1204697 | 153673 | 153673 |

Small 32-bit examples with nonzero memory immediates pay the checked
`Convert.ToUInt32` base guard needed for 33-bit WebAssembly address semantics;
typed frame columns replace boxed `SystemObjectArray` spills with typed value
arrays at the same instruction count (avoiding CLR boxing and GC allocation on
Unity's `UdonVM`), and `i64`-heavy workloads benefit further from narrowing,
low-word shadows, and the opt-in `--target-int64-xor-hash` flag.

## Standard WebAssembly suite baseline

Zig 0.16.0 built the guests at `-OReleaseSmall`. These measurements use the
portable translator defaults and count the `Run` event. All 14 results
matched the native kernels byte for byte. The [methodology](benchmark_methodology.md)
defines the workload inputs, weighting model, and baseline comparison.

| Benchmark | Wasm bytes | Heap slots | Static instr | Static EXTERNs | Code bytes | UASM bytes | Run instr | Run EXTERNs | Weighted cost |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `bench-poly-matmul` | 1158 | 90 | 364 | 69 | 2844 | 16381 | 276031 | 64609 | 724937 |
| `bench-poly-stencil` | 1079 | 82 | 293 | 54 | 2284 | 13687 | 365340 | 86098 | 994816 |
| `bench-embench-crc32` | 1997 | 70 | 237 | 45 | 1856 | 12522 | 722991 | 165895 | 1747064 |
| `bench-embench-sha256` | 7213 | 373 | 12232 | 3023 | 97764 | 493041 | 189324 | 46391 | 486106 |
| `bench-embench-fsm` | 1356 | 123 | 634 | 120 | 4948 | 26637 | 605378 | 119239 | 1427773 |
| `bench-coremark-list` | 1377 | 77 | 508 | 83 | 3920 | 20564 | 125959 | 24084 | 306490 |
| `bench-algo-sort` | 1376 | 386 | 3972 | 666 | 30488 | 148373 | 767452 | 152390 | 1951147 |
| `bench-algo-dijkstra` | 1517 | 130 | 888 | 180 | 6988 | 37068 | 479708 | 107627 | 1238351 |
| `bench-clbg-nbody` | 2275 | 171 | 993 | 198 | 7844 | 44838 | 706753 | 161911 | 1982945 |
| `bench-clbg-bintree` | 1155 | 1001 | 8745 | 1540 | 67572 | 340228 | 363065 | 66025 | 944376 |
| `bench-int64-mont` | 1205 | 127 | 507 | 98 | 3948 | 22985 | 417280 | 90123 | 978020 |
| `bench-vm-dispatch` | 1083 | 83 | 286 | 43 | 2188 | 12377 | 190164 | 36121 | 450429 |
| `bench-lz-codec` | 1702 | 116 | 791 | 141 | 6152 | 32067 | 879877 | 178381 | 2126281 |
| `bench-kmp-search` | 1434 | 97 | 532 | 100 | 4144 | 22407 | 616854 | 140200 | 1527580 |

Per-opcode execution counts for the same `Run` events.

| Benchmark | NOP | PUSH | POP | JUMP_IF_FALSE | JUMP | EXTERN | ANNOTATION | JUMP_INDIRECT | COPY |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `bench-poly-matmul` | 0 | 201353 | 0 | 4642 | 4369 | 64609 | 0 | 0 | 1058 |
| `bench-poly-stencil` | 0 | 270722 | 0 | 4242 | 4058 | 86098 | 0 | 0 | 220 |
| `bench-embench-crc32` | 0 | 516129 | 0 | 20482 | 18434 | 165895 | 0 | 0 | 2051 |
| `bench-embench-sha256` | 0 | 141471 | 0 | 703 | 681 | 46391 | 0 | 9 | 69 |
| `bench-embench-fsm` | 0 | 418109 | 0 | 34964 | 12032 | 119239 | 0 | 3072 | 17962 |
| `bench-coremark-list` | 0 | 89243 | 0 | 6037 | 2399 | 24084 | 0 | 0 | 4196 |
| `bench-algo-sort` | 0 | 545671 | 0 | 26737 | 20508 | 152390 | 0 | 3422 | 18724 |
| `bench-algo-dijkstra` | 0 | 348289 | 0 | 12359 | 4577 | 107627 | 0 | 418 | 6438 |
| `bench-clbg-nbody` | 0 | 529019 | 0 | 5608 | 4407 | 161911 | 0 | 0 | 5808 |
| `bench-clbg-bintree` | 0 | 262768 | 0 | 5098 | 6342 | 66025 | 0 | 2560 | 20272 |
| `bench-int64-mont` | 0 | 297988 | 0 | 6146 | 7682 | 90123 | 0 | 3072 | 12269 |
| `bench-vm-dispatch` | 0 | 129367 | 0 | 5354 | 4705 | 36121 | 0 | 4560 | 10057 |
| `bench-lz-codec` | 0 | 625124 | 0 | 55875 | 4771 | 178381 | 0 | 0 | 15726 |
| `bench-kmp-search` | 0 | 424600 | 0 | 32612 | 17360 | 140200 | 0 | 0 | 2082 |

The `Load` event includes first-event initialization. Each `Read` event
executed 13 instructions, including one EXTERN.

| Benchmark | Load instr | Load EXTERNs |
| --- | ---: | ---: |
| `bench-poly-matmul` | 32172 | 7239 |
| `bench-poly-stencil` | 37489 | 8649 |
| `bench-embench-crc32` | 84006 | 18438 |
| `bench-embench-sha256` | 21013 | 4612 |
| `bench-embench-fsm` | 138334 | 30741 |
| `bench-coremark-list` | 5289 | 1159 |
| `bench-algo-sort` | 8495 | 1801 |
| `bench-algo-dijkstra` | 39344 | 8328 |
| `bench-clbg-nbody` | 613 | 129 |
| `bench-clbg-bintree` | 52 | 12 |
| `bench-int64-mont` | 34393 | 8211 |
| `bench-vm-dispatch` | 1643 | 347 |
| `bench-lz-codec` | 103602 | 21384 |
| `bench-kmp-search` | 93029 | 20664 |

## Forward dataflow and address guards

Across 35 workloads, the geometric mean for weighted Udon instruction cost
improved by **1.0104×**. The ratios below divide the baseline count by the
optimized count and weight each workload equally. They describe deterministic
emulator work. Unity frame times require a separate measurement.

The baseline is `c3d5aa0`. The paired builds use Zig 0.16.0, the portable
Int64 contract, and the same compiled guest files, catalog and event scenarios.
The 27 default rows match the original baseline snapshot. The extended suite
adds seven Rust examples and the Rhai interpreter. The last row isolates
the dataflow pass with both builds using the corrected translator.

| Comparison | Instructions | EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| Standard kernels (14) | 1.0119× | 1.0167× | 1.0125× | 1.0077× | 1.0107× |
| Default suite (27) | 1.0111× | 1.0152× | 1.0115× | 1.0067× | 1.0065× |
| Rust and Rhai enabled (35) | 1.0100× | 1.0142× | 1.0104× | 1.0075× | 1.0054× |
| Rhai alone | 1.0225× | 1.0410× | 1.0242× | 1.0214× | 1.0038× |
| Dataflow disabled / enabled (35) | 1.0100× | 1.0142× | 1.0104× | 1.0078× | 1.0054× |

Each cell gives the baseline and optimized counts in that order. Standard
kernels count their `Run` event. Examples count their configured scenarios.

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 41,949 → 41,029 | 7,669 → 7,402 | 98,939 → 96,565 | 94,280 → 92,760 | 998 → 997 |
| `udon-orbit` | 8,123 → 8,123 | 1,926 → 1,926 | 22,536 → 22,536 | 1,484 → 1,484 | 68 → 68 |
| `pi` | 316,043 → 316,043 | 65,317 → 65,317 | 807,724 → 807,724 | 4,908 → 4,908 | 106 → 106 |
| `mandelbrot` | 4,173,722 → 4,173,716 | 866,657 → 866,655 | 9,712,358 → 9,712,342 | 7,704 → 7,680 | 208 → 208 |
| `image-codec` | 1,776,984 → 1,762,652 | 381,514 → 377,654 | 4,388,274 → 4,351,890 | 24,504 → 24,352 | 295 → 292 |
| `ragdoll` | 10,590,085 → 10,277,167 | 2,471,337 → 2,367,142 | 29,538,386 → 28,704,160 | 21,660 → 21,484 | 306 → 304 |
| `blockfall` | 592,125 → 583,715 | 122,347 → 119,697 | 1,507,976 → 1,485,856 | 24,724 → 24,460 | 376 → 375 |
| `sort-bench-zig` | 3,473 → 3,473 | 652 → 652 | 8,268 → 8,268 | 16,124 → 16,124 | 127 → 127 |
| `grid-bench` | 543,844 → 543,844 | 125,555 → 125,555 | 1,326,081 → 1,326,081 | 36,988 → 36,988 | 260 → 260 |
| `julia-reference` | 2,662,611 → 2,517,399 | 620,767 → 584,464 | 6,532,247 → 6,169,217 | 10,056 → 9,992 | 175 → 175 |
| `wasi-hello` | 50,257 → 50,142 | 9,618 → 9,580 | 114,021 → 113,707 | 291,340 → 285,008 | 2,331 → 2,321 |
| `bench-usharp` | 3,656,398 → 3,656,398 | 686,199 → 686,199 | 8,863,942 → 8,863,942 | 8,396 → 8,396 | 171 → 171 |
| `bench-zig` | 1,204,697 → 1,204,697 | 153,673 → 153,673 | 2,341,962 → 2,341,962 | 90,216 → 90,216 | 1,297 → 1,297 |
| `wasm-bench-rs` | 39,723 → 39,576 | 7,826 → 7,777 | 100,108 → 99,716 | 37,128 → 36,960 | 656 → 655 |
| `wasm-bench-alloc-rs` | 625,345 → 612,173 | 121,711 → 117,391 | 1,565,290 → 1,530,306 | 75,816 → 74,080 | 702 → 702 |
| `udon-orbit-rs` | 6,928 → 6,928 | 1,628 → 1,628 | 18,661 → 18,661 | 1,320 → 1,320 | 64 → 64 |
| `bench-rs` | 1,097,602 → 1,097,602 | 153,673 → 153,673 | 2,202,993 → 2,202,993 | 91,752 → 91,752 | 1,356 → 1,356 |
| `sort-bench-rs` | 3,504 → 3,504 | 665 → 665 | 8,377 → 8,377 | 16,180 → 16,180 | 128 → 128 |
| `grid-bench-rs` | 545,103 → 545,103 | 122,273 → 122,273 | 1,314,318 → 1,314,318 | 45,228 → 44,956 | 296 → 295 |
| `bench-wasi-rs` | 562,107 → 561,163 | 98,850 → 98,543 | 1,220,415 → 1,217,883 | 544,788 → 529,644 | 3,276 → 3,257 |
| `rhai-bench-rs` | 651,454,224 → 637,116,534 | 118,692,398 → 114,019,413 | 1,609,852,439 → 1,571,830,133 | 10,302,116 → 10,086,004 | 67,075 → 66,824 |
| `bench-poly-matmul` | 276,031 → 276,031 | 64,609 → 64,609 | 724,937 → 724,937 | 2,844 → 2,844 | 90 → 90 |
| `bench-poly-stencil` | 365,340 → 365,340 | 86,098 → 86,098 | 994,816 → 994,816 | 2,284 → 2,284 | 82 → 82 |
| `bench-embench-crc32` | 722,991 → 710,703 | 165,895 → 161,799 | 1,747,064 → 1,714,296 | 1,856 → 1,808 | 70 → 68 |
| `bench-embench-sha256` | 189,324 → 189,258 | 46,391 → 46,374 | 486,106 → 485,940 | 97,764 → 97,620 | 373 → 371 |
| `bench-embench-fsm` | 605,378 → 596,162 | 119,239 → 116,167 | 1,427,773 → 1,403,197 | 4,948 → 4,924 | 123 → 121 |
| `bench-coremark-list` | 125,959 → 125,927 | 24,084 → 24,076 | 306,490 → 306,410 | 3,920 → 3,888 | 77 → 77 |
| `bench-algo-sort` | 767,452 → 767,446 | 152,390 → 152,389 | 1,951,147 → 1,951,134 | 30,488 → 30,440 | 386 → 386 |
| `bench-algo-dijkstra` | 479,708 → 472,805 | 107,627 → 105,326 | 1,238,351 → 1,219,943 | 6,988 → 6,964 | 130 → 130 |
| `bench-clbg-nbody` | 706,753 → 700,753 | 161,911 → 159,911 | 1,982,945 → 1,966,945 | 7,844 → 7,820 | 171 → 169 |
| `bench-clbg-bintree` | 363,065 → 359,318 | 66,025 → 64,776 | 944,376 → 934,384 | 67,572 → 66,204 | 1,001 → 944 |
| `bench-int64-mont` | 417,280 → 417,280 | 90,123 → 90,123 | 978,020 → 978,020 | 3,948 → 3,948 | 127 → 127 |
| `bench-vm-dispatch` | 190,164 → 190,164 | 36,121 → 36,121 | 450,429 → 450,429 | 2,188 → 2,188 | 83 → 83 |
| `bench-lz-codec` | 879,877 → 878,453 | 178,381 → 178,025 | 2,126,281 → 2,122,721 | 6,152 → 6,088 | 116 → 114 |
| `bench-kmp-search` | 616,854 → 559,402 | 140,200 → 123,788 | 1,527,580 → 1,379,852 | 4,144 → 4,032 | 97 → 96 |

The largest standard-kernel reduction came from KMP search. Its weighted
cost fell from 1,527,580 to 1,379,852. The VM dispatch kernel retained the same
instruction and EXTERN counts. The Rhai interpreter executes the full
`_start` scenario, including initialization and script evaluation.

## Post-lowering assembly optimization

Across all 35 scenarios the assembly pass reduced executed instructions by a geometric mean factor of **1.0045×** and heap slots by **1.0340×**. All five metrics improved or held steady on every row. The unmodified UdonSharp assembly is included as a control.

The parent comparison isolates this pass against `aa81320`. Both builds used Zig 0.16.0, Rust 1.94.0, the same node catalog and the portable Int64 contract. Four Zig guests contained different build paths in their DWARF sections. Their executable sections matched byte for byte. Ratios divide the earlier count by the optimized count, weighting each workload equally.

| Comparison | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| Parent, all 35 | 1.0045× | 1.0008× | 1.0030× | 1.0123× | 1.0340× |
| Parent, default 27 | 1.0034× | 1.0006× | 1.0023× | 1.0101× | 1.0190× |
| Original snapshot, default 27 | 1.0146× | 1.0158× | 1.0139× | 1.0169× | 1.0255× |
| Parent, Rhai | 1.0118× | 1.0097× | 1.0096× | 1.0210× | 1.0930× |

Rhai fell from 1,306,223 to 1,279,105 static instructions and from 230,144 to 225,987 static EXTERNs. End-to-end translation of its 1,162,355-byte guest took **0.348 s before and 0.445 s after**. These are medians from seven timed ReleaseFast CLI processes per build, after one warm-up per build. The measurements alternate builds and include loading the catalog, translating, and rendering assembly to `/dev/null`.

The table gives parent and optimized counts for each scenario. These are emulator operation counts and assembled sizes. The 27 original snapshot rows include changes from earlier translator passes. Their starting counts appear in [Forward dataflow and address guards](#forward-dataflow-and-address-guards).

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 41,029 → 40,384 | 7,402 → 7,358 | 96,565 → 95,500 | 92,760 → 86,924 | 997 → 912 |
| `udon-orbit` | 8,123 → 8,122 | 1,926 → 1,926 | 22,536 → 22,535 | 1,484 → 1,484 | 68 → 66 |
| `pi` | 316,043 → 316,040 | 65,317 → 65,317 | 807,724 → 807,720 | 4,908 → 4,872 | 106 → 105 |
| `mandelbrot` | 4,173,716 → 4,173,705 | 866,655 → 866,653 | 9,712,342 → 9,712,319 | 7,680 → 7,632 | 208 → 205 |
| `image-codec` | 1,762,652 → 1,762,648 | 377,654 → 377,654 | 4,351,890 → 4,351,886 | 24,352 → 24,328 | 292 → 290 |
| `ragdoll` | 10,277,167 → 10,276,752 | 2,367,142 → 2,367,142 | 28,704,160 → 28,703,676 | 21,484 → 21,432 | 304 → 301 |
| `blockfall` | 583,715 → 583,106 | 119,697 → 119,557 | 1,485,856 → 1,484,439 | 24,460 → 24,292 | 375 → 362 |
| `sort-bench-zig` | 3,473 → 3,472 | 652 → 652 | 8,268 → 8,267 | 16,124 → 16,124 | 127 → 127 |
| `grid-bench` | 543,844 → 543,829 | 125,555 → 125,555 | 1,326,081 → 1,326,062 | 36,988 → 36,872 | 260 → 260 |
| `julia-reference` | 2,517,399 → 2,517,385 | 584,464 → 584,463 | 6,169,217 → 6,169,191 | 9,992 → 9,884 | 175 → 169 |
| `wasi-hello` | 50,142 → 49,978 | 9,580 → 9,561 | 113,707 → 113,398 | 285,008 → 277,904 | 2,321 → 2,049 |
| `bench-usharp` | 3,656,398 → 3,656,398 | 686,199 → 686,199 | 8,863,942 → 8,863,942 | 8,396 → 8,396 | 171 → 171 |
| `bench-zig` | 1,204,697 → 1,165,714 | 153,673 → 153,673 | 2,341,962 → 2,289,985 | 90,216 → 86,876 | 1,297 → 1,122 |
| `wasm-bench-rs` | 39,576 → 39,421 | 7,777 → 7,775 | 99,716 → 99,502 | 36,980 → 36,388 | 659 → 576 |
| `wasm-bench-alloc-rs` | 613,192 → 606,104 | 117,689 → 117,662 | 1,533,164 → 1,523,651 | 74,620 → 73,088 | 713 → 663 |
| `udon-orbit-rs` | 6,928 → 6,927 | 1,628 → 1,628 | 18,661 → 18,660 | 1,320 → 1,320 | 66 → 65 |
| `bench-rs` | 1,125,963 → 1,086,980 | 149,492 → 149,492 | 2,219,903 → 2,167,926 | 93,028 → 89,608 | 1,357 → 1,174 |
| `sort-bench-rs` | 3,504 → 3,503 | 665 → 665 | 8,377 → 8,376 | 16,180 → 16,180 | 130 → 130 |
| `grid-bench-rs` | 545,067 → 545,041 | 122,265 → 122,265 | 1,314,234 → 1,314,202 | 44,800 → 42,832 | 293 → 256 |
| `bench-wasi-rs` | 560,986 → 560,757 | 94,273 → 94,246 | 1,196,379 → 1,195,925 | 538,036 → 530,012 | 3,295 → 3,072 |
| `rhai-bench-rs` | 637,466,335 → 630,040,682 | 114,202,618 → 113,100,627 | 1,573,235,628 → 1,558,225,799 | 10,096,180 → 9,888,504 | 67,867 → 62,095 |
| `bench-poly-matmul` | 276,031 → 276,031 | 64,609 → 64,609 | 724,937 → 724,937 | 2,844 → 2,844 | 90 → 90 |
| `bench-poly-stencil` | 365,340 → 365,340 | 86,098 → 86,098 | 994,816 → 994,816 | 2,284 → 2,252 | 82 → 82 |
| `bench-embench-crc32` | 710,703 → 710,703 | 161,799 → 161,799 | 1,714,296 → 1,714,296 | 1,808 → 1,808 | 68 → 68 |
| `bench-embench-sha256` | 189,258 → 189,258 | 46,374 → 46,374 | 485,940 → 485,940 | 97,620 → 97,620 | 371 → 370 |
| `bench-embench-fsm` | 596,162 → 595,397 | 116,167 → 116,167 | 1,403,197 → 1,402,432 | 4,924 → 4,876 | 121 → 121 |
| `bench-coremark-list` | 125,927 → 125,918 | 24,076 → 24,076 | 306,410 → 306,398 | 3,888 → 3,828 | 77 → 77 |
| `bench-algo-sort` | 767,446 → 765,145 | 152,389 → 152,389 | 1,951,134 → 1,948,066 | 30,440 → 30,340 | 386 → 384 |
| `bench-algo-dijkstra` | 472,805 → 470,751 | 105,326 → 104,502 | 1,219,943 → 1,212,129 | 6,964 → 6,908 | 130 → 130 |
| `bench-clbg-nbody` | 700,753 → 700,750 | 159,911 → 159,911 | 1,966,945 → 1,966,941 | 7,820 → 7,780 | 169 → 169 |
| `bench-clbg-bintree` | 359,318 → 355,478 | 64,776 → 64,776 | 934,384 → 929,264 | 66,204 → 64,964 | 944 → 944 |
| `bench-int64-mont` | 417,280 → 414,208 | 90,123 → 90,123 | 978,020 → 973,924 | 3,948 → 3,928 | 127 → 127 |
| `bench-vm-dispatch` | 190,164 → 190,020 | 36,121 → 36,121 | 450,429 → 450,237 | 2,188 → 2,168 | 83 → 83 |
| `bench-lz-codec` | 878,453 → 878,447 | 178,025 → 178,025 | 2,122,721 → 2,122,713 | 6,088 → 6,048 | 114 → 114 |
| `bench-kmp-search` | 559,402 → 553,264 | 123,788 → 123,788 | 1,379,852 → 1,371,668 | 4,032 → 3,992 | 96 → 96 |

## Wasm inlining, tail calls and counted loops

The four Wasm passes reduced weighted emulator cost by **1.0357×** across
35 workloads between `aa81320` and `5d336b4`. The same guest
builds, catalog, portable Int64 contract and fixture scenarios were used on
both sides. The standard kernels measure the `Run` event. Rhai and the
other examples measure their fixture scenarios. The ratios below divide
the earlier measurement by the current measurement and give each workload
equal weight. Unity wall-clock timings require a separate measurement.

| Comparison | Instructions | EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| Immediate parent, standard kernels (14) | 1.0811× | 1.0816× | 1.0759× | 0.7845× | 1.0605× |
| Immediate parent, standard kernels and Rhai (15) | 1.0756× | 1.0760× | 1.0708× | 0.7966× | 1.0558× |
| Immediate parent, Rust and Rhai enabled (35) | 1.0393× | 1.0371× | 1.0357× | 0.8732× | 1.0171× |
| Immediate parent, Rhai alone | 1.0020× | 1.0004× | 1.0013× | 0.9869× | 0.9926× |
| Initial standard-suite snapshot, default workloads (27) | 1.0607× | 1.0631× | 1.0570× | 0.8502× | 1.0333× |

The initial snapshot predates forward dataflow. Four default Zig guests
differ in DWARF debug sections between checkout paths. Their executable
Wasm sections match. The following table isolates the change since
`aa81320` and includes the full Rust and Rhai configuration.

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 41,029 → 40,647 | 7,402 → 7,404 | 96,565 → 96,040 | 92,760 → 102,852 | 997 → 1,053 |
| `udon-orbit` | 8,123 → 8,123 | 1,926 → 1,926 | 22,536 → 22,536 | 1,484 → 1,484 | 68 → 68 |
| `pi` | 316,043 → 316,043 | 65,317 → 65,317 | 807,724 → 807,724 | 4,908 → 4,908 | 106 → 106 |
| `mandelbrot` | 4,173,716 → 4,173,716 | 866,655 → 866,655 | 9,712,342 → 9,712,342 | 7,680 → 7,680 | 208 → 208 |
| `image-codec` | 1,762,652 → 1,686,334 | 377,654 → 368,758 | 4,351,890 → 4,210,158 | 24,352 → 25,196 | 292 → 285 |
| `ragdoll` | 10,277,167 → 10,094,118 | 2,367,142 → 2,331,715 | 28,704,160 → 28,293,209 | 21,484 → 30,160 | 304 → 311 |
| `blockfall` | 583,715 → 513,729 | 119,697 → 107,669 | 1,485,856 → 1,335,784 | 24,460 → 37,604 | 375 → 387 |
| `sort-bench-zig` | 3,473 → 3,473 | 652 → 652 | 8,268 → 8,268 | 16,124 → 16,124 | 127 → 127 |
| `grid-bench` | 543,844 → 543,844 | 125,555 → 125,555 | 1,326,081 → 1,326,081 | 36,988 → 42,768 | 260 → 269 |
| `julia-reference` | 2,517,399 → 2,517,399 | 584,464 → 584,464 | 6,169,217 → 6,169,217 | 9,992 → 10,880 | 175 → 175 |
| `wasi-hello` | 50,142 → 50,039 | 9,580 → 9,562 | 113,707 → 113,415 | 285,008 → 292,632 | 2,321 → 2,290 |
| `bench-usharp` | 3,656,398 → 3,656,398 | 686,199 → 686,199 | 8,863,942 → 8,863,942 | 8,396 → 8,396 | 171 → 171 |
| `bench-zig` | 1,204,697 → 1,204,606 | 153,673 → 153,561 | 2,341,962 → 2,341,318 | 90,216 → 90,272 | 1,297 → 1,304 |
| `wasm-bench-rs` | 39,576 → 39,293 | 7,777 → 7,736 | 99,716 → 99,133 | 36,960 → 37,900 | 655 → 653 |
| `wasm-bench-alloc-rs` | 612,173 → 583,833 | 117,391 → 114,838 | 1,530,306 → 1,480,685 | 74,080 → 83,732 | 702 → 722 |
| `udon-orbit-rs` | 6,928 → 6,928 | 1,628 → 1,628 | 18,661 → 18,661 | 1,320 → 1,320 | 64 → 64 |
| `bench-rs` | 1,097,602 → 1,097,511 | 153,673 → 153,561 | 2,202,993 → 2,202,349 | 91,752 → 91,808 | 1,356 → 1,363 |
| `sort-bench-rs` | 3,504 → 3,504 | 665 → 665 | 8,377 → 8,377 | 16,180 → 16,180 | 128 → 128 |
| `grid-bench-rs` | 545,103 → 545,103 | 122,273 → 122,273 | 1,314,318 → 1,314,318 | 44,956 → 45,476 | 295 → 329 |
| `bench-wasi-rs` | 561,163 → 561,016 | 98,543 → 98,529 | 1,217,883 → 1,217,639 | 529,644 → 534,920 | 3,257 → 3,167 |
| `rhai-bench-rs` | 637,119,338 → 635,857,813 | 114,020,007 → 113,971,835 | 1,571,839,285 → 1,569,756,583 | 10,086,004 → 10,219,744 | 66,824 → 67,321 |
| `bench-poly-matmul` | 276,031 → 237,423 | 64,609 → 53,601 | 724,937 → 622,089 | 2,844 → 6,976 | 90 → 96 |
| `bench-poly-stencil` | 365,340 → 325,388 | 86,098 → 74,834 | 994,816 → 889,040 | 2,284 → 6,268 | 82 → 89 |
| `bench-embench-crc32` | 710,703 → 524,335 | 161,799 → 126,983 | 1,714,296 → 1,302,648 | 1,808 → 3,832 | 68 → 70 |
| `bench-embench-sha256` | 189,258 → 185,600 | 46,374 → 45,362 | 485,940 → 476,337 | 97,620 → 106,964 | 371 → 384 |
| `bench-embench-fsm` | 596,162 → 577,060 | 116,167 → 111,682 | 1,403,197 → 1,358,140 | 4,924 → 5,612 | 121 → 118 |
| `bench-coremark-list` | 125,927 → 124,752 | 24,076 → 23,852 | 306,410 → 303,798 | 3,888 → 5,288 | 77 → 82 |
| `bench-algo-sort` | 767,446 → 596,309 | 152,389 → 116,254 | 1,951,134 → 1,555,284 | 30,440 → 8,016 | 386 → 133 |
| `bench-algo-dijkstra` | 472,805 → 461,220 | 105,326 → 102,429 | 1,219,943 → 1,191,391 | 6,964 → 10,892 | 130 → 138 |
| `bench-clbg-nbody` | 700,753 → 701,542 | 159,911 → 158,906 | 1,966,945 → 1,963,307 | 7,820 → 9,008 | 169 → 163 |
| `bench-clbg-bintree` | 359,318 → 359,318 | 64,776 → 64,776 | 934,384 → 934,384 | 66,204 → 66,204 | 944 → 944 |
| `bench-int64-mont` | 417,280 → 347,648 | 90,123 → 77,323 | 978,020 → 824,932 | 3,948 → 6,528 | 127 → 125 |
| `bench-vm-dispatch` | 190,164 → 189,927 | 36,121 → 36,121 | 450,429 → 450,145 | 2,188 → 2,728 | 83 → 82 |
| `bench-lz-codec` | 878,453 → 878,453 | 178,025 → 178,025 | 2,122,721 → 2,122,721 | 6,088 → 6,088 | 114 → 114 |
| `bench-kmp-search` | 559,402 → 559,402 | 123,788 → 123,788 | 1,379,852 → 1,379,852 | 4,032 → 5,088 | 96 → 96 |


At the `Run` boundary, CRC-32 executed 34,816 fewer EXTERNs.
Matrix multiplication saved 11,008 and the stencil saved 11,264. With
the other passes enabled, turning off strength reduction added 7,936
EXTERNs in matrix multiplication and 10,912 in the stencil. Turning
off unrolling restored the remaining 3,072 and 352 respectively.
In N-body the five-body loops exceeded the applicable copying budgets.
The 1,005-EXTERN reduction there came from strength reduction.

Code size is the main tradeoff. Across the extended suite the geometric
mean code size grew by 14.5%. The stencil grew from 2,284 to 6,268 bytes,
while sorting fell from 30,440 to 8,016 bytes. Rhai used 497 additional
heap slots and executed 48,172 fewer EXTERNs. The geometric means for
other workload mixes can be reproduced using the benchmark methodology.

## Unsigned representations, bounded dispatch and shared temporaries

Across 35 workloads, the geometric mean speedup in weighted Udon instruction
cost was **1.0168×** against `aa81320`. Each workload contributes one
baseline-to-current ratio. These are deterministic emulator counts. The
comparison uses the same compiled Wasm files, catalog and event scenarios
on both revisions, with Zig 0.16.0 and Rust 1.94.0. Standard kernels measure
`Run`. The Rhai scenario includes initialization and script evaluation.

| Comparison | Instructions | EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| All workloads, including Rust and Rhai (35) | 1.0179× | 1.0198× | 1.0168× | 1.0196× | 1.0932× |
| Standard kernels (14) | 1.0405× | 1.0465× | 1.0400× | 1.0191× | 1.0474× |
| Default suite (27) | 1.0224× | 1.0245× | 1.0213× | 1.0180× | 1.0661× |
| Rhai interpreter (1) | 1.0167× | 1.0131× | 1.0128× | 1.0135× | 1.3288× |
| Original snapshot to this revision (27) | 1.0337× | 1.0400× | 1.0331× | 1.0249× | 1.0730× |

VM dispatch executed 4,560 fewer EXTERNs.
CRC32 eliminated 16,384 and KMP search eliminated 16,432.
Rhai executed 1,474,700 fewer EXTERNs and used
16,795 fewer heap slots. The Montgomery workload kept the same
EXTERN count. The largest relative increase in weighted cost was 0.25% for
`wasm-bench-rs`, from 99,716 to 99,967.

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 41,029 → 39,960 | 7,402 → 7,348 | 96,565 → 95,421 | 92,760 → 88,492 | 997 → 798 |
| `udon-orbit` | 8,123 → 8,123 | 1,926 → 1,926 | 22,536 → 22,536 | 1,484 → 1,484 | 68 → 71 |
| `pi` | 316,043 → 315,803 | 65,317 → 65,257 | 807,724 → 807,124 | 4,908 → 4,832 | 106 → 107 |
| `mandelbrot` | 4,173,716 → 4,173,460 | 866,655 → 866,591 | 9,712,342 → 9,711,702 | 7,680 → 7,636 | 208 → 202 |
| `image-codec` | 1,762,652 → 1,738,762 | 377,654 → 374,407 | 4,351,890 → 4,313,535 | 24,352 → 24,248 | 292 → 275 |
| `ragdoll` | 10,277,167 → 10,274,565 | 2,367,142 → 2,366,816 | 28,704,160 → 28,700,303 | 21,484 → 21,200 | 304 → 280 |
| `blockfall` | 583,715 → 583,009 | 119,697 → 119,553 | 1,485,856 → 1,484,343 | 24,460 → 24,168 | 375 → 355 |
| `sort-bench-zig` | 3,473 → 3,473 | 652 → 652 | 8,268 → 8,268 | 16,124 → 16,124 | 127 → 119 |
| `grid-bench` | 543,844 → 543,852 | 125,555 → 125,560 | 1,326,081 → 1,326,184 | 36,988 → 36,304 | 260 → 272 |
| `julia-reference` | 2,517,399 → 2,517,361 | 584,464 → 584,464 | 6,169,217 → 6,169,166 | 9,992 → 9,208 | 175 → 167 |
| `wasi-hello` | 50,142 → 50,181 | 9,580 → 9,591 | 113,707 → 113,926 | 285,008 → 283,376 | 2,321 → 1,809 |
| `bench-usharp` | 3,656,398 → 3,656,398 | 686,199 → 686,199 | 8,863,942 → 8,863,942 | 8,396 → 8,396 | 171 → 171 |
| `bench-zig` | 1,204,697 → 1,204,697 | 153,673 → 153,673 | 2,341,962 → 2,341,962 | 90,216 → 89,016 | 1,297 → 898 |
| `wasm-bench-rs` | 39,576 → 39,369 | 7,777 → 7,663 | 99,716 → 99,967 | 36,980 → 36,132 | 659 → 500 |
| `wasm-bench-alloc-rs` | 613,192 → 612,448 | 117,689 → 117,445 | 1,533,164 → 1,531,804 | 74,620 → 73,400 | 713 → 599 |
| `udon-orbit-rs` | 6,928 → 6,917 | 1,628 → 1,626 | 18,661 → 18,627 | 1,320 → 1,232 | 66 → 67 |
| `bench-rs` | 1,125,963 → 1,125,963 | 149,492 → 149,492 | 2,219,903 → 2,219,903 | 93,028 → 92,404 | 1,357 → 940 |
| `sort-bench-rs` | 3,504 → 3,504 | 665 → 665 | 8,377 → 8,377 | 16,180 → 16,180 | 130 → 122 |
| `grid-bench-rs` | 545,067 → 545,069 | 122,265 → 122,265 | 1,314,234 → 1,314,260 | 44,800 → 42,980 | 293 → 297 |
| `bench-wasi-rs` | 560,986 → 561,012 | 94,273 → 94,291 | 1,196,379 → 1,196,655 | 538,036 → 524,340 | 3,295 → 2,555 |
| `rhai-bench-rs` | 636,999,583 → 626,558,604 | 114,107,853 → 112,633,153 | 1,571,968,748 → 1,552,037,528 | 10,096,180 → 9,961,924 | 67,867 → 51,072 |
| `bench-poly-matmul` | 276,031 → 276,031 | 64,609 → 64,609 | 724,937 → 724,937 | 2,844 → 2,844 | 90 → 86 |
| `bench-poly-stencil` | 365,340 → 365,340 | 86,098 → 86,098 | 994,816 → 994,816 | 2,284 → 2,284 | 82 → 78 |
| `bench-embench-crc32` | 710,703 → 643,119 | 161,799 → 145,415 | 1,714,296 → 1,546,360 | 1,808 → 1,792 | 68 → 77 |
| `bench-embench-sha256` | 189,258 → 189,268 | 46,374 → 46,376 | 485,940 → 485,978 | 97,620 → 97,668 | 371 → 365 |
| `bench-embench-fsm` | 596,162 → 561,077 | 116,167 → 107,544 | 1,403,197 → 1,318,853 | 4,924 → 4,700 | 121 → 112 |
| `bench-coremark-list` | 125,927 → 120,143 | 24,076 → 22,630 | 306,410 → 291,950 | 3,888 → 3,856 | 77 → 78 |
| `bench-algo-sort` | 767,446 → 726,030 | 152,389 → 142,035 | 1,951,134 → 1,847,594 | 30,440 → 27,888 | 386 → 333 |
| `bench-algo-dijkstra` | 472,805 → 455,801 | 105,326 → 101,075 | 1,219,943 → 1,177,433 | 6,964 → 6,824 | 130 → 127 |
| `bench-clbg-nbody` | 700,753 → 700,753 | 159,911 → 159,911 | 1,966,945 → 1,966,945 | 7,820 → 7,820 | 169 → 165 |
| `bench-clbg-bintree` | 359,318 → 359,194 | 64,776 → 64,730 | 934,384 → 934,464 | 66,204 → 65,720 | 944 → 711 |
| `bench-int64-mont` | 417,280 → 417,280 | 90,123 → 90,123 | 978,020 → 978,020 | 3,948 → 3,924 | 127 → 117 |
| `bench-vm-dispatch` | 190,164 → 162,804 | 36,121 → 31,561 | 450,429 → 391,149 | 2,188 → 2,140 | 83 → 78 |
| `bench-lz-codec` | 878,453 → 871,701 | 178,025 → 177,765 | 2,122,721 → 2,112,273 | 6,088 → 5,888 | 114 → 117 |
| `bench-kmp-search` | 559,402 → 510,118 | 123,788 → 107,356 | 1,379,852 → 1,248,412 | 4,032 → 3,932 | 96 → 96 |

<details>
<summary>Original 27-workload snapshot compared with this revision</summary>

The supplied snapshot predates the forward-dataflow changes. The following
counts include their effect. Four guests also differ in Wasm byte length from
the snapshot. `sort-bench-zig`, `grid-bench` and `bench-zig` each grew by
12 bytes, and `julia-reference` grew by 6 bytes. The 35-workload comparison
above controls for input differences.

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 41,949 → 39,960 | 7,669 → 7,348 | 98,939 → 95,421 | 94,280 → 88,492 | 998 → 798 |
| `udon-orbit` | 8,123 → 8,123 | 1,926 → 1,926 | 22,536 → 22,536 | 1,484 → 1,484 | 68 → 71 |
| `pi` | 316,043 → 315,803 | 65,317 → 65,257 | 807,724 → 807,124 | 4,908 → 4,832 | 106 → 107 |
| `mandelbrot` | 4,173,722 → 4,173,460 | 866,657 → 866,591 | 9,712,358 → 9,711,702 | 7,704 → 7,636 | 208 → 202 |
| `image-codec` | 1,776,984 → 1,738,762 | 381,514 → 374,407 | 4,388,274 → 4,313,535 | 24,504 → 24,248 | 295 → 275 |
| `ragdoll` | 10,590,085 → 10,274,565 | 2,471,337 → 2,366,816 | 29,538,386 → 28,700,303 | 21,660 → 21,200 | 306 → 280 |
| `blockfall` | 592,125 → 583,009 | 122,347 → 119,553 | 1,507,976 → 1,484,343 | 24,724 → 24,168 | 376 → 355 |
| `sort-bench-zig` | 3,473 → 3,473 | 652 → 652 | 8,268 → 8,268 | 16,124 → 16,124 | 127 → 119 |
| `grid-bench` | 543,844 → 543,852 | 125,555 → 125,560 | 1,326,081 → 1,326,184 | 36,988 → 36,304 | 260 → 272 |
| `julia-reference` | 2,662,611 → 2,517,361 | 620,767 → 584,464 | 6,532,247 → 6,169,166 | 10,056 → 9,208 | 175 → 167 |
| `wasi-hello` | 50,257 → 50,181 | 9,618 → 9,591 | 114,021 → 113,926 | 291,340 → 283,376 | 2,331 → 1,809 |
| `bench-usharp` | 3,656,398 → 3,656,398 | 686,199 → 686,199 | 8,863,942 → 8,863,942 | 8,396 → 8,396 | 171 → 171 |
| `bench-zig` | 1,204,697 → 1,204,697 | 153,673 → 153,673 | 2,341,962 → 2,341,962 | 90,216 → 89,016 | 1,297 → 898 |
| `bench-poly-matmul` | 276,031 → 276,031 | 64,609 → 64,609 | 724,937 → 724,937 | 2,844 → 2,844 | 90 → 86 |
| `bench-poly-stencil` | 365,340 → 365,340 | 86,098 → 86,098 | 994,816 → 994,816 | 2,284 → 2,284 | 82 → 78 |
| `bench-embench-crc32` | 722,991 → 643,119 | 165,895 → 145,415 | 1,747,064 → 1,546,360 | 1,856 → 1,792 | 70 → 77 |
| `bench-embench-sha256` | 189,324 → 189,268 | 46,391 → 46,376 | 486,106 → 485,978 | 97,764 → 97,668 | 373 → 365 |
| `bench-embench-fsm` | 605,378 → 561,077 | 119,239 → 107,544 | 1,427,773 → 1,318,853 | 4,948 → 4,700 | 123 → 112 |
| `bench-coremark-list` | 125,959 → 120,143 | 24,084 → 22,630 | 306,490 → 291,950 | 3,920 → 3,856 | 77 → 78 |
| `bench-algo-sort` | 767,452 → 726,030 | 152,390 → 142,035 | 1,951,147 → 1,847,594 | 30,488 → 27,888 | 386 → 333 |
| `bench-algo-dijkstra` | 479,708 → 455,801 | 107,627 → 101,075 | 1,238,351 → 1,177,433 | 6,988 → 6,824 | 130 → 127 |
| `bench-clbg-nbody` | 706,753 → 700,753 | 161,911 → 159,911 | 1,982,945 → 1,966,945 | 7,844 → 7,820 | 171 → 165 |
| `bench-clbg-bintree` | 363,065 → 359,194 | 66,025 → 64,730 | 944,376 → 934,464 | 67,572 → 65,720 | 1,001 → 711 |
| `bench-int64-mont` | 417,280 → 417,280 | 90,123 → 90,123 | 978,020 → 978,020 | 3,948 → 3,924 | 127 → 117 |
| `bench-vm-dispatch` | 190,164 → 162,804 | 36,121 → 31,561 | 450,429 → 391,149 | 2,188 → 2,140 | 83 → 78 |
| `bench-lz-codec` | 879,877 → 871,701 | 178,381 → 177,765 | 2,126,281 → 2,112,273 | 6,152 → 5,888 | 116 → 117 |
| `bench-kmp-search` | 616,854 → 510,118 | 140,200 → 107,356 | 1,527,580 → 1,248,412 | 4,144 → 3,932 | 97 → 96 |

</details>

## Integer domain selection, relational dataflow and recursive frame coalescing

Across 35 workloads, the geometric mean reduction factor for executed EXTERNs
is 1.0227× from the earlier combined passes at `f83f850` and 1.1025× from v0.3.2. For weighted emulator cost
the factors are 1.0206× and 1.0960×, respectively. Each workload has equal
weight. Both metrics held steady or fell on every workload in both comparisons.

SHA-256 executes all 6,352 of its 32-bit right shifts on `UInt32`. Montgomery multiplication
executes 14,848 native `UInt64` right shifts. LZ encoding and decoding eliminated
all 13,094 `Int32` XOR calls used for unsigned comparisons. Dijkstra reduced
these calls from 10,438 to 8,435. Its 6,258 `Convert.ToUInt32(Int32)` calls
fell to zero, with 414 `Convert.ToUInt32(Int64)` calls in the new lowering.
The heap length and comparison keys in the sift loop come from linear memory.

On Rhai, disabling frame coalescing increased executed EXTERNs from
109,034,563 to 109,133,805 and weighted cost from 1,515,834,948 to
1,517,303,846. The other 34 fixtures had the same counts with the flag on
and off, including the binary-tree and Fibonacci, Takeuchi and Ackermann
workloads. The latter also use recursion unrolling and tail-call conversion.

The previous signed/unsigned boundary choice contributed to both regressions.
On `f83f850`, disabling unsigned locals reduced grid's weighted cost from
1,326,166 to 1,326,051 and WASI hello's from 114,257 to 113,510. Disabling
loop-invariant hoisting alone gave 1,326,086 and 114,207. The current
translator prices conversions across private calls and tracks their shared
argument bounds. Loaded values with independent lifetimes can use different
representations even when a compiler reused the same Wasm local.

Counts below use the same Zig 0.16.0 and Rust 1.94.0 guests and event sequences
as the [earlier combined benchmark](#combined-wasm-lowering-and-assembly-optimizations). The two original snapshots cover the 27 default
workloads. Their matched extended snapshots supply the eight Rust and Rhai
workloads. Standard kernels count `Run`. The examples include their full
fixture scenarios.

| Workload | v0.3.2 EXTERNs | `f83f850` EXTERNs | Optimized EXTERNs | v0.3.2 cost | `f83f850` cost | Optimized cost |
|---|---:|---:|---:|---:|---:|---:|
| `wasm-bench` | 7,669 | 7,305 | 7,078 | 98,939 | 93,234 | 89,949 |
| `udon-orbit` | 1,926 | 1,926 | 1,926 | 22,536 | 22,535 | 22,535 |
| `pi` | 65,317 | 65,257 | 64,551 | 807,724 | 807,120 | 800,041 |
| `mandelbrot` | 866,657 | 866,589 | 866,585 | 9,712,358 | 9,711,680 | 9,711,620 |
| `image-codec` | 381,514 | 365,511 | 360,731 | 4,388,274 | 4,167,068 | 4,103,444 |
| `ragdoll` | 2,471,337 | 2,331,359 | 2,322,812 | 29,538,386 | 28,229,880 | 28,161,371 |
| `blockfall` | 122,347 | 107,385 | 105,516 | 1,507,976 | 1,331,546 | 1,310,189 |
| `sort-bench-zig` | 652 | 652 | 652 | 8,268 | 8,267 | 8,238 |
| `grid-bench` | 125,555 | 125,560 | 125,549 | 1,326,081 | 1,326,166 | 1,326,006 |
| `julia-reference` | 620,767 | 584,463 | 584,463 | 6,532,247 | 6,169,132 | 6,169,091 |
| `wasi-hello` | 9,618 | 9,618 | 7,547 | 114,021 | 114,257 | 93,274 |
| `bench-usharp` | 686,199 | 686,199 | 686,199 | 8,863,942 | 8,863,942 | 8,863,942 |
| `bench-zig` | 153,673 | 153,561 | 153,561 | 2,341,962 | 2,289,341 | 2,289,341 |
| `wasm-bench-rs` | 7,826 | 7,623 | 7,427 | 100,108 | 99,329 | 95,556 |
| `wasm-bench-alloc-rs` | 121,996 | 114,840 | 114,349 | 1,568,046 | 1,462,086 | 1,456,565 |
| `udon-orbit-rs` | 1,628 | 1,626 | 1,626 | 18,661 | 18,626 | 18,626 |
| `bench-rs` | 149,492 | 149,380 | 149,380 | 2,219,903 | 2,167,282 | 2,167,282 |
| `sort-bench-rs` | 665 | 665 | 665 | 8,377 | 8,376 | 8,347 |
| `grid-bench-rs` | 122,265 | 122,267 | 122,263 | 1,314,234 | 1,314,245 | 1,314,190 |
| `bench-wasi-rs` | 94,575 | 94,273 | 94,214 | 1,198,871 | 1,196,175 | 1,194,716 |
| `rhai-bench-rs` | 118,927,412 | 112,612,797 | 109,034,563 | 1,611,670,382 | 1,543,408,358 | 1,515,834,948 |
| `bench-poly-matmul` | 64,609 | 53,601 | 53,601 | 724,937 | 618,953 | 618,953 |
| `bench-poly-stencil` | 86,098 | 70,962 | 70,962 | 994,816 | 848,912 | 848,912 |
| `bench-embench-crc32` | 165,895 | 112,647 | 112,647 | 1,747,064 | 1,138,808 | 1,138,808 |
| `bench-embench-sha256` | 46,391 | 45,364 | 41,586 | 486,106 | 474,239 | 432,403 |
| `bench-embench-fsm` | 119,239 | 101,410 | 101,410 | 1,427,773 | 1,256,541 | 1,256,541 |
| `bench-coremark-list` | 24,084 | 22,406 | 21,696 | 306,490 | 289,318 | 282,218 |
| `bench-algo-sort` | 152,390 | 107,602 | 107,602 | 1,951,147 | 1,411,664 | 1,411,664 |
| `bench-algo-dijkstra` | 107,627 | 97,768 | 90,749 | 1,238,351 | 1,143,551 | 1,084,221 |
| `bench-clbg-nbody` | 161,911 | 158,906 | 158,906 | 1,982,945 | 1,956,895 | 1,956,895 |
| `bench-clbg-bintree` | 66,025 | 64,730 | 64,674 | 944,376 | 929,344 | 928,244 |
| `bench-int64-mont` | 90,123 | 77,323 | 67,594 | 978,020 | 816,740 | 719,450 |
| `bench-vm-dispatch` | 36,121 | 29,233 | 29,233 | 450,429 | 364,609 | 364,609 |
| `bench-lz-codec` | 178,381 | 177,765 | 164,930 | 2,126,281 | 2,112,265 | 1,981,212 |
| `bench-kmp-search` | 140,200 | 107,356 | 107,356 | 1,527,580 | 1,248,412 | 1,248,412 |

## Combined Wasm, lowering and assembly optimizations

Across all 35 workloads, the geometric mean reduction factor for weighted
emulator cost was 1.0739×. CRC32 had the largest reduction
(1.5341×). Weighted cost increased for
WASI hello and both grid benchmarks. The largest increase was
0.21% for WASI hello. Across the suite, bytecode grew
by 9.1% and heap slots fell by 12.3% on a geometric-mean basis.

The comparison runs from `c3d5aa0` to `e172f8d` and includes the
intervening translator fixes. Both translators used the same compiled guests,
catalog, portable Int64 contract and event sequences, with Zig 0.16.0 and
Rust 1.94.0. The original snapshot contains the 27 default workloads.
Running the baseline translator on the extended inputs reproduced every
field of those 27 rows and supplied the other eight. The UdonSharp assembly
is the control. Standard kernels measure `Run`. Examples measure their
fixture scenarios, including `_start` for Rhai.

Each ratio divides the baseline by the integrated result. Geometric means
give each workload equal weight. Instruction and EXTERN counts represent
executed operations. Weighted cost uses the emulator opcode cost model.

| Workload group | Count | Instructions | EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|---:|
| All workloads | 35 | 1.0831× | 1.0780× | 1.0739× | 0.9170× | 1.1405× |
| Default suite | 27 | 1.1007× | 1.0964× | 1.0908× | 0.8833× | 1.1120× |
| Standard kernels | 14 | 1.1656× | 1.1653× | 1.1525× | 0.8249× | 1.1215× |
| Examples, including Rust and Rhai | 21 | 1.0313× | 1.0235× | 1.0245× | 0.9840× | 1.1532× |
| Default examples | 13 | 1.0348× | 1.0267× | 1.0280× | 0.9509× | 1.1019× |
| Additional Rust examples | 7 | 1.0220× | 1.0132× | 1.0153× | 1.0413× | 1.2169× |
| Rhai interpreter | 1 | 1.0514× | 1.0561× | 1.0442× | 1.0330× | 1.4320× |
| `dense_numeric` | 3 | 1.1211× | 1.1422× | 1.1162× | 0.5247× | 1.0397× |
| `bit_manipulation` | 3 | 1.2616× | 1.2063× | 1.2349× | 0.6649× | 0.9779× |
| `control_flow` | 2 | 1.1941× | 1.2053× | 1.1848× | 0.9032× | 1.0672× |
| `data_structures` | 4 | 1.1476× | 1.1434× | 1.1267× | 1.2220× | 1.4276× |
| `bytes` | 2 | 1.1048× | 1.1448× | 1.1098× | 0.9349× | 1.0009× |

Each cell below gives the baseline and integrated counts.

| Workload | Instructions | EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 41,949 → 38,491 | 7,669 → 7,305 | 98,939 → 93,234 | 94,280 → 87,716 | 998 → 770 |
| `udon-orbit` | 8,123 → 8,122 | 1,926 → 1,926 | 22,536 → 22,535 | 1,484 → 1,484 | 68 → 65 |
| `pi` | 316,043 → 315,800 | 65,317 → 65,257 | 807,724 → 807,120 | 4,908 → 4,804 | 106 → 106 |
| `mandelbrot` | 4,173,722 → 4,173,450 | 866,657 → 866,589 | 9,712,358 → 9,711,680 | 7,704 → 7,596 | 208 → 201 |
| `image-codec` | 1,776,984 → 1,658,892 | 381,514 → 365,511 | 4,388,274 → 4,167,068 | 24,504 → 25,072 | 295 → 272 |
| `ragdoll` | 10,590,085 → 10,047,080 | 2,471,337 → 2,331,359 | 29,538,386 → 28,229,880 | 21,660 → 29,432 | 306 → 294 |
| `blockfall` | 592,125 → 511,454 | 122,347 → 107,385 | 1,507,976 → 1,331,546 | 24,724 → 36,832 | 376 → 360 |
| `sort-bench-zig` | 3,473 → 3,472 | 652 → 652 | 8,268 → 8,267 | 16,124 → 16,124 | 127 → 119 |
| `grid-bench` | 543,844 → 543,838 | 125,555 → 125,560 | 1,326,081 → 1,326,166 | 36,988 → 41,896 | 260 → 280 |
| `julia-reference` | 2,662,611 → 2,517,341 | 620,767 → 584,463 | 6,532,247 → 6,169,132 | 10,056 → 9,888 | 175 → 162 |
| `wasi-hello` | 50,257 → 50,207 | 9,618 → 9,618 | 114,021 → 114,257 | 291,340 → 284,672 | 2,331 → 1,682 |
| `bench-usharp` | 3,656,398 → 3,656,398 | 686,199 → 686,199 | 8,863,942 → 8,863,942 | 8,396 → 8,396 | 171 → 171 |
| `bench-zig` | 1,204,697 → 1,165,623 | 153,673 → 153,561 | 2,341,962 → 2,289,341 | 90,216 → 85,732 | 1,297 → 902 |
| `wasm-bench-rs` | 39,723 → 39,049 | 7,826 → 7,623 | 100,108 → 99,329 | 37,148 → 35,888 | 660 → 487 |
| `wasm-bench-alloc-rs` | 626,326 → 569,192 | 121,996 → 114,840 | 1,568,046 → 1,462,086 | 76,340 → 81,080 | 713 → 607 |
| `udon-orbit-rs` | 6,928 → 6,916 | 1,628 → 1,626 | 18,661 → 18,626 | 1,320 → 1,232 | 66 → 64 |
| `bench-rs` | 1,125,963 → 1,086,889 | 149,492 → 149,380 | 2,219,903 → 2,167,282 | 93,028 → 89,040 | 1,357 → 944 |
| `sort-bench-rs` | 3,504 → 3,503 | 665 → 665 | 8,377 → 8,376 | 16,180 → 16,180 | 130 → 122 |
| `grid-bench-rs` | 545,067 → 545,050 | 122,265 → 122,267 | 1,314,234 → 1,314,245 | 45,072 → 41,948 | 294 → 268 |
| `bench-wasi-rs` | 561,915 → 560,702 | 94,575 → 94,273 | 1,198,871 → 1,196,175 | 553,648 → 488,908 | 3,306 → 2,308 |
| `rhai-bench-rs` | 651,958,367 → 620,074,722 | 118,927,412 → 112,612,797 | 1,611,670,382 → 1,543,408,358 | 10,319,992 → 9,990,448 | 68,128 → 47,577 |
| `bench-poly-matmul` | 276,031 → 235,071 | 64,609 → 53,601 | 724,937 → 618,953 | 2,844 → 6,856 | 90 → 89 |
| `bench-poly-stencil` | 365,340 → 308,844 | 86,098 → 70,962 | 994,816 → 848,912 | 2,284 → 5,880 | 82 → 83 |
| `bench-embench-crc32` | 722,991 → 452,655 | 165,895 → 112,647 | 1,747,064 → 1,138,808 | 1,856 → 3,572 | 70 → 78 |
| `bench-embench-sha256` | 189,324 → 184,008 | 46,391 → 45,364 | 486,106 → 474,239 | 97,764 → 106,592 | 373 → 382 |
| `bench-embench-fsm` | 605,378 → 534,614 | 119,239 → 101,410 | 1,427,773 → 1,256,541 | 4,948 → 5,120 | 123 → 108 |
| `bench-coremark-list` | 125,959 → 118,953 | 24,084 → 22,406 | 306,490 → 289,318 | 3,920 → 5,096 | 77 → 79 |
| `bench-algo-sort` | 767,452 → 518,876 | 152,390 → 107,602 | 1,951,147 → 1,411,664 | 30,488 → 7,220 | 386 → 121 |
| `bench-algo-dijkstra` | 479,708 → 442,576 | 107,627 → 97,768 | 1,238,351 → 1,143,551 | 6,988 → 10,668 | 130 → 137 |
| `bench-clbg-nbody` | 706,753 → 696,733 | 161,911 → 158,906 | 1,982,945 → 1,956,895 | 7,844 → 8,748 | 171 → 152 |
| `bench-clbg-bintree` | 363,065 → 355,354 | 66,025 → 64,730 | 944,376 → 929,344 | 67,572 → 64,480 | 1,001 → 711 |
| `bench-int64-mont` | 417,280 → 341,504 | 90,123 → 77,323 | 978,020 → 816,740 | 3,948 → 6,400 | 127 → 119 |
| `bench-vm-dispatch` | 190,164 → 151,023 | 36,121 → 29,233 | 450,429 → 364,609 | 2,188 → 2,592 | 83 → 83 |
| `bench-lz-codec` | 879,877 → 871,695 | 178,381 → 177,765 | 2,126,281 → 2,112,265 | 6,152 → 5,848 | 116 → 117 |
| `bench-kmp-search` | 616,854 → 510,118 | 140,200 → 107,356 | 1,527,580 → 1,248,412 | 4,144 → 4,988 | 97 → 96 |

## Assembly constants, memory ranges and dominator value numbering

The two stored snapshots cover 27 workloads. Counts are summed across those workloads. Each ratio is the geometric mean of the per-workload earlier count divided by the new count. A ratio above one means the metric decreased.

| Metric | v0.3.2 | Earlier combined passes | Value and range passes | v0.3.2 / value and range passes | Earlier combined / value and range passes |
|---|---:|---:|---:|---:|---:|
| Executed instructions | 32,326,487 | 30,412,192 | 30,286,711 | 1.1063× | 1.0051× |
| Executed EXTERNs | 6,952,325 | 6,532,458 | 6,498,135 | 1.0988× | 1.0022× |
| Weighted cost | 82,149,029 | 77,744,419 | 77,416,723 | 1.0946× | 1.0035× |
| Code bytes | 875,324 | 883,704 | 876,072 | 0.8895× | 1.0070× |
| Heap slots | 9,644 | 7,739 | 7,686 | 1.1131× | 1.0010× |

The extended comparison uses the same 35 guest inputs as the earlier combined benchmark, including the original 1,162,332-byte Rhai binary. With seven alternating ReleaseFast CLI measurements per revision after a warm-up, median Rhai translation and rendering to `/dev/null` took **0.569 s at `f83f850` and 0.679 s with value numbering and memory range analysis**. Both processes loaded the same node catalog and ran on the same performance core.

| Rhai, identical guest | v0.3.2 | Earlier combined passes | Value and range passes |
|---|---:|---:|---:|
| Executed instructions | 651,958,367 | 620,074,722 | 613,315,828 |
| Executed EXTERNs | 118,927,412 | 112,612,797 | 111,629,771 |
| Weighted cost | 1,611,670,382 | 1,543,408,358 | 1,529,900,699 |
| Code bytes | 10,319,992 | 9,990,448 | 9,890,324 |
| Heap slots | 68,128 | 47,577 | 47,246 |
| Static instructions | 1,334,129 | 1,288,071 | 1,274,222 |
| Static EXTERNs | 239,205 | 231,714 | 230,264 |

The clean Zig 0.16.0 and Rust 1.94.0 build produced a 1,162,357-byte Rhai guest with different Wasm code bytes. Its scenario executed 612,854,348 instructions and 111,534,017 EXTERNs at a weighted cost of 1,528,605,009. Its assembled size and heap requirement matched the pinned guest.

Ragdoll saves 32,720 executed EXTERNs and stencil saves 1,232. N-body has the same dynamic counts and uses three additional heap slots. Weighted cost falls or holds steady on all 35 matched workloads.

Each change below subtracts the count at `f83f850` from the count after value numbering and memory range analysis on the same input. Negative values indicate reductions. Standard kernels count the `Run` event.

| Workload | Executed instructions Δ | Executed EXTERNs Δ | Weighted cost Δ | Code bytes Δ | Heap slots Δ |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | -428 | -106 | -1,069 | -572 | -2 |
| `udon-orbit` | -1 | 0 | -2 | -8 | 0 |
| `pi` | -8 | 0 | -11 | -56 | +2 |
| `mandelbrot` | -1 | 0 | -2 | -8 | 0 |
| `image-codec` | -25,758 | 0 | -34,314 | -340 | -4 |
| `ragdoll` | -59,367 | -32,720 | -231,862 | -232 | -2 |
| `blockfall` | -5,849 | -189 | -8,898 | -604 | -7 |
| `sort-bench-zig` | -51 | -6 | -94 | -120 | 0 |
| `grid-bench` | -1 | 0 | -2 | -208 | 0 |
| `julia-reference` | -4 | 0 | -6 | -28 | +2 |
| `wasi-hello` | -115 | -5 | -181 | -4,544 | -38 |
| `bench-usharp` | 0 | 0 | 0 | 0 | 0 |
| `bench-zig` | -1 | 0 | -2 | -8 | +1 |
| `wasm-bench-rs` | -271 | -39 | -544 | -144 | -4 |
| `wasm-bench-alloc-rs` | -10,652 | -986 | -19,894 | -1,356 | -22 |
| `udon-orbit-rs` | -1 | 0 | -2 | -8 | 0 |
| `bench-rs` | -1 | 0 | -2 | -8 | +1 |
| `sort-bench-rs` | -55 | -7 | -107 | -152 | 0 |
| `grid-bench-rs` | -1 | 0 | -2 | -592 | +1 |
| `bench-wasi-rs` | -270 | -4 | -381 | -3,476 | -17 |
| `rhai-bench-rs` | -6,758,894 | -983,026 | -13,507,659 | -100,124 | -331 |
| `bench-poly-matmul` | -768 | 0 | -1,024 | -48 | 0 |
| `bench-poly-stencil` | -4,928 | -1,232 | -12,320 | -104 | +4 |
| `bench-embench-crc32` | 0 | 0 | 0 | -8 | 0 |
| `bench-embench-sha256` | -283 | -64 | -676 | -284 | -7 |
| `bench-embench-fsm` | -12,081 | 0 | -16,108 | -48 | 0 |
| `bench-coremark-list` | 0 | 0 | 0 | -8 | +1 |
| `bench-algo-sort` | -13,326 | -1 | -17,773 | -156 | -4 |
| `bench-algo-dijkstra` | -2,496 | 0 | -3,332 | -160 | -4 |
| `bench-clbg-nbody` | 0 | 0 | 0 | -8 | +3 |
| `bench-clbg-bintree` | 0 | 0 | 0 | -8 | +1 |
| `bench-int64-mont` | 0 | 0 | 0 | -8 | 0 |
| `bench-vm-dispatch` | 0 | 0 | 0 | -8 | 0 |
| `bench-lz-codec` | 0 | 0 | 0 | -8 | +1 |
| `bench-kmp-search` | -15 | 0 | -20 | -48 | 0 |

## Typed store coalescing and conversion simplification

The comparison runs the same 35 guest fixtures through the optimizer before
(`a3b8308`) and after (`41ef1ff`) typed store coalescing and conversion simplification. The 14 standard kernels count the `Run` event.
The remaining workloads count their fixture's full event scenario.

| Metric | 14 kernels, base | 14 kernels, store and conversion passes | All 35, base | All 35, store and conversion passes |
|---|---:|---:|---:|---:|
| Executed instructions | 5,688,127 | 5,663,173 | 646,423,261 | 646,253,192 |
| Executed EXTERNs | 1,225,776 | 1,222,016 | 118,622,364 | 118,607,804 |
| Weighted cost | 14,558,998 | 14,506,066 | 1,613,613,714 | 1,613,216,338 |
| Code bytes | 243,156 | 242,308 | 11,514,936 | 11,509,356 |
| Heap slots | 2,350 | 2,348 | 59,691 | 59,647 |

Selected changes below subtract the base measurement from the result with both passes. Weighted cost fell or held
steady on all 35 workloads. The historical standard-suite baseline gives a
geometric mean weighted-cost ratio of 1.1612× across 14 kernels. The historical
all-suite baseline gives 1.0974× across the 27 workloads it contains.

| Workload | Executed instructions Δ | Executed EXTERNs Δ | Weighted cost Δ | Code bytes Δ | Heap slots Δ |
|---|---:|---:|---:|---:|---:|
| `ragdoll` | −64,626 | −10,771 | −236,962 | −192 | 0 |
| `rhai-bench-rs` | −80,434 | −22 | −107,348 | −3,224 | −44 |
| `bench-embench-fsm` | −9,894 | −3,298 | −26,384 | −240 | −1 |
| `bench-poly-matmul` | −12,288 | 0 | −16,384 | −80 | −1 |
| `bench-algo-dijkstra` | −2,484 | −414 | −9,108 | −48 | 0 |
| `bench-embench-sha256` | −270 | −45 | −990 | −240 | 0 |
| `bench-clbg-nbody` | 0 | 0 | 0 | −96 | +2 |
| `wasm-bench-alloc-rs` | 0 | 0 | 0 | 0 | +6 |
| `bench-algo-sort` | 0 | 0 | 0 | 0 | 0 |
| `bench-clbg-bintree` | 0 | 0 | 0 | 0 | 0 |

The descending tree stores illustrate the need for a lower-bound proof.
Their address expression includes `12 * i + 33160`, followed by offsets
four and eight bytes lower. For `i = −2763` those addresses are 4, 0, and
−4. The last store would fault after two writes. Seeing the highest offset
first is insufficient until the compiler can exclude that index.

The all-suite table uses a 1,162,341-byte Rhai guest. For comparison with the
pinned 1,162,332-byte guest in the value numbering and memory range analysis table, the checker reported zero
findings and the VM executed 613,235,466 instructions and 111,629,749 EXTERNs.
ReleaseFast translation and rendering of that pinned guest to `/dev/null`
took a median **0.629 s** across seven runs after one warm-up on CPU 0 of an
Intel Core i7-1270P (range 0.624–0.665 s). A separate seven-run sample on
CPU 2 during concurrent builds had a median of 1.540 s.

## Shadow-stack slots, loop expansion and recursive call sites

Revision `cb45426` adds scalar replacement for fixed shadow-stack slots, derived pointers for
ordered and multi-exit loops, counter substitution across unrolled copies, and
one level of self-recursion inlining. The reference builds use Zig 0.16.0,
Rust 1.94.0 and the portable Int64 contract. The table divides the reference
count by the count at `cb45426` and weights each workload equally.

| Reference | Workloads | Instructions | EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|---:|
| v0.3.2 | 27 | 1.1222× | 1.1194× | 1.1115× | 0.8414× | 1.0749× |
| `f83f850` | 27 | 1.0196× | 1.0211× | 1.0189× | 0.9526× | 0.9666× |
| v0.3.2 extended | 35 | 1.1019× | 1.0971× | 1.0917× | 0.8711× | 1.1036× |
| `f83f850` extended | 35 | 1.0174× | 1.0177× | 1.0166× | 0.9500× | 0.9677× |

The 35 rows use the archived Wasm guests and the UdonSharp assembly control.
Running the translator at `f83f850` reproduced all 35 snapshot rows exactly.
Against `f83f850`, the geometric mean code size grew 5.3% and heap slots grew 3.3%.
Instructions and EXTERNs below count the same events as [Combined Wasm, lowering and assembly optimizations](#combined-wasm-lowering-and-assembly-optimizations).

| Workload | v0.3.2 EXTERNs | `f83f850` EXTERNs | `cb45426` EXTERNs | `f83f850` → `cb45426` instructions | `f83f850` → `cb45426` weighted cost |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 7,669 | 7,305 | 7,307 | 38,491 → 38,442 | 93,234 → 93,201 |
| `udon-orbit` | 1,926 | 1,926 | 1,926 | 8,122 → 8,122 | 22,535 → 22,535 |
| `pi` | 65,317 | 65,257 | 65,257 | 315,800 → 315,800 | 807,120 → 807,120 |
| `mandelbrot` | 866,657 | 866,589 | 776,624 | 4,173,450 → 3,620,207 | 9,711,680 → 8,554,186 |
| `image-codec` | 381,514 | 365,511 | 365,511 | 1,658,892 → 1,658,892 | 4,167,068 → 4,167,068 |
| `ragdoll` | 2,471,337 | 2,331,359 | 2,319,371 | 10,047,080 → 9,999,128 | 28,229,880 → 28,110,000 |
| `blockfall` | 122,347 | 107,385 | 98,783 | 511,454 → 475,686 | 1,331,546 → 1,243,210 |
| `sort-bench-zig` | 652 | 652 | 652 | 3,472 → 3,472 | 8,267 → 8,267 |
| `grid-bench` | 125,555 | 125,560 | 125,560 | 543,838 → 543,838 | 1,326,166 → 1,326,166 |
| `julia-reference` | 620,767 | 584,463 | 550,167 | 2,517,341 → 2,372,873 | 6,169,132 → 5,806,179 |
| `wasi-hello` | 9,618 | 9,618 | 9,618 | 50,207 → 49,830 | 114,257 → 113,880 |
| `bench-usharp` | 686,199 | 686,199 | 686,199 | 3,656,398 → 3,656,398 | 8,863,942 → 8,863,942 |
| `bench-zig` | 153,673 | 153,561 | 148,749 | 1,165,623 → 1,109,312 | 2,289,341 → 2,193,146 |
| `wasm-bench-rs` | 7,826 | 7,623 | 7,587 | 39,049 → 39,423 | 99,329 → 99,701 |
| `wasm-bench-alloc-rs` | 121,996 | 114,840 | 114,868 | 569,192 → 569,844 | 1,462,086 → 1,463,094 |
| `udon-orbit-rs` | 1,628 | 1,626 | 1,626 | 6,916 → 6,916 | 18,626 → 18,626 |
| `bench-rs` | 149,492 | 149,380 | 144,568 | 1,086,889 → 1,034,759 | 2,167,282 → 2,075,268 |
| `sort-bench-rs` | 665 | 665 | 665 | 3,503 → 3,503 | 8,376 → 8,376 |
| `grid-bench-rs` | 122,265 | 122,267 | 122,267 | 545,050 → 545,050 | 1,314,245 → 1,314,245 |
| `bench-wasi-rs` | 94,575 | 94,273 | 92,941 | 560,702 → 537,198 | 1,196,175 → 1,161,471 |
| `rhai-bench-rs` | 118,927,412 | 112,612,797 | 112,612,797 | 620,074,722 → 620,074,718 | 1,543,408,358 → 1,543,408,354 |
| `bench-poly-matmul` | 64,609 | 53,601 | 53,585 | 235,071 → 222,770 | 618,953 → 602,477 |
| `bench-poly-stencil` | 86,098 | 70,962 | 70,962 | 308,844 → 308,844 | 848,912 → 848,912 |
| `bench-embench-crc32` | 165,895 | 112,647 | 112,647 | 452,655 → 452,655 | 1,138,808 → 1,138,808 |
| `bench-embench-sha256` | 46,391 | 45,364 | 45,364 | 184,008 → 184,008 | 474,239 → 474,239 |
| `bench-embench-fsm` | 119,239 | 101,410 | 101,410 | 534,614 → 534,614 | 1,256,541 → 1,256,541 |
| `bench-coremark-list` | 24,084 | 22,406 | 22,595 | 118,953 → 119,595 | 289,318 → 291,157 |
| `bench-algo-sort` | 152,390 | 107,602 | 106,717 | 518,876 → 518,489 | 1,411,664 → 1,407,018 |
| `bench-algo-dijkstra` | 107,627 | 97,768 | 97,764 | 442,576 → 442,575 | 1,143,551 → 1,143,531 |
| `bench-clbg-nbody` | 161,911 | 158,906 | 151,664 | 696,733 → 663,949 | 1,956,895 → 1,879,253 |
| `bench-clbg-bintree` | 66,025 | 64,730 | 64,730 | 355,354 → 356,634 | 929,344 → 931,264 |
| `bench-int64-mont` | 90,123 | 77,323 | 77,323 | 341,504 → 341,504 | 816,740 → 816,740 |
| `bench-vm-dispatch` | 36,121 | 29,233 | 29,233 | 151,023 → 151,023 | 364,609 → 364,609 |
| `bench-lz-codec` | 178,381 | 177,765 | 141,934 | 871,695 → 794,509 | 2,112,265 → 1,842,139 |
| `bench-kmp-search` | 140,200 | 107,356 | 107,332 | 510,118 → 510,034 | 1,248,412 → 1,248,188 |

The freshly compiled Rhai guest ran 620,078,416 instructions and 112,613,887 EXTERNs
for a weighted cost of 1,543,417,194. Its Wasm code contains different hash constants.
The archived Rhai guest used 10,034,588 code bytes and 47,677 heap slots
after translation, up from 9,990,448 bytes and 47,577 slots at `f83f850`.

The SROA toggle gave identical executed counts on all 35 freshly built
workloads. A 16-iteration read/increment/write loop over one i32 frame
slot used 570 instructions and 128 EXTERNs with SROA disabled. Enabling
SROA reduced those counts to 302 and 63, respectively, with loop unrolling
disabled in both runs. In the benchmark guests, escapes, indexed accesses
and possible alias writes restrict those savings.

With the other passes enabled, recursion peeling alone changed the
Zig `Fib` event from 507,715 to 486,433 instructions. For `Ack`,
EXTERNs fell from 38,000 to 34,520 and indirect jumps from
1,830 to 650. The `Tak` event kept the same executed counts.

## Four-copy loop endpoints and disjoint memory windows

The comparison adds loop endpoint and memory window optimizations (`e74709c`)
to the shadow-stack and loop expansion passes (`cb45426`). Both revisions use
the same archived Wasm guests and UdonSharp control. Across all 35 workloads, the geometric mean
speedups were 1.0070× for executed instructions, 1.0038× for EXTERNs and
1.0056× for weighted cost. Geometric mean code size and heap use increased
by 1.2% and 1.3%, respectively. Counts below use the same events as the
shadow-stack and loop expansion table.

| Workload | `f83f850` instructions | `cb45426` instructions | `e74709c` instructions | `cb45426` EXTERNs | `e74709c` EXTERNs |
|---|---:|---:|---:|---:|---:|
| `bench-poly-stencil` | 308,844 | 308,844 | 275,404 | 70,962 | 65,154 |
| `bench-poly-matmul` | 235,071 | 222,770 | 220,210 | 53,585 | 53,329 |
| `mandelbrot` | 4,173,450 | 3,620,207 | 3,516,117 | 776,624 | 770,842 |
| `julia-reference` | 2,517,341 | 2,372,873 | 2,322,116 | 550,167 | 539,587 |
| `bench-lz-codec` | 871,695 | 794,509 | 794,509 | 141,934 | 141,934 |
| `bench-coremark-list` | 118,953 | 119,595 | 118,316 | 22,595 | 22,336 |
| `bench-clbg-bintree` | 355,354 | 356,634 | 355,354 | 64,730 | 64,730 |
| `wasm-bench-rs` | 39,049 | 39,423 | 38,936 | 7,587 | 7,624 |
| `wasm-bench-alloc-rs` | 569,192 | 569,844 | 569,030 | 114,868 | 114,828 |

The stencil's four adjacent cells request 20 double loads in scalar order.
Their disjoint version reads 14 distinct doubles. The second loop body and
its range checks increase Udon code size from 5,880 to 8,812 bytes and
heap use from 89 to 132 slots. In the three-load sliding-window test,
eight iterations read 12 words with disjoint spans and 24 with overlap.
Both out-of-bounds reads and writes preserve the scalar prefix in memory.

The CoreMark list regression came from grouping a loop with an outward
exit and repeatedly testing its remaining distance. The new group backedge
uses one integer comparison. The binary-tree regression came from peeling
a recursive body that reads several node fields. Charging for those loads
restores the instruction and EXTERN counts at `f83f850`. In both Rust benchmarks,
two derived pointers each saved one addition and introduced one update.
The allocator also traverses unknown-length chains in which each load
supplies the next address. Keeping these traversals scalar brings its
instruction and EXTERN counts below those at `f83f850`. The Rust `wasm-bench-rs`
scenario saves 487 instructions relative to `cb45426` and uses 37 more
EXTERNs. The only matched workload with a higher instruction count is
the Zig `wasm-bench` scenario, up eight instructions and two EXTERNs.

Dijkstra's 3,104-byte shadow-stack frame has six fixed access shapes and
ten other frame references, including a call that receives the frame
address. The analysis at `cb45426` left at least one frame reference unclassified in all
nine recognized Rust allocator frames, 46 of 47 WASI frames, and 2,174 of
2,178 Rhai frames. Bounded subscript analysis lets a scalar slot survive a
disjoint indexed store. The SROA toggle gave the same executed counts on
Dijkstra, `wasm-bench-alloc-rs`, `bench-wasi-rs` and the archived Rhai
guest. On Rhai, enabling SROA added 356 code bytes and seven heap slots.

## Combined optimization suite

Weighted Udon VM cost fell on all 34 translated workloads. The UdonSharp control
gave identical counts. Relative to the v0.3.2 translator, weighted cost fell
11.2% on a geometric-mean basis across all 35 workloads and 17.8% across the
14 standard kernels. Across all 35, generated code grew 10.3% and heap use
fell 8.2% on the same per-workload basis.

The baseline is `c3d5aa0`, which added the benchmark harness to v0.3.2.
The combined translator is `6e52736`. The guests use Zig 0.16.0 and
Rust 1.94.0 with the portable Int64 target contract. The original baseline
covers 27 workloads. Its extended snapshot reproduces those rows and adds
the seven Rust examples and Rhai. The kernels measure the `Run` event.
The examples measure their full fixture scenarios, including `_start` for Rhai.

Each ratio divides the baseline measurement by the combined measurement.
The geometric means give every workload in a group equal weight. Weighted
cost is the emulator opcode score. Code bytes and heap slots measure static size.

| Workload group | Count | Instructions | EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|---:|
| All workloads | 35 | 1.1378× | 1.1303× | 1.1259× | 0.9069× | 1.0897× |
| Original default suite | 27 | 1.1648× | 1.1599× | 1.1520× | 0.8584× | 1.0452× |
| Standard kernels | 14 | 1.2321× | 1.2369× | 1.2170× | 0.8013× | 1.0154× |
| Examples including Rust and Rhai | 21 | 1.0790× | 1.0644× | 1.0689× | 0.9849× | 1.1423× |
| Additional Rust examples | 7 | 1.0475× | 1.0276× | 1.0376× | 1.0927× | 1.2204× |
| Rhai interpreter | 1 | 1.0778× | 1.0962× | 1.0717× | 1.0862× | 1.5196× |

CRC32 had the largest relative weighted-cost reduction (1.5341×), followed
by sort (1.4081×) and Montgomery multiplication (1.3691×). The stencil
kernel reduced its weighted cost from 994,816 to 757,392 while its code grew
from 2,284 to 8,576 bytes. Rhai saved 47,056,169 instructions and 10,431,862
EXTERN calls over its startup scenario.

The tables give baseline → combined counts for each workload.

### Standard kernels

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `bench-poly-matmul` | 276,031 → 219,442 | 64,609 → 53,329 | 724,937 → 597,101 | 2,844 → 6,660 | 90 → 103 |
| `bench-poly-stencil` | 365,340 → 273,996 | 86,098 → 64,802 | 994,816 → 757,392 | 2,284 → 8,576 | 82 → 130 |
| `bench-embench-crc32` | 722,991 → 452,655 | 165,895 → 112,647 | 1,747,064 → 1,138,808 | 1,856 → 3,456 | 70 → 92 |
| `bench-embench-sha256` | 189,324 → 166,740 | 46,391 → 41,507 | 486,106 → 431,722 | 97,764 → 93,472 | 373 → 402 |
| `bench-embench-fsm` | 605,378 → 512,639 | 119,239 → 98,112 | 1,427,773 → 1,214,049 | 4,948 → 4,832 | 123 → 107 |
| `bench-coremark-list` | 125,959 → 116,118 | 24,084 → 21,850 | 306,490 → 283,033 | 3,920 → 5,980 | 77 → 96 |
| `bench-algo-sort` | 767,452 → 502,508 | 152,390 → 106,716 | 1,951,147 → 1,385,705 | 30,488 → 7,052 | 386 → 120 |
| `bench-algo-dijkstra` | 479,708 → 417,433 | 107,627 → 90,745 | 1,238,351 → 1,080,869 | 6,988 → 9,784 | 130 → 153 |
| `bench-clbg-nbody` | 706,753 → 663,949 | 161,911 → 151,664 | 1,982,945 → 1,879,253 | 7,844 → 12,472 | 171 → 185 |
| `bench-clbg-bintree` | 363,065 → 355,070 | 66,025 → 64,674 | 944,376 → 928,244 | 67,572 → 64,240 | 1,001 → 704 |
| `bench-int64-mont` | 417,280 → 301,564 | 90,123 → 67,082 | 978,020 → 714,330 | 3,948 → 6,252 | 127 → 138 |
| `bench-vm-dispatch` | 190,164 → 151,023 | 36,121 → 29,233 | 450,429 → 364,609 | 2,188 → 2,584 | 83 → 87 |
| `bench-lz-codec` | 879,877 → 742,589 | 178,381 → 129,099 | 2,126,281 → 1,711,086 | 6,152 → 5,468 | 116 → 106 |
| `bench-kmp-search` | 616,854 → 510,019 | 140,200 → 107,332 | 1,527,580 → 1,248,168 | 4,144 → 4,852 | 97 → 97 |

### Application examples and interpreters

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `wasm-bench` | 41,949 → 36,870 | 7,669 → 6,952 | 98,939 → 88,623 | 94,280 → 77,252 | 998 → 694 |
| `udon-orbit` | 8,123 → 8,121 | 1,926 → 1,926 | 22,536 → 22,533 | 1,484 → 1,476 | 68 → 65 |
| `pi` | 316,043 → 312,959 | 65,317 → 64,551 | 807,724 → 800,039 | 4,908 → 4,512 | 106 → 110 |
| `mandelbrot` | 4,173,722 → 3,424,011 | 866,657 → 770,838 | 9,712,358 → 8,268,001 | 7,704 → 8,460 | 208 → 204 |
| `image-codec` | 1,776,984 → 1,605,780 | 381,514 → 359,163 | 4,388,274 → 4,055,518 | 24,504 → 23,840 | 295 → 289 |
| `ragdoll` | 10,590,085 → 9,839,738 | 2,471,337 → 2,266,264 | 29,538,386 → 27,555,497 | 21,660 → 28,812 | 306 → 321 |
| `blockfall` | 592,125 → 461,618 | 122,347 → 97,449 | 1,507,976 → 1,217,253 | 24,724 → 35,452 | 376 → 365 |
| `sort-bench-zig` | 3,473 → 3,414 | 652 → 646 | 8,268 → 8,144 | 16,124 → 15,928 | 127 → 118 |
| `grid-bench` | 543,844 → 543,788 | 125,555 → 125,548 | 1,326,081 → 1,325,966 | 36,988 → 45,500 | 260 → 309 |
| `julia-reference` | 2,662,611 → 2,309,878 | 620,767 → 539,585 | 6,532,247 → 5,675,471 | 10,056 → 15,496 | 175 → 183 |
| `wasi-hello` | 50,257 → 41,403 | 9,618 → 7,537 | 114,021 → 92,662 | 291,340 → 260,872 | 2,331 → 1,548 |
| `bench-usharp` | 3,656,398 → 3,656,398 | 686,199 → 686,199 | 8,863,942 → 8,863,942 | 8,396 → 8,396 | 171 → 171 |
| `bench-zig` | 1,204,697 → 1,109,311 | 153,673 → 148,749 | 2,341,962 → 2,193,144 | 90,216 → 98,008 | 1,297 → 940 |
| `wasm-bench-rs` | 39,723 → 37,572 | 7,826 → 7,425 | 100,108 → 95,106 | 37,148 → 21,060 | 660 → 390 |
| `wasm-bench-alloc-rs` | 626,326 → 556,565 | 121,996 → 113,255 | 1,568,046 → 1,436,121 | 76,340 → 78,736 | 713 → 607 |
| `udon-orbit-rs` | 6,928 → 6,915 | 1,628 → 1,626 | 18,661 → 18,624 | 1,320 → 1,224 | 66 → 64 |
| `bench-rs` | 1,125,963 → 1,034,758 | 149,492 → 144,568 | 2,219,903 → 2,075,266 | 93,028 → 100,536 | 1,357 → 974 |
| `sort-bench-rs` | 3,504 → 3,441 | 665 → 658 | 8,377 → 8,240 | 16,180 → 15,952 | 130 → 121 |
| `grid-bench-rs` | 545,067 → 545,041 | 122,265 → 122,262 | 1,314,234 → 1,314,166 | 45,072 → 46,720 | 294 → 316 |
| `bench-wasi-rs` | 561,915 → 536,294 | 94,575 → 92,874 | 1,198,871 → 1,159,284 | 553,648 → 497,124 | 3,306 → 2,341 |
| `rhai-bench-rs` | 651,958,367 → 604,902,198 | 118,927,412 → 108,495,550 | 1,611,670,382 → 1,503,785,105 | 10,319,992 → 9,500,648 | 68,128 → 44,834 |

## Direct mutual tail calls

The `run` event calls `even(512)` and logs the result, 1, through
`UnityEngineDebug.__Log__SystemObject__SystemVoid`. Each of `even` and
`odd` tests its single `i32` parameter with `i32.eqz`, returns its base
case inside the `if`, then subtracts one and calls the other function.
The two versions differ only in that final instruction. Counts include
initialization and logging for one event in the strict emulator.

| Final instruction | Udon code bytes | Heap slots | Executed instructions | Executed externs |
|---|---:|---:|---:|---:|
| `call` followed by function end | 408 | 17 | 6,685 | 1,027 |
| `return_call` | 412 | 17 | 6,941 | 1,027 |

The ordinary calls park return addresses on the VM stack. The explicit
tail calls forward one continuation across all 512 transfers, keeping
stack use constant. They execute 256 more instructions in this scenario
and make the same number of extern calls.

## Fixed-width SIMD dot product

Both kernels reduce 32 signed 16-bit products from the same two 64-byte
arrays to an `i32` result global. The scalar loop reads two signed
halfwords per iteration. The SIMD loop reads two vectors, uses
`i32x4.dot_i16x8_s` and accumulates four lanes before reducing them.
These figures cover one `dot` event after initialization, with default
translator options, in standalone modules containing just the kernel,
memory, result global and an empty initialization event.

| Kernel | Heap slots | Code bytes | Executed Udon instructions | Executed externs |
|---|---:|---:|---:|---:|
| Scalar | 38 | 1,660 | 1,021 | 263 |
| Fixed-width SIMD | 65 | 3,988 | 1,665 | 385 |

The SIMD loop makes four iterations. Unpacking the lanes and checking the
vector memory ranges account for the higher instruction count. The
[SIMD specification](spec_simd.md) describes the lowering and conformance cases.

## Exception handling

Compared with `7c49c37`, all 13 default examples and all 14 standard benchmarks
had identical Udon heap slots, code bytes, static instructions and externs,
and executed instructions and externs. Both revisions used Zig 0.16.0 and
`zig build stats -Doptimize=ReleaseFast -- --suite all` with default optimizations.

| Example | Heap slots before / after | Code bytes before / after | Executed instructions before / after | Executed externs before / after |
|---|---:|---:|---:|---:|
| `bench-zig` | 945 / 945 | 98,056 / 98,056 | 1,109,314 / 1,109,314 | 148,750 / 148,750 |
| `wasi-hello` | 1,552 / 1,552 | 261,500 / 261,500 | 41,421 / 41,421 | 7,541 / 7,541 |

A normally returning call to a potentially throwing function executes two
additional instructions and zero additional externs for the exception check.
The caller performs the check after restoring its recursion frame.

## Memory64 and atomic address checks

With the portable translator defaults, all 13 example benchmarks and all
14 standard benchmarks matched commit `1ef2a89` on identical guest binaries.
The full snapshots matched, including heap slots, code size, executed
instructions, executed externs and weighted cost.

The optional Linux fixture uses shared memory. Its atomic accesses check
natural alignment, and `memory.atomic.notify` checks the addressed word.
Both measurements used the same 29,966,656-byte kernel and boot scenario.

| Linux boot metric | `1ef2a89` | With atomic address checks |
|---|---:|---:|
| Static instructions | 2,989,493 | 3,010,573 |
| Executed instructions | 202,167,014 | 202,224,760 |
| Executed externs | 40,407,245 | 40,418,952 |

## Cooperative scheduling

All 13 default examples and all 14 standard benchmarks produced the same
Udon code and assembly sizes, heap sizes, static instruction counts and
per-event execution counts as the Memory64 revision (`f587c3d`). The atomic
store/load fixture in `src/translator/threads_tests.zig` measures the cost
of requesting a scheduler even for a single participant. It stores 7 at
address 0 and copies it to address 4 using an atomic load. Counts include
initialization and the first `run` event.

| Mode | Heap slots | Code bytes | Executed instructions | Executed externs |
|---|---:|---:|---:|---:|
| Default single-thread rewrite | 15 | 228 | 28 | 5 |
| Cooperative, one slot and quantum 1 | 88 | 3,200 | 446 | 78 |

## Modular arithmetic and join optimizations

Measured against `v0.4.0` (`eb4840e`) with Zig 0.16.0 and
`zig build stats -Doptimize=ReleaseFast -- --suite all`. Standard-suite
execution counts cover `Run`. The ratios are geometric means of
baseline divided by current, so values above 1 indicate a reduction.

| Suite | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| Standard suite (14) | 1.0184× | 1.0187× | 1.0179× | 1.0089× | 0.9971× |
| All (27) | 1.0098× | 1.0096× | 1.0094× | 1.0048× | 0.9985× |

Before → after counts for workloads with a change in any of the five metrics

| Workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `ragdoll` | 9,839,741 → 9,838,742 | 2,266,265 → 2,266,265 | 27,555,508 → 27,554,176 | 28,860 → 28,840 | 325 → 325 |
| `blockfall` | 461,621 → 461,432 | 97,450 → 97,450 | 1,217,264 → 1,217,012 | 35,500 → 35,480 | 369 → 369 |
| `sort-bench-zig` | 3,417 → 3,393 | 647 → 647 | 8,155 → 8,123 | 15,976 → 15,896 | 122 → 122 |
| `wasi-hello` | 41,421 → 41,421 | 7,541 → 7,541 | 92,721 → 92,721 | 261,500 → 261,480 | 1,552 → 1,552 |
| `bench-zig` | 1,109,314 → 1,109,275 | 148,750 → 148,750 | 2,193,155 → 2,193,103 | 98,056 → 98,036 | 945 → 945 |
| `bench-embench-crc32` | 452,655 → 387,119 | 112,647 → 96,263 | 1,138,808 → 974,968 | 3,504 → 3,248 | 96 → 94 |
| `bench-embench-fsm` | 512,639 → 471,631 | 98,112 → 88,604 | 1,214,049 → 1,115,099 | 4,880 → 4,688 | 111 → 118 |
| `bench-vm-dispatch` | 151,023 → 148,791 | 29,233 → 29,233 | 364,609 → 361,633 | 2,632 → 2,612 | 91 → 91 |

Across all 27 workloads, executed instructions, executed EXTERNs, weighted
cost, and code bytes either fell or stayed flat. The FSM's translated
comparison constants and wide mask initialization add seven heap slots.

Each ablation runs with a single pass disabled and measures its effect
against the build with all four enabled. Ratios are disabled divided
by enabled.

| Disabled pass and suite | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `offset_comparisons` (standard) | 1.0048× | 1.0063× | 1.0051× | 1.0014× | 0.9975× |
| `offset_comparisons` (all) | 1.0025× | 1.0033× | 1.0026× | 1.0008× | 0.9987× |
| `merge_copies` (standard) | 1.0015× | 1.0000× | 1.0008× | 1.0012× | 1.0000× |
| `merge_copies` (all) | 1.0011× | 1.0000× | 1.0006× | 1.0008× | 1.0000× |
| `merge_wrap_masks` (standard) | 1.0008× | 1.0011× | 1.0008× | 1.0008× | 0.9982× |
| `merge_wrap_masks` (all) | 1.0004× | 1.0005× | 1.0004× | 1.0004× | 0.9990× |
| `masked_negation` (standard) | 1.0112× | 1.0113× | 1.0112× | 1.0054× | 1.0015× |
| `masked_negation` (all) | 1.0058× | 1.0058× | 1.0058× | 1.0028× | 1.0008× |

Exact ablation deltas for workloads that changed, in the same column
order. Positive deltas show what enabling the pass saved.

| Disabled pass and workload | Executed instructions | Executed EXTERNs | Weighted cost | Code bytes | Heap slots |
|---|---:|---:|---:|---:|---:|
| `offset_comparisons` / `bench-embench-fsm` | +32,752 | +8,188 | +81,880 | +96 | -4 |
| `merge_copies` / `ragdoll` | +999 | 0 | +1,332 | +20 | 0 |
| `merge_copies` / `blockfall` | +189 | 0 | +252 | +20 | 0 |
| `merge_copies` / `sort-bench-zig` | +24 | 0 | +32 | +80 | 0 |
| `merge_copies` / `wasi-hello` | 0 | 0 | 0 | +20 | 0 |
| `merge_copies` / `bench-zig` | +39 | 0 | +52 | +20 | 0 |
| `merge_copies` / `bench-embench-fsm` | +2,975 | 0 | +3,868 | +40 | 0 |
| `merge_copies` / `bench-vm-dispatch` | +2,232 | 0 | +2,976 | +20 | 0 |
| `merge_wrap_masks` / `bench-embench-fsm` | +5,281 | +1,320 | +13,202 | +56 | -3 |
| `masked_negation` / `bench-embench-crc32` | +65,536 | +16,384 | +163,840 | +256 | +2 |

## Scalable liveness and typed memory lowering

The baseline is `c7cb4eb`. Both revisions used Zig 0.16.0,
`-Doptimize=ReleaseFast`, the same node catalog, and the stock fixture
scenarios. The second run enabled `-Drust -Drhai -Dmruby` and selected
`--suite examples --filter bench`. Counters use the usual measurement
boundaries. A paired cell gives baseline → current. A single number gives
the value shared by both revisions.

### Suite totals

| Suite | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---:|---:|---:|---:|---:|---:|
| `std-bench` (14 workloads) | 2,589 | 29,895 | 235,884 | 5,276,969 | 1,112,900 | 13,468,603 |
| `all` (27 workloads) | 7,967 → 7,968 | 110,071 → 109,957 | 861,324 → 860,444 | 28,629,100 → 28,627,608 | 6,188,331 → 6,188,022 | 73,634,045 → 73,630,751 |
| `examples --filter bench` with Rust, Rhai and mruby (13 workloads) | 66,387 → 66,315 | 1,825,898 → 1,819,185 | 14,218,056 → 14,167,856 | 722,014,848 → 719,250,063 | 134,766,813 → 134,733,276 | 1,819,879,554 → 1,816,054,189 |

### All workloads

| Workload | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---:|---:|---:|---:|---:|---:|
| `wasm-bench` | 700 | 9,953 | 77,504 | 36,888 | 6,956 | 88,682 |
| `udon-orbit` | 70 | 193 | 1,524 | 8,124 | 1,927 | 22,544 |
| `pi` | 114 | 577 | 4,560 | 312,962 | 64,552 | 800,050 |
| `mandelbrot` | 209 | 1,082 | 8,508 | 3,424,014 | 770,839 | 8,268,012 |
| `image-codec` | 299 | 3,054 → 3,038 | 24,124 → 24,004 | 1,605,810 → 1,605,778 | 359,170 → 359,164 | 4,055,618 → 4,055,550 |
| `ragdoll` | 325 | 3,644 | 28,840 | 9,838,742 | 2,266,265 | 27,554,176 |
| `blockfall` | 369 → 370 | 4,499 → 4,401 | 35,480 → 34,720 | 461,432 → 459,972 | 97,450 → 97,147 | 1,217,012 → 1,213,786 |
| `sort-bench-zig` | 122 | 2,009 | 15,896 | 3,393 | 647 | 8,123 |
| `grid-bench` | 314 | 5,757 | 45,548 | 543,791 | 125,549 | 1,325,977 |
| `julia-reference` | 188 | 1,954 | 15,544 | 2,309,881 | 539,586 | 5,675,482 |
| `wasi-hello` | 1,552 | 33,406 | 261,480 | 41,421 | 7,541 | 92,721 |
| `bench-usharp` | 171 | 1,091 | 8,396 | 3,656,398 | 686,199 | 8,863,942 |
| `bench-zig` | 945 | 12,957 | 98,036 | 1,109,275 | 148,750 | 2,193,103 |
| `bench-poly-matmul` | 108 | 849 | 6,708 | 219,442 | 53,329 | 597,101 |
| `bench-poly-stencil` | 135 | 1,088 | 8,624 | 273,996 | 64,802 | 757,392 |
| `bench-embench-crc32` | 94 | 410 | 3,248 | 387,119 | 96,263 | 974,968 |
| `bench-embench-sha256` | 406 | 11,703 | 93,520 | 166,740 | 41,507 | 431,722 |
| `bench-embench-fsm` | 118 | 600 | 4,688 | 471,631 | 88,604 | 1,115,099 |
| `bench-coremark-list` | 100 | 770 | 6,028 | 116,118 | 21,850 | 283,033 |
| `bench-algo-sort` | 125 | 902 | 7,100 | 502,508 | 106,716 | 1,385,705 |
| `bench-algo-dijkstra` | 157 | 1,241 | 9,832 | 417,433 | 90,745 | 1,080,869 |
| `bench-clbg-nbody` | 190 | 1,576 | 12,520 | 663,949 | 151,664 | 1,879,253 |
| `bench-clbg-bintree` | 709 | 8,283 | 64,288 | 355,070 | 64,674 | 928,244 |
| `bench-int64-mont` | 143 | 800 | 6,300 | 301,564 | 67,082 | 714,330 |
| `bench-vm-dispatch` | 91 | 338 | 2,612 | 148,791 | 29,233 | 361,633 |
| `bench-lz-codec` | 111 | 708 | 5,516 | 742,589 | 129,099 | 1,711,086 |
| `bench-kmp-search` | 102 | 627 | 4,900 | 510,019 | 107,332 | 1,248,168 |

### Examples with Rust, Rhai and mruby enabled

| Workload | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---:|---:|---:|---:|---:|---:|
| `wasm-bench` | 700 | 9,953 | 77,504 | 36,888 | 6,956 | 88,682 |
| `sort-bench-zig` | 122 | 2,009 | 15,896 | 3,393 | 647 | 8,123 |
| `grid-bench` | 314 | 5,757 | 45,548 | 543,791 | 125,549 | 1,325,977 |
| `bench-usharp` | 171 | 1,091 | 8,396 | 3,656,398 | 686,199 | 8,863,942 |
| `bench-zig` | 945 | 12,957 | 98,036 | 1,109,275 | 148,750 | 2,193,103 |
| `wasm-bench-rs` | 390 | 2,735 → 2,722 | 21,060 → 20,960 | 37,572 → 37,559 | 7,425 → 7,422 | 95,106 → 95,076 |
| `wasm-bench-alloc-rs` | 606 → 611 | 10,043 → 10,039 | 78,612 → 78,580 | 555,440 → 554,818 | 113,255 → 113,047 | 1,434,621 → 1,432,967 |
| `bench-rs` | 974 | 13,289 | 100,516 | 1,034,719 | 144,568 | 2,075,214 |
| `sort-bench-rs` | 121 | 2,005 | 15,872 | 3,417 | 658 | 8,208 |
| `grid-bench-rs` | 316 | 5,923 | 46,700 | 545,029 | 122,262 | 1,314,150 |
| `bench-wasi-rs` | 2,347 → 2,345 | 63,648 → 63,594 | 497,244 → 496,824 | 536,306 → 536,276 | 92,878 → 92,872 | 1,159,335 → 1,159,266 |
| `rhai-bench-rs` | 44,841 → 44,918 | 1,222,004 → 1,216,785 | 9,500,788 → 9,461,500 | 604,932,094 → 602,566,184 | 108,503,374 → 108,492,581 | 1,503,863,055 → 1,500,659,668 |
| `mruby-bench` | 14,540 → 14,388 | 474,484 → 473,061 | 3,711,884 → 3,701,524 | 109,020,526 → 108,622,316 | 24,814,292 → 24,791,765 | 297,450,038 → 296,829,813 |

### Per-pass ablations

A positive count means enabling the pass saved
that many instructions, calls, or bytes. Heap deltas use the same
convention.

| Disabled pass | Workload | Heap slots | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---|---:|---:|---:|---:|---:|
| `unsigned_memory` | `image-codec` | 0 | +120 | +32 | +6 | +68 |
| `unsigned_memory` | `blockfall` | -1 | +760 | +1,460 | +303 | +3,226 |
| `scalable_liveness` | `rhai-bench-rs` | -10 | +12,860 | +2,313,782 | +37 | +3,085,184 |
| `scalable_liveness` | `mruby-bench` | -1 | +5,048 | +330,604 | 0 | +439,982 |
| `unsigned_memory` | `wasm-bench-rs` | 0 | +100 | +13 | +3 | +30 |
| `unsigned_memory` | `bench-wasi-rs` | +2 | +420 | +30 | +6 | +69 |
| `unsigned_memory` | `rhai-bench-rs` | 0 | +25,820 | +52,055 | +10,729 | +118,027 |
| `unsigned_memory` | `mruby-bench` | 0 | +5,192 | +1,279 | +417 | +3,378 |
| `short_operators` | `wasm-bench-alloc-rs` | -5 | +32 | +622 | +208 | +1,654 |
| `short_operators` | `rhai-bench-rs` | -67 | +608 | +73 | +27 | +176 |
| `short_operators` | `mruby-bench` | +153 | +120 | +66,327 | +22,110 | +176,865 |

The standard suite produced the same counts for every ablation.

The 100,000-block regression test caps the liveness analysis allocator
at 32 MiB and checks that dead-write elimination and merge-copy
retargeting still run. The workload tables measure generated Udon code
and VM counters.

## Address guards, memory transfers, and halfword locals

The baseline is `2f65ad7` from PR #18. Both revisions used Zig 0.16.0,
`-Doptimize=ReleaseFast`, the same node catalog, and the stock fixture
scenarios. The interpreter suite also enabled `-Drust -Drhai -Dmruby`.
Each pair gives baseline → current. A single number is the shared value.

### Suite totals

| Workload | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---:|---:|---:|---:|---:|---:|
| `std-bench` (14 workloads) | 2,589 → 2,588 | 29,895 → 29,769 | 235,884 → 234,876 | 5,276,969 → 5,170,946 | 1,112,900 → 1,088,961 | 13,468,603 → 13,139,401 |
| `all` (27 workloads) | 7,968 → 7,973 | 109,957 → 109,819 | 860,444 → 859,344 | 28,627,608 → 28,521,582 | 6,188,022 → 6,164,083 | 73,630,751 → 73,301,548 |
| `examples --filter bench` with Rust, Rhai and mruby (13 workloads) | 66,315 → 66,376 | 1,819,185 → 1,819,061 | 14,167,856 → 14,166,876 | 719,306,084 → 719,300,206 | 134,740,431 → 134,738,506 | 1,816,254,047 → 1,816,238,586 |

### Changed workloads

| Workload | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---:|---:|---:|---:|---:|---:|
| `wasi-hello` | 1,552 → 1,558 | 33,406 → 33,394 | 261,480 → 261,388 | 41,421 → 41,418 | 7,541 | 92,721 → 92,720 |
| `bench-embench-fsm` | 118 | 600 → 594 | 4,688 → 4,640 | 471,631 → 471,628 | 88,604 → 88,603 | 1,115,099 → 1,115,091 |
| `bench-algo-sort` | 125 → 124 | 902 → 842 | 7,100 → 6,620 | 502,508 → 408,488 | 106,716 → 84,778 | 1,385,705 → 1,100,511 |
| `bench-clbg-nbody` | 190 | 1,576 → 1,516 | 12,520 → 12,040 | 663,949 → 651,949 | 151,664 → 149,664 | 1,879,253 → 1,835,253 |
| `wasm-bench-alloc-rs` | 611 → 610 | 10,039 → 10,037 | 78,580 → 78,564 | 554,818 → 554,813 | 113,047 → 113,045 | 1,432,967 → 1,432,956 |
| `bench-wasi-rs` | 2,345 → 2,346 | 63,594 | 496,824 | 536,276 | 92,872 | 1,159,266 |
| `rhai-bench-rs` | 44,918 → 44,938 | 1,216,785 → 1,216,679 | 9,461,500 → 9,460,664 | 602,622,205 → 602,618,097 | 108,499,736 → 108,498,402 | 1,500,859,526 → 1,500,848,778 |
| `mruby-bench` | 14,388 → 14,429 | 473,061 → 473,045 | 3,701,524 → 3,701,396 | 108,622,316 → 108,620,551 | 24,791,765 → 24,791,176 | 296,829,813 → 296,825,111 |

### Per-pass ablations

Each run used the Rust, Rhai and mruby build and disabled one pass with
`--without`. Differences are relative to the fully enabled build.
A positive delta is an increase with that pass disabled. The table
includes every changed workload from the baseline suites.

| Disabled pass | Workload | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---|---:|---:|---:|---:|---:|---:|
| `guard_elimination` | `wasm-bench-alloc-rs` | 0 | +3 | +24 | +6 | +2 | +16 |
| `guard_elimination` | `mruby-bench` | 0 | +3 | +24 | 0 | 0 | 0 |
| `load_skipping_store_packing` | `bench-clbg-nbody` | 0 | +60 | +480 | +12,000 | +2,000 | +44,000 |
| `relative_aligned_swaps` | `bench-algo-sort` | +1 | +60 | +480 | +94,020 | +21,938 | +285,194 |
| `short_locals` | `wasi-hello` | -6 | +12 | +92 | +3 | 0 | +1 |
| `short_locals` | `wasm-bench-alloc-rs` | +1 | -1 | -8 | -1 | 0 | -5 |
| `short_locals` | `bench-wasi-rs` | -1 | 0 | 0 | 0 | 0 | 0 |
| `short_locals` | `rhai-bench-rs` | -20 | +106 | +836 | +4,108 | +1,334 | +10,748 |
| `short_locals` | `mruby-bench` | -41 | +13 | +104 | +1,765 | +589 | +4,702 |

## Interprocedural dataflow, value folding, loop reassociation, and scoped frame typing

The baseline is `7c08ab1` on `main`. Both revisions used Zig 0.16.0,
`-Doptimize=ReleaseFast`, `-Drust -Drhai -Dmruby`, the same node catalog,
and the stock fixture scenarios. Each pair gives baseline → current.

### Suite totals

| Suite | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---:|---:|---:|---:|---:|---:|
| `std-bench` (14 workloads) | 2,588 → 2,589 | 29,769 → 29,751 | 234,876 → 234,748 | 5,170,946 → 5,142,586 | 1,088,961 → 1,085,890 | 13,139,401 → 13,087,762 |
| `all` with Rust, Rhai and mruby (36 workloads) | 72,161 → 72,136 | 1,897,268 → 1,893,594 | 14,782,064 → 14,754,248 | 742,419,602 → 738,424,677 | 139,928,270 → 139,069,880 | 1,876,870,513 → 1,866,325,391 |

Standard-suite geometric means (instructions / externs / weighted cost / code bytes / heap slots): `1.0050× / 1.0025× / 1.0035× / 1.0011× / 0.9995×`.
All-suite geometric means (36 workloads): `1.0021× / 1.0012× / 1.0016× / 1.0018× / 0.9997×`.

### Changed workloads

| Workload | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---:|---:|---:|---:|---:|---:|
| `wasm-bench` | 700 → 702 | 9,953 → 9,886 | 77,504 → 76,980 | 36,888 → 36,974 | 6,956 → 6,979 | 88,682 → 88,904 |
| `mandelbrot` | 209 → 210 | 1,082 → 1,078 | 8,508 → 8,476 | 3,424,014 → 3,424,006 | 770,839 → 770,837 | 8,268,012 → 8,267,992 |
| `image-codec` | 299 → 299 | 3,038 → 3,034 | 24,004 → 23,972 | 1,605,778 → 1,605,682 | 359,164 → 359,140 | 4,055,550 → 4,055,310 |
| `ragdoll` | 325 → 325 | 3,644 → 3,638 | 28,840 → 28,800 | 9,838,742 → 9,837,914 | 2,266,265 → 2,266,265 | 27,554,176 → 27,553,072 |
| `blockfall` | 370 → 371 | 4,401 → 4,369 | 34,720 → 34,464 | 459,972 → 459,232 | 97,147 → 96,962 | 1,213,786 → 1,211,936 |
| `grid-bench` | 314 → 314 | 5,757 → 5,714 | 45,548 → 45,212 | 543,791 → 543,791 | 125,549 → 125,549 | 1,325,977 → 1,325,977 |
| `wasi-hello` | 1,558 → 1,557 | 33,394 → 33,270 | 261,388 → 260,388 | 41,418 → 41,402 | 7,541 → 7,536 | 92,720 → 92,669 |
| `wasm-bench-alloc-rs` | 610 → 612 | 10,037 → 10,042 | 78,564 → 78,596 | 554,813 → 555,086 | 113,045 → 113,045 | 1,432,956 → 1,433,332 |
| `grid-bench-rs` | 316 → 316 | 5,923 → 5,855 | 46,700 → 46,192 | 545,029 → 545,029 | 122,262 → 122,262 | 1,314,150 → 1,314,150 |
| `bench-wasi-rs` | 2,346 → 2,332 | 63,594 → 63,475 | 496,824 → 495,872 | 536,276 → 536,219 | 92,872 → 92,853 | 1,159,266 → 1,159,078 |
| `rhai-bench-rs` | 44,938 → 44,958 | 1,216,679 → 1,214,644 | 9,460,664 → 9,445,832 | 602,558,741 → 598,740,986 | 108,490,558 → 107,684,606 | 1,500,640,360 → 1,490,543,589 |
| `mruby-bench` | 14,429 → 14,392 | 473,045 → 471,886 | 3,701,396 → 3,692,188 | 108,620,551 → 108,473,127 | 24,791,176 → 24,742,021 | 296,825,111 → 296,431,254 |
| `bench-algo-sort` | 124 → 124 | 842 → 835 | 6,620 → 6,572 | 408,488 → 400,150 | 84,778 → 84,778 | 1,100,511 → 1,089,653 |
| `bench-algo-dijkstra` | 157 → 158 | 1,241 → 1,230 | 9,832 → 9,752 | 417,433 → 397,411 | 90,745 → 87,674 | 1,080,869 → 1,040,088 |

In addition to the instruction and extern reductions, `scoped_frame_types`
eliminates all boxed `SystemObjectArray` recursive-frame accesses in both
interpreter workloads (`8,281,696 → 0` in `rhai-bench-rs` and
`1,099,150 → 0` in `mruby-bench`), keeping every `Int32` spill in typed
`SystemInt32Array` columns.

### Per-pass ablations

Each run disabled one pass with `--without`. A positive delta means
disabling the pass increased that counter relative to the enabled build.

| Disabled pass | Workload | Heap slots | Static instructions | Code bytes | Executed instructions | Executed externs | Weighted cost |
|---|---|---:|---:|---:|---:|---:|---:|
| `interproc_dataflow` | `wasm-bench` | 0 | +60 | +476 | +14 | +2 | +28 |
| `interproc_dataflow` | `blockfall` | 0 | +28 | +224 | +160 | +40 | +400 |
| `interproc_dataflow` | `wasi-hello` | 0 | +103 | +832 | +7 | +2 | +18 |
| `interproc_dataflow` | `bench-wasi-rs` | 0 | +59 | +472 | +21 | +7 | +56 |
| `interproc_dataflow` | `rhai-bench-rs` | -40 | +1,685 | +12,128 | +3,673,191 | +764,294 | +9,702,750 |
| `interproc_dataflow` | `mruby-bench` | +1 | +1,036 | +8,252 | +146,194 | +48,745 | +390,478 |
| `value_folding` | `wasm-bench` | 0 | +7 | +48 | 0 | 0 | 0 |
| `value_folding` | `ragdoll` | 0 | +6 | +40 | +828 | 0 | +1,104 |
| `value_folding` | `grid-bench` | 0 | +7 | +48 | 0 | 0 | 0 |
| `value_folding` | `wasm-bench-alloc-rs` | -2 | -5 | -32 | -273 | 0 | -376 |
| `value_folding` | `grid-bench-rs` | 0 | +35 | +240 | 0 | 0 | 0 |
| `value_folding` | `rhai-bench-rs` | -1 | +225 | +1,704 | 0 | 0 | 0 |
| `value_folding` | `mruby-bench` | 0 | +24 | +164 | 0 | 0 | 0 |
| `value_folding` | `bench-algo-sort` | 0 | +7 | +48 | +8,338 | 0 | +10,858 |
| `value_folding` | `bench-algo-dijkstra` | 0 | +7 | +48 | +7,738 | 0 | +10,071 |
| `loop_reassoc` | `wasm-bench` | -2 | 0 | 0 | -100 | -25 | -250 |
| `loop_reassoc` | `mandelbrot` | -1 | +4 | +32 | +8 | +2 | +20 |
| `loop_reassoc` | `image-codec` | 0 | +4 | +32 | +96 | +24 | +240 |
| `loop_reassoc` | `blockfall` | -1 | +4 | +32 | +580 | +145 | +1,450 |
| `loop_reassoc` | `grid-bench` | 0 | +36 | +288 | 0 | 0 | 0 |
| `loop_reassoc` | `wasi-hello` | -5 | +12 | +96 | 0 | 0 | 0 |
| `loop_reassoc` | `grid-bench-rs` | 0 | +33 | +268 | 0 | 0 | 0 |
| `loop_reassoc` | `bench-wasi-rs` | -1 | +24 | +192 | 0 | 0 | 0 |
| `loop_reassoc` | `rhai-bench-rs` | -5 | +56 | +448 | 0 | 0 | 0 |
| `loop_reassoc` | `mruby-bench` | 0 | 0 | 0 | +1,131 | +377 | +3,016 |
| `loop_reassoc` | `bench-algo-dijkstra` | -1 | +4 | +32 | +12,284 | +3,071 | +30,710 |
| `scoped_frame_types` | `wasi-hello` | +6 | +10 | +84 | +9 | +3 | +33 |
| `scoped_frame_types` | `bench-wasi-rs` | +15 | +36 | +288 | +36 | +12 | +132 |
| `scoped_frame_types` | `rhai-bench-rs` | +28 | +75 | +600 | +75 | +25 | +275 |
| `scoped_frame_types` | `mruby-bench` | +36 | +99 | +792 | +99 | +33 | +363 |

## How the numbers are produced

```sh
zig build stats -- --suite std-bench         # standard-suite baseline (Markdown)
zig build stats -Drust -- --suite examples   # existing examples
zig build stats -Drust -Drhai -Dmruby        # … with the Rhai and mruby interpreters
zig build stats -Dlinux=vmlinux.wasm         # … with a Linux kernel (examples/linux)
zig build stats -Drust -- --profile wasm-bench   # plus an extern profile
zig build stats -- --emit zig-out            # also write each .uasm
```

`test/fixtures.zig` defines each example's scenario; `test/stats.zig` runs
the same scenarios that `test/examples_test.zig` verifies. Static columns
come from the checker's independent count of the output. Integration tests
cross-check heap slots, instruction count, and code bytes with the
translator's `Asm.Stats`. Dynamic columns come from the emulator's
`Vm.stats`.

Baseline rows were measured by running the output of the translator at
commit `7d44799` through the same emulator.
