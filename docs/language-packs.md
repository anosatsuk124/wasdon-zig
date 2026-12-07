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
  registry.py        pack discovery, wasdon.lock.json, ZIP distribution
  manifest.py        TOML loading, defaults and schema validation
  context.py         public template context built from the enriched catalog
  mustache.py        compiled source and snippet templates
  steps.py, tools.py step execution and pinned toolchains
  declarative.py     interface-2 pack actions
  schema/            manifest and context JSON Schemas
  catalog.py         the enriched node catalog (below)
  conformance.py     `wasdon language conformance`
  skills.py          `wasdon skills install`, managed copies
  conformance/       expected.json (the CLI-owned expectations) and reference/ programs
  scaffold/native/   `wasdon language new` (default): native pack skeleton
  scaffold/text/     `--template text`: a working UTF-8 text pack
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

## Pack format

An interface-2 pack contains `wasdon-language.toml`, Mustache templates and
code in its own language. The SDK host validates the manifest, projects the
enriched catalog into the pack's naming and type conventions, renders source
files, resolves pinned tools and executes the build steps. The bundled C,
Rust and Zig packs in `sdk/packs/` implement this format.

The [manifest contract](language-pack-manifest.md) defines the layout,
template context, tool resolution and build steps. Use the two JSON Schemas
and the pack's rendered context while writing its bindings:

```sh
wasdon language new demo
cd demo
wasdon language schema --output .
wasdon language info .
wasdon language context . --owner UnityEngineGameObject --node __GetComponent__T --pretty
wasdon nodes names GetComponent --owner UnityEngineGameObject --limit 3 --markdown
```

Fill in the compiler and build step, then prove a hand-written program
with `wasdon language conformance . --case abi`. The installed
authoring skill includes the C manifest, binding and probe templates,
and library header. Write any additional generator in the pack's language
and invoke it as a manifest step.

The host translates the built module with `--strict` and the declared
metadata, checks the assembly and publishes `program.wasm`, `program.uasm`
and optional `metadata.json` under their content hash. `build.json` records
the latest successful result and the files Unity watches.

### Deprecated interface 1

Packs distributed for CLI 0.2 can keep their `wasdon-language.json` and
executable protocol. The host runs the declared `doctor`, `setup`,
`bindings` (generate, describe, probe) and `build` commands in the pack
directory with `WASDON_SDK` and `WASDON_CLI`. Both stdin and stdout carry
one JSON object with `interfaceVersion: 1`.
A TOML manifest takes precedence over a legacy manifest in the same
directory.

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

`node-catalog` (Zig) lists every node of `Library/Wasdon/udon_nodes.txt` with its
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
Pascal). `wasdon nodes names [query] --style … [--overloads plain] [--markdown]`
prints the table. Use `--owner TYPE` (repeatable, exact Udon name) and
`--limit N` to read a sample in catalog order.

Commands: `nodes search`, `nodes show`, `nodes types`, `nodes events`,
`nodes catalog [--raw]`.

## Conformance

`wasdon language conformance <pack> [--case …] [--coverage N|all|0]`
stages each project like `wasdon init` (copy, fresh `bindings/`,
`wasdon.json`) in a temporary directory and checks expectations that live
in the CLI:

| case | passes when |
|---|---|
| `release-age` | every interface-2 tool was `released` at least seven days ago or names the `security` advisory it fixes (`docs/supply-chain.md`); skipped for interface 1 |
| `bindings` | binding templates render files and `bindings.describe` renders a declaration for every extern in an interface-2 pack |
| `template` | the starter builds and logs the manifest's lines |
| `switch` | `switch-test`: owner toggles, a late joiner receives the synced state and `_onDeserialization` applies it, ownership moves and returns, `target` follows on both VMs |
| `abi` | `conformance/abi` logs exactly `expected.json`'s 14 lines for `_start,_interact,_interact,Ping` (string handles, `ToString`, recursion, a cell, `f32`/`f64`/`i64` values, fields with setters, a synced bool, `SendCustomEvent` to itself) |
| `julia` | `conformance/julia` logs `julia 064x064 iter=032 fnv=0xb24c8a2f` and exports `Load`, `Step`, `Run`, `Read`, `SelfTest` |
| `coverage` | probe programs, one per shard, call the sampled externs through the raw bindings; every one appears as an `EXTERN` in the translated program (`--coverage all` covers all 33,291) |

`wasdon language validate` first checks toolchain readiness and reports
any missing compiler or target before running cases. Run `wasdon language
setup <pack>` to install pinned tools, then retry. Validation runs
`release-age`, `bindings`, `template`, `switch` (unless
`test.switch` is false) and `abi`/`julia` when present. The reference
programs in `sdk/conformance/reference/` are written against the bare ABI
in Zig. `tools/test_sdk.py` checks those copies and the C manifest,
templates and library header shipped with the skill byte-for-byte. The Julia
kernel is Q12 fixed point in `i32` with truncating division, so every
language produces the same bytes; the reference executes 2,782,187 Udon
instructions (639,576 EXTERNs) for `SelfTest` at `-OReleaseSmall`.

## Scaffolds

`wasdon language new <id>` writes a native manifest, both editor schemas,
sample raw, typed and probe templates, and the starter and conformance
metadata. Its `nextSteps` output starts with the `TODO(lang)-compiler`
pin and `wasdon language doctor .`, then the build step and a hand-written
`conformance/abi/` program to prove with `wasdon language conformance .
--case abi`.
`wasdon language schema --output <dir>` refreshes the schema files.

`--template text` creates a working external pack. Its Zig entry point
embeds and checks UTF-8 `message.txt` at compile time, then logs the text
at `_start`. The integration suite builds it through local and ZIP registries.

## Bundled and example packs

The CLI bundles Zig, Rust and C. The example packs provide C++, Swift, Go
and Faust. The interface-1 implementations were originally developed from
the released CLI and its authoring skill in isolated directories. Rust
generates snake-case members and builds with its pinned Cargo and rustc.
Zig generates camel-case members. Both use unique overload names and keep
full Udon type names. All seven packs (C, Rust, Zig, C++, Swift, Go and
Faust) use the declarative interface 2 format. Each pack's
acceptance check is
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

> [!NOTE]
> The catalog describes the interfaces that Wasdon needs to check and compile world programs.
> Unity obtains the names, port directions and types from the installed Worlds SDK through
> `UdonEditorManager.GetNodeDefinitions()`. The file header records the SDK version.
> [VRChat SDK terms](https://hello.vrchat.com/legal/sdk)

Unity creates `Library/Wasdon/udon_nodes.txt` when the project opens and refreshes it after an SDK
update. To save a separate copy, choose **Tools → Wasdon → Export SDK Node Definitions**. In batch
mode set `WASDON_NODE_OUTPUT` and call `Wasdon.WasdonNodeExporter.Export`.

Outside Unity, install the .NET 8 SDK and run `wasdon nodes setup` from your project root.
This reads the compiled and C# registry declarations in VRChat's official 3.10.6 package and
compares the result with the checksum of a Unity export. Setup downloads NuGet dependencies on
first use. Pass `--sdk-zip PATH` to use an existing official package and `--output PATH` to select
a destination. Ordinary CLI commands use the generated file offline.

Set `WASDON_NODE_CATALOG` to an absolute filename to select a specific export. Otherwise Wasdon
searches the current directory and its parents for the Unity catalog and then the standalone
`.wasdon/udon_nodes.txt` at each level. If setup reports a checksum mismatch, check that the ZIP
is the official 3.10.6 release. For another version, export from that version in Unity.
Run `wasdon doctor --json` to check the detected SDK version and `wasdon nodes search UnityEngineDebug.__Log__ --limit 1`
to try a lookup.

If the project is on another drive or you keep the file outside the project, set the path in
the shell where you run Wasdon. For example:

```sh
export WASDON_NODE_CATALOG="/path/to/My Worlds Project/Library/Wasdon/udon_nodes.txt"
```

```powershell
$env:WASDON_NODE_CATALOG = 'C:\My Worlds Project\Library\Wasdon\udon_nodes.txt'
```

Language bindings are generated from the selected catalog during project setup.

CI runs the .NET exporter (`wasdon nodes setup`) on every runner platform and tests the checker,
emulator and packs against the generated catalog. The Linux job also probes every extern across all
bundled packs (`tools/test_bindings.py`). Local `zig build test`, `zig build test-sdk`,
`zig build stats` and `tools/test_install.py` discover the catalog from `-Dtest-catalog`,
`WASDON_NODE_CATALOG`, `Library/Wasdon/udon_nodes.txt` or `.wasdon/udon_nodes.txt`. No SDK node
catalog fixture is checked into the repository or packaged in releases: releases include the
exporter, binding templates and original Wasdon code, while the SDK archive and generated catalog
stay local.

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
