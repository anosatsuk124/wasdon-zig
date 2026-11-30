"""Resolve pinned toolchains and install verified archives in the user's tool cache."""
import hashlib
import os
from pathlib import Path
import platform
import subprocess
import tarfile
import tempfile
import urllib.request
import zipfile

import steps
from registry import locked, member


def step_context(pack, project=None, out=None, profile="release"):
    system = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}.get(platform.system(), platform.system().lower())
    arch = platform.machine().lower()
    data = os.environ.get("LOCALAPPDATA" if os.name == "nt" else "XDG_DATA_HOME")
    base = Path(data) if data else Path.home() / ".local/share"
    return dict(project=str(project or pack.root), pack=str(pack.root), out=str(out or pack.root),
                data=str(base / "wasdon/toolchains"), profile=profile, release=profile == "release", debug=profile == "debug",
                exe=".exe" if os.name == "nt" else "", host=dict(os=system, arch={"amd64": "x86_64", "arm64": "aarch64"}.get(arch, arch)),
                tools={}, tool_dirs={})


def candidates(tool, ctx, install, download):
    if download:
        yield member(install, download.get("path", tool["name"] + ctx["exe"])), {}
    if "find" in tool:
        for step in tool["find"]:
            try:
                for output, cwd, env in steps.run([step], ctx, Path(ctx["pack"])):
                    if output.strip():
                        yield cwd / output.strip(), env
            except (OSError, ValueError):
                continue
        return
    command = tool["command"] + ctx["exe"]
    yield member(install, command), {}
    for manager, fallback in (("MISE_DATA_DIR", ".local/share/mise"), ("ASDF_DATA_DIR", ".asdf")):
        installs = Path(os.environ.get(manager, Path.home() / fallback)) / "installs"
        for folder in sorted(installs.glob("*" + tool["command"] + "*"), reverse=True):
            version = folder / tool["version"]
            yield version / command, {}
            yield version / "bin" / command, {}
    for folder in os.get_exec_path():
        path = Path(folder) / command
        if "shims" not in path.parts:
            yield path, {}


def find(tool, ctx, install, dl):
    for path, env in candidates(tool, ctx, install, dl):
        if not path.is_file() or ("command" in tool and not os.access(path, os.X_OK)):
            continue
        if "version_args" in tool:
            try:
                proc = subprocess.run([path, *tool["version_args"]], capture_output=True, text=True,
                                      env=dict(os.environ, **env))
                if proc.returncode or proc.stdout.strip() != tool["version"]:
                    continue
            except OSError:
                continue
        # Some executables select their mode from argv[0] (clang++, rustup proxies).
        return str(path.absolute()), env


def download(tool, release, install, exe):
    with tempfile.TemporaryDirectory(dir=install.parent) as tmp:
        archive = Path(tmp) / "download"
        digest = hashlib.sha256()
        with urllib.request.urlopen(release["url"], timeout=120) as stream, archive.open("wb") as out:
            while block := stream.read(1 << 20):
                digest.update(block)
                out.write(block)
        if digest.hexdigest() != release["sha256"].lower():
            raise ValueError(f"SHA-256 mismatch for {release['url']}")
        tree = Path(tmp) / "install"
        tree.mkdir()
        if "path" not in release:
            binary = member(tree, tool["name"] + exe)
            archive.rename(binary)
        else:
            if zipfile.is_zipfile(archive):
                with zipfile.ZipFile(archive) as z:
                    for item in z.infolist():
                        member(tree, item.filename)
                    z.extractall(tree)
            else:
                with tarfile.open(archive) as tar:
                    if hasattr(tarfile, "data_filter"):
                        tar.extractall(tree, filter="data")
                    else:  # Python 3.11 before the extraction filters backport
                        for item in tar:
                            member(tree, item.name)
                            if not (item.isfile() or item.isdir()):
                                raise ValueError(f"unsupported archive entry {item.name!r}")
                            tar.extract(item, tree)
            binary = member(tree, release["path"])
        binary.chmod(binary.stat().st_mode | 0o111)
        if install.exists():
            install.rename(Path(tmp) / "previous")
        try:
            tree.rename(install)
        except OSError:
            if (Path(tmp) / "previous").exists():
                (Path(tmp) / "previous").rename(install)
            raise


def resolve(pack, ctx, setup=False):
    missing = []
    for tool in pack.manifest.get("tools", []):
        name = tool["name"]
        install = member(Path(ctx["data"]) / pack.id / name, tool["version"])
        release = tool.get("download", {}).get("{os}-{arch}".format(**ctx["host"]))

        def check():
            found = find(tool, ctx, install, release)
            if not found:
                return f"{name} {tool['version']} ({tool.get('command', 'find')}) was not found"
            path, env = found
            ctx["tools"][name] = path
            ctx["tool_dirs"][name] = str(Path(path).parent)
            try:
                list(steps.run(tool.get("check", []), ctx, pack.root, inherited_env=env))
            except (ValueError, OSError) as exc:
                return str(exc)

        problem = check()
        if problem and setup and ("install" in tool or release):
            with locked(install.parent / "install.lock"):
                problem = check()
                if problem:
                    if "install" in tool:
                        list(steps.run(tool["install"], ctx, pack.root))
                    elif release:
                        try:
                            download(tool, release, install, ctx["exe"])
                        except (tarfile.TarError, zipfile.BadZipFile) as exc:
                            raise ValueError(f"{release['url']}: invalid tool archive: {exc}") from exc
                    problem = check()
        if problem:
            missing.append(problem)
    return dict(ready=not missing, missing="; ".join(missing), tools=ctx["tools"])
