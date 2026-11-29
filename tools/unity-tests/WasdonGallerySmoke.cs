// Copy to Assets/Editor in a disposable Worlds project. See docs/language-packs.md.
using System;
using System.IO;
using System.Linq;
using UdonSharp;
using UdonSharp.Compiler;
using UdonSharpEditor;
using UnityEditor;
using UnityEditor.SceneManagement;
using UnityEngine;
using UnityEngine.UI;
using VRC.Udon;
using Wasdon;

[InitializeOnLoad]
public static class WasdonGallerySmoke
{
    private const string Pending = "Wasdon.GallerySmoke.Play";
    private const string Imported = "Assets/GallerySmoke.wasm";
    private const string External = "Library/GallerySmoke.wasm";
    // A module exporting one empty event, Ping.
    private static readonly byte[] Module = {
        0, 97, 115, 109, 1, 0, 0, 0, 1, 4, 1, 96, 0, 0, 3, 2, 1, 0,
        7, 8, 1, 4, 80, 105, 110, 103, 0, 0, 10, 4, 1, 2, 0, 11
    };
    private static WasdonProgramAsset external;
    private static double deadline;

    static WasdonGallerySmoke()
    {
        EditorApplication.playModeStateChanged += state => {
            if (state != PlayModeStateChange.EnteredPlayMode || !SessionState.GetBool(Pending, false)) return;
            SessionState.EraseBool(Pending);
            EditorApplication.delayCall += Play;
        };
    }

    public static void Run()
    {
        try
        {
            Check(Application.isBatchMode, "Use a disposable project in batch mode");
            EditorSceneManager.NewScene(NewSceneSetup.EmptyScene, NewSceneMode.Single);
            UdonSharpCompilerV1.CompileSync();
            Check(!UdonSharpProgramAsset.AnyUdonSharpScriptHasError(), "UdonSharp compile errors");
            Check(File.Exists(File.ReadAllText("Library/Wasdon/cli-path.txt").Trim()), "Missing CLI pointer");
            var report = WasdonProjectSkill.Install();
            foreach (var agent in WasdonProjectSkill.AgentDirectories)
            foreach (var skill in Directory.GetDirectories(WasdonProjectSkill.SourceDirectory()))
            foreach (string file in Directory.GetFiles(skill, "*", SearchOption.AllDirectories))
            {
                string path = Path.Combine(agent, Path.GetFileName(skill));
                Check(File.Exists(Path.Combine(path, WasdonProjectSkill.ManifestName)), path + " missing its manifest");
                Check(File.ReadAllBytes(file).SequenceEqual(File.ReadAllBytes(Path.Combine(path, file.Substring(skill.Length + 1)))), file);
            }
            Debug.Log("WASDON_GALLERY skills=" + string.Join(",", report.Skills) + " agents=.claude,.agents");
            const string examples = "Packages/io.github.anosatsuk124.wasdon/Examples";
            var binaries = AssetDatabase.FindAssets("t:WasdonProgramAsset", new[] { examples })
                .Select(AssetDatabase.GUIDToAssetPath).Where(path => path.EndsWith(".wasm")).Distinct().ToArray();
            Check(binaries.Length > 0, "No packaged WASM examples");
            foreach (string file in binaries)
            {
                var asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(Path.ChangeExtension(file, ".asset"));
                Check(asset && new SerializedObject(asset).FindProperty("wasmSource").objectReferenceValue ==
                      AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(file), "Missing WASM source on " + file);
                asset.RefreshProgram();
                Check(asset.BuildSucceeded && asset.SerializedProgramAsset.RetrieveProgram() != null, file + ": " + asset.BuildError);
            }
            Debug.Log("WASDON_GALLERY packaged WASM programs=" + binaries.Length);
            string editable = Environment.GetEnvironmentVariable("WASDON_TEST_EDITABLE_LANE");
            if (!string.IsNullOrEmpty(editable))
            {
                var asset = WasdonExamples.CreateJuliaProject(editable);
                asset.RefreshProgram();
                Check(asset.BuildSucceeded && WasdonExamples.FindJuliaLanes().Single(lane => lane.Id == editable).Program == asset,
                    "Editable lane failed: " + asset.BuildError);
                Debug.Log("WASDON_GALLERY editable Julia lane=" + editable + " project=" + asset.ProjectPath);
            }
            var root = WasdonExamples.CreateAll(false);
            string[] names = {"Pi", "Mandelbrot", "Image Codec", "Ragdoll", "Blockfall", "Linux Boot", "Sort Benchmark", "Grid Benchmarks", "Julia Gallery"};
            foreach (string name in names) Check(root.transform.Find(name) != null, "Missing scene example " + name);
            foreach (var behaviour in root.GetComponentsInChildren<UdonBehaviour>(true))
                Check(behaviour.programSource != null && behaviour.programSource.SerializedProgramAsset.RetrieveProgram() != null,
                    "Missing program on " + behaviour.name);
            var boot = root.GetComponentInChildren<WasdonLinuxBoot>();
            if (boot.kernel == null)
            {
                Check(boot.console.text.Contains(WasdonLinuxPrepare.MenuName), "Missing Linux preparation hint");
                Check(!boot.GetComponentsInChildren<Button>().Single(b => b.name == "Start").interactable, "Start enabled without kernel");
            }
            Debug.Log("WASDON_GALLERY scene examples=" + names.Length + " assigned behaviours=" + root.GetComponentsInChildren<UdonBehaviour>().Length);
            root.SetActive(false);
            Check(EditorApplication.ExecuteMenuItem("Tools/Wasdon/Create Julia Gallery"), "Julia menu missing");
            var gallery = GameObject.Find("Julia Gallery").GetComponent<WasdonJuliaGallery>();
            Check(gallery.workers.Length == WasdonExamples.FindJuliaLanes().Count + 1, "Missing Julia lanes");
            Check(gallery.GetComponentsInChildren<ScrollRect>().Length == gallery.workers.Length, "Missing sources");
            gallery.side = 64;
            gallery.maxIter = 32;
            string juliaWasm = Environment.GetEnvironmentVariable("WASDON_TEST_JULIA_WASM");
            if (!string.IsNullOrEmpty(juliaWasm))
            {
                const string path = "Assets/GalleryJulia.wasm";
                File.Copy(juliaWasm, path, true);
                File.Copy(Environment.GetEnvironmentVariable("WASDON_TEST_JULIA_META"), Path.ChangeExtension(path, ".udon_meta.json"), true);
                AssetDatabase.Refresh(ImportAssetOptions.ForceSynchronousImport);
                var binary = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(path);
                Check(binary && binary.BuildSucceeded, binary ? binary.BuildError : "Missing imported Julia program");
                // The UdonSharp controller drives this imported binary through the same fields and events.
                Assign(gallery.workers.Single(w => w.name == "julia-reference"), binary);
            }
            UdonSharpEditorUtility.CopyProxyToUdon(gallery);

            CheckImportedModule();
            File.WriteAllBytes(External, Module);
            external = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>("Assets/GalleryExternal.asset");
            if (external == null)
            {
                external = ScriptableObject.CreateInstance<WasdonProgramAsset>();
                AssetDatabase.CreateAsset(external, "Assets/GalleryExternal.asset");
            }
            external.SetWasmPath(External);
            external.RefreshProgram();
            Check(external.BuildSucceeded, external.BuildError);
            var next = (byte[])Module.Clone();
            next[25] = (byte)'o'; // Ping -> Pino
            File.WriteAllBytes(External, next);
            deadline = EditorApplication.timeSinceStartup + 90;
            EditorApplication.update += AwaitExternal;
        }
        catch (Exception e) { Fail(e); }
    }

    private static void CheckImportedModule()
    {
        string sidecar = Path.ChangeExtension(Imported, ".udon_meta.json");
        if (File.Exists(sidecar)) AssetDatabase.DeleteAsset(sidecar);
        File.WriteAllBytes(Imported, Module);
        AssetDatabase.ImportAsset(Imported, ImportAssetOptions.ForceSynchronousImport);
        var asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(Imported);
        Check(asset && asset.BuildSucceeded && asset.SerializedProgramAsset.RetrieveProgram().EntryPoints.HasExportedSymbol("Ping"),
              asset ? asset.BuildError : "No imported program");
        AssetDatabase.TryGetGUIDAndLocalFileIdentifier(asset.SerializedProgramAsset, out string guid, out long id);
        File.WriteAllText(sidecar, "invalid JSON");
        AssetDatabase.Refresh(ImportAssetOptions.ForceSynchronousImport);
        asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(Imported);
        Check(asset && !string.IsNullOrEmpty(asset.BuildError), "A newly added invalid sidecar failed to invalidate the program");
        AssetDatabase.DeleteAsset(sidecar);
        AssetDatabase.Refresh(ImportAssetOptions.ForceSynchronousImport);
        asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(Imported);
        Check(asset && asset.BuildSucceeded, "Deleting the broken sidecar failed to restore the program");
        AssetDatabase.TryGetGUIDAndLocalFileIdentifier(asset.SerializedProgramAsset, out string nextGuid, out long nextId);
        Check(id == nextId && guid == nextGuid, "Unstable imported executable reference");
        var behaviour = new GameObject("Imported WASM").AddComponent<UdonBehaviour>();
        Assign(behaviour, asset);
        Debug.Log("WASDON_GALLERY wasm import, sidecar failure/recovery and stable program reference passed");
    }

    private static void Assign(UdonBehaviour behaviour, WasdonProgramAsset asset)
    {
        behaviour.programSource = asset;
        var serialized = new SerializedObject(behaviour);
        serialized.FindProperty("serializedProgramAsset").objectReferenceValue = asset.SerializedProgramAsset;
        serialized.ApplyModifiedPropertiesWithoutUndo();
    }

    private static void AwaitExternal()
    {
        try
        {
            Check(EditorApplication.timeSinceStartup < deadline, "External module did not rebuild");
            if (!external.BuildSucceeded || !external.SerializedProgramAsset.RetrieveProgram().EntryPoints.HasExportedSymbol("Pino")) return;
            EditorApplication.update -= AwaitExternal;
            Debug.Log("WASDON_GALLERY external WASM retranslated on file change");
            string language = Environment.GetEnvironmentVariable("WASDON_TEST_LANGUAGE");
            if (!string.IsNullOrEmpty(language))
            {
                var asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>("Assets/GalleryProfile/Program.asset") ??
                            WasdonSetup.Create(language, "GalleryProfile");
                bool cargo = Environment.GetEnvironmentVariable("WASDON_TEST_CARGO") == "1";
                if (cargo)
                {
                    string folder = Path.GetDirectoryName(asset.ProjectPath);
                    string manifest = Path.Combine(folder, "Cargo.toml");
                    string toml = File.ReadAllText(manifest);
                    if (!toml.Contains("[dependencies.libm]"))
                        File.WriteAllText(manifest, toml + "\n[dependencies.libm]\nversion = \"=0.2.16\"\n");
                    string main = Path.Combine(folder, "main.rs");
                    string source = File.ReadAllText(main);
                    if (!source.Contains("libm::sqrtf"))
                        File.WriteAllText(main, source + "\n#[no_mangle]\npub extern \"C\" fn CrateDependency() { if libm::sqrtf(2.0) > 1.0 { log(\"libm\"); } }\n");
                }
                foreach (var profile in new[] { WasdonProgramAsset.Profile.Debug, WasdonProgramAsset.Profile.Release })
                {
                    asset.BuildProfile = profile;
                    asset.RefreshProgram();
                    Check(asset.BuildSucceeded && !string.IsNullOrEmpty(asset.LastBuildUtc), profile + " failed: " + asset.BuildError);
                    Debug.Log("WASDON_GALLERY " + language + " profile=" + profile + " built=" + asset.LastBuildUtc);
                }
                if (cargo) Debug.Log("WASDON_GALLERY Cargo compiled crates.io libm in Debug and Release");
            }
            Check(EditorSceneManager.SaveScene(UnityEngine.SceneManagement.SceneManager.GetActiveScene(), "Assets/GalleryVerification.unity"), "Cannot save test scene");
            SessionState.SetBool(Pending, true);
            EditorApplication.EnterPlaymode();
        }
        catch (Exception e) { Fail(e); }
    }

    private static void Play()
    {
        try
        {
            var imported = GameObject.Find("Imported WASM").GetComponent<UdonBehaviour>();
            imported.InitializeUdonContent();
            imported.SendCustomEvent("Ping");
            var gallery = GameObject.Find("Julia Gallery").GetComponent<WasdonJuliaGallery>();
            foreach (var worker in gallery.workers) worker.InitializeUdonContent();
            var controller = UdonSharpEditorUtility.GetBackingUdonBehaviour(gallery);
            controller.InitializeUdonContent();
            controller.RunProgram("_start");
            controller.RunProgram("_interact");
            var buttons = gallery.GetComponentsInChildren<Button>();
            foreach (string label in new[] { "128", "256", "64", "Animate" }) buttons.Single(b => b.name == label).onClick.Invoke();
            for (int i = 0; i < 10; i++) controller.RunProgram("_update");
            Check((int)controller.GetProgramVariable("rendered") > 0, "Animation did not finish an image");
            buttons.Single(b => b.name == "Reset").onClick.Invoke();
            buttons.Single(b => b.name == "Benchmark").onClick.Invoke();
            for (int i = 0; i < gallery.workers.Length * 10; i++) controller.RunProgram("_update");
            Check((bool)controller.GetProgramVariable("complete"), gallery.status.text);
            byte[] expected = (byte[])gallery.workers.Last().GetProgramVariable("data");
            Check(expected.Distinct().Count() > 4, "Baseline image is blank");
            foreach (var worker in gallery.workers)
                Check(expected.SequenceEqual((byte[])worker.GetProgramVariable("data")), "Different image for " + worker.name);
            for (int i = 0; i < gallery.workers.Length; i++)
                Debug.Log("WASDON_GALLERY " + gallery.workers[i].name + " " + gallery.results[i].text);
            string screenshot = Environment.GetEnvironmentVariable("WASDON_GALLERY_SCREENSHOT");
            if (!string.IsNullOrEmpty(screenshot)) Capture(gallery, screenshot);
            Debug.Log("WASDON GALLERY UNITY ACCEPTANCE PASSED");
            EditorApplication.Exit(0);
        }
        catch (Exception e) { Fail(e); }
    }

    private static void Capture(WasdonJuliaGallery gallery, string path)
    {
        Canvas.ForceUpdateCanvases();
        Bounds panel = gallery.transform.Find("Panel").GetComponent<Renderer>().bounds;
        var camera = new GameObject("Gallery camera").AddComponent<Camera>();
        // Keep the ClientSim player and its cameras out of the panel render.
        const int galleryLayer = 30;
        foreach (var child in gallery.GetComponentsInChildren<Transform>(true))
            child.gameObject.layer = galleryLayer;
        camera.cullingMask = 1 << galleryLayer;
        camera.orthographic = true;
        camera.orthographicSize = panel.extents.y + 0.12f;
        camera.transform.position = panel.center + new Vector3(0, 0, -8);
        camera.clearFlags = CameraClearFlags.SolidColor;
        camera.backgroundColor = new Color(0.02f, 0.03f, 0.04f);
        int width = 2400, height = Mathf.RoundToInt(width * (panel.size.y + 0.24f) / (panel.size.x + 0.24f));
        var image = new RenderTexture(width, height, 24);
        camera.targetTexture = image;
        var previous = RenderTexture.active;
        camera.Render();
        RenderTexture.active = image;
        var capture = new Texture2D(width, height, TextureFormat.RGB24, false);
        capture.ReadPixels(new Rect(0, 0, width, height), 0, 0);
        capture.Apply();
        File.WriteAllBytes(path, capture.EncodeToPNG());
        RenderTexture.active = previous;
        camera.targetTexture = null;
        image.Release();
        UnityEngine.Object.Destroy(image);
        UnityEngine.Object.Destroy(capture);
        UnityEngine.Object.Destroy(camera.gameObject);
    }

    public static void Bootstrap()
    {
        try
        {
            string expected = Path.GetFullPath(Path.Combine("Library/Wasdon/SDK/bin",
                Application.platform == RuntimePlatform.WindowsEditor ? "wasdon.exe" : "wasdon"));
            Check(WasdonCliBootstrap.Check(false), "Bootstrap did not produce a working CLI");
            Check(File.Exists(expected) && File.ReadAllText("Library/Wasdon/cli-path.txt").Trim() == expected,
                "Agent CLI pointer does not identify the installed release");
            string skill = ".agents/skills/wasdon-worlds/SKILL.md";
            string saved = File.ReadAllText(skill);
            File.WriteAllText(skill, "project edit");
            Check(WasdonProjectSkill.Install().Kept.Contains(skill) && File.ReadAllText(skill) == "project edit",
                "Agent skill refresh overwrote a local edit");
            File.WriteAllText(skill, saved);
            Debug.Log("WASDON CLI BOOTSTRAP AND MANAGED SKILL ACCEPTANCE PASSED");
            EditorApplication.Exit(0);
        }
        catch (Exception e) { Fail(e); }
    }

    // WASDON_TEST_PROJECT is a disposable text-pack project outside the Unity project.
    // Register the pack in Unity's registry, leaving the external project without a lock.
    public static void ExternalProject()
    {
        try
        {
            string folder = Environment.GetEnvironmentVariable("WASDON_TEST_PROJECT");
            string input = Path.Combine(folder, "message.txt");
            external = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>("Assets/ExternalProject.asset");
            if (external == null)
            {
                external = ScriptableObject.CreateInstance<WasdonProgramAsset>();
                AssetDatabase.CreateAsset(external, "Assets/ExternalProject.asset");
            }
            external.SetProjectPath(folder);
            Check(!Path.IsPathRooted(external.ProjectPath), "Expected relative external project path");
            foreach (var profile in new[] { WasdonProgramAsset.Profile.Debug, WasdonProgramAsset.Profile.Release })
            {
                external.BuildProfile = profile;
                external.RefreshProgram();
                Check(external.BuildSucceeded, external.BuildError);
                string flag = "--profile " + profile.ToString().ToLowerInvariant();
                Check(external.LastCommand.Contains(flag), "Missing " + flag);
                Debug.Log("WASDON_EXTERNAL " + external.LastCommand);
            }
            string state = Path.Combine("Library/Wasdon", AssetDatabase.AssetPathToGUID("Assets/ExternalProject.asset"), "build.json");
            string before = File.ReadAllText(state);
            File.WriteAllText(input, "External dependency edit " + Guid.NewGuid());
            deadline = EditorApplication.timeSinceStartup + 120;
            void Verify()
            {
                try
                {
                    Check(EditorApplication.timeSinceStartup < deadline, "External project dependency was not rebuilt");
                    if (File.ReadAllText(state) == before) return;
                    EditorApplication.update -= Verify;
                    Check(external.BuildSucceeded, external.BuildError);
                    Debug.Log("WASDON EXTERNAL PACK PROJECT ACCEPTANCE PASSED");
                    EditorApplication.Exit(0);
                }
                catch (Exception e) { EditorApplication.update -= Verify; Fail(e); }
            }
            EditorApplication.update += Verify;
        }
        catch (Exception e) { Fail(e); }
    }

    public static void Linux()
    {
        try
        {
            Check(Application.isBatchMode, "Use a disposable project in batch mode");
            EditorSceneManager.NewScene(NewSceneSetup.EmptyScene, NewSceneMode.Single);
            var root = WasdonExamples.CreateAll(false);
            var asset = WasdonLinuxPrepare.Prepare(false);
            WasdonLinuxPrepare.AttachToScenePanels(asset);
            var boot = root.GetComponentInChildren<WasdonLinuxBoot>();
            Check(boot.kernel.programSource == asset && boot.GetComponentsInChildren<Button>().Single(b => b.name == "Start").interactable,
                  "Prepared program missing from Linux panel");
            Debug.Log("WASDON LINUX UNITY ACCEPTANCE PASSED heap=" + asset.HeapSize);
            EditorApplication.Exit(0);
        }
        catch (Exception e) { Fail(e); }
    }

    private static void Check(bool success, string error)
    {
        if (!success) throw new InvalidOperationException(error);
    }

    private static void Fail(Exception e)
    {
        EditorApplication.update -= AwaitExternal;
        Debug.LogException(e);
        EditorApplication.Exit(1);
    }
}
