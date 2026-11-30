# Fields, events and sync: `__udon_meta`

Packs either generate this from code (a macro or declaration in the
language's library — prefer it when the pack README shows one) or read
`wasdon.meta.json` from the project. The format is the same.

```json
{
  "version": 1,
  "behaviour": {"syncMode": "manual"},
  "fields": {
    "target": {
      "source": {"kind": "import", "module": "wasdon.field", "name": "target"},
      "type": "gameobject", "export": true
    },
    "switchOn": {
      "source": {"kind": "import", "module": "wasdon.field", "name": "switchOn", "setter": "set_switchOn"},
      "type": "bool", "export": true, "sync": {"enabled": true, "mode": "none"}
    },
    "behaviour": {
      "source": {"kind": "import", "module": "wasdon.field", "name": "behaviour"},
      "type": "VRCUdonUdonBehaviour", "default": "this"
    },
    "onPlayerJoinedPlayer": {
      "source": {"kind": "import", "module": "wasdon.field", "name": "onPlayerJoinedPlayer"},
      "type": "VRCSDKBaseVRCPlayerApi"
    }
  }
}
```

- A field is an Udon variable named by its key (or `udonName`). The code
  reads it with the getter import (`name`) and writes it with the setter
  import (`setter`); both come from module `wasdon.field` by convention.
- `type`: `bool`, `int`, `uint`, `float`, `string`, `object`, `gameobject`,
  `transform`, `udonBehaviour`, or any Udon type name (`SystemByteArray`,
  `UnityEngineTexture2D`, `VRCSDKBaseVRCPlayerApi`, `UnityEngineTransformArray`;
  `wasdon nodes types` lists them).
- `export: true` shows it in the Inspector and makes it reachable with
  `GetProgramVariable`/`SetProgramVariable`.
- `sync`: `{"enabled": true, "mode": "none" | "linear" | "smooth"}`; with
  `behaviour.syncMode` `manual` (call `RequestSerialization`) or
  `continuous`.
- `default`: a number, string, `"this"` (GameObject, Transform,
  UdonBehaviour, Object) or null. Other types can only start as null —
  assign them in the Inspector.
- **Every declared field must be used** (its getter imported); the
  translator rejects a field without an import.
- Event argument variables are fields: `wasdon nodes events PlayerJoined`
  shows `onPlayerJoinedPlayer`.
- `"udonName": "__G__memory", "type": "SystemByteArray"` exposes linear
  memory as a `byte[]` (copy to and from other arrays with one
  `Buffer.BlockCopy`).

Events need no metadata: every exported function `() -> ()` whose name is a
valid Udon label is an event. Standard labels start with `_`
(`_start`, `_update`, `_lateUpdate`, `_interact`, `_onPickup`,
`_onPlayerJoined`, `_onDeserialization`, …); custom ones must not.

Options (rarely needed): `"options": {"recursionUnroll": 16,
"callStackSize": 1024, "memory": {"initialPages": 1, "maxPages": 256}}`.
