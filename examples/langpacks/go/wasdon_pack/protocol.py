"""Wasdon language-pack interface version 1. Do not edit; edit lang/.

The CLI runs `pack.py` once per action with one JSON request on stdin and
expects one JSON object on stdout. Diagnostics go to stderr. This module
turns that into calls of the functions in `lang/`:

    lang.toolchain.doctor(pack)            -> dict with "ready": bool
    lang.toolchain.setup(pack)             -> None (installs what doctor misses)
    lang.bindings.generate(catalog, out)   -> None (writes the bindings package)
    lang.bindings.describe(node, catalog)  -> str  (one declaration or call)
    lang.bindings.probe(catalog, project)  -> None (writes a source calling every node)
    lang.build.build(project, out, pack[, profile]) -> Build(...)
"""
import inspect
import json
from pathlib import Path
import shutil
import sys
import traceback

from .model import Catalog
from .util import project_inputs

VERSION = 1


class Build:
    """What `lang.build.build` returns.

    wasm:         path of the module, inside `out` (absolute or relative to it)
    metadata:     optional path of a __udon_meta JSON file inside `out`. When
                  None and the project has wasdon.meta.json, that file is used.
                  When the module embeds __udon_meta itself, leave both out.
    dependencies: extra input files outside the project (compiler headers,
                  shared libraries). Every file of the project is added for you.
    """

    def __init__(self, wasm, metadata=None, dependencies=()):
        self.wasm, self.metadata, self.dependencies = Path(wasm), metadata, list(dependencies)


def handle(request, lang):
    action, pack = request["action"], Path(request["packRoot"])
    if action == "doctor":
        report = dict(lang.toolchain.doctor(pack))
        report["ready"] = bool(report.get("ready"))
        return report
    if action == "setup":
        lang.toolchain.setup(pack)
        return dict(lang.toolchain.doctor(pack))
    if action == "bindings":
        catalog = Catalog(request)
        mode = request["mode"]
        if mode == "describe":
            return {"calls": {n.name: lang.bindings.describe(n, catalog) for n in catalog.externs}}
        if mode == "generate":
            out = Path(request["outputDir"])
            out.mkdir(parents=True, exist_ok=True)
            lang.bindings.generate(catalog, out)
            library = pack / "library"
            if library.is_dir():
                shutil.copytree(library, out, dirs_exist_ok=True,
                                ignore=shutil.ignore_patterns("__pycache__", ".gitkeep"))
            return {"count": len(catalog.externs), "sdkVersion": catalog.sdk_version}
        if mode == "probe":
            project = Path(request["projectDir"])
            lang.bindings.probe(catalog, project)
            return {"count": len(catalog.externs)}
        raise ValueError(f"unknown bindings mode {mode!r}")
    if action == "build":
        project, out = Path(request["projectDir"]), Path(request["outputDir"])
        # `profile` ("release" or "debug") reaches packs whose build() takes it.
        options = {}
        if "profile" in inspect.signature(lang.build.build).parameters:
            options["profile"] = request.get("profile", "release")
        result = lang.build.build(project, out, pack, **options)
        if not isinstance(result, Build):
            raise TypeError("lang.build.build must return wasdon_pack.Build")
        wasm = result.wasm if result.wasm.is_absolute() else out / result.wasm
        if not wasm.is_file():
            raise FileNotFoundError(f"the build did not produce {wasm}")
        reply = {"wasm": str(wasm.relative_to(out))}
        metadata = result.metadata
        if metadata is None and (project / "wasdon.meta.json").is_file():
            shutil.copyfile(project / "wasdon.meta.json", out / "metadata.json")
            metadata = "metadata.json"
        if metadata is not None:
            path = Path(metadata) if Path(metadata).is_absolute() else out / metadata
            reply["metadata"] = str(path.relative_to(out))
        deps = {str(p) for p in project_inputs(project, out)}
        deps.update(str(Path(d).resolve()) for d in result.dependencies)
        reply["dependencies"] = sorted(deps)
        return reply
    raise ValueError(f"unknown action {action!r}")


def main(lang):
    try:
        request = json.load(sys.stdin)
        reply = handle(request, lang)
    except Exception as exc:  # the CLI shows the message; the traceback goes to stderr
        traceback.print_exc(file=sys.stderr)
        reply = {"error": f"{type(exc).__name__}: {exc}"}
    sys.stdout.write(json.dumps(dict(interfaceVersion=VERSION, **reply)) + "\n")
