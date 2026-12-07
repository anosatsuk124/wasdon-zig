---
name: wasdon-worlds
description: Build VRChat world behaviours in Zig, Rust, C, C++, Swift, Go, Faust or any language with a Wasdon language pack — WebAssembly translated to Udon. Installs and locates the wasdon CLI, creates projects, finds Udon externs, declares synced fields and events, builds, checks and runs programs in the emulator, and wires them into Unity, UdonSharp and VRChat networking. Use for any Wasdon / WASM-to-Udon / VRChat-world-in-<language> task.
license: Apache-2.0
compatibility: macOS (arm64, x64), Linux x64 (glibc) or Windows x64. The release CLI includes its runtime and installs the pack's pinned compiler on first use. Unity 2022.3 with VRChat Worlds SDK 3.10.6+ for the Unity part.
metadata:
  repository: https://github.com/anosatsuk124/wasdon-zig
---

# Build VRChat worlds with Wasdon

Wasdon compiles a program written in any language that targets WebAssembly
into **Udon Assembly**, the bytecode VRChat runs. The result is an ordinary
Udon program asset: it sits on an UdonBehaviour, syncs over the network,
receives events and is callable from UdonSharp and Udon Graph. A **language
pack** per language provides the compiler setup, generated bindings for
every Udon extern and an idiomatic library.

## 1. Get the CLI

Run everything through `scripts/wasdon` (next to this file): it finds the
CLI — `$WASDON_CLI`, the Unity project's `Library/Wasdon/SDK`, `wasdon` on
PATH, `~/.local/share/wasdon/sdk` — and runs it.

```sh
scripts/wasdon --where        # prints the CLI path; exit 3 = not installed
scripts/wasdon --install      # installs the release CLI (GitHub Releases, SHA-256 verified)
scripts/wasdon doctor --json  # version, packs, skills, current project
```

`--install` puts the CLI in `<UnityProject>/Library/Wasdon/SDK` (the version
of the project's VPM package) inside a Unity project, else in
`~/.local/share/wasdon/sdk` with a link in `~/.local/bin`. Tell the user when
you install it. Other ways (equivalent):

| where | command |
|---|---|
| macOS / Linux | `curl -fsSL https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/install.sh \| sh` |
| Windows | `irm https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/install.ps1 \| iex` (or `scripts/wasdon.ps1 -Install`) |
| mise | `mise use -g github:anosatsuk124/wasdon-zig@latest` |
| Unity | VPM package **Wasdon Worlds SDK** (repository `https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/vpm.json`); it offers to install the CLI on first open, or **Tools → Wasdon → Setup → Install release CLI** |

Requires CLI 0.3.0 or newer (`wasdon version` must work). Below, `wasdon`
means `scripts/wasdon` or the CLI it found.

## 2. Pick a language and create a project

```sh
wasdon language list --json            # bundled and registered packs
wasdon init MyWorld --lang zig         # copies the starter, generates bindings/
wasdon build MyWorld --json            # → wasm, assembly (checked), metadata, dependencies
```

In Unity, **Tools → Wasdon → Setup → Create world behaviour** does the same
inside `Assets/<name>`, creates a `Program.asset` and a cube with the
UdonBehaviour; saving a source rebuilds it. The starter is a synced switch:
interacting toggles `target` for everyone, late joiners see the current
state.

A project is a directory with `wasdon.json` (`{"version":1,"language":"<id>"}`),
the language's sources, `wasdon.meta.json` (fields, sync) unless the pack
generates metadata from code, and `bindings/` (generated; read its README or
library source first — it documents the language's API).

## 3. Write the behaviour

1. **Find the Udon API.** `wasdon nodes search <text> --lang <id> --json`
   returns exact node names, ports and the pack's declaration for each;
   `wasdon nodes show <exact name> --lang <id>` for one; `wasdon nodes events
   --json` for event labels and their argument variables; `wasdon nodes types
   <text>` for types. The node list covers the whole VRChat Worlds SDK.
2. **Use the pack library** (`bindings/`): typed handles (`GameObject`,
   `Transform`, `VRCPlayerApi`, …), `log`, strings, fields, networking. Drop
   to the raw layer only for what the library lacks.
3. **Events** are exported functions with no parameters: `_start`,
   `_update`, `_interact`, `_onDeserialization`, `_onPlayerJoined`, … and
   custom ones (`Reset`) that buttons, animations, UdonSharp
   (`SendCustomEvent`) or the network (`SendCustomNetworkEvent`) call.
4. **Fields** are Udon variables: Inspector values, synced state, references
   to scene objects, arrays. Declare them (pack macro or `wasdon.meta.json`,
   see [references/metadata.md](references/metadata.md)) and access them
   through the generated getter/setter.
5. **Rules that never change** ([references/rules.md](references/rules.md)):
   handles (objects, strings, vectors, arrays) live in locals or fields,
   never in linear memory and never in arithmetic; events must finish in a
   frame's budget (Udon stops a behaviour after 10 s); every executed
   instruction costs, so keep hot code in `i32` locals.

## 4. Build, check, run — before Unity

```sh
wasdon build MyWorld --json
wasdon inspect <wasm> [--meta <metadata>]      # imports, unsupported WASM features
wasdon check <assembly>                        # must report 0 error(s)
wasdon run <assembly> --events "_start,_interact*2,_update*60" --profile
```

`run` executes the program in the bundled Udon VM emulator and prints its
log (`[info] …`), per-event instruction counts and, with `--profile`, the
hottest externs. Check that every event you rely on is listed (not
"(not exported)") and that the log and field values are what you expect.
Fix compiler errors in the source; translation errors usually name an
unsupported feature or a field without an import
([references/troubleshooting.md](references/troubleshooting.md)).

## 5. Unity, UdonSharp and networking

- The program is an Udon program asset (`Program.asset` from Setup, or a
  **Wasdon Assembly Program Asset** pointing at a `.uasm.txt`). Put it on any
  UdonBehaviour.
- **UdonSharp interop**: a U# script holds a reference to the Wasdon
  behaviour (`UdonBehaviour` field) and calls
  `SetProgramVariable("side", 128)`, `SendCustomEvent("Run")`,
  `GetProgramVariable("data")`. Exported fields show in the Inspector. The
  Wasdon side calls back with `SendCustomEvent` on a behaviour handle it
  holds in a field. [references/unity.md](references/unity.md)
- **Networking**: manual sync — take ownership, change the synced field,
  `RequestSerialization`, apply state in `_onDeserialization`; late joiners
  get synced fields automatically. Read event arguments from their
  variables (`onPlayerJoinedPlayer`) during the event. Test with two
  clients (VRChat SDK Build & Test, Number of Clients 2), including a late
  join after a change. [references/networking.md](references/networking.md)

## 6. Done means

The build is checked (0 errors), the emulator run shows the expected log
and events, the Unity program asset builds without errors, and networked
behaviour was tested with two clients when the feature is networked.

## More

- To author an interface-2 pack with a TOML manifest, Mustache templates and a native library, use `wasdon-add-new-wasm-language`
  (`npx skills add anosatsuk124/wasdon-zig --skill wasdon-add-new-wasm-language`).
- Install both skills for Claude Code and Codex in a project:
  `wasdon skills install --agent all`, or
  `npx skills add anosatsuk124/wasdon-zig --skill wasdon-worlds --skill wasdon-add-new-wasm-language`.
- CLI reference: [references/cli.md](references/cli.md).
