---
name: wasdon-add-new-wasm-language
description: Add a programming language to Wasdon (WebAssembly → VRChat Udon) as a language pack — toolchain setup, a generated -sys binding layer for all 33k Udon externs, typed handle wrappers, an idiomatic Udon library (events, synced fields, strings, networking) and a starter — using only this skill and the wasdon CLI, verified by `wasdon language conformance`. Use when someone wants to write VRChat worlds in a new language (Swift, Go, C++, Nim, Faust, AssemblyScript, …) or to rebuild an existing pack.
license: MIT
compatibility: Needs the wasdon CLI 0.3.0 or newer (scripts/wasdon finds or installs it), Python 3.11+ (bundled with release CLIs) and the language's own compiler for wasm32.
metadata:
  repository: https://github.com/anosatsuk124/wasdon-zig
---

# Add a WebAssembly language to Wasdon

Wasdon translates a WebAssembly module into Udon Assembly for VRChat. A
**language pack** teaches the `wasdon` CLI one language: how to install its
compiler, how to generate bindings from the Udon node catalog, and how to
build a project. Everything you need is in this skill and in the CLI; you do
not need the Wasdon source repository.

The work is mechanical. Follow the steps in order, run the command at the
end of each step, and do not move on while it fails.

## Step 0 — Find the CLI and read the contract

```sh
scripts/wasdon --where          # path of the CLI; exits 3 if missing
scripts/wasdon --install        # only if missing: GitHub release, SHA-256 verified
wasdon version                  # must print 0.3.0 or newer
wasdon doctor --json            # paths, bundled packs, Python
```

(`scripts/wasdon` lives next to this file. Below, `wasdon` means that CLI.)

Read these references before writing code; they are short and exact:

| File | What it fixes |
|---|---|
| [references/protocol.md](references/protocol.md) | pack layout, manifest, the four actions, JSON requests and replies |
| [references/abi.md](references/abi.md) | how a module calls Udon (`wasdon.v1`), handles, strings, cells, fields, events, metadata, supported WASM |
| [references/catalog.md](references/catalog.md) | the node catalog: `wasdon nodes catalog`, its JSON, the raw `udon_nodes.txt` rows |
| [references/binding-layers.md](references/binding-layers.md) | what to generate (raw, typed) and write (library), naming rules, the probe |
| [references/conformance.md](references/conformance.md) | the programs you must write and the exact output the CLI expects |
| [references/languages.md](references/languages.md) | per-language import/export syntax, freestanding targets, toolchain sources |
| [references/pitfalls.md](references/pitfalls.md) | failures others already hit, with fixes |

## Step 1 — Scaffold

```sh
wasdon language new <id> --output ./<id>     # id: lowercase, e.g. swift, go, cpp
cd <id>
```

You get a working protocol implementation (`pack.py`, `wasdon_pack/` — do
not edit) and files marked `TODO(lang)`:

```
wasdon-language.json   set displayName; keep commands and test
lang/toolchain.py      doctor() / setup()
lang/bindings.py       generate() / describe() / probe()
lang/build.py          build()
library/               your hand-written Udon library (Layer 3)
template/              the starter project (wasdon.meta.json given)
conformance/abi/       ABI test program   (wasdon.meta.json given)
conformance/julia/     benchmark program  (wasdon.meta.json given)
README.md              write the pack's user documentation here
```

## Step 2 — Toolchain (`lang/toolchain.py`)

Implement `doctor()` (detect, no side effects) and `setup()` (install a
pinned version into `wasdon_pack.data_dir()`, verify SHA-256, no sudo).
Prefer the freestanding/minimal-runtime flavour of the language
(languages.md). Use `wasdon_pack.which(name, version=...)`, never a
version-manager shim (pitfalls.md).

```sh
wasdon language doctor .    # {"ready": true, ...}
wasdon language setup .     # idempotent
```

## Step 3 — Prove the ABI by hand

Before generating anything, write the smallest module in your language that
imports `UnityEngineDebug.__Log__SystemObject__SystemVoid` from `wasdon.v1`
and `SystemString.__Copy__SystemString__SystemString` from `udon.static`
(abi.md §3), exports `_start`, and logs `Hello from Wasdon`. Implement
`lang/build.py` for it and put it in `template/` temporarily. It declares no
fields, so move `template/wasdon.meta.json` aside until Step 6 (the
translator rejects declared fields whose imports are missing). The
scaffold's `generate()` writes nothing until Step 4, so the template case
can run now:

```sh
wasdon language conformance . --case template
```

Fix the build until the CLI's translator accepts the module (abi.md §7 lists
what it rejects; `wasdon inspect <wasm>` names the first problem).

## Step 4 — Generate the raw and typed layers (`lang/bindings.py`)

Implement `generate()`, `describe()` and `probe()` exactly as
binding-layers.md specifies: one raw import per extern (all 33,291), one
nominal handle type per Udon handle type, one typed member per extern.
Then:

```sh
wasdon language bindings . --output /tmp/<id>-bindings     # inspect the files
wasdon language conformance . --case bindings --case coverage --coverage 2048
```

`coverage` builds probe programs that call the sampled externs through your
raw layer and checks that every one reaches the assembly. Run `--coverage
all` once at the end.

## Step 5 — Write the Udon library (`library/`, Layer 3)

The idiomatic API users actually write against (binding-layers.md §3):
logging, strings, events, fields (getters/setters and synced variables),
networking, memory ↔ `byte[]` copies, cells for `ref`/`out`, type handles.
Use the language's macro or code-generation facility for the declarative
parts (behaviour/field/event definitions that also produce `__udon_meta`)
when it has one. A project's `wasdon.meta.json` is passed to the translator
with `--meta` and **replaces** embedded metadata, so once your library
embeds `__udon_meta`, delete `wasdon.meta.json` from `template/` and the
conformance projects (keep the same fields, types, defaults and sync).

## Step 6 — Starter and conformance programs

Write, in your language, against your library (conformance.md has the exact
behaviour, a reference implementation in Zig, and the expected logs):

- `template/` — the starter world behaviour: synced switch toggling a target.
- `conformance/abi/` — exercises every ABI feature and prints 14 exact lines.
- `conformance/julia/` — the integer Julia-set kernel with the gallery interface.

```sh
wasdon language conformance . --coverage all     # every case must pass
```

## Step 7 — Document, register, use

1. Write `README.md` in the pack: install, project layout, library API with
   examples, how fields/events/sync are declared, limitations.
2. Bump `version` in `wasdon-language.json` when behaviour changes.
3. From a consumer directory: `wasdon language add <path-or-zip-url>`, then
   `wasdon init MyWorld --lang <id>` and `wasdon build MyWorld --json`.
   In Unity, Tools → Wasdon → Setup lists the pack.

## Acceptance

Done means `wasdon language conformance . --coverage all --json` prints
`"passed": true` with the six cases `bindings`, `template`, `switch`, `abi`,
`julia`, `coverage`, and the pack's README documents the library. Report the
`julia` case's `stats.SelfTest.instructions` and `check` numbers: they are
the language's benchmark against the others.

## Related skills

`wasdon-worlds` (same repository) covers using an installed pack to build a
world. The `skills` CLI has no dependency field; install both with
`npx skills add anosatsuk124/wasdon-zig --skill wasdon-worlds --skill wasdon-add-new-wasm-language`.
