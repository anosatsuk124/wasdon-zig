"""Compile main.zig as a freestanding MVP module. Zig links only reached imports."""
from wasdon_pack import Build, run
from .toolchain import doctor


def build(project, out, pack):
    status = doctor(pack)
    if not status["ready"]:
        raise RuntimeError("Run wasdon language setup zig to install Zig 0.16.0")
    run([status["compiler"], "build-exe", "-target", "wasm32-freestanding",
         "-mcpu=mvp", "-OReleaseSmall", "-fno-entry", "-rdynamic",
         f"-femit-bin={out / 'program.wasm'}", "--dep", "wasdon",
         "-Mroot=main.zig", "-Mwasdon=bindings/root.zig"], cwd=project)
    return Build("program.wasm", dependencies=[*pack.glob("lang/*.py"), *pack.glob("library/*.zig")])
