"""Load and validate interface-2 manifests using the schemas shipped with the CLI."""
import datetime
import json
from pathlib import Path
import re
import shutil
import tomllib

FILENAME = "wasdon-language.toml"
SCHEMAS = Path(__file__).with_name("schema")
# Supply-chain policy (docs/supply-chain.md): pinned toolchains must have been public this long.
MINIMUM_RELEASE_AGE = datetime.timedelta(days=7)


def validate(value, schema, path="$", root=None):
    """Small draft 2020-12 subset used by the two SDK schemas."""
    if root is None:
        root = schema
    if "$ref" in schema:
        validate(value, root["$defs"][schema["$ref"].removeprefix("#/$defs/")], path, root)
    types = {"string": str, "boolean": bool, "integer": int, "array": list, "object": dict}
    kind = schema.get("type")
    if kind and type(value) is not types[kind]:
        raise ValueError(f"{path}: expected {kind}, got {type(value).__name__}")
    if "enum" in schema and value not in schema["enum"]:
        raise ValueError(f"{path}: expected one of {schema['enum']}, got {value!r}")
    if "pattern" in schema and not re.search(schema["pattern"], value):
        raise ValueError(f"{path}: {value!r} does not match {schema['pattern']}")
    if "minimum" in schema and value < schema["minimum"]:
        raise ValueError(f"{path}: expected at least {schema['minimum']}")
    if isinstance(value, dict):
        for key in schema.get("required", []):
            if key not in value:
                raise ValueError(f"{path}: missing required property {key!r}")
        props = schema.get("properties", {})
        for key, item in value.items():
            child = props.get(key, schema.get("additionalProperties", True))
            if child is False:
                raise ValueError(f"{path}.{key}: unknown property")
            if isinstance(child, dict):
                validate(item, child, f"{path}.{key}", root)
    if "items" in schema:
        for i, item in enumerate(value):
            validate(item, schema["items"], f"{path}[{i}]", root)
    if "oneOf" in schema:
        errors = []
        for option in schema["oneOf"]:
            try:
                validate(value, option, path, root)
            except ValueError as exc:
                errors.append(str(exc))
        if len(schema["oneOf"]) - len(errors) != 1:
            detail = " / ".join(errors) or "multiple alternatives match"
            raise ValueError(f"{path}: expected exactly one alternative ({detail})")


def load(path):
    try:
        with path.open("rb") as f:
            m = tomllib.load(f)
        for tool in m.get("tools", []) if isinstance(m.get("tools"), list) else []:
            if isinstance(tool, dict) and isinstance(tool.get("released"), datetime.date):
                tool["released"] = tool["released"].isoformat()
        schema = json.loads((SCHEMAS / "wasdon-language.schema.json").read_text(encoding="utf-8"))
        validate(m, schema)
        tools = m.get("tools", [])
        if len({t["name"] for t in tools}) != len(tools):
            raise ValueError("tools: each tool needs a distinct name")
    except ValueError as exc:
        raise ValueError(f"{path}: {exc}") from exc
    m.setdefault("template", "template")
    m["names"] = dict({"style": "snake", "types": "pascal", "overloading": False,
                       "keywords": [], "shadowed": [], "escape": "{{name}}_",
                       "param": "p{{index}}", "receiver": "self"}, **m.get("names", {}))
    m["types"].setdefault("handle", "{{name}}")
    m["convert"].setdefault("separator", ", ")
    m["bindings"].setdefault("templates", "templates/bindings")
    m["probe"] = dict({"templates": "templates/probe", "chunk": 64, "remove": []}, **m.get("probe", {}))
    return m


def write_schemas(dest):
    dest.mkdir(parents=True, exist_ok=True)
    files = []
    for schema in sorted(SCHEMAS.glob("*.schema.json")):
        target = dest / schema.name
        if target.resolve() != schema.resolve():
            shutil.copyfile(schema, target)
        files.append(str(target.resolve()))
    return {"schemas": files}


def release_age_findings(m, today=None):
    """Tools pinned to a release younger than MINIMUM_RELEASE_AGE that do not
    name the security advisory they fix."""
    today = today or datetime.date.today()
    findings = []
    for tool in m.get("tools", []):
        released = datetime.date.fromisoformat(tool["released"])
        label = f"{tool['name']} {tool['version']}"
        if released > today:
            findings.append(f"{label}: release date {released} is in the future")
        elif today - released < MINIMUM_RELEASE_AGE and not tool.get("security"):
            findings.append(
                f"{label} was released on {released}, less than {MINIMUM_RELEASE_AGE.days} days ago: "
                "pin an older release, or set security = \"<advisory URL>\" if it fixes a vulnerability "
                "(docs/supply-chain.md)")
    return findings
