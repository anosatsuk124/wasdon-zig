"""Toolchain detection and installation for Embedded Swift (wasm32).

Locates or installs a swift.org toolchain (pinned to Swift 6.4.3) with the
Embedded Swift `wasm32-unknown-none-wasm` standard library and `wasm-ld`
under `wasdon_pack.data_dir()` without requiring sudo.
"""
import os
from pathlib import Path
import re
import shutil
import tempfile

from wasdon_pack import EXE, data_dir, download, host, log, run, which

PINNED_VERSION = "6.4.3"
INSTALL_DIR_NAME = f"swift-{PINNED_VERSION}"

# Official swift.org release URLs and SHA-256 digests.
MACOS_PKG_URL = (
    f"https://download.swift.org/swift-{PINNED_VERSION}-release/xcode/"
    f"swift-{PINNED_VERSION}-RELEASE/swift-{PINNED_VERSION}-RELEASE-osx.pkg"
)
MACOS_PKG_SHA256 = "ccbfc46b166625613286abfa63b6e974b5b6a7c2205e5bc9e52d09f6e051e859"

LINUX_TARBALL_URLS = {
    "x86_64": (
        f"https://download.swift.org/swift-{PINNED_VERSION}-release/ubuntu2404/"
        f"swift-{PINNED_VERSION}-RELEASE/swift-{PINNED_VERSION}-RELEASE-ubuntu24.04.tar.gz"
    ),
    "aarch64": (
        f"https://download.swift.org/swift-{PINNED_VERSION}-release/ubuntu2404-aarch64/"
        f"swift-{PINNED_VERSION}-RELEASE/swift-{PINNED_VERSION}-RELEASE-ubuntu24.04-aarch64.tar.gz"
    ),
}

_VERSION_RE = re.compile(r"Swift version (\d+\.\d+(?:\.\d+)?)")


def _probe_toolchain_root(root):
    """Return (swiftc, wasm_ld, version) if `root` is a usable Embedded Swift wasm32 toolchain."""
    root = Path(root)
    usr = root / "usr" if (root / "usr").is_dir() else root
    swiftc = usr / "bin" / ("swiftc" + EXE)
    wasm_ld = usr / "bin" / ("wasm-ld" + EXE)
    embedded_wasm = usr / "lib" / "swift" / "embedded" / "wasm32-unknown-none-wasm"
    if not (swiftc.is_file() and os.access(swiftc, os.X_OK)):
        return None
    if not (wasm_ld.is_file() and os.access(wasm_ld, os.X_OK)):
        return None
    if not embedded_wasm.is_dir():
        return None
    try:
        out = run([swiftc, "--version"])
    except RuntimeError:
        return None
    m = _VERSION_RE.search(out)
    version = m.group(1) if m else "unknown"
    return str(swiftc), str(wasm_ld), version


def find_toolchain():
    """Search data_dir(), user/system Swift toolchains, swiftly, and PATH."""
    base = data_dir()
    candidates = [
        base / INSTALL_DIR_NAME / "toolchain",
        base / INSTALL_DIR_NAME,
    ]
    # Also check any other swift-* installs in data_dir() (newest first)
    for d in sorted(base.glob("swift-*"), reverse=True):
        for sub in (d / "toolchain", d):
            if sub not in candidates:
                candidates.append(sub)

    # Check swiftly / Library/Developer/Toolchains
    home = Path.home()
    for tc_dir in (
        home / ".swiftly" / "toolchains",
        home / "Library" / "Developer" / "Toolchains",
        Path("/Library/Developer/Toolchains"),
    ):
        if tc_dir.is_dir():
            for entry in sorted(tc_dir.iterdir(), reverse=True):
                if entry.is_dir():
                    candidates.append(entry)

    # Check PATH (skipping shims)
    path_swiftc = which("swiftc")
    if path_swiftc:
        p = Path(path_swiftc).resolve()
        # .../usr/bin/swiftc -> .../usr/..
        if p.parent.name == "bin" and p.parent.parent.name == "usr":
            candidates.append(p.parent.parent.parent)
        else:
            candidates.append(p.parent.parent)

    for root in candidates:
        found = _probe_toolchain_root(root)
        if found is not None:
            return found
    return None


def doctor(pack):
    found = find_toolchain()
    if found is None:
        return {
            "ready": False,
            "missing": (
                f"Swift {PINNED_VERSION} toolchain with Embedded Swift wasm32 stdlib and wasm-ld "
                f"(will install into {data_dir() / INSTALL_DIR_NAME})"
            ),
        }
    swiftc, wasm_ld, version = found
    return {
        "ready": True,
        "compiler": swiftc,
        "linker": wasm_ld,
        "version": version,
    }


def _install_macos(dest_root):
    """Download and extract the official swift.org macOS .pkg without sudo."""
    dl_dir = data_dir() / "dl"
    dl_dir.mkdir(parents=True, exist_ok=True)
    pkg_path = dl_dir / f"swift-{PINNED_VERSION}-RELEASE-osx.pkg"
    if not pkg_path.is_file():
        log(f"Downloading Swift {PINNED_VERSION} macOS toolchain...")
        download(MACOS_PKG_URL, pkg_path, sha256=MACOS_PKG_SHA256)
    else:
        import hashlib

        actual = hashlib.sha256(pkg_path.read_bytes()).hexdigest()
        if actual != MACOS_PKG_SHA256:
            pkg_path.unlink()
            download(MACOS_PKG_URL, pkg_path, sha256=MACOS_PKG_SHA256)

    dest_toolchain = dest_root / "toolchain"
    with tempfile.TemporaryDirectory(dir=data_dir()) as tmp:
        tmp_path = Path(tmp)
        expanded = tmp_path / "expanded"
        log("Expanding Swift .pkg without sudo...")
        run(["pkgutil", "--expand", str(pkg_path), str(expanded)])
        payloads = list(expanded.glob("*.pkg/Payload"))
        if not payloads:
            raise RuntimeError(f"No Payload found inside {pkg_path}")
        unpacked = tmp_path / "unpacked"
        unpacked.mkdir(parents=True, exist_ok=True)
        for payload in payloads:
            run(["tar", "-xf", str(payload), "-C", str(unpacked)])
        # Payload typically extracts usr/... directly or *.xctoolchain/usr/...
        xctoolchains = list(unpacked.glob("*.xctoolchain"))
        src = xctoolchains[0] if xctoolchains else unpacked
        dest_root.mkdir(parents=True, exist_ok=True)
        if dest_toolchain.exists():
            shutil.rmtree(dest_toolchain)
        shutil.move(str(src), str(dest_toolchain))


def setup(pack):
    if doctor(pack)["ready"]:
        return
    system, arch = host()
    dest_root = data_dir() / INSTALL_DIR_NAME
    if system == "macos":
        _install_macos(dest_root)
    elif system == "linux":
        url = LINUX_TARBALL_URLS.get(arch)
        if not url:
            raise RuntimeError(f"Unsupported Linux architecture: {arch}")
        log(f"Downloading Swift {PINNED_VERSION} Linux toolchain ({arch})...")
        with tempfile.TemporaryDirectory(dir=data_dir()) as tmp:
            archive = download(url, Path(tmp) / f"swift-{PINNED_VERSION}.tar.gz")
            unpacked = Path(tmp) / "unpacked"
            unpacked.mkdir()
            run(["tar", "-xzf", str(archive), "-C", str(unpacked)])
            entries = [e for e in unpacked.iterdir() if e.is_dir()]
            src = entries[0] if len(entries) == 1 else unpacked
            dest_root.mkdir(parents=True, exist_ok=True)
            dest_toolchain = dest_root / "toolchain"
            if dest_toolchain.exists():
                shutil.rmtree(dest_toolchain)
            shutil.move(str(src), str(dest_toolchain))
    else:
        raise RuntimeError(f"Unsupported host platform for automatic Swift setup: {system}/{arch}")

    if not doctor(pack)["ready"]:
        raise RuntimeError(f"Swift {PINNED_VERSION} installation in {dest_root} is incomplete")
