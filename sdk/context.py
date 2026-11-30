"""Project the enriched node catalog onto the public template context."""
import re

from catalog import styles
from mustache import snippet


def identifier(name):
    safe = re.sub(r"[^a-zA-Z0-9_]", "_", name) or "_"
    return "_" + safe if safe[0].isdigit() else safe


class Context:
    def __init__(self, manifest, catalog, root=None):
        self.root = root
        self.names = manifest["names"]
        self.types = manifest["types"]
        self.wasm = manifest["wasm"]
        self.convert = manifest["convert"]
        self.keywords = set(self.names["keywords"])
        self.seen_functions = {n["symbol"] for n in catalog["nodes"] if n["kind"] == "extern"}
        self.owners = {}
        type_rows = {t["name"]: t for t in catalog["types"]}
        # Some externs declare receivers and ref/out arrays without a Type_ node.
        # Their port still identifies a concrete handle for the typed bindings.
        for node in catalog["nodes"]:
            if node["kind"] == "extern":
                for port in node["params"]:
                    if port["passing"] == "cell":
                        type_rows.setdefault(port["type"] + "Array", {"passing": "handle", "element": port["type"]})
                    elif port["role"] == "receiver" and port["passing"] == "handle":
                        type_rows.setdefault(port["type"], {"passing": "handle"})
        owner_names = sorted(type_rows.keys() | {n["owner"] for n in catalog["nodes"] if n["kind"] == "extern"})
        native_names = set(self.keywords)
        for name in owner_names:
            t = type_rows.get(name, {})
            short = t.get("short", name)
            table = t.get("names") or styles(short, pascal=short)
            native = name if short in self.names["shadowed"] else table.get(self.names["types"], name)
            native = self.available(identifier(native), native_names)
            native_names.add(native)
            self.owners[name] = dict(name=name, short=short, names=table, type=native,
                                     is_handle=t.get("passing") == "handle", members=[])
        self.seen_functions.update(native_names)
        self.reserved_params = native_names
        self.handle_types = {n: self.render(self.types["handle"], "types.handle", name=o["type"])
                             for n, o in self.owners.items() if o["is_handle"]}
        externs = []
        self.by_name = {}
        member_names = {}
        for node in catalog["nodes"]:
            if node["kind"] != "extern":
                continue
            owner = self.owners[node["owner"]]
            member, raw = self.member(node, owner, member_names.setdefault(
                owner["name"], {} if self.names["overloading"] else set()))
            owner["members"].append(member)
            externs.append(raw)
            self.by_name[raw["name"]] = raw
        for name, owner in self.owners.items():
            element = type_rows.get(name, {}).get("element")
            if element:
                owner["element"] = self.types.get(element) or self.handle_type(element)
                expected = {"ctor": f"{name}.__ctor__SystemInt32__{name}",
                            "get": f"{name}.__Get__SystemInt32__{element}",
                            "set": f"{name}.__Set__SystemInt32_{element}__SystemVoid"}
                members = {m["udon_name"]: m["name"] for m in owner["members"]}
                if all(key in members for key in expected.values()):
                    owner["array"] = dict(element=owner["element"], element_udon=element,
                                          **{op: members[key] for op, key in expected.items()})
        events = []
        event_nodes = {n["name"]: n for n in catalog["nodes"] if n["kind"] == "event"}
        for event in catalog["events"]:
            ports = event_nodes["Event_" + event["name"]]["ports"]
            args = [dict(name=p["name"], type=p["type"], variable=v["name"])
                    for p, v in zip((p for p in ports if p["direction"] == "out"), event["variables"], strict=True)]
            events.append(dict(name=event["name"], label=event["label"], arguments=args))
        owners = [o for o in self.owners.values() if o["members"] or o["is_handle"]]
        self.chunk = manifest["probe"]["chunk"]
        self.data = dict(sdk_version=catalog["sdkVersion"],
                         pack=dict(id=manifest["id"], version=manifest["version"], display_name=manifest["displayName"]),
                         owners=owners, handles=sorted((o for o in owners if o["is_handle"]), key=lambda o: o["type"]),
                         events=events, **self.external_view(externs))

    def external_view(self, externs):
        chunks = [dict(index=i // self.chunk, externs=externs[i:i + self.chunk])
                  for i in range(0, len(externs), self.chunk)]
        return dict(externs=externs, probe_chunks=chunks)

    def inspection_view(self, nodes, include_empty_owners):
        """Keep the full projection's names and order in each inspection view."""
        externs = [self.by_name[n["name"]] for n in nodes]
        selected = {n["name"] for n in externs}
        owners = {}
        for owner in self.data["owners"]:
            members = [m for m in owner["members"] if m["udon_name"] in selected]
            if members or (not owner["members"] and owner["name"] in include_empty_owners):
                owners[owner["name"]] = dict(owner, members=members)
        handles = [owners[h["name"]] for h in self.data["handles"] if h["name"] in owners]
        return dict(self.data, owners=list(owners.values()), handles=handles, events=[],
                    **self.external_view(externs))

    def render(self, source, label, **data):
        return snippet(source, label, self.root).render(data)

    def available(self, name, reserved, local=()):
        tried = set()
        while name in reserved or name in local or name in self.keywords:
            if name in tried:
                raise ValueError(f"names.escape does not resolve the collision for {name!r}")
            tried.add(name)
            name = self.render(self.names["escape"], "names.escape", name=name)
        return name

    def handle_type(self, name):
        if name in self.handle_types:
            return self.handle_types[name]
        try:
            return self.handle_types["SystemObject"]
        except KeyError:
            raise ValueError(f"no SystemObject handle for {name!r}") from None

    def port(self, p):
        udon, passing, wasm = p["type"], p["passing"], p["wasm"]
        if passing == "value":
            native = self.types[udon]
        else:
            target = "SystemType" if p["role"] == "generic" else udon + "Array" if passing == "cell" else udon
            native = self.handle_type(target)
        return dict(type=native, udon_type=udon, wasm=wasm, raw_type=self.wasm[wasm],
                    passing=passing, value=passing == "value", handle=passing == "handle",
                    bool=passing == "value" and udon == "SystemBoolean")

    def conversion(self, direction, port, expr):
        rules = self.convert.get(direction, {})
        keys = [port["udon_type"]]
        if port.get("kind") in ("generic", "receiver"):
            keys.append(port["kind"])
        keys.extend((port["passing"], "default"))
        source = next((rules[k] for k in keys if k in rules), "{{expr}}")
        return self.render(source, "convert." + direction, expr=expr, **port)

    def member(self, n, owner, used):
        params, raw_params, taken = [], [], set()
        for i, p in enumerate(n["params"]):
            kind = p["role"]
            base = (self.names["receiver"] if kind == "receiver" else
                    self.render(self.names["param"], "names.param", index=i, port=identifier(p["name"] or f"p{i}")))
            param_name = self.available(identifier(base), self.reserved_params, taken)
            taken.add(param_name)
            param = dict(self.port(p), index=i, name=param_name, kind=kind,
                         receiver=kind == "receiver", generic=kind == "generic", cell=p["passing"] == "cell")
            param["raw"] = self.conversion("to_raw", param, param_name)
            params.append(param)
            raw_params.append(dict(index=i, name=param_name, wasm=p["wasm"], raw_type=param["raw_type"],
                                   zero="0.0" if p["wasm"].startswith("f") else "0"))
        arguments = [p for p in params if not p["receiver"]]
        table = n["names"]
        style = self.names["style"]
        if self.names["overloading"]:
            is_inst = owner["is_handle"] and not n["static"]
            sig_types = tuple(p["type"] for p in (arguments if is_inst else params))
            sig_used = used.setdefault((is_inst, sig_types), set())
            cand = identifier(table["plain"][style])
            if cand in sig_used or cand in self.keywords:
                cand = identifier(table["unique"][style])
            name = self.available(cand, sig_used)
            sig_used.add(name)
        else:
            name = self.available(identifier(table["unique"][style]), used)
            used.add(name)
        function = name
        if "function" in self.names:
            base = self.render(self.names["function"], "names.function", owner_type=owner["type"], name=name)
            function = self.available(base, self.seen_functions)
            self.seen_functions.add(function)
        sep = self.convert["separator"]
        call = self.render(self.convert["call"], "convert.call", symbol=n["symbol"], args=sep.join(p["raw"] for p in params))
        member = dict(name=name, function=function, owner=owner["name"], owner_type=owner["type"],
                      udon_name=n["name"], symbol=n["symbol"], signature=table["signature"], member=n["member"],
                      overloaded=n["overloaded"], primary=table["primary"], static=n["static"], instance=not n["static"],
                      generic=n["generic"], params=params, arguments=arguments,
                      call=call, value=call)
        if "property" in n:
            member["property"] = n["property"]
        if not n["static"]:
            member["receiver"] = next(p for p in params if p["receiver"])
        raw = dict(name=n["name"], symbol=n["symbol"], params=raw_params, zero_args=sep.join(p["zero"] for p in raw_params))
        if n["result"]:
            result = self.port(n["result"])
            member["result"] = result
            member["value"] = self.conversion("from_raw", result, call)
            raw["result"] = dict(wasm=result["wasm"], raw_type=result["raw_type"])
        return member, raw
