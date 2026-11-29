"""Compile a project to WebAssembly. TODO(lang): implement build().

`project` is a copy of template/ (or of a conformance project) with the
generated package in `project/bindings/` and a wasdon.json. Write the module
into `out` (a fresh temporary directory) and return Build(...). The CLI then
translates it with `--strict`, checks the assembly and publishes the result.

Requirements for the module (the skill's references/abi.md explains each):
- wasm32, a freestanding target if your language has one (no WASI needed;
  WASI preview 1 also works). Prefer MVP features: no SIMD, threads,
  exceptions, tail calls, reference types or multi-value block parameters.
- No entry point; every event is an exported function with no parameters
  and no results (`_start`, `_interact`, `Ping`, ...).
- Keep imports from `wasdon.v1`, `wasdon.field` and `udon.static` only (the
  linker must not turn them into errors: allow undefined imports).
- Keep only what events reach (dead-code elimination, `-Os`/`-Oz`). Every
  executed instruction becomes an Udon EXTERN call, so optimize.
"""
from wasdon_pack import Build, run, depfile_inputs  # noqa: F401


def build(project, out, pack, profile="release"):
    # TODO(lang): compile `project` sources plus project/bindings into out / "program.wasm".
    # `profile` is "release" (optimize for Udon: fewest instructions) or "debug" (fast builds,
    # debug assertions); map it to the compiler's own profiles (cargo --release, -OReleaseSmall, -Oz / -O0 …).
    # Return Build("program.wasm", dependencies=[headers or libraries outside the project]).
    # If you generate __udon_meta yourself (macros), write it to out / "metadata.json" and
    # return Build("program.wasm", metadata="metadata.json"); otherwise project/wasdon.meta.json is used.
    raise NotImplementedError("TODO(lang): implement lang/build.py")
