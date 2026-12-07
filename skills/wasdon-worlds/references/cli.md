# wasdon CLI reference

Every SDK command accepts `--json` (one JSON document on stdout; errors as
`{"error": …}` on stderr with exit status 1) and `--registry <dir>` (the
directory whose `wasdon.lock.json` lists added packs; default: the nearest
ancestor that has one).

## Installation and agents

| command | does |
|---|---|
| `wasdon version` | prints the CLI version |
| `wasdon doctor [--json]` | executable, SDK directory, Python, node catalog version, packs, project, skill status |
| `wasdon skills list` | skills bundled with this CLI |
| `wasdon skills install [--agent claude\|agents\|all] [--project DIR] [--global] [--force]` | copies the skills into `.claude/skills/` (Claude Code) and/or `.agents/skills/` (Codex, Cursor, Gemini CLI, …) of the Unity/git project, or of your home with `--global`; edited files are kept unless `--force` |

## Projects

| command | does |
|---|---|
| `wasdon init [DIR] --lang ID` | new project from the pack's starter, with generated `bindings/` |
| `wasdon build [PROJECT] [--output DIR]` | compile with the pack, translate (`--strict`), check; prints `wasm`, `assembly`, `metadata`, `dependencies`; outputs are content-addressed under `PROJECT/.wasdon/build` |

## Language packs

| command | does |
|---|---|
| `wasdon language list` | bundled (`source: bundled`), local (`local`) and pinned ZIP (`zip`) packs |
| `wasdon language add PATH\|URL` | register a pack directory or a ZIP URL (pins version + SHA-256 in `wasdon.lock.json`; commit it, ignore `.wasdon/`) |
| `wasdon language doctor\|setup ID\|DIR` | toolchain status / install |
| `wasdon language bindings ID\|DIR --output DIR` | regenerate a bindings package |
| `wasdon language info ID\|DIR` | manifest identity, version and pack interface |
| `wasdon language schema --output DIR` | write both interface-2 editor schemas |
| `wasdon language context [ID\|DIR] [--owner TYPE] [--node TEXT] [--limit N] [--pretty] [--output FILE]` | inspect raw imports and typed wrappers, or dump the full context with no filters |
| `wasdon language validate ID\|DIR` | check toolchain readiness, then release age, bindings, starter, enabled switch and any supplied ABI/Julia projects |
| `wasdon language conformance ID\|DIR [--case …] [--coverage N\|all\|0]` | the full acceptance suite for pack authors |
| `wasdon language new ID [--output DIR] [--template native\|text]` | scaffold a new pack (see the add-language skill) |

## Udon API discovery

| command | does |
|---|---|
| `wasdon nodes search TEXT [--lang ID] [--limit N]` | substring search over externs, types and events; with a pack, its declaration per extern |
| `wasdon nodes show NAME [--lang ID]` | one node by exact name, with ports |
| `wasdon nodes types [TEXT]` | Udon types: full and short names, value vs handle |
| `wasdon nodes events [TEXT]` | standard events: label (`_onPlayerJoined`) and argument variables (`onPlayerJoinedPlayer`) |
| `wasdon nodes names [TEXT] [--owner TYPE] [--limit N] [--style snake\|camel\|pascal] [--markdown]` | catalog naming table in the selected style. Repeat `--owner` for several exact Udon types. |
| `wasdon nodes setup [--sdk-zip PATH] [--output PATH]` | generate a project-local catalog with the .NET 8 SDK (Unity generates it when the Worlds project opens) |
| `wasdon nodes catalog [--raw] [--output FILE]` | the entire catalog as JSON, or the raw `udon_nodes.txt` rows |

## Translator, checker, emulator

| command | does |
|---|---|
| `wasdon inspect MODULE.wasm [--meta FILE] [--imports] [--json]` | size, imports, everything the translator does not support (untruncated; `--imports` lists all imports in module order, `--json` emits JSON) |
| `wasdon translate MODULE.wasm [-o OUT.uasm] [--meta FILE] [--strict] [--stats] [--stub-unknown-imports] [--target-int64-xor-hash]` | WebAssembly → Udon Assembly (`--stub-unknown-imports` stubs unbound non-extern imports to preview size/heap stats; `--target-int64-xor-hash` enables 2-extern `i32.wrap_i64` on verified Unity 2022.3 Mono runtimes) |
| `wasdon check PROGRAM.uasm` | Udon Assembly rules, node list, heap size (must be 0 errors) |
| `wasdon run PROGRAM.uasm [--events "_start,_interact*3,_update*60"] [--set NAME=VALUE] [--set-bytes NAME=PATH] [--profile [N]] [--quiet] [--max-steps N]` | run events in the Udon VM emulator with optional field injection; logs, instruction and extern counts |

Modules built for WASI preview 1 (`wasm32-wasi`, `wasm32-wasip1`) translate
as they are: stdout lines become `Debug.Log`.
