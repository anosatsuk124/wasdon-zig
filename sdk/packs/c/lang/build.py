"""Compile a C project to WebAssembly with `zig cc` (clang + wasm-ld).

Every `*.c` file in the project root (and below, except bindings/) is compiled
together; headers are found through the project root, so sources write
`#include "bindings/udon.h"`.
"""
from pathlib import Path

from wasdon_pack import Build, run, depfile_inputs

from . import toolchain

# MVP + the three extensions the translator accepts; no SIMD/multivalue/reference types.
CPU = "-mcpu=mvp+bulk_memory+sign_ext+nontrapping_fptoint"


def sources(project):
    found = []
    for path in sorted(project.rglob("*.c")):
        rel = path.relative_to(project)
        if rel.parts[0] in ("bindings", "build", ".wasdon"):
            continue
        found.append(path)
    return found


def build(project, out, pack, profile="release"):
    """profile: "release" (fewest Udon instructions) or "debug" (faster builds, debug checks)."""
    zig = toolchain.find_zig()
    if not zig:
        raise RuntimeError("Zig is not installed: run `wasdon language setup <pack>`")
    srcs = sources(project)
    if not srcs:
        raise RuntimeError("no .c source in the project")
    wasm = out / "program.wasm"
    dep = out / "program.d"
    args = [zig, "cc", "-target", "wasm32-freestanding", CPU, "-O1" if profile == "debug" else "-Oz", *(["-fno-sanitize=undefined"] if profile == "debug" else []), "-std=gnu11",
            "-nostdlib", "-ffreestanding", "-fno-builtin", "-fno-stack-protector",
            "-Wall", "-Wno-unused-function", "-I", str(project),
            "-MMD", "-MF", str(dep),
            "-Wl,--no-entry", "-Wl,--gc-sections", "-Wl,-z,stack-size=32768",
            "-o", str(wasm)] + [str(s) for s in srcs]
    run(args, cwd=str(project))
    deps = depfile_inputs(dep, project) if dep.is_file() else set()
    return Build("program.wasm", dependencies=sorted(deps))
