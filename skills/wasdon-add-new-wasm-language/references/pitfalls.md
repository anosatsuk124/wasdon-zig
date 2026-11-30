# Troubleshooting a pack

## Tools and builds

| Symptom | Check and fix |
|---|---|
| Validation reports `toolchain unavailable` | Check the missing pin or target with `wasdon language doctor .`. For a new native scaffold replace `TODO(lang)-compiler` in the manifest, then run `wasdon language setup .`. |
| Doctor cannot find an installed compiler | `command` searches for real executables and skips PATH shims. Give the exact version, or use `find` to print the executable path. `version_args` compares the entire trimmed stdout. For a banner use a `check` step with a version-specific `expect`. |
| `release-age` fails | Compare each tool's `released` to the upstream publication date. A date seven days ago passes, a future date always fails. Pin an older version if necessary. Use `security` only for a release fixing the linked vulnerability. |
| A command works interactively but fails in a staged project | `run` is argv with one element per argument. Use `{{tools.name}}`, explicit `env`, `cwd` and glob objects. Quote paths in TOML without adding shell quotes inside those strings. A sibling executable that selects a mode by its name (e.g. `clang++`) needs the correct executable name. |
| Build picks stale WASM or compiles duplicate sources | Narrow `build.output` to the current profile and package. Exclude `.wasdon/**` and generated artifacts from recursive globs. Stage intermediates under `out` or `.wasdon`. |
| A consumer build still uses old bindings | Regenerate into its `bindings/` with `wasdon language bindings <pack> --output <project>/bindings`, or test in a fresh consumer directory after changing output filenames. Conformance always stages fresh bindings. |
| Unity misses a shared header or external dependency | List additional sources with `build.inputs` or emit Make-style files and include them in `build.depfiles`. Inspect `dependencies` in `wasdon build <project> --json`. |

## Templates and naming

- **Missing interpolated name.** Inspect the scope in `wasdon-context.schema.json` or `language context`. An extern has `name` (import) and `symbol` (local identifier). A member has `udon_name` (import), `name` (typed member) and `function` (free function). Use `{{#result}}…{{/result}}` and `{{^result}}…{{/result}}` for non-void/void. A misspelled section silently renders as false.
- **Wrong code despite a successful render.** Lookup walks outward. A parameter or result's `value` is a Boolean, while a member's `value` is source code. Close the parameter/result section before emitting the member body. Include a real signature partial: an unresolved partial can render empty text.
- **Braces, quotes or reserved words break the compiler.** Interpolation is verbatim even with double braces. Write native string quoting yourself. Separate literal braces from tags or use `{{=<% %>=}}`. List keywords under `names.keywords`, use `names.shadowed` for types conflicting with language built-ins, and choose a repeatable `escape` such as `"{{name}}_"`.
- **Two overloads become the same native declaration.** Check `wasdon nodes names <query> --owner <UdonType> --overloads unique --markdown`. Use `overloading = false` when the native signature collapses different Udon types. For free functions use `function = "{{owner_type}}_{{name}}"`. Reuse the generated names when describing calls.
- **An out parameter compiles as a scalar.** A Udon-type override precedes `to_raw.cell`. If `to_raw.SystemBoolean` handles booleans, guard it with `cell` for a Boolean-array cell too. Test a cell and a scalar through the same template.
- **The probe lost its bindings or defines an event twice.** Limit `probe.remove` to starter entry files. Globs can also match generated sources in `bindings/`. Keep probe exports alive at link time, and guard sidecar-driven code generation with `each = "wasdon.meta.json"`.
- **Generated sources overwhelm the compiler.** Keep wrappers inline/internal when possible. Use `probe.chunk` to bound function size and `--shard` to bound externs per coverage build. A native `bindings.steps` helper can split by owner. Preserve all raw imports.

## Compiler and ABI

- **Undefined extern at link time.** Use the target language's wasm import annotations with module `wasdon.v1` and the exact node name. Dead stripping of unused imports is expected. The coverage probe exports functions that actually call the selected imports.
- **A metadata field has no matching import.** Check `wasdon inspect program.wasm --meta wasdon.meta.json`. Use the field getter/setter or retain it explicitly, e.g. a C `__attribute__((used))` table of function pointers. Keep the metadata module and names identical to the imports. Remove obsolete sidecars when moving to embedded metadata.
- **Duplicate `_start` or missing events.** Use freestanding/reactor mode and linker `--no-entry` where supported. WASI command runtimes may define `_start` themselves. Explicitly export every event with a parameterless void signature.
- **Unsupported WASM features.** Generic LLVM targets can enable multi-value, reference types, SIMD or exceptions. Select an MVP target. For `zig cc`, `-mcpu=mvp+bulk_memory+sign_ext+nontrapping_fptoint` enables supported extensions. For clang use `-mcpu=mvp -mbulk-memory -msign-ext -mnontrapping-fptoint`. For Rust use `wasm32v1-none`. `wasdon inspect` reports unsupported constructs.
- **Bad handles, strings or booleans.** A handle represents a heap slot. Keep it in locals/parameters/returns and Udon fields. Watch for shadow-stack spills in debug builds. Create String handles via `udon.static` Copy before logging. Pass booleans across raw imports as `i32` zero or one.
- **Enum defaults fail.** Numeric defaults for enum fields are rejected. An unassigned enum uses its zero value (e.g. `NetworkEventTarget.All`). For a nonzero target use an exported Inspector-set enum field or an existing enum object.
- **Julia checksum or performance differs.** Use signed, truncating division and arithmetic right shift for the Q12 kernel, and wrapping 32-bit multiplication for the FNV hash. Disable unused GC, schedulers, exceptions and formatting runtimes. Keep hot integers in WASM locals, and use Udon `ToString` for logs.
