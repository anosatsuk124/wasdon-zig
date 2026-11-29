"""Compile a call to every SDK extern through each bundled pack's raw bindings.

python tools/test_bindings.py <wasdon executable> [--shard N]

This is the conformance `coverage` case with every one of the 33k externs,
for every bundled pack: the pack writes probe programs from the catalog, the
CLI builds and translates them, and every extern must reach the assembly.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess


def main():
    p = argparse.ArgumentParser()
    p.add_argument("cli", type=Path)
    p.add_argument("--shard", type=int, default=4096)
    args = p.parse_args()
    cli = args.cli.resolve().with_suffix(".exe" if os.name == "nt" else "")
    languages = json.loads(subprocess.check_output([cli, "language", "list", "--json"]))["languages"]
    for lang in languages:
        out = subprocess.run([cli, "language", "conformance", lang["id"], "--case", "coverage", "--coverage", "all",
                              "--shard", str(args.shard), "--json"], capture_output=True, text=True)
        report = json.loads(out.stdout or "{}")
        if out.returncode or not report.get("passed"):
            raise SystemExit(f"{lang['id']}: {out.stderr}{out.stdout}")
        case = report["cases"][0]
        print(f"{lang['id']}: verified {case['externs']} of {case['of']} externs", flush=True)


if __name__ == "__main__":
    main()
