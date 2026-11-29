# {{id}} language pack for Wasdon

> Replace this file with the pack's user documentation (Step 7 of the
> `wasdon-add-new-wasm-language` skill). Until then it is the checklist.

## Checklist

- [ ] `wasdon-language.json`: `displayName`, `version`
- [ ] `lang/toolchain.py`: `doctor()` and `setup()` — `wasdon language doctor .` is ready
- [ ] `lang/build.py`: `build()` — `wasdon language conformance . --case template` passes with a hello-world `template/`
- [ ] `lang/bindings.py`: Layer 1 raw, Layer 2 typed, `describe()`, `probe()` —
      `wasdon language conformance . --case bindings --case coverage --coverage 2048`
- [ ] `library/`: Layer 3 Udon library (strings, log, fields, metadata, events, networking, memory, cells, types)
- [ ] `template/`: the synced-switch starter — `--case template --case switch`
- [ ] `conformance/abi/` — `--case abi`
- [ ] `conformance/julia/` — `--case julia`
- [ ] `wasdon language conformance . --coverage all` passes
- [ ] this README documents installation, project layout and the library API

## Layout

| path | edit? | purpose |
|---|---|---|
| `pack.py`, `wasdon_pack/` | no | interface version 1 protocol, catalog model, helpers |
| `lang/` | yes | toolchain, bindings generator, build |
| `library/` | yes | hand-written Layer 3, copied into every project's `bindings/` |
| `template/` | yes | starter project for `wasdon init --lang {{id}}` |
| `conformance/` | yes | programs `wasdon language conformance` builds and checks |
