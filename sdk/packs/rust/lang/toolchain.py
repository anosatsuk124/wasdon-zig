"""Locate Rust 1.94.0 or install it into Wasdon's per-user toolchain cache."""
import os
from pathlib import Path
import tempfile
from wasdon_pack import data_dir, download, host, which, run

VERSION = "1.94.0"
TARGET = "wasm32v1-none"


RUSTUP = "1.29.0"
INSTALLERS = {
    ("macos", "aarch64"): ("aarch64-apple-darwin", "aeb4105778ca1bd3c6b0e75768f581c656633cd51368fa61289b6a71696ac7e1"),
    ("macos", "x86_64"): ("x86_64-apple-darwin", "33cf85df9142bc6d29cbc62fa5ca1d4c29622cddb55213a4c1a43c457fb9b2d7"),
    ("linux", "aarch64"): ("aarch64-unknown-linux-gnu", "9732d6c5e2a098d3521fca8145d826ae0aaa067ef2385ead08e6feac88fa5792"),
    ("linux", "x86_64"): ("x86_64-unknown-linux-gnu", "4acc9acc76d5079515b46346a485974457b5a79893cfb01112423c89aeb5aa10"),
    ("windows", "x86_64"): ("x86_64-pc-windows-msvc", "86478e53f769379d7f0ebfa7c9aa97cb76ca92233f79aa2cc0dbee2efaac73c7"),
    ("windows", "aarch64"): ("aarch64-pc-windows-msvc", "3af309e6c3062aa11df0e932954f69d13b734d8a431e593812f3ecd9ff9e6ef6"),
}


def private_home():
    base = os.environ.get("LOCALAPPDATA" if os.name == "nt" else "XDG_DATA_HOME")
    return (Path(base) if base else Path.home() / ".local/share") / "wasdon/toolchains/rustup"


def doctor(pack):
    manager = which("rustup", private_home().parent / "rust-bin", version=VERSION)
    if manager:
        for home in (private_home(), None):
            if home and not home.is_dir():
                continue
            env = {"RUSTUP_HOME": str(home)} if home else {}
            try:
                compiler = run([manager, "which", "--toolchain", VERSION, "rustc"], env=env).strip()
                cargo = run([manager, "which", "--toolchain", VERSION, "cargo"], env=env).strip()
                if not Path(cargo).is_file(): continue
                version = run([compiler, "--version"]).split()[1]
                lib = Path(run([compiler, "--target", TARGET, "--print", "target-libdir"]).strip())
                if version == VERSION and any(lib.glob("libcore-*.rlib")):
                    return dict(ready=True, compiler=compiler, cargo=cargo, version=version, target=TARGET)
            except RuntimeError:
                continue
    return dict(ready=False, missing=f"rustup with Rust {VERSION} and {TARGET}")


def setup(pack):
    if doctor(pack)["ready"]:
        return
    manager = which("rustup", private_home().parent / "rust-bin", version=VERSION)
    if not manager:
        triple, digest = INSTALLERS[host()]
        suffix = ".exe" if os.name == "nt" else ""
        url = f"https://static.rust-lang.org/rustup/archive/{RUSTUP}/{triple}/rustup-init{suffix}"
        folder = data_dir() / "rust-bin"
        folder.mkdir(exist_ok=True)
        manager = folder / ("rustup" + suffix)
        with tempfile.TemporaryDirectory(dir=folder) as temp:
            binary = download(url, Path(temp) / manager.name, digest)
            binary.chmod(0o755)
            binary.replace(manager)
    # Rustup checks each component against the release manifest's SHA-256.
    run([manager, "toolchain", "install", VERSION, "--profile", "minimal", "--target", TARGET, "--no-self-update"],
        env={"RUSTUP_HOME": str(data_dir() / "rustup"), "CARGO_HOME": str(data_dir() / "rust-cargo")})
