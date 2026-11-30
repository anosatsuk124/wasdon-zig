"""Generate a catalog in the user's project from the official Worlds SDK."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import urllib.error
import urllib.request

from registry import PackError

VERSION = "3.10.6"
URL = f"https://github.com/vrchat/packages/releases/download/{VERSION}/com.vrchat.worlds-{VERSION}.zip"
ZIP_SHA256 = "2792eb597356cdf3fa7263bf3d089a1f516f04544e4244ed180c7879ae90576b"
CATALOG_SHA256 = "155c5d3e98ebf0760c9d923a31c7c118b294da5f32b00733078b26e8ffaddca0"


def project_catalog(start):
    for parent in (start, *start.parents):
        for rel in ("Library/Wasdon/udon_nodes.txt", ".wasdon/udon_nodes.txt"):
            if (parent / rel).is_file():
                return parent / rel
    return None


def setup(sdk, archive, destination):
    dotnet = shutil.which("dotnet")
    if not dotnet or not any(line.startswith("8.") for line in
                             subprocess.check_output([dotnet, "--list-sdks"], text=True).splitlines()):
        raise PackError("Install the .NET 8 SDK from https://dotnet.microsoft.com/download, "
                        "then run wasdon nodes setup again. Unity users can open their Worlds project instead.")
    destination = destination.resolve()
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        if archive is None:
            archive = work / "worlds.zip"
            try:
                with urllib.request.urlopen(URL, timeout=120) as source, archive.open("wb") as out:
                    shutil.copyfileobj(source, out)
            except (urllib.error.URLError, TimeoutError) as exc:
                raise PackError(f"Could not download Worlds SDK {VERSION}: {exc}. Retry or pass "
                                "--sdk-zip PATH to use a local official ZIP.") from exc
        if not archive.is_file():
            raise PackError(f"SDK ZIP not found: {archive}. Check --sdk-zip or omit it to download the official package.")
        with archive.open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != ZIP_SHA256:
                raise PackError(f"Expected the official Worlds SDK {VERSION} ZIP. For another version, "
                                "export its catalog from Unity and set WASDON_NODE_CATALOG.")
        project = work / "exporter"
        shutil.copytree(sdk / "node-catalog", project, ignore=shutil.ignore_patterns("bin", "obj"))
        result = work / "nodes.txt"
        env = dict(os.environ, DOTNET_NOLOGO="1")
        for args in (["restore", "--locked-mode"], ["run", "--no-restore", "--", archive.resolve(), result]):
            proc = subprocess.run([dotnet, *args], cwd=project, env=env, text=True, capture_output=True)
            if proc.returncode:
                hint = " Check access to NuGet or use an existing Unity export." if args[0] == "restore" else ""
                raise PackError(f"Catalog generator failed during dotnet {args[0]}.{hint}\n{proc.stdout}\n{proc.stderr}")
        with result.open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != CATALOG_SHA256:
                raise PackError("The generated catalog differs from the verified Unity export.")
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=destination.parent, delete=False) as out:
            staged = Path(out.name)
            try:
                with result.open("rb") as source:
                    shutil.copyfileobj(source, out)
                out.close()
                os.replace(staged, destination)
            finally:
                staged.unlink(missing_ok=True)
    next_step = "Run wasdon nodes search UnityEngineDebug.__Log__ --limit 1 to verify the catalog."
    if project_catalog(Path.cwd()) != destination or os.environ.get("WASDON_NODE_CATALOG"):
        next_step = f"Set WASDON_NODE_CATALOG to {destination}. " + next_step
    return {"path": str(destination), "sdkVersion": VERSION, "next": next_step}
