"""The Worlds SDK node catalog with the names a binding generator needs.

`wasdon-zig node-catalog` lists every node with its VM-ordered ports. This
module adds, without changing those fields, what every language generator
would otherwise derive on its own: the declaring type, the member kind,
property names, an identifier that is unique among a type's overloads, a
globally unique raw symbol, and per-type and per-event summaries.
"""
from functools import lru_cache
import json
import re
import subprocess

from registry import PackError

# Longest prefix first. A short name is only offered when it is unique.
NAMESPACES = (
    "UnityEngineUIExtensions", "UnityEngineUI", "UnityEngineAI", "UnityEngineRendering",
    "UnityEngineAnimations", "UnityEngineEvents", "UnityEngineTilemaps", "UnityEngineVideo",
    "UnityEngineSceneManagement", "UnityEngineExperimentalRendering", "UnityEngineExperimental",
    "UnityEngineXR", "UnityEngineParticleSystemJobs", "UnityEngine",
    "SystemCollectionsGeneric", "SystemCollections", "SystemTextRegularExpressions",
    "SystemText", "SystemGlobalization", "SystemDiagnostics", "SystemIO", "System",
    "VRCSDK3ComponentsVideo", "VRCSDK3Components", "VRCSDK3VideoComponentsBase",
    "VRCSDK3VideoComponentsAVPro", "VRCSDK3VideoComponents", "VRCSDK3Video",
    "VRCSDK3DataTypes", "VRCSDK3Data", "VRCSDK3Image", "VRCSDK3StringLoading",
    "VRCSDK3Rendering", "VRCSDK3Persistence", "VRCSDK3Platform", "VRCSDK3Midi",
    "VRCSDK3Network", "VRCSDK3Dynamics", "VRCSDK3", "VRCSDKBase",
    "VRCUdonCommonInterfaces", "VRCUdonCommonEnums", "VRCUdonCommon", "VRCUdon",
    "VRCEconomy", "VRCDynamics", "VRCSDK", "VRC",
    "TMPro", "Cinemachine",
)
SCALARS = {
    "SystemInt32": ("i32", "value"), "SystemInt64": ("i64", "value"),
    "SystemSingle": ("f32", "value"), "SystemDouble": ("f64", "value"),
    "SystemBoolean": ("i32", "value"), "SystemUInt32": ("i32", "value"),
    "SystemUInt64": ("i64", "value"), "SystemByte": ("i32", "value"),
    "SystemSByte": ("i32", "value"), "SystemInt16": ("i32", "value"),
    "SystemUInt16": ("i32", "value"), "SystemChar": ("i32", "value"),
}
TYPE_PARAMETERS = {"T", "TArray", "T[]", "IEnumerableT", "ListT"}
IDENT = re.compile(r"[^0-9A-Za-z_]")


def split_extern(name):
    """`Owner.__method__args__ret` -> (owner, method, args, ret)."""
    owner, body = name.split(".__", 1)
    method, _, tail = body.partition("__")
    args, sep, ret = tail.rpartition("__")
    if not sep:
        args, ret = "", tail
    return owner, method, args, ret


def lower_first(text):
    return text[:1].lower() + text[1:]


def strip_namespace(name):
    for ns in NAMESPACES:
        rest = name[len(ns):]
        if name.startswith(ns) and rest[:1].isupper():
            return rest
    return name


def short_names(types):
    """Namespace-free names where they are unambiguous, else the full name."""
    proposals = {}
    for t in types:
        proposals.setdefault(strip_namespace(t), []).append(t)
    full = set(types)
    result = {}
    for short, owners in proposals.items():
        for t in owners:
            unique = len(owners) == 1 and (short == t or short not in full)
            result[t] = short if unique else t
    return result


# ------------------------------------------------------------ naming styles
WORD = re.compile(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+")


def words(name):
    """GetComponentInChildren -> [get, component, in, children]; UTF8String -> [utf8, string]."""
    parts = []
    for chunk in re.split(r"_+", name):
        found = WORD.findall(chunk)
        # Keep digits with the word before them (Vector3, UTF8, Int32).
        merged = []
        for w in found:
            if w.isdigit() and merged:
                merged[-1] += w
            else:
                merged.append(w)
        parts += [w.lower() for w in merged]
    return parts or [name.lower()]


def styles(name, pascal=None):
    w = words(name)
    return {"snake": "_".join(w), "camel": w[0] + "".join(x.capitalize() for x in w[1:]),
            "pascal": pascal or "".join(x[:1].upper() + x[1:] for x in re.split(r"_+", name) if x)}


def short_port_type(port, shorts):
    t = port["type"]
    base = shorts.get(t, t)
    base = base[len("System"):] if base.startswith("System") and base[6:7].isupper() else base
    return base + ("Ref" if port["passing"] == "cell" else "")


def add_names(nodes, shorts):
    """Per-extern names for every naming convention (see docs/language-packs.md).

    plain:  the member's own name in snake/camel/Pascal form; overloads share
            it, so it suits languages that overload on parameter types.
    unique: plain for the primary overload (fewest, simplest parameters) and
            plain + parameter type names for the others, unique within the
            owner type in every style; for languages without overloading.
    """
    groups = {}
    for n in nodes:
        if n["kind"] != "extern":
            continue
        base = n.get("property") or n["method"]
        if n["member"] in ("getter", "setter"):
            base = n["method"][:4] + base          # get_x / set_x stay distinct from a method x
        groups.setdefault((n["owner"], base), []).append(n)
    owners = {}
    for (owner, base), group in groups.items():
        args_of = {id(n): [p for p in n["ports"] if p["role"] in ("argument", "generic")] for n in group}

        def complexity(n):
            args = args_of[id(n)]
            return (len(args), n["generic"], sum(len(short_port_type(p, shorts)) for p in args), n["name"])
        primary = min(group, key=complexity)
        for n in group:
            args = args_of[id(n)]
            plain = styles(base)
            if n is primary:
                unique = plain
            else:
                suffix = "Generic" if n["generic"] else ""
                types = "".join(short_port_type(p, shorts) for p in args if p["role"] == "argument")
                suffix = (suffix + types) or "Void"
                unique = styles(f"{base}_{suffix}", pascal=plain["pascal"] + suffix)
            params = ", ".join(f"{short_port_type(p, shorts)} {p['name'] or f'arg{i}'}" for i, p in enumerate(args))
            result = n.get("result")
            sig = (f"{shorts.get(owner, owner)}.{n.get('property') or n['method']}({params})"
                   + (f" -> {short_port_type(result, shorts)}" if result else "")
                   + (" [static]" if n["static"] else ""))
            n["names"] = {"base": base, "overloads": len(group), "primary": n is primary,
                          "plain": plain, "unique": unique, "signature": sig}
            owners.setdefault(owner, []).append(n)
    # A getter get_Length and a method GetLength(dim) meet as get_length: keep the
    # first (catalog order, so properties win over later methods) and extend the rest.
    for owner, members in owners.items():
        taken = set()
        for n in sorted(members, key=lambda n: (not n["names"]["primary"], n["member"] not in ("getter", "setter"), n["name"])):
            u = n["names"]["unique"]
            if u["snake"] in taken or u["camel"].lower() in taken:
                result = n.get("result")
                extra = (short_port_type(result, shorts) if result else "Void")
                args = "".join(short_port_type(p, shorts) for p in n["ports"] if p["role"] == "argument") or "Void"
                tail = args
                u = styles(f"{n['names']['base']}_{tail}", pascal=n["names"]["plain"]["pascal"] + tail)
                if u["snake"] in taken:
                    tail = args + "To" + extra
                    u = styles(f"{n['names']['base']}_{tail}", pascal=n["names"]["plain"]["pascal"] + tail)
                i = 2
                while u["snake"] in taken:
                    u = styles(f"{n['names']['base']}_{tail}{i}", pascal=n["names"]["plain"]["pascal"] + tail + str(i))
                    i += 1
                n["names"]["unique"] = u
            taken.add(u["snake"])
            taken.add(u["camel"].lower())


def enrich(catalog):
    nodes = catalog["nodes"]
    type_names = sorted(n["name"][5:] for n in nodes if n["kind"] == "type")
    known = set(type_names)
    shorts = short_names(type_names)
    groups, symbols = {}, set()
    for n in nodes:
        if n["kind"] != "extern":
            continue
        owner, method, args, ret = split_extern(n["name"])
        receiver = any(p["role"] == "receiver" for p in n["ports"])
        member = ("constructor" if method == "ctor" else "operator" if method.startswith("op_")
                  else "getter" if method.startswith("get_") else "setter" if method.startswith("set_")
                  else "method")
        n.update(owner=owner, method=method, member=member, static=not receiver,
                 generic=any(p["role"] == "generic" for p in n["ports"]),
                 params=[p for p in n["ports"] if p["role"] not in ("result",)],
                 result=next((p for p in n["ports"] if p["role"] == "result"), None))
        if member in ("getter", "setter"):
            n["property"] = method[4:]
        symbol = IDENT.sub("_", n["name"].replace(".__", "_"))
        if symbol in symbols:
            raise ValueError(f"Raw symbol collision for {n['name']}")
        symbols.add(symbol)
        n["symbol"] = symbol
        groups.setdefault((owner, method), []).append((n, args, ret))
    for (owner, method), group in groups.items():
        if len(group) == 1:
            group[0][0]["memberName"] = method
            group[0][0]["overloaded"] = False
            continue
        # A generic overload (hidden SystemType argument) is marked with T.
        level2 = [f"{method}_T" + (f"_{args}" if args else "") if n["generic"] else f"{method}_{args or 'void'}"
                  for n, args, _ in group]
        chosen = []
        for (n, args, ret), name in zip(group, level2):
            if level2.count(name) > 1:
                name = f"{method}_{args or 'void'}_{ret}"
            chosen.append(IDENT.sub("_", name))
        if len(set(chosen)) != len(chosen):
            chosen = [IDENT.sub("_", f"{method}_{n['name'].split('.__', 1)[1]}") for n, _, _ in group]
        for (n, _, _), name in zip(group, chosen):
            n["memberName"] = name
            n["overloaded"] = True
    members = {}
    for n in nodes:
        if n["kind"] == "extern":
            members.setdefault(n["owner"], []).append(n["name"])
    types = []
    for t in type_names:
        wasm, passing = SCALARS.get(t, ("i32", "handle"))
        element = t[:-5] if t.endswith("Array") and t[:-5] in known else None
        types.append({"name": t, "short": shorts[t], "wasm": wasm, "passing": passing,
                      "element": element, "externs": len(members.get(t, []))})
    events = []
    for n in nodes:
        if n["kind"] != "event" or n["name"] in ("Event_Custom",) or n["name"].startswith("Event_Custom_"):
            continue
        event = n["name"][6:]
        label = "_" + lower_first(event)
        variables = [{"name": lower_first(event) + p["name"][:1].upper() + p["name"][1:], "type": p["type"]}
                     for p in n["ports"] if p["direction"] == "out"]
        n.update(label=label, variables=variables)
        events.append({"name": event, "label": label, "variables": variables})
    add_names(nodes, shorts)
    for t in types:
        t["names"] = styles(t["short"], pascal=t["short"])
    catalog["types"] = types
    catalog["events"] = events
    catalog["typeParameters"] = sorted(TYPE_PARAMETERS)
    return catalog


def read(core, query, limit):
    result = subprocess.run([str(core), "node-catalog", query, str(limit)], capture_output=True, encoding="utf-8")
    if result.returncode:
        raise PackError(result.stderr.strip())
    return json.loads(result.stdout)


@lru_cache(maxsize=1)
def full_catalog(core):
    return enrich(read(core, "", 0))


def matching_externs(catalog, owners, query, limit):
    """Select in catalog order, after enrichment has resolved overloads."""
    owners = set(owners)
    query = query.casefold()
    matches = [n for n in catalog["nodes"] if n["kind"] == "extern"
               and (not owners or n["owner"] in owners) and query in n["name"].casefold()]
    return matches[:limit]


def load(core, query="", limit=0):
    full = full_catalog(core)
    if not query and not limit:
        return full
    # Overload names depend on every sibling. Filter after enrichment.
    data = read(core, query, limit)
    wanted = {n["name"] for n in data["nodes"]}
    data["nodes"] = [n for n in full["nodes"] if n["name"] in wanted]
    data["types"] = [t for t in full["types"] if "Type_" + t["name"] in wanted]
    data["events"] = [e for e in full["events"] if "Event_" + e["name"] in wanted]
    data["typeParameters"] = full["typeParameters"]
    return data
