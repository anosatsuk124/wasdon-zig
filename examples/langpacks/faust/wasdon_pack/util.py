"""Process, file and download helpers for packs. Do not edit; edit lang/."""
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

EXE = ".exe" if os.name == "nt" else ""
# Caches and build outputs that are never inputs of a project.
IGNORED = {".git", ".wasdon", ".zig-cache", "zig-out", "target", "__pycache__", ".build", "node_modules", "build"}


def log(*parts):
    """Diagnostics for the user; stdout is reserved for the protocol."""
    print(*parts, file=sys.stderr, flush=True)


def run(args, cwd=None, env=None, capture=True):
    """Run a command; raise with its output when it fails. Returns stdout."""
    args = [str(a) for a in args]
    merged = dict(os.environ, **(env or {}))
    proc = subprocess.run(args, cwd=cwd, env=merged, stdout=subprocess.PIPE if capture else sys.stderr,
                          stderr=subprocess.PIPE, encoding="utf-8", errors="replace")
    if proc.returncode:
        raise RuntimeError(f"{' '.join(args)}\nexited {proc.returncode}\n{(proc.stderr or '')[-12000:]}{(proc.stdout or '')[-4000:]}")
    return proc.stdout or ""


def _executable(p):
    return p.is_file() and os.access(p, os.X_OK)


def which(name, *extra_dirs, version=None):
    """First real executable called `name`: in `extra_dirs`, then in version
    manager installs, then PATH. Version-manager *shims* (mise, asdf) are
    skipped: a shim picks its tool from the current directory's config, and
    builds run in temporary directories where no version is configured.
    `version` (e.g. "0.16.0") restricts the version-manager lookup."""
    for d in extra_dirs:
        p = Path(d) / (name + EXE)
        if _executable(p):
            return str(p)
    mise = Path(os.environ.get("MISE_DATA_DIR", Path.home() / ".local/share/mise")) / "installs"
    asdf = Path(os.environ.get("ASDF_DATA_DIR", Path.home() / ".asdf")) / "installs"
    for installs in (mise, asdf):
        for tool_dir in sorted(installs.glob("*" + name + "*"), reverse=True):
            versions = [tool_dir / version] if version else sorted(tool_dir.iterdir(), reverse=True) if tool_dir.is_dir() else []
            for v in versions:
                for p in (v / (name + EXE), v / "bin" / (name + EXE)):
                    if _executable(p):
                        return str(p)
    for d in os.environ.get("PATH", "").split(os.pathsep):
        p = Path(d) / (name + EXE)
        if _executable(p) and "shims" not in p.parts:
            return str(p)
    return None


def data_dir():
    """Shared per-user toolchain cache: ~/.local/share/wasdon/toolchains."""
    base = os.environ.get("LOCALAPPDATA") if os.name == "nt" else os.environ.get("XDG_DATA_HOME")
    root = Path(base) if base else Path.home() / ".local" / "share"
    path = root / "wasdon" / "toolchains"
    path.mkdir(parents=True, exist_ok=True)
    return path


def host():
    """(os, arch) as download pages name them: ("macos"|"linux"|"windows", "aarch64"|"x86_64")."""
    system = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}[platform.system()]
    arch = {"arm64": "aarch64", "aarch64": "aarch64", "amd64": "x86_64", "x86_64": "x86_64"}[platform.machine().lower()]
    return system, arch


def download(url, dest, sha256=None):
    """Download to `dest`; verify the SHA-256 when given (always give one for code)."""
    dest = Path(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(url, timeout=120) as source, open(dest, "wb") as out:
        shutil.copyfileobj(source, out)
    if sha256:
        actual = hashlib.sha256(dest.read_bytes()).hexdigest()
        if actual != sha256.lower():
            dest.unlink()
            raise ValueError(f"SHA-256 mismatch for {url}: expected {sha256}, got {actual}")
    return dest


def extract(archive, dest):
    """Unpack a .zip / .tar.* archive into `dest` (created). Returns dest."""
    archive, dest = Path(archive), Path(dest)
    dest.mkdir(parents=True, exist_ok=True)
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as z:
            z.extractall(dest)
    else:
        with tarfile.open(archive) as t:
            t.extractall(dest, filter="data") if hasattr(tarfile, "data_filter") else t.extractall(dest)
    return dest


def install_archive(url, sha256, name):
    """Download and unpack a toolchain once into data_dir()/name; returns that folder."""
    final = data_dir() / name
    if final.is_dir():
        return final
    with tempfile.TemporaryDirectory(dir=data_dir()) as temp:
        archive = download(url, Path(temp) / url.rsplit("/", 1)[-1].split("?")[0], sha256)
        unpacked = extract(archive, Path(temp) / "unpacked")
        entries = list(unpacked.iterdir())
        root = entries[0] if len(entries) == 1 and entries[0].is_dir() else unpacked
        root.rename(final)
    return final


def project_inputs(root, exclude=()):
    """Every author-owned file under `root`, skipping caches and `exclude` dirs."""
    root = Path(root)
    exclude = {Path(e) for e in ([exclude] if isinstance(exclude, (str, Path)) else exclude)}
    for folder, dirs, names in os.walk(root):
        folder = Path(folder)
        dirs[:] = sorted(d for d in dirs if d not in IGNORED and folder / d not in exclude)
        for name in sorted(names):
            path = folder / name
            if path.suffix not in {".meta", ".pyc"} and path.name not in ("Program.asset", "build.json", "build.lock") \
                    and path.is_file():
                yield path


def depfile_inputs(depfile, base):
    """Files named in a Make-style .d file (clang -MMD, rustc --emit=dep-info)."""
    text = Path(depfile).read_text(encoding="utf-8").replace("\\\n", " ")
    files = set()
    for line in text.splitlines():
        if ":" not in line:
            continue
        for token in line.split(":", 1)[1].replace("\\ ", "\0").split():
            path = Path(base) / token.replace("\0", " ")
            if path.is_file():
                files.add(path.resolve())
    return files


def write(path, text):
    """Write UTF-8 text with LF line endings, creating parent folders."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    return path
