"""Generate Swift Layer 1 (raw -sys) and Layer 2 (typed) bindings from the Udon node catalog."""
from pathlib import Path
from wasdon_pack import escape, lower_camel, sanitize, unique, write

# Swift reserved keywords + UdonHandle protocol members that generated members must not shadow.
SWIFT_KEYWORDS = {
    "Any", "Protocol", "Self", "Type", "as", "associatedtype", "break", "case",
    "catch", "class", "continue", "default", "defer", "deinit", "do", "else",
    "enum", "extension", "fallthrough", "false", "fileprivate", "for", "func",
    "guard", "if", "import", "in", "infix", "init", "inout", "internal", "is",
    "let", "nil", "open", "operator", "postfix", "prefix", "private", "protocol",
    "public", "repeat", "rethrows", "return", "self", "static", "struct",
    "subscript", "super", "switch", "throw", "throws", "true", "try", "typealias",
    "var", "where", "while", "_",
}

MEMBER_RESERVED = SWIFT_KEYWORDS | {"rawHandle", "asObject", "cast", "isValid"}

# Swift stdlib top-level type names we must not shadow with a handle type.
STDLIB_TYPE_NAMES = {
    "Any", "Array", "Bool", "Character", "Double", "Duration", "Error", "Float",
    "Int", "Int16", "Int32", "Int64", "Int8", "Never", "Optional", "Range",
    "Result", "Self", "Set", "StaticString", "String", "Type", "UInt", "UInt16",
    "UInt32", "UInt64", "UInt8", "Unicode", "Void",
}

WASM_TO_SWIFT = {
    "i32": "Int32",
    "i64": "Int64",
    "f32": "Float",
    "f64": "Double",
}

# Exact scalar mapping for ports with passing == "value".
SCALAR_SWIFT_TYPES = {
    "SystemBoolean": "Bool",
    "SystemByte": "Int32",
    "SystemSByte": "Int32",
    "SystemInt16": "Int32",
    "SystemUInt16": "Int32",
    "SystemChar": "Int32",
    "SystemInt32": "Int32",
    "SystemUInt32": "UInt32",
    "SystemInt64": "Int64",
    "SystemUInt64": "UInt64",
    "SystemSingle": "Float",
    "SystemDouble": "Double",
}

# Namespace prefixes to strip for static-only owner types (not in catalog.types).
_STATIC_OWNER_PREFIXES = (
    "VRCSDK3UdonNetworkCalling",
    "VRCSDK3StringLoading",
    "VRCSDK3Components",
    "VRCSDK3Persistence",
    "VRCSDK3Rendering",
    "VRCSDK3Data",
    "VRCSDKBase",
    "VRCSDK3",
    "VRCEconomy",
    "UnityEngineUI",
    "UnityEngineAI",
    "UnityEngine",
    "System",
)


def _swift_handle_name(t):
    """Nominal Swift struct name for a handle Type."""
    if t.short in STDLIB_TYPE_NAMES or t.short in SWIFT_KEYWORDS:
        return escape(sanitize(t.name), SWIFT_KEYWORDS)
    return escape(sanitize(t.short), SWIFT_KEYWORDS)


def _build_type_maps(catalog):
    """Build deterministic maps for handle types and owner container names."""
    handle_names = {}
    used_names = set(STDLIB_TYPE_NAMES) | set(SWIFT_KEYWORDS) | {"UdonHandle", "Cell"}
    for t in catalog.types:
        if t.is_handle:
            name = _swift_handle_name(t)
            if name in used_names:
                name = escape(sanitize(t.name), SWIFT_KEYWORDS)
            used_names.add(name)
            handle_names[t.name] = name

    owner_names = {}
    for owner in sorted(catalog.by_owner.keys()):
        t = catalog.type(owner)
        if t is not None and t.is_handle:
            owner_names[owner] = handle_names[owner]
        elif t is not None:
            # Scalar owner -> <Short>Ops
            cand = escape(sanitize(t.short + "Ops"), SWIFT_KEYWORDS)
            if cand in used_names:
                cand = escape(sanitize(t.name + "Ops"), SWIFT_KEYWORDS)
            used_names.add(cand)
            owner_names[owner] = cand
        else:
            # Static-only owner not in catalog.types
            short = owner
            for pref in _STATIC_OWNER_PREFIXES:
                if owner.startswith(pref) and len(owner) > len(pref):
                    short = owner[len(pref):]
                    break
            cand = escape(sanitize(short), SWIFT_KEYWORDS)
            if cand in used_names:
                cand = escape(sanitize(owner), SWIFT_KEYWORDS)
            used_names.add(cand)
            owner_names[owner] = cand

    return handle_names, owner_names


def _raw_func_name(node):
    return escape(sanitize(node.symbol), SWIFT_KEYWORDS)


def _swift_type_for_port(port, catalog, handle_names):
    if port.role == "generic":
        return handle_names.get("SystemType", "SystemType")
    if port.passing == "value":
        return SCALAR_SWIFT_TYPES.get(port.type, WASM_TO_SWIFT[port.wasm])
    if port.passing == "cell":
        if port.type in SCALAR_SWIFT_TYPES:
            elem = SCALAR_SWIFT_TYPES[port.type]
        else:
            ht = catalog.handle_type(port.type)
            elem = handle_names[ht.name] if ht is not None else handle_names.get("SystemObject", "SystemObject")
        return f"Cell<{elem}>"
    # handle
    ht = catalog.handle_type(port.type)
    if ht is not None:
        return handle_names[ht.name]
    return handle_names.get("SystemObject", "SystemObject")


def _to_raw_expr(var, port):
    if port.role == "generic" or port.passing in ("handle", "cell"):
        return f"{var}.rawHandle"
    if port.type == "SystemBoolean":
        return f"({var} ? Int32(1) : Int32(0))"
    if port.type == "SystemUInt32":
        return f"Int32(bitPattern: {var})"
    if port.type == "SystemUInt64":
        return f"Int64(bitPattern: {var})"
    return var


def _from_raw_expr(expr, port, catalog, handle_names):
    if port.passing == "value":
        if port.type == "SystemBoolean":
            return f"({expr} != 0)"
        if port.type == "SystemUInt32":
            return f"UInt32(bitPattern: {expr})"
        if port.type == "SystemUInt64":
            return f"UInt64(bitPattern: {expr})"
        return expr
    ret_ty = _swift_type_for_port(port, catalog, handle_names)
    return f"{ret_ty}(rawHandle: {expr})"


def _param_names(ports):
    used = set()
    names = []
    for i, p in enumerate(ports):
        base = sanitize(p.name) if p.name else f"p{i}"
        if not base or base == "_":
            base = f"p{i}"
        base = escape(base, SWIFT_KEYWORDS)
        cand = base
        k = 1
        while cand in used:
            cand = f"{base}{k}"
            k += 1
        used.add(cand)
        names.append(cand)
    return names


def _owner_member_names(nodes):
    return unique([n.member_name for n in nodes], lower_camel, MEMBER_RESERVED)


def _format_member_signature(node, method_name, catalog, handle_names, is_scalar_owner):
    """Return (decl_prefix, params_list, ret_str, arg_names)."""
    if is_scalar_owner:
        # Scalar owner: all members are static funcs; receiver (if any) is first parameter.
        ports = node.params
        is_static = True
    else:
        ports = node.arguments
        is_static = node.static

    pnames = _param_names(ports)
    params_list = [
        f"_ {pname}: {_swift_type_for_port(p, catalog, handle_names)}"
        for pname, p in zip(pnames, ports)
    ]
    ret_str = ""
    if node.result is not None:
        ret_str = f" -> {_swift_type_for_port(node.result, catalog, handle_names)}"
    static_kw = "static " if is_static else ""
    return f"{static_kw}func {method_name}({', '.join(params_list)}){ret_str}", ports, pnames


def generate(catalog, out):
    out = Path(out)
    handle_names, owner_names = _build_type_maps(catalog)

    # ------------------------------------------------------------------
    # Layer 1: UdonSys.swift (all 33,291 raw imports + udon.static string copy)
    # ------------------------------------------------------------------
    sys_lines = [
        "// Generated by Wasdon Swift language pack — Layer 1 (raw -sys).",
        f"// VRChat Worlds SDK {catalog.sdk_version} ({len(catalog.externs)} externs).",
        "// Do not edit by hand.",
        "",
        '@_extern(c)',
        '@_extern(wasm, module: "udon.static", name: "SystemString.__Copy__SystemString__SystemString")',
        "func udonStaticStringCopy(_ ptr: Int32, _ len: Int32) -> Int32",
        "",
    ]
    for node in catalog.externs:
        sym = _raw_func_name(node)
        params = ", ".join(f"_ p{i}: {WASM_TO_SWIFT[w]}" for i, w in enumerate(node.wasm_params))
        ret = f" -> {WASM_TO_SWIFT[node.wasm_result]}" if node.wasm_result else ""
        sys_lines.append("@_extern(c)")
        sys_lines.append(f'@_extern(wasm, module: "wasdon.v1", name: "{node.name}")')
        sys_lines.append(f"func {sym}({params}){ret}")
    write(out / "UdonSys.swift", "\n".join(sys_lines) + "\n")

    # ------------------------------------------------------------------
    # Layer 2a: UdonTypes.swift (UdonHandle protocol, Cell<T>, all handle structs)
    # ------------------------------------------------------------------
    sys_obj = handle_names.get("SystemObject", "SystemObject")
    is_valid_sym = "VRCSDKBaseUtilities_IsValid__SystemObject__SystemBoolean"
    types_lines = [
        "// Generated by Wasdon Swift language pack — Layer 2 handle types.",
        f"// VRChat Worlds SDK {catalog.sdk_version}.",
        "",
        "protocol UdonHandle {",
        "    var rawHandle: Int32 { get }",
        "    init(rawHandle: Int32)",
        "}",
        "",
        "extension UdonHandle {",
        "    @inline(__always)",
        f"    func asObject() -> {sys_obj} {{",
        f"        {sys_obj}(rawHandle: rawHandle)",
        "    }",
        "",
        "    @inline(__always)",
        "    func cast<T: UdonHandle>(to _: T.Type = T.self) -> T {",
        "        T(rawHandle: rawHandle)",
        "    }",
        "",
        "    @inline(__always)",
        "    var isValid: Bool {",
        f"        {is_valid_sym}(rawHandle) != 0",
        "    }",
        "}",
        "",
        "/// Handle to a one-element Udon array used for C# ref/out parameters.",
        "struct Cell<Element>: UdonHandle {",
        "    let rawHandle: Int32",
        "    @inline(__always) init(rawHandle: Int32) { self.rawHandle = rawHandle }",
        "}",
        "",
    ]

    for t in catalog.types:
        if t.is_handle:
            sname = handle_names[t.name]
            types_lines.append(f"struct {sname}: UdonHandle {{")
            types_lines.append("    let rawHandle: Int32")
            types_lines.append("    @inline(__always) init(rawHandle: Int32) { self.rawHandle = rawHandle }")
            types_lines.append("}")

    # Static-only / non-Type_ owners (may still have Object instance methods) -> handle structs;
    # scalar-ops owners -> namespace enums.
    types_lines.append("")
    for owner in sorted(catalog.by_owner.keys()):
        t = catalog.type(owner)
        if t is None:
            oname = owner_names[owner]
            types_lines.append(f"struct {oname}: UdonHandle {{")
            types_lines.append("    let rawHandle: Int32")
            types_lines.append("    @inline(__always) init(rawHandle: Int32) { self.rawHandle = rawHandle }")
            types_lines.append("}")
        elif not t.is_handle:
            oname = owner_names[owner]
            types_lines.append(f"enum {oname} {{}}")

    write(out / "UdonTypes.swift", "\n".join(types_lines) + "\n")

    # ------------------------------------------------------------------
    # Layer 2b: UdonMembers_*.swift (split into buckets for fast compilation)
    # ------------------------------------------------------------------
    buckets = {}
    for owner in sorted(catalog.by_owner.keys()):
        key = owner[0].upper() if owner else "X"
        if not ("A" <= key <= "Z"):
            key = "Other"
        buckets.setdefault(key, []).append(owner)

    for key, owners in sorted(buckets.items()):
        lines = [
            f"// Generated by Wasdon Swift language pack — Layer 2 members ({key}).",
            "",
        ]
        for owner in owners:
            nodes = catalog.by_owner[owner]
            t = catalog.type(owner)
            is_scalar_owner = t is not None and not t.is_handle
            oname = owner_names[owner]
            mnames = _owner_member_names(nodes)
            lines.append(f"extension {oname} {{")
            for node in nodes:
                mname = mnames[node.member_name]
                sig, ports, pnames = _format_member_signature(
                    node, mname, catalog, handle_names, is_scalar_owner
                )
                sym = _raw_func_name(node)
                call_args = []
                if not is_scalar_owner and not node.static:
                    call_args.append("rawHandle")
                for pname, p in zip(pnames, ports):
                    call_args.append(_to_raw_expr(pname, p))
                call_expr = f"{sym}({', '.join(call_args)})"
                if node.result is not None:
                    body = f"return {_from_raw_expr(call_expr, node.result, catalog, handle_names)}"
                else:
                    body = call_expr
                lines.append(f"    @inline(__always) {sig} {{ {body} }}")
            lines.append("}")
        write(out / f"UdonMembers_{key}.swift", "\n".join(lines) + "\n")


def describe(node, catalog):
    handle_names, owner_names = _build_type_maps(catalog)
    owner_nodes = catalog.by_owner.get(node.owner, [node])
    mnames = _owner_member_names(owner_nodes)
    mname = mnames.get(node.member_name, escape(sanitize(lower_camel(node.member_name)), MEMBER_RESERVED))
    t = catalog.type(node.owner)
    is_scalar_owner = t is not None and not t.is_handle
    oname = owner_names.get(node.owner, sanitize(node.owner))
    if is_scalar_owner:
        ports = node.params
        prefix = f"static func {oname}.{mname}"
    else:
        ports = node.arguments
        prefix = f"{'static ' if node.static else ''}func {oname}.{mname}"
    pnames = _param_names(ports)
    params_str = ", ".join(
        f"_ {pname}: {_swift_type_for_port(p, catalog, handle_names)}"
        for pname, p in zip(pnames, ports)
    )
    ret_str = f" -> {_swift_type_for_port(node.result, catalog, handle_names)}" if node.result else ""
    return f"{prefix}({params_str}){ret_str}"


def probe(catalog, project):
    project = Path(project)
    # Remove any existing .swift files in project root (leave bindings/ intact)
    bindings_dir = project / "bindings"
    for p in list(project.rglob("*.swift")):
        if bindings_dir not in p.parents:
            p.unlink()

    chunk_size = 64
    lines = [
        "// Generated probe program for Wasdon coverage verification.",
        "",
        '@_expose(wasm, "_start")',
        '@_cdecl("_start")',
        "public func _start() {}",
        "",
    ]

    for chunk_idx in range(0, len(catalog.externs), chunk_size):
        fn_idx = chunk_idx // chunk_size
        chunk = catalog.externs[chunk_idx : chunk_idx + chunk_size]
        lines.append(f'@_expose(wasm, "Probe{fn_idx}")')
        lines.append(f'@_cdecl("Probe{fn_idx}")')
        lines.append(f"public func Probe{fn_idx}() {{")
        for node in chunk:
            sym = _raw_func_name(node)
            args = ", ".join(
                "0.0" if w in ("f32", "f64") else "0"
                for w in node.wasm_params
            )
            if node.wasm_result is not None:
                lines.append(f"    _ = {sym}({args})")
            else:
                lines.append(f"    {sym}({args})")
        lines.append("}")
        lines.append("")

    write(project / "Main.swift", "\n".join(lines) + "\n")
