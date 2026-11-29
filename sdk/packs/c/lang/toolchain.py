"""Toolchain: Zig 0.16.0 used as a C compiler (`zig cc`, clang + wasm-ld bundled).

doctor() is side-effect free; setup() downloads the pinned Zig release into
data_dir() and verifies its SHA-256. No sudo, no libc, no wasi-sdk needed.
"""
from pathlib import Path

from wasdon_pack import which, run, data_dir, install_archive, host

ZIG_VERSION = "0.16.0"
BASE = "https://ziglang.org/download/" + ZIG_VERSION + "/zig-"
RELEASES = {  # (os, arch) -> (url, sha256)
    ("macos", "aarch64"): (BASE + "aarch64-macos-0.16.0.tar.xz", "b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489"),
    ("macos", "x86_64"): (BASE + "x86_64-macos-0.16.0.tar.xz", "0387557ed1877bc6a2e1802c8391953baddba76081876301c522f52977b52ba7"),
    ("linux", "x86_64"): (BASE + "x86_64-linux-0.16.0.tar.xz", "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00"),
    ("linux", "aarch64"): (BASE + "aarch64-linux-0.16.0.tar.xz", "ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17"),
    ("windows", "x86_64"): (BASE + "x86_64-windows-0.16.0.zip", "68659eb5f1e4eb1437a722f1dd889c5a322c9954607f5edcf337bc3684a75a7e"),
}
FOLDER = "zig-" + ZIG_VERSION


def find_zig():
    """Zig of exactly ZIG_VERSION: our own install, then version managers, then PATH."""
    candidates = [which("zig", data_dir() / FOLDER), which("zig", version=ZIG_VERSION), which("zig")]
    for path in candidates:
        if path and version_of(path) == ZIG_VERSION:
            return path
    return None


def version_of(zig):
    try:
        return run([zig, "version"]).strip()
    except Exception:
        return None


def doctor(pack):
    zig = find_zig()
    if zig:
        return {"ready": True, "compiler": zig, "version": ZIG_VERSION}
    return {"ready": False, "missing": f"Zig {ZIG_VERSION} (setup downloads it into {data_dir() / FOLDER})"}


def setup(pack):
    if find_zig():
        return
    key = host()
    if key not in RELEASES:
        raise RuntimeError(f"no pinned Zig {ZIG_VERSION} download for {key}; install it manually")
    url, sha = RELEASES[key]
    install_archive(url, sha, FOLDER)
