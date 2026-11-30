# Language pack format (interface version 2)

A language pack is **data, templates and the language's own code**. There is
no script in a third language: the CLI reads a declarative manifest, renders
Mustache templates over the node catalog, finds or installs pinned
toolchains, and runs the build commands the manifest lists. Anything a
template cannot express is done by a helper written in the pack's own
language and run as a step (a Go pack's helper is Go, run by `go run`).

The manifest's JSON Schema and the template context's JSON Schema are the
"header files" of the format: `wasdon language schema` writes both, editors
validate and complete the manifest with them, and `wasdon language validate`
rejects anything they do not allow.

Interface version 1 (an executable that answers JSON requests,
`wasdon-language.json`) is deprecated. The host still loads CLI 0.2 packs.
A TOML manifest takes precedence if both files exist in a directory.

## Layout

```
<id>/
  wasdon-language.toml          the manifest (this document)
  wasdon-language.schema.json   written by `wasdon language new` / `schema`; referenced by the manifest's first line
  wasdon-context.schema.json    schema for the data available to bindings and probe templates
  templates/
    bindings/                   rendered into a project's bindings/ (Layers 1 and 2)
    probe/                      rendered into a staged project for the coverage probe
    partials/                   {{> name}} partials shared by both
  library/                      Layer 3, hand-written, copied over the rendered bindings
  template/                     the starter project copied by `wasdon init`
  conformance/abi/              the ABI test program  (wasdon.meta.json given by the scaffold)
  conformance/julia/            the benchmark program (wasdon.meta.json given by the scaffold)
  tools/                        optional helpers in the pack's own language
  README.md
```

Every file under `templates/bindings/` and `templates/probe/` is rendered when
its name ends in `.mustache` (the suffix is dropped) and copied verbatim
otherwise, keeping its relative path. Rendering is deterministic: the same
catalog and pack give byte-identical files.

## Manifest

```toml
#:schema ./wasdon-language.schema.json
interfaceVersion = 2
id = "rust"                       # [a-z][a-z0-9]*(-[a-z0-9]+)*
displayName = "Rust"
version = "0.3.0"                 # semantic version of the pack
template = "template"             # default

[test]                            # what the template's events must log
events = ["_start"]
logs = ["[info] Hello from Wasdon"]
switch = true                     # default; false for packs whose programs cannot export a second event
```

### `[names]` — how catalog names become identifiers

```toml
[names]
style = "snake"                   # members: "snake" | "camel" | "pascal"
types = "pascal"                  # handle types: "pascal" | "snake" | "camel" | "udon" (full Udon name)
overloading = false               # false: node.unique[style] (C, Zig, Rust, Go); true: node.plain[style] (C++, Swift)
keywords = ["as", "break", "fn"]  # identifiers to escape (members, parameters, types)
escape = "{{name}}_"              # default
shadowed = ["String", "Array", "Type", "Object"]   # type names that keep their full Udon name (SystemString)
param = "p{{index}}"              # default; "{{port}}" uses the port's own (sanitized) name
receiver = "self"                 # default; the receiver parameter's name
function = "{{owner_type}}_{{name}}"   # optional: free-function names for languages without methods (C)
```

Member names come from the catalog's naming table (`wasdon nodes names`), so
every pack names `GetValue_SystemInt32_SystemInt32_SystemInt32` the same way
for its style: `get_value_int32_int32_int32` without overloading, `GetValue`
with it. Names are unique within their owner; `function` names are unique
across the module (the CLI appends `escape` until they are).

The defaults are snake-case members, Pascal-case types, unique overload
names and empty keyword and shadow lists. The CLI applies the escape
template to the current name on each collision, including collisions with
raw symbols and native type names for free functions. Parameter names
also avoid native type names and earlier parameters. An escape rule that
repeats a conflicting name fails with a diagnostic.

### `[types]`, `[wasm]` — the typemap

```toml
[types]                           # every value-passed Udon scalar, all twelve required
SystemBoolean = "bool"
SystemByte = "u8"
SystemSByte = "i8"
SystemChar = "u16"
SystemInt16 = "i16"
SystemUInt16 = "u16"
SystemInt32 = "i32"
SystemUInt32 = "u32"
SystemInt64 = "i64"
SystemUInt64 = "u64"
SystemSingle = "f32"
SystemDouble = "f64"
handle = "{{name}}"               # default; how a handle type is spelled where it is used (Zig: "t.{{name}}")

[wasm]                            # Layer 1 types for WebAssembly value types, all four required
i32 = "i32"
i64 = "i64"
f32 = "f32"
f64 = "f64"
```

A handle port's type is its Udon type's handle type, or the `SystemObject`
handle type when there is none (generic placeholders such as `T`). A cell
port's type is the handle type of its array (`SystemInt32Array`), a generic
port's is `SystemType`'s. The CLI also provides handle types for concrete
receivers and cell arrays that lack a corresponding `Type_` node.

### `[convert]` — moving values between Layer 2 and Layer 1

```toml
[convert]
call = "unsafe { sys::{{symbol}}({{args}}) }"   # required: the Layer 1 call; {{args}} = raw arguments joined by separator
separator = ", "                                # default
to_raw.value = "{{expr}} as {{wasm}}"           # typed argument -> Layer 1 argument
to_raw.handle = "{{expr}}.0"
to_raw.cell = "{{expr}}.0"
from_raw.SystemBoolean = "({{expr}}) != 0"      # Layer 1 result -> typed result
from_raw.value = "({{expr}}) as {{type}}"
from_raw.handle = "{{type}}({{expr}})"
```

Each `to_raw`/`from_raw` lookup tries the port's Udon type
(`SystemBoolean`), then its kind (`receiver` or `generic`, to_raw only),
then its passing (`value`, `handle`, `cell`), then `default`
(`"{{expr}}"`). The snippet sees `expr`, `type` (native), `udon_type`,
`wasm` and `raw_type`, along with the parameter or result fields below.
A Udon-type override also matches a cell of that element type. A snippet
can use `{{#cell}}` and `{{^cell}}` to handle those two representations.

### `[bindings]`, `[probe]`

```toml
[bindings]
templates = "templates/bindings"  # default
describe = "fn {{owner_type}}::{{name}}({{#params}}{{name}}: {{type}}{{^last}}, {{/last}}{{/params}}){{#result}} -> {{type}}{{/result}}"
# steps = [...]                   # optional, run after rendering (formatters, or a generator in the pack's language)

[probe]
templates = "templates/probe"     # default
chunk = 64                        # externs per probe function
remove = ["*.rs"]                 # project-relative globs deleted before rendering (the template's entry sources)
```

`describe` is rendered with a member's context and shown by
`wasdon nodes search --lang <id>`. The probe templates are rendered with
`externs` and `probe_chunks` limited to the externs being probed into a
staged copy of `template/` (without `wasdon.meta.json`), which the CLI then
builds and translates; it is never run. After rendering the bindings the CLI
copies `library/` over them and executes the optional binding steps.

### `[[tools]]` — finding and installing pinned toolchains

```toml
[[tools]]
name = "zig"                      # referenced as {{tools.zig}} (path) and {{tool_dirs.zig}} (its directory)
command = "zig"                   # looked up in the pack's install dir, mise/asdf installs of `version`, then PATH (shims skipped)
version = "0.16.0"
released = 2026-04-13             # when that version was published (TOML date or "YYYY-MM-DD")
# security = "https://…"         # the advisory a release fixes: lifts the seven-day rule
version_args = ["version"]        # `<path> version` must print `version`
[tools.download.macos-aarch64]    # <os>-<arch>: os = macos | linux | windows, arch = aarch64 | x86_64
url = "https://ziglang.org/download/0.16.0/zig-aarch64-macos-0.16.0.tar.xz"
sha256 = "…"
path = "zig-aarch64-macos-0.16.0/zig"   # the executable inside a .tar.gz/.tgz/.tar.xz/.zip; omit for a bare executable
```

Instead of `command`, a tool may be found by commands, the first whose
standard output is an existing file winning:

```toml
[[tools]]
name = "cargo"
version = "1.94.0"
released = 2026-03-05
find = [
  { run = ["{{tools.rustup}}", "which", "--toolchain", "1.94.0", "cargo"], env = { RUSTUP_HOME = "{{data}}/rustup" } },
  { run = ["{{tools.rustup}}", "which", "--toolchain", "1.94.0", "cargo"] },
]
check = [{ run = ["{{tools.rustup}}", "target", "list", "--installed", "--toolchain", "1.94.0"], expect = "wasm32v1-none" }]
install = [{ run = ["{{tools.rustup}}", "toolchain", "install", "1.94.0", "--profile", "minimal", "--target", "wasm32v1-none", "--no-self-update"], env = { RUSTUP_HOME = "{{data}}/rustup", CARGO_HOME = "{{data}}/rust-cargo" } }]
```

`wasdon language doctor` finds every tool in order (a tool may use the ones
before it) and runs its `check` steps; the pack is ready when all pass.
`wasdon language setup` downloads (verifying SHA-256) or runs `install` for
each missing tool, then checks again. Downloads go to
`{{data}}/<pack id>/<tool>/<version>/`; `data` is the per-user toolchain
cache (`~/.local/share/wasdon/toolchains`, `%LOCALAPPDATA%` on Windows).
`wasdon build` and `wasdon init` run setup when the pack is not ready.

Every tool names the date its pinned version was `released`. Conformance
(and therefore `validate`) fails while that date is less than seven days
old, unless `security` gives the URL of the advisory the release fixes: the
project adopts new releases only after a week, vulnerability fixes at once
(`docs/supply-chain.md`). Take the date from the project's own release index
(`date` in ziglang.org's `index.json`, the `date` of Rust's
`channel-rust-<version>.toml`).

`version_args` opts into exact stdout version checking. A tool whose
version command includes additional text can check it with `expect`.
The successful `find` step's environment also applies to that tool's
version check and `check` steps. This keeps the Rust example's target
check in the same rustup home as its selected Cargo. Step-specific
environment values take precedence. Bare downloads use the tool name
and platform executable suffix as their filename.

### `[build]`

```toml
[build]
output = "{{project}}/.wasdon/cargo-target/wasm32v1-none/{{profile}}/*.wasm"   # path or glob; newest match wins
# metadata = "{{project}}/wasdon.meta.json"   # default when that file exists
depfiles = ["{{project}}/.wasdon/cargo-target/wasm32v1-none/{{profile}}/*.d"]   # Make-style; prerequisites become dependencies
# inputs = ["{{pack}}/library/**"]            # extra dependencies outside the project
env = { RUSTC = "{{tool_dirs.cargo}}/rustc" }

[[build.steps]]
run = ["{{tools.cargo}}", "build", "{{#release}}--release{{/release}}", "--target", "wasm32v1-none",
       "--manifest-path", "{{project}}/Cargo.toml", "--target-dir", "{{project}}/.wasdon/cargo-target"]
```

The CLI copies `output` to the staging directory, translates it (`--strict`,
with `metadata` when present), checks it and publishes the result. Every
project file outside `.wasdon/`, version control and the build output
directory is a dependency; `depfiles` and `inputs` add
more (Unity rebuilds when any of them changes). `profile` is `release`
(default) or `debug`, from `wasdon build --profile` or the Unity asset.

## Steps

Build steps, bindings steps and tool `find`/`check`/`install` entries share
one form:

```toml
{ run = ["…"], cwd = "{{project}}", env = { K = "v" }, when = "release", each = "**/*.dsp", expect = "text" }
{ render = "templates/fields.swift.mustache", data = "{{project}}/wasdon.meta.json", to = "{{out}}/fields.swift" }
```

- `run`: the command. Every string is rendered with the step context; an
  element that renders to the empty string is dropped (so
  `"{{#debug}}-O1{{/debug}}"` adds an argument only for debug builds). An
  element `{ glob = "**/*.c", exclude = ["bindings/**"], base = "{{project}}" }`
  expands to the matching files, sorted, as absolute paths; no match is an
  error unless `optional = true`.
- `cwd`: default the project for build steps, the pack otherwise.
- `env`: added to the environment; `[build].env` applies to every build step.
- `when`: `"release"` or `"debug"`; the step runs only for that profile.
- `each`: a glob (relative to `cwd`); the step runs once per match with
  `file`, `stem`, `dir` and `rel` in its context.
- `expect`: the command's standard output must contain this text (checks).
- `render`: renders a pack template with a JSON document as context and
  writes it to `to`.

Paths for `data` and `to` are relative to the step's working directory.
Build `output`, `metadata`, `inputs` and `depfiles` are project-relative
unless absolute. Probe chunk sizes are positive integers. With no declared
metadata path, the host automatically uses an existing `wasdon.meta.json`.

The step context has `project`, `out` (the staging directory), `pack`,
`data`, `profile`, `release` and `debug` (booleans), `exe` (`.exe` on
Windows, else empty), `host.os`, `host.arch`, `tools.<name>`,
`tool_dirs.<name>`, and inside bindings steps `bindings` (the output
directory) and `context` (a JSON file with the template context below).

## Mustache

Templates use Mustache (spec v1.4: interpolation, sections, inverted
sections, comments, partials, set delimiters), with these differences:

- No HTML escaping: `{{x}}`, `{{{x}}}` and `{{& x}}` all insert the text as is.
- Interpolating a name that is not found anywhere in the context stack is an
  error naming the template and line (a typo fails instead of producing
  silent gaps). In a section or inverted section a missing name is false.
- Every JSON object also answers `@entries`: a list of `{key, value}` in
  document order, so `{{#fields.@entries}}{{key}}{{/fields.@entries}}`
  iterates the fields of a `wasdon.meta.json`.
- Every list item has `first`, `last` and `index` (0-based) unless it
  defines them itself: `{{^last}}, {{/last}}` separates.
- Partials are looked up in `templates/partials/` and then next to the
  calling template (the pack root for manifest snippets). Each directory is
  searched for the requested name and then the name plus `.mustache`.

Use `{{=<% %>=}}` where a language's own syntax is full of `{{`.

## Template context

`wasdon language context [pack]` prints the full, compact JSON described by
`wasdon-context.schema.json`. Use `--pretty` to indent it or `--output FILE`
to write it to a file. For a single typed call and its raw declaration, run:

```sh
wasdon language context . --owner UnityEngineGameObject --node __SetActive__ --limit 1 --pretty
```

Repeat `--owner TYPE` to include several exact Udon owner names. The
case-insensitive `--node TEXT` substring matches the full extern name.
A positive `--limit N` caps matching externs in catalog order across all
owners. Filtering takes place after the pack resolves names and conversions.
The inspection view includes the matching externs, members, their owners
and handle rows, and recomputed probe chunks. An explicitly selected
memberless handle also appears when no node substring is given. Filtered
views have an empty `events` list. Use the full context for event templates.

| name | value |
|---|---|
| `sdk_version`, `pack.id`, `pack.version`, `pack.display_name` | strings |
| `externs` | every extern node, catalog order (Layer 1) |
| `handles` | every type that gets a handle type, sorted by native name |
| `owners` | every type with members or a handle type, sorted by Udon name |
| `events` | standard events: `name`, `label`, `arguments[]` (`name`, `type`, `variable`) |
| `probe_chunks` | `index` and `externs` (at most `[probe].chunk` each) |

**Extern** (`externs[]`): `name` (exact import name), `symbol` (unique raw
identifier), `params[]` (`index`, `name`, `wasm`, `raw_type`, `zero` = `0` or
`0.0`), `result` (`wasm`, `raw_type`; absent for void), `zero_args` (zeros
joined by the separator, for the probe).

**Owner / handle** (`owners[]`, `handles[]`): `name` (Udon), `type` (native
type name after `[names].types`, `shadowed` and keyword escaping), `short`,
`names` (`snake`, `camel`, `pascal`), `is_handle`, `members[]`, `element`
(native element type for arrays), `array` (`element`, `element_udon`,
`ctor`, `get`, `set` member names, when the array has all three nodes).

**Member** (`owners[].members[]`): `name`, `function` (from
`[names].function`, else `name`), `owner`, `owner_type`, `udon_name`,
`symbol`, `signature` (`Array.GetValue(Int32 index1, Int32 index2) ->
Object`, for doc comments), `member` (`method` | `getter` | `setter` |
`constructor` | `operator`), `property`, `overloaded`, `primary`, `static`,
`instance`, `generic`, `params[]` (receiver first), `arguments[]` (without
the receiver), `receiver`, `result`, `call` (`[convert].call` rendered with
the raw arguments), `value` (`from_raw` applied to `call`, or `call` for
void).

**Param** (`params[]`, `arguments[]`, `receiver`): `index`, `name`,
`udon_type`, `type`, `wasm`, `raw_type`, `kind` (`receiver` | `argument` |
`generic`), `passing` (`value` | `handle` | `cell`), `raw` (`to_raw`
rendered for this parameter) and the booleans `receiver`, `value`,
`handle`, `cell`, `generic`, `bool`.

**Result** (`result`): `type`, `udon_type`, `wasm`, `raw_type`, `passing`
and the booleans `value`, `handle`, `bool`.

## Commands

| command | does |
|---|---|
| `wasdon language new <id> [--output dir]` | writes the scaffold and schemas and reports the next steps for that template |
| `wasdon language schema [--output dir]` | writes `wasdon-language.schema.json` and `wasdon-context.schema.json` |
| `wasdon language info [pack]` | reads a manifest and reports its id, display name, version and interface version; used for Julia gallery discovery |
| `wasdon language context [pack] [--owner TYPE] [--node TEXT] [--limit N] [--pretty] [--output FILE]` | full template context or selected externs as JSON |
| `wasdon language validate [pack]` | checks the manifest and toolchain, then runs release-age, bindings, starter, enabled switch and any supplied ABI or Julia projects |
| `wasdon language doctor/setup [pack]` | tools |
| `wasdon language bindings [pack] --output dir` | renders the bindings and copies `library/` |
| `wasdon language conformance [pack] [--coverage n\|all]` | the full suite (`docs/language-packs.md`), skipping the switch case when `test.switch = false` |
