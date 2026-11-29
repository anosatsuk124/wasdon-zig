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

A source-backed program (`Program.asset`) rebuilds when any file the pack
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
