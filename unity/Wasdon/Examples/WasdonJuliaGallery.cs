using System;
using System.Diagnostics;
using UdonSharp;
using UnityEngine;
using UnityEngine.UI;
using VRC.Udon;

namespace Wasdon
{
    /// <summary>
    /// The Julia language gallery: one lane per program implementing
    /// sdk/conformance/reference/julia.zig's interface (every language
    /// pack's conformance/julia, translated by Wasdon) and the UdonSharp
    /// baseline last. All lanes render the same Julia set with the same
    /// integer kernel, so their pixels must be identical; each lane's image
    /// is its program's own output.
    ///
    /// Presets and Interact pick c. Animate moves c around a circle and
    /// re-renders every lane progressively with one Step per frame.
    /// Benchmark times Load + Run of each lane with a Stopwatch, one trial
    /// per frame in rotating order, and shows the median of nine after a
    /// warm-up, with the ratio to UdonSharp (above 1: faster).
    /// </summary>
    [UdonBehaviourSyncMode(BehaviourSyncMode.None)]
    public class WasdonJuliaGallery : UdonSharpBehaviour
    {
        public const int Samples = 9;
        private const int Idle = 0;
        private const int Rendering = 1;
        private const int Animating = 2;
        private const int Benchmarking = 3;
        /// |c| of the animation circle, 0.7885 in Q12.
        private const float CircleRadius = 3229.7f;
        private const float AngleStep = 0.045f;

        [Tooltip("The lane programs. The last one is the UdonSharp baseline.")]
        public UdonBehaviour[] workers;
        public RawImage[] images;
        public Text[] results;
        public Text status;
        public Text presetLabel;
        [Tooltip("Wasdon/Julia Palette, shared by the lane images.")]
        public Material palette;
        public string[] presetNames = { "Spiral", "Douady rabbit", "Siegel disk", "Dragon", "Galaxy" };
        [Tooltip("Real part of each preset's c, Q12 fixed point (4096 = 1.0).")]
        public int[] presetRe = { -3277, -504, -1602, 1167, -2977 };
        [Tooltip("Imaginary part of each preset's c, Q12 fixed point.")]
        public int[] presetIm = { 639, 3051, -2404, 41, 774 };
        [Range(1, 256)] public int side = 128;
        [Range(1, 255)] public int maxIter = 96;
        [Tooltip("Frames over which a preset or an animation step renders.")]
        [Min(1)] public int framesPerImage = 8;

        private byte[][] buffers;
        private Texture2D[] textures;
        private double[] samples;
        private double[] stepMs;
        private bool[] laneDone;
        private string[] verdicts;
        private Stopwatch clock;
        private int initialSide;
        private int mode;
        private int preset;
        private int cre;
        private int cim;
        private float angle;
        private int trial;
        [HideInInspector] public bool complete;
        [HideInInspector] public int rendered;

        private void Start()
        {
            clock = new Stopwatch();
            initialSide = side;
            int lanes = workers.Length;
            textures = new Texture2D[lanes];
            buffers = new byte[lanes][];
            samples = new double[lanes * Samples];
            stepMs = new double[lanes];
            laneDone = new bool[lanes];
            verdicts = new string[lanes];
            for (int lane = 0; lane < lanes; lane++) verdicts[lane] = "";
            ApplySize(side);
            SelectPreset(0);
        }

        public override void Interact() { NextPreset(); }

        public void NextPreset() { SelectPreset((preset + 1) % presetRe.Length); }
        public void Preset0() { SelectPreset(0); }
        public void Preset1() { SelectPreset(1); }
        public void Preset2() { SelectPreset(2); }
        public void Preset3() { SelectPreset(3); }
        public void Preset4() { SelectPreset(4); }

        public void Size64() { Resize(64); }
        public void Size128() { Resize(128); }
        public void Size256() { Resize(256); }

        public void Animate()
        {
            if (mode == Animating)
            {
                mode = Idle;
                ShowStatus("Paused");
                return;
            }
            complete = false;
            angle = Mathf.Atan2(cim, cre);
            SetCircle();
            mode = Animating;
            LoadAll();
        }

        public void Benchmark()
        {
            complete = false;
            mode = Benchmarking;
            trial = 0;
            for (int lane = 0; lane < workers.Length; lane++)
            {
                results[lane].text = "Waiting";
                verdicts[lane] = "";
            }
            ShowStatus("Warming up");
        }

        public void ResetGallery()
        {
            mode = Idle;
            complete = false;
            ApplySize(initialSide);
            SelectPreset(0);
        }

        private void SelectPreset(int index)
        {
            preset = index;
            cre = presetRe[index];
            cim = presetIm[index];
            presetLabel.text = presetNames[index] + "  ·  " + FormatC();
            Render();
        }

        private void Resize(int value)
        {
            bool animating = mode == Animating;
            ApplySize(value);
            if (animating) LoadAll();
            else Render();
        }

        private void Render()
        {
            complete = false;
            mode = Rendering;
            LoadAll();
        }

        private void ApplySize(int value)
        {
            side = Mathf.Clamp(value, 1, 256);
            for (int lane = 0; lane < workers.Length; lane++)
            {
                if (textures[lane] != null) Destroy(textures[lane]);
                Texture2D texture = new Texture2D(side, side, TextureFormat.R8, false, true);
                texture.filterMode = FilterMode.Point;
                texture.wrapMode = TextureWrapMode.Clamp;
                textures[lane] = texture;
                buffers[lane] = new byte[side * side];
                images[lane].texture = texture;
            }
            palette.SetFloat("_MaxIter", maxIter);
        }

        private void Update()
        {
            if (mode == Rendering || mode == Animating) StepLanes();
            else if (mode == Benchmarking) BenchmarkTrial();
        }

        /// Every lane starts the current c, in bands of rows small enough to
        /// finish in `framesPerImage` frames.
        private void LoadAll()
        {
            int rows = Math.Max(1, (side + framesPerImage - 1) / framesPerImage);
            for (int lane = 0; lane < workers.Length; lane++)
            {
                Configure(lane, rows);
                workers[lane].SendCustomEvent("Load");
                laneDone[lane] = false;
                stepMs[lane] = 0;
            }
            ShowStatus(mode == Animating ? "Animating" : "Rendering");
        }

        private void Configure(int lane, int rows)
        {
            UdonBehaviour worker = workers[lane];
            worker.SetProgramVariable("data", buffers[lane]);
            worker.SetProgramVariable("side", side);
            worker.SetProgramVariable("cre", cre);
            worker.SetProgramVariable("cim", cim);
            worker.SetProgramVariable("maxIter", maxIter);
            worker.SetProgramVariable("rowsPerStep", rows);
            worker.SetProgramVariable("finished", 0);
        }

        private void StepLanes()
        {
            bool all = true;
            for (int lane = 0; lane < workers.Length; lane++)
            {
                if (laneDone[lane]) continue;
                UdonBehaviour worker = workers[lane];
                clock.Restart();
                worker.SendCustomEvent("Step");
                clock.Stop();
                stepMs[lane] += clock.Elapsed.TotalMilliseconds;
                worker.SendCustomEvent("Read");
                Upload(lane);
                laneDone[lane] = (int)worker.GetProgramVariable("finished") == 1;
                if (!laneDone[lane]) all = false;
            }
            if (!all) return;
            Compare();
            for (int lane = 0; lane < workers.Length; lane++)
                results[lane].text = stepMs[lane].ToString("F2") + " ms in Step" + verdicts[lane];
            rendered++;
            if (mode == Animating)
            {
                angle += AngleStep;
                SetCircle();
                LoadAll();
            }
            else
            {
                mode = Idle;
                ShowStatus("Rendered");
            }
        }

        private void BenchmarkTrial()
        {
            int lanes = workers.Length;
            int round = trial / lanes;
            int lane = (trial + round) % lanes;
            UdonBehaviour worker = workers[lane];
            Configure(lane, side);
            clock.Restart();
            worker.SendCustomEvent("Load");
            worker.SendCustomEvent("Run");
            clock.Stop();
            double ms = clock.Elapsed.TotalMilliseconds;
            worker.SendCustomEvent("Read");
            if ((int)worker.GetProgramVariable("finished") != 1)
            {
                results[lane].text = "Run did not finish";
                mode = Idle;
                ShowStatus("Benchmark stopped");
                return;
            }
            Upload(lane);
            if (round == 0)
            {
                results[lane].text = "Warm-up " + ms.ToString("F2") + " ms";
            }
            else
            {
                samples[lane * Samples + round - 1] = ms;
                results[lane].text = "Run " + round + " of " + Samples + ": " + ms.ToString("F2") + " ms";
            }
            trial++;
            // Every lane has rendered the same image once.
            if (trial == lanes) Compare();
            if (trial == lanes * (Samples + 1)) ShowResults();
            else ShowStatus(trial < lanes ? "Warming up" : "Benchmark round " + (trial / lanes) + " of " + Samples);
        }

        private void ShowResults()
        {
            int lanes = workers.Length;
            int baseline = lanes - 1;
            double[] sorted = new double[Samples];
            double[] medians = new double[lanes];
            for (int lane = 0; lane < lanes; lane++)
            {
                Array.Copy(samples, lane * Samples, sorted, 0, Samples);
                Array.Sort((Array)sorted);
                medians[lane] = sorted[Samples / 2];
            }
            for (int lane = 0; lane < lanes; lane++)
            {
                string ratio = lane == baseline ? "baseline" : (medians[baseline] / medians[lane]).ToString("F2") + "x U#";
                results[lane].text = "Median " + medians[lane].ToString("F2") + " ms  ·  " + ratio + verdicts[lane];
            }
            mode = Idle;
            complete = true;
            ShowStatus("Median of " + Samples + " timed Load + Run after a warm-up");
        }

        /// Compare every lane's pixels with the UdonSharp baseline's.
        private void Compare()
        {
            int baseline = workers.Length - 1;
            string expected = Convert.ToBase64String(buffers[baseline]);
            for (int lane = 0; lane < baseline; lane++)
                verdicts[lane] = Convert.ToBase64String(buffers[lane]) == expected ? "\nsame pixels as UdonSharp" : "\nPIXELS DIFFER FROM UDONSHARP";
            verdicts[baseline] = "";
        }

        private void Upload(int lane)
        {
            textures[lane].LoadRawTextureData(buffers[lane]);
            textures[lane].Apply(false);
        }

        private void SetCircle()
        {
            cre = Mathf.RoundToInt(CircleRadius * Mathf.Cos(angle));
            cim = Mathf.RoundToInt(CircleRadius * Mathf.Sin(angle));
            presetLabel.text = "Animate  ·  " + FormatC();
        }

        private string FormatC()
        {
            return "c = " + (cre / 4096f).ToString("F3") + (cim < 0 ? " - " : " + ") + (Mathf.Abs(cim) / 4096f).ToString("F3") + "i";
        }

        private void ShowStatus(string state)
        {
            status.text = side + " x " + side + "  ·  " + maxIter + " iterations  ·  " + state;
        }
    }
}
