package main

import "wasdon/bindings/udon"

//wasdon:behaviour sync=manual
type Switch struct {
	GameObject           udon.GameObject    `udon:"gameObject,default=this"`
	Behaviour            udon.UdonBehaviour `udon:"behaviour,default=this"`
	Target               udon.GameObject    `udon:"target,export"`
	SwitchOn             bool               `udon:"switchOn,export,sync=none,setter"`
	OnPlayerJoinedPlayer udon.VRCPlayerApi  `udon:"onPlayerJoinedPlayer"`
}

func apply() {
	target := GetTarget()
	if target.IsValid() {
		target.SetActive(GetSwitchOn())
	}
}

//export _start
func _start() {
	udon.LogStr("Hello from Wasdon")
	apply()
}

//export _interact
func _interact() {
	obj := GetGameObject()
	udon.TakeOwnership(obj)
	if udon.IsOwner(obj) {
		SetSwitchOn(!GetSwitchOn())
		apply()
		udon.RequestSerialization(GetBehaviour())
	}
}

//export _onDeserialization
func _onDeserialization() {
	apply()
}

//export _onPlayerJoined
func _onPlayerJoined() {
	player := GetOnPlayerJoinedPlayer()
	if udon.IsValidHandle(player) {
		udon.Log(player.Get_displayName())
	}
}

func main() {}
