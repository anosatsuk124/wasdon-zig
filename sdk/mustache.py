"""Compiled Mustache templates for unescaped source code and manifest snippets."""
from functools import lru_cache
from pathlib import Path
import re


MISSING = object()
STANDALONE_END = re.compile(r"[ \t]*(?:\r?\n|$)")


def field(obj, name):
    if not isinstance(obj, dict):
        return MISSING
    if name == "@entries":
        return [{"key": k, "value": v} for k, v in obj.items()]
    return obj.get(name, MISSING)


def lookup(stack, parts):
    if not parts:  # The implicit iterator, including for scalar list items.
        return stack[-1]
    for obj in reversed(stack):
        value = field(obj, parts[0])
        if value is not MISSING:
            for name in parts[1:]:
                value = field(value, name)
            return value
    return MISSING


class Template:
    def __init__(self, source, name="<template>", partials=None):
        self.name = name
        self.partials = partials
        self.nodes = nodes = []
        sections = []
        left, right = "{{", "}}"
        pos, line = 0, 1
        while (start := source.find(left, pos)) != -1:
            tag_line = line + source.count("\n", pos, start)
            triple = source.startswith(left + "{", start)
            close = "}" + right if triple else right
            begin = start + len(left) + int(triple)
            end = source.find(close, begin)
            if end == -1:
                raise ValueError(f"{name}:{tag_line}: unclosed tag")
            tag = source[begin:end].strip()
            end += len(close)
            kind = tag[:1] if not triple and tag[:1] in ("#", "^", "/", "!", ">", "=", "&") else ""
            key = tag[len(kind):].strip()
            indent = source[source.rfind("\n", 0, start) + 1:start]
            standalone = kind in ("#", "^", "/", "!", ">", "=") and not indent.strip(" \t")
            tail = STANDALONE_END.match(source, end) if standalone else None
            literal = source[pos:start - len(indent) if tail else start]
            if literal:
                nodes.append(literal)
            after = tail.end() if tail else end
            line += source.count("\n", pos, after)
            pos = after
            parts = () if key == "." else tuple(key.split("."))
            if kind == "!":
                continue
            if kind == "=":
                delimiters = key[:-1].split() if key.endswith("=") else []
                if len(delimiters) != 2 or any("=" in d for d in delimiters):
                    raise ValueError(f"{name}:{tag_line}: invalid set delimiters")
                left, right = delimiters
            elif kind in ("#", "^"):
                children = []
                nodes.append((kind, parts, children))
                sections.append((key, nodes, tag_line))
                nodes = children
            elif kind == "/":
                if not sections or sections[-1][0] != key:
                    raise ValueError(f"{name}:{tag_line}: unexpected closing section {key!r}")
                _, nodes, _ = sections.pop()
            elif kind == ">":
                nodes.append((">", key, indent if tail else ""))
            else:
                nodes.append(("&", parts, tag_line))
        if sections:
            key, _, line = sections[-1]
            raise ValueError(f"{name}:{line}: unclosed section {key!r}")
        nodes.append(source[pos:])

    def render(self, context):
        out = []
        self._render(self.nodes, [context], out)
        return "".join(out)

    def _render(self, nodes, stack, out):
        for node in nodes:
            if isinstance(node, str):
                out.append(node)
                continue
            kind, key, detail = node
            if kind == ">":
                partial = self.partials(key, self.name, detail) if self.partials else None
                if partial:
                    partial._render(partial.nodes, stack, out)
                continue
            value = lookup(stack, key)
            if kind == "&":
                if value is MISSING:
                    raise ValueError(f"{self.name}:{detail}: missing interpolated name {'.'.join(key)!r}")
                if value is not None:
                    out.append(str(value).lower() if isinstance(value, bool) else str(value))
                continue
            false = value is MISSING or value is None or value is False or value == [] or value == ""
            if kind == "^":
                if false:
                    self._render(detail, stack, out)
            elif not false:
                if isinstance(value, list):
                    for i, item in enumerate(value):
                        stack.extend(({"first": i == 0, "last": i + 1 == len(value), "index": i}, item))
                        self._render(detail, stack, out)
                        del stack[-2:]
                else:
                    stack.append(value)
                    self._render(detail, stack, out)
                    stack.pop()


@lru_cache(maxsize=512)
def snippet(source, name, pack=None):
    if pack:
        return Template(source, str(Path(pack) / "wasdon-language.toml") + ":" + name, manifest_templates(pack).partial)
    return Template(source, name)


@lru_cache(maxsize=16)
def manifest_templates(pack):
    return Templates(Path(pack))


class Templates:
    """Cache compiled files for one rendering operation, including indented partials."""
    def __init__(self, root):
        self.root = root.resolve()
        self.cache = {}
        self.partials = {}

    def file(self, path, indent=""):
        key = (path, indent)
        if key not in self.cache:
            with path.open(encoding="utf-8", newline="") as stream:
                source = stream.read()
            if indent:
                source = "".join(indent + line for line in source.splitlines(keepends=True))
            self.cache[key] = Template(source, str(path), self.partial)
        return self.cache[key]

    def partial(self, name, caller, indent):
        key = (name, caller, indent)
        if key not in self.partials:
            self.partials[key] = self._find(name, caller, indent)
        return self.partials[key]

    def _find(self, name, caller, indent):
        for folder in (self.root / "templates/partials", Path(caller).parent):
            for filename in (name, name + ".mustache"):
                path = (folder / filename).resolve()
                if not path.is_relative_to(self.root):
                    raise ValueError(f"{caller}: partial {name!r} leaves the pack")
                if path.is_file():
                    return self.file(path, indent)
        return None
