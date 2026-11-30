"""Interface-2 implementation of the host's pack actions."""
import json
from pathlib import Path
import re
import shutil
import tempfile

from context import Context
from mustache import Template, Templates
from registry import PackError, input_files, member
import steps
import tools


def context(pack, core, catalog):
    if not hasattr(pack, "_context"):
        pack._context = Context(pack.manifest, catalog(core), pack.root)
    return pack._context


def depfile_inputs(path, base):
    text = path.read_text(encoding="utf-8").replace("\\\n", " ")
    for line in text.splitlines():
        # The delimiter follows the target path, which may include a Windows drive colon.
        halves = re.split(r":(?=\s|$)", line, maxsplit=1)
        if len(halves) == 2:
            for token in re.findall(r"(?:\\[ #\\]|[^\s])+", halves[1]):
                p = base / re.sub(r"\\([ #\\])", r"\1", token).replace("$$", "$")
                if p.is_file():
                    yield p.resolve()


def build(pack, project, out, profile):
    project, out = project.resolve(), out.resolve()
    config = pack.manifest["build"]
    ctx = tools.step_context(pack, project, out, profile)
    status = tools.resolve(pack, ctx)
    if not status["ready"]:
        status = tools.resolve(pack, ctx, setup=True)
    if not status["ready"]:
        raise PackError(status["missing"])
    list(steps.run(config["steps"], ctx, project, config.get("env")))
    pattern = steps.render(config["output"], ctx)
    outputs = steps.files(project, pattern)
    if not outputs:
        raise PackError(f"build.output: no files match {pattern!r}")
    wasm = max(outputs, key=lambda p: p.stat().st_mtime_ns)
    target = out / "program.wasm"
    if wasm != target:
        shutil.copyfile(wasm, target)
    dependencies = set(input_files(project, {out.parent, out}, project=True))
    for pat in config.get("depfiles", []):
        for dep in steps.files(project, steps.render(pat, ctx)):
            dependencies.update(depfile_inputs(dep, project))
    for pat in config.get("inputs", []):
        dependencies.update(steps.files(project, steps.render(pat, ctx)))
    metadata = project / steps.render(config.get("metadata", "wasdon.meta.json"), ctx)
    result = dict(wasm=target.name)
    if "metadata" in config or metadata.is_file():
        staged = out / "metadata.json"
        if metadata != staged:
            shutil.copyfile(metadata, staged)
        if not metadata.is_relative_to(out):
            dependencies.add(metadata.resolve())
        result["metadata"] = staged.name
    result["dependencies"] = sorted(str(p) for p in dependencies if not p.is_relative_to(out))
    return result


def bindings(pack, ctx, mode, fields):
    m = pack.manifest
    templates = Templates(pack.root)
    if mode == "describe":
        wanted = {n["name"] for n in fields["nodes"] if n["kind"] == "extern"}
        template = Template(m["bindings"]["describe"], str(pack.root / "wasdon-language.toml"), templates.partial)
        return {"calls": {member["udon_name"]: template.render(member)
                          for owner in ctx.data["owners"] for member in owner["members"] if member["udon_name"] in wanted}}
    if mode == "probe":
        project = Path(fields["projectDir"])
        for pattern in m["probe"]["remove"]:
            for path in project.glob(pattern):
                if path.is_file():
                    member(project, path.relative_to(project).as_posix()).unlink()
        subset = [ctx.by_name[n["name"]] for n in fields["nodes"] if n["kind"] == "extern"]
        data = dict(ctx.data, **ctx.external_view(subset))
        steps.render_tree(member(pack.root, m["probe"]["templates"]), project, data, templates)
        return {}
    dest = Path(fields["outputDir"])
    steps.render_tree(member(pack.root, m["bindings"]["templates"]), dest, ctx.data, templates)
    if (pack.root / "library").is_dir():
        shutil.copytree(pack.root / "library", dest, dirs_exist_ok=True)
    if m["bindings"].get("steps"):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "context.json"
            with path.open("w", encoding="utf-8") as stream:
                json.dump(ctx.data, stream, separators=(",", ":"))
            step_ctx = tools.step_context(pack, dest.parent, dest)
            status = tools.resolve(pack, step_ctx)
            if not status["ready"]:
                raise PackError(status["missing"])
            step_ctx.update(bindings=str(dest), context=str(path))
            list(steps.run(m["bindings"]["steps"], step_ctx, pack.root))
    return {"count": len(ctx.data["externs"])}


def invoke(pack, action, fields, core, catalog):
    if action in ("doctor", "setup"):
        return tools.resolve(pack, tools.step_context(pack), setup=action == "setup")
    if action == "build":
        return build(pack, Path(fields["projectDir"]), Path(fields["outputDir"]), fields["profile"])
    return bindings(pack, context(pack, core, catalog), fields["mode"], fields)
