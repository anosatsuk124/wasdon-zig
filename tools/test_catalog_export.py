"""Exercise source registry discovery and reject incomplete exports without an SDK."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile


def declaration(class_name, node_name):
    return f"""
        class {class_name} : SomeNamespace.BaseNodeRegistry {{
            static Dictionary<string, UdonNodeDefinition> Entries = new() {{
                {{ "{node_name}", new UdonNodeDefinition("sample", "{node_name}", null, new[] {{
                    new UdonNodeParameter {{ type = typeof(Example.Widget[]), name = "widgets",
                                            parameterType = ParameterType.OUT }}
                }}) }}
            }};
        }}
    """


def test(work):
    src = Path(__file__).resolve().parent / "node-catalog"
    project = work / "exporter"
    shutil.copytree(src, project, ignore=shutil.ignore_patterns("bin", "obj"))
    subprocess.run(["dotnet", "restore", "--locked-mode"], cwd=project, check=True)
    subprocess.run(["dotnet", "build", "--no-restore"], cwd=project, check=True)
    archive = work / "example.zip"
    output = work / "nested/catalog.txt"
    first = declaration("RenamedRegistration", "ExampleBeta")
    second = declaration("AnotherRegistration", "ExampleAlpha")

    def run(source):
        with zipfile.ZipFile(archive, "w") as package:
            package.writestr("package.json", '{"name":"com.vrchat.worlds","version":"test"}')
            package.writestr("somewhere/new-name.cs", first)
            package.writestr("elsewhere/extra.cs", source)
        return subprocess.run(["dotnet", "run", "--no-build", "--", archive, output], cwd=project,
                              capture_output=True, text=True)

    result = run(second)
    assert result.returncode == 0, result.stderr
    expected = (b"# wasdon-nodes-v1\ttest\nExampleAlpha\tout:widgets:ExampleWidgetArray\n"
                b"ExampleBeta\tout:widgets:ExampleWidgetArray\n")
    assert output.read_bytes() == expected
    for broken, diagnostic in [
        (second.replace('new UdonNodeDefinition(', 'MakeNode('), "expected a node declaration"),
        (second.replace("ExampleAlpha", "ExampleBeta").replace('"widgets"', '"others"'), "Conflicting definitions"),
        (second.replace("static Dictionary", "void Mutate() => Entries.Clear(); static Dictionary"), "declarative node table"),
    ]:
        result = run(broken)
        assert result.returncode and "elsewhere/extra.cs" in result.stderr and diagnostic in result.stderr, result
        assert output.read_bytes() == expected
    print("Source registry discovery, port types and failure recovery passed.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        test(Path(folder))
