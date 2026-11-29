"""TinyGo + Go + Binaryen (wasm-opt) toolchain detection and installation."""
import os
from pathlib import Path
import re

from wasdon_pack import which, run, data_dir, install_archive, host, log

TINYGO_VERSION = "0.44.0"
TINYGO_DIR_NAME = f"tinygo-{TINYGO_VERSION}"
TINYGO_BASE = f"https://github.com/tinygo-org/tinygo/releases/download/v{TINYGO_VERSION}"
TINYGO_ASSETS = {
    ("macos", "aarch64"): (
        f"{TINYGO_BASE}/tinygo{TINYGO_VERSION}.darwin-arm64.tar.gz",
        "696a37db149c2c37ed0da96cc1f2cca2630fca0c4dd19823a2a481c9b4a6a748",
    ),
    ("macos", "x86_64"): (
        f"{TINYGO_BASE}/tinygo{TINYGO_VERSION}.darwin-amd64.tar.gz",
        "405b8241e20825cd3e7267706eb27c4f40fe372f3548a4d7f80ef2eb640957a7",
    ),
    ("linux", "aarch64"): (
        f"{TINYGO_BASE}/tinygo{TINYGO_VERSION}.linux-arm64.tar.gz",
        "48cece9e1e886a176caad0918182d90f8348ad3084774e6239f42e5e11e40990",
    ),
    ("linux", "x86_64"): (
        f"{TINYGO_BASE}/tinygo{TINYGO_VERSION}.linux-amd64.tar.gz",
        "ed0f45543a49ff2a99120a5a1b8814a0750e1fda1a66f8e2a0a172576134aaf9",
    ),
    ("windows", "x86_64"): (
        f"{TINYGO_BASE}/tinygo{TINYGO_VERSION}.windows-amd64.zip",
        "b2c1672260a7c81e239bb5febb9ee114be752416c0a584b913a361001e7bd03b",
    ),
}

GO_VERSION = "1.27.4"
GO_DIR_NAME = f"go-{GO_VERSION}"
GO_ASSETS = {
    ("macos", "aarch64"): (
        f"https://go.dev/dl/go{GO_VERSION}.darwin-arm64.tar.gz",
        "91a44a2b8a716600ad94a4f143e156116620db8828086a6e3602291be9bd0bb4",
    ),
    ("macos", "x86_64"): (
        f"https://go.dev/dl/go{GO_VERSION}.darwin-amd64.tar.gz",
        "2b799377704ef12db39bd254995d5c348c9cc8d86562ca817724390e56c38f43",
    ),
    ("linux", "aarch64"): (
        f"https://go.dev/dl/go{GO_VERSION}.linux-arm64.tar.gz",
        "3392582988a273a87ab5043ee1b2c9c17a2c3c00580bf9326c47a2e0aaaeac92",
    ),
    ("linux", "x86_64"): (
        f"https://go.dev/dl/go{GO_VERSION}.linux-amd64.tar.gz",
        "7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840",
    ),
    ("windows", "x86_64"): (
        f"https://go.dev/dl/go{GO_VERSION}.windows-amd64.zip",
        "178ab98950ac69ab25069307dc6ade79f3816e414cce95b4da166a115cde1e7e",
    ),
}

BINARYEN_VERSION = "133"
BINARYEN_DIR_NAME = f"binaryen-{BINARYEN_VERSION}"
BINARYEN_BASE = f"https://github.com/WebAssembly/binaryen/releases/download/version_{BINARYEN_VERSION}"
BINARYEN_ASSETS = {
    ("macos", "aarch64"): (
        f"{BINARYEN_BASE}/binaryen-version_{BINARYEN_VERSION}-arm64-macos.tar.gz",
        "ad66da82ac13f163e424b1643f16c6dfcccc98b5966296b43e52d3cab04f84a8",
    ),
    ("macos", "x86_64"): (
        f"{BINARYEN_BASE}/binaryen-version_{BINARYEN_VERSION}-x86_64-macos.tar.gz",
        "13a9b90be775c6389ce3d1f879cb8627bea56708ba8c122983941d53a8199b95",
    ),
    ("linux", "aarch64"): (
        f"{BINARYEN_BASE}/binaryen-version_{BINARYEN_VERSION}-aarch64-linux.tar.gz",
        "89c07ea56faf38d0fbecf36ca8ec0721756716185f265b568e133d427f299bf8",
    ),
    ("linux", "x86_64"): (
        f"{BINARYEN_BASE}/binaryen-version_{BINARYEN_VERSION}-x86_64-linux.tar.gz",
        "2dc9c7813f5375db93d96ead4b78222fcc3e2677bbb832297af4797782a37489",
    ),
    ("windows", "x86_64"): (
        f"{BINARYEN_BASE}/binaryen-version_{BINARYEN_VERSION}-x86_64-windows.tar.gz",
        "17a2cbeac6b5693c5fbafab3838d3c65fd9c1eb38b05f5baec6c657e8c84995b",
    ),
}

# TinyGo 0.44.0 supports Go 1.22 through 1.27.
MIN_GO = (1, 22)
MAX_GO = (1, 27)


def _parse_go_version(output):
    m = re.search(r"go(\d+)\.(\d+)(?:\.(\d+))?", output)
    if not m:
        return None, None
    major, minor = int(m.group(1)), int(m.group(2))
    patch = int(m.group(3)) if m.group(3) else 0
    return (major, minor), f"{major}.{minor}.{patch}"


def _parse_tinygo_version(output):
    m = re.search(r"tinygo version (\d+\.\d+\.\d+)", output)
    return m.group(1) if m else None


def find_go():
    """Return (path, version_str) for a compatible Go toolchain, or (None, None)."""
    extra = [data_dir() / GO_DIR_NAME / "bin"]
    candidate = which("go", *extra)
    if not candidate:
        return None, None
    try:
        out = run([candidate, "version"])
    except RuntimeError:
        return None, None
    mm, ver = _parse_go_version(out)
    if mm and MIN_GO <= mm <= MAX_GO:
        return candidate, ver
    return None, None


def find_tinygo(go_bin=None):
    """Return (path, version_str) for TinyGo, or (None, None)."""
    extra = [data_dir() / TINYGO_DIR_NAME / "bin"]
    candidate = which("tinygo", *extra, version=TINYGO_VERSION)
    if not candidate:
        candidate = which("tinygo", *extra)
    if not candidate:
        return None, None
    env = tool_env(go_bin) if go_bin else None
    try:
        out = run([candidate, "version"], env=env)
    except RuntimeError:
        return None, None
    ver = _parse_tinygo_version(out)
    if not ver:
        return None, None
    parts = tuple(int(x) for x in ver.split("."))
    if parts >= (0, 42, 0):
        return candidate, ver
    return None, None


def find_wasm_opt():
    """Return path to Binaryen's wasm-opt, or None."""
    extra = [data_dir() / BINARYEN_DIR_NAME / "bin"]
    return which("wasm-opt", *extra)


def tool_env(go_bin, wasm_opt=None):
    """Build environment ensuring TinyGo invokes the resolved real `go` and `wasm-opt`."""
    env = dict(os.environ)
    path_prefix = []
    if go_bin:
        go_dir = str(Path(go_bin).resolve().parent)
        goroot = str(Path(go_bin).resolve().parent.parent)
        path_prefix.append(go_dir)
        env["GOROOT"] = goroot
    if wasm_opt:
        env["WASMOPT"] = str(wasm_opt)
        path_prefix.append(str(Path(wasm_opt).resolve().parent))
    if path_prefix:
        env["PATH"] = os.pathsep.join(path_prefix) + os.pathsep + env.get("PATH", "")
    return env


def doctor(pack):
    go_bin, go_ver = find_go()
    tinygo_bin, tinygo_ver = find_tinygo(go_bin)
    wasm_opt = find_wasm_opt()
    missing = []
    if not go_bin:
        missing.append(f"go {GO_VERSION}")
    if not tinygo_bin:
        missing.append(f"tinygo {TINYGO_VERSION}")
    if not wasm_opt:
        missing.append(f"binaryen {BINARYEN_VERSION} (wasm-opt)")
    if missing:
        return {"ready": False, "missing": ", ".join(missing)}
    return {
        "ready": True,
        "compiler": tinygo_bin,
        "version": f"tinygo {tinygo_ver} (go {go_ver})",
        "tinygo": tinygo_bin,
        "tinygoVersion": tinygo_ver,
        "go": go_bin,
        "goVersion": go_ver,
        "wasmOpt": wasm_opt,
    }


def setup(pack):
    platform_key = host()
    go_bin, _ = find_go()
    if not go_bin:
        if platform_key not in GO_ASSETS:
            raise RuntimeError(f"Unsupported host platform for Go: {platform_key}")
        url, sha = GO_ASSETS[platform_key]
        log(f"Installing Go {GO_VERSION} from {url} ...")
        install_archive(url, sha, GO_DIR_NAME)
        go_bin, _ = find_go()

    tinygo_bin, _ = find_tinygo(go_bin)
    if not tinygo_bin:
        if platform_key not in TINYGO_ASSETS:
            raise RuntimeError(f"Unsupported host platform for TinyGo: {platform_key}")
        url, sha = TINYGO_ASSETS[platform_key]
        log(f"Installing TinyGo {TINYGO_VERSION} from {url} ...")
        install_archive(url, sha, TINYGO_DIR_NAME)

    if not find_wasm_opt():
        if platform_key not in BINARYEN_ASSETS:
            raise RuntimeError(f"Unsupported host platform for Binaryen: {platform_key}")
        url, sha = BINARYEN_ASSETS[platform_key]
        log(f"Installing Binaryen {BINARYEN_VERSION} from {url} ...")
        install_archive(url, sha, BINARYEN_DIR_NAME)
