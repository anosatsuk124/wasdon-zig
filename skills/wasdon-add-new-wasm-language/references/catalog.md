# The Udon node catalog

Open the Worlds project in Unity to generate the local catalog. For standalone use, install
the .NET 8 SDK and run `wasdon nodes setup` in the project directory. Set
`WASDON_NODE_CATALOG` to select an existing export. `wasdon doctor --json` shows the SDK version.

## Getting it

```sh
wasdon nodes catalog --output catalog.json      # language-independent catalog
wasdon language context . --owner UnityEngineGameObject --node __GetComponent__T --pretty
wasdon nodes names __GetComponent__ --owner UnityEngineGameObject --limit 3 --markdown
wasdon nodes catalog --raw --output udon_nodes.txt   # the plain rows
wasdon nodes search GetComponent --limit 10 --json   # substring search
wasdon nodes show UnityEngineTransform.__get_position__UnityEngineVector3 --json
wasdon nodes types Vector3 --json                # types with short names
wasdon nodes events PlayerJoined --json          # labels and argument variables
```

Add `--lang <registered-id>` to `search`/`show` to get the declaration
rendered by your pack's `[bindings].describe`.

## Raw rows (`udon_nodes.txt`)

```
# wasdon-nodes-v1	3.10.6
<node name>	<direction>:<port name>:<Udon type>	…
```

One row per node, sorted ordinally. Ports are tab separated in VM order;
direction is `in`, `in_out` (C# `ref`/`out`) or `out` (result, or an event
argument). Node kinds by name: `Type_<T>` (a type), `Event_<Name>` (an
event), and names containing `.__` (externs). Extern names follow
`<OwnerType>.__<method>__<argTypes joined by _>__<resultType>`; the
argument segment is absent for no arguments. Do not parse names for types:
use the ports.

## Catalog JSON

```json
{
  "abi": "wasdon.v1",
  "sdkVersion": "3.10.6",
  "nodes": [
    {
      "name": "UnityEngineGameObject.__GetComponent__SystemType__UnityEngineComponent",
      "kind": "extern",
      "ports": [
        {"name": "instance", "type": "UnityEngineGameObject", "direction": "in", "role": "receiver", "wasm": "i32", "passing": "handle"},
        {"name": "type", "type": "SystemType", "direction": "in", "role": "argument", "wasm": "i32", "passing": "handle"},
        {"name": "", "type": "UnityEngineComponent", "direction": "out", "role": "result", "wasm": "i32", "passing": "handle"}
      ],
      "owner": "UnityEngineGameObject",
      "method": "GetComponent",
      "member": "method",
      "memberName": "GetComponent_SystemType",
      "overloaded": true,
      "static": false,
      "generic": false,
      "symbol": "UnityEngineGameObject_GetComponent__SystemType__UnityEngineComponent",
      "params": ["…the ports without the result…"],
      "result": {"…": "the result port or null"}
    },
    {"name": "Type_UnityEngineGameObject", "kind": "type", "ports": []},
    {"name": "Event_OnPlayerJoined", "kind": "event", "ports": ["…"], "label": "_onPlayerJoined",
     "variables": [{"name": "onPlayerJoinedPlayer", "type": "VRCSDKBaseVRCPlayerApi"}]}
  ],
  "types": [
    {"name": "UnityEngineGameObject", "short": "GameObject", "wasm": "i32", "passing": "handle", "element": null, "externs": 46},
    {"name": "SystemInt32Array", "short": "Int32Array", "wasm": "i32", "passing": "handle", "element": "SystemInt32", "externs": 39},
    {"name": "SystemSingle", "short": "Single", "wasm": "f32", "passing": "value", "element": null, "externs": 38}
  ],
  "events": [{"name": "OnPlayerJoined", "label": "_onPlayerJoined", "variables": ["…"]}],
  "typeParameters": ["IEnumerableT", "ListT", "T", "T[]", "TArray"]
}
```

Port fields:

- `role`: `receiver` (instance; first port), `argument`, `generic` (hidden
  `SystemType` of a generic method), `result`, `event` (event nodes).
- `wasm`: the WASM value type to declare.
- `passing`: `value`, `handle`, or `cell` (abi.md §5; the port `type` is the
  element type, the array type is `<type>Array`).

Derived extern fields (computed by the CLI so every pack names things the
same way):

- `owner`, `method`; `member` is `method`, `getter` (`get_x`), `setter`
  (`set_x`), `constructor` (`ctor`) or `operator` (`op_Addition`, …);
  getters/setters carry `property` (`x`).
- `memberName`: unique among the owner's members. Equal to `method` when the
  method is not overloaded, else `method_<argTypes>` (`GetComponent_SystemType`,
  `GetComponent_SystemString`), `method_void` for the no-argument overload,
  `method_T…` for a generic overload (`GetComponent_T`), with the result type
  appended in the rare case that is still ambiguous (conversion operators).
- `symbol`: unique across the whole catalog; a valid C identifier. Use it
  for raw-layer names.
- `static`: no receiver port.
- `names`: readable names for every naming convention, computed once so all
  packs agree: `plain` and `unique`, each `{"snake", "camel", "pascal"}`,
  `primary` (this overload keeps the plain name), `overloads` (how many
  share it) and `signature` (`"Array.GetValue(Int32 index1, Int32 index2)
  -> Object"`). `unique` names never collide within an owner in any style
  (a getter `get_Length` and a method `GetLength(dimension)` become
  `get_length` and `get_length_int32`). Use `wasdon nodes names` with a
  method substring and a repeatable `--owner TYPE` filter for exact Udon
  owners. Set `--limit N` to cap the results. Select a style with
  `--style` and the naming policy with `--overloads`.

Types also carry `names` (`{"snake": "vrc_player_api", "camel":
"vrcPlayerApi", "pascal": "VRCPlayerApi"}`). Type fields: `short` drops a namespace prefix (`UnityEngine`, `System`,
`VRCSDKBase`, `VRCSDK3Components`, `TMPro`, …) when the result is unique,
otherwise it is the full name (`SystemObject` and `UnityEngineObject` stay
long). `element` names the element type of array types. `passing: value`
marks the 12 scalar types.

Generic placeholders (`T`, `TArray`, `T[]`, `ListT`, `IEnumerableT`) occur
as port types. The CLI falls back to the SystemObject handle when a handle
type has no declaration. Use the native `type` from the template context.
The separate generic type argument takes a SystemType handle.

The behaviour type for variables is `VRCUdonUdonBehaviour`; externs call it
`VRCUdonCommonInterfacesIUdonEventReceiver`. Map both to one handle type in
your library if your language makes that convenient.
