# Networking patterns

VRChat syncs Udon variables marked `sync` from the object's **owner** to
everyone else. [VRChat networking](https://creators.vrchat.com/worlds/udon/networking/)

## Manual sync (state that changes on interaction)

Metadata: `"behaviour": {"syncMode": "manual"}`, the state as a synced field
with a setter, plus `gameObject` and `behaviour` fields with `"default": "this"`.

```
_interact:
    Networking.SetOwner(Networking.LocalPlayer, gameObject)
    if Networking.IsOwner(gameObject):
        state = newValue          // setter of the synced field
        apply()                   // show it locally
        behaviour.RequestSerialization()
_onDeserialization:               // non-owners, after receiving
    apply()
_start:
    apply()                       // late joiners: synced values arrive before/with deserialization
```

## Continuous sync

`"syncMode": "continuous"` and `"sync": {"enabled": true, "mode": "linear"}`
or `"smooth"` for positions and other interpolated numbers; the owner writes
every frame in `_update`.

## Events over the network

`SendCustomNetworkEvent(NetworkEventTarget.All, "Name")` runs a custom event
on every client (`Owner` for the owner only). Use it for one-shot actions;
use synced fields for state, because late joiners never see past events.

## Players

`_onPlayerJoined` / `_onPlayerLeft` deliver the player in
`onPlayerJoinedPlayer` / `onPlayerLeftPlayer` (declare them as fields of type
`VRCSDKBaseVRCPlayerApi`); read them during the event only. `IsValid` before
use: players leave.

## Testing

The emulator (`wasdon run`) stubs ownership and serialization for one
client. For real behaviour, VRChat SDK → Build & Test with **Number of
Clients** 2: interact on each client, then restart one and rejoin to check
late-join state.
