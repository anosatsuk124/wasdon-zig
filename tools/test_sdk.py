"""Exercise the public CLI in an independent consumer workspace.

python tools/test_sdk.py <wasdon executable> [--packs rust,zig,c] [--coverage N]
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def check_sources():
    """Copies that must not drift apart."""
    skills = ROOT / "skills"
    for name in ("wasdon", "wasdon.ps1", "install-cli.sh", "install-cli.ps1"):
        a = skills / "wasdon-worlds/scripts" / name
        assert a.read_bytes() == (skills / "wasdon-add-new-wasm-language/scripts" / name).read_bytes(), name
    for name in ("install.sh", "install.ps1"):
        assert (ROOT / "unity/Wasdon/Tools~" / name).read_bytes() == \
            (skills / "wasdon-worlds/scripts" / ("install-cli" + name[len("install"):])).read_bytes(), name
    assets = skills / "wasdon-add-new-wasm-language/assets/reference"
    reference = ROOT / "sdk/conformance/reference"
    for path in reference.iterdir():
        assert (assets / path.name).read_bytes() == path.read_bytes(), path.name
    assert (assets / "expected.json").read_bytes() == (ROOT / "sdk/conformance/expected.json").read_bytes()
    c_pack = ROOT / "sdk/packs/c"
    example = assets / "c-pack"
    expected = {Path("wasdon-language.toml"), Path("library/udon.h")}
    expected.update(p.relative_to(c_pack) for p in (c_pack / "templates").rglob("*") if p.is_file())
    actual = {p.relative_to(example) for p in example.rglob("*") if p.is_file()}
    assert actual == expected, actual ^ expected
    for path in sorted(expected):
        assert (example / path).read_bytes() == (c_pack / path).read_bytes(), path
    assert (assets / "starter.meta.json").read_bytes() == (ROOT / "sdk/scaffold/native/template/wasdon.meta.json").read_bytes()
    for case in ("abi", "julia"):
        assert (ROOT / f"sdk/scaffold/native/conformance/{case}/wasdon.meta.json").read_bytes() == \
            (reference / f"{case}.meta.json").read_bytes(), case


def test(cli, root, packs, coverage):
    def call(*args, cwd=root, fail=False):
        p = subprocess.run([cli, *map(str, args)], cwd=cwd, capture_output=True, text=True)
        if fail:
            assert p.returncode != 0, p.stdout
            return p.stderr + p.stdout
        if p.returncode:
            raise RuntimeError(f"{' '.join(map(str, args))}\n{p.stderr}{p.stdout}")
        return json.loads(p.stdout) if "--json" in args else p.stdout

    assert call("version").strip()
    help_text = call("--help")
    for command, expected in [("language", {"schema", "info", "context"}), ("nodes", {"names"})]:
        line = next(line for line in help_text.splitlines() if f"wasdon {command} <" in line)
        assert expected <= set(line.split("<", 1)[1].split(">", 1)[0].split("|")), line
    doctor = call("doctor", "--json")
    assert doctor["sdkVersion"] and {s["name"] for s in call("skills", "list", "--json")["skills"]} >= {
        "wasdon-worlds", "wasdon-add-new-wasm-language"}

    # Every bundled pack passes the whole conformance suite.
    bundled = {p["id"] for p in call("language", "list", "--json")["languages"]}
    assert bundled == set(packs), bundled
    for ident in sorted(packs):
        # Each pack installs its own pinned toolchain (a no-op when it is ready),
        # as a user's first `wasdon build` would; CI does not preinstall them.
        call("language", "setup", ident, "--json")
        report = call("language", "conformance", ident, "--coverage", str(coverage), "--json")
        assert report["passed"], json.dumps(report, indent=1)
        julia = next(c for c in report["cases"] if c["name"] == "julia")
        print(f"{ident}: conformance passed; julia SelfTest {julia['stats']['SelfTest']['instructions']} instructions", flush=True)
        # The build reports every project file; a change rebuilds.
        sample = root / f"{ident} sample"
        call("init", sample, "--lang", ident)
        built = call("build", sample, "--json")
        deps = set(built["dependencies"])
        own = [p for p in sample.rglob("*") if p.is_file() and ".wasdon" not in p.parts and "bindings" not in p.parts
               and p.name != "wasdon.json"]
        assert own and all(str(p) in deps for p in own), sorted(set(map(str, own)) - deps)

    # A third-party pack: scaffold, validate, register, use.
    consumer = root / "world workspace"
    consumer.mkdir()
    author = root / "fourth pack"
    text_pack = call("language", "new", "fourth", "--template", "text", "--output", author, "--json")
    assert "wasdon language validate ." in text_pack["nextSteps"]
    call("language", "validate", author, "--json")
    switch = call("language", "conformance", author, "--case", "switch", "--json")
    assert switch["cases"][0]["skipped"]
    call("language", "add", author, cwd=consumer)
    assert ("fourth", "local") in {(p["id"], p["source"]) for p in call("language", "list", "--json", cwd=consumer)["languages"]}
    call("init", "--lang", "fourth", cwd=consumer)
    query = call("nodes", "search", "UnityEngineComponent.__GetComponent__T", "--json", cwd=consumer)
    node = query["nodes"][0]
    assert node["ports"][1]["role"] == "generic" and node["memberName"] == "GetComponent_T" and query["calls"]
    shown = call("nodes", "show", "UnityEngineTransform.__get_position__UnityEngineVector3", "--json")
    assert shown["nodes"][0]["member"] == "getter" and shown["nodes"][0]["property"] == "position"
    assert any(e["label"] == "_onPlayerJoined" and e["variables"][0]["name"] == "onPlayerJoinedPlayer"
               for e in call("nodes", "events", "PlayerJoined", "--json")["events"])
    raw = call("nodes", "catalog", "--raw")
    assert raw.startswith("# wasdon-nodes-v1\t") and raw == Path(os.environ["WASDON_NODE_CATALOG"]).read_text()
    output = root / "Library/Wasdon"

    def compile_world():
        return call("build", consumer, "--output", output, "--json")
    first = compile_world()
    source = consumer / "message.txt"
    assert str(source) in first["dependencies"]
    assert "Hello from Wasdon" in call("run", first["assembly"])
    source.write_bytes(b"\xff")
    call("build", consumer, "--output", output, fail=True)
    assert json.loads((output / "build.json").read_text()) == first
    source.write_text("Changed on save", encoding="utf-8")
    assert "[info] Changed on save" in call("run", compile_world()["assembly"])

    # A new native pack's manifest and templates work before the author fills in the compiler.
    native = root / "native pack"
    created = call("language", "new", "sixth", "--output", native, "--json")
    guidance = created["nextSteps"]
    assert any("TODO(lang)-compiler" in step for step in guidance[:guidance.index("wasdon language doctor .")])
    assert "wasdon language conformance . --case abi" in guidance
    assert not list(native.rglob("*.py"))
    assert (native / "templates/bindings/raw.mustache").is_file() and (native / "conformance/julia/wasdon.meta.json").is_file()
    assert (native / "wasdon-language.toml").read_text().startswith("#:schema ./wasdon-language.schema.json\n")
    schemas = root / "schemas"
    call("language", "schema", "--output", schemas)
    for name in ("wasdon-language.schema.json", "wasdon-context.schema.json"):
        assert (schemas / name).read_bytes() == (native / name).read_bytes()
        assert (schemas / name).read_bytes() == (ROOT / "sdk/packs/c" / name).read_bytes()
    assert "TODO(lang)" in call("language", "doctor", native, "--json")["missing"]
    problem = json.loads(call("language", "validate", native, "--json", fail=True))["error"]
    assert "toolchain unavailable" in problem and "TODO(lang)-compiler" in problem and "language setup" in problem

    # The two inspection commands select the same externs, after naming overloads.
    owners = ("--owner", "UnityEngineGameObject", "--owner", "UnityEngineComponent")
    query = ".__gEtCoMpOnEnT__t"
    expected = ["UnityEngineComponent.__GetComponent__T", "UnityEngineGameObject.__GetComponent__T"]
    table = call("nodes", "names", query, *owners, "--json")["names"]
    assert [row["node"] for row in table] == expected
    markdown = call("nodes", "names", query, *owners, "--limit", "1", "--markdown").splitlines()
    assert len(markdown) == 3 and expected[0] in markdown[-1]
    preview = root / "preview.json"
    args = ("language", "context", native, *owners, "--node", query)
    call(*args, "--pretty", "--output", preview)
    content = preview.read_text(encoding="utf-8")
    assert content.startswith('{\n  "') and content == call(*args, "--pretty")
    view = json.loads(content)
    assert [e["name"] for e in view["externs"]] == expected
    assert view["probe_chunks"] == [{"index": 0, "externs": view["externs"]}]
    assert view["handles"] == view["owners"] and not view["events"]
    for owner, row in zip(view["owners"], table, strict=True):
        member, = owner["members"]
        assert (owner["name"], member["name"], member["udon_name"]) == (row["owner"], row["member"], row["node"])
    compact = call(*args, "--limit", "1")
    assert len(compact.splitlines()) == 1 and json.loads(compact)["externs"] == view["externs"][:1]
    for cmd in [("language", "context", native), ("nodes", "names")]:
        assert "--limit must be positive" in call(*cmd, "--limit", "0", fail=True)
    with (native / "wasdon-language.toml").open("a", encoding="utf-8") as f:
        f.write("\n[unknown_table]\n")
    assert "$.unknown_table: unknown property" in call("language", "validate", native, fail=True)

    # ZIP distribution pinned by digest.
    zip_root = root / "zip-registry"
    zip_root.mkdir()
    archive = Path(shutil.make_archive(str(root / "pack"), "zip", author))
    pin = call("language", "add", archive.as_uri(), "--json", cwd=zip_root)
    assert len(pin["sha256"]) == 64 and pin["version"] == "0.1.0"
    shutil.rmtree(zip_root / ".wasdon")
    assert "fourth" in call("language", "list", cwd=zip_root)
    shutil.rmtree(zip_root / ".wasdon")
    with zipfile.ZipFile(archive, "a") as f:
        f.writestr("changed", "different distribution")
    assert "SHA-256 mismatch" in call("language", "list", cwd=zip_root, fail=True)
    with zipfile.ZipFile(archive, "a") as f:
        f.writestr("../outside", "bad path")
    call("language", "add", archive.as_uri(), cwd=zip_root, fail=True)
    assert not (zip_root / "outside").exists()

    # Skills for Claude Code (.claude/skills) and other agents (.agents/skills).
    unity = root / "Unity Project"
    (unity / "Assets").mkdir(parents=True)
    (unity / "ProjectSettings").mkdir()
    report = call("skills", "install", "--json", cwd=unity / "Assets")
    assert Path(report["root"]) == unity.resolve()
    for agent in (".claude", ".agents"):
        for name in ("wasdon-worlds", "wasdon-add-new-wasm-language"):
            folder = unity / agent / "skills" / name
            assert (folder / "SKILL.md").is_file() and (folder / ".wasdon-managed.json").is_file()
            script = folder / "scripts/wasdon"
            if os.name != "nt":
                assert script.stat().st_mode & stat.S_IXUSR
    edited = unity / ".claude/skills/wasdon-worlds/SKILL.md"
    edited.write_text("my notes\n")
    again = call("skills", "install", "--json", cwd=unity)
    assert edited.read_text() == "my notes\n"
    assert any("SKILL.md" in r["kept"] for r in again["installed"] if r["agent"] == "claude" and r["skill"] == "wasdon-worlds")
    call("skills", "install", "--force", "--agent", "claude", cwd=unity)
    assert edited.read_text() != "my notes\n"
    status = call("doctor", "--json", cwd=unity)["skills"]["skills"]
    assert all(s["state"] == "current" for s in status), status


def find_catalog():
    configured = os.environ.get("WASDON_NODE_CATALOG")
    if configured:
        return Path(configured)
    for start in (Path.cwd(), ROOT):
        for parent in (start, *start.parents):
            for rel in ("Library/Wasdon/udon_nodes.txt", ".wasdon/udon_nodes.txt"):
                candidate = parent / rel
                if candidate.is_file():
                    return candidate
    raise SystemExit(
        "No Udon node catalog found. Run `zig-out/bin/wasdon nodes setup` (requires .NET 8 SDK), "
        "export `Library/Wasdon/udon_nodes.txt` from Unity, or set WASDON_NODE_CATALOG."
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("cli", type=Path)
    parser.add_argument("--packs", default="rust,zig,c", help="the packs the CLI must bundle")
    parser.add_argument("--coverage", type=int, default=512, help="externs probed per pack")
    args = parser.parse_args()
    check_sources()
    subprocess.run([sys.executable, "-B", ROOT / "tools/test_pack_v2.py"], check=True)
    os.environ["WASDON_NODE_CATALOG"] = str(find_catalog())
    cli = args.cli.resolve().with_suffix(".exe" if os.name == "nt" else "")
    packs = [p for p in args.packs.split(",") if p]
    with tempfile.TemporaryDirectory() as temp:
        test(cli, Path(temp).resolve(), packs, args.coverage)
    print(f"Bundled packs {', '.join(packs) or '(none)'}, external directory/ZIP packs, skills and catalog passed.")
