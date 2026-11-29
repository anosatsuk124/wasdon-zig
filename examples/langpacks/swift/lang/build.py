"""Compile a Swift project to WebAssembly for Wasdon (Embedded Swift, wasm32).

When `project/wasdon.meta.json` is present, this build step also generates
`UdonFields.swift` inside `out` so every declared Udon variable is exposed as
a zero-cost typed static property on `enum Fields` without manual `@_extern`
boilerplate.
"""
import json
from pathlib import Path
import re

from wasdon_pack import Build, escape, run, sanitize, write
from .bindings import SWIFT_KEYWORDS
from .toolchain import find_toolchain

_KNOWN_FIELD_TYPES = {
    "bool": ("Bool", "Int32", "({expr} != 0)", "({val} ? Int32(1) : Int32(0))"),
    "SystemBoolean": ("Bool", "Int32", "({expr} != 0)", "({val} ? Int32(1) : Int32(0))"),
    "int": ("Int32", "Int32", "{expr}", "{val}"),
    "SystemInt32": ("Int32", "Int32", "{expr}", "{val}"),
    "uint": ("UInt32", "Int32", "UInt32(bitPattern: {expr})", "Int32(bitPattern: {val})"),
    "SystemUInt32": ("UInt32", "Int32", "UInt32(bitPattern: {expr})", "Int32(bitPattern: {val})"),
    "float": ("Float", "Float", "{expr}", "{val}"),
    "SystemSingle": ("Float", "Float", "{expr}", "{val}"),
    "SystemInt64": ("Int64", "Int64", "{expr}", "{val}"),
    "SystemUInt64": ("UInt64", "Int64", "UInt64(bitPattern: {expr})", "Int64(bitPattern: {val})"),
    "SystemDouble": ("Double", "Double", "{expr}", "{val}"),
    "string": ("SystemString", "Int32", "SystemString(rawHandle: {expr})", "{val}.rawHandle"),
    "SystemString": ("SystemString", "Int32", "SystemString(rawHandle: {expr})", "{val}.rawHandle"),
    "object": ("SystemObject", "Int32", "SystemObject(rawHandle: {expr})", "{val}.rawHandle"),
    "SystemObject": ("SystemObject", "Int32", "SystemObject(rawHandle: {expr})", "{val}.rawHandle"),
    "gameobject": ("GameObject", "Int32", "GameObject(rawHandle: {expr})", "{val}.rawHandle"),
    "UnityEngineGameObject": ("GameObject", "Int32", "GameObject(rawHandle: {expr})", "{val}.rawHandle"),
    "transform": ("Transform", "Int32", "Transform(rawHandle: {expr})", "{val}.rawHandle"),
    "UnityEngineTransform": ("Transform", "Int32", "Transform(rawHandle: {expr})", "{val}.rawHandle"),
    "udonBehaviour": ("UdonBehaviour", "Int32", "UdonBehaviour(rawHandle: {expr})", "{val}.rawHandle"),
    "VRCUdonUdonBehaviour": ("UdonBehaviour", "Int32", "UdonBehaviour(rawHandle: {expr})", "{val}.rawHandle"),
    "VRCUdonCommonInterfacesIUdonEventReceiver": ("UdonBehaviour", "Int32", "UdonBehaviour(rawHandle: {expr})", "{val}.rawHandle"),
    "SystemByteArray": ("ByteArray", "Int32", "ByteArray(rawHandle: {expr})", "{val}.rawHandle"),
    "VRCSDKBaseVRCPlayerApi": ("VRCPlayerApi", "Int32", "VRCPlayerApi(rawHandle: {expr})", "{val}.rawHandle"),
}

_HANDLE_STRUCT_RE = re.compile(r"^struct ([A-Za-z_][A-Za-z0-9_]*): UdonHandle \{", re.M)
_STRIP_PREFIXES = (
    "VRCSDK3Components",
    "VRCSDKBase",
    "VRCSDK3",
    "UnityEngineUI",
    "UnityEngine",
    "TMPro",
    "System",
)


def _known_handle_structs(bindings_dir):
    types_file = bindings_dir / "UdonTypes.swift"
    if not types_file.is_file():
        return set()
    return set(_HANDLE_STRUCT_RE.findall(types_file.read_text(encoding="utf-8")))


def _resolve_field_type(ftype, handle_structs):
    if ftype in _KNOWN_FIELD_TYPES:
        return _KNOWN_FIELD_TYPES[ftype]
    if ftype in handle_structs:
        return (ftype, "Int32", f"{ftype}(rawHandle: {{expr}})", "{val}.rawHandle")
    for pref in _STRIP_PREFIXES:
        if ftype.startswith(pref) and len(ftype) > len(pref):
            short = ftype[len(pref):]
            if short in handle_structs:
                return (short, "Int32", f"{short}(rawHandle: {{expr}})", "{val}.rawHandle")
    return ("SystemObject", "Int32", "SystemObject(rawHandle: {expr})", "{val}.rawHandle")


def _generate_fields_swift(meta_path, bindings_dir, out):
    """Generate `UdonFields.swift` with typed `Fields.<name>` accessors from `wasdon.meta.json`."""
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    fields = meta.get("fields") or {}
    if not fields:
        return None

    handle_structs = _known_handle_structs(bindings_dir)
    extern_lines = [
        "// Generated from wasdon.meta.json by Wasdon Swift build.",
        "",
    ]
    prop_lines = ["enum Fields {"]

    for key, spec in fields.items():
        source = spec.get("source") or {}
        if source.get("kind") != "import":
            continue
        module = source.get("module", "wasdon.field")
        getter_import = source["name"]
        setter_import = source.get("setter")
        ftype = spec.get("type", "object")
        swift_ty, raw_ty, from_raw_fmt, to_raw_fmt = _resolve_field_type(ftype, handle_structs)

        safe_key = sanitize(key)
        prop_name = escape(safe_key, SWIFT_KEYWORDS)
        get_fn = f"_wasdon_field_get_{safe_key}"
        extern_lines.append("@_extern(c)")
        extern_lines.append(f'@_extern(wasm, module: "{module}", name: "{getter_import}")')
        extern_lines.append(f"func {get_fn}() -> {raw_ty}")

        get_body = from_raw_fmt.format(expr=f"{get_fn}()")
        if setter_import:
            set_fn = f"_wasdon_field_set_{safe_key}"
            extern_lines.append("@_extern(c)")
            extern_lines.append(f'@_extern(wasm, module: "{module}", name: "{setter_import}")')
            extern_lines.append(f"func {set_fn}(_ value: {raw_ty})")
            set_expr = to_raw_fmt.format(val="newValue")
            prop_lines.append(f"    @inline(__always)")
            prop_lines.append(f"    static var {prop_name}: {swift_ty} {{")
            prop_lines.append(f"        get {{ {get_body} }}")
            prop_lines.append(f"        set {{ {set_fn}({set_expr}) }}")
            prop_lines.append("    }")
        else:
            prop_lines.append(f"    @inline(__always)")
            prop_lines.append(f"    static var {prop_name}: {swift_ty} {{")
            prop_lines.append(f"        {get_body}")
            prop_lines.append("    }")

    prop_lines.append("}")
    dest = out / "UdonFields.swift"
    write(dest, "\n".join(extern_lines + [""] + prop_lines) + "\n")
    return dest


def _collect_swift_files(root):
    """Collect .swift files under `root`, sorted deterministically."""
    if not root.is_dir():
        return []
    return sorted(
        p for p in root.rglob("*.swift")
        if not any(part.startswith(".") or part == "build" for part in p.relative_to(root).parts)
    )


def build(project, out, pack):
    found = find_toolchain()
    if found is None:
        raise RuntimeError(
            "Swift wasm32 toolchain not found. Run `wasdon language setup swift` first."
        )
    swiftc, wasm_ld, _version = found

    bindings_dir = project / "bindings"
    bindings_files = _collect_swift_files(bindings_dir)
    project_files = [
        p for p in _collect_swift_files(project)
        if bindings_dir not in p.parents
    ]
    if not project_files:
        raise RuntimeError(f"No .swift source files found in {project}")

    generated_files = []
    meta_path = project / "wasdon.meta.json"
    if meta_path.is_file():
        fields_swift = _generate_fields_swift(meta_path, bindings_dir, out)
        if fields_swift is not None:
            generated_files.append(fields_swift)

    all_files = project_files + generated_files + bindings_files
    obj_path = out / "program.o"
    wasm_path = out / "program.wasm"

    swiftc_cmd = [
        swiftc,
        "-target", "wasm32-unknown-none-wasm",
        "-enable-experimental-feature", "Embedded",
        "-enable-experimental-feature", "Extern",
        "-wmo",
        "-O",
        "-parse-as-library",
        "-module-name", "WasdonProgram",
        "-Xfrontend", "-disable-stack-protector",
        "-Xcc", "-mcpu=mvp",
        "-Xcc", "-mbulk-memory",
        "-Xcc", "-msign-ext",
        "-Xcc", "-mnontrapping-fptoint",
        "-c",
        "-o", str(obj_path),
        *[str(p) for p in all_files],
    ]
    run(swiftc_cmd, cwd=project)

    ld_cmd = [
        wasm_ld,
        "--no-entry",
        "--gc-sections",
        "-o", str(wasm_path),
        str(obj_path),
    ]
    run(ld_cmd, cwd=project)

    return Build("program.wasm")
