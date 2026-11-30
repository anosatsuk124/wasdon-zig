// Read interface declarations from a local Worlds package without loading SDK assemblies.
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using Mono.Cecil;

if (args.Length != 2) {
    Console.Error.WriteLine("Usage: NodeCatalog <com.vrchat.worlds.zip> <output.txt>");
    return 2;
}
try {
    using var zip = ZipFile.OpenRead(args[0]);
    var package = zip.GetEntry("package.json") ?? throw new InvalidDataException("The ZIP is missing package.json.");
    using var metadata = package.Open();
    using var manifest = JsonDocument.Parse(metadata);
    if (manifest.RootElement.GetProperty("name").GetString() != "com.vrchat.worlds")
        throw new InvalidDataException("Expected the VRChat Worlds SDK.");
    var version = manifest.RootElement.GetProperty("version").GetString();
    var rows = new SortedDictionary<string, string>(StringComparer.Ordinal);
    void Add(string name, IEnumerable<string> ports) {
        var row = string.Join("\t", new[] { name }.Concat(ports));
        if (rows.TryGetValue(name, out var previous) && previous != row)
            throw new InvalidDataException($"Conflicting definitions for {name}");
        rows[name] = row;
    }

    foreach (var entry in zip.Entries) {
        if (entry.FullName.EndsWith(".dll", StringComparison.OrdinalIgnoreCase)) {
            // Cecil needs a seekable stream. Native plug-ins have no CLI metadata.
            using var stream = new MemoryStream();
            using (var source = entry.Open()) source.CopyTo(stream);
            stream.Position = 0;
            ModuleDefinition module;
            try { module = ModuleDefinition.ReadModule(stream); }
            catch (BadImageFormatException) { continue; }
            using (module) CompiledRegistries.Read(module, Add);
        } else if (entry.FullName.EndsWith(".cs", StringComparison.OrdinalIgnoreCase)) {
            using var reader = new StreamReader(entry.Open());
            SourceRegistries.Read(reader.ReadToEnd(), entry.FullName, Add);
        }
    }
    if (rows.Count == 0) throw new InvalidDataException("No node registries found.");
    var destination = Path.GetFullPath(args[1]);
    Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
    var tmp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
    try {
        using (var writer = new StreamWriter(tmp, false, new UTF8Encoding(false)) { NewLine = "\n" }) {
            writer.WriteLine("# wasdon-nodes-v1\t" + version);
            foreach (var row in rows.Values) writer.WriteLine(row);
        }
        File.Move(tmp, destination, true);
    } finally { File.Delete(tmp); }
    Console.WriteLine($"Exported {rows.Count} nodes for Worlds SDK {version}");
    return 0;
} catch (Exception error) {
    Console.Error.WriteLine(error.Message);
    return 1;
}
