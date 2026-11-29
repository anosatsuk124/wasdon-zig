# Language packs, the SDK host and the agent skills

The `wasdon` executable is two programs. The Zig binary translates, checks
and runs Udon Assembly (`translate`, `inspect`, `check`, `run`, and the
hidden `node-catalog`, `node-list`, `switch-test`, `version`). Every other
command — projects, packs, the node catalog, skills — is the Python **SDK
host** in `sdk/`, which the binary starts as
`python host.py <exe> <command> …`. Release archives bundle a relocatable
CPython; source builds use `python3` (3.11+).

```
sdk/
  host.py            command line, projects, build pipeline
  registry.py        pack manifest (interface version 1), wasdon.lock.json, ZIP distribution
  catalog.py         the enriched node catalog (below)
  conformance.py     `wasdon language conformance`
  skills.py          `wasdon skills install`, managed copies
  conformance/       expected.json (the CLI-owned expectations) and reference/ programs
  scaffold/native/   `wasdon language new` (default): the binding-generator framework
  scaffold/text/     `--template text`: a tiny working language for protocol tests
  packs/<id>/        bundled packs (Zig, Rust, C)
skills/
  wasdon-worlds/                    build worlds with an installed pack
  wasdon-add-new-wasm-language/     add a language using only the skill and the CLI
examples/langpacks/<id>/            example packs (C++, Swift, Go, Faust)
```

`zig build` installs `sdk/` to `share/wasdon/`, the skills to
`share/wasdon/skills/`, and the version to `share/wasdon/VERSION`. The
version is `-Dversion=…`, else the `vX.Y.Z` tag on the checked-out commit,
else `0.0.0-dev`.

## The protocol

A pack is a directory with `wasdon-language.json` (`id`, `displayName`,
semantic `version`, `interfaceVersion: 1`, `template`, the four
`commands`, and `test` with `events`, `logs` and optional `switch: false`).
Each action runs the command's argv (a pack-relative executable or `.py`
script) with the pack as working directory and the environment variables
`WASDON_SDK` and `WASDON_CLI`. The request is one JSON object on stdin
(`interfaceVersion`, `action`, `language`, `packRoot`, …) and the reply one
JSON object on stdout with `interfaceVersion: 1`, or `error`.

| action | request | reply |
|---|---|---|
| `doctor` | | `ready`, details |
| `setup` | | as doctor, after installing |
| `bindings` `generate` | catalog + `outputDir` | writes the package |
| `bindings` `describe` | catalog (possibly filtered) | `calls`: node name → declaration |
| `bindings` `probe` | catalog subset + `projectDir` | rewrites the project to call every given extern |
| `build` | `projectDir`, `outputDir` | `wasm`, optional `metadata`, `dependencies` |

The host translates the module with `--strict` (and `--meta` when metadata
was returned), checks the assembly, and publishes `program.wasm`,
`program.uasm` and `metadata.json` under the SHA-256 of the three inputs.
`build.json` records the latest result; Unity watches the dependencies.
`probe` was added for the coverage case; packs written before it fail only
that case.

The skill's `references/protocol.md` is the author-facing version of this
section and must stay consistent with it.

## The `wasdon.v1` ABI

Externs are imported from module `wasdon.v1` by exact node name, with the
node's receiver/argument/generic ports as parameters in VM order and the
result port as the return value. `value` ports are numbers (`SystemBoolean`
as 0/1, narrow and unsigned integers as `i32`/`i64` bits), `handle` ports
are opaque `i32` heap references, and a `cell` port (C# `ref`/`out`) is a
handle to a one-element managed array whose element zero Wasdon copies in
before and out after the call. Strings are handles, made from UTF-8 memory
with `udon.static` `SystemString.__Copy__SystemString__SystemString`
(pointer, length). A generic method's hidden `SystemType` is an explicit
handle. Udon variables are imports from `wasdon.field` declared in
`__udon_meta` (`docs/spec_udonmeta_conversion.md`); the field with
`udonName` `__G__memory` is linear memory as a `byte[]`. The author-facing,
normative text is `skills/wasdon-add-new-wasm-language/references/abi.md`;
the translator side is `docs/spec_host_import_conversion.md`.

## The catalog

`node-catalog` (Zig) lists every node of `docs/udon_nodes.txt` with its
ports: name, Udon type, direction, `role` (`receiver`, `argument`,
`generic`, `result`, `event`), WASM type and `passing` (`value`, `handle`,
`cell`). `sdk/catalog.py` adds, for every extern, `owner`, `method`,
`member` (`method`, `getter`, `setter`, `constructor`, `operator`),
`property`, `static`, `generic`, `params`, `result`, a globally unique
`symbol`, and `memberName`, unique among the owner's members: the method
name when it is not overloaded, else `method_<argTypes>`, `method_void`,
`method_T…` for generic overloads, with the result type appended where that
is still ambiguous. `types` gives each Udon type a `short` name (namespace
removed when unique), its WASM type, `passing` and array `element`;
`events` gives each standard event its label and argument variables
(`onPlayerJoinedPlayer`). A filtered query enriches the full list first, so
names do not depend on the filter.

`names` gives each extern readable names in three styles (snake, camel,
Pascal), so every pack names members the same way: `plain` is the member's
own name, shared by its overloads (for languages that overload on
parameter types); `unique` keeps the plain name for the primary overload —
fewest parameters, then non-generic, then the shortest type names — and
appends the other overloads' parameter types, then the result type, then a
number, until the name is unique within the owner in every style (a getter
`get_Length` and a method `GetLength(Int32)` become `get_length` and
`get_length_int32`). `signature` is the C#-like line for doc comments.
Types carry the same three styles (`VRCPlayerApi` keeps its acronym in
Pascal). `wasdon nodes names --style … [--overloads plain] [--markdown]`
prints the table.

Commands: `nodes search`, `nodes show`, `nodes types`, `nodes events`,
`nodes catalog [--raw]`.

## Conformance

`wasdon language conformance <pack> [--case …] [--coverage N|all|0]`
stages each project like `wasdon init` (copy, fresh `bindings/`,
`wasdon.json`) in a temporary directory and checks expectations that live
in the CLI:

| case | passes when |
|---|---|
| `bindings` | generate writes files; describe maps every extern |
| `template` | the starter builds and logs the manifest's lines |
| `switch` | `switch-test`: owner toggles, a late joiner receives the synced state and `_onDeserialization` applies it, ownership moves and returns, `target` follows on both VMs |
| `abi` | `conformance/abi` logs exactly `expected.json`'s 14 lines for `_start,_interact,_interact,Ping` (string handles, `ToString`, recursion, a cell, `f32`/`f64`/`i64` values, fields with setters, a synced bool, `SendCustomEvent` to itself) |
| `julia` | `conformance/julia` logs `julia 064x064 iter=032 fnv=0xb24c8a2f` and exports `Load`, `Step`, `Run`, `Read`, `SelfTest` |
| `coverage` | probe programs, one per shard, call the sampled externs through the raw bindings; every one appears as an `EXTERN` in the translated program (`--coverage all` covers all 33,291) |

`wasdon language validate` runs `bindings`, `template`, `switch` (unless
`test.switch` is false) and `abi`/`julia` when present. The reference
programs in `sdk/conformance/reference/` are written against the bare ABI
in Zig; `tools/test_sdk.py` keeps the skill's copies identical. The Julia
kernel is Q12 fixed point in `i32` with truncating division, so every
language produces the same bytes; the reference executes 2,782,187 Udon
instructions (639,576 EXTERNs) for `SelfTest` at `-OReleaseSmall`.

## The native scaffold

`wasdon language new <id>` copies `sdk/scaffold/native`: `pack.py` and
`wasdon_pack/` (protocol dispatch, a `Catalog`/`Node`/`Port`/`Type` model,
naming helpers `sanitize`, `escape`, `snake_case`, `unique`, and toolchain
helpers `which` — which skips mise/asdf shims, since builds run in
temporary directories where a shim finds no version — `install_archive`,
`download` with SHA-256, `depfile_inputs`, `project_inputs`) are complete;
the author writes `lang/toolchain.py`, `lang/bindings.py`, `lang/build.py`,
`library/`, `template/` and the two conformance programs. The build wrapper
returns `wasdon.meta.json` automatically and lists every project file as a
dependency.

## Bundled and example packs

The bundled Zig, Rust and C packs and the example C++, Swift, Go and Faust
packs were each written by an agent in an isolated directory that could
not read this repository, from only the `wasdon-add-new-wasm-language`
skill and a CLI built from this tree, and each passes
`wasdon language conformance --coverage all`. Releases prebuild every
bundled pack's `bindings/` (`tools/release.py binary`). Example packs are
registered with `wasdon language add examples/langpacks/<id>`.

## Installation, lock and distribution

`wasdon language add <dir>` records a relative path in `wasdon.lock.json`
(edits take effect immediately); a ZIP URL is pinned by version and
SHA-256 and restored from that digest into `.wasdon/packs`. Commit the
lock; ignore `.wasdon/`. The nearest ancestor lock is the registry;
`--registry` overrides. Bundled ids cannot be added. Pack commands run with
the user's permissions.

## Agent skills

The CLI bundles the skills at `share/wasdon/skills/`. `wasdon skills install
[--agent claude|agents|all] [--global] [--force]` copies them into
`.claude/skills/` (Claude Code) and `.agents/skills/` (Codex, Cursor, Gemini
CLI and the other agents of the `skills` CLI) of the enclosing Unity or git
project, recording what it wrote in `.wasdon-managed.json`; later installs
update files nobody edited and keep edited ones. The Unity package installs
the same folders when the project opens. Other routes: `npx skills add
anosatsuk124/wasdon-zig` (the `skills` CLI finds `skills/*/SKILL.md`) and
the Claude Code plugin marketplace in `.claude-plugin/marketplace.json`
(`/plugin install wasdon --marketplace anosatsuk124/wasdon-zig`). The
`skills` CLI has no dependency field, so each skill names the other in its
text and both scripts folders carry the same CLI locator.

`scripts/wasdon` (POSIX) and `scripts/wasdon.ps1` find the CLI —
`$WASDON_CLI`, the Unity project's `Library/Wasdon/cli-path.txt` and
`Library/Wasdon/SDK`, PATH, the installer's default prefix — and run it.
`--install` runs the bundled copy of the release installer (SHA-256
verified), into `Library/Wasdon/SDK` at the VPM package's version inside a
Unity project. Nothing downloads without `--install` or
`WASDON_AUTO_INSTALL=1`. The installers are copies of
`unity/Wasdon/Tools~/install.*`; `tools/test_sdk.py` checks that they match.

## Node list maintenance

`docs/udon_nodes.txt` records the Worlds SDK version and one ordinally
sorted row per node. Unity's **Tools → Wasdon → Export SDK Node
Definitions** regenerates it (batch mode: set `WASDON_NODE_OUTPUT` and call
`Wasdon.WasdonNodeExporter.Export`). Rebuild the CLI afterwards.

## Release verification

Pull requests build the four native archives. A pushed `vX.Y.Z` tag
publishes them with per-platform SHA-256 files, the installers, the VPM ZIP,
`vpm.json` and `SHA256SUMS`. `zig build test-sdk` runs `tools/test_sdk.py`:
the full conformance suite of every bundled pack (coverage sampled),
dependency reporting, an external directory and ZIP pack, skills install
and the catalog commands. `python tools/test_bindings.py zig-out/bin/wasdon`
runs the coverage case with all externs for every bundled pack.

For Unity acceptance, install the VPM package in a disposable Worlds 3.10.6
project. Create a pack outside the Unity project with
`wasdon language new fourth --template text`, then run
`wasdon language add /path/to/fourth` from the Unity project root. Copy
`tools/unity-tests/WasdonSdkSmoke.cs` into `Assets/Editor`. Set `WASDON_CLI`
to the matching executable and `WASDON_PROBE_DIR` to the checkout's
`tools/unity-tests` directory. Run Unity with `-batchmode -nographics
-projectPath <project> -executeMethod WasdonSdkSmoke.Run`.

The test runs the C, Zig and Cargo Rust starters. To include C++, Swift, Go
and Faust, register each `examples/langpacks/<id>` with `wasdon language add`
from the Unity project root, install its toolchain, and set
`WASDON_TEST_EXAMPLE_PACKS=cpp,swift,go,faust` (or a comma-separated subset).
Each starter must toggle its indicator and log `string OK`, `generic OK`,
`multiple out OK` and `raycast OK` from Play Mode. The fourth pack exercises
the world-build guard and recovery after a source error.

### Unity gallery and binary imports

A pack with `conformance/julia` can contribute a gallery lane.
`zig build unity -Dlangpacks=all` builds every available lane under
`sdk/packs` and `examples/langpacks`. Select individual IDs with
`-Dlangpacks=c,cpp,rust` or include a development pack with
`-Dlangpack-dirs=/path/to/pack`. The step compiles a
staged project with fresh bindings, checks its Udon assembly and executes
its exported Julia events before writing the compiled WASM, required sidecar, display source and
stable Unity GUIDs under `unity/Wasdon/Examples/Julia/`. The reference lane
ships independently of the installed pack toolchains.

Unity imports a dropped `.wasm` as a Wasdon program with its executable
serialized as a subasset. The importer passes optional `<stem>.udon_meta.json`
to the CLI translator, checks the output and reports diagnostics on the
asset. A regular Wasdon asset can also watch an external module by path.
**Assets → Create → Wasdon → Program from Project…** accepts any pack project
folder, including one outside Unity. The program stores a relative manifest
path where possible, tracks the pack's reported dependencies, passes the
selected profile to the CLI on every rebuild, and shows the command, duration,
timestamp and diagnostics. **Program from WASM file…** selects the imported
asset or creates a link to an external binary. Package examples preserve
their old program GUIDs and now reference sibling WASM imports. The Linux
program still uses a separate local assembly pass.

To run the gallery acceptance test, copy `tools/unity-tests/WasdonGallerySmoke.cs`
into `Assets/Editor/` in a disposable Worlds project containing the VPM
package. Set `WASDON_CLI` to the matching executable, and set
`WASDON_TEST_LANGUAGE=rust` to include a pack project in both profiles. Run
Unity with `-batchmode -nographics -projectPath <copy> -executeMethod
WasdonGallerySmoke.Run`. The test exits after the Play mode benchmark.
Use `WasdonGallerySmoke.Linux` to exercise local kernel preparation and
panel wiring. Set `WASDON_LINUX_WASM` to a verified local kernel to reuse
the download. With the Cargo-based Rust pack, `WASDON_TEST_CARGO=1` adds
the crates.io dependency `libm` to the test project. Set
`WASDON_TEST_EDITABLE_LANE=c` to build a local editable gallery lane.
`WasdonGallerySmoke.ExternalProject` verifies the Debug and Release commands
and an automatic rebuild after saving a dependency. Set `WASDON_TEST_PROJECT`
to a disposable text-pack project containing `message.txt` outside Unity
and register its pack in the Unity project's registry. Run
`WasdonGallerySmoke.Bootstrap` with `WASDON_AUTO_INSTALL=1` to test CLI
installation and preservation of edited agent skills.
