---
name: wasdon-add-new-wasm-language
description: Create or migrate a Wasdon interface-2 language pack for compiling a new language to WebAssembly and VRChat Udon. Use for pack authoring, including pinned tools, catalog bindings, a world library, and conformance.
license: MIT
compatibility: Requires the wasdon CLI 0.3.0 or newer, or a development build with language schema and language context. The pack can install its own wasm32 compiler.
metadata:
  repository: https://github.com/anosatsuk124/wasdon-zig
---

# Add a WebAssembly language to Wasdon

The deliverable is a directory containing `wasdon-language.toml`, Mustache templates and code in the pack's language. The CLI supplies the catalog, renderer, installer, emulator and test expectations. Write any generator or build helper the templates cannot express in the pack's own language. All reference paths below are relative to this skill.

## 1. Scaffold the pack

Use `scripts/wasdon --where` to find the CLI or `scripts/wasdon --install` to install it. On Windows, use `scripts/wasdon.ps1 -Where` or `-Install`. Run the printed executable wherever the examples say `wasdon`. Choose an unused lowercase id in place of `mylang`. Start in an empty author workspace.

```sh
wasdon language --help
wasdon nodes --help
wasdon language new mylang --output mylang
cd mylang
wasdon language schema --output .
wasdon language info .                 # interfaceVersion = 2
```

Set `displayName` and `version`. Keep the two local JSON Schemas as the header files for the manifest and the template data. The native scaffold marks substitutions with `TODO(lang)` and supplies metadata for three projects. It needs real source files and a compiler before it can pass validation. The [manifest reference](references/manifest.md) covers all tables, paths and defaults. The [worked C example](assets/reference/c-pack/) contains a finished manifest, all six templates and the public header.

## 2. Pin the tools

Replace the scaffold's `compiler` entry. Declare each compiler, SDK manager or separately distributed linker/optimizer in resolution order. Record its exact version, upstream publication date (`released`), version check, and verified download per supported host or pinned install steps. Choose a release at least seven days old. Only a release fixing a vulnerability may waive the wait with `security` set to the advisory URL. Use the [language recipes](references/languages.md) for target flags and version checks.

```sh
wasdon language conformance . --case release-age
wasdon language setup .
wasdon language doctor . --json       # ready = true, paths to the selected tools
```

## 3. Prove the ABI by hand

Write `conformance/abi/` first. Port [abi.zig](assets/reference/abi.zig) to the new language using direct imports. It shows every symbol, WASM type and field import for the [14 expected log lines](references/conformance.md#abi-program-conformanceabi). Keep the scaffold's `conformance/abi/wasdon.meta.json`. Export `_start`, `_interact`, `Ping` and `Pong` as parameterless void functions. Import externs from `wasdon.v1`, UTF-8 string creation from `udon.static` and field accessors from `wasdon.field`. [ABI reference](references/abi.md)

Replace the placeholder `[build].steps` with the shortest compiler command that builds this one project from `{{project}}` into `{{out}}/program.wasm`. Select freestanding wasm32 and keep the event exports. For now the compiler only needs the hand-written source. The runner stages the project with the scaffold's placeholder bindings and runs the events through the emulator.

```sh
wasdon language conformance . --case abi --json
```

A pass proves the calling convention, metadata and linker flags before generating thousands of declarations. On a compiler or translator error, run the same compiler invocation directly in `conformance/abi/` and inspect the output with `wasdon inspect program.wasm --meta wasdon.meta.json`.

## 4. Describe the names and types

Set `[names]` to the language's member/type styles, keyword escapes and overloading policy. Use `function` for module-wide wrappers. Fill all twelve scalar entries in `[types]` and the four raw native spellings in `[wasm]`. In `[convert]`, spell the raw call and conversions for numbers, booleans, handles and cells. Match these to the handle representation you will generate.

```sh
wasdon nodes names UnityEngineGameObject.__GetComponent__ --style snake --overloads unique --markdown
wasdon language context . --output ../context.json
```

The naming table gives the common catalog names. The context shows the actual names after escaping and the rendered expressions for *your* pack. The JSON is large. Inspect one entry each in `externs`, `handles` and `owners[].members`. Compare a cell with a generic argument before writing templates. If available, use `jq` to read those two members.

```sh
jq '.owners[].members[] | select(.udon_name == "SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32" or .udon_name == "UnityEngineComponent.__GetComponent__T") | {name, params, call, value}' ../context.json
```

See the [context field list](references/manifest.md#binding-and-probe-context) and [catalog guide](references/catalog.md).

## 5. Render raw and typed bindings

Rename `templates/bindings/raw.mustache` and `typed.mustache` to real output filenames plus `.mustache`. Emit one raw import per `externs` row, a nominal handle per `handles` row, and a wrapper per `owners[].members` row. Share a signature partial with `[bindings].describe` so node search shows the declaration users can call. See [binding layers](references/binding-layers.md) and the [C templates](assets/reference/c-pack/templates/bindings/).

```sh
wasdon language bindings . --output ../mylang-bindings
wasdon language conformance . --case bindings
```

Inspect the generated files. Check a void method, a scalar result and an overloaded instance method against the context. Include the generated package in the compiler command when the project first uses it.

## 6. Write the public library and programs

Create `library/`. Its contents are copied directly into each project's `bindings/`. Build the public string, log, field, event, ownership, memory-copy and cell helpers on the typed wrappers. Use the native language's macros, metadata-sidecar templates or a helper in that language to eliminate repeated declarations. [Layer 3 checklist](references/binding-layers.md#layer-3--library)

Move the ABI program onto this API and rerun its original test. Port the [starter](assets/reference/starter.zig) and [Julia kernel](assets/reference/julia.zig) into `template/` and `conformance/julia/` with the same fields, events and outputs. The [conformance reference](references/conformance.md) specifies their behavior. A project using embedded metadata should remove its scaffold sidecar once it supplies the equivalent declarations.

```sh
wasdon language conformance . --case abi --case template --case switch --case julia
```

## 7. Render the coverage probe

Replace `templates/probe/main.mustache` with an entry-source template. Use `[probe].remove` to clear conflicting starter files in the staged project. Loop over `probe_chunks` to export one function per chunk, calling each raw `symbol` with `zero_args`. Export an empty `_start`. The CLI translates these calls and checks the assembly. [Worked probe](assets/reference/c-pack/templates/probe/main.c.mustache)

```sh
wasdon language conformance . --case coverage --coverage 128
```

## 8. Finish the build and verify a consumer

Complete `[build]` for a normal project with multiple source files, release/debug flags, metadata and dependency tracking. Keep intermediate outputs under `{{out}}` or `{{project}}/.wasdon`. Put any native helper under `tools/` and invoke it as a step. Leave `metadata` unset for projects that may use embedded metadata or a sidecar. From the pack directory, create a sibling consumer workspace.

```sh
mkdir ../consumer
cd ../consumer
wasdon language add ../mylang
wasdon init MyWorld --lang mylang
wasdon nodes search GetComponent --lang mylang --limit 2
wasdon build MyWorld --profile debug --json
wasdon build MyWorld --profile release --json
cd ../mylang
```

Check that the JSON names the WASM, checked assembly and dependencies, including imported sources outside the project. Read [pitfalls](references/pitfalls.md) for compiler, template and staging failures.

## 9. Run acceptance

```sh
wasdon language validate .
wasdon language conformance . --coverage all --json
```

Require `passed: true`, all seven case results, and `coverage.externs == coverage.of` in the coverage case. Keep `test.switch` enabled for languages that support the second event. Record the Julia case's `stats.SelfTest.instructions`, `stats.SelfTest.externs` and `check` numbers.

## 10. Document the pack

Write `README.md` with supported hosts, pinned tools and release sources, installation, project layout, a working library example, fields/events/sync, profiles, limitations and the full conformance command. Test its quick start in a fresh consumer directory with `wasdon language add <pack-path>`, `wasdon init MyWorld --lang mylang` and `wasdon build MyWorld`. Bump the manifest's pack version when publishing changed behavior. Local registrations track edits. A distributed ZIP contains the pack at its root or in one enclosing directory and is pinned by digest in the consumer's `wasdon.lock.json`.

The companion `wasdon-worlds` skill covers building a VRChat world using the finished pack.
