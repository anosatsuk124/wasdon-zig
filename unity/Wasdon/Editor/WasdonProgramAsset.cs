using System;
using System.Collections.Generic;
using Stopwatch = System.Diagnostics.Stopwatch;
using System.IO;
using System.Reflection;
using System.Text.RegularExpressions;
using UnityEditor;
using UnityEngine;
using VRC.Udon;
using VRC.Udon.Common;
using VRC.Udon.Common.Interfaces;
using VRC.Udon.Editor;
using VRC.Udon.Editor.ProgramSources;
using VRC.Udon.Editor.ProgramSources.Attributes;
using VRC.Udon.EditorBindings;
using VRC.Udon.ProgramSources;
using VRC.Udon.UAssembly.Assembler;
using VRC.Udon.UAssembly.Interfaces;
using Wasdon;

[assembly: UdonProgramSourceNewMenu(typeof(WasdonProgramAsset), "Wasdon Assembly Program Asset")]

namespace Wasdon
{
    /// <summary>
    /// Udon Assembly program source for wasdon-zig output.
    ///
    /// The stock Udon Assembly Program Asset assembles into a 512-slot heap,
    /// whatever the program needs, and fails with "Address: '512' is larger
    /// than the UdonVM's heap size of '512'." on anything bigger. This asset
    /// assembles with a heap sized from the assembly itself: the
    /// "# wasdon-zig heap-size: N" line the translator writes, or, for
    /// assembly from elsewhere, a count of its variables and distinct string
    /// literals (which is what the assembler allocates).
    ///
    /// The assembly can be embedded in the asset or kept in a text file
    /// (assemblySource). With a text file, re-running the translator and
    /// letting Unity reimport is all it takes to update the program.
    /// </summary>
    [CreateAssetMenu(menuName = "VRChat/Udon/Wasdon Assembly Program Asset", fileName = "New Wasdon Assembly Program Asset")]
    public class WasdonProgramAsset : UdonAssemblyProgramAsset
    {
        /// The heap the stock assembler uses; never go below it.
        private const uint DefaultHeapSize = 512;
        /// UdonHeap clamps its capacity to this.
        private const uint MaximumHeapSize = 1048576;

        [Tooltip("Text file holding the Udon Assembly (.uasm.txt). When set, it replaces the embedded assembly on every refresh.")]
        public TextAsset assemblySource;

        public enum SourceKind { AssemblyText, WasmFile, WasdonProject }
        [SerializeField] private SourceKind sourceKind;
        [SerializeField] private WasdonProgramAsset wasmSource;
        [SerializeField] private TextAsset projectSource;
        [SerializeField, HideInInspector] private string projectGuid;
        [SerializeField] private string projectManifest;
        internal bool HasProject => sourceKind == SourceKind.WasdonProject || projectSource != null || !string.IsNullOrEmpty(projectGuid) || !string.IsNullOrEmpty(projectManifest);
        public string ProjectPath => projectSource != null ? AssetDatabase.GetAssetPath(projectSource) : projectManifest;
        public enum Profile { Release, Debug }
        [SerializeField] private Profile buildProfile;
        [SerializeField] private string lastBuildUtc;
        [SerializeField] private string lastCommand;
        [SerializeField] private double lastBuildSeconds;
        [SerializeField] private string wasmPath;
        [SerializeField, HideInInspector] private bool importedWasm;

        public Profile BuildProfile { get => buildProfile; set => buildProfile = value; }
        public string LastBuildUtc => lastBuildUtc;
        public string LastCommand => lastCommand;
        public string WasmPath => wasmPath;
        internal bool HasExternalWasm => !importedWasm && !string.IsNullOrWhiteSpace(wasmPath);
        internal bool ImportedWasm => importedWasm;
        internal bool HasBuildInputs => !importedWasm && (HasProject || HasExternalWasm || sourceKind == SourceKind.WasmFile);
        internal string ImportedSourcePath => wasmSource != null ? AssetDatabase.GetAssetPath(wasmSource) : null;
        public bool BuildSucceeded => string.IsNullOrEmpty(assemblyError) &&
            (program != null || (importedWasm && serializedUdonProgramAsset != null));
        public override AbstractSerializedUdonProgramAsset SerializedProgramAsset =>
            importedWasm ? serializedUdonProgramAsset : base.SerializedProgramAsset;
        public string BuildError => assemblyError;
        internal VRC.SDKBase.Networking.SyncType SyncMode { get; private set; }

        public void SetProject(TextAsset source)
        {
            sourceKind = source != null ? SourceKind.WasdonProject : SourceKind.AssemblyText;
            wasmSource = null;
            wasmPath = null;
            projectSource = source;
            projectGuid = source == null ? null : AssetDatabase.AssetPathToGUID(AssetDatabase.GetAssetPath(source));
            projectManifest = source == null ? null : AssetDatabase.GetAssetPath(source);
            assembledRevision = default;
        }

        public void SetProjectPath(string folderOrManifest)
        {
            SetProject(null);
            if (string.IsNullOrWhiteSpace(folderOrManifest)) return;
            string manifest = Path.GetFileName(folderOrManifest) == "wasdon.json"
                ? folderOrManifest : Path.Combine(folderOrManifest, "wasdon.json");
            string relative = WasdonSdk.RelativePath(manifest);
            if (relative.StartsWith("Assets/", StringComparison.Ordinal))
                SetProject(AssetDatabase.LoadAssetAtPath<TextAsset>(relative));
            projectManifest = relative;
            sourceKind = SourceKind.WasdonProject;
        }

        private Stopwatch BeginBuild()
        {
            lastCommand = "";
            lastBuildUtc = DateTime.UtcNow.ToString("u");
            return Stopwatch.StartNew();
        }

        private string RunBuildCommand(params string[] args)
        {
            if (!string.IsNullOrEmpty(lastCommand)) lastCommand += "\n";
            lastCommand += WasdonSdk.FormatCommand(args);
            return WasdonSdk.Run(args);
        }

        public void SetWasmPath(string path)
        {
            SetProject(null);
            sourceKind = SourceKind.WasmFile;
            wasmPath = string.IsNullOrWhiteSpace(path) ? null : WasdonSdk.RelativePath(path);
        }

        internal void ImportWasm(string path, SerializedUdonProgramAsset runtimeAsset)
        {
            // Keep the executable subasset and its local ID stable across reimports.
            // The SDK's default accessor creates a separate .asset and refreshes
            // the AssetDatabase, which cannot run inside a ScriptedImporter.
            importedWasm = true;
            serializedUdonProgramAsset = runtimeAsset;
            var clock = BeginBuild();
            try
            {
                CompileWasm(path);
                runtimeAsset.StoreProgram(program, null);
            }
            catch (Exception e)
            {
                program = null;
                assemblyError = path + "\n" + e.GetBaseException().Message;
            }
            finally { lastBuildSeconds = clock.Elapsed.TotalSeconds; }
        }

        private void CompileWasm(string source)
        {
            string input = importedWasm ? WasdonSdk.PhysicalPath(source) : Path.GetFullPath(source);
            string metadata = Path.ChangeExtension(input, ".udon_meta.json");
            if (!importedWasm)
                WasdonSourceWatch.Track(AssetDatabase.GetAssetPath(this), new[] { input, metadata });
            Directory.CreateDirectory(WasdonSdk.Root);
            string output = Path.Combine(WasdonSdk.Root, Guid.NewGuid().ToString("N") + ".uasm");
            try
            {
                if (File.Exists(metadata)) RunBuildCommand("translate", input, "--meta", metadata, "-o", output);
                else RunBuildCommand("translate", input, "-o", output);
                RunBuildCommand("check", output);
                AssembleOutput(File.ReadAllText(output));
            }
            finally { if (File.Exists(output)) File.Delete(output); }
        }

        private void AssembleOutput(string generated)
        {
            uint required = RequiredHeapSize(generated);
            if (required > MaximumHeapSize) throw new InvalidDataException("Udon heap exceeds its capacity.");
            heapSize = Math.Max(required, DefaultHeapSize);
            program = Assemble(generated, heapSize);
            assemblyError = null;
        }

        [SerializeField, HideInInspector]
        private uint heapSize;

        [SerializeField, HideInInspector]
        private Hash128 assembledRevision;

        /// Heap slots the current assembly was given.
        public uint HeapSize => heapSize;

        protected override void RefreshProgramImpl()
        {
            if (importedWasm)
            {
                if (program == null && string.IsNullOrEmpty(assemblyError))
                    program = serializedUdonProgramAsset?.RetrieveProgram();
                return;
            }
            if (HasBuildInputs)
            {
                string path = AssetDatabase.GetAssetPath(this);
                var clock = BeginBuild();
                try
                {
                    if (!HasProject)
                    {
                        if (wasmSource != null)
                        {
                            if (!wasmSource.ImportedWasm || !wasmSource.BuildSucceeded)
                                throw new InvalidDataException(wasmSource.BuildError ?? "Select an imported .wasm file.");
                            // The .wasm importer translated and checked this module.
                            // Store its executable under the legacy program asset GUID too.
                            program = wasmSource.SerializedProgramAsset.RetrieveProgram();
                            if (program == null) throw new InvalidDataException("The imported WebAssembly module has no executable.");
                            heapSize = wasmSource.HeapSize;
                            lastCommand = wasmSource.lastCommand;
                            lastBuildUtc = wasmSource.lastBuildUtc;
                            assemblyError = null;
                        }
                        else if (HasExternalWasm) CompileWasm(wasmPath);
                        else throw new FileNotFoundException("Assign the imported WebAssembly module or its path.");
                        return;
                    }
                    string manifest = ProjectPath;
                    if (string.IsNullOrEmpty(manifest)) throw new FileNotFoundException("Assign a wasdon.json project to " + path);
                    WasdonSourceWatch.WatchProject(path, manifest);
                    if (!File.Exists(manifest)) throw new FileNotFoundException("Project manifest missing: " + manifest);
                    var args = WasdonSdk.ProjectBuildArgs(manifest, path, buildProfile.ToString().ToLowerInvariant());
                    var build = JsonUtility.FromJson<WasdonSdk.BuildResult>(RunBuildCommand(args));
                    WasdonSourceWatch.Track(path, build.dependencies);

                    AssembleOutput(File.ReadAllText(build.assembly));
                    var mode = build.metadata == null ? null :
                        JsonUtility.FromJson<WasdonSdk.Metadata>(File.ReadAllText(build.metadata)).behaviour?.syncMode;
                    SyncMode = mode == "manual" ? VRC.SDKBase.Networking.SyncType.Manual :
                        mode == "continuous" ? VRC.SDKBase.Networking.SyncType.Continuous : VRC.SDKBase.Networking.SyncType.None;
                }
                catch (Exception e)
                {
                    program = null;
                    assemblyError = (HasExternalWasm ? wasmPath : ProjectPath) + "\n" + e.GetBaseException().Message;
                    EditorUtility.SetDirty(this);
                    Debug.LogError(assemblyError, this);
                }
                finally { lastBuildSeconds = wasmSource != null ? wasmSource.lastBuildSeconds : clock.Elapsed.TotalSeconds; }
                return;
            }
            Hash128 revision = assemblySource != null
                ? AssetDatabase.GetAssetDependencyHash(AssetDatabase.GetAssetPath(assemblySource))
                : default;
            if (revision.isValid && assembledRevision == revision)
            {
                if (program == null && serializedUdonProgramAsset != null)
                    program = serializedUdonProgramAsset.RetrieveProgram();
                if (program != null) return;
            }

            // A file-backed program can be very large. Keep only the
            // TextAsset reference in the serialized program source.
            string assembly = assemblySource != null ? assemblySource.text : udonAssembly;
            if (string.IsNullOrWhiteSpace(assembly))
            {
                program = null;
                assemblyError = "No assembly. Assign an Assembly Source or load a .uasm file.";
                return;
            }

            try
            {
                uint required = RequiredHeapSize(assembly);
                if (required > MaximumHeapSize)
                {
                    throw new InvalidOperationException(
                        $"The program needs {required} heap slots; the Udon VM supports at most {MaximumHeapSize}.");
                }

                heapSize = Math.Max(required, DefaultHeapSize);
                program = Assemble(assembly, heapSize);
                assembledRevision = revision;
                assemblyError = null;
            }
            catch (Exception e)
            {
                program = null;
                assemblyError = e.InnerException != null ? $"{e.Message}\n{e.InnerException.Message}" : e.Message;
                Debug.LogException(e, this);
            }
        }

        /// <summary>
        /// Heap slots the assembler will allocate for this text: one per
        /// declared variable plus one per distinct string literal used as an
        /// instruction operand.
        /// </summary>
        public static uint RequiredHeapSize(string assembly)
        {
            Match declared = Regex.Match(assembly, @"#\s*wasdon-zig heap-size:\s*(\d+)");
            if (declared.Success && uint.TryParse(declared.Groups[1].Value, out uint n))
            {
                return n;
            }

            uint variables = 0;
            var literals = new HashSet<string>();
            bool inData = false;
            bool inCode = false;
            foreach (string rawLine in assembly.Split('\n'))
            {
                string line = rawLine.Trim();
                if (line.Length == 0 || line[0] == '#') continue;
                if (line.StartsWith(".data_start")) { inData = true; continue; }
                if (line.StartsWith(".data_end")) { inData = false; continue; }
                if (line.StartsWith(".code_start")) { inCode = true; continue; }
                if (line.StartsWith(".code_end")) { inCode = false; continue; }

                if (inData && line[0] != '.' && line.Contains(": %"))
                {
                    variables++;
                }
                else if (inCode)
                {
                    int open = line.IndexOf('"');
                    int close = line.LastIndexOf('"');
                    if (open >= 0 && close > open) literals.Add(line.Substring(open, close - open + 1));
                }
            }

            return variables + (uint)literals.Count;
        }

        private static readonly FieldInfo TypeResolverGroupField =
            typeof(UdonEditorInterface).GetField("_typeResolverGroup", BindingFlags.NonPublic | BindingFlags.Instance);

        private static readonly PropertyInfo EditorInterfaceProperty =
            typeof(UdonEditorManager).GetProperty("UdonEditorInterface", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);

        /// Assemble with a heap of exactly `size` slots. The SDK's own entry
        /// point (UdonEditorManager.Assemble) offers no way to choose the
        /// size, so this builds an assembler around a custom heap factory,
        /// the way UdonSharp does.
        private static IUdonProgram Assemble(string assembly, uint size)
        {
            // Reuse the SDK's lazily initialized interface. Creating our
            // own here can race the SDK's background node registration
            // while Unity imports program assets.
            var editorInterface = EditorInterfaceProperty?.GetValue(UdonEditorManager.Instance) as UdonEditorInterface;
            if (editorInterface == null)
            {
                editorInterface = new UdonEditorInterface();
                editorInterface.AddTypeResolver(new UdonBehaviourTypeResolver());
            }
            var factory = new FixedHeapFactory(size);

            if (TypeResolverGroupField?.GetValue(editorInterface) is IUAssemblyTypeResolver resolver)
            {
                return new UAssemblyAssembler(factory, resolver).Assemble(assembly);
            }

            // Older or newer SDKs without that field: let the editor
            // interface build its own assembler around our factory.
            var custom = new UdonEditorInterface(null, factory, null, null, null, null, null, null, null);
            custom.AddTypeResolver(new UdonBehaviourTypeResolver());
            return custom.Assemble(assembly);
        }

        private sealed class FixedHeapFactory : IUdonHeapFactory
        {
            private readonly uint _size;

            public FixedHeapFactory(uint size)
            {
                _size = size;
            }

            public IUdonHeap ConstructUdonHeap()
            {
                return new UdonHeap(_size);
            }

            public IUdonHeap ConstructUdonHeap(uint heapSize)
            {
                return new UdonHeap(Math.Max(heapSize, _size));
            }
        }

        internal void DrawBuildDetails()
        {
            if (!HasProject) EditorGUILayout.LabelField("Build profile", "As compiled in the .wasm");
            if (!string.IsNullOrEmpty(lastBuildUtc))
                EditorGUILayout.LabelField("Last build (UTC)", lastBuildUtc + "  (" + lastBuildSeconds.ToString("F2") + " s)");
            if (!string.IsNullOrEmpty(lastCommand))
            {
                EditorGUILayout.LabelField("CLI command");
                EditorGUILayout.SelectableLabel(lastCommand, EditorStyles.wordWrappedLabel,
                    GUILayout.MinHeight(EditorGUIUtility.singleLineHeight * (lastCommand.Contains("\n") ? 4 : 2)));
            }
        }

        protected override void DrawProgramSourceGUI(UdonBehaviour udonBehaviour, ref bool dirty)
        {
            DrawAssemblyErrorTextArea();
            DrawPublicVariables(udonBehaviour, ref dirty);
            DrawAssemblyTextArea(!Application.isPlaying, ref dirty);
        }

        /// The stock inspector shows the assembly in an editable text area
        /// and a full disassembly below it. Translated programs run to
        /// megabytes of text, which makes that unusable, so this shows a
        /// summary and file operations instead.
        protected override void DrawAssemblyTextArea(bool allowEditing, ref bool dirty)
        {
            EditorGUILayout.LabelField("Wasdon Assembly", EditorStyles.boldLabel);
            if (importedWasm)
            {
                DrawBuildDetails();
                EditorGUILayout.LabelField("WebAssembly module", AssetDatabase.GetAssetPath(this));
                EditorGUILayout.LabelField("Heap size", heapSize + " slots");
                return;
            }
            var kind = HasProject ? SourceKind.WasdonProject : HasExternalWasm || wasmSource != null ? SourceKind.WasmFile : sourceKind;
            using (new EditorGUI.DisabledScope(!allowEditing))
            {
                var selected = (SourceKind)EditorGUILayout.EnumPopup("Source", kind);
                if (selected != kind)
                {
                    Undo.RecordObject(this, "Change Wasdon source");
                    SetProject(null);
                    sourceKind = selected;
                    dirty = true;
                    kind = selected;
                    UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                }
                if (kind == SourceKind.WasdonProject)
                {
                    var source = (TextAsset)EditorGUILayout.ObjectField("Project manifest", projectSource, typeof(TextAsset), false);
                    string current = ProjectPath ?? "";
                    string chosen = EditorGUILayout.DelayedTextField("Project path", current);
                    if (GUILayout.Button("Choose project folder…"))
                    {
                        string folder = EditorUtility.OpenFolderPanel("Folder containing wasdon.json", "", "");
                        if (!string.IsNullOrEmpty(folder)) chosen = folder;
                    }
                    var profile = (Profile)EditorGUILayout.EnumPopup("Build profile", buildProfile);
                    if (source != projectSource || chosen != current || profile != buildProfile)
                    {
                        Undo.RecordObject(this, "Change Wasdon build");
                        if (source != projectSource) SetProject(source);
                        else if (chosen != current) SetProjectPath(chosen);
                        sourceKind = kind;
                        buildProfile = profile;
                        dirty = true;
                        UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                    }
                    DrawBuildDetails();
                    if (GUILayout.Button("Rebuild project")) UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                    return;
                }
                if (kind == SourceKind.WasmFile)
                {
                    var module = (WasdonProgramAsset)EditorGUILayout.ObjectField("Imported .wasm", wasmSource, typeof(WasdonProgramAsset), false);
                    string newPath = EditorGUILayout.DelayedTextField("External module path", wasmPath ?? "");
                    if (GUILayout.Button("Choose .wasm file…"))
                    {
                        string chosen = EditorUtility.OpenFilePanel("WebAssembly module", "", "wasm");
                        if (!string.IsNullOrEmpty(chosen)) newPath = chosen;
                    }
                    if (newPath != (wasmPath ?? "") || module != wasmSource)
                    {
                        Undo.RecordObject(this, "Change WebAssembly module");
                        if (newPath != (wasmPath ?? "")) SetWasmPath(newPath);
                        else { wasmSource = module; wasmPath = null; }
                        dirty = true;
                        UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                    }
                    DrawBuildDetails();
                    if (GUILayout.Button("Refresh WebAssembly program"))
                    {
                        if (wasmSource != null) AssetDatabase.ImportAsset(ImportedSourcePath, ImportAssetOptions.ForceUpdate);
                        UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                    }
                    WasdonExamples.DrawJuliaProjectButton(this);
                    return;
                }
                EditorGUI.BeginChangeCheck();
                var newSource = (TextAsset)EditorGUILayout.ObjectField("Assembly Source", assemblySource, typeof(TextAsset), false);
                if (EditorGUI.EndChangeCheck())
                {
                    Undo.RecordObject(this, "Change Assembly Source");
                    if (newSource == null && assemblySource != null)
                        udonAssembly = assemblySource.text;
                    assemblySource = newSource;
                    dirty = true;
                    UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                }
            }

            string length = assemblySource != null
                ? $"{assemblySource.dataSize:N0} bytes"
                : $"{udonAssembly?.Length ?? 0:N0} characters";
            EditorGUILayout.LabelField("Assembly size", length);
            EditorGUILayout.LabelField("Heap size", heapSize == 0 ? "not assembled" : $"{heapSize:N0} slots");

            using (new EditorGUILayout.HorizontalScope())
            {
                using (new EditorGUI.DisabledScope(!allowEditing))
                {
                    if (GUILayout.Button("Load .uasm..."))
                    {
                        string path = EditorUtility.OpenFilePanel("Load Udon Assembly", "", "uasm,txt");
                        if (!string.IsNullOrEmpty(path))
                        {
                            Undo.RecordObject(this, "Load Assembly");
                            assemblySource = null;
                            udonAssembly = System.IO.File.ReadAllText(path);
                            dirty = true;
                            UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                        }
                    }

                    if (GUILayout.Button("Reassemble"))
                    {
                        assembledRevision = default;
                        UdonEditorManager.Instance.QueueAndRefreshProgram(this);
                    }
                }

                if (GUILayout.Button("Copy Assembly"))
                {
                    EditorGUIUtility.systemCopyBuffer = assemblySource != null ? assemblySource.text : udonAssembly;
                }
            }
        }
    }

    [CustomEditor(typeof(WasdonProgramAsset))]
    internal sealed class WasdonProgramAssetEditor : UdonProgramAssetEditor { }

    /// Reassembles a WasdonProgramAsset when it, or the text file it reads,
    /// is imported or changed.
    internal sealed class WasdonAssetPostprocessor : AssetPostprocessor
    {
        private static void OnPostprocessAllAssets(string[] imported, string[] deleted, string[] moved, string[] movedFrom)
        {
            if (imported.Length + deleted.Length + moved.Length + movedFrom.Length == 0) return;
            var changed = new HashSet<string>(imported);
            changed.UnionWith(deleted);
            changed.UnionWith(moved);
            changed.UnionWith(movedFrom);

            // Deferred: program sources cannot be refreshed in the middle of
            // an import.
            EditorApplication.delayCall += () =>
            {
                foreach (string guid in AssetDatabase.FindAssets("t:" + nameof(WasdonProgramAsset)))
                {
                    string path = AssetDatabase.GUIDToAssetPath(guid);
                    var asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(path);
                    if (asset == null) continue;
                    if (asset.ImportedWasm) continue;
                    if (asset.HasBuildInputs)
                    {
                        if (WasdonSourceWatch.Changed(asset, changed)) asset.RefreshProgram();
                        continue;
                    }

                    string sourcePath = asset.assemblySource != null ? AssetDatabase.GetAssetPath(asset.assemblySource) : null;
                    if (changed.Contains(path) || (sourcePath != null && changed.Contains(sourcePath)))
                    {
                        UdonEditorManager.Instance.QueueAndRefreshProgram(asset);
                    }
                }
            };
        }
    }
}
