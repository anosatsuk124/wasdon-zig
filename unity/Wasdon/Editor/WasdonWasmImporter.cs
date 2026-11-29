using System.IO;
using UnityEditor;
using UnityEditor.AssetImporters;
using UnityEngine;
using VRC.Udon.ProgramSources;

namespace Wasdon
{
    [ScriptedImporter(1, "wasm")]
    public sealed class WasdonWasmImporter : ScriptedImporter
    {
        internal const string CliDependency = "Wasdon/Translator";
        public override void OnImportAsset(AssetImportContext context)
        {
            string path = context.assetPath;
            context.DependsOnCustomDependency(CliDependency);
            context.DependsOnSourceAsset(Path.ChangeExtension(path, ".udon_meta.json"));
            var source = ScriptableObject.CreateInstance<WasdonProgramAsset>();
            var executable = ScriptableObject.CreateInstance<SerializedUdonProgramAsset>();
            executable.name = Path.GetFileNameWithoutExtension(path) + " (Udon executable)";
            context.AddObjectToAsset("program", source);
            context.AddObjectToAsset("executable", executable);
            context.SetMainObject(source);
            source.ImportWasm(path, executable);
            if (!source.BuildSucceeded) context.LogImportError(source.BuildError);
        }
    }

    [CustomEditor(typeof(WasdonWasmImporter))]
    internal sealed class WasdonWasmImporterEditor : ScriptedImporterEditor
    {
        public override void OnInspectorGUI()
        {
            var importer = (WasdonWasmImporter)target;
            var asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(importer.assetPath);
            if (asset != null)
            {
                asset.DrawBuildDetails();
                if (!string.IsNullOrEmpty(asset.BuildError)) EditorGUILayout.HelpBox(asset.BuildError, MessageType.Error);
                else EditorGUILayout.LabelField("Udon heap", asset.HeapSize + " slots");
            }
            if (GUILayout.Button("Translate and check again")) importer.SaveAndReimport();
            ApplyRevertGUI();
        }
    }
}
