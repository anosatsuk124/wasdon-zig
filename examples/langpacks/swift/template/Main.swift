// Wasdon Swift Starter — synced switch that toggles a target GameObject.
// Fields are declared in `wasdon.meta.json` and exposed via `Fields.*`.

@inline(__always)
func applySwitch() {
    let target = Fields.target
    if target.isValid {
        target.setActive(Fields.switchOn)
    }
}

@_expose(wasm, "_start")
@_cdecl("_start")
public func _start() {
    Udon.log("Hello from Wasdon")
    applySwitch()
}

@_expose(wasm, "_interact")
@_cdecl("_interact")
public func _interact() {
    let go = Fields.gameObject
    Udon.takeOwnership(go)
    if Udon.isOwner(go) {
        Fields.switchOn = !Fields.switchOn
        applySwitch()
        Udon.requestSerialization(Fields.behaviour)
    }
}

@_expose(wasm, "_onDeserialization")
@_cdecl("_onDeserialization")
public func _onDeserialization() {
    applySwitch()
}

@_expose(wasm, "_onPlayerJoined")
@_cdecl("_onPlayerJoined")
public func _onPlayerJoined() {
    let player = Fields.onPlayerJoinedPlayer
    if player.isValid {
        Udon.log(player.get_displayName())
    }
}
