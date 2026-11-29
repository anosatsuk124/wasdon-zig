"""Build a Cargo project for Wasdon's freestanding target."""
import shutil

from wasdon_pack import Build, run, project_inputs
from .toolchain import doctor, TARGET

def build(project, out, pack, profile="release"):
    status = doctor(pack)
    if not status["ready"]: raise RuntimeError(status["missing"])
    # A persistent target dir keeps incremental builds fast (the bindings crate
    # has 33k items); `.wasdon/` is never treated as a project input.
    target_dir = project / ".wasdon" / "cargo-target"
    args = [status["cargo"], "build", "--manifest-path", str(project / "Cargo.toml"), "--target", TARGET, "--target-dir", str(target_dir)]
    if profile == "release": args.append("--release")
    run(args, cwd=project, env={"CARGO_TARGET_DIR": str(target_dir)})
    built = sorted((target_dir / TARGET / profile).glob("*.wasm"), key=lambda p: p.stat().st_mtime)
    if not built:
        raise RuntimeError("cargo produced no .wasm: the package needs [lib] crate-type = [\"cdylib\"]")
    wasm = out / "program.wasm"
    shutil.copyfile(built[-1], wasm)
    deps = set(project_inputs(project))
    for depfile in (target_dir / TARGET / profile).glob("*.d"):
        for token in depfile.read_text(errors="replace").replace("\\\n", " ").split():
            token = token.rstrip(":\\")
            path = project / token
            if path.is_file(): deps.add(path.resolve())
    return Build(wasm, dependencies=deps)
