using System;
using System.IO;
using UnityEditor;
using UnityEngine;

namespace Wasdon
{
    internal static class WasdonProgramMenus
    {
        [MenuItem("Assets/Create/Wasdon/Program from Project…")]
        private static void FromProject()
        {
            string folder = EditorUtility.OpenFolderPanel("Choose a folder containing wasdon.json", "", "");
            if (string.IsNullOrEmpty(folder)) return;
            if (!File.Exists(Path.Combine(folder, "wasdon.json")))
            {
                EditorUtility.DisplayDialog("Wasdon project", "No wasdon.json in " + folder, "OK");
                return;
            }
            Create(Path.GetFileName(folder), asset => asset.SetProjectPath(folder));
        }

        [MenuItem("Assets/Create/Wasdon/Program from WASM file…")]
        private static void FromWasm()
        {
            string file = EditorUtility.OpenFilePanel("Choose a WebAssembly module", "", "wasm");
            if (string.IsNullOrEmpty(file)) return;
            string relative = WasdonSdk.RelativePath(file);
            if (relative.StartsWith("Assets/", StringComparison.Ordinal))
            {
                AssetDatabase.ImportAsset(relative, ImportAssetOptions.ForceSynchronousImport);
                Selection.activeObject = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(relative);
                return;
            }
            Create(Path.GetFileNameWithoutExtension(file), asset => asset.SetWasmPath(file));
        }

        private static void Create(string name, Action<WasdonProgramAsset> configure)
        {
            string path = EditorUtility.SaveFilePanelInProject("Save Wasdon program", name, "asset", "Choose where to save the Udon program.");
            if (string.IsNullOrEmpty(path)) return;
            var asset = ScriptableObject.CreateInstance<WasdonProgramAsset>();
            configure(asset);
            AssetDatabase.CreateAsset(asset, path);
            asset.RefreshProgram();
            EditorUtility.SetDirty(asset);
            AssetDatabase.SaveAssets();
            Selection.activeObject = asset;
        }
    }
}
