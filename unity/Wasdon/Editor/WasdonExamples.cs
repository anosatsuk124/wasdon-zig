using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using UdonSharp;
using UdonSharp.Compiler;
using UdonSharpEditor;
using UnityEditor;
using UnityEditor.Events;
using UnityEngine;
using UnityEngine.SceneManagement;
using UnityEngine.UI;
using VRC.SDK3.Components;
using VRC.SDKBase;
using VRC.Udon;
using VRC.Udon.Common;
using Object = UnityEngine.Object;

namespace Wasdon
{
    /// <summary>
    /// Builds scene objects for the example programs in Wasdon/Examples:
    /// Tools > Wasdon > Create Example Objects.
    ///
    /// Creates the displays, controls and their Udon behaviours under a
    /// single root in the open scene.
    /// </summary>
    public static partial class WasdonExamples
    {
        private const float Spacing = 3f;

        /// The UdonSharp programs the examples' controllers and baselines
        /// run. They compile through the U# assembly definition
        /// Examples/Wasdon.Examples.asset; without it UdonSharp rejects every
        /// script of the Wasdon.Examples assembly.
        private static readonly Type[] ExampleScripts =
        {
            typeof(WasdonLinuxBoot), typeof(WasdonSortBenchmark), typeof(UdonSharpMergeSort),
            typeof(WasdonGridBenchmark), typeof(UdonSharpGridKernels), typeof(WasdonJuliaGallery), typeof(UdonSharpJulia),
        };

        [MenuItem("Tools/Wasdon/Create Example Objects")]
        private static void CreateAllFromMenu() => CreateAll(!Application.isBatchMode);

        /// Create every example under one root in the open scene. Each
        /// example is built on its own: one that cannot be created is left
        /// out with its reason in the Console (and a dialog when
        /// `interactive`), never silently.
        public static GameObject CreateAll(bool interactive)
        {
            var root = new GameObject("Wasdon Examples");
            Undo.RegisterCreatedObjectUndo(root, "Create Wasdon Examples");
            var problems = new List<string>();
            string compileError;
            try { compileError = EnsureExampleScriptsCompiled(); }
            catch (Exception e) { compileError = e.GetBaseException().Message; }
            if (compileError != null) problems.Add(compileError);

            void Add(string name, Func<GameObject> create, Vector3 position)
            {
                var before = new HashSet<GameObject>(root.scene.GetRootGameObjects());
                try
                {
                    GameObject example = create();
                    example.transform.SetParent(root.transform, false);
                    example.transform.localPosition = position;
                }
                catch (Exception e)
                {
                    problems.Add(name + ": " + e.Message);
                    Debug.LogException(e);
                    // Leave no half-built objects behind.
                    foreach (GameObject stray in root.scene.GetRootGameObjects())
                        if (stray != root && !before.Contains(stray)) UnityEngine.Object.DestroyImmediate(stray);
                }
            }

            Add("Pi", CreatePi, new Vector3(0 * Spacing, 1.5f, 0f));
            Add("Mandelbrot", CreateMandelbrot, new Vector3(1 * Spacing, 1.5f, 0f));
            Add("Image Codec", CreateImageCodec, new Vector3(2 * Spacing, 1.5f, 0f));
            Add("Ragdoll", CreateRagdoll, new Vector3(3 * Spacing, 1.5f, 0f));
            Add("Blockfall", CreateBlockfall, new Vector3(4 * Spacing, 1.5f, 0f));
            Add("Linux Boot", () => CreateLinuxBoot(interactive), new Vector3(15.7f, 1.5f, 0f));
            Add("Sort Benchmark", CreateSortBenchmark, new Vector3(20.5f, 1.5f, 0f));
            Add("Grid Benchmarks", () => CreateGridBenchmarks(256), new Vector3(25f, 1.5f, 0f));
            Vector2 gallerySize = Vector2.zero;
            Add("Julia Gallery", () => CreateJuliaGallery(out gallerySize), Vector3.zero);
            Transform gallery = root.transform.Find("Julia Gallery");
            if (gallery != null) gallery.localPosition = new Vector3(36.6f + gallerySize.x / 2f, Mathf.Max(1.5f, gallerySize.y / 2f + 0.2f), 0f);

            Selection.activeGameObject = root;
            if (problems.Count > 0)
            {
                string message = "Problems creating examples:\n\n" + string.Join("\n", problems);
                Debug.LogError("Wasdon: " + message, root);
                if (interactive) EditorUtility.DisplayDialog("Wasdon examples", message, "OK");
            }
            return root;
        }

        /// Null when every example UdonSharp program is compiled, otherwise
        /// why not.
        internal static string EnsureExampleScriptsCompiled()
        {
            if (ExampleScripts.All(IsCompiled)) return null;
            UdonSharpCompilerV1.CompileSync();
            Type[] failed = ExampleScripts.Where(t => !IsCompiled(t)).ToArray();
            if (failed.Length == 0) return null;
            Type[] missing = failed.Where(t => UdonSharpEditorUtility.GetUdonSharpProgramAsset(t) == null).ToArray();
            return "the UdonSharp program(s) " + string.Join(", ", failed.Select(t => t.Name)) + " did not compile" +
                (missing.Length > 0 ? " (no program asset for " + string.Join(", ", missing.Select(t => t.Name)) + ")" : "") +
                ". See the UdonSharp errors in the Console.";
        }

        private static bool IsCompiled(Type type)
        {
            UdonSharpProgramAsset asset = UdonSharpEditorUtility.GetUdonSharpProgramAsset(type);
            return asset != null && asset.CompiledVersion == UdonSharpProgramVersion.CurrentVersion &&
                !UdonSharpProgramAsset.AnyUdonSharpScriptHasError();
        }

        // ------------------------------------------------------------------
        //  Examples
        // ------------------------------------------------------------------

        /// Digits of pi, a few more every frame, on a text panel.
        private static GameObject CreatePi()
        {
            var go = new GameObject("Pi");
            Text text = CreateText(go.transform, "Digits", Vector3.zero, new Vector2(2f, 2f), 40);
            UdonBehaviour udon = AddProgram(go, "pi");
            SetVariable(udon, "_display", text);
            SetVariable(udon, "_digits", 400);
            return go;
        }

        /// The Mandelbrot set on a quad; interact to zoom.
        private static GameObject CreateMandelbrot()
        {
            MeshRenderer screen = CreateScreen("Mandelbrot", new Vector2(2f, 2f));
            UdonBehaviour udon = AddProgram(screen.gameObject, "mandelbrot");
            udon.InteractionText = "Zoom";
            SetVariable<Renderer>(udon, "_renderer", screen);
            SetVariable(udon, "_rowsPerFrame", 2);
            return screen.gameObject;
        }

        /// QOI pictures decoded onto a quad; interact for the next one.
        private static GameObject CreateImageCodec()
        {
            MeshRenderer screen = CreateScreen("Image Codec", new Vector2(2f, 2f));
            UdonBehaviour udon = AddProgram(screen.gameObject, "image-codec");
            udon.InteractionText = "Next picture";
            SetVariable<Renderer>(udon, "_renderer", screen);
            SetVariable(udon, "_pixelsPerFrame", 96);
            return screen.gameObject;
        }

        /// A stick-figure humanoid: sixteen joint markers and a line through
        /// them. Interact to knock it over.
        private static GameObject CreateRagdoll()
        {
            var go = new GameObject("Ragdoll");
            // The program works in metres with y up and the ground at y = 0,
            // in the local space of these two children.
            var ground = new GameObject("Ground");
            ground.transform.SetParent(go.transform, false);
            ground.transform.localPosition = new Vector3(0f, -1.5f, 0f);

            var joints = new GameObject("Joints");
            joints.transform.SetParent(ground.transform, false);
            for (int i = 0; i < 16; i++)
            {
                GameObject marker = GameObject.CreatePrimitive(PrimitiveType.Sphere);
                marker.name = "Joint " + i;
                Object.DestroyImmediate(marker.GetComponent<Collider>());
                marker.transform.SetParent(joints.transform, false);
                marker.transform.localScale = Vector3.one * (i == 0 ? 0.22f : 0.09f);
            }

            var skeleton = new GameObject("Skeleton", typeof(LineRenderer));
            skeleton.transform.SetParent(ground.transform, false);
            var line = skeleton.GetComponent<LineRenderer>();
            line.useWorldSpace = false;
            line.widthMultiplier = 0.04f;
            line.sharedMaterial = new Material(Shader.Find("Sprites/Default"));

            // Something to click on: a box around where it wanders.
            var box = go.AddComponent<BoxCollider>();
            box.center = new Vector3(0f, -0.6f, 0f);
            box.size = new Vector3(5f, 1.8f, 5f);
            box.isTrigger = true;

            UdonBehaviour udon = AddProgram(go, "ragdoll");
            udon.InteractionText = "Push";
            SetVariable(udon, "_joints", joints.transform);
            SetVariable(udon, "_line", line);
            SetVariable(udon, "_iterations", 3);
            SetVariable(udon, "_seed", 1);
            return go;
        }

        /// Blockfall: the well on a quad, the score above it, and five
        /// buttons below that send the game's custom events. The game is
        /// synced, so everyone in the instance sees and can play it.
        private static GameObject CreateBlockfall()
        {
            // The picture is 10 x 12 cells.
            MeshRenderer screen = CreateScreen("Blockfall", new Vector2(1.5f, 1.8f));
            GameObject go = screen.gameObject;
            Object.DestroyImmediate(go.GetComponent<Collider>());

            Text score = CreateText(go.transform, "Score", new Vector3(0f, 0.62f, 0f), new Vector2(1.5f, 0.2f), 60);
            score.alignment = TextAnchor.MiddleCenter;

            UdonBehaviour udon = AddProgram(go, "blockfall");
            udon.SyncMethod = Networking.SyncType.Manual;
            SetVariable<Renderer>(udon, "_renderer", screen);
            SetVariable(udon, "_scoreText", score);
            SetVariable(udon, "_seed", 1);

            Canvas controls = CreateCanvas(go.transform, "Controls", new Vector3(0f, -0.62f, 0f), new Vector2(1.5f, 0.2f));
            controls.gameObject.AddComponent<GraphicRaycaster>();
            controls.gameObject.AddComponent<VRCUiShape>();
            string[] events = { "MoveLeft", "Rotate", "Drop", "MoveRight", "Restart" };
            string[] labels = { "<", "Turn", "Drop", ">", "New" };
            for (int i = 0; i < events.Length; i++)
            {
                Button button = CreateButton(controls.transform, labels[i], i, events.Length);
                UnityEventTools.AddStringPersistentListener(button.onClick, udon.SendCustomEvent, events[i]);
            }

            return go;
        }

        /// The Linux Boot panel. Its program is built locally (the kernel is
        /// not redistributed); without it the panel says how to prepare it
        /// and keeps Start disabled until then.
        private static GameObject CreateLinuxBoot(bool interactive)
        {
            WasdonProgramAsset asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(WasdonLinuxPrepare.AssetPath) ?? FindProgram("linux-boot");
            if (asset == null && interactive && !Application.isBatchMode && EditorUtility.DisplayDialog("Linux boot example",
                    "The Linux program is built on this machine: the kernel image (about 30 MB) is downloaded and " +
                    "translated with the Wasdon CLI. Prepare it now?\n\nYou can also do it later with " + WasdonLinuxPrepare.MenuName + ".",
                    "Prepare now", "Later"))
            {
                try { asset = WasdonLinuxPrepare.Prepare(true); }
                catch (OperationCanceledException) { }
                catch (Exception e)
                {
                    Debug.LogError("Wasdon: Linux preparation failed: " + e.Message);
                    EditorUtility.DisplayDialog("Linux boot example", e.Message, "OK");
                }
            }

            var go = new GameObject("Linux Boot");
            var size = new Vector2(4.15f, 2.35f);
            Canvas panel = CreatePanel(go, size);
            PanelText(panel, "Title", "Linux boot console", new Vector2(0f, 1.01f), new Vector2(3.85f, 0.16f), 78);
            Text status = PanelText(panel, "Status", "READY  /  Linux WASM on Udon",
                new Vector2(0f, 0.84f), new Vector2(3.85f, 0.12f), 48);
            status.color = new Color(0.62f, 0.72f, 0.76f);
            Text console = PanelText(panel, "Console output", "", new Vector2(0f, -0.06f), new Vector2(3.85f, 1.60f), 49);
            console.alignment = TextAnchor.UpperLeft;
            console.color = new Color(0.55f, 0.94f, 0.74f);
            console.verticalOverflow = VerticalWrapMode.Truncate;

            status.text = "KERNEL PROGRAM REQUIRED";
            console.text = "The Linux program is built on this machine and is not part of the package.\n\n" +
                "Run " + WasdonLinuxPrepare.MenuName + ": it downloads the kernel image, translates it with the Wasdon CLI " +
                "and connects this panel.";
            if (!IsCompiled(typeof(WasdonLinuxBoot)))
            {
                status.text = "LINUX CONTROLLER UNAVAILABLE";
                console.text += "\nFix the UdonSharp compilation errors in the Console and create this panel again.";
                var inactive = CreateControls(go.transform, -1.02f, size.x - 0.25f);
                CreateButton(inactive.transform, "Start", 0, 2).interactable = false;
                CreateButton(inactive.transform, "Reload", 1, 2).interactable = false;
                return go;
            }
            var boot = go.AddUdonSharpComponent<WasdonLinuxBoot>();
            boot.status = status;
            boot.console = console;
            UdonSharpEditorUtility.CopyProxyToUdon(boot);
            Canvas controls = CreateControls(go.transform, -1.02f, size.x - 0.25f);
            AddControl(controls, "Start", 0, 2, UdonSharpEditorUtility.GetBackingUdonBehaviour(boot), nameof(WasdonLinuxBoot.ClickStart)).interactable = false;
            AddControl(controls, "Reload", 1, 2, UdonSharpEditorUtility.GetBackingUdonBehaviour(boot), nameof(WasdonLinuxBoot.ClickReload)).interactable = false;
            if (asset != null) AttachLinuxKernel(boot, asset);
            return go;
        }

        /// Give a Linux Boot panel its kernel program and enable its buttons.
        internal static void AttachLinuxKernel(WasdonLinuxBoot boot, WasdonProgramAsset asset)
        {
            Transform panel = boot.transform;
            var kernel = new GameObject("Linux kernel");
            Undo.RegisterCreatedObjectUndo(kernel, "Connect Linux kernel");
            kernel.transform.SetParent(panel, false);
            boot.kernel = AddProgram(kernel, asset);
            boot.kernel.SyncMethod = Networking.SyncType.None;
            if (boot.status != null) boot.status.text = "READY  /  Linux WASM on Udon";
            if (boot.console != null) boot.console.text = "";
            foreach (Button button in panel.GetComponentsInChildren<Button>(true))
                if (button.name == "Start" || button.name == "Reload") button.interactable = true;
            UdonSharpEditorUtility.CopyProxyToUdon(boot);
            EditorUtility.SetDirty(boot);
            if (boot.status != null) EditorUtility.SetDirty(boot.status);
            if (boot.console != null) EditorUtility.SetDirty(boot.console);
            UnityEditor.SceneManagement.EditorSceneManager.MarkSceneDirty(boot.gameObject.scene);
        }

        private static GameObject CreateSortBenchmark()
        {
            var go = new GameObject("Sort Benchmark");
            var size = new Vector2(4.8f, 2.35f);
            Canvas panel = CreatePanel(go, size);
            PanelText(panel, "Title", "Sorting benchmark", new Vector2(0f, 1.01f), new Vector2(4.52f, 0.16f), 78);

            var benchmark = go.AddUdonSharpComponent<WasdonSortBenchmark>();
            int lanes = WasdonSortBenchmark.Lanes;
            int barCount = WasdonSortBenchmark.BarsPerLane;
            benchmark.sorters = new UdonBehaviour[lanes];
            benchmark.bars = new RectTransform[lanes * barCount];
            benchmark.results = new Text[lanes];
            benchmark.status = PanelText(panel, "Status", "Stable bottom-up merge sort",
                new Vector2(0f, 0.84f), new Vector2(4.52f, 0.12f), 48);
            benchmark.status.color = new Color(0.62f, 0.72f, 0.76f);

            string[] names = { "Rust", "Zig", "UdonSharp" };
            string[] programs = { "sort-bench-rs", "sort-bench-zig" };
            Color[] colors =
            {
                new Color(0.98f, 0.51f, 0.40f), new Color(0.98f, 0.72f, 0.29f), new Color(0.37f, 0.79f, 0.93f),
            };
            bool ready = true;
            for (int lane = 0; lane < lanes; lane++)
            {
                var worker = new GameObject(names[lane]);
                worker.transform.SetParent(go.transform, false);
                if (lane < programs.Length)
                {
                    WasdonProgramAsset asset = FindProgram(programs[lane]);
                    if (asset == null)
                    {
                        ready = false;
                    }
                    else
                    {
                        benchmark.sorters[lane] = AddProgram(worker, asset);
                        benchmark.sorters[lane].SyncMethod = Networking.SyncType.None;
                    }
                }
                else
                {
                    var sorter = worker.AddUdonSharpComponent<UdonSharpMergeSort>();
                    benchmark.sorters[lane] = UdonSharpEditorUtility.GetBackingUdonBehaviour(sorter);
                }

                float x = (lane - 1) * 1.53f;
                Text label = PanelText(panel, "Language", names[lane],
                    new Vector2(x, 0.58f), new Vector2(1.43f, 0.15f), 62);
                label.color = colors[lane];
                label.alignment = TextAnchor.MiddleCenter;
                RectTransform chart = PanelRect(panel, names[lane] + " chart", new Vector2(x, -0.005f), new Vector2(1.43f, 0.92f));
                var plot = chart.gameObject.AddComponent<Image>();
                plot.color = new Color(0.10f, 0.14f, 0.17f);
                plot.raycastTarget = false;
                for (int i = 0; i < barCount; i++)
                {
                    var bar = new GameObject("Bar " + i, typeof(Image));
                    bar.transform.SetParent(chart, false);
                    Image fill = bar.GetComponent<Image>();
                    fill.color = colors[lane];
                    fill.raycastTarget = false;
                    RectTransform rect = fill.rectTransform;
                    rect.pivot = new Vector2(0.5f, 0f);
                    rect.anchorMin = new Vector2((float)i / barCount, 0f);
                    rect.anchorMax = new Vector2((float)(i + 1) / barCount, 1f);
                    rect.offsetMin = new Vector2(3f, 0f);
                    rect.offsetMax = new Vector2(-3f, -12f);
                    benchmark.bars[lane * barCount + i] = rect;
                }
                benchmark.results[lane] = PanelText(panel, "Result", "",
                    new Vector2(x, -0.64f), new Vector2(1.44f, 0.22f), 55);
                benchmark.results[lane].alignment = TextAnchor.MiddleCenter;
            }

            UdonBehaviour udon = UdonSharpEditorUtility.GetBackingUdonBehaviour(benchmark);
            if (!ready)
            {
                benchmark.enabled = false;
                udon.enabled = false;
                benchmark.status.text = "SORT PROGRAM ASSETS REQUIRED";
            }
            UdonSharpEditorUtility.CopyProxyToUdon(benchmark);
            Canvas controls = CreateControls(go.transform, -1.02f, size.x - 0.25f);
            AddControl(controls, "Visualize", 0, 3, udon, nameof(WasdonSortBenchmark.Visualize)).interactable = ready;
            AddControl(controls, "Benchmark", 1, 3, udon, nameof(WasdonSortBenchmark.Benchmark)).interactable = ready;
            AddControl(controls, "Reset", 2, 3, udon, nameof(WasdonSortBenchmark.ResetBenchmark)).interactable = ready;
            return go;
        }

        // ------------------------------------------------------------------
        //  Building blocks
        // ------------------------------------------------------------------

        /// Add an UdonBehaviour running Wasdon/Examples/<name>.asset.
        private static UdonBehaviour AddProgram(GameObject go, string name)
        {
            WasdonProgramAsset asset = FindProgram(name);
            if (asset != null) return AddProgram(go, asset);
            throw new InvalidOperationException($"The program asset '{name}' was not found. Is the Wasdon package installed?");
        }

        // GUID of the examples assembly definition, preserved by both VPM and Assets installs.
        private static string ExamplesFolder => Path.GetDirectoryName(
            AssetDatabase.GUIDToAssetPath("b32a90b183fd599899b45f8340c7a76b")).Replace('\\', '/');

        private static WasdonProgramAsset FindProgram(string name) =>
            AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(ExamplesFolder + "/" + name + ".asset");

        private static UdonBehaviour AddProgram(GameObject go, WasdonProgramAsset asset)
        {
            asset.RefreshProgram();
            if (!asset.BuildSucceeded) throw new InvalidOperationException($"{asset.name} did not assemble: {asset.BuildError}");
            var udon = go.AddComponent<UdonBehaviour>();
            udon.programSource = asset;
            var serialized = new SerializedObject(udon);
            serialized.FindProperty("serializedProgramAsset").objectReferenceValue = asset.SerializedProgramAsset;
            serialized.ApplyModifiedPropertiesWithoutUndo();
            return udon;
        }

        private static Canvas CreatePanel(GameObject parent, Vector2 size)
        {
            MeshRenderer background = CreateScreen("Panel", size);
            background.transform.SetParent(parent.transform, false);
            Object.DestroyImmediate(background.GetComponent<Collider>());
            background.sharedMaterial.shader = Shader.Find("Unlit/Color");
            background.sharedMaterial.color = new Color(0.045f, 0.065f, 0.082f);
            return CreateCanvas(parent.transform, "Display", Vector3.zero, size);
        }

        private static RectTransform PanelRect(Canvas panel, string name, Vector2 center, Vector2 size)
        {
            var go = new GameObject(name, typeof(RectTransform));
            go.transform.SetParent(panel.transform, false);
            var rect = (RectTransform)go.transform;
            rect.anchoredPosition = center * 1000f;
            rect.sizeDelta = size * 1000f;
            return rect;
        }

        private static Text PanelText(Canvas panel, string name, string value, Vector2 center, Vector2 size, int fontSize)
        {
            Text text = AddText(PanelRect(panel, name, center, size), fontSize, Color.white);
            text.text = value;
            text.alignment = TextAnchor.MiddleLeft;
            text.raycastTarget = false;
            text.supportRichText = false;
            return text;
        }

        private static Canvas CreateControls(Transform parent, float y, float width)
        {
            Canvas controls = CreateCanvas(parent, "Controls", new Vector3(0f, y, 0f), new Vector2(width, 0.23f));
            controls.gameObject.AddComponent<GraphicRaycaster>();
            controls.gameObject.AddComponent<VRCUiShape>();
            return controls;
        }

        private static Button AddControl(Canvas controls, string label, int index, int count, UdonBehaviour target, string action)
        {
            Button button = CreateButton(controls.transform, label, index, count);
            UnityEventTools.AddStringPersistentListener(button.onClick, target.SendCustomEvent, action);
            return button;
        }

        /// Set one of the program's public variables. `T` must be the
        /// variable's declared type.
        internal static void SetVariable<T>(UdonBehaviour udon, string name, T value)
        {
            if (udon.publicVariables.TrySetVariableValue(name, value)) return;
            if (!udon.publicVariables.TryAddVariable(new UdonVariable<T>(name, value)))
            {
                Debug.LogError($"Wasdon: could not set public variable '{name}'.", udon);
            }
        }

        /// A quad with an unlit material for a program to put its texture on.
        private static MeshRenderer CreateScreen(string name, Vector2 size)
        {
            GameObject quad = GameObject.CreatePrimitive(PrimitiveType.Quad);
            quad.name = name;
            quad.transform.localScale = new Vector3(size.x, size.y, 1f);
            var renderer = quad.GetComponent<MeshRenderer>();
            renderer.sharedMaterial = new Material(Shader.Find("Unlit/Texture"));
            return renderer;
        }

        /// A world-space canvas `size` metres across, 1000 canvas units per
        /// metre.
        private static Canvas CreateCanvas(Transform parent, string name, Vector3 localPosition, Vector2 size)
        {
            var go = new GameObject(name, typeof(Canvas), typeof(CanvasScaler));
            go.transform.SetParent(parent, false);
            var canvas = go.GetComponent<Canvas>();
            canvas.renderMode = RenderMode.WorldSpace;
            var rect = (RectTransform)go.transform;
            rect.sizeDelta = size * 1000f;
            // Undo the parent's scale so the canvas has the size asked for,
            // and sit just in front of the quad.
            Vector3 scale = parent.lossyScale;
            rect.localScale = new Vector3(0.001f / scale.x, 0.001f / scale.y, 0.001f);
            rect.localPosition = new Vector3(localPosition.x / scale.x, localPosition.y / scale.y, -0.01f);
            return canvas;
        }

        private static Text CreateText(Transform parent, string name, Vector3 localPosition, Vector2 size, int fontSize)
        {
            Canvas canvas = CreateCanvas(parent, name, localPosition, size);
            return AddText(canvas.transform, fontSize, Color.white);
        }

        private static Text AddText(Transform parent, int fontSize, Color color)
        {
            var go = new GameObject("Text", typeof(Text));
            go.transform.SetParent(parent, false);
            var text = go.GetComponent<Text>();
            text.font = Resources.GetBuiltinResource<Font>("LegacyRuntime.ttf");
            text.fontSize = fontSize;
            text.color = color;
            text.horizontalOverflow = HorizontalWrapMode.Wrap;
            text.verticalOverflow = VerticalWrapMode.Overflow;
            RectTransform rect = text.rectTransform;
            rect.anchorMin = Vector2.zero;
            rect.anchorMax = Vector2.one;
            rect.offsetMin = Vector2.zero;
            rect.offsetMax = Vector2.zero;
            return text;
        }

        /// The `index`-th of `count` buttons filling the canvas side by side.
        private static Button CreateButton(Transform canvas, string label, int index, int count)
        {
            var go = new GameObject(label, typeof(Image), typeof(Button));
            go.transform.SetParent(canvas, false);
            go.GetComponent<Image>().color = new Color(0.2f, 0.22f, 0.3f);
            var rect = (RectTransform)go.transform;
            rect.anchorMin = new Vector2((float)index / count, 0f);
            rect.anchorMax = new Vector2((float)(index + 1) / count, 1f);
            rect.offsetMin = new Vector2(8f, 8f);
            rect.offsetMax = new Vector2(-8f, -8f);
            Text text = AddText(go.transform, 70, Color.white);
            text.text = label;
            text.alignment = TextAnchor.MiddleCenter;
            return go.GetComponent<Button>();
        }
    }
}
