using System;
using System.IO;
using UnityEditor;
using UnityEngine;

namespace Wasdon
{
    /// <summary>
    /// Makes the CLI available after a VPM install. When the editor loads
    /// and the configured or project CLI does not answer <c>version</c>,
    /// offer once per project (the answer is remembered under
    /// Library/Wasdon/) to install the release matching the package into
    /// Library/Wasdon/SDK. In batch mode the release is installed only when
    /// WASDON_AUTO_INSTALL=1. A CLI that answers is recorded in
    /// Library/Wasdon/cli-path.txt, which the agent skills' scripts read.
    /// </summary>
    [InitializeOnLoad]
    public static class WasdonCliBootstrap
    {
        private const string SessionKey = "Wasdon.CliBootstrapChecked";

        /// Present once the project has been asked about installing.
        public static string PromptMarker => Path.Combine(WasdonSdk.Root, "cli-install-prompted.txt");

        static WasdonCliBootstrap()
        {
            // Once per editor session, not on every script reload.
            if (AssetDatabase.IsAssetImportWorkerProcess() || SessionState.GetBool(SessionKey, false)) return;
            SessionState.SetBool(SessionKey, true);
            if (Application.isBatchMode) Check(false);
            else EditorApplication.delayCall += () => Check(true);
        }

        /// Probe the CLI and install the matching release if it is missing
        /// and the user (or WASDON_AUTO_INSTALL=1) agrees. Returns whether a
        /// working CLI is available afterwards.
        public static bool Check(bool interactive)
        {
            var status = WasdonSdk.Probe();
            if (status.Ok)
            {
                WasdonSdk.RecordCliPath(status.Path);
                return true;
            }
            if (WasdonSdk.PackageVersion == null) return false; // not installed as a package
            bool install;
            if (!interactive || Application.isBatchMode)
            {
                install = Environment.GetEnvironmentVariable("WASDON_AUTO_INSTALL") == "1";
                if (!install)
                {
                    Debug.Log("Wasdon: no working CLI (" + status.Error + "). Set WASDON_AUTO_INSTALL=1 to install release v" +
                        WasdonSdk.PackageVersion + " into Library/Wasdon/SDK, or set WASDON_CLI.");
                    return false;
                }
            }
            else
            {
                if (File.Exists(PromptMarker)) return false;
                try
                {
                    Directory.CreateDirectory(WasdonSdk.Root);
                    File.WriteAllText(PromptMarker, "Asked to install Wasdon CLI v" + WasdonSdk.PackageVersion + " on " + DateTime.UtcNow.ToString("u") + "\n");
                }
                catch (Exception e) when (e is IOException || e is UnauthorizedAccessException) { }
                install = EditorUtility.DisplayDialog("Install the Wasdon CLI?",
                    "Wasdon builds programs and prepares the Linux example with its command-line tool, and coding agents " +
                    "(Claude Code, Codex) use it through the installed skills. No working CLI was found:\n\n" + status.Error +
                    "\n\nInstall release v" + WasdonSdk.PackageVersion + " for this project into Library/Wasdon/SDK now? " +
                    "You can do this later from Tools > Wasdon > Setup.",
                    "Install", "Not now");
            }
            if (!install) return false;
            try
            {
                WasdonSetup.InstallReleaseCli();
            }
            catch (Exception e)
            {
                Debug.LogError("Wasdon could not install the CLI: " + e.Message);
                if (interactive && !Application.isBatchMode)
                    EditorUtility.DisplayDialog("Wasdon CLI", "The installation failed:\n\n" + e.Message, "OK");
                return false;
            }
            status = WasdonSdk.Probe();
            if (status.Ok)
            {
                WasdonSdk.RecordCliPath(status.Path);
                Debug.Log("Wasdon: installed CLI " + status.Version + " at " + status.Path);
            }
            else Debug.LogError("Wasdon: the installed CLI does not answer: " + status.Error);
            return status.Ok;
        }
    }
}
