"""Compile main.zig as a freestanding MVP module. Zig links only reached imports."""
from wasdon_pack import Build, run
from .toolchain import doctor


def build(project, out, pack, profile="release"):
    """profile: "release" (fewest Udon instructions) or "debug" (faster builds, debug checks)."""
    status = doctor(pack)
    if not status["ready"]:
        raise RuntimeError("Run wasdon language setup zig to install Zig 0.16.0")
    run([status["compiler"], "build-exe", "-target", "wasm32-freestanding",
         "-mcpu=mvp", "-OReleaseSafe" if profile == "debug" else "-OReleaseSmall", "-fno-entry", "-rdynamic",
         f"-femit-bin={out / 'program.wasm'}", "--dep", "wasdon",
         "-Mroot=main.zig", "-Mwasdon=bindings/root.zig"], cwd=project)
    return Build("program.wasm", dependencies=[*pack.glob("lang/*.py"), *pack.glob("library/*.zig")])
