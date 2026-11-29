using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using UdonSharp;
using UdonSharpEditor;
using UnityEditor;
using UnityEngine;
using UnityEngine.UI;
using VRC.SDK3.Components;
using VRC.SDKBase;
using VRC.Udon;
using VRC.Udon.Common.Interfaces;

namespace Wasdon
{
    /// <summary>
    /// Tools > Wasdon > Create Julia Gallery: one lane per program in
    /// Examples/Julia/ (julia-&lt;id&gt;.asset, with julia-&lt;id&gt;.source.txt
    /// holding the language's name and source) plus the UdonSharp baseline.
    /// Each lane shows its program's image, timings, size and source code.
    /// </summary>
    public static partial class WasdonExamples
    {
        public const string JuliaPaletteShader = "Wasdon/Julia Palette";
        private const float CardWidth = 2.45f;
        private const float CardHeight = 1.62f;
        private const float GalleryHeader = 0.62f;
        private const float GalleryFooter = 0.66f;
        private const float ImageSide = 1.12f;
        private const int TextChunkSize = 12000; // Keep each UI mesh below 65,535 vertices.

        public sealed class JuliaLane
        {
            public string Id, Name, Source;
            public WasdonProgramAsset Program;
        }

        [MenuItem("Tools/Wasdon/Create Julia Gallery")]
        private static void JuliaGalleryFromMenu()
        {
            string error = EnsureExampleScriptsCompiled();
            if (error != null)
            {
                Debug.LogError("Wasdon: " + error);
                EditorUtility.DisplayDialog("Julia gallery", error, "OK");
                return;
            }
            try
            {
                GameObject gallery = CreateJuliaGallery(out Vector2 size);
                Undo.RegisterCreatedObjectUndo(gallery, "Create Julia gallery");
                gallery.transform.position = new Vector3(0f, Mathf.Max(1.5f, size.y / 2f + 0.2f), 0f);
                Selection.activeGameObject = gallery;
            }
            catch (Exception e)
            {
                Debug.LogException(e);
                EditorUtility.DisplayDialog("Julia gallery", e.Message, "OK");
            }
        }

        /// The lanes in Examples/Julia/, ordered by id with the reference last.
        public static List<JuliaLane> FindJuliaLanes()
        {
            var lanes = new Dictionary<string, JuliaLane>();
            string julia = ExamplesFolder + "/Julia";
            foreach (string guid in AssetDatabase.FindAssets("julia t:" + nameof(WasdonProgramAsset), new[] { julia }))
            {
                string path = AssetDatabase.GUIDToAssetPath(guid);
                string file = Path.GetFileNameWithoutExtension(path);
                string folder = Path.GetDirectoryName(path).Replace('\\', '/');
                if (!file.StartsWith("julia-", StringComparison.Ordinal) || folder != julia || !path.EndsWith(".asset", StringComparison.Ordinal)) continue;
                string id = file.Substring("julia-".Length);
                if (id.Length == 0 || lanes.ContainsKey(id)) continue;
                var source = AssetDatabase.LoadAssetAtPath<TextAsset>(folder + "/" + file + ".source.txt");
                string text = source != null ? source.text.Replace("\r\n", "\n") : "";
                int newline = text.IndexOf('\n');
                lanes[id] = new JuliaLane
                {
                    Id = id,
                    Name = newline > 0 ? text.Substring(0, newline).Trim() : id,
                    Source = newline >= 0 ? text.Substring(newline + 1) : "(" + file + ".source.txt is missing)",
                    Program = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(ProjectVersion(id)) ?? AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(path),
                };
            }
            return lanes.Values.OrderBy(l => l.Id == "reference" ? 1 : 0).ThenBy(l => l.Id, StringComparer.Ordinal).ToList();
        }

        private static string ProjectVersion(string id) => "Assets/Wasdon Generated/Julia/" + id + "/Program.asset";

        internal static void DrawJuliaProjectButton(WasdonProgramAsset asset)
        {
            string path = AssetDatabase.GetAssetPath(asset);
            if (Path.GetDirectoryName(path)?.Replace('\\', '/') != ExamplesFolder + "/Julia" ||
                !asset.name.StartsWith("julia-", StringComparison.Ordinal) || asset.name == "julia-reference") return;
            if (!GUILayout.Button("Create editable Julia lane from installed pack…")) return;
            try { Selection.activeObject = CreateJuliaProject(asset.name.Substring("julia-".Length)); }
            catch (Exception e) { Debug.LogError(e.Message, asset); EditorUtility.DisplayDialog("Julia project", e.Message, "OK"); }
        }

        public static WasdonProgramAsset CreateJuliaProject(string id)
        {
            // doctor resolves bundled, local and ZIP-installed packs the same way as build.
            var languages = JsonUtility.FromJson<WasdonSdk.LanguageList>(WasdonSdk.Run("doctor", "--json")).languages;
            var pack = languages?.FirstOrDefault(language => language.id == id);
            if (pack == null) throw new InvalidOperationException("Install the " + id + " language pack in Setup to build this lane.");
            string assetPath = ProjectVersion(id);
            var existing = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(assetPath);
            if (existing != null) return existing;
            string dest = Path.GetDirectoryName(assetPath);
            if (Directory.Exists(dest)) throw new IOException("A directory already exists at " + dest);
            Directory.CreateDirectory(WasdonSdk.Root);
            string stage = Path.Combine(WasdonSdk.Root, "Julia-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(stage);
            try
            {
                CopyJuliaProject(Path.Combine(pack.root, "conformance", "julia"), stage);
                File.WriteAllText(Path.Combine(stage, "wasdon.json"), "{\"version\":1,\"language\":\"" + id + "\"}");
                WasdonSdk.Run("language", "bindings", id, "--output", Path.Combine(stage, "bindings"), "--json");
                Directory.CreateDirectory(Path.GetDirectoryName(dest));
                Directory.Move(stage, dest);
            }
            finally { if (Directory.Exists(stage)) Directory.Delete(stage, true); }
            AssetDatabase.Refresh(ImportAssetOptions.ForceSynchronousImport);
            var asset = ScriptableObject.CreateInstance<WasdonProgramAsset>();
            asset.SetProjectPath(dest);
            AssetDatabase.CreateAsset(asset, assetPath);
            asset.RefreshProgram();
            AssetDatabase.SaveAssets();
            return asset;
        }

        private static void CopyJuliaProject(string source, string dest)
        {
            foreach (string path in Directory.EnumerateFileSystemEntries(source))
            {
                var attrs = File.GetAttributes(path);
                if ((attrs & FileAttributes.ReparsePoint) != 0) continue;
                string name = Path.GetFileName(path), target = Path.Combine(dest, name);
                if ((attrs & FileAttributes.Directory) == 0) { File.Copy(path, target); continue; }
                if (new[] { "bindings", "target", ".wasdon", "zig-out", ".zig-cache", ".build" }.Contains(name)) continue;
                Directory.CreateDirectory(target);
                CopyJuliaProject(path, target);
            }
        }

        /// Build the gallery around its centre. `size` is its extent in metres.
        public static GameObject CreateJuliaGallery(out Vector2 size)
        {
            List<JuliaLane> lanes = FindJuliaLanes();
            if (lanes.Count == 0)
                throw new InvalidOperationException("No Julia lanes were found (Examples/Julia/julia-<id>.asset). Regenerate them with zig build unity.");
            Shader shader = Shader.Find(JuliaPaletteShader);
            if (shader == null) throw new InvalidOperationException("The shader " + JuliaPaletteShader + " is missing from the package.");
            UdonSharpProgramAsset baseline = UdonSharpEditorUtility.GetUdonSharpProgramAsset(typeof(UdonSharpJulia));
            if (baseline == null || baseline.CompiledVersion != UdonSharpProgramVersion.CurrentVersion)
                throw new InvalidOperationException("The UdonSharp baseline UdonSharpJulia is not compiled.");

            int count = lanes.Count + 1;
            int columns = Math.Min(count, 3);
            int rows = (count + columns - 1) / columns;
            size = new Vector2(columns * CardWidth + 0.2f, GalleryHeader + rows * CardHeight + GalleryFooter);
            float top = size.y / 2f;

            var root = new GameObject("Julia Gallery");
            Canvas panel = CreatePanel(root, size);
            PanelText(panel, "Title", "Julia sets in every language", new Vector2(0f, top - 0.13f), new Vector2(size.x - 0.3f, 0.17f), 92);
            var gallery = root.AddUdonSharpComponent<WasdonJuliaGallery>();
            gallery.status = PanelText(panel, "Status", "Press a preset, Animate or Benchmark",
                new Vector2(0f, top - 0.31f), new Vector2(size.x - 0.3f, 0.11f), 50);
            gallery.status.color = new Color(0.62f, 0.72f, 0.76f);
            gallery.presetLabel = PanelText(panel, "Preset", "", new Vector2(0f, top - 0.46f), new Vector2(size.x - 0.3f, 0.11f), 50);
            gallery.presetLabel.color = new Color(0.98f, 0.82f, 0.45f);

            var material = new Material(shader) { name = "Julia palette" };
            material.SetFloat("_MaxIter", gallery.maxIter);
            gallery.palette = material;
            gallery.workers = new UdonBehaviour[count];
            gallery.images = new RawImage[count];
            gallery.results = new Text[count];

            for (int lane = 0; lane < count; lane++)
            {
                bool isBaseline = lane == count - 1;
                int column = lane % columns, row = lane / columns;
                var card = new Vector2((column - (columns - 1) / 2f) * CardWidth, top - GalleryHeader - (row + 0.5f) * CardHeight);
                var image = card + new Vector2(-0.6f, 0.05f);
                string name, code, info;
                var worker = new GameObject(isBaseline ? "UdonSharp" : "julia-" + lanes[lane].Id);
                worker.transform.SetParent(root.transform, false);
                if (isBaseline)
                {
                    name = "UdonSharp (baseline)";
                    gallery.workers[lane] = UdonSharpEditorUtility.GetBackingUdonBehaviour(worker.AddUdonSharpComponent<UdonSharpJulia>());
                    info = ProgramInfo(baseline.SerializedProgramAsset != null ? baseline.SerializedProgramAsset.RetrieveProgram() : null);
                    string script = AssetDatabase.GetAssetPath(baseline.sourceCsScript);
                    code = "=== " + Path.GetFileName(script) + " ===\n" + (baseline.sourceCsScript != null ? baseline.sourceCsScript.text : "");
                }
                else
                {
                    JuliaLane source = lanes[lane];
                    if (source.Program == null) throw new InvalidOperationException("julia-" + source.Id + ".asset is not a Wasdon program asset.");
                    name = source.Name;
                    gallery.workers[lane] = AddProgram(worker, source.Program);
                    gallery.workers[lane].SyncMethod = Networking.SyncType.None;
                    info = ProgramInfo(source.Program.SerializedProgramAsset != null ? source.Program.SerializedProgramAsset.RetrieveProgram() : null);
                    code = source.Source;
                }

                Text label = PanelText(panel, "Lane " + lane, name, image + new Vector2(0f, ImageSide / 2f + 0.08f), new Vector2(ImageSide + 0.08f, 0.13f), 66);
                label.alignment = TextAnchor.MiddleCenter;
                label.color = isBaseline ? new Color(0.37f, 0.79f, 0.93f) : new Color(0.98f, 0.72f, 0.29f);
                gallery.images[lane] = PanelRect(panel, name + " image", image, new Vector2(ImageSide, ImageSide)).gameObject.AddComponent<RawImage>();
                gallery.images[lane].material = material;
                gallery.images[lane].raycastTarget = false;
                gallery.results[lane] = PanelText(panel, name + " result", "Ready", image + new Vector2(0f, -ImageSide / 2f - 0.09f), new Vector2(ImageSide + 0.1f, 0.14f), 40);
                gallery.results[lane].alignment = TextAnchor.UpperCenter;
                Text details = PanelText(panel, name + " size", info, image + new Vector2(0f, -ImageSide / 2f - 0.21f), new Vector2(ImageSide + 0.1f, 0.07f), 34);
                details.alignment = TextAnchor.MiddleCenter;
                details.color = new Color(0.55f, 0.62f, 0.68f);
                CreateCodeView(root.transform, name + " source", card + new Vector2(0.6f, 0f), new Vector2(1.12f, CardHeight - 0.12f), code);

                // Interact on an image cycles the presets.
                var box = root.AddComponent<BoxCollider>();
                box.center = new Vector3(image.x, image.y, -0.005f);
                box.size = new Vector3(ImageSide, ImageSide, 0.004f);
            }

            UdonBehaviour udon = UdonSharpEditorUtility.GetBackingUdonBehaviour(gallery);
            udon.InteractionText = "Next Julia set";
            UdonSharpEditorUtility.CopyProxyToUdon(gallery);

            float width = size.x - 0.3f;
            Canvas presets = CreateControls(root.transform, -top + 0.47f, width);
            string[] presetEvents = { nameof(WasdonJuliaGallery.Preset0), nameof(WasdonJuliaGallery.Preset1), nameof(WasdonJuliaGallery.Preset2), nameof(WasdonJuliaGallery.Preset3), nameof(WasdonJuliaGallery.Preset4) };
            for (int i = 0; i < presetEvents.Length; i++)
                AddControl(presets, gallery.presetNames[i], i, presetEvents.Length, udon, presetEvents[i]);
            Canvas actions = CreateControls(root.transform, -top + 0.19f, width);
            string[] labels = { "Animate", "Benchmark", "Reset", "64", "128", "256" };
            string[] events =
            {
                nameof(WasdonJuliaGallery.Animate), nameof(WasdonJuliaGallery.Benchmark), nameof(WasdonJuliaGallery.ResetGallery),
                nameof(WasdonJuliaGallery.Size64), nameof(WasdonJuliaGallery.Size128), nameof(WasdonJuliaGallery.Size256),
            };
            for (int i = 0; i < labels.Length; i++) AddControl(actions, labels[i], i, labels.Length, udon, events[i]);
            foreach (Text text in presets.GetComponentsInChildren<Text>()) text.fontSize = 56;
            return root;
        }

        /// EXTERN count, heap and code size of an assembled program.
        internal static string ProgramInfo(IUdonProgram program)
        {
            if (program == null) return "not assembled";
            byte[] code = program.ByteCode;
            int externs = CountExterns(code, true);
            if (externs < 0) externs = CountExterns(code, false);
            return (externs < 0 ? "?" : externs.ToString("N0")) + " EXTERN  ·  heap " + program.Heap.GetHeapCapacity().ToString("N0") +
                "  ·  " + (code.Length / 1024f).ToString("F1") + " KB code";
        }

        /// Walk the bytecode; -1 when it does not decode in that byte order.
        private static int CountExterns(byte[] code, bool bigEndian)
        {
            int externs = 0;
            for (int pc = 0; pc + 4 <= code.Length;)
            {
                uint op = bigEndian
                    ? (uint)(code[pc] << 24 | code[pc + 1] << 16 | code[pc + 2] << 8 | code[pc + 3])
                    : BitConverter.ToUInt32(code, pc);
                pc += 4;
                switch (op)
                {
                    case 0: case 2: case 9: break;              // NOP, POP, COPY
                    case 6: externs++; pc += 4; break;          // EXTERN
                    case 1: case 4: case 5: case 7: case 8: pc += 4; break;
                    default: return -1;
                }
            }
            return externs;
        }

        /// A scrollable, read-only text panel on its own UI canvas.
        private static void CreateCodeView(Transform parent, string name, Vector2 center, Vector2 size, string code)
        {
            Canvas canvas = CreateCanvas(parent, name, new Vector3(center.x, center.y, 0f), size);
            canvas.name = name;
            canvas.GetComponent<CanvasScaler>().dynamicPixelsPerUnit = 3f;
            canvas.gameObject.AddComponent<GraphicRaycaster>();
            canvas.gameObject.AddComponent<VRCUiShape>();
            var background = canvas.gameObject.AddComponent<Image>();
            background.color = new Color(0.025f, 0.035f, 0.045f);

            var viewport = new GameObject("Viewport", typeof(RectTransform), typeof(RectMask2D), typeof(Image));
            viewport.transform.SetParent(canvas.transform, false);
            var viewportRect = (RectTransform)viewport.transform;
            viewportRect.anchorMin = Vector2.zero;
            viewportRect.anchorMax = Vector2.one;
            viewportRect.offsetMin = new Vector2(16f, 12f);
            viewportRect.offsetMax = new Vector2(-44f, -12f);
            viewport.GetComponent<Image>().color = new Color(0f, 0f, 0f, 0f); // receives drags

            var content = new GameObject("Content", typeof(RectTransform));
            content.transform.SetParent(viewport.transform, false);
            var contentRect = (RectTransform)content.transform;
            contentRect.anchorMin = new Vector2(0f, 1f);
            contentRect.anchorMax = new Vector2(1f, 1f);
            contentRect.pivot = new Vector2(0.5f, 1f);
            contentRect.offsetMin = Vector2.zero;
            contentRect.offsetMax = Vector2.zero;
            var layout = content.AddComponent<VerticalLayoutGroup>();
            layout.childForceExpandHeight = false;
            layout.childControlHeight = true;
            layout.childControlWidth = true;
            content.AddComponent<ContentSizeFitter>().verticalFit = ContentSizeFitter.FitMode.PreferredSize;
            string expanded = code.Replace("\t", "    ");
            for (int start = 0; start < expanded.Length;)
            {
                int length = Math.Min(TextChunkSize, expanded.Length - start);
                if (start + length < expanded.Length)
                {
                    int newline = expanded.LastIndexOf('\n', start + length - 1, length);
                    if (newline >= start) length = newline - start + 1;
                }
                var chunk = new GameObject("Code", typeof(RectTransform), typeof(Text));
                chunk.transform.SetParent(content.transform, false);
                var text = chunk.GetComponent<Text>();
                text.font = Resources.GetBuiltinResource<Font>("LegacyRuntime.ttf");
                text.fontSize = 24;
                text.lineSpacing = 1.05f;
                text.color = new Color(0.80f, 0.86f, 0.90f);
                text.alignment = TextAnchor.UpperLeft;
                text.horizontalOverflow = HorizontalWrapMode.Wrap;
                text.verticalOverflow = VerticalWrapMode.Overflow;
                text.supportRichText = false;
                text.raycastTarget = false;
                text.text = expanded.Substring(start, length);
                start += length;
            }

            var bar = new GameObject("Scrollbar", typeof(RectTransform), typeof(Image), typeof(Scrollbar));
            bar.transform.SetParent(canvas.transform, false);
            var barRect = (RectTransform)bar.transform;
            barRect.anchorMin = new Vector2(1f, 0f);
            barRect.anchorMax = new Vector2(1f, 1f);
            barRect.pivot = new Vector2(1f, 0.5f);
            barRect.sizeDelta = new Vector2(30f, -24f);
            barRect.anchoredPosition = new Vector2(-8f, 0f);
            bar.GetComponent<Image>().color = new Color(0.10f, 0.13f, 0.16f);
            var area = new GameObject("Sliding Area", typeof(RectTransform));
            area.transform.SetParent(bar.transform, false);
            var areaRect = (RectTransform)area.transform;
            areaRect.anchorMin = Vector2.zero;
            areaRect.anchorMax = Vector2.one;
            areaRect.offsetMin = new Vector2(3f, 3f);
            areaRect.offsetMax = new Vector2(-3f, -3f);
            var handle = new GameObject("Handle", typeof(RectTransform), typeof(Image));
            handle.transform.SetParent(area.transform, false);
            var handleRect = (RectTransform)handle.transform;
            handleRect.offsetMin = Vector2.zero;
            handleRect.offsetMax = Vector2.zero;
            handle.GetComponent<Image>().color = new Color(0.36f, 0.42f, 0.50f);
            var scrollbar = bar.GetComponent<Scrollbar>();
            scrollbar.handleRect = handleRect;
            scrollbar.targetGraphic = handle.GetComponent<Image>();
            scrollbar.direction = Scrollbar.Direction.BottomToTop;

            var scroll = canvas.gameObject.AddComponent<ScrollRect>();
            scroll.content = contentRect;
            scroll.viewport = viewportRect;
            scroll.horizontal = false;
            scroll.vertical = true;
            scroll.movementType = ScrollRect.MovementType.Clamped;
            scroll.scrollSensitivity = 40f;
            scroll.verticalScrollbar = scrollbar;
            scroll.verticalScrollbarVisibility = ScrollRect.ScrollbarVisibility.Permanent;
            scroll.verticalNormalizedPosition = 1f;
        }
    }
}
