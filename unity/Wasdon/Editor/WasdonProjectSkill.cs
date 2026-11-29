using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;
using UnityEditor;
using UnityEditor.PackageManager;
using UnityEngine;

namespace Wasdon
{
    /// <summary>
    /// Installs the agent skills bundled in the package's <c>Skills~</c>
    /// folder (one directory per skill: SKILL.md and optional scripts/,
    /// references/ and assets/) into the project, for Claude Code at
    /// <c>.claude/skills/&lt;name&gt;/</c> and for Codex and other agents at
    /// <c>.agents/skills/&lt;name&gt;/</c>.
    ///
    /// Every installed skill folder holds <c>.wasdon-managed.json</c>: the
    /// package version and the SHA-256 of each file as it was installed. A
    /// later package version writes a file only when it is missing or still
    /// matches the recorded hash, so files the project author edited are
    /// kept. Symbolic links are never written through.
    /// </summary>
    public static class WasdonProjectSkill
    {
        public const string ManifestName = ".wasdon-managed.json";
        public static readonly string[] AgentDirectories = { ".claude/skills", ".agents/skills" };
        // The single-file copy earlier versions stamped into .agents/skills.
        private const string LegacyStamp = "\n<!-- Wasdon managed copy ";

        public sealed class Report
        {
            public readonly List<string> Added = new List<string>();
            public readonly List<string> Updated = new List<string>();
            public readonly List<string> Removed = new List<string>();
            public readonly List<string> Kept = new List<string>();
            public readonly List<string> Skipped = new List<string>();
            public readonly List<string> Failed = new List<string>();
            public readonly List<string> Skills = new List<string>();
            public string Source;
            public bool Changed => Added.Count + Updated.Count + Removed.Count > 0;

            public string Summary()
            {
                if (Source == null) return "No bundled skills were found (the package has no Skills~ folder).";
                var text = new StringBuilder();
                text.Append(Skills.Count).Append(" skill(s) (").Append(string.Join(", ", Skills)).Append(") for ")
                    .Append(string.Join(" and ", AgentDirectories)).Append(".\n");
                Section(text, "Added", Added);
                Section(text, "Updated", Updated);
                Section(text, "Removed", Removed);
                Section(text, "Kept (edited in this project)", Kept);
                Section(text, "Skipped (symbolic link)", Skipped);
                Section(text, "Failed", Failed);
                if (!Changed && Kept.Count + Skipped.Count + Failed.Count == 0) text.Append("Everything was up to date.");
                return text.ToString().TrimEnd();
            }

            private static void Section(StringBuilder text, string title, List<string> items)
            {
                if (items.Count == 0) return;
                text.Append(title).Append(":\n");
                foreach (string item in items.Take(12)) text.Append("  ").Append(item).Append('\n');
                if (items.Count > 12) text.Append("  … and ").Append(items.Count - 12).Append(" more\n");
            }
        }

        [InitializeOnLoadMethod]
        private static void OnLoad()
        {
            if (AssetDatabase.IsAssetImportWorkerProcess()) return;
            InstallAndLog();
            Events.registeredPackages += changes =>
            {
                if (changes.added.Concat(changes.changedTo).Any(p => p.name == WasdonSdk.Package)) InstallAndLog();
            };
        }

        private static void InstallAndLog()
        {
            var report = Install();
            if (report.Changed || report.Failed.Count > 0)
                Debug.Log("Wasdon agent skills: " + report.Summary());
        }

        [MenuItem("Tools/Wasdon/Install Agent Skills")]
        private static void InstallFromMenu()
        {
            var report = Install();
            Debug.Log("Wasdon agent skills: " + report.Summary());
            EditorUtility.DisplayDialog("Wasdon agent skills", report.Summary(), "OK");
        }

        private static string ProjectRoot => Path.GetDirectoryName(Application.dataPath);

        private static UnityEditor.PackageManager.PackageInfo Package =>
            UnityEditor.PackageManager.PackageInfo.FindForAssetPath("Packages/" + WasdonSdk.Package + "/package.json");

        /// The folder of bundled skills: the package's Skills~, or the
        /// repository's skills/ when the package is a checkout's unity/Wasdon.
        public static string SourceDirectory()
        {
            string package = Package?.resolvedPath ?? Path.Combine(ProjectRoot, "Packages", WasdonSdk.Package);
            string bundled = Path.Combine(package, "Skills~");
            if (Directory.Exists(bundled)) return bundled;
            string checkout = Path.GetFullPath(Path.Combine(package, "..", ".."));
            if (File.Exists(Path.Combine(checkout, "build.zig")) && Directory.Exists(Path.Combine(checkout, "skills")))
                return Path.Combine(checkout, "skills");
            return null;
        }

        /// Install or refresh every bundled skill for every agent.
        public static Report Install()
        {
            var report = new Report();
            string source;
            try { source = SourceDirectory(); }
            catch (Exception e) { report.Failed.Add(e.Message); return report; }
            if (source == null || IsLink(source)) return report;
            report.Source = source;
            string version = Package?.version ?? "unknown";
            foreach (string skill in Directory.GetDirectories(source).OrderBy(d => d, StringComparer.Ordinal))
            {
                string name = Path.GetFileName(skill);
                string entry = Path.Combine(skill, "SKILL.md");
                if (IsLink(skill) || name.StartsWith(".", StringComparison.Ordinal) || !File.Exists(entry) || IsLink(entry)) continue;
                SortedDictionary<string, byte[]> files;
                try { files = SourceFiles(skill); }
                catch (Exception e) when (e is IOException || e is UnauthorizedAccessException)
                {
                    report.Failed.Add(name + ": " + e.Message);
                    continue;
                }
                report.Skills.Add(name);
                foreach (string agent in AgentDirectories) InstallSkill(agent, name, files, version, report);
            }
            return report;
        }

        private static SortedDictionary<string, byte[]> SourceFiles(string skill)
        {
            var files = new SortedDictionary<string, byte[]>(StringComparer.Ordinal);
            var pending = new Stack<string>();
            pending.Push(skill);
            while (pending.Count > 0)
            {
                string dir = pending.Pop();
                foreach (string sub in Directory.GetDirectories(dir))
                    if (!IsLink(sub)) pending.Push(sub);
                foreach (string file in Directory.GetFiles(dir))
                {
                    string name = Path.GetFileName(file);
                    if (IsLink(file) || name == ManifestName || name == ".DS_Store") continue;
                    files[file.Substring(skill.Length + 1).Replace('\\', '/')] = File.ReadAllBytes(file);
                }
            }
            return files;
        }

        private static void InstallSkill(string agent, string name, SortedDictionary<string, byte[]> files, string version, Report report)
        {
            string shownRoot = agent + "/" + name;
            if (HasLink(ProjectRoot, shownRoot + "/" + ManifestName))
            {
                report.Skipped.Add(shownRoot);
                return;
            }
            string dest = Path.Combine(ProjectRoot, agent, name);
            string manifestPath = Path.Combine(dest, ManifestName);
            try
            {
                var installed = ReadManifest(manifestPath) ?? Legacy(dest);
                var next = new SortedDictionary<string, string>(StringComparer.Ordinal);
                foreach (var file in files)
                {
                    string shown = shownRoot + "/" + file.Key;
                    string target = Path.Combine(dest, file.Key);
                    string recorded;
                    installed.TryGetValue(file.Key, out recorded);
                    if (HasLink(dest, file.Key))
                    {
                        report.Skipped.Add(shown);
                        if (recorded != null) next[file.Key] = recorded;
                        continue;
                    }
                    string want = Sha256(file.Value);
                    if (!File.Exists(target))
                    {
                        Write(target, file.Value);
                        report.Added.Add(shown);
                        next[file.Key] = want;
                    }
                    else
                    {
                        string have = Sha256(File.ReadAllBytes(target));
                        if (have == want) next[file.Key] = want;
                        else if (recorded == have)
                        {
                            Write(target, file.Value);
                            report.Updated.Add(shown);
                            next[file.Key] = want;
                        }
                        else
                        {
                            // Edited here, or there before Wasdon managed it.
                            report.Kept.Add(shown);
                            if (recorded != null) next[file.Key] = recorded;
                            continue;
                        }
                    }
                    if (IsScript(file.Key)) MakeExecutable(target);
                }
                // Files an earlier version installed and this one no longer ships.
                foreach (var old in installed)
                {
                    if (files.ContainsKey(old.Key) || HasLink(dest, old.Key)) continue;
                    string target = Path.Combine(dest, old.Key);
                    if (!File.Exists(target)) continue;
                    if (Sha256(File.ReadAllBytes(target)) == old.Value)
                    {
                        File.Delete(target);
                        report.Removed.Add(shownRoot + "/" + old.Key);
                    }
                    else report.Kept.Add(shownRoot + "/" + old.Key);
                }
                string manifest = ManifestJson(version, name, next);
                if (!File.Exists(manifestPath) || File.ReadAllText(manifestPath) != manifest)
                    Write(manifestPath, new UTF8Encoding(false).GetBytes(manifest));
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException)
            {
                report.Failed.Add(shownRoot + ": " + e.Message);
                Debug.LogWarning("Wasdon could not install the agent skill at " + dest + "\n" + e.Message);
            }
        }

        private static bool IsScript(string relative) => relative.StartsWith("scripts/", StringComparison.Ordinal);

        /// Whether `relative` (with '/' separators) under `root` passes
        /// through a symbolic link or other reparse point.
        private static bool HasLink(string root, string relative)
        {
            string path = root;
            foreach (string part in relative.Split('/'))
            {
                path = Path.Combine(path, part);
                if (IsLink(path)) return true;
            }
            return false;
        }

        private static bool IsLink(string path)
        {
            try { return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0; }
            catch (FileNotFoundException) { return false; }
            catch (DirectoryNotFoundException) { return false; }
        }

        private static string Sha256(byte[] data)
        {
            using (var sha = SHA256.Create())
                return string.Concat(sha.ComputeHash(data).Select(b => b.ToString("x2")));
        }

        private static void Write(string path, byte[] data)
        {
            string dir = Path.GetDirectoryName(path);
            Directory.CreateDirectory(dir);
            string temp = Path.Combine(dir, "." + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                File.WriteAllBytes(temp, data);
                if (File.Exists(path)) File.Replace(temp, path, null);
                else File.Move(temp, path);
            }
            finally
            {
                if (File.Exists(temp)) File.Delete(temp);
            }
        }

        [DllImport("libc", EntryPoint = "chmod", SetLastError = true)]
        private static extern int Chmod(string path, int mode);

        private static void MakeExecutable(string path)
        {
            if (WasdonSdk.Windows) return;
            const int mode = 0x1ED; // 0755
            try
            {
                if (Chmod(path, mode) == 0) return;
            }
            catch (Exception e) when (e is DllNotFoundException || e is EntryPointNotFoundException) { }
            try { WasdonSdk.ProcessOutput("/bin/chmod", "755", path); }
            catch (Exception e) { Debug.LogWarning("Wasdon could not make " + path + " executable: " + e.Message); }
        }

        // ------------------------------------------------------------------
        //  .wasdon-managed.json
        // ------------------------------------------------------------------

        private static Dictionary<string, string> ReadManifest(string path)
        {
            if (!File.Exists(path)) return null;
            var result = new Dictionary<string, string>(StringComparer.Ordinal);
            JObject files;
            try { files = JObject.Parse(File.ReadAllText(path))["files"] as JObject; }
            catch (JsonException) { return result; }
            if (files == null) return result;
            foreach (var entry in files.Properties())
            {
                string relative = entry.Name;
                if (!Path.IsPathRooted(relative) && !relative.Contains("\\") &&
                    relative.Split('/').All(part => part.Length > 0 && part != "." && part != ".." && !part.Contains(":")) &&
                    relative != ManifestName && entry.Value.Type == JTokenType.String)
                    result[relative] = (string)entry.Value;
            }
            return result;
        }

        private static string ManifestJson(string version, string name, SortedDictionary<string, string> files) =>
            JsonConvert.SerializeObject(new { package = WasdonSdk.Package, version, skill = name, files },
                Formatting.Indented) + "\n";

        /// Earlier versions installed only SKILL.md, into .agents/skills, with
        /// a stamp that tells an unedited copy from an edited one. Treat an
        /// unedited stamped copy as managed so it is replaced.
        private static Dictionary<string, string> Legacy(string dest)
        {
            var result = new Dictionary<string, string>(StringComparer.Ordinal);
            string skill = Path.Combine(dest, "SKILL.md");
            if (!File.Exists(skill) || IsLink(skill)) return result;
            byte[] bytes = File.ReadAllBytes(skill);
            string text = Encoding.UTF8.GetString(bytes).Replace("\r\n", "\n");
            int stamp = text.LastIndexOf(LegacyStamp, StringComparison.Ordinal);
            if (stamp < 0) return result;
            string body = text.Substring(0, stamp);
            if (text == body + LegacyStamp + Hash128.Compute(body) + " -->\n") result["SKILL.md"] = Sha256(bytes);
            return result;
        }
    }
}
