"""Compile the project directly with the pinned freestanding Rust compiler."""
from wasdon_pack import Build, depfile_inputs, run
from .toolchain import doctor, TARGET


def build(project, out, pack):
    status = doctor(pack)
    if not status["ready"]:
        raise RuntimeError(status["missing"])
    depfile = out / "inputs.d"
    run([status["compiler"], "main.rs", "--edition=2021", "--crate-name", "world",
         "--crate-type=cdylib", "--target", TARGET, "-Cpanic=abort", "-Copt-level=s",
         "-Clto=yes", "-Ctarget-feature=+bulk-memory", "-Cstrip=debuginfo",
         f"--emit=link={out / 'program.wasm'},dep-info={depfile}"], cwd=project)
    return Build("program.wasm", dependencies=depfile_inputs(depfile, project))
