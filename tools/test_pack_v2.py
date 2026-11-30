"""Unit tests for the author-visible pack format, run by test-sdk."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

SDK = Path(__file__).resolve().parents[1] / "sdk"
sys.path.insert(0, str(SDK))

from catalog import enrich
from context import Context
import declarative
from manifest import load, validate
from mustache import Template, Templates
import steps
import tools


class MustacheTest(unittest.TestCase):
    def test_spec_cases(self):
        cases = [
            ("Hi {{ who }}!", {"who": "C"}, "Hi C!"),
            ("{{x}}|{{{x}}}|{{&x}}", {"x": "<&>"}, "<&>|<&>|<&>"),
            ("{{raw}}", {"raw": "{{again}}"}, "{{again}}"),
            ("{{#b}}{{a}} {{c.d}}{{/b}}", {"a": "A", "b": [{}], "c": {"d": "D"}}, "A D"),
            ("{{#a}}({{.}}){{/a}}", {"a": [1, "two", 3]}, "(1)(two)(3)"),
            ("{{^a}}empty{{/a}}{{#a}}full{{/a}}", {"a": []}, "empty"),
            ("{{^absent}}yes{{/absent}}", {}, "yes"),
            ("a{{! inline }}b", {}, "ab"),
            ("before\r\n  {{! first\nsecond }}\r\nafter", {}, "before\r\nafter"),
            ("  {{#list}}\n  {{.}}\n  {{/list}}", {"list": [1, 2]}, "  1\n  2\n"),
            ("{{= <% %> =}}\n<%#ok%>{{literal}} <%v%><%/ok%>", {"ok": True, "v": 4}, "{{literal}} 4"),
            ("{{#xs}}{{index}}={{.}}{{^last}}, {{/last}}{{/xs}}", {"xs": ["a", "b"]}, "0=a, 1=b"),
            ("{{#xs}}{{^first}};{{/first}}{{index}}{{/xs}}", {"xs": [{"index": 9}, {}]}, "9;1"),
            ("{{#fields.@entries}}{{key}}={{value}} {{/fields.@entries}}", {"fields": {"b": 2, "a": 1}}, "b=2 a=1 "),
        ]
        for source, data, expected in cases:
            with self.subTest(source=source):
                self.assertEqual(Template(source).render(data), expected)

    def test_typo_and_nesting(self):
        with self.assertRaisesRegex(ValueError, r"raw.h:2:.*port.typo"):
            Template("ok\n{{port.typo}}", "raw.h").render({"port": {}, "typo": "outer"})
        with self.assertRaisesRegex(ValueError, r":2:.*closing"):
            Template("{{#ok}}\n{{/wrong}}").render({})

    def test_partials(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root / "templates/bindings/a"
            steps.write(source, "{{=<% %>=}}\n  <%>one%>\n<%>local%>!")
            steps.write(source.with_name("local.mustache"), "{{value}}")
            steps.write(source.with_name("one"), "wrong")
            steps.write(root / "templates/partials/one.mustache", "{{> nested}}\n{{value}}\n")
            steps.write(root / "templates/partials/nested", "{{value}}\n")
            self.assertEqual(Templates(root).file(source).render({"value": "x\ny"}), "  x\ny\n  x\ny\nx\ny!")


class SchemaTest(unittest.TestCase):
    def test_manifest_errors(self):
        m = load(SDK / "packs/c/wasdon-language.toml")
        schema = json.loads((SDK / "schema/wasdon-language.schema.json").read_text())
        validate(m, schema)
        for key, value, message in [
                ("id", "C/../c", r"\$\.id"), ("interfaceVersion", True, "expected integer"),
                ("version", "1.0.0-01", r"\$\.version"),
                ("types", {"handle": "int"}, "missing required property"),
                ("names", {"style": "UPPER"}, "expected one of"),
                ("test", {"events": [1], "logs": []}, r"events\[0\]"),
                ("extra", True, "unknown property"),
                ("build", {"steps": [{"run": [], "render": "x"}], "output": "x"}, "one alternative"),
                ("probe", {"chunk": 0}, "at least 1")]:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, message):
                validate(dict(m, **{key: value}), schema)

    def test_release_age(self):
        import datetime
        from manifest import release_age_findings
        m = load(SDK / "packs/c/wasdon-language.toml")
        self.assertEqual(m["tools"][0]["released"], "2026-04-13")  # a TOML date, normalized
        tool = dict(m["tools"][0], released="2026-04-13")
        day = datetime.date(2026, 4, 13)
        for today, security, ok in [(day + datetime.timedelta(days=7), None, True),
                                    (day + datetime.timedelta(days=6), None, False),
                                    (day + datetime.timedelta(days=6), "https://example.org/advisory", True),
                                    (day - datetime.timedelta(days=1), "https://example.org/advisory", False)]:
            entry = dict(tool, **({"security": security} if security else {}))
            with self.subTest(today=today, security=security):
                self.assertEqual(not release_age_findings({"tools": [entry]}, today), ok)
        schema = json.loads((SDK / "schema/wasdon-language.schema.json").read_text())
        with self.assertRaisesRegex(ValueError, "released"):
            validate(dict(m, tools=[{k: v for k, v in tool.items() if k != "released"}]), schema)


class ContextTest(unittest.TestCase):
    def test_concrete_handles_without_type_nodes(self):
        m = load(SDK / "packs/c/wasdon-language.toml")
        nodes = [dict(kind="type", name="Type_SystemObject", ports=[]),
                 dict(kind="type", name="Type_Widget", ports=[]),
                 dict(kind="extern", name="Factory.__Try__WidgetRef__SystemVoid", ports=[
                     dict(name="instance", type="Factory", direction="in", role="receiver", passing="handle", wasm="i32"),
                     dict(name="value", type="Widget", direction="in", role="argument", passing="cell", wasm="i32")])]
        model = Context(m, enrich(dict(nodes=nodes, sdkVersion="test")))
        ctx = model.data
        handles = {h["name"]: h for h in ctx["handles"]}
        receiver, cell = handles["Factory"]["members"][0]["params"]
        self.assertEqual(receiver["type"], "Factory")
        self.assertEqual(cell["type"], "WidgetArray")
        self.assertEqual(handles["WidgetArray"]["element"], "Widget")
        # Asking for a handle type also works when no extern belongs to it.
        view = model.inspection_view([], ["WidgetArray"])
        self.assertEqual(view["externs"], [])
        self.assertEqual(view["probe_chunks"], [])
        self.assertEqual(view["owners"], [handles["WidgetArray"]])
        self.assertEqual(view["handles"], view["owners"])
        self.assertEqual(model.inspection_view([], [])["owners"], [])

    def test_abi(self):
        m = load(SDK / "packs/c/wasdon-language.toml")
        def port(name, type_name, role, passing):
            return dict(name=name, type=type_name, direction="out" if role == "result" else "in",
                        role=role, passing=passing, wasm="i32")
        nodes = [dict(kind="type", name="Type_" + name, ports=[]) for name in
                 ("SystemObject", "SystemType", "SystemInt32", "SystemInt32Array", "SystemBoolean", "Widget")]
        nodes += [dict(kind="extern", name="Widget.__Try__SystemInt32Ref__SystemBoolean", ports=[
            port("instance", "Widget", "receiver", "handle"), port("value", "SystemInt32", "argument", "cell"),
            port("type", "SystemType", "generic", "handle"), port("", "SystemBoolean", "result", "value")]),
                  dict(kind="extern", name="Widget.__Reset__SystemVoid", ports=[]),
                  dict(kind="event", name="Event_OnFoo", ports=[dict(port("widget", "Widget", "event", "handle"), direction="out")])]
        ctx = Context(m, enrich(dict(nodes=nodes, sdkVersion="test"))).data
        validate(ctx, json.loads((SDK / "schema/wasdon-context.schema.json").read_text()))
        owner = next(o for o in ctx["owners"] if o["name"] == "Widget")
        method, void = owner["members"]
        self.assertTrue(method["generic"] and method["instance"])
        self.assertEqual(method["function"], "Widget_try")
        self.assertEqual(method["receiver"]["raw"], "self.h")
        cell, generic = method["arguments"]
        self.assertEqual((cell["cell"], cell["type"], cell["raw"]), (True, "Int32Array", "value.h"))
        self.assertEqual((generic["generic"], generic["type"]), (True, "Type"))
        self.assertTrue(method["result"]["bool"])
        self.assertEqual(method["value"], f"({method['symbol']}(self.h, value.h, type.h)) != 0")
        self.assertNotIn("result", void)
        self.assertNotIn("result", ctx["externs"][1])
        self.assertEqual(void["value"], void["call"])
        self.assertEqual(ctx["events"][0]["arguments"][0]["variable"], "onFooWidget")
        self.assertEqual(ctx["probe_chunks"][0]["externs"], ctx["externs"])

    def test_overloading_disambiguates_same_param_types(self):
        m = load(SDK / "packs/c/wasdon-language.toml")
        m["names"] = dict(m["names"], style="camel", overloading=True)
        m["names"].pop("function", None)
        def port(name, type_name, role, passing):
            return dict(name=name, type=type_name, direction="out" if role == "result" else "in",
                        role=role, passing=passing, wasm="i32")
        nodes = [dict(kind="type", name="Type_" + name, ports=[]) for name in
                 ("SystemObject", "SystemType", "SystemInt32", "SystemBoolean", "Widget", "Component")]
        nodes += [
            # Distinct parameter types share the plain name.
            dict(kind="extern", name="Widget.__Find__SystemInt32__Component", ports=[
                port("instance", "Widget", "receiver", "handle"), port("id", "SystemInt32", "argument", "value"),
                port("", "Component", "result", "handle")]),
            dict(kind="extern", name="Widget.__Find__SystemBoolean__Component", ports=[
                port("instance", "Widget", "receiver", "handle"), port("flag", "SystemBoolean", "argument", "value"),
                port("", "Component", "result", "handle")]),
            # Same native parameter list (Type) differing only in return type must disambiguate.
            dict(kind="extern", name="Widget.__GetComponent__SystemType__Component", ports=[
                port("instance", "Widget", "receiver", "handle"), port("type", "SystemType", "argument", "handle"),
                port("", "Component", "result", "handle")]),
            dict(kind="extern", name="Widget.__GetComponent__T", ports=[
                port("instance", "Widget", "receiver", "handle"), port("type", "SystemType", "generic", "handle"),
                port("", "SystemObject", "result", "handle")]),
            # Return-type-only operator overloads must disambiguate.
            dict(kind="extern", name="Widget.__op_Explicit__Widget__SystemBoolean", ports=[
                port("value", "Widget", "argument", "handle"), port("", "SystemBoolean", "result", "value")]),
            dict(kind="extern", name="Widget.__op_Explicit__Widget__SystemInt32", ports=[
                port("value", "Widget", "argument", "handle"), port("", "SystemInt32", "result", "value")]),
        ]
        ctx = Context(m, enrich(dict(nodes=nodes, sdkVersion="test"))).data
        owner = next(o for o in ctx["owners"] if o["name"] == "Widget")
        by_udon = {member["udon_name"]: member["name"] for member in owner["members"]}
        self.assertEqual(by_udon["Widget.__Find__SystemInt32__Component"], "find")
        self.assertEqual(by_udon["Widget.__Find__SystemBoolean__Component"], "find")
        self.assertEqual(by_udon["Widget.__GetComponent__SystemType__Component"], "getComponent")
        self.assertNotEqual(by_udon["Widget.__GetComponent__T"], "getComponent")
        self.assertEqual(by_udon["Widget.__op_Explicit__Widget__SystemBoolean"], "opExplicit")
        self.assertNotEqual(by_udon["Widget.__op_Explicit__Widget__SystemInt32"], "opExplicit")

    def test_overloading_disambiguates_identical_signatures(self):
        m = load(SDK / "packs/c/wasdon-language.toml")
        m["names"] = dict(m["names"], style="camel", overloading=True)
        def port(name, type_name, role, passing):
            return dict(name=name, type=type_name, direction="out" if role == "result" else "in",
                        role=role, passing=passing, wasm="i32")
        nodes = [dict(kind="type", name="Type_" + name, ports=[]) for name in
                 ("SystemObject", "SystemType", "SystemInt32", "SystemChar", "SystemUInt16", "SystemSingle", "Widget")]
        nodes += [
            # Distinct native parameter types -> share plain name `set`
            dict(kind="extern", name="Widget.__Set__SystemInt32__SystemVoid", ports=[
                port("instance", "Widget", "receiver", "handle"), port("v", "SystemInt32", "argument", "value")]),
            dict(kind="extern", name="Widget.__Set__SystemSingle__SystemVoid", ports=[
                port("instance", "Widget", "receiver", "handle"), port("v", "SystemSingle", "argument", "value")]),
            # Same native parameter type (Char and UInt16 both map to uint16_t) -> second disambiguated
            dict(kind="extern", name="Widget.__Take__SystemChar__SystemVoid", ports=[
                port("instance", "Widget", "receiver", "handle"), port("v", "SystemChar", "argument", "value")]),
            dict(kind="extern", name="Widget.__Take__SystemUInt16__SystemVoid", ports=[
                port("instance", "Widget", "receiver", "handle"), port("v", "SystemUInt16", "argument", "value")]),
            # Same name & parameter type (method SetParent vs setter set_parent) -> second disambiguated
            dict(kind="extern", name="Widget.__SetParent__Widget__SystemVoid", ports=[
                port("instance", "Widget", "receiver", "handle"), port("p", "Widget", "argument", "handle")]),
            dict(kind="extern", name="Widget.__set_parent__Widget__SystemVoid", ports=[
                port("instance", "Widget", "receiver", "handle"), port("v", "Widget", "argument", "handle")]),
        ]
        ctx = Context(m, enrich(dict(nodes=nodes, sdkVersion="test"))).data
        owner = next(o for o in ctx["owners"] if o["name"] == "Widget")
        by_udon = {mem["udon_name"]: mem["name"] for mem in owner["members"]}
        self.assertEqual(by_udon["Widget.__Set__SystemInt32__SystemVoid"], "set")
        self.assertEqual(by_udon["Widget.__Set__SystemSingle__SystemVoid"], "set")
        self.assertEqual(by_udon["Widget.__Take__SystemChar__SystemVoid"], "take")
        self.assertNotEqual(by_udon["Widget.__Take__SystemUInt16__SystemVoid"], "take")
        self.assertEqual(by_udon["Widget.__SetParent__Widget__SystemVoid"], "setParent")
        self.assertNotEqual(by_udon["Widget.__set_parent__Widget__SystemVoid"], "setParent")


class StepsTest(unittest.TestCase):
    def test_build_paths_and_dependencies(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            project, out = root / "project", root / "stage"
            project.mkdir()
            out.mkdir()
            source, header = project / "settings.meta", root / "external header.h"
            source.touch()
            header.touch()
            steps.write(project / "wasdon.meta.json", "{}")
            steps.write(out / "program.wasm", "fixture")
            escaped = str(header).replace(" ", "\\ ")
            steps.write(out / "program.d", "target: \\\n  " + escaped + "\n")
            build = dict(output="{{out}}/*.wasm", steps=[], depfiles=["{{out}}/*.d"])
            pack = SimpleNamespace(root=root, id="fixture", manifest={"build": build})
            # The stage may be spelled differently from an expanded, canonical glob.
            reply = declarative.build(pack, project, project / ".." / "stage", "release")
            self.assertEqual(reply["wasm"], "program.wasm")
            self.assertEqual((out / reply["metadata"]).read_text(), "{}")
            self.assertEqual(set(reply["dependencies"]), set(map(str, (header, source, project / "wasdon.meta.json"))))

    def test_glob_each_profile_and_render(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            ctx = dict(pack=str(root), project=str(root), release=False, debug=True, profile="debug")
            for name in ("sub/z.c", "b.c", "bindings/b.c"):
                steps.write(root / name, "")
            args = steps.arguments(["cc", "{{#release}}-Oz{{/release}}", {"glob": "**/*.c", "exclude": ["bindings/**"]}], root, ctx)
            self.assertEqual(args, ["cc", str(root / "b.c"), str(root / "sub/z.c")])
            with self.assertRaisesRegex(ValueError, "no files match"):
                steps.arguments([{"glob": "*.rs"}], root, ctx)
            self.assertEqual(steps.arguments([{"glob": "*.rs", "optional": True}], root, ctx), [])
            steps.write(root / "fields.tmpl", "{{#fields.@entries}}{{key}}={{value}}{{/fields.@entries}}")
            steps.write(root / "sub/file.json", '{"fields":{"x":4}}')
            spec = [{"run": ["never"], "when": "release"},
                    {"render": "fields.tmpl", "each": "**/*.json", "data": "{{file}}", "to": "{{dir}}/{{stem}}.out"},
                    {"run": [sys.executable, "-c", "import os; print(os.environ['VAL'])"], "expect": "debug",
                     "env": {"VAL": "{{profile}}"}}]
            self.assertEqual(list(steps.run(spec, ctx, root)), [("debug\n", root, {"VAL": "debug"})])
            self.assertEqual((root / "sub/file.out").read_text(), "x=4")


class ToolsTest(unittest.TestCase):
    def test_verified_install_and_recheck(self):
        import hashlib
        import zipfile
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            archive = root / "tool.zip"
            with zipfile.ZipFile(archive, "w") as z:
                z.writestr("bin/demo", b"executable")
            release = dict(url=archive.as_uri(), sha256="0" * 64, path="bin/demo")
            pack = SimpleNamespace(root=root, id="test", manifest={"tools": []})
            ctx = tools.step_context(pack)
            ctx["data"] = str(root / "cache")
            key = "{os}-{arch}".format(**ctx["host"])
            pack.manifest["tools"].append(dict(name="demo", command="wasdon-test-no-such-tool", version="1",
                                               download={key: release}))
            self.assertFalse(tools.resolve(pack, ctx)["ready"])
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                tools.resolve(pack, ctx, setup=True)
            release["sha256"] = hashlib.sha256(archive.read_bytes()).hexdigest()
            report = tools.resolve(pack, ctx, setup=True)
            self.assertTrue(report["ready"], report)
            self.assertEqual(Path(report["tools"]["demo"]).read_bytes(), b"executable")
            with patch("urllib.request.urlopen", side_effect=AssertionError("should use installation")):
                self.assertTrue(tools.resolve(pack, ctx, setup=True)["ready"])

    def test_find_checks_use_selected_environment(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            tool = dict(name="compiler", version="test", find=[
                {"run": [sys.executable, "-c", "print('missing')"]},
                {"run": [sys.executable, "-c", "import sys; print(sys.executable)"], "env": {"SELECTED": "yes"}}],
                check=[{"run": ["{{tools.compiler}}", "-c", "import os; print(os.environ['SELECTED'])"], "expect": "yes"}])
            pack = SimpleNamespace(root=root, id="demo", manifest={"tools": [tool]})
            report = tools.resolve(pack, tools.step_context(pack))
            self.assertTrue(report["ready"], report)


if __name__ == "__main__":
    unittest.main()
