# Troubleshooting

| symptom | cause and fix |
|---|---|
| `scripts/wasdon` exits 3 | no CLI found (or one older than 0.3.0): `scripts/wasdon --install`, or set `WASDON_CLI` |
| `Unknown language 'x'` | not bundled and not added: `wasdon language list`, then `wasdon language add <dir or zip url>` from the project (or pass `--registry`) |
| `<pack> toolchain unavailable` | `wasdon language doctor <id>` shows what is missing; `wasdon language setup <id>` installs it |
| `__udon_meta field 'x': no import named 'x'` | a declared field is never read by the code (or the compiler removed the unused getter): use it or remove it |
| `Events not exported` / `(not exported)` in `run` | the function is not exported, has parameters/results, or the name is not a valid label; custom event names must not start with `_` |
| `unsupported …` from translate / inspect | the module uses SIMD, exceptions, tail calls, multi-value or reference types; change compiler flags (see the pack README) or the library |
| `strict: import … is not an Udon extern` | the import name is not in the node list: find the exact node with `wasdon nodes search` |
| emulator: `halted … extern not implemented` | the emulator lacks that .NET method; the program may still be fine in Unity — test there, or isolate the call behind an event the test does not run |
| Unity: heap size error with the stock assembly asset | use the Wasdon Assembly Program Asset (it sizes the heap) |
| behaviour stops after a while | an event exceeded 10 s; split the work over frames |
| a late joiner shows the wrong state | apply synced state in both `_start` and `_onDeserialization`; only the owner writes synced fields |
| Unity does not rebuild after editing a header | the pack did not report it as a dependency; check `wasdon build --json` → `dependencies` |
