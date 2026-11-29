"""Compile the project entry point and track its included headers."""
from wasdon_pack import Build, depfile_inputs, run
from .toolchain import doctor


def build(project, out, pack, profile="release"):
    """profile: "release" (fewest Udon instructions) or "debug" (faster builds, debug checks)."""
    compiler = doctor(pack)["compiler"]
    deps = out / "main.d"
    run([compiler, "c++", "-target", "wasm32-freestanding", "-mcpu=mvp",
         "-mbulk-memory", "-std=c++20", "-O1" if profile == "debug" else "-Oz", *(["-fno-sanitize=undefined"] if profile == "debug" else []), "-ffreestanding", "-nostdlib",
         "-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics", "-fwrapv",
         "-Wl,--no-entry", "-I", project / "bindings", "-MD", "-MF", deps,
         project / "main.cpp", "-o", out / "program.wasm"], cwd=project)
    return Build("program.wasm", dependencies=depfile_inputs(deps, project))
