# Language pack manifest (interface 2)

Run `wasdon language new mylang` in an empty directory. It creates `mylang/` with the required manifest tables, schemas, sample templates, README and metadata. `wasdon language schema --output mylang` refreshes both JSON Schemas from the installed CLI. `wasdon language info mylang` loads the manifest and reports schema errors with the field path. The pack interface version is 2. The WASM import module remains `wasdon.v1`.

For a runnable demonstration before choosing a compiler, `wasdon language new textdemo --template text` scaffolds a UTF-8 text project backed by Zig. Follow its printed next steps, `wasdon language setup textdemo` and `wasdon language validate textdemo`.

## Files and rendering order

| Pack path | Used by the CLI |
|---|---|
| `wasdon-language.toml` | Read and schema-checked when the pack loads |
| `wasdon-language.schema.json`, `wasdon-context.schema.json` | Editor schemas for the manifest and rendered data |
| `templates/bindings/` | Rendered into the project's `bindings/` |
| `library/` | Copied verbatim over the rendered files, then optional `bindings.steps` run |
| `template/` | Copied when a consumer runs `wasdon init` |
| `conformance/abi/`, `conformance/julia/` | Standalone projects staged with fresh bindings and a `wasdon.json` |
| `templates/probe/` | Rendered into a staged copy of the starter for coverage |
| `templates/partials/` | Reusable snippets for source templates and manifest entries |
| `tools/` | Optional helpers in the pack's language |
| `README.md` | Consumer instructions and library examples |

The renderer preserves the directory structure, removes the final `.mustache` suffix and copies other files byte-for-byte. Give a template the filename its compiler expects plus `.mustache`. Output paths are fixed by template filenames. Use a native helper step if a variable number of files must be produced.

## Manifest tables

```toml
#:schema ./wasdon-language.schema.json
interfaceVersion = 2
id = "mylang"
displayName = "My Language"
version = "0.1.0"
template = "template"

[test]
events = ["_start"]
logs = ["[info] Hello from Wasdon"]
switch = true
```

Use an id matching `[a-z][a-z0-9]*(-[a-z0-9]+)*` and a semantic pack version. `template` and `switch` above show the defaults. Set `switch = false` for a language whose programs cannot export a second event.

```toml
[names]
style = "snake"
types = "pascal"
overloading = false
keywords = ["type", "struct"]
escape = "{{name}}_"
shadowed = ["String", "Array"]
param = "p{{index}}"
receiver = "self"
function = "{{owner_type}}_{{name}}"
```

Use `snake`, `camel` or `pascal` for members and types, or `udon` for full Udon type names. With `overloading = false` (default), each owner's primary overload keeps the short name and the others are disambiguated. With `true`, overloads share the plain name. Use this only when all resulting native declarations can coexist. The CLI starts with snake members, Pascal types and empty keyword/shadow lists. A shadowed short type uses its full Udon name. `param` can interpolate `index` and sanitized `port`. `receiver` is a literal identifier. The optional `function` makes free functions unique across the module (including raw symbols and native type names). The CLI applies `escape` repeatedly as needed for keywords or collisions. An escape must produce a new identifier each time.

```toml
[types]
SystemBoolean = "bool"
SystemByte = "uint8_t"
SystemSByte = "int8_t"
SystemChar = "uint16_t"
SystemInt16 = "int16_t"
SystemUInt16 = "uint16_t"
SystemInt32 = "int32_t"
SystemUInt32 = "uint32_t"
SystemInt64 = "int64_t"
SystemUInt64 = "uint64_t"
SystemSingle = "float"
SystemDouble = "double"
handle = "{{name}}"

[wasm]
i32 = "int32_t"
i64 = "int64_t"
f32 = "float"
f64 = "double"

[convert]
call = "{{symbol}}({{args}})"
separator = ", "
to_raw.value = "({{raw_type}}){{expr}}"
to_raw.handle = "{{expr}}.h"
to_raw.cell = "{{expr}}.h"
from_raw.SystemBoolean = "({{expr}}) != 0"
from_raw.value = "({{type}}){{expr}}"
from_raw.handle = "({{type}}){ {{expr}} }"
```

All twelve scalar keys and all four WASM keys are required. `types.handle` controls use-site spelling (e.g. `"t.{{name}}"`). The CLI assigns a cell its managed array type, a generic type argument its `SystemType` handle, and an unknown handle type the `SystemObject` handle.

The `call` snippet sees `symbol` and the joined raw `args`. `separator` defaults to comma and space. Each conversion sees `expr` (parameter name or complete raw call) and the port fields listed below, including `type`, `udon_type`, `wasm` and `raw_type`. Rule lookup tries the Udon type first, then `receiver` or `generic` for input parameters of that kind, then `value`/`cell`/`handle`, then `default`. The fallback is `{{expr}}`. A type rule can match a cell with that element type. Guard input rules with `{{#cell}}…{{/cell}}{{^cell}}…{{/cell}}` where the representations differ.

```toml
[bindings]
templates = "templates/bindings"
describe = "{{> signature}}"

[probe]
templates = "templates/probe"
chunk = 64
remove = ["main.c"]
```

`describe` is required and renders once with each member as the root context. Use the same declaration partial in your typed template. `chunk` is a positive integer, default 64. `remove` holds project-relative file globs, default empty. Only `externs` and `probe_chunks` shrink to the sampled externs during probing.

## Tools and release age

```toml
[[tools]]
name = "zig"
command = "zig"
version = "0.16.0"
released = 2026-04-13
version_args = ["version"]

[tools.download.macos-aarch64]
url = "https://ziglang.org/download/0.16.0/zig-aarch64-macos-0.16.0.tar.xz"
sha256 = "b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489"
path = "zig-aarch64-macos-0.16.0/zig"
```

For each tool give a unique `name`, exact `version`, actual `released` date (TOML date or ISO date string), and exactly one of `command` or `find`. The `release-age` case fails for future dates and for releases younger than seven days unless `security` contains the HTTPS advisory URL for the vulnerability this release fixes. Take dates, download URLs and SHA-256 digests from upstream. Platform keys combine `macos`/`linux`/`windows` with `aarch64`/`x86_64`. Supply `path` for a tar or ZIP archive, omit it for a bare executable. The [C manifest](../assets/reference/c-pack/wasdon-language.toml) shows all six targets.

Tools resolve in declaration order, from the private download/install directory, a versioned mise/asdf installation, then PATH (shims skipped). `version_args` checks that trimmed stdout equals `version`. Use a `check` step with `expect` for decorated output. For toolchain managers, `find` is a list of commands whose stdout is a path to an existing file. The Cargo entry below uses a previously declared `rustup` tool.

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
install = [{ run = ["{{tools.rustup}}", "toolchain", "install", "1.94.0", "--profile", "minimal", "--target", "wasm32v1-none", "--no-self-update"], env = { RUSTUP_HOME = "{{data}}/rustup", CARGO_HOME = "{{data}}/cargo" } }]
```

The successful find's environment carries into that tool's version and check steps. `language doctor` reports readiness. `language setup` installs missing tools with the platform download or `install` steps, then checks again. `init` and `build` can run setup. The install directory is `{{data}}/<id>/<tool>/<version>/`, under the user's Wasdon toolchain cache.

## Build and steps

```toml
[build]
output = "{{out}}/program.wasm"
depfiles = ["{{out}}/program.d"]

[[build.steps]]
run = ["{{tools.zig}}", "cc", "-target", "wasm32-freestanding", "-mcpu=mvp",
       "-nostdlib", "-Wl,--no-entry", "{{#release}}-Oz{{/release}}", "{{#debug}}-O1{{/debug}}",
       "-MMD", "-MF", "{{out}}/program.d", "-o", "{{out}}/program.wasm",
       { glob = "**/*.c", exclude = ["bindings/**", "build/**", ".wasdon/**"] }]
```

`output` is a path or glob, newest file wins. `metadata` defaults to `wasdon.meta.json` when present. An explicit metadata path must exist for every build, including probes. The translator uses sidecar metadata in preference to embedded metadata. `depfiles` lists Make-style dependency files. `inputs` lists additional file globs (e.g. shared external headers). All four settings are project-relative unless absolute. The CLI tracks project and pack files, excludes staging/build artifacts, translates with `--strict`, checks the assembly and publishes under a content hash.

`build.steps`, `bindings.steps` and tool `find`/`check`/`install` use ordered step arrays. Use a command step for a process and a render step for a JSON-driven source file.

- `run = ["executable", "arg", …]` runs argv directly. Empty rendered arguments drop out. A glob argument like `{ glob = "**/*.swift", base = "{{project}}", exclude = [".wasdon/**"], optional = true }` expands to sorted absolute file paths. A required glob with zero matches fails. A string containing `*` is a literal argument.
- `render = "templates/fields.mustache"`, `data = "wasdon.meta.json"` and `to = "{{out}}/fields.swift"` render with the JSON document as the template's root. The template path is pack-relative. Data and destination paths resolve against `cwd`. Use `each = "wasdon.meta.json"` on a render step when a probe can omit the file.
- Both forms support `cwd`, `when = "debug"` or `"release"` and `each` (one iteration per matching file). Default working directory is the project for builds and pack root for bindings/tool steps. `run` also supports `env` and `expect` (stdout substring). `[build].env` applies to all build commands. A step's environment overrides it.

Step strings see `project`, `pack`, `out` (staging), `data` (tool cache), `profile`, booleans `release`/`debug`, `exe` (Windows suffix), `host.os`, `host.arch`, `tools.<name>` (resolved executable) and `tool_dirs.<name>` (parent directory). An `each` iteration adds `file` (absolute), `stem`, `dir` and `rel`. Binding steps also get `bindings` (output directory) and `context` (path to JSON for a native helper). In a render step, these variables expand the *paths*, while the template body reads the supplied JSON.

## Mustache dialect

| Syntax | Behavior |
|---|---|
| `{{name}}`, `{{a.b}}`, `{{.}}` | Nearest enclosing value, nested lookup, current value. Interpolation inserts unescaped text, as do `{{{name}}}` and `{{& name}}`. A missing interpolation reports template and line. |
| `{{#items}}…{{/items}}` | Iterate a list or enter a truthy object/value. List items have `first`, `last` and zero-based `index` unless the item supplies its own. |
| `{{^items}}…{{/items}}` | Render when the section is false, empty or missing. Use `{{^last}}, {{/last}}` for separators. |
| `{{#fields.@entries}}{{key}}={{value.type}}{{/fields.@entries}}` | Access an object's entries in document order. Useful in a field sidecar render. |
| `{{! comment }}`, `{{> signature}}` | Comment or include a partial. Lookup tries `templates/partials/` then the caller's directory (pack root for manifest snippets), with the given name and then `.mustache` appended. |
| `{{=<% %>=}}` | Change delimiters. Use `<%name%>` where the target language needs literal `{{`. |

Sections look up names through the context stack, so inside a member's `result`, `value` is a Boolean on the result. Interpolate the member's `{{value}}` *after* closing the result section. Quote and escape strings according to the target language. Source templates receive no HTML or language-literal escaping.

## Binding and probe context

`wasdon language context . --owner UnityEngineGameObject --node SetActive --pretty` shows the raw `externs` and typed `owners[].members` for one call. Repeat `--owner` to include several exact Udon type names. `--node` matches a case-insensitive substring of the full extern name. `--limit N` keeps the first N matching externs across those owners in catalog order. The CLI filters the already-resolved names, members, owner/handle rows and probe chunks. An owner-only lookup also finds handle types without members. Filtered output has an empty `events` list. Use `wasdon language context . --output ../context.json` for the full projection, including events. Optional fields below may be absent. Guard them with sections.

| Scope | Fields |
|---|---|
| Root | `sdk_version`, `pack.{id,version,display_name}`, `externs` (catalog order), `handles` (native-name order), `owners` (Udon-name order), `events`, `probe_chunks` |
| Extern | `name` exact import, `symbol` unique identifier, `params[]` with `index,name,wasm,raw_type,zero`, optional `result` with `wasm,raw_type`, `zero_args` joined zeros |
| Owner / handle | `name` Udon type, `type` native declaration name, `short`, `names.{snake,camel,pascal}`, `is_handle`, `members[]`, optional `element` native array element and `array.{element,element_udon,ctor,get,set}` when all three members exist |
| Member | `name`, `function`, `owner`, `owner_type`, `udon_name` exact import, `symbol`, `signature` for docs, `member` (method/getter/setter/constructor/operator), optional `property`, `overloaded`, `primary`, `static`, `instance`, `generic`, `params[]` (all), `arguments[]` (without receiver), optional `receiver` and `result`, `call` raw expression and `value` converted result (same as call for void) |
| Typed parameter / receiver | `index`, `name`, `udon_type`, `type` native, `wasm`, `raw_type` native ABI, `kind` (receiver/argument/generic), `passing` (value/handle/cell), `raw` converted argument and booleans `receiver,value,handle,cell,generic,bool` |
| Typed result | `type`, `udon_type`, `wasm`, `raw_type`, `passing` and booleans `value,handle,bool` |
| Event | `name`, `label`, `arguments[]` with `name,type,variable` |
| Probe chunk | `index` (zero-based), `externs[]` with the same raw shape as above |
