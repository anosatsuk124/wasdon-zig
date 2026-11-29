# Unity and UdonSharp

## The package

VPM package `io.github.anosatsuk124.wasdon` (**Wasdon Worlds SDK**), from the
community repository
`https://github.com/anosatsuk124/wasdon-zig/releases/latest/download/vpm.json`
(ALCOM: Packages → Add Repository; VCC: Settings → Packages → Add
Repository; then Manage Project → add **Wasdon Worlds SDK**).

On first open it offers to install the CLI into `Library/Wasdon/SDK` and
writes its path to `Library/Wasdon/cli-path.txt`; it installs these agent
skills into `.claude/skills/` and `.agents/skills/` and keeps unmodified
copies current. Menu **Tools → Wasdon**:

| item | does |
|---|---|
| Setup | install/choose the CLI, add packs, **Create world behaviour** |
| Install Agent Skills | refresh `.claude/skills` and `.agents/skills` |
| Create Example Objects | every example in the open scene (π, Mandelbrot, image codec, ragdoll, blockfall, Julia gallery, sort and grid benchmarks, Linux boot) |
| Create Julia Gallery | the same Julia set from every language pack, side by side with timings and source |
| Prepare Linux Boot Example | downloads the Linux kernel built for WebAssembly and translates it locally |

In batch mode set `WASDON_AUTO_INSTALL=1` to install a missing CLI, or set
`WASDON_CLI` to an existing executable. **Setup** displays the version and path.

Choose **Assets → Create → Wasdon → Program from Project…**, select any folder
containing `wasdon.json` (inside or outside Assets) and save `Program.asset` in
Assets. Unity stores the source path relative to the Unity project whenever
possible. Bundled packs, added packs and third-party packs use the same
workflow. The project’s own pack registry takes precedence. An external
project without a registry can use the Unity project's installed packs.

A source-backed program (`Program.asset`) exposes **Build profile** in its
Inspector. The default is Release. Selecting Debug or Release passes
`--profile debug` or `--profile release` to `wasdon build`. The pack runs
the appropriate compiler and returns the module and dependency paths. The
Inspector shows the command, last build time in UTC, duration and diagnostics. The program rebuilds when any file the pack
reported as a dependency changes; errors appear on the asset and in the
Console, and a world build stops on them.

## Calling a Wasdon behaviour from UdonSharp

```csharp
using UdonSharp;
using UnityEngine;
using VRC.Udon;

public class Driver : UdonSharpBehaviour
{
    public UdonBehaviour wasdon;            // the behaviour running the Wasdon program
    private byte[] pixels = new byte[128 * 128];

    public override void Interact()
    {
        wasdon.SetProgramVariable("side", 128);      // an exported field
        wasdon.SetProgramVariable("data", pixels);   // arrays are shared by reference
        wasdon.SendCustomEvent("Load");              // exported functions are events
        wasdon.SendCustomEvent("Run");
        wasdon.SendCustomEvent("Read");
        int finished = (int)wasdon.GetProgramVariable("finished");
    }
}
```

The other direction: give the Wasdon program a field of type
`VRCUdonUdonBehaviour` (assigned in the Inspector) and call
`SendCustomEvent`, `SetProgramVariable` or `GetProgramVariable` on it through
the pack library. UI buttons call events with the UdonBehaviour's
`SendCustomEvent` in their OnClick list.

## Assembly assets

**Create → VRChat → Udon → Wasdon Assembly Program Asset** assembles a
`.uasm.txt` (from `wasdon build` or `wasdon translate`). Unlike the stock
assembly asset it sizes the heap from the program, so large programs load.

## WebAssembly modules

Drop `foo.wasm` under `Assets/` and assign the imported asset directly to
an UdonBehaviour's **Program Source**. The editor runs `wasdon translate`
with optional adjacent `foo.udon_meta.json`, then `wasdon check`. The
default translation handles WASI modules. Edits to the module or sidecar
reimport the program and preserve its references. The asset Inspector and
Console report failures. Use **Translate and check again** after repairing
the source or installing the CLI.

To use an external module choose **Assets → Create → Wasdon → Program from WASM file…**. An existing Wasdon program asset also offers the **Wasm File** source kind. Set **External module path** to the module, absolute or relative to the Unity project
root (for example `../crate/target/wasm32v1-none/release/foo.wasm`). The
Editor watches this file and its adjacent `foo.udon_meta.json`. Assign that
asset to the behaviour and use the same UdonSharp field/event API above.


Package examples retain their `.asset` GUIDs and reference sibling `.wasm`
modules. The CLI translates them at import. Linux requires **Prepare Linux
Boot Example** for its extra assembly pass. For a Julia lane whose pack is
installed, choose **Create editable Julia lane from installed pack…** on the
lane asset. The generated project has the same Debug/Release controls.
