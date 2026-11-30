"""Language-pack client used by the wasdon executable and Unity.

The Zig executable translates, checks and runs Udon Assembly. Everything
that concerns language packs, projects, the node catalog and the agent
skills is here; the executable starts this script with itself as the first
argument (`wasdon <command> …` -> `python host.py <exe> <command> …`).
"""
import argparse
from contextlib import nullcontext
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import zipfile

import catalog as node_catalog
import catalog_setup
import conformance
import declarative
import manifest
import skills
from registry import (MANIFESTS, LOCK, VERSION, ID, Pack, PackError, add, input_files, installed,
                      locked, member, read_json, records, registry_root, save_json)


PROJECT = "wasdon.json"
TEMPLATES = ("native", "text")


def execute(argv, **options):
    status, output = execute_status(argv, **options)
    if status:
        raise PackError(f"{Path(str(argv[0])).name} exited {status}\n{output[-16000:].strip()}")
    return output


def execute_status(argv, **options):
    proc = subprocess.run([str(arg) for arg in argv], capture_output=True, encoding="utf-8",
                          errors="replace", **options)
    return proc.returncode, proc.stdout if not proc.returncode else (proc.stderr + "\n" + proc.stdout)


def invoke(pack, action, **fields):
    if pack.manifest["interfaceVersion"] == 2:
        return declarative.invoke(pack, action, fields, CORE, catalog)
    entry, *args = pack.manifest["commands"][action]
    script = member(pack.root, entry)
    prefix = []
    if script.suffix == ".py":
        prefix = [sys.executable, "-B", "-X", "utf8"]
    request = dict(interfaceVersion=VERSION, action=action, language=pack.id,
                   packRoot=str(pack.root), **fields)
    env = dict(os.environ, WASDON_SDK=str(Path(__file__).resolve().parent), WASDON_CLI=str(CORE or ""))
    raw = execute([*prefix, script, *args], cwd=pack.root, input=json.dumps(request), env=env)
    try:
        reply = json.loads(raw)
    except ValueError as exc:
        raise PackError(f"{pack.id} {action} returned invalid JSON: {exc}\n{raw[-2000:]}") from exc
    if not isinstance(reply, dict) or type(reply.get("interfaceVersion")) is not int or reply["interfaceVersion"] != VERSION:
        raise PackError(f"{pack.id} {action}: incompatible response interfaceVersion")
    if "error" in reply:
        raise PackError(f"{pack.id} {action}: {reply['error']}")
    return reply


def ensure_tools(pack):
    report = invoke(pack, "doctor")
    if report.get("ready") is not True:
        invoke(pack, "setup")
        report = invoke(pack, "doctor")
    if report.get("ready") is not True:
        raise PackError(f"{pack.id} toolchain unavailable: {report}")
    return report


def catalog(core, query="", limit=0):
    return node_catalog.load(core, query, limit)


def bindings(core, pack, dest):
    dest.mkdir(parents=True, exist_ok=True)
    request = catalog(core) if pack.manifest["interfaceVersion"] == 1 else {}
    return invoke(pack, "bindings", mode="generate", outputDir=str(dest), **request)


def init_project(core, pack, dest, registry, regenerate=False):
    if (dest / PROJECT).exists():
        raise PackError(f"A Wasdon project already exists at {dest}")
    ensure_tools(pack)
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
        stage = Path(temp) / "project"
        shutil.copytree(pack.template, stage)
        generated = stage / "bindings"
        if (pack.root / "bindings").is_dir() and not regenerate:
            shutil.copytree(pack.root / "bindings", generated)
        else:
            bindings(core, pack, generated)
        save_json(stage / PROJECT, {"version": VERSION, "language": pack.id})
        if registry not in (dest, *dest.parents):
            entry = records(registry).get(pack.id)
            if entry is not None:
                if "path" in entry:
                    entry = {"path": str(pack.root)}
                save_json(stage / LOCK, {"version": VERSION, "languages": {pack.id: entry}})
        if not dest.exists():
            stage.rename(dest)
        else:
            with locked(dest / ".wasdon" / "init.lock"):
                children = list(stage.iterdir())
                for p in children:
                    if (dest / p.name).exists():
                        raise PackError(f"Template would overwrite {dest / p.name}")
                moved = []
                try:
                    for p in sorted(children, key=lambda p: p.name == PROJECT):
                        p.rename(dest / p.name)
                        moved.append(p)
                except OSError:
                    for p in reversed(moved):
                        (dest / p.name).rename(p)
                    raise
    return {"project": str(dest / PROJECT), "language": pack.id}


def project_dir(path):
    path = path.resolve()
    if path.is_file():
        path = path.parent
    return next((p for p in (path, *path.parents) if (p / PROJECT).is_file()), path)


def get_pack(sdk, registry, ident):
    languages = installed(sdk, registry)
    if ident not in languages:
        raise PackError(f"Unknown language {ident!r}. Run wasdon language list or wasdon language add.")
    return languages[ident][0]


PROFILES = ("release", "debug")


def build(core, pack, project, output, registry, profile="release"):
    output.mkdir(parents=True, exist_ok=True)
    with locked(output / "build.lock"), tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        reply = invoke(pack, "build", projectDir=str(project), outputDir=str(stage), profile=profile)
        wasm = member(stage, reply["wasm"])
        meta = reply.get("metadata")
        source_paths = reply["dependencies"]
        if not isinstance(source_paths, list) or not all(isinstance(p, str) for p in source_paths):
            raise PackError(f"{pack.id} build must return a dependencies array of paths")
        dependencies = {(project / p).resolve() for p in source_paths}
        dependencies.add(project / PROJECT)
        dependencies.update(input_files(pack.root, {project, output}))
        if (registry / LOCK).exists():
            dependencies.add(registry / LOCK)
        for p in dependencies:
            if not p.is_file():
                raise PackError(f"Missing build dependency {p}")
        meta_args = ["--meta", member(stage, meta)] if meta is not None else []
        assembly = stage / "checked.uasm"
        execute([core, "translate", wasm, "--strict", *meta_args, "-o", assembly])
        execute([core, "check", assembly])
        digest = hashlib.sha256()
        for p in (wasm, assembly, *meta_args[1:]):
            digest.update(hashlib.sha256(p.read_bytes()).digest())
        final = output / digest.hexdigest()
        if not final.exists():
            artifact = stage / "verified"
            artifact.mkdir()
            shutil.copyfile(wasm, artifact / "program.wasm")
            shutil.copyfile(assembly, artifact / "program.uasm")
            if meta is not None:
                shutil.copyfile(meta_args[1], artifact / "metadata.json")
            artifact.rename(final)
        result = dict(language=pack.id, profile=profile, wasm=str(final / "program.wasm"),
                      assembly=str(final / "program.uasm"), dependencies=sorted(map(str, dependencies)))
        if meta is not None:
            result["metadata"] = str(final / "metadata.json")
        save_json(output / "build.json", result)
        return result


def validate(core, pack):
    status = invoke(pack, "doctor")
    if status.get("ready") is not True:
        raise PackError(f"{pack.id} toolchain unavailable: {status.get('missing') or status}. "
                        f"Run 'wasdon language setup .' from {pack.root}.")
    cases = ["release-age", "bindings", "template"]
    if pack.manifest["test"].get("switch", True):
        cases.append("switch")
    cases += [c for c in ("abi", "julia") if (pack.root / "conformance" / c).is_dir()]
    report = conformance.run(sys.modules[__name__], core, pack, cases, coverage=0)
    if not report["passed"]:
        failed = next(c for c in report["cases"] if not c["passed"])
        raise PackError(f"{pack.id} validation failed in case {failed['name']}: {failed['error']}")
    return report


def new_pack(sdk, ident, output, template):
    if not ID.fullmatch(ident):
        raise PackError("Use a lowercase language id such as my-lang")
    dest = (output or Path(ident)).resolve()
    if dest.exists():
        raise PackError(f"Destination already exists: {dest}")
    # Incremental installations can still contain the previous Python scaffold.
    shutil.copytree(sdk / "scaffold" / template, dest, ignore=shutil.ignore_patterns(
        "__pycache__", "*.py", "lang", "wasdon_pack", "wasdon-language.json", ".gitkeep"))
    path = dest / manifest.FILENAME
    path.write_text(path.read_text(encoding="utf-8").replace("@PACK_ID@", ident), encoding="utf-8")
    manifest.write_schemas(dest)
    if template == "native":
        for folder in ("library", "tools", "templates/partials"):
            (dest / folder).mkdir(exist_ok=True)
        next_steps = [
            "In wasdon-language.toml, replace TODO(lang)-compiler and pin its version, released date and version check.",
            "wasdon language doctor .",
            "If tools are missing, run 'wasdon language setup .' and repeat the check.",
            "Replace the TODO(lang) build step and write conformance/abi/ against the bare ABI.",
            "wasdon language conformance . --case abi",
        ]
    else:
        next_steps = ["wasdon language setup .", "wasdon language validate ."]
    for readme in dest.rglob("*.md"):
        readme.write_text(readme.read_text(encoding="utf-8").replace("{{id}}", ident), encoding="utf-8")
    return dict(Pack(dest).info(), path=str(dest), template=template,
                nextSteps=[f"Work in {dest}.", *next_steps])


def inspect_context(core, pack, args):
    if pack.manifest["interfaceVersion"] != 2:
        raise PackError("language context requires an interface-2 TOML manifest")
    ctx = declarative.context(pack, core, catalog)
    data = ctx.data
    if args.owner or args.node or args.limit is not None:
        nodes = node_catalog.matching_externs(catalog(core), args.owner, args.node, args.limit)
        data = ctx.inspection_view(nodes, args.owner if not args.node else ())
    with (args.output.open("w", encoding="utf-8") if args.output else nullcontext(sys.stdout)) as stream:
        json.dump(data, stream, indent=2 if args.pretty else None, separators=None if args.pretty else (",", ":"))
        stream.write("\n")
    if args.output:
        return {"path": str(args.output.resolve())}
    sys.exit(0)


def doctor(core, sdk, registry):
    cwd = Path.cwd()
    project = project_dir(cwd)
    try:
        languages = [dict(p.info(), source=s, root=str(p.root)) for p, s in installed(sdk, registry).values()]
        problem = None
    except PackError as exc:
        languages, problem = [], str(exc)
    status, catalog_info = execute_status([core, "node-catalog", "", "1"])
    return {
        "version": execute([core, "version"]).strip(),
        "executable": str(core),
        "sdk": str(sdk),
        "python": sys.executable,
        "platform": f"{platform.system()} {platform.machine()}",
        "sdkVersion": json.loads(catalog_info)["sdkVersion"] if status == 0 else None,
        "catalogHelp": None if status == 0 else catalog_info.strip(),
        "registry": str(registry),
        "project": str(project / PROJECT) if (project / PROJECT).is_file() else None,
        "languages": languages,
        "languageError": problem,
        "skills": skills.status(sdk, skills.project_root(cwd)),
    }


def parser():
    root = argparse.ArgumentParser(prog="wasdon")
    commands = root.add_subparsers(dest="command", required=True)

    def sub(group, name, help_text):
        cmd = group.add_parser(name, help=help_text, description=help_text)
        cmd.add_argument("--json", action="store_true", help="emit one JSON document")
        cmd.add_argument("--registry", type=Path, help="directory containing the project language lock")
        return cmd

    def extern_filters(cmd):
        cmd.add_argument("--owner", action="append", default=[], metavar="TYPE",
                         help="exact Udon owner type (repeat to include multiple owners)")
        cmd.add_argument("--limit", type=int, metavar="N", help="maximum matching externs in catalog order")

    sub(commands, "doctor", "Report this installation, its packs, skills and the current project")
    skill_cmd = commands.add_parser("skills").add_subparsers(dest="action", required=True)
    sub(skill_cmd, "list", "List the agent skills bundled with this CLI")
    install = sub(skill_cmd, "install", "Copy the bundled agent skills into a project or your home directory")
    install.add_argument("--agent", choices=("claude", "agents", "all"), default="all",
                         help="claude: .claude/skills (Claude Code); agents: .agents/skills (Codex, Cursor, …)")
    install.add_argument("--project", type=Path, help="project root (default: the Unity project or git root above)")
    install.add_argument("--global", dest="global_", action="store_true", help="install into ~/.claude and ~/.agents")
    install.add_argument("--force", action="store_true", help="also replace files you edited")

    langs = commands.add_parser("language").add_subparsers(dest="action", required=True)
    sub(langs, "list", "List installed language packs")
    sub(langs, "schema", "Write the manifest and template context schemas").add_argument(
        "--output", type=Path, default=Path("."))
    sub(langs, "add", "Register a development directory or a ZIP URL").add_argument("source")
    new = sub(langs, "new", "Create a language pack from a template")
    new.add_argument("id")
    new.add_argument("--output", type=Path)
    new.add_argument("--template", choices=TEMPLATES, default="native",
                     help="native: the binding-generator framework for a compiled language (default); "
                          "text: a tiny working example language")
    for name in ("validate", "conformance", "setup", "doctor", "bindings", "info", "context"):
        p = sub(langs, name, f"Run {name} for a pack id or directory (defaults to this directory)")
        p.add_argument("pack", nargs="?", default=".")
        if name == "bindings":
            p.add_argument("--output", type=Path, required=True)
        if name == "context":
            p.add_argument("--output", type=Path)
            extern_filters(p)
            p.add_argument("--node", default="", metavar="TEXT", help="substring of an extern node name (case-insensitive)")
            p.add_argument("--pretty", action="store_true", help="indent the context JSON on stdout or in --output")
        if name == "conformance":
            p.add_argument("--case", action="append", choices=conformance.CASES,
                           help="run only these cases (repeatable); default: all")
            p.add_argument("--coverage", default="1024",
                           help="externs to probe in the coverage case: a number, 'all', or 0 to skip")
            p.add_argument("--shard", type=int, default=2048, help="externs per probe build")

    init = sub(commands, "init", "Create a project from an installed language template")
    init.add_argument("directory", nargs="?", type=Path, default=Path("."))
    init.add_argument("--lang", required=True)
    compile_cmd = sub(commands, "build", "Build WASM, translate and check Udon Assembly")
    compile_cmd.add_argument("project", nargs="?", type=Path, default=Path("."))
    compile_cmd.add_argument("--output", type=Path)
    compile_cmd.add_argument("--profile", choices=PROFILES, default="release",
                             help="optimization profile passed to the pack (default: release)")

    nodes = commands.add_parser("nodes").add_subparsers(dest="action", required=True)
    search = sub(nodes, "search", "Find SDK nodes and their language-specific declarations")
    search.add_argument("query")
    search.add_argument("--lang")
    search.add_argument("--limit", type=int, default=30)
    show = sub(nodes, "show", "Show one node by its exact name")
    show.add_argument("name")
    show.add_argument("--lang")
    setup = sub(nodes, "setup", "Generate a local catalog from the official Worlds SDK using the .NET SDK")
    setup.add_argument("--sdk-zip", type=Path, help="use a local official Worlds SDK 3.10.6 ZIP")
    setup.add_argument("--output", type=Path, help="catalog destination (default: .wasdon/udon_nodes.txt)")
    dump = sub(nodes, "catalog", "Write the whole catalog the bindings action receives")
    dump.add_argument("--output", type=Path, help="file to write (default: stdout)")
    dump.add_argument("--raw", action="store_true", help="the plain udon_nodes.txt rows instead of JSON")
    types = sub(nodes, "types", "List Udon types (handles and scalars)")
    types.add_argument("query", nargs="?", default="")
    events = sub(nodes, "events", "List standard events, their labels and argument variables")
    events.add_argument("query", nargs="?", default="")
    names = sub(nodes, "names", "Table of Udon node names and readable member names in one naming style")
    names.add_argument("query", nargs="?", default="")
    extern_filters(names)
    names.add_argument("--style", choices=("snake", "camel", "pascal"), default="snake")
    names.add_argument("--overloads", choices=("unique", "plain"), default="unique",
                       help="unique: one name per node (languages without overloading); plain: overloads share a name")
    names.add_argument("--markdown", action="store_true", help="print a Markdown table instead of JSON")
    return root


def dispatch(core, sdk, args):
    cwd = Path.cwd()
    start = project_dir(args.project) if args.command == "build" else cwd
    catalog_start = args.directory.resolve() if args.command == "init" else start
    # Child pack commands may change directories before calling the core CLI.
    path = os.environ.get("WASDON_NODE_CATALOG")
    if path:
        os.environ["WASDON_NODE_CATALOG"] = str(Path(path).resolve())
    else:
        local = catalog_setup.project_catalog(catalog_start)
        if not local and catalog_start != cwd:
            local = catalog_setup.project_catalog(cwd)
        if local:
            os.environ["WASDON_NODE_CATALOG"] = str(local)
    registry = args.registry.resolve() if getattr(args, "registry", None) else registry_root(start)
    if getattr(args, "limit", None) is not None and args.limit <= 0:
        raise PackError("--limit must be positive")
    if args.command == "doctor":
        return doctor(core, sdk, registry)
    if args.command == "skills":
        if args.action == "list":
            return {"skills": skills.bundled(sdk)}
        return skills.install(sdk, args.project, args.agent, args.global_, args.force)
    if args.command == "language":
        if args.action == "schema":
            return manifest.write_schemas(args.output)
        if args.action == "add":
            return add(sdk, registry, args.source)
        if args.action == "list":
            return {"languages": [dict(p.info(), source=source) for p, source in installed(sdk, registry).values()]}
        if args.action == "new":
            return new_pack(sdk, args.id, args.output, args.template)
        path = Path(args.pack)
        pack = Pack(path) if any((path / name).is_file() for name in MANIFESTS) else get_pack(sdk, registry, args.pack)
        if args.action == "info":
            return pack.info()
        if args.action == "context":
            return inspect_context(core, pack, args)
        if args.action == "validate":
            return validate(core, pack)
        if args.action == "conformance":
            coverage = -1 if args.coverage == "all" else int(args.coverage)
            report = conformance.run(sys.modules[__name__], core, pack, args.case or conformance.CASES, coverage, args.shard)
            if not report["passed"]:
                print(json.dumps(report, indent=None if args.json else 2))
                sys.exit(1)
            return report
        if args.action == "bindings":
            return bindings(core, pack, args.output.resolve())
        return invoke(pack, args.action)
    if args.command == "init":
        return init_project(core, get_pack(sdk, registry, args.lang), args.directory.resolve(), registry)
    if args.command == "build":
        config = read_json(start / PROJECT)
        if config["version"] != VERSION:
            raise PackError(f"Unsupported project version at {start / PROJECT}")
        return build(core, get_pack(sdk, registry, config["language"]), start,
                     (args.output or start / ".wasdon" / "build").resolve(), registry, args.profile)
    # nodes
    if args.action == "setup":
        return catalog_setup.setup(sdk, args.sdk_zip, args.output or cwd / ".wasdon/udon_nodes.txt")
    if args.action == "catalog":
        text = execute([core, "node-list"]) if args.raw else json.dumps(catalog(core), indent=None if args.json else 1)
        data = (text if text.endswith("\n") else text + "\n").encode("utf-8")
        if args.output:
            args.output.write_bytes(data)
            return {"path": str(args.output.resolve()), "raw": args.raw}
        sys.stdout.buffer.write(data)
        sys.exit(0)
    if args.action == "types":
        data = catalog(core)
        return {"types": [t for t in data["types"] if args.query.lower() in t["name"].lower()]}
    if args.action == "names":
        data = catalog(core)
        nodes = node_catalog.matching_externs(data, args.owner, args.query, args.limit)
        type_names = {t["name"]: t["names"][args.style] for t in data["types"]}
        rows = [{"node": n["name"], "owner": n["owner"], "type": type_names.get(n["owner"], n["owner"]),
                 "member": n["names"][args.overloads][args.style], "signature": n["names"]["signature"]}
                for n in nodes]
        if args.markdown:
            lines = ["| Udon node | type | member | signature |", "|---|---|---|---|"]
            lines += [f"| `{r['node']}` | `{r['type']}` | `{r['member']}` | {r['signature']} |" for r in rows]
            sys.stdout.write("\n".join(lines) + "\n")
            sys.exit(0)
        return {"style": args.style, "overloads": args.overloads, "names": rows}
    if args.action == "events":
        data = catalog(core)
        return {"events": [e for e in data["events"] if args.query.lower() in e["name"].lower()]}
    if args.action == "show":
        data = catalog(core, args.name, 0)
        data["nodes"] = [n for n in data["nodes"] if n["name"] == args.name]
        if not data["nodes"]:
            raise PackError(f"No node named {args.name!r}. Try wasdon nodes search.")
    else:
        data = catalog(core, args.query, args.limit)
    ident = args.lang
    config = project_dir(cwd) / PROJECT
    if not ident and config.exists():
        ident = read_json(config)["language"]
    if ident:
        pack = get_pack(sdk, registry, ident)
        # describe gets the matching externs but the complete type and event lists,
        # so a generator can name parameter types exactly as `generate` does.
        full = catalog(core)
        request = dict(data, types=full["types"], events=full["events"])
        data["calls"] = invoke(pack, "bindings", mode="describe", **request)["calls"]
    return data


CORE = None


def main():
    global CORE
    core = Path(sys.argv[1]).resolve()
    CORE = core
    sdk = core.parent.parent / "share" / "wasdon"
    args = parser().parse_args(sys.argv[2:])
    try:
        result = dispatch(core, sdk, args)
        print(json.dumps(result, ensure_ascii=True, indent=None if args.json else 2))
    except (PackError, OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile, subprocess.CalledProcessError) as exc:
        print(json.dumps({"error": str(exc)}) if args.json else f"error: {exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
