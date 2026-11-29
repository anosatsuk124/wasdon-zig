# Language pack protocol (interface version 1)

## Layout

A pack is a directory (or a ZIP of one) containing `wasdon-language.json`.
`wasdon language new` creates one whose `pack.py` already implements this
protocol and calls your `lang/*.py` functions; this page is what it does.

```json
{
  "id": "swift",                     // lowercase, [a-z][a-z0-9]*(-[a-z0-9]+)*
  "displayName": "Swift",
  "version": "0.1.0",                // semantic version of the pack
  "interfaceVersion": 1,
  "template": "template",            // starter project copied by `wasdon init`
  "commands": {                      // argv per action; first element is a pack-relative
    "doctor":   ["pack.py"],         // executable or .py script (run with the CLI's Python)
    "setup":    ["pack.py"],
    "bindings": ["pack.py"],
    "build":    ["pack.py"]
  },
  "test": {"events": ["_start"], "logs": ["[info] Hello from Wasdon"]}
}
```

Hooks run with the pack directory as working directory and receive the
environment variables `WASDON_SDK` (the CLI's share directory) and
`WASDON_CLI` (the executable).

## One request, one reply

The CLI writes one UTF-8 JSON object to the hook's stdin and reads one JSON
object from its stdout. Diagnostics go to stderr. A nonzero exit status, or a
reply containing `"error": "<message>"`, fails the operation. Every request
has `interfaceVersion` (1), `action`, `language` (the id) and `packRoot`
(absolute path). Every reply must contain `"interfaceVersion": 1`.

| action | extra request fields | reply |
|---|---|---|
| `doctor` | — | `ready` (bool) plus anything useful (`compiler`, `version`, `missing`) |
| `setup` | — | same as doctor, after installing; the CLI calls doctor again |
| `bindings`, `mode: "generate"` | the catalog (`abi`, `sdkVersion`, `nodes`, `types`, `events`) and `outputDir` | write the bindings package into `outputDir`; reply e.g. `{"count": 33291}` |
| `bindings`, `mode: "describe"` | the catalog with `nodes` filtered to the matching ones (`types` and `events` complete) | `{"calls": {"<node name>": "<declaration or call>"}}` for every extern node in the request |
| `bindings`, `mode: "probe"` | the catalog subset in `nodes`, `projectDir` | rewrite the project's sources so the module calls every given extern; reply `{}` |
| `build` | `projectDir`, `outputDir` (temporary), `profile` (`release` default, or `debug`) | `wasm` (path relative to outputDir), optional `metadata` (relative), `dependencies` (paths of every input file, absolute or project-relative) |

`profile` comes from `wasdon build --profile` and the Unity program asset's
Debug/Release setting; map it onto the language's own build profiles
(`cargo build` vs `cargo build --release`, `-O0` vs `-Oz`). The scaffold
passes it to `lang.build.build(..., profile=…)` when that function has a
`profile` parameter. Use the language's package manager when it has one
(Cargo, SwiftPM, Go modules) so users can depend on ordinary libraries.

The CLI then translates the module (`--strict`, with the metadata if given),
checks the assembly and publishes `program.wasm`, `program.uasm` and
`metadata.json` under a content hash. `dependencies` drive Unity's rebuild
on save: list every source and header, including ones outside the project.

## Projects

`wasdon init <dir> --lang <id>` copies `template/` to `<dir>`, generates the
bindings into `<dir>/bindings/` (or copies the pack's prebuilt `bindings/`
when a release ships one) and writes `<dir>/wasdon.json`:
`{"version": 1, "language": "<id>"}`. Sources refer to the bindings by the
relative path `bindings/`. `wasdon build <dir>` sends that directory as
`projectDir`.

The conformance runner stages `template/`, `conformance/abi/`,
`conformance/julia/` the same way (copy, fresh `bindings/`, `wasdon.json`)
in a temporary directory, so these projects must build from a clean copy.
Probe projects are a staged `template/` without its `wasdon.meta.json`.

## Distribution

- Development: `wasdon language add ./path` records a relative path in
  `wasdon.lock.json`; edits take effect immediately.
- Release: zip the pack (at the root or in one folder) and publish it;
  `wasdon language add https://…/pack.zip` pins version and SHA-256 in
  `wasdon.lock.json`. Commit the lock, ignore `.wasdon/`.
- Ids of packs bundled with the CLI cannot be added again.
- Hooks run with the user's permissions: download only pinned, verified
  artifacts.
