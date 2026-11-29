"""The node catalog as objects, plus naming helpers. Do not edit; edit lang/.

`Catalog(request)` wraps the JSON the CLI sends with the bindings action
(the same document as `wasdon nodes catalog`):

    catalog.externs        every callable node (33k), as Node
    catalog.types          every Udon type, as Type
    catalog.events         standard events: label and argument variables
    catalog.by_owner       {udon type name: [Node, ...]} in catalog order
    catalog.type(name)     Type or None
    catalog.sdk_version    "3.10.6"

Node (one extern):
    name        exact import name, e.g. "UnityEngineTransform.__get_position__UnityEngineVector3"
    symbol      globally unique identifier for the raw layer
    owner       declaring Udon type ("UnityEngineTransform")
    method      "get_position"; member: method|getter|setter|constructor|operator
    property    "position" for getters/setters, else None
    member_name identifier unique among the owner's members ("get_position",
                "GetComponent_SystemType", "GetComponent_T", ...)
    plain / unique  readable names per style: node.unique["snake"] == "get_value_int32_int32"
    signature   "Array.GetValue(Int32 index1, Int32 index2) -> Object", for doc comments
    static      True when there is no receiver port
    generic     True when a hidden SystemType argument is present
    params      ports passed as WASM parameters, in order (receiver first)
    result      the result Port or None
    wasm_params ["i32", "f32", ...]; wasm_result "i32" | ... | None

Port:
    name, type (Udon type), role (receiver|argument|generic|result),
    wasm (i32|i64|f32|f64), passing (value|handle|cell), direction
"""
import keyword
import re


class Port:
    def __init__(self, raw):
        self.name = raw["name"]
        self.type = raw["type"]
        self.role = raw["role"]
        self.wasm = raw["wasm"]
        self.passing = raw["passing"]
        self.direction = raw["direction"]

    def __repr__(self):
        return f"Port({self.role} {self.name}: {self.type} as {self.passing} {self.wasm})"


class Node:
    def __init__(self, raw):
        self.raw = raw
        self.name = raw["name"]
        self.symbol = raw["symbol"]
        self.owner = raw["owner"]
        self.method = raw["method"]
        self.member = raw["member"]
        self.property = raw.get("property")
        self.member_name = raw["memberName"]
        self.overloaded = raw["overloaded"]
        self.static = raw["static"]
        self.generic = raw["generic"]
        self.ports = [Port(p) for p in raw["ports"]]
        self.params = [p for p in self.ports if p.role != "result"]
        self.result = next((p for p in self.ports if p.role == "result"), None)
        self.receiver = next((p for p in self.ports if p.role == "receiver"), None)
        self.arguments = [p for p in self.params if p.role != "receiver"]
        self.wasm_params = [p.wasm for p in self.params]
        self.wasm_result = self.result.wasm if self.result else None
        names = raw.get("names", {})
        # Readable names, computed once by the CLI for every pack:
        #   plain[style]   the member's own name; overloads share it (C++, Swift, C#, Kotlin…)
        #   unique[style]  unique within the owner (C, Zig, Rust, Go…): the primary overload
        #                  keeps the plain name, the others add their parameter types
        #   signature      "Array.GetValue(Int32 index1, Int32 index2) -> Object" for doc comments
        # style is "snake", "camel" or "pascal".
        self.plain = names.get("plain", {})
        self.unique = names.get("unique", {})
        self.signature = names.get("signature", self.name)
        self.primary = names.get("primary", True)

    def __repr__(self):
        return f"Node({self.name})"


class Type:
    def __init__(self, raw):
        self.name = raw["name"]
        self.short = raw["short"]
        self.wasm = raw["wasm"]
        self.passing = raw["passing"]
        self.element = raw["element"]
        self.extern_count = raw["externs"]
        self.is_handle = self.passing == "handle"
        # {"snake": "vrc_player_api", "camel": "vrcPlayerApi", "pascal": "VRCPlayerApi"}
        self.names = raw.get("names", {"snake": self.short, "camel": self.short, "pascal": self.short})

    def __repr__(self):
        return f"Type({self.name})"


class Catalog:
    def __init__(self, request):
        self.sdk_version = request["sdkVersion"]
        self.abi = request["abi"]
        self.externs = [Node(n) for n in request["nodes"] if n["kind"] == "extern"]
        self.types = [Type(t) for t in request.get("types", [])]
        self.events = request.get("events", [])
        self.type_parameters = set(request.get("typeParameters", ["T", "TArray", "T[]", "IEnumerableT", "ListT"]))
        self._types = {t.name: t for t in self.types}
        self.by_owner = {}
        for n in self.externs:
            self.by_owner.setdefault(n.owner, []).append(n)

    def type(self, name):
        return self._types.get(name)

    def handle_type(self, name):
        """The Type a handle port refers to, or None for generic placeholders
        (T, TArray, ...) and types without a Type_ node: use your Object type."""
        t = self._types.get(name)
        return t if t is not None and t.is_handle else None


# ----------------------------------------------------------------- naming

IDENT = re.compile(r"[^0-9A-Za-z_]")


def sanitize(name):
    """Any catalog string as an ASCII identifier (no leading digit)."""
    name = IDENT.sub("_", name)
    return "_" + name if name[:1].isdigit() else name


def escape(name, keywords, suffix="_"):
    """Append `suffix` while `name` is a keyword of your language."""
    while name in keywords:
        name += suffix
    return name


def snake_case(name):
    """GetComponentInChildren_T -> get_component_in_children_t (mechanical, may collide: see unique)."""
    s = re.sub(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", "_", name)
    return re.sub(r"_+", "_", s).lower().strip("_") or "_"


def lower_camel(name):
    """GetComponent_SystemType -> getComponent_SystemType."""
    return name[:1].lower() + name[1:]


def upper_camel(name):
    return name[:1].upper() + name[1:]


def unique(names, transform, keywords=()):
    """Apply `transform` to each name, keeping the original (sanitized) name
    wherever the transformed one would collide. Returns {original: final}."""
    proposed = {n: escape(sanitize(transform(n)), keywords) for n in names}
    counts = {}
    for v in proposed.values():
        counts[v] = counts.get(v, 0) + 1
    result, taken = {}, set()
    for n in names:
        v = proposed[n]
        if counts[v] > 1 or v in taken:
            v = escape(sanitize(n), keywords)
            while v in taken:
                v += "_"
        taken.add(v)
        result[n] = v
    return result


PYTHON_KEYWORDS = set(keyword.kwlist)
