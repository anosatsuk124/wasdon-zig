"""Generate Layer 1 (sys) and Layer 2 (udon) Go bindings from the Udon node catalog."""
from pathlib import Path

from wasdon_pack import write, sanitize, escape, unique, upper_camel

# Go reserved keywords + predeclared identifiers we never want shadowed.
KEYWORDS = {
    "break", "case", "chan", "const", "continue",
    "default", "defer", "else", "fallthrough", "for",
    "func", "go", "goto", "if", "import",
    "interface", "map", "package", "range", "return",
    "select", "struct", "switch", "type", "var",
    "sys", "udon",
}

WASM_TO_GO = {
    "i32": "int32",
    "i64": "int64",
    "f32": "float32",
    "f64": "float64",
}

VALUE_GO_TYPE = {
    "SystemBoolean": "bool",
    "SystemByte": "uint8",
    "SystemSByte": "int8",
    "SystemInt16": "int16",
    "SystemUInt16": "uint16",
    "SystemChar": "uint16",
    "SystemInt32": "int32",
    "SystemUInt32": "uint32",
    "SystemInt64": "int64",
    "SystemUInt64": "uint64",
    "SystemSingle": "float32",
    "SystemDouble": "float64",
}

SHORT_PREFIXES = (
    "VRCSDK3Components",
    "VRCSDK3Data",
    "VRCSDK3Persistence",
    "VRCSDK3Rendering",
    "VRCSDK3StringLoading",
    "VRCSDK3UdonNetworkCalling",
    "VRCSDK3",
    "VRCSDKBase",
    "UnityEngineUI",
    "UnityEngineAI",
    "UnityEngine",
    "SystemText",
    "System",
    "TMPro",
)


def _sys_symbol(node):
    return escape(sanitize(node.symbol), KEYWORDS)


def _type_go_name(t):
    return escape(sanitize(t.short), KEYWORDS)


def _owner_prefixes(catalog):
    """Compute a unique Go identifier prefix for every extern owner."""
    prefixes = {}
    used = set()
    # First assign every catalog Type its short name (guaranteed unique in catalog).
    for t in catalog.types:
        name = _type_go_name(t)
        prefixes[t.name] = name
        used.add(name)

    # Next assign owners that do not have a Type_ node (static classes).
    missing_owners = sorted(o for o in catalog.by_owner if o not in prefixes)
    proposed = {}
    counts = {}
    for owner in missing_owners:
        short = owner
        for pfx in SHORT_PREFIXES:
            if owner.startswith(pfx) and len(owner) > len(pfx) and owner[len(pfx)].isupper():
                short = owner[len(pfx):]
                break
        short = escape(sanitize(short), KEYWORDS)
        proposed[owner] = short
        counts[short] = counts.get(short, 0) + 1

    for owner in missing_owners:
        cand = proposed[owner]
        if cand in used or counts[cand] > 1:
            cand = escape(sanitize(owner), KEYWORDS)
            while cand in used:
                cand += "_"
        prefixes[owner] = cand
        used.add(cand)

    return prefixes


def _port_go_type(port, catalog):
    """Return the Layer 2 Go type name for a Port."""
    if port.role == "generic":
        t = catalog.handle_type("SystemType")
        return _type_go_name(t) if t else "SystemObject"
    if port.passing == "value":
        return VALUE_GO_TYPE.get(port.type, WASM_TO_GO[port.wasm])
    if port.passing == "cell":
        arr = catalog.handle_type(port.type + "Array")
        if arr is not None:
            return _type_go_name(arr)
        return "SystemObject"
    # passing == "handle"
    ht = catalog.handle_type(port.type)
    if ht is not None:
        return _type_go_name(ht)
    return "SystemObject"


def _to_raw_expr(var_name, port):
    """Convert a Layer 2 Go variable to the Layer 1 raw WASM Go type."""
    if port.passing == "value":
        if port.type == "SystemBoolean":
            return f"boolToI32({var_name})"
        go_t = VALUE_GO_TYPE.get(port.type, WASM_TO_GO[port.wasm])
        raw_t = WASM_TO_GO[port.wasm]
        if go_t == raw_t:
            return var_name
        return f"{raw_t}({var_name})"
    # handle, cell, or generic: all are ~int32
    return f"int32({var_name})"


def _from_raw_expr(call_expr, port, catalog):
    """Convert a Layer 1 raw WASM return expression to the Layer 2 Go type."""
    if port.passing == "value":
        if port.type == "SystemBoolean":
            return f"{call_expr} != 0"
        go_t = VALUE_GO_TYPE.get(port.type, WASM_TO_GO[port.wasm])
        raw_t = WASM_TO_GO[port.wasm]
        if go_t == raw_t:
            return call_expr
        return f"{go_t}({call_expr})"
    go_t = _port_go_type(port, catalog)
    return f"{go_t}({call_expr})"


def _owner_member_names(nodes):
    """Map node.member_name -> unique exported Go method/function suffix for one owner."""
    names = [n.member_name for n in nodes]
    # Reserve Raw and AsObject on handle types so generated methods never collide.
    reserved = KEYWORDS | {"Raw", "AsObject"}
    return unique(names, upper_camel, keywords=reserved)


def _is_instance_method(node, catalog):
    if node.static:
        return False
    owner_t = catalog.type(node.owner)
    return owner_t is not None and owner_t.is_handle


def _build_layout(catalog):
    """Precompute owner prefixes and per-owner member names."""
    prefixes = _owner_prefixes(catalog)
    member_maps = {}
    for owner, nodes in catalog.by_owner.items():
        member_maps[owner] = _owner_member_names(nodes)
    return prefixes, member_maps


def generate(catalog, out):
    out = Path(out)
    prefixes, member_maps = _build_layout(catalog)

    # 0. bindings/go.mod
    write(out / "go.mod", "module wasdon/bindings\n\ngo 1.24\n")

    # 1. Layer 1: bindings/sys/sys.go
    sys_lines = [
        "// Code generated by wasdon Go language pack. DO NOT EDIT.",
        f"// Udon Worlds SDK {catalog.sdk_version} ({len(catalog.externs)} externs).",
        "package sys",
        "",
        "// CopyString constructs an Udon System.String handle from UTF-8 bytes in linear memory.",
        "//go:wasmimport udon.static SystemString.__Copy__SystemString__SystemString",
        "func CopyString(ptr uint32, length int32) int32",
        "",
    ]
    for node in catalog.externs:
        sym = _sys_symbol(node)
        params = ", ".join(f"p{i} {WASM_TO_GO[w]}" for i, w in enumerate(node.wasm_params))
        ret = f" {WASM_TO_GO[node.wasm_result]}" if node.wasm_result else ""
        sys_lines.append(f"//go:wasmimport wasdon.v1 {node.name}")
        sys_lines.append(f"func {sym}({params}){ret}")
        sys_lines.append("")
    write(out / "sys" / "sys.go", "\n".join(sys_lines))

    # 2. Layer 2: bindings/udon/types.go (handle types + core helpers)
    # Track which handle types already define an instance method named "IsValid".
    owners_with_is_valid = set()
    for owner, nodes in catalog.by_owner.items():
        mmap = member_maps[owner]
        for node in nodes:
            if _is_instance_method(node, catalog) and mmap[node.member_name] == "IsValid":
                owners_with_is_valid.add(owner)

    type_lines = [
        "// Code generated by wasdon Go language pack. DO NOT EDIT.",
        f"// Udon Worlds SDK {catalog.sdk_version} handle types.",
        "package udon",
        "",
        'import "wasdon/bindings/sys"',
        "",
        "//go:inline",
        "func boolToI32(b bool) int32 {",
        "\tif b {",
        "\t\treturn 1",
        "\t}",
        "\treturn 0",
        "}",
        "",
        "// Cast performs an unchecked cast between any two Udon handle types.",
        "//go:inline",
        "func Cast[To ~int32, From ~int32](h From) To {",
        "\treturn To(h)",
        "}",
        "",
        "// FromRaw wraps a raw i32 handle slot index into a typed Udon handle.",
        "//go:inline",
        "func FromRaw[T ~int32](raw int32) T {",
        "\treturn T(raw)",
        "}",
        "",
        "// IsValidHandle checks whether an Udon handle refers to a non-null, non-destroyed object.",
        "//go:inline",
        "func IsValidHandle[T ~int32](h T) bool {",
        "\treturn sys.VRCSDKBaseUtilities_IsValid__SystemObject__SystemBoolean(int32(h)) != 0",
        "}",
        "",
    ]
    for t in catalog.types:
        if not t.is_handle:
            continue
        go_t = _type_go_name(t)
        type_lines.append(f"// {go_t} is an opaque Udon handle to {t.name}.")
        type_lines.append(f"type {go_t} int32")
        type_lines.append("")
        type_lines.append("//go:inline")
        type_lines.append(f"func (h {go_t}) Raw() int32 {{ return int32(h) }}")
        type_lines.append("")
        type_lines.append("//go:inline")
        type_lines.append(f"func (h {go_t}) AsObject() SystemObject {{ return SystemObject(h) }}")
        type_lines.append("")
        if t.name not in owners_with_is_valid:
            type_lines.append("//go:inline")
            type_lines.append(
                f"func (h {go_t}) IsValid() bool {{ return sys.VRCSDKBaseUtilities_IsValid__SystemObject__SystemBoolean(int32(h)) != 0 }}"
            )
            type_lines.append("")
    write(out / "udon" / "types.go", "\n".join(type_lines))

    # 3. Layer 2: bindings/udon/typed_<bucket>.go (split by first letter of owner prefix)
    buckets = {}
    for owner in sorted(catalog.by_owner):
        nodes = catalog.by_owner[owner]
        pfx = prefixes[owner]
        key = pfx[0].lower() if pfx[0].isalpha() else "other"
        lines = buckets.setdefault(key, [
            "// Code generated by wasdon Go language pack. DO NOT EDIT.",
            f"// Udon Worlds SDK {catalog.sdk_version} typed extern wrappers ({key}).",
            "package udon",
            "",
            'import "wasdon/bindings/sys"',
            "",
        ])
        mmap = member_maps[owner]
        for node in nodes:
            sym = _sys_symbol(node)
            mname = mmap[node.member_name]
            is_inst = _is_instance_method(node, catalog)

            if is_inst:
                recv_type = _type_go_name(catalog.type(node.owner))
                arg_ports = node.arguments
                params_str = ", ".join(
                    f"p{i} {_port_go_type(p, catalog)}" for i, p in enumerate(arg_ports)
                )
                raw_args = ["int32(h)"] + [
                    _to_raw_expr(f"p{i}", p) for i, p in enumerate(arg_ports)
                ]
                sig = f"func (h {recv_type}) {mname}({params_str})"
            else:
                arg_ports = node.params
                params_str = ", ".join(
                    f"p{i} {_port_go_type(p, catalog)}" for i, p in enumerate(arg_ports)
                )
                raw_args = [_to_raw_expr(f"p{i}", p) for i, p in enumerate(arg_ports)]
                sig = f"func {pfx}_{mname}({params_str})"

            call = f"sys.{sym}({', '.join(raw_args)})"
            if node.result is not None:
                ret_t = _port_go_type(node.result, catalog)
                body = f"return {_from_raw_expr(call, node.result, catalog)}"
                lines.append("//go:inline")
                lines.append(f"{sig} {ret_t} {{ {body} }}")
            else:
                lines.append("//go:inline")
                lines.append(f"{sig} {{ {call} }}")
            lines.append("")

    for key, lines in sorted(buckets.items()):
        write(out / "udon" / f"typed_{key}.go", "\n".join(lines))


def describe(node, catalog):
    prefixes, member_maps = _build_layout(catalog)
    owner = node.owner
    pfx = prefixes[owner]
    mname = member_maps[owner][node.member_name]
    is_inst = _is_instance_method(node, catalog)

    def _param_name(p, i):
        n = sanitize(p.name) if p.name else ""
        if not n or n in KEYWORDS:
            return f"p{i}"
        return n

    if is_inst:
        recv_type = _type_go_name(catalog.type(owner))
        params_str = ", ".join(
            f"{_param_name(p, i)} {_port_go_type(p, catalog)}"
            for i, p in enumerate(node.arguments)
        )
        sig = f"func (h {recv_type}) {mname}({params_str})"
    else:
        params_str = ", ".join(
            f"{_param_name(p, i)} {_port_go_type(p, catalog)}"
            for i, p in enumerate(node.params)
        )
        sig = f"func udon.{pfx}_{mname}({params_str})"

    if node.result is not None:
        return f"{sig} {_port_go_type(node.result, catalog)}"
    return sig


def probe(catalog, project):
    project = Path(project)
    # Remove existing .go files in project root so only the probe is compiled.
    for go_file in project.glob("*.go"):
        go_file.unlink()

    write(
        project / "go.mod",
        "module wasdonproject\n\ngo 1.24\n\nrequire wasdon/bindings v0.0.0\n\nreplace wasdon/bindings => ./bindings\n",
    )

    zero_for = {"i32": "0", "i64": "0", "f32": "0.0", "f64": "0.0"}
    lines = [
        "package main",
        "",
        'import "wasdon/bindings/sys"',
        "",
        "//export _start",
        "func _start() {}",
        "",
    ]
    chunk_size = 64
    externs = catalog.externs
    for idx in range(0, len(externs), chunk_size):
        chunk = externs[idx : idx + chunk_size]
        fn_name = f"Probe{idx // chunk_size}"
        lines.append(f"//export {fn_name}")
        lines.append(f"func {fn_name}() {{")
        for node in chunk:
            sym = _sys_symbol(node)
            args = ", ".join(zero_for[w] for w in node.wasm_params)
            if node.wasm_result:
                lines.append(f"\t_ = sys.{sym}({args})")
            else:
                lines.append(f"\tsys.{sym}({args})")
        lines.append("}")
        lines.append("")
    lines.append("func main() {}")
    lines.append("")
    write(project / "main.go", "\n".join(lines))
