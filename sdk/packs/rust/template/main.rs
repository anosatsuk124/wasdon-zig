#![no_std]
mod bindings;
use bindings::*;

fn apply() {
    let go = target::get();
    if Handle::is_valid(go) {
        go.set_active(switchOn::get())
    }
}

behaviour! {
    sync "manual";
    fields {
        gameObject: GameObject [default="this"];
        behaviour: Behaviour [default="this"];
        target: GameObject [export=true];
        switchOn: bool => set_switchOn [export=true, sync="none"];
        onPlayerJoinedPlayer: VRCSDKBaseVRCPlayerApi [];
    }
    events {
        fn _start() {
            log("Hello from Wasdon");
            apply();
        }
        fn _interact() {
            let go = gameObject::get();
            take_ownership(go);
            if is_owner(go) {
                switchOn::set(!switchOn::get());
                apply();
                behaviour::get().request_serialization();
            }
        }
        fn _onDeserialization() { apply() }
        fn _onPlayerJoined() {
            let player = onPlayerJoinedPlayer::get();
            if Handle::is_valid(player) { log(player.get_display_name()) }
        }
    }
}
