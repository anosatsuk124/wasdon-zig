using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using UnityEditor;
using PackageInfo = UnityEditor.PackageManager.PackageInfo;
using VRC.Udon.Editor;

namespace Wasdon
{
    public static class WasdonNodeExporter
    {
        internal static readonly string ProjectCatalog = Path.GetFullPath("Library/Wasdon/udon_nodes.txt");
        private static string SdkVersion => PackageInfo.FindForAssetPath("Packages/com.vrchat.worlds/package.json").version;

        [InitializeOnLoadMethod]
        private static void OnEditorLoaded() => EditorApplication.delayCall += EnsureProjectCatalog;

        internal static void EnsureProjectCatalog()
        {
            var version = SdkVersion;
            if (File.Exists(ProjectCatalog))
            {
                using (var reader = File.OpenText(ProjectCatalog))
                    if (reader.ReadLine() == "# wasdon-nodes-v1\t" + version && reader.Peek() >= 0) return;
            }
            Write(ProjectCatalog, version);
        }

        [MenuItem("Tools/Wasdon/Export SDK Node Definitions")]
        public static void Export()
        {
            var path = Environment.GetEnvironmentVariable("WASDON_NODE_OUTPUT") ??
                EditorUtility.SaveFilePanel("Export Worlds SDK node definitions", "", "udon_nodes", "txt");
            if (string.IsNullOrEmpty(path)) return;
            Write(path, SdkVersion);
        }

        private static void Write(string path, string version)
        {
            var rows = new SortedDictionary<string, string>(StringComparer.Ordinal);
            foreach (var node in UdonEditorManager.Instance.GetNodeDefinitions())
            {
                var ports = node.parameters.Select(p => string.Join(":", p.parameterType.ToString().ToLowerInvariant(),
                    p.name, TypeName(p.type)));
                var row = string.Join("\t", new[] { node.fullName }.Concat(ports));
                if (rows.TryGetValue(node.fullName, out var previous) && row != previous)
                    throw new InvalidDataException("Conflicting SDK definitions for " + node.fullName);
                rows[node.fullName] = row;
            }
            if (rows.Count == 0) throw new InvalidDataException("The Worlds SDK returned an empty node registry.");
            Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(path)));
            string temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                using (var writer = new StreamWriter(temporary, false, new UTF8Encoding(false)) { NewLine = "\n" })
                {
                    writer.WriteLine("# wasdon-nodes-v1\t" + version);
                    foreach (var row in rows.Values) writer.WriteLine(row);
                }
                if (File.Exists(path)) File.Replace(temporary, path, null);
                else File.Move(temporary, path);
            }
            finally { File.Delete(temporary); }
        }

        private static string TypeName(Type t)
        {
            if (t == null) return "";
            if (t.IsArray) return TypeName(t.GetElementType()) + "Array";
            if (t.IsByRef) return TypeName(t.GetElementType()) + "Ref";
            if (t.IsGenericParameter) return t.Name;
            var name = (t.IsGenericType ? t.GetGenericTypeDefinition().FullName : t.FullName) ?? t.Name;
            name = name.Split('`')[0].Replace(".", "").Replace("+", "");
            if (t.IsGenericType) name += string.Concat(t.GetGenericArguments().Select(TypeName));
            return name;
        }
    }
}
