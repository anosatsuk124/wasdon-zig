"""Toolchain detection and installation for the Faust Wasdon language pack.

Compiles Faust `.dsp` sources to freestanding C (`faust -lang c`), then compiles
the generated C together with the C harness and bindings to `wasm32-freestanding`
using `zig cc` (which bundles `wasm-ld` and avoids Apple clang's lack of a wasm
linker).
"""
import re
import shutil
from wasdon_pack import which, run, data_dir, install_archive, host

FAUST_VERSION = "2.81.2"
ZIG_VERSION = "0.16.0"

ZIG_RELEASES = {
    ("macos", "aarch64"): (
        f"https://ziglang.org/download/{ZIG_VERSION}/zig-aarch64-macos-{ZIG_VERSION}.tar.xz",
        "b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489",
    ),
    ("macos", "x86_64"): (
        f"https://ziglang.org/download/{ZIG_VERSION}/zig-x86_64-macos-{ZIG_VERSION}.tar.xz",
        "0387557ed1877bc6a2e1802c8391953baddba76081876301c522f52977b52ba7",
    ),
    ("linux", "x86_64"): (
        f"https://ziglang.org/download/{ZIG_VERSION}/zig-x86_64-linux-{ZIG_VERSION}.tar.xz",
        "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00",
    ),
    ("linux", "aarch64"): (
        f"https://ziglang.org/download/{ZIG_VERSION}/zig-aarch64-linux-{ZIG_VERSION}.tar.xz",
        "ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17",
    ),
}


def find_faust():
    managed = data_dir() / f"faust-{FAUST_VERSION}" / "bin"
    return (
        which("faust", managed, version=FAUST_VERSION)
        or which("faust", managed)
    )


def find_zig():
    managed = data_dir() / f"zig-{ZIG_VERSION}"
    return (
        which("zig", managed, version=ZIG_VERSION)
        or which("zig", managed)
    )


def _faust_version(path):
    out = run([path, "--version"])
    m = re.search(r"FAUST Version\s+(\S+)", out)
    return m.group(1) if m else out.splitlines()[0].strip()


def _zig_version(path):
    return run([path, "version"]).strip()


def doctor(pack):
    faust = find_faust()
    zig = find_zig()
    missing = []
    if not faust:
        missing.append(f"faust {FAUST_VERSION}")
    if not zig:
        missing.append(f"zig {ZIG_VERSION} (for zig cc wasm32-freestanding)")
    if missing:
        return {"ready": False, "missing": ", ".join(missing)}
    try:
        faust_ver = _faust_version(faust)
    except Exception as exc:
        return {"ready": False, "missing": f"faust at {faust} failed: {exc}"}
    try:
        zig_ver = _zig_version(zig)
    except Exception as exc:
        return {"ready": False, "missing": f"zig at {zig} failed: {exc}"}
    return {
        "ready": True,
        "compiler": faust,
        "version": faust_ver,
        "cc": zig,
        "ccVersion": zig_ver,
    }


def setup(pack):
    if not find_zig():
        key = host()
        if key not in ZIG_RELEASES:
            raise RuntimeError(
                f"No pinned Zig {ZIG_VERSION} archive configured for {key}; "
                f"install zig {ZIG_VERSION} manually."
            )
        url, sha = ZIG_RELEASES[key]
        install_archive(url, sha, f"zig-{ZIG_VERSION}")

    if not find_faust():
        mise = shutil.which("mise")
        if mise:
            run([mise, "install", f"github:grame-cncm/faust@{FAUST_VERSION}"])
        if not find_faust():
            raise RuntimeError(
                f"faust {FAUST_VERSION} not found. Install via mise "
                f"(`mise install github:grame-cncm/faust@{FAUST_VERSION}`), "
                f"Homebrew (`brew install faust`), or from "
                f"https://github.com/grame-cncm/faust/releases/tag/{FAUST_VERSION}."
            )
