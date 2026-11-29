"""Declarative //wasdon:behaviour struct-tag codegen for Go projects.

Parses structs annotated with:

    //wasdon:behaviour sync=manual
    type Behaviour struct {
        GameObject udon.GameObject    `udon:"gameObject,default=this"`
        SwitchOn   bool               `udon:"switchOn,export,sync=none,setter"`
        Memory     udon.ByteArray     `udon:"memory,udonName=__G__memory"`
    }

Generates `udon_fields_gen.go` with `//go:wasmimport wasdon.field ...` raw
imports and typed `Get<Field>` / `Set<Field>` accessors, plus a matching
`__udon_meta` JSON document (used automatically when the project has no
`wasdon.meta.json`).
"""
import json
from pathlib import Path
import re

BEHAVIOUR_RE = re.compile(
    r"//wasdon:behaviour([^\n]*)\n\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\s+struct\s*\{(.*?)\}",
    re.DOTALL,
)
FIELD_RE = re.compile(
    r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s+([A-Za-z0-9_.]+)\s+`([^`]*)`",
    re.MULTILINE,
)
TAG_RE = re.compile(r'udon:"([^"]+)"')

# Map Go field types to (wasm_go_type, metadata_type, is_bool, is_handle)
GO_TYPE_INFO = {
    "bool": ("int32", "bool", True, False),
    "int32": ("int32", "int", False, False),
    "uint32": ("uint32", "uint", False, False),
    "int64": ("int64", "SystemInt64", False, False),
    "float32": ("float32", "float", False, False),
    "float64": ("float64", "SystemDouble", False, False),
    "udon.String": ("int32", "string", False, True),
    "udon.SystemObject": ("int32", "object", False, True),
    "udon.GameObject": ("int32", "gameobject", False, True),
    "udon.Transform": ("int32", "transform", False, True),
    "udon.UdonBehaviour": ("int32", "VRCUdonUdonBehaviour", False, True),
    "udon.IUdonEventReceiver": ("int32", "VRCUdonUdonBehaviour", False, True),
    "udon.VRCPlayerApi": ("int32", "VRCSDKBaseVRCPlayerApi", False, True),
    "udon.ByteArray": ("int32", "SystemByteArray", False, True),
    "udon.Int32Array": ("int32", "SystemInt32Array", False, True),
    "udon.SingleArray": ("int32", "SystemSingleArray", False, True),
    "udon.StringArray": ("int32", "SystemStringArray", False, True),
}


def _parse_default(raw, meta_type):
    if raw == "null":
        return None
    if raw == "this":
        return "this"
    if raw in ("true", "false"):
        return raw == "true"
    if meta_type in ("int", "uint", "SystemInt32", "SystemInt64"):
        return int(raw)
    if meta_type in ("float", "SystemSingle", "SystemDouble"):
        return float(raw)
    return raw


def _parse_field(go_name, go_type, tag_val):
    parts = [p.strip() for p in tag_val.split(",") if p.strip()]
    if not parts:
        raise ValueError(f"Empty udon tag on field {go_name}")
    key = parts[0]
    opts = {}
    flags = set()
    for p in parts[1:]:
        if "=" in p:
            k, v = p.split("=", 1)
            opts[k.strip()] = v.strip()
        else:
            flags.add(p)

    if go_type in GO_TYPE_INFO:
        wasm_t, meta_t, is_bool, is_handle = GO_TYPE_INFO[go_type]
    elif go_type.startswith("udon."):
        wasm_t, meta_t, is_bool, is_handle = ("int32", go_type.split(".", 1)[1], False, True)
    else:
        raise ValueError(f"Unsupported udon field Go type {go_type!r} on {go_name}")

    if "type" in opts:
        meta_t = opts["type"]

    has_setter = "setter" in flags or "setter" in opts
    setter_name = opts.get("setter", f"set_{key}") if has_setter else None

    meta_entry = {
        "source": {
            "kind": "import",
            "module": "wasdon.field",
            "name": key,
        },
        "type": meta_t,
        "export": "export" in flags,
    }
    if setter_name:
        meta_entry["source"]["setter"] = setter_name
    if "udonName" in opts:
        meta_entry["udonName"] = opts["udonName"]
    if "sync" in flags or "sync" in opts:
        meta_entry["sync"] = {"enabled": True, "mode": opts.get("sync", "none")}
    if "default" in opts:
        meta_entry["default"] = _parse_default(opts["default"], meta_t)

    return {
        "go_name": go_name,
        "go_type": go_type,
        "key": key,
        "wasm_type": wasm_t,
        "is_bool": is_bool,
        "is_handle": is_handle,
        "setter_name": setter_name,
        "meta": meta_entry,
    }


def scan_project(project):
    """Scan .go files in `project` for //wasdon:behaviour structs.

    Returns (go_source, metadata_dict) if found, or (None, None) otherwise.
    """
    project = Path(project)
    sync_mode = "none"
    fields = []
    pkg_name = "main"
    uses_udon = False

    for go_file in sorted(project.glob("*.go")):
        if go_file.name == "udon_fields_gen.go":
            continue
        text = go_file.read_text(encoding="utf-8")
        m_pkg = re.search(r"^\s*package\s+([A-Za-z_][A-Za-z0-9_]*)", text, re.MULTILINE)
        if m_pkg:
            pkg_name = m_pkg.group(1)
        for m in BEHAVIOUR_RE.finditer(text):
            header_opts = m.group(1).strip().split()
            for opt in header_opts:
                if opt.startswith("sync="):
                    sync_mode = opt.split("=", 1)[1]
            body = m.group(3)
            for fm in FIELD_RE.finditer(body):
                go_name, go_type, raw_tag = fm.group(1), fm.group(2), fm.group(3)
                tm = TAG_RE.search(raw_tag)
                if not tm:
                    continue
                spec = _parse_field(go_name, go_type, tm.group(1))
                if go_type.startswith("udon."):
                    uses_udon = True
                fields.append(spec)

    if not fields:
        return None, None

    lines = [
        "// Code generated by wasdon Go language pack from //wasdon:behaviour. DO NOT EDIT.",
        f"package {pkg_name}",
        "",
    ]
    if uses_udon:
        lines.append('import "wasdon/bindings/udon"')
        lines.append("")

    meta_fields = {}
    for f in fields:
        key = f["key"]
        go_name = f["go_name"]
        go_type = f["go_type"]
        wasm_t = f["wasm_type"]
        meta_fields[key] = f["meta"]

        raw_get = f"_wasdon_get_{key}"
        lines.append(f"//go:wasmimport wasdon.field {key}")
        lines.append(f"func {raw_get}() {wasm_t}")
        lines.append("")
        lines.append("//go:inline")
        if f["is_bool"]:
            lines.append(f"func Get{go_name}() bool {{ return {raw_get}() != 0 }}")
        elif f["is_handle"]:
            lines.append(f"func Get{go_name}() {go_type} {{ return {go_type}({raw_get}()) }}")
        else:
            lines.append(f"func Get{go_name}() {go_type} {{ return {raw_get}() }}")
        lines.append("")

        if f["setter_name"]:
            raw_set = f"_wasdon_set_{key}"
            lines.append(f"//go:wasmimport wasdon.field {f['setter_name']}")
            lines.append(f"func {raw_set}(v {wasm_t})")
            lines.append("")
            lines.append("//go:inline")
            if f["is_bool"]:
                lines.append(f"func Set{go_name}(v bool) {{")
                lines.append("\tif v {")
                lines.append(f"\t\t{raw_set}(1)")
                lines.append("\t} else {")
                lines.append(f"\t\t{raw_set}(0)")
                lines.append("\t}")
                lines.append("}")
            elif f["is_handle"]:
                lines.append(f"func Set{go_name}(v {go_type}) {{ {raw_set}(int32(v)) }}")
            else:
                lines.append(f"func Set{go_name}(v {go_type}) {{ {raw_set}(v) }}")
            lines.append("")

    metadata = {
        "version": 1,
        "behaviour": {"syncMode": sync_mode},
        "fields": meta_fields,
    }
    return "\n".join(lines), metadata
