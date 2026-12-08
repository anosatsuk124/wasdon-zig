# WebAssembly-to-Udon benchmark methodology

The standard suite measures how Wasdon translates a fixed set of WebAssembly
workloads to Udon. Use its deterministic counters to compare translator
revisions and isolate optimization effects. Read the raw per-benchmark results
alongside the suite summary. A change that helps dense arithmetic can still
increase dispatch cost or run a program out of heap slots.

## Workloads and correctness

Each workload is a self-contained Zig program under
[`examples/std-bench/`](../examples/std-bench/). Zig 0.16.0 builds the guest
for `wasm32-freestanding` at `-OReleaseSmall`, using the repository's MVP
target plus `bulk_memory_opt`, `sign_ext`, `nontrapping_fptoint`, and
`mutable_globals`. The fixtures supply one fixed seed. The default
translation is calibrated for approximately 50,000–1,000,000 executed Udon
instructions in each `Run`. The kernels use local input sizes and scoring,
so their results describe Wasdon's workloads and cannot be compared to
published scores for the upstream suites.

| Benchmark | Category | Kernel and observed result |
|---|---|---|
| `bench-poly-matmul` | `dense_numeric` | Two 16 × 16 matrix products, in `i32` and `f32`. Compares every output element. |
| `bench-poly-stencil` | `dense_numeric` | Eight passes of a 24 × 24 five-point Jacobi stencil with fixed boundaries. Compares the final `f64` grid. |
| `bench-embench-crc32` | `bit_manipulation` | Table-driven and bitwise CRC-32 of 2,048 bytes. Compares both CRCs and checks that the two algorithms agree. |
| `bench-embench-sha256` | `bit_manipulation` | Zig's SHA-256 over 511 bytes, including message padding and multiple compression blocks. Compares all 32 digest bytes. |
| `bench-embench-fsm` | `control_flow` | Eight-state lexer over 3,072 bytes. Compares counts per state and a digest of the transition sequence. |
| `bench-coremark-list` | `data_structures` | Insert, traverse, reverse, and merge-sort an arena-backed linked list of 128 nodes. Compares the traversal checksum and all sorted keys. |
| `bench-algo-sort` | `data_structures` | Recursive quicksort and iterative heapsort on identical 256-element arrays. Compares both sorted outputs. |
| `bench-algo-dijkstra` | `data_structures` | Shortest paths from four sources in a 64-vertex weighted graph, using a binary min-heap. Compares all distances. |
| `bench-clbg-nbody` | `dense_numeric` | Five-body double-precision orbital simulation with a symplectic integrator over 200 steps. Compares all final positions and velocities. |
| `bench-clbg-bintree` | `data_structures` | Recursive arena allocation and checksum traversal over stretch and repeated trees, with stretch depth 8. Compares the stretch checksum and per-depth checksums. |
| `bench-int64-mont` | `bit_manipulation` | 64-bit Montgomery multiplication with 32-bit product limbs, rotations, and FNV-1a over the mixed words. Compares the products, hash, and accumulated low words. |
| `bench-vm-dispatch` | `control_flow` | Eight-opcode register interpreter running a looped integer transform on 48 inputs. Compares all transformed words. |
| `bench-lz-codec` | `bytes` | Sliding-window LZ77 with literals, backward matches, and distance-one runs. Compares the encoded and decoded bytes and checks exact recovery of the original 1,536 bytes. |
| `bench-kmp-search` | `bytes` | Builds KMP failure tables for four patterns and searches 2,048 bytes. Compares each pattern's hit count and ordered digest of match offsets. |

The dense kernels draw on PolyBench/C's matrix and stencil families.
Embench-IoT and CoreMark motivate the arithmetic, CRC, cryptographic,
state-machine, list, and sorting workloads. The Computer Language Benchmarks
Game supplies the N-body and binary-tree tasks. The interpreter, codec,
graph, and KMP cases extend coverage to bytecode dispatch, memory copying
with variable lengths, indirect indexing, and search. See the
[PolyBench/C suite](https://www.cs.colostate.edu/~pouchet/software/polybench/),
[Embench-IoT sources](https://github.com/embench/embench-iot/tree/master/src),
[CoreMark sources](https://github.com/eembc/coremark),
[Benchmarks Game N-body task](https://benchmarksgame-team.pages.debian.net/benchmarksgame/description/nbody.html),
[Benchmarks Game binary-trees task](https://benchmarksgame-team.pages.debian.net/benchmarksgame/description/binarytrees.html),
[NIST Secure Hash Standard](https://doi.org/10.6028/NIST.FIPS.180-4), and
[Knuth, Morris and Pratt's original search algorithm](https://doi.org/10.1137/0206024).

Both `zig build test` and `zig build stats -- --suite std-bench` run
`udon.check.check` and require zero findings. They execute the checked
program in `udon.vm.Vm`, then byte-compare the declared result with the
same kernel compiled natively. Floating-point outputs are compared as raw
bit patterns. For kernels with checksum or digest outputs, the check
covers the reported result at that granularity.

## Measurement phases

The Bytecode Alliance's Sightglass design distinguishes compilation,
instantiation, and execution and lets the guest delimit its execution
region. Apply the same phase boundaries to Wasdon. See the
[benchmark suite RFC](https://github.com/bytecodealliance/rfcs/blob/main/accepted/benchmark-suite.md)
and [Sightglass benchmark interface](https://github.com/bytecodealliance/sightglass/blob/main/benchmarks/README.md).

| Phase | Boundary and metrics |
|---|---|
| Translation and code footprint | Translate fixed Wasm bytes into Udon Assembly. Report input Wasm bytes, required heap slots, static Udon instructions, static EXTERN call sites, encoded Udon bytecode bytes, and Udon Assembly text bytes. A translation wall-time experiment should start with the Wasm and catalog available and stop when the assembly is produced. |
| Instantiation and initialization | Parse and instantiate the program, then run `Load`. The first event also runs Wasdon's runtime initializer, including linear memory allocation and data segments. `Load` builds the deterministic guest input. Its opcode counts appear in the per-event results. For startup timings, measure host loading and `Load` on a fresh instance. |
| Kernel execution | `Run` follows `Load` and measures the planned kernel work, including temporary data construction intrinsic to the algorithm. Its opcode and EXTERN deltas provide the standard benchmark comparison metrics. Unity timing should enter and leave at these same event boundaries, with the runtime warm-up policy recorded. |
| Readback and verification | `Read` exports the result after `Run`. Compare its bytes outside the measured event. The per-event report includes readback counters. |

Static heap slots count Udon heap addresses, including literal slots.
Content behind a slot, such as a WebAssembly linear-memory byte array,
has its own allocation cost. Code bytes include operand words. Assembly
text bytes also reflect names, literals, and formatting. The checker
derives static counts independently from the assembly, and the integration
test cross-checks heap slots, instructions, and code bytes with the
translator's size report.

Dynamic columns for legacy examples still cover their existing fixture
scenarios. The current harness reports counts and sizes. Unity SDK time,
native Wasm time, translation wall time, and VM instantiation wall time
require phase-specific timers in the corresponding environment.

## Udon VM execution cost

Each VM dispatch increments exactly one opcode counter. Jumps count once
whether or wherever they transfer control. `EXTERN` appears once in the
opcode breakdown and in the total instruction count. Resolved signatures
also track individual call counts, which let the harness score a
`BlockCopy` differently from a scalar addition. The instruction and
heap semantics are documented in [Udon VM](udon_vm.md).

| Opcode | Operation | Score per dispatch |
|---|---|---:|
| `NOP` | Advance the instruction pointer | 1 |
| `PUSH` | Push a heap index | 1 |
| `POP` | Discard the top index | 1 |
| `JUMP` | Use a direct code address | 1 |
| `ANNOTATION` | Skip the annotation operand | 1 |
| `JUMP_IF_FALSE` | Pop an index, read its Boolean slot, and branch | 2 |
| `JUMP_INDIRECT` | Read a target address from the heap and jump | 2 |
| `COPY` | Pop two indices and copy the value and type between heap slots | 2 |
| `EXTERN` | Dispatch a delegate with the call's input and output slots | 4 + operand slots + runtime surcharge |

An EXTERN's operand slots come from the emulator implementation's arity
when available. Otherwise the signature supplies the argument count plus
one slot for a result and one for a declared receiver, when present.
Unparsed signatures use a weight of 4. Runtime surcharges are evaluated
in this order:

1. Add 8 for `SystemBuffer.BlockCopy`, `SystemArray.Copy`, or
   `SystemArray.Clear`.
2. Add 3 for `SystemBitConverter` and other types whose name ends in
   `Array`, including typed array accesses and allocation.
3. Add 0 for other externs.

The score is the sum of opcode counts times their weights, using the
signature counts for EXTERNs. It gives cheap stack dispatches less
weight than heap access and gives typed argument marshalling and
runtime memory operations more weight. The harness computes it after
execution from existing call counts. These are fixed, dimensionless
weights. They approximate the relative work of dispatch and marshalling
and cannot capture bytes moved, allocation and GC, branch prediction,
boxing, or the different costs of Unity API calls. Compare raw counts
and Unity timings when those effects could change the conclusion.
Change the snapshot version when the weighting model changes.

## Comparing revisions

Run both revisions on the same guest Wasm, catalog, target contract, and
scenario. Keep the guest compiler, flags, inputs, and event boundaries
fixed. Preserve snapshots with the translator revision and build
configuration. Change one optimization at a time to measure its effect.
When workload inputs or producer code change, report a new baseline.

For each metric, a paired ratio is `baseline / current`. A value above
1 means fewer instructions, externs, cost units, bytes, or slots. The
summary gives each benchmark pair equal weight and computes
`exp(sum(log(ratio)) / n)` separately for each metric, across the
suite and within each category. Both counts must be positive for a pair
to contribute to that metric. The report marks missing and incompatible
rows and shows the number of pairs in each mean. Arithmetic means of
normalized ratios can change the ranking when the reference changes.
A geometric mean preserves the multiplicative comparison and inversion.
The suite's mix of workloads still determines the aggregate, so check
category means and individual regressions. See Fleming and Wallace,
CACM 1986, [*How Not to Lie with Statistics*](https://cgi.cse.unsw.edu.au/~cs9242/18/papers/Fleming_Wallace_86.pdf).

Counters are deterministic on a fixed build. For noisy timing data, run
the two configurations in matched rounds on the same machine, workload,
and phase. Randomize or alternate their order within rounds to reduce
drift and order bias. Keep startup samples and warmed execution samples
distinct. Use pilot runs to determine where variation occurs, then repeat
at the corresponding levels, such as fresh processes and iterations
within each process. Report sample counts, the per-workload estimator
and its confidence interval, and how the intervals account for the
paired or nested design. A geomean across workloads describes their
relative effects. It does not quantify timing uncertainty. See Georges,
Buytaert and Eeckhout, OOPSLA 2007,
[*Statistically Rigorous Java Performance Evaluation*](https://biblio.ugent.be/publication/417084),
and Kalibera and Jones, ISMM 2013,
[*Rigorous Benchmarking in Reasonable Time*](https://kar.kent.ac.uk/33611/).

## Reproduce a baseline

```sh
zig build stats -Doptimize=ReleaseFast -- --suite std-bench --json zig-out/baseline.json
zig build stats -Doptimize=ReleaseFast -- --suite std-bench --baseline zig-out/baseline.json --without narrowing,local_projections
zig build stats -- --suite std-bench --filter int64 --target-int64-xor-hash --profile bench-int64-mont
```

Create the snapshot's parent directory before writing to a file. Supply
`WASDON_NODE_CATALOG` if the catalog is outside the standard locations.
`--suite` accepts `all` (the default), `examples`, and `std-bench`.
`--filter` is a case-sensitive substring of the benchmark name.
`--without` uses the same optimization names as `wasdon translate`.
`--without assembly` turns off the post-lowering Udon assembly optimizer.
The stats command also accepts `--no-opt` for this pass.
Use `--target-int64-xor-hash` only with a target whose `Int64.GetHashCode`
contract XORs the two 32-bit words.

With `--json <path>`, Markdown stays on stdout and the snapshot goes to
the named file. With `--json` alone or `--json -`, stdout is the snapshot
and any requested baseline comparison or extern profile goes to stderr.
Version 1 records the active translator options, fixture names and
categories, each measurement's scope and scenario, raw static and
dynamic metrics, opcode counts, weighted cost, and per-event totals.
`--baseline` pairs rows with the same name, category, scenario, and
measurement scope. Baseline and current files can cover different
subsets. The comparison labels rows outside their intersection.
`--emit <dir>` writes each selected program as Udon Assembly. The
[benchmark log](benchmarks.md) contains the initial standard-suite counts.
