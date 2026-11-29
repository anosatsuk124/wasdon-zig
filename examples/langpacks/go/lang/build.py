"""Compile a Go project to WebAssembly using TinyGo."""
import json
from pathlib import Path
import shutil

from wasdon_pack import Build, run, write
from lang.codegen import scan_project
from lang.toolchain import find_go, find_tinygo, find_wasm_opt, tool_env


def _stage_with_codegen(project, out, gen_go):
    """Copy project root files into out/_src, symlink bindings/, and add generated file."""
    stage = Path(out) / "_src"
    stage.mkdir(parents=True, exist_ok=True)
    for item in Path(project).iterdir():
        dst = stage / item.name
        if item.name == "bindings" and item.is_dir():
            if not dst.exists():
                dst.symlink_to(item.resolve())
        elif item.is_file():
            shutil.copy2(item, dst)
        elif item.is_dir() and item.name not in {".git", ".wasdon", "build"}:
            shutil.copytree(item, dst, dirs_exist_ok=True)
    write(stage / "udon_fields_gen.go", gen_go)
    return stage


def build(project, out, pack):
    project = Path(project)
    out = Path(out)

    go_bin, _ = find_go()
    tinygo_bin, _ = find_tinygo(go_bin)
    wasm_opt = find_wasm_opt()
    if not go_bin or not tinygo_bin or not wasm_opt:
        raise RuntimeError("TinyGo/Go/wasm-opt toolchain not ready; run `wasdon language setup go`")

    gen_go, gen_meta = scan_project(project)
    build_dir = _stage_with_codegen(project, out, gen_go) if gen_go else project

    metadata_rel = None
    if gen_meta is not None and not (project / "wasdon.meta.json").is_file():
        meta_path = out / "metadata.json"
        write(meta_path, json.dumps(gen_meta, indent=2) + "\n")
        metadata_rel = "metadata.json"

    out_wasm = out / "program.wasm"
    env = tool_env(go_bin, wasm_opt)

    cmd = [
        tinygo_bin,
        "build",
        "-target=wasm-unknown",
        "-opt=z",
        "-no-debug",
        "-panic=trap",
        "-scheduler=none",
        "-gc=leaking",
        "-o",
        str(out_wasm),
        ".",
    ]
    run(cmd, cwd=build_dir, env=env)
    return Build(out_wasm, metadata=metadata_rel)
