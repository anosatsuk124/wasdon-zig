"""Pinned freestanding clang driver and wasm linker from Zig."""
import os
from pathlib import Path

from wasdon_pack import which, run, host, install_archive

VERSION = "0.16.0"
FOLDER = "zig-" + VERSION
SHA256 = {
    "x86_64-macos": "0387557ed1877bc6a2e1802c8391953baddba76081876301c522f52977b52ba7",
    "aarch64-macos": "b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489",
    "x86_64-linux": "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00",
    "aarch64-linux": "ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17",
    "x86_64-windows": "68659eb5f1e4eb1437a722f1dd889c5a322c9954607f5edcf337bc3684a75a7e",
    "aarch64-windows": "aee38316ee4111717900f45dd3130145c39289e105541d737eb8c5ed653c78ef",
}


def doctor(pack):
    # data_dir() creates directories. Compute its lookup path without writes.
    base = os.getenv("LOCALAPPDATA" if os.name == "nt" else "XDG_DATA_HOME")
    root = Path(base) if base else Path.home() / ".local" / "share"
    compiler = which("zig", root / "wasdon/toolchains" / FOLDER, version=VERSION)
    if compiler and run([compiler, "version"]).strip() == VERSION:
        return {"ready": True, "compiler": compiler, "version": VERSION}
    return {"ready": False, "missing": "Zig " + VERSION}


def setup(pack):
    if doctor(pack)["ready"]:
        return
    system, arch = host()
    target = f"{arch}-{system}"
    suffix = "zip" if system == "windows" else "tar.xz"
    url = f"https://ziglang.org/download/{VERSION}/zig-{target}-{VERSION}.{suffix}"
    install_archive(url, SHA256[target], FOLDER)
