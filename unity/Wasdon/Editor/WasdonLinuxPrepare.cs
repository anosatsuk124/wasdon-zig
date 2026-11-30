using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;
using UnityEditor;
using UnityEngine;
using UnityEngine.SceneManagement;

namespace Wasdon
{
    /// <summary>
    /// Tools > Wasdon > Prepare Linux Boot Example. The kernel image is
    /// GPL-2.0 and is not redistributed with the package, so the example's
    /// program is built on the user's machine: download the image the
    /// project tested (verified by SHA-256), translate it with the CLI's
    /// <c>linux-boot</c> subcommand into Assets/Wasdon Generated, and
    /// create the Wasdon program asset the Linux Boot panel runs.
    /// </summary>
    public static class WasdonLinuxPrepare
    {
        public const string MenuPath = "Tools/Wasdon/Prepare Linux Boot Example";
        public const string MenuName = "Tools > Wasdon > Prepare Linux Boot Example";
        public const string KernelUrl = "https://joelseverin.github.io/linux-wasm/vmlinux.wasm";
        public const string KernelSha256 = "3fa6b28252b0d72c826991a8e2e95a9919a9e8ea46d2d38a6d28b91011353d39";
        public const string Folder = "Assets/Wasdon Generated";
        public const string AssemblyPath = Folder + "/linux-boot.uasm.txt";
        public const string AssetPath = Folder + "/linux-boot.asset";
        private const string Title = "Preparing the Linux boot example";

        /// The verified image, kept for the next preparation.
        public static string KernelCache => Path.Combine(WasdonSdk.Root, "linux", "vmlinux.wasm");

        [MenuItem(MenuPath)]
        private static void PrepareFromMenu()
        {
            try
            {
                WasdonProgramAsset asset = Prepare(true);
                int panels = AttachToScenePanels(asset);
                EditorGUIUtility.PingObject(asset);
                EditorUtility.DisplayDialog("Linux boot example",
                    "The Linux program is ready at " + AssetPath + " (heap " + asset.HeapSize.ToString("N0") + " slots)." +
                    (panels > 0 ? "\n\nConnected " + panels + " Linux Boot panel(s) in the open scene." :
                        "\n\nUse Tools > Wasdon > Create Example Objects to add the panel."), "OK");
            }
            catch (OperationCanceledException)
            {
                Debug.Log("Wasdon: Linux preparation was cancelled.");
            }
            catch (Exception e)
            {
                Debug.LogError("Wasdon: Linux preparation failed: " + e.Message);
                EditorUtility.DisplayDialog("Linux boot example", e.Message, "OK");
            }
        }

        /// Download (or reuse) the image, translate it and create the asset.
        /// WASDON_LINUX_WASM names a local copy of the image to use instead
        /// of the download; it must have the same SHA-256.
        public static WasdonProgramAsset Prepare(bool interactive)
        {
            var cli = WasdonSdk.Probe();
            if (!cli.Ok)
                throw new InvalidOperationException("No working Wasdon CLI: " + cli.Error +
                    "\nInstall it with Tools > Wasdon > Setup > Install release CLI, then prepare Linux again.");
            string kernel = ObtainKernel(interactive);
            Translate(cli, kernel);
            return CreateAsset();
        }

        private static string ObtainKernel(bool interactive)
        {
            string local = Environment.GetEnvironmentVariable("WASDON_LINUX_WASM");
            if (!string.IsNullOrEmpty(local)) return Verified(local, false);
            if (File.Exists(KernelCache) && Sha256File(KernelCache) == KernelSha256) return KernelCache;
            try
            {
                Download(KernelUrl, KernelCache);
                return KernelCache;
            }
            catch (Exception e) when (!(e is OperationCanceledException) && interactive && !Application.isBatchMode)
            {
                if (!EditorUtility.DisplayDialog("Linux boot example",
                        "The kernel image could not be downloaded:\n\n" + e.Message + "\n\nChoose a local copy of vmlinux.wasm " +
                        "(SHA-256 " + KernelSha256 + ")?", "Choose file…", "Cancel"))
                    throw new OperationCanceledException();
                string chosen = EditorUtility.OpenFilePanel("vmlinux.wasm", "", "wasm");
                if (string.IsNullOrEmpty(chosen)) throw new OperationCanceledException();
                return Verified(chosen, true);
            }
        }

        /// Check a local image and, when `cache`, keep a copy of it.
        private static string Verified(string path, bool cache)
        {
            if (!File.Exists(path)) throw new FileNotFoundException("No kernel image at " + path);
            string digest = Sha256File(path);
            if (digest != KernelSha256)
                throw new InvalidDataException(path + " has SHA-256 " + digest + ", not the tested image's " + KernelSha256 + ".");
            if (!cache) return path;
            Directory.CreateDirectory(Path.GetDirectoryName(KernelCache));
            File.Copy(path, KernelCache, true);
            return KernelCache;
        }

        private static void Download(string url, string dest)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(dest));
            string part = dest + ".part";
            long received = 0, total = -1;
            using (var cancel = new CancellationTokenSource())
            using (var client = new HttpClient { Timeout = Timeout.InfiniteTimeSpan })
            {
                Task<string> download = Task.Run(async () =>
                {
                    using (var response = await client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, cancel.Token))
                    {
                        response.EnsureSuccessStatusCode();
                        Interlocked.Exchange(ref total, response.Content.Headers.ContentLength ?? -1);
                        using (var input = await response.Content.ReadAsStreamAsync())
                        using (var output = File.Create(part))
                        using (var sha = SHA256.Create())
                        {
                            var buffer = new byte[1 << 16];
                            int n;
                            while ((n = await input.ReadAsync(buffer, 0, buffer.Length, cancel.Token)) > 0)
                            {
                                output.Write(buffer, 0, n);
                                sha.TransformBlock(buffer, 0, n, null, 0);
                                Interlocked.Add(ref received, n);
                            }
                            sha.TransformFinalBlock(buffer, 0, 0);
                            return Hex(sha.Hash);
                        }
                    }
                });
                try
                {
                    while (!download.Wait(100))
                    {
                        if (Application.isBatchMode) continue;
                        long got = Interlocked.Read(ref received), size = Interlocked.Read(ref total);
                        string info = "Downloading vmlinux.wasm  " + (got / 1048576.0).ToString("F1") +
                            (size > 0 ? " of " + (size / 1048576.0).ToString("F1") : "") + " MB";
                        if (EditorUtility.DisplayCancelableProgressBar(Title, info, size > 0 ? (float)got / size : 0f))
                        {
                            cancel.Cancel();
                            try { download.Wait(); } catch (AggregateException) { }
                            throw new OperationCanceledException();
                        }
                    }
                }
                catch (AggregateException e)
                {
                    File.Delete(part);
                    throw new IOException("Downloading " + url + " failed: " + e.GetBaseException().Message);
                }
                catch (OperationCanceledException)
                {
                    File.Delete(part);
                    throw;
                }
                finally
                {
                    if (!Application.isBatchMode) EditorUtility.ClearProgressBar();
                }
                if (download.Result != KernelSha256)
                {
                    File.Delete(part);
                    throw new InvalidDataException("The image downloaded from " + url + " has SHA-256 " + download.Result +
                        ", not the tested image's " + KernelSha256 + ". The address may now serve another build; " +
                        "see examples/linux/README.md in the repository and choose a local copy of the tested image.");
                }
                if (File.Exists(dest)) File.Replace(part, dest, null);
                else File.Move(part, dest);
            }
        }

        private static void Translate(WasdonSdk.CliStatus cli, string kernel)
        {
            string temp = Path.Combine(WasdonSdk.Root, "linux", "linux-boot.uasm.txt");
            Directory.CreateDirectory(Path.GetDirectoryName(temp));
            if (File.Exists(temp)) File.Delete(temp);
            try
            {
                WasdonNodeExporter.EnsureProjectCatalog();
                WasdonSdk.RunWithProgress(Title, "Translating the kernel into Udon Assembly", 20, cli.Path,
                    "linux-boot", Path.GetFullPath(kernel), "-o", temp);
            }
            catch (InvalidOperationException e) when (e.Message.Contains("unknown subcommand"))
            {
                throw new InvalidOperationException("The Wasdon CLI " + cli.Version + " at " + cli.Path +
                    " cannot prepare Linux (it has no linux-boot subcommand). Install the CLI release that matches " +
                    "the package with Tools > Wasdon > Setup > Install release CLI.");
            }
            if (!File.Exists(temp)) throw new FileNotFoundException("The CLI did not write " + temp);
            Directory.CreateDirectory(Folder);
            string dest = Path.GetFullPath(AssemblyPath);
            if (File.Exists(dest)) File.Replace(temp, dest, null);
            else File.Move(temp, dest);
            try
            {
                if (!Application.isBatchMode) EditorUtility.DisplayProgressBar(Title, "Importing " + AssemblyPath, 0.5f);
                AssetDatabase.ImportAsset(Folder, ImportAssetOptions.ForceSynchronousImport);
                AssetDatabase.ImportAsset(AssemblyPath, ImportAssetOptions.ForceSynchronousImport | ImportAssetOptions.ForceUpdate);
            }
            finally
            {
                if (!Application.isBatchMode) EditorUtility.ClearProgressBar();
            }
        }

        private static WasdonProgramAsset CreateAsset()
        {
            var source = AssetDatabase.LoadAssetAtPath<TextAsset>(AssemblyPath);
            if (source == null) throw new FileNotFoundException("Unity did not import " + AssemblyPath);
            var asset = AssetDatabase.LoadAssetAtPath<WasdonProgramAsset>(AssetPath);
            if (asset == null)
            {
                asset = ScriptableObject.CreateInstance<WasdonProgramAsset>();
                asset.assemblySource = source;
                AssetDatabase.CreateAsset(asset, AssetPath);
            }
            else
            {
                asset.assemblySource = source;
                EditorUtility.SetDirty(asset);
            }
            try
            {
                if (!Application.isBatchMode) EditorUtility.DisplayProgressBar(Title, "Assembling the Udon program (this takes a while)", 0.8f);
                asset.RefreshProgram();
            }
            finally
            {
                if (!Application.isBatchMode) EditorUtility.ClearProgressBar();
            }
            if (!asset.BuildSucceeded) throw new InvalidOperationException("The Linux program did not assemble: " + asset.BuildError);
            AssetDatabase.SaveAssets();
            return asset;
        }

        /// Connect Linux Boot panels in the open scenes that were created
        /// before the program existed.
        public static int AttachToScenePanels(WasdonProgramAsset asset)
        {
            int count = 0;
            for (int i = 0; i < SceneManager.sceneCount; i++)
            {
                Scene scene = SceneManager.GetSceneAt(i);
                if (!scene.isLoaded) continue;
                foreach (GameObject root in scene.GetRootGameObjects())
                foreach (WasdonLinuxBoot boot in root.GetComponentsInChildren<WasdonLinuxBoot>(true))
                {
                    if (boot.kernel != null) continue;
                    WasdonExamples.AttachLinuxKernel(boot, asset);
                    count++;
                }
            }
            return count;
        }

        private static string Sha256File(string path)
        {
            using (var sha = SHA256.Create())
            using (var stream = File.OpenRead(path))
                return Hex(sha.ComputeHash(stream));
        }

        private static string Hex(byte[] bytes) => string.Concat(bytes.Select(b => b.ToString("x2")));
    }
}
