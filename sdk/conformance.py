"""`wasdon language conformance`: what every language pack must pass.

The expectations live in the CLI, not in the pack, so a pack cannot pass by
editing them. Cases:

  bindings   generate the bindings package; `describe` names every extern
  template   the starter project builds and logs the manifest's test lines
  switch     the starter's synced switch on two emulated VMs
  abi        conformance/abi prints exactly the reference log
  julia      conformance/julia prints the reference checksum and exports
             the gallery interface
  coverage   a probe project calls every sampled extern through the
             generated raw bindings; the translated program contains them
"""
import json
import manifest
from pathlib import Path
import re
import shutil
import tempfile

EXPECTED = json.loads((Path(__file__).resolve().parent / "conformance" / "expected.json").read_text(encoding="utf-8"))
CASES = ("release-age", "bindings", "template", "switch", "abi", "julia", "coverage")


class CaseFailure(Exception):
    pass


def log_lines(output):
    return [line for line in output.splitlines() if re.match(r"\[(info|warning|error)\] ", line)]


def stats(output):
    """Per-event instruction counts from `wasdon-zig run`."""
    rows = {}
    for line in output.splitlines():
        parts = line.split()
        if len(parts) == 5 and parts[1].isdigit() and parts[2].isdigit():
            rows.setdefault(parts[0], {"instructions": 0, "externs": 0})
            rows[parts[0]]["instructions"] += int(parts[2])
            rows[parts[0]]["externs"] += int(parts[3])
    return rows


def run(host, core, pack, cases=CASES, coverage=1024, shard=2048):
    """Run the selected cases; never stops at the first failure."""
    results = []
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        bindings_dir = root / "bindings"
        for case in cases:
            try:
                detail = CASE_FUNCTIONS[case](host, core, pack, root, bindings_dir, coverage, shard)
                results.append(dict(name=case, passed=True, **(detail or {})))
            except (CaseFailure, host.PackError, OSError, ValueError, KeyError, TypeError) as exc:
                results.append({"name": case, "passed": False, "error": str(exc)[-6000:]})
    return {"language": pack.id, "version": pack.manifest["version"],
            "passed": all(r["passed"] for r in results), "cases": results}


def ensure_bindings(host, core, pack, bindings_dir):
    if not bindings_dir.is_dir():
        host.bindings(core, pack, bindings_dir)
    return bindings_dir


def stage_project(host, core, pack, source, root, name, bindings_dir):
    """Copy a project, add fresh bindings and a wasdon.json, as `init` would."""
    if not source.is_dir():
        raise CaseFailure(f"Missing project directory {source}")
    dest = root / name
    shutil.copytree(source, dest, ignore=shutil.ignore_patterns(".wasdon", "target", ".zig-cache", "zig-out", "bindings", ".build"))
    shutil.copytree(ensure_bindings(host, core, pack, bindings_dir), dest / "bindings")
    host.save_json(dest / host.PROJECT, {"version": host.VERSION, "language": pack.id})
    return dest


def build(host, core, pack, project, root):
    return host.build(core, pack, project, root / (project.name + "-out"), project)


def run_events(host, core, assembly, events):
    output = host.execute_status([core, "run", assembly, "--events", ",".join(events)])
    missing = [line.split()[0] for line in output[1].splitlines() if line.endswith("(not exported)")]
    if missing:
        raise CaseFailure(f"Events not exported: {', '.join(missing)}")
    if output[0]:
        raise CaseFailure(f"Program faulted:\n{output[1][-4000:]}")
    return output[1]


def compare(expected, output):
    actual = log_lines(output)
    if actual != expected:
        diff = [f"  line {i + 1}: expected {e!r}, got {a!r}"
                for i, (e, a) in enumerate(zip(expected + [None] * len(actual), actual + [None] * len(expected)))
                if e != a and (e is not None or a is not None)]
        raise CaseFailure("Log differs from the reference:\n" + "\n".join(diff[:20]))


def case_bindings(host, core, pack, root, bindings_dir, *_):
    reply = host.bindings(core, pack, bindings_dir)
    if not any(bindings_dir.iterdir()):
        raise CaseFailure("bindings generate wrote nothing to the output directory")
    full = host.catalog(core)
    sample = full if pack.manifest["interfaceVersion"] == 2 else host.catalog(core, "UnityEngineTransform.__get_position", 0)
    calls = host.invoke(pack, "bindings", mode="describe",
                        **dict(sample, types=full["types"], events=full["events"])).get("calls")
    names = [n["name"] for n in sample["nodes"] if n["kind"] == "extern"]
    if not isinstance(calls, dict) or any(not isinstance(calls.get(n), str) or not calls.get(n) for n in names):
        raise CaseFailure("bindings describe must map every extern name to a declaration string")
    files = sorted(str(p.relative_to(bindings_dir)) for p in bindings_dir.rglob("*") if p.is_file())
    return {"files": files[:40], "reply": {k: v for k, v in reply.items() if k != "interfaceVersion"}}


def case_template(host, core, pack, root, bindings_dir, *_):
    spec = pack.manifest["test"]
    project = stage_project(host, core, pack, pack.template, root, "template", bindings_dir)
    result = build(host, core, pack, project, root)
    output = run_events(host, core, result["assembly"], spec["events"])
    lines = log_lines(output)
    for line in spec["logs"]:
        if line not in lines:
            raise CaseFailure(f"Missing expected Udon log {line!r} in {lines!r}")
    return {"events": spec["events"]}


def case_release_age(host, core, pack, *_):
    """Pinned toolchains must have been public for a week (docs/supply-chain.md)."""
    if pack.manifest["interfaceVersion"] != 2:
        return {"skipped": True}
    findings = manifest.release_age_findings(pack.manifest)
    if findings:
        raise CaseFailure("; ".join(findings))
    return {"tools": {t["name"]: t["released"] for t in pack.manifest.get("tools", [])}}


def case_switch(host, core, pack, root, bindings_dir, *_):
    if pack.manifest["interfaceVersion"] == 2 and not pack.manifest["test"].get("switch", True):
        return {"skipped": True}
    project = root / "template"
    if not project.is_dir():
        project = stage_project(host, core, pack, pack.template, root, "template", bindings_dir)
    result = build(host, core, pack, project, root)
    status, output = host.execute_status([core, "switch-test", result["assembly"]])
    if status:
        raise CaseFailure(output.strip() + "\nThe starter must keep the fields target (GameObject), switchOn "
                          "(synced bool) and the events _start, _interact and _onDeserialization.")
    return {}


def reference_case(name):
    def case(host, core, pack, root, bindings_dir, *_):
        spec = EXPECTED[name]
        project = stage_project(host, core, pack, pack.root / "conformance" / name, root, name, bindings_dir)
        result = build(host, core, pack, project, root)
        output = run_events(host, core, result["assembly"], spec["events"])
        compare(spec["logs"], output)
        detail = {"stats": stats(output)}
        if "interface" in spec:
            run_events(host, core, result["assembly"], ["Load", "Step", "Run", "Read"])
            exported = host.execute([core, "run", result["assembly"], "--events", ",".join(spec["interface"]), "--quiet"])
            if "(not exported)" in exported:
                raise CaseFailure(f"julia must export {', '.join(spec['interface'])}")
        check = host.execute([core, "check", result["assembly"]])
        detail["check"] = {k: int(v) for k, v in re.findall(r"(heap slots|instructions|code bytes)\s+(\d+)", check)}
        detail["wasmBytes"] = Path(result["wasm"]).stat().st_size
        return detail
    return case


def case_coverage(host, core, pack, root, bindings_dir, coverage, shard):
    if coverage == 0:
        return {"skipped": True}
    data = host.catalog(core)
    nodes = [n for n in data["nodes"] if n["kind"] == "extern"]
    if coverage > 0 and coverage < len(nodes):
        step = len(nodes) / coverage
        nodes = [nodes[int(i * step)] for i in range(coverage)]
    checked = 0
    for first in range(0, len(nodes), shard):
        part = nodes[first:first + shard]
        project = stage_project(host, core, pack, pack.template, root, f"probe-{first}", bindings_dir)
        # The probe declares no fields or events of the starter.
        (project / "wasdon.meta.json").unlink(missing_ok=True)
        request = dict(data, nodes=part, projectDir=str(project))
        host.invoke(pack, "bindings", mode="probe", **request)
        result = build(host, core, pack, project, root)
        emitted = set(re.findall(r'EXTERN, "([^"]+)"', Path(result["assembly"]).read_text(encoding="utf-8")))
        missing = sorted({n["name"] for n in part} - emitted)
        if missing:
            raise CaseFailure(f"{len(missing)} probed externs are missing from the program, e.g. {missing[:5]}")
        checked += len(part)
        shutil.rmtree(project, ignore_errors=True)
    return {"externs": checked, "of": len([n for n in data["nodes"] if n["kind"] == "extern"])}


CASE_FUNCTIONS = {"release-age": case_release_age, "bindings": case_bindings, "template": case_template, "switch": case_switch,
                  "abi": reference_case("abi"), "julia": reference_case("julia"), "coverage": case_coverage}
