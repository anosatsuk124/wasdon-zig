# Pitfalls (with fixes)

**Version-manager shims fail in build directories.** `wasdon` builds in
temporary directories; a mise/asdf shim there finds no configured version
("No version is set for shim"). Resolve real executables:
`wasdon_pack.which("zig", version="0.16.0")` skips shims and looks in the
version manager's install folders; or install your own copy under
`data_dir()`.

**The linker drops or rejects imports.** Undefined `wasdon.v1` functions
must become imports, not link errors: C/C++ via `import_module` attributes
(no `--allow-undefined` needed), others may need `--allow-undefined` or an
import-module annotation. LTO keeps only called imports — that is correct;
the coverage probe calls them.

**Metadata field without an import.** The translator rejects `__udon_meta`
fields whose getter import is absent ("no import named …"). A compiler
removes imports nothing calls: read every declared field, declare only the
fields you use, or keep the imports alive from the declaration itself — an
exported or `used` table of function pointers works and costs nothing at
run time. C: `__attribute__((used)) static void *const keep[] = { (void *)name, (void *)set_name };`
(the translator accepts the table; nothing calls through it). Use the
equivalent "keep this symbol" mechanism of your language and check with
`wasdon inspect` that every field import is present.

**Enum values.** Udon Assembly cannot create a non-zero enum value, and the
translator rejects numeric defaults for enum-typed fields. A never-assigned
enum field holds the zero value (`NetworkEventTarget.All`,
`FilterMode.Point`); other values must come from the Inspector (an exported
enum field) or from an object that already has them. No extern returns a
`NetworkEventTarget`, so `SendCustomNetworkEvent` to `All` uses such a
zero-valued field and `Owner` needs an Inspector-set field.

**`describe` sees a filtered request.** `wasdon nodes search --lang` sends
only the matching externs (with the complete `types` and `events` lists);
derive names from the node and those lists, not from the externs present in
the request.

**`_start` exists twice.** Some toolchains (WASI `crt1`, TinyGo's
`wasip1` target, Swift's runtime) define `_start` as the program entry. Use
the freestanding target / reactor mode / `--no-entry`, so the only `_start`
is your event. A WASI command whose `_start` runs `main` is also accepted —
then `main` runs as the Start event.

**Multi-value / reference types slipped in.** LLVM's `generic` or `bleeding-
edge` CPUs enable multi-value and reference types; Rust's
`wasm32-unknown-unknown` enables some by default since 1.82. Use an MVP
CPU plus the three cheap features — clang: `-mcpu=mvp -mbulk-memory
-msign-ext -mnontrapping-fptoint`; `zig cc` / `zig build-exe`:
`-mcpu=mvp+bulk_memory+sign_ext+nontrapping_fptoint` (underscores; zig
rejects the hyphenated names) — or Rust's `wasm32v1-none`. `wasdon inspect` names the first offending construct.

**Handles in memory.** A handle stored in a global, a struct passed by
pointer, an array, or a closure environment ends up in linear memory and
faults or reads garbage. Keep handle types to locals/parameters/returns and
Udon fields. In languages with value semantics this is natural; watch out
for `static` storage and debug builds that spill locals.

**`bool` across the ABI.** Raw imports take and return `i32` 0/1. Convert
explicitly in the typed layer; never pass 2 or −1 as a boolean.

**Strings as handles.** `wasdon.v1` never marshals `(ptr, len)` for you —
create string handles with `udon.static` `SystemString.__Copy__…` and pass
the handle. Logging a pointer number prints a number.

**Signed division and shifts.** The Julia kernel needs truncating division
and arithmetic right shift on `i32`; Python-style floor division or a
logical shift changes pixels.

**Integer overflow traps.** Swift (and Rust debug builds) trap on overflow:
use wrapping operators for hashes; build release.

**Runtime start-up costs.** GC, schedulers, `fmt`/`printf`, static
constructors and reflection cost thousands to millions of EXTERNs. Disable
them (TinyGo `-gc=leaking -scheduler=none`, Embedded Swift, `no_std`,
`-nostdlib`) and format numbers with Udon `ToString`.

**Huge generated files.** 33k declarations are fine for C, Zig, Rust and
Go. If a compiler is slow, split Layer 2 into several files by owner but
keep Layer 1 complete and names stable; never drop nodes.

**Tests cache across runs.** The CLI publishes builds by content hash; a
stale `bindings/` copied into a project overrides regeneration — delete it
or use the conformance runner, which always regenerates.

**Unity only rebuilds on listed dependencies.** Return every source,
header and library file in `Build(dependencies=…)` (the project's own files
are added automatically).
