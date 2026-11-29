"""Compile a Faust + C Wasdon project to WebAssembly.

Pipeline:
1. Compile every `.dsp` file in the project to C with `faust -lang c -cn <stem>`
   into `<out>/faust_gen/<stem>_dsp.h`.
2. Compile all `.c` files in the project together with `<project>/bindings` and
   `<out>/faust_gen` using `zig cc -target wasm32-freestanding`.
"""
from pathlib import Path
from wasdon_pack import Build, run, sanitize
from .toolchain import find_faust, find_zig


def _is_ignored(rel_parts):
    ignored = {
        "bindings", ".git", ".wasdon", ".zig-cache", "zig-out",
        "target", "__pycache__", ".build", "node_modules", "build",
    }
    return any(p in ignored for p in rel_parts)


def build(project, out, pack, profile="release"):
    """profile: "release" (fewest Udon instructions) or "debug" (faster builds, debug checks)."""
    faust = find_faust()
    if not faust:
        raise RuntimeError("faust compiler not found; run `wasdon language setup`")
    zig = find_zig()
    if not zig:
        raise RuntimeError("zig compiler not found; run `wasdon language setup`")

    project = Path(project).resolve()
    out = Path(out).resolve()
    gen_dir = out / "faust_gen"
    gen_dir.mkdir(parents=True, exist_ok=True)

    dsp_files = sorted(
        p for p in project.rglob("*.dsp")
        if p.is_file() and not _is_ignored(p.relative_to(project).parts[:-1])
    )
    c_files = sorted(
        p for p in project.rglob("*.c")
        if p.is_file() and not _is_ignored(p.relative_to(project).parts[:-1])
    )
    if not c_files:
        raise RuntimeError(f"No .c harness files found in {project}")

    for dsp in dsp_files:
        cn = f"{sanitize(dsp.stem)}_dsp"
        header = gen_dir / f"{cn}.h"
        run([faust, "-lang", "c", "-cn", cn, "-o", str(header), str(dsp)], cwd=project)

    bindings_dir = project / "bindings"
    shim_dir = bindings_dir / "faust_shim"
    wasm_out = out / "program.wasm"

    cmd = [
        zig, "cc",
        "-target", "wasm32-freestanding",
        "-mcpu=mvp+bulk_memory+sign_ext+nontrapping_fptoint",
        "-Og" if profile == "debug" else "-O2", *(["-fno-sanitize=undefined"] if profile == "debug" else []),
        "-nostdlib",
        "-ffunction-sections",
        "-fdata-sections",
        "-I", str(project),
        "-I", str(bindings_dir),
        "-I", str(gen_dir),
    ]
    if shim_dir.is_dir():
        cmd.extend(["-I", str(shim_dir)])
    cmd.extend([
        "-Wl,--no-entry",
        "-Wl,--export-dynamic",
        "-Wl,--gc-sections",
        "-o", str(wasm_out),
    ])
    cmd.extend(str(c) for c in c_files)

    run(cmd, cwd=project)
    return Build("program.wasm")
