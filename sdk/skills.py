"""The agent skills bundled with the CLI, and installing them for agents.

Claude Code reads `.claude/skills/<name>/`; Codex, Cursor, Gemini CLI and the
other agents of the `skills` CLI read `.agents/skills/<name>/`. Each copy
records what it installed in `.wasdon-managed.json`, so a later install
updates files nobody edited and leaves edited ones alone.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil

AGENT_DIRS = {"claude": ".claude/skills", "agents": ".agents/skills"}
STAMP = ".wasdon-managed.json"


def frontmatter(path):
    text = path.read_text(encoding="utf-8")
    info = {}
    if text.startswith("---"):
        for line in text.split("---", 2)[1].splitlines():
            key, sep, value = line.partition(":")
            if sep and not line.startswith(" "):
                info[key.strip()] = value.strip()
    return info


def bundled(sdk):
    root = sdk / "skills"
    result = []
    for skill in sorted(root.glob("*/SKILL.md")):
        info = frontmatter(skill)
        result.append({"name": info.get("name", skill.parent.name), "description": info.get("description", ""),
                       "path": str(skill.parent)})
    return result


def project_root(start):
    """The Unity project (Assets + ProjectSettings) or git root above `start`."""
    start = start.resolve()
    for p in (start, *start.parents):
        if (p / "Assets").is_dir() and (p / "ProjectSettings").is_dir():
            return p
    for p in (start, *start.parents):
        if (p / ".git").exists():
            return p
    return start


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def files_of(folder):
    return sorted(p for p in folder.rglob("*") if p.is_file() and "__pycache__" not in p.parts and p.name != STAMP)


def install_one(source, dest, version, force):
    report = {"path": str(dest), "written": [], "kept": [], "unchanged": 0}
    if dest.is_symlink() or any(p.is_symlink() for p in dest.parents if p.exists()):
        report["skipped"] = "symlinked destination (managed elsewhere, e.g. by npx skills)"
        return report
    stamp_path = dest / STAMP
    recorded = {}
    if stamp_path.is_file():
        try:
            recorded = json.loads(stamp_path.read_text(encoding="utf-8")).get("files", {})
        except ValueError:
            recorded = {}
    installed = {}
    for src in files_of(source):
        rel = src.relative_to(source).as_posix()
        target = dest / rel
        new = digest(src)
        if target.is_file():
            current = digest(target)
            if current == new:
                installed[rel] = new
                report["unchanged"] += 1
                continue
            if recorded.get(rel) != current and not force:
                installed[rel] = recorded.get(rel, current)
                report["kept"].append(rel)
                continue
        target.parent.mkdir(parents=True, exist_ok=True)
        temp = target.with_name(target.name + ".wasdon-tmp")
        shutil.copyfile(src, temp)
        if os.name != "nt" and (os.access(src, os.X_OK) or rel.startswith("scripts/")):
            temp.chmod(0o755)
        os.replace(temp, target)
        installed[rel] = new
        report["written"].append(rel)
    stamp_path.parent.mkdir(parents=True, exist_ok=True)
    stamp_path.write_text(json.dumps({"version": version, "files": installed}, indent=2, sort_keys=True) + "\n",
                          encoding="utf-8")
    return report


def version_of(sdk):
    marker = sdk / "VERSION"
    return marker.read_text(encoding="utf-8").strip() if marker.is_file() else "dev"


def install(sdk, project, agent, global_, force):
    base = Path.home() if global_ else project_root(project or Path.cwd())
    agents = list(AGENT_DIRS) if agent == "all" else [agent]
    results = []
    for skill in bundled(sdk):
        for a in agents:
            dest = base / AGENT_DIRS[a] / skill["name"]
            results.append(dict(skill=skill["name"], agent=a, **install_one(Path(skill["path"]), dest, version_of(sdk), force)))
    return {"root": str(base), "installed": results}


def status(sdk, root):
    rows = []
    for skill in bundled(sdk):
        for agent, rel in AGENT_DIRS.items():
            dest = root / rel / skill["name"]
            state = "missing"
            if (dest / "SKILL.md").is_file():
                same = all((dest / p.relative_to(Path(skill["path"]))).is_file() and
                           digest(dest / p.relative_to(Path(skill["path"]))) == digest(p)
                           for p in files_of(Path(skill["path"])))
                state = "current" if same else "different"
            rows.append({"skill": skill["name"], "agent": agent, "path": str(dest), "state": state})
    return {"root": str(root), "skills": rows,
            "hint": "wasdon skills install --agent all" if any(r["state"] == "missing" for r in rows) else None}
