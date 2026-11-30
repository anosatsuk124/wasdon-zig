using System;
using System.Diagnostics;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using UnityEditor;
using UnityEngine;
using VRC.SDKBase;
using VRC.Udon;
using Object = UnityEngine.Object;

namespace Wasdon
{
    internal static class WasdonSdk
    {
        internal const string Package = "io.github.anosatsuk124.wasdon";
        internal static readonly string Root = Path.GetFullPath("Library/Wasdon");
        internal static bool Windows => Application.platform == RuntimePlatform.WindowsEditor;
        private static string activeExecutable;
        internal static string Executable => activeExecutable ?? ConfiguredExecutable;
        private static string ProjectExecutable => Path.Combine(Root, "SDK", "bin", Windows ? "wasdon.exe" : "wasdon");
        private static string ConfiguredExecutable
        {
            get
            {
                var configured = Environment.GetEnvironmentVariable("WASDON_CLI") ??
                    EditorPrefs.GetString(ProjectCliPreference, "");
                if (!string.IsNullOrEmpty(configured) &&
                    (!Path.IsPathRooted(configured) || File.Exists(configured) || !File.Exists(ProjectExecutable)))
                    return configured;
                return File.Exists(ProjectExecutable) ? ProjectExecutable : EditorPrefs.GetString("Wasdon.Cli", "wasdon");
            }
        }

        internal static string ProjectCliPreference => "Wasdon.Cli." + Application.dataPath;

        // ProcessStartInfo.ArgumentList is unavailable in Unity's .NET profile.
        private static string Quote(string arg)
        {
            var result = new StringBuilder("\"");
            int slashes = 0;
            foreach (char c in arg)
            {
                if (c == '\\') { slashes++; continue; }
                result.Append('\\', c == '"' ? slashes * 2 + 1 : slashes);
                result.Append(c);
                slashes = 0;
            }
            return result.Append('\\', slashes * 2).Append('"').ToString();
        }

        internal static string ProcessOutput(string exe, params string[] args)
        {
            var settings = new ProcessStartInfo(exe, string.Join(" ", args.Select(Quote))) {
                WorkingDirectory = Path.GetFullPath("."), UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true
            };
            using (var process = Process.Start(settings))
            {
                var output = process.StandardOutput.ReadToEndAsync();
                var error = process.StandardError.ReadToEndAsync();
                process.WaitForExit();
                if (process.ExitCode != 0) throw new InvalidOperationException(error.Result.Trim() + "\n" + output.Result.Trim());
                return output.Result;
            }
        }
        internal static string Run(params string[] args)
        {
            WasdonNodeExporter.EnsureProjectCatalog();
            return ProcessOutput(Executable, args);
        }

        /// Run a long command with a cancellable progress bar (none in batch
        /// mode). `expectedSeconds` only paces the bar.
        internal static string RunWithProgress(string title, string info, float expectedSeconds, string exe, params string[] args)
        {
            var settings = new ProcessStartInfo(exe, string.Join(" ", args.Select(Quote))) {
                WorkingDirectory = Path.GetFullPath("."), UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true
            };
            var output = new StringBuilder();
            var error = new StringBuilder();
            using (var process = new Process { StartInfo = settings })
            {
                process.OutputDataReceived += (_, e) => { if (e.Data != null) lock (output) output.AppendLine(e.Data); };
                process.ErrorDataReceived += (_, e) => { if (e.Data != null) lock (error) error.AppendLine(e.Data); };
                process.Start();
                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                var clock = Stopwatch.StartNew();
                try
                {
                    while (!process.WaitForExit(100))
                    {
                        if (Application.isBatchMode) continue;
                        float done = Mathf.Min(0.95f, (float)clock.Elapsed.TotalSeconds / Mathf.Max(1f, expectedSeconds));
                        if (EditorUtility.DisplayCancelableProgressBar(title, info + "  (" + clock.Elapsed.TotalSeconds.ToString("F0") + " s)", done))
                        {
                            try { process.Kill(); } catch (InvalidOperationException) { }
                            throw new OperationCanceledException(title + " was cancelled.");
                        }
                    }
                    process.WaitForExit();
                }
                finally
                {
                    if (!Application.isBatchMode) EditorUtility.ClearProgressBar();
                }
                lock (output) lock (error)
                {
                    if (process.ExitCode != 0)
                        throw new InvalidOperationException((error.ToString().Trim() + "\n" + output.ToString().Trim()).Trim());
                    return output.ToString();
                }
            }
        }

        internal struct CliStatus
        {
            public bool Ok;
            public string Path, Version, Error;
        }

        /// Ask the configured or project CLI for its version.
        internal static CliStatus Probe()
        {
            var status = Probe(ConfiguredExecutable);
            if (!status.Ok && File.Exists(ProjectExecutable) && status.Path != ProjectExecutable)
                status = Probe(ProjectExecutable);
            activeExecutable = status.Ok ? status.Path : null;
            return status;
        }

        internal static CliStatus Probe(string exe)
        {
            var status = new CliStatus { Path = Resolve(exe) ?? exe };
            try
            {
                var settings = new ProcessStartInfo(status.Path, "version") {
                    WorkingDirectory = Path.GetFullPath("."), UseShellExecute = false, CreateNoWindow = true,
                    RedirectStandardOutput = true, RedirectStandardError = true
                };
                using (var process = Process.Start(settings))
                {
                    var output = process.StandardOutput.ReadToEndAsync();
                    var error = process.StandardError.ReadToEndAsync();
                    if (!process.WaitForExit(15000))
                    {
                        try { process.Kill(); } catch (InvalidOperationException) { }
                        status.Error = exe + " did not answer `version` within 15 s";
                        return status;
                    }
                    process.WaitForExit();
                    status.Version = output.Result.Trim();
                    status.Ok = process.ExitCode == 0 && status.Version.Length > 0;
                    if (!status.Ok) status.Error = (error.Result.Trim() + " " + status.Version).Trim();
                }
            }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception || e is InvalidOperationException || e is IOException)
            {
                status.Error = exe + ": " + e.Message;
            }
            return status;
        }

        /// An absolute path for `exe`, searching PATH for a bare name.
        internal static string Resolve(string exe)
        {
            if (string.IsNullOrEmpty(exe)) return null;
            if (Path.IsPathRooted(exe)) return File.Exists(exe) ? exe : null;
            if (exe.IndexOf('/') >= 0 || exe.IndexOf('\\') >= 0) return File.Exists(exe) ? Path.GetFullPath(exe) : null;
            foreach (string dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
            {
                if (dir.Length == 0) continue;
                foreach (string name in Windows ? new[] { exe, exe + ".exe" } : new[] { exe })
                {
                    string candidate = Path.Combine(dir, name);
                    if (File.Exists(candidate)) return candidate;
                }
            }
            return null;
        }

        /// Library/Wasdon/cli-path.txt: the absolute path of the CLI that
        /// answered, for agents' skill scripts and other tools.
        internal static string CliPathFile => Path.Combine(Root, "cli-path.txt");

        internal static void RecordCliPath(string exe)
        {
            string path = Resolve(exe);
            if (path == null) return;
            path = Path.GetFullPath(path);
            var cli = new FileInfo(path);
            var revision = Hash128.Compute(path + "|" + cli.Length + "|" + cli.LastWriteTimeUtc.Ticks);
            // Register outside the import callback, including after Setup installs
            // or chooses a CLI. A previously failed .wasm then imports again.
            EditorApplication.delayCall += () => AssetDatabase.RegisterCustomDependency(WasdonWasmImporter.CliDependency, revision);
            string text = path + "\n";
            try
            {
                if (File.Exists(CliPathFile) && File.ReadAllText(CliPathFile) == text) return;
                Directory.CreateDirectory(Root);
                File.WriteAllText(CliPathFile, text);
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException)
            {
                UnityEngine.Debug.LogWarning("Wasdon could not write " + CliPathFile + ": " + e.Message);
            }
        }

        internal static string PackageVersion =>
            UnityEditor.PackageManager.PackageInfo.FindForAssetPath("Packages/" + Package + "/package.json")?.version;

        [Serializable] internal class Language { public string id, displayName, root; }
        [Serializable] internal class LanguageList { public Language[] languages; }
        [Serializable] internal class BuildResult { public string wasm, assembly, metadata; public string[] dependencies; }
        [Serializable] internal class Metadata { public Behaviour behaviour; }
        [Serializable] internal class Behaviour { public string syncMode; }

        internal static string PhysicalPath(string assetPath)
        {
            if (assetPath.StartsWith("Packages/", StringComparison.Ordinal))
            {
                var info = UnityEditor.PackageManager.PackageInfo.FindForAssetPath(assetPath);
                if (info != null)
                    return Path.Combine(info.resolvedPath, assetPath.Substring(("Packages/" + info.name + "/").Length));
            }
            return Path.GetFullPath(assetPath);
        }

        internal static string RelativePath(string path) =>
            Path.GetRelativePath(Path.GetFullPath("."), Path.GetFullPath(path)).Replace('\\', '/');

        internal static string FormatCommand(string[] args) =>
            string.Join(" ", new[] { Executable }.Concat(args).Select(arg => arg.Any(char.IsWhiteSpace) || arg.Contains("\"") ? Quote(arg) : arg));

        internal static string[] ProjectBuildArgs(string manifest, string assetPath, string profile)
        {
            string folder = Path.GetDirectoryName(Path.GetFullPath(manifest));
            var args = new List<string> { "build", RelativePath(folder), "--profile", profile,
                "--output", RelativePath(Path.Combine(Root, AssetDatabase.AssetPathToGUID(assetPath))), "--json" };
            // A separately located project may use its own registry. Otherwise
            // let it use the packs that Setup registered in this Unity project.
            if (File.Exists("wasdon.lock.json"))
            {
                var dir = new DirectoryInfo(folder);
                while (dir != null && !File.Exists(Path.Combine(dir.FullName, "wasdon.lock.json"))) dir = dir.Parent;
                if (dir == null) args.AddRange(new[] { "--registry", "." });
            }
            return args.ToArray();
        }

    }

    public sealed class WasdonSetup : EditorWindow
    {
        private WasdonSdk.Language[] languages = Array.Empty<WasdonSdk.Language>();
        private int selected;
        private string error, packSource, projectName = "WasdonWorld";
        private WasdonSdk.CliStatus cli;
        [MenuItem("Tools/Wasdon/Setup")]
        public static void Open() => GetWindow<WasdonSetup>("Wasdon Setup");
        private void OnEnable() => RefreshLanguages();
        private void RefreshLanguages()
        {
            cli = WasdonSdk.Probe();
            if (cli.Ok) WasdonSdk.RecordCliPath(cli.Path);
            try {
                languages = JsonUtility.FromJson<WasdonSdk.LanguageList>(WasdonSdk.Run("language", "list", "--json")).languages;
                selected = Mathf.Clamp(selected, 0, Math.Max(0, languages.Length - 1));
                error = null;
            } catch (Exception e) { error = e.Message; }
        }
        private void OnGUI()
        {
            string package = WasdonSdk.PackageVersion;
            if (cli.Ok)
            {
                bool matches = package == null || cli.Version == package;
                EditorGUILayout.HelpBox("Wasdon CLI " + cli.Version + (matches ? "" : " (package " + package + ")") + "\n" + cli.Path,
                    matches ? MessageType.Info : MessageType.Warning);
            }
            else
            {
                EditorGUILayout.HelpBox("No working Wasdon CLI. " + cli.Error +
                    "\nInstall the release CLI into Library/Wasdon/SDK, or choose an executable.", MessageType.Warning);
            }
            if (!string.IsNullOrEmpty(error)) EditorGUILayout.HelpBox(error, MessageType.Error);
            using (new EditorGUILayout.HorizontalScope())
            {
                if (GUILayout.Button("Install release CLI")) Attempt(Install);
                if (GUILayout.Button("Choose CLI…")) {
                    string chosen = EditorUtility.OpenFilePanel("Wasdon executable", "", "");
                    if (!string.IsNullOrEmpty(chosen)) { EditorPrefs.SetString(WasdonSdk.ProjectCliPreference, chosen); RefreshLanguages(); }
                }
                if (GUILayout.Button("Refresh")) RefreshLanguages();
            }
            packSource = EditorGUILayout.TextField("Pack directory or ZIP URL", packSource);
            using (new EditorGUI.DisabledScope(string.IsNullOrWhiteSpace(packSource)))
                if (GUILayout.Button("Add language pack")) Attempt(() => { WasdonSdk.Run("language", "add", packSource); RefreshLanguages(); });
            if (languages.Length == 0) return;
            selected = EditorGUILayout.Popup("Language", selected, languages.Select(p => p.displayName).ToArray());
            projectName = EditorGUILayout.TextField("Project name", projectName);
            if (GUILayout.Button("Create world behaviour")) Attempt(() => Create(languages[selected].id, projectName));
        }
        private void Attempt(Action action)
        {
            try { error = null; action(); } catch (Exception e) { error = e.Message; }
        }
        private void Install()
        {
            InstallReleaseCli();
            RefreshLanguages();
        }
        /// Install the CLI release matching the package into Library/Wasdon/SDK
        /// and record its path in Library/Wasdon/cli-path.txt.
        public static void InstallReleaseCli()
        {
            var package = UnityEditor.PackageManager.PackageInfo.FindForAssetPath("Packages/" + WasdonSdk.Package + "/package.json");
            if (package == null) throw new InvalidOperationException("Install the Wasdon VPM package to use the release installer.");
            string scripts = Path.Combine(package.resolvedPath, "Tools~");
            string dest = Path.Combine(WasdonSdk.Root, "SDK");
            const string title = "Installing the Wasdon CLI";
            string info = "Downloading release v" + package.version + " into Library/Wasdon/SDK";
            if (WasdonSdk.Windows)
                WasdonSdk.RunWithProgress(title, info, 30, "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", Path.Combine(scripts, "install.ps1"), "-Prefix", dest, "-Version", "v" + package.version);
            else
                WasdonSdk.RunWithProgress(title, info, 30, "/bin/sh", Path.Combine(scripts, "install.sh"), "--prefix", dest, "--version", "v" + package.version);
            string exe = Path.Combine(dest, "bin", WasdonSdk.Windows ? "wasdon.exe" : "wasdon");
            if (!File.Exists(exe)) throw new FileNotFoundException("The installer finished without " + exe);
            var installed = WasdonSdk.Probe(exe);
            if (!installed.Ok || installed.Version != package.version)
                throw new InvalidDataException("Expected CLI " + package.version + " at " + exe +
                    ", received " + (installed.Ok ? installed.Version : installed.Error));
            EditorPrefs.DeleteKey(WasdonSdk.ProjectCliPreference);
            WasdonSdk.RecordCliPath(exe);
        }
        public static WasdonProgramAsset Create(string language, string name)
        {
            if (string.IsNullOrWhiteSpace(name) || name == "." || name == ".." || name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 || name.Contains("/") || name.Contains("\\"))
                throw new ArgumentException("Choose a project folder name.");
            string project = "Assets/" + name;
            WasdonSdk.Run("init", Path.GetFullPath(project), "--lang", language, "--registry", Path.GetFullPath("."));
            AssetDatabase.Refresh(ImportAssetOptions.ForceSynchronousImport);
            var asset = CreateInstance<WasdonProgramAsset>();
            asset.SetProject(AssetDatabase.LoadAssetAtPath<TextAsset>(project + "/wasdon.json"));
            AssetDatabase.CreateAsset(asset, project + "/Program.asset");
            asset.RefreshProgram();
            if (!asset.BuildSucceeded) throw new InvalidOperationException(asset.BuildError);
            var go = GameObject.CreatePrimitive(PrimitiveType.Cube);
            go.name = name;
            Undo.RegisterCreatedObjectUndo(go, "Create Wasdon behaviour");
            var udon = Undo.AddComponent<UdonBehaviour>(go);
            udon.programSource = asset;
            var serialized = new SerializedObject(udon);
            serialized.FindProperty("serializedProgramAsset").objectReferenceValue = asset.SerializedProgramAsset;
            serialized.ApplyModifiedPropertiesWithoutUndo();
            udon.SyncMethod = asset.SyncMode;
            var symbols = asset.SerializedProgramAsset.RetrieveProgram().SymbolTable;
            if (symbols.HasExportedSymbol("switchOn") && symbols.HasExportedSymbol("target") &&
                symbols.GetSymbolType("target") == typeof(GameObject))
            {
                var indicator = GameObject.CreatePrimitive(PrimitiveType.Sphere);
                indicator.name = "Switch indicator";
                indicator.transform.SetParent(go.transform, false);
                indicator.transform.localPosition = Vector3.up;
                indicator.transform.localScale = Vector3.one * 0.4f;
                Object.DestroyImmediate(indicator.GetComponent<Collider>());
                Undo.RegisterCreatedObjectUndo(indicator, "Create switch indicator");
                WasdonExamples.SetVariable(udon, "target", indicator);
            }
            EditorUtility.SetDirty(udon);
            AssetDatabase.SaveAssets();
            Selection.activeGameObject = go;
            return asset;
        }
    }
}
