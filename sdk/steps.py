"""Execute declarative pack steps without invoking a shell."""
import glob
import json
import os
from pathlib import Path
import shutil
import subprocess

from mustache import Templates, snippet
from registry import member


def render(s, context):
    return snippet(s, "step", context.get("pack")).render(context)


def files(base, pattern):
    """Accept both absolute and base-relative globs, including recursive **."""
    path = Path(pattern)
    if path.is_absolute():
        # Keep an existing directory literal even when its name contains brackets.
        for parent in path.parents:
            if parent.is_dir():
                base, pattern = parent, str(path.relative_to(parent))
                break
    paths = (base / p for p in glob.iglob(pattern, root_dir=base, recursive=True, include_hidden=True))
    return sorted({p.resolve() for p in paths if p.is_file()})


def arguments(entries, cwd, context):
    args = []
    for entry in entries:
        if isinstance(entry, str):
            value = render(entry, context)
            if value:
                args.append(value)
        else:
            base = (cwd / render(entry.get("base", "."), context)).resolve()
            pattern = render(entry["glob"], context)
            exclude = {p for s in entry.get("exclude", []) for p in files(base, render(s, context))}
            matches = [p for p in files(base, pattern) if p not in exclude]
            if not matches and not entry.get("optional"):
                raise ValueError(f"no files match {pattern!r} in {base}")
            args.extend(map(str, matches))
    return args


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")


def render_tree(source, dest, context, templates):
    if not source.is_dir():
        raise ValueError(f"missing template directory {source}")
    for path in sorted(source.rglob("*")):
        if path.is_file():
            target = dest / path.relative_to(source)
            if path.suffix == ".mustache":
                write(target.with_suffix(""), templates.file(path).render(context))
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, target)


def run(steps, context, default_cwd, env=None, inherited_env=None):
    """Yield stdout, cwd and resolved overrides so find can retain the selected environment."""
    templates = Templates(Path(context["pack"]))
    for step in steps:
        if step.get("when", context["profile"]) != context["profile"]:
            continue
        cwd = (default_cwd / render(step.get("cwd", "."), context)).resolve()
        contexts = [context]
        if "each" in step:
            contexts = [dict(context, file=str(p), stem=p.stem, dir=str(p.parent), rel=os.path.relpath(p, cwd))
                        for p in files(cwd, render(step["each"], context))]
        for local in contexts:
            if "render" in step:
                template = member(templates.root, render(step["render"], local))
                data = json.loads((cwd / render(step["data"], local)).read_text(encoding="utf-8"))
                write(cwd / render(step["to"], local), templates.file(template).render(data))
                continue
            args = arguments(step["run"], cwd, local)
            if not args:
                raise ValueError(f"{cwd}: empty command after rendering")
            variables = dict(env or {}, **step.get("env", {}))
            overrides = dict(inherited_env or {}, **{k: render(v, local) for k, v in variables.items()})
            proc = subprocess.run(args, cwd=cwd, env=dict(os.environ, **overrides),
                                  capture_output=True, encoding="utf-8", errors="replace")
            if proc.returncode:
                raise ValueError(f"{args[0]} exited {proc.returncode} in {cwd}\n{proc.stderr[-12000:]}{proc.stdout[-4000:]}")
            if "expect" in step and render(step["expect"], local) not in proc.stdout:
                raise ValueError(f"{args[0]}: stdout did not contain {render(step['expect'], local)!r}")
            yield proc.stdout, cwd, overrides
