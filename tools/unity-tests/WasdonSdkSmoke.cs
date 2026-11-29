// Copy into Assets/Editor in a disposable Worlds 3.10.6 project. Invoke
// WasdonSdkSmoke.Run with -batchmode, WASDON_CLI and WASDON_PROBE_DIR set.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using UnityEditor;
using UnityEditor.SceneManagement;
using UnityEngine;
using UnityEngine.SceneManagement;
using VRC.SDKBase.Editor.BuildPipeline;
using VRC.Udon;
using Wasdon;

[InitializeOnLoad]
public static class WasdonSdkSmoke
{
    private const string State = "WasdonSdkSmoke";
    private static readonly Dictionary<string, string> EntryFiles = new Dictionary<string, string>
    {
        { "c", "main.c" }, { "zig", "main.zig" }, { "rust", "main.rs" }, { "cpp", "main.cpp" },
        { "swift", "Main.swift" }, { "go", "main.go" }, { "faust", "main.c" }
    };
    private static IEnumerable<string> Languages => new[] { "c", "zig", "rust" }.Concat(
        (Environment.GetEnvironmentVariable("WASDON_TEST_EXAMPLE_PACKS") ?? "")
        .Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(id => id.Trim())).Distinct();
    private static string World(string lang) => lang + "World" + SessionState.GetString(State + ".run", "");
    private static string Text => "Assets/" + World("fourth") + "/message.txt";
    private static int stage;
    private static double deadline;

    private static void AddProbe(string lang, string path)
    {
        string source = File.ReadAllText(path);
        // These three packs derive their event metadata from a declaration in the starter.
        string anchor = null, registration = null;
        switch (lang)
        {
            case "zig": anchor = "._start = start"; registration = ".Probe = probe, "; break;
            case "rust": anchor = "fn _start()"; registration = "fn Probe() { probe(); }\n        "; break;
            case "cpp": anchor = "X(start, _start)"; registration = "X(probe, Probe) "; break;
        }
        if (anchor != null)
        {
            int at = source.IndexOf(anchor, StringComparison.Ordinal);
            if (at < 0) throw new InvalidDataException("Cannot find the " + lang + " starter event list in " + path);
            source = source.Insert(at, registration);
        }
        string probe = Path.Combine(Environment.GetEnvironmentVariable("WASDON_PROBE_DIR"), lang + ".txt");
        File.WriteAllText(path, source + File.ReadAllText(probe));
    }

    static WasdonSdkSmoke()
    {
        EditorApplication.playModeStateChanged += s => {
            if (s == PlayModeStateChange.EnteredPlayMode && SessionState.GetBool(State, false))
                EditorApplication.delayCall += Play;
        };
    }
    public static void CheckVpmSkill()
    {
        const string source = "Packages/io.github.anosatsuk124.wasdon/Skills~/wasdon-worlds/SKILL.md";
        const string installed = ".agents/skills/wasdon-worlds/SKILL.md";
        var canonical = File.ReadAllText(source).Replace("\r\n", "\n");
        if (!File.ReadAllText(installed).Replace("\r\n", "\n").StartsWith(canonical, StringComparison.Ordinal))
            throw new Exception("The project skill differs from the VPM package");
    }

    public static void Run()
    {
        try { CreateTestScene(); }
        catch (Exception e) { Debug.LogException(e); EditorApplication.Exit(1); }
    }

    private static void CreateTestScene()
    {
        CheckVpmSkill();
        SessionState.SetString(State + ".run", Guid.NewGuid().ToString("N").Substring(0, 8));
        if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("WASDON_RELEASE_BASE")))
            WasdonSetup.InstallReleaseCli();
        EditorSceneManager.NewScene(NewSceneSetup.EmptyScene);
        var legacy = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(
            AssetDatabase.GUIDToAssetPath("82cf8c4563e98f187d0f2e0bb3463775"));
        var module = legacy == null ? null : AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(
            Path.ChangeExtension(AssetDatabase.GetAssetPath(legacy), ".wasm"));
        if (module == null || new SerializedObject(legacy).FindProperty("wasmSource").objectReferenceValue != module)
            throw new Exception("Legacy example GUID did not resolve to the packaged WASM program");
        legacy.RefreshProgram();
        if (!legacy.BuildSucceeded) throw new Exception(legacy.BuildError);
        foreach (var lang in Languages)
        {
            var a = WasdonSetup.Create(lang, World(lang));
            var go = Selection.activeGameObject;
            go.transform.position = new Vector3(2, 3, 4);
            var path = "Assets/" + World(lang) + "/" + EntryFiles[lang];
            if (!File.Exists(path)) throw new FileNotFoundException("Missing " + lang + " starter entry", path);
            AddProbe(lang, path);
            AssetDatabase.ImportAsset(path);
            a.RefreshProgram();
            if (!a.BuildSucceeded) throw new Exception(a.BuildError);
            if (!a.SerializedProgramAsset.RetrieveProgram().EntryPoints.HasExportedSymbol("Probe"))
                throw new Exception(lang + " program did not export the Probe event");
        }
        WasdonSetup.Create("fourth", World("fourth"));
        GameObject.CreatePrimitive(PrimitiveType.Cube).transform.position = new Vector3(40, 0, 5);
        EditorSceneManager.SaveScene(SceneManager.GetActiveScene(), "Assets/WasdonSdkSmoke.unity");
        File.WriteAllBytes(Text, new byte[] { 0xff });
        AssetDatabase.ImportAsset(Text, ImportAssetOptions.ForceSynchronousImport);
        deadline = EditorApplication.timeSinceStartup + 120;
        EditorApplication.update += WaitForImport;
    }
    private static void WaitForImport()
    {
        try
        {
            var a = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>("Assets/" + World("fourth") + "/Program.asset");
            if (EditorApplication.timeSinceStartup > deadline) throw new Exception("Timed out waiting for source refresh, stage " + stage);
            if (stage == 0 && !a.BuildSucceeded)
            {
                if (new WasdonWorldBuildCheck().OnBuildRequested(VRCSDKRequestedBuildType.Scene))
                    throw new Exception("Build guard accepted stale assembly");
                stage++;
                File.WriteAllText(Text, "Fourth pack reloaded");
                AssetDatabase.ImportAsset(Text, ImportAssetOptions.ForceSynchronousImport);
            }
            else if (stage == 1 && a.BuildSucceeded)
            {
                EditorApplication.update -= WaitForImport;
                if (!new WasdonWorldBuildCheck().OnBuildRequested(VRCSDKRequestedBuildType.Scene))
                    throw new Exception("Repaired world failed build guard");
                AssetDatabase.SaveAssets();
                SessionState.SetBool(State, true);
                EditorApplication.EnterPlaymode();
            }
        }
        catch (Exception e) { Debug.LogException(e); EditorApplication.Exit(1); }
    }
    private static void Play()
    {
        try
        {
            SessionState.SetBool(State, false);
            var logs = new List<string>();
            Application.logMessageReceived += (line, trace, level) => logs.Add(line);
            Physics.SyncTransforms();
            foreach (var lang in Languages)
            {
                var b = GameObject.Find(World(lang)).GetComponent<UdonBehaviour>();
                b.InitializeUdonContent();
                logs.Clear();
                b.RunProgram("_start");
                var indicator = b.transform.Find("Switch indicator").gameObject;
                if (indicator.activeSelf) throw new Exception(lang + " starter did not initialize its target");
                b.SetProgramVariable("switchOn", true);
                b.RunProgram("_onDeserialization");
                if (!indicator.activeSelf) throw new Exception(lang + " starter did not apply synced state");
                b.RunProgram("Probe");
                foreach (var expected in new[] { "Hello from Wasdon", "string OK", "generic OK", "multiple out OK", "raycast OK" })
                    if (!logs.Any(l => l.Contains(expected))) throw new Exception(lang + " missing " + expected + "\n" + string.Join("\n", logs));
                Debug.Log("WASDON SDK PROBE " + lang + " passed: string OK, generic OK, multiple out OK, raycast OK");
            }
            var fourth = GameObject.Find(World("fourth")).GetComponent<UdonBehaviour>();
            fourth.InitializeUdonContent();
            logs.Clear();
            fourth.RunProgram("_start");
            if (!logs.Any(l => l.Contains("Fourth pack reloaded"))) throw new Exception("Stale fourth-pack program");
            Debug.Log("WASDON SDK UNITY ACCEPTANCE PASSED");
            EditorApplication.Exit(0);
        }
        catch (Exception e) { Debug.LogException(e); EditorApplication.Exit(1); }
    }
}
