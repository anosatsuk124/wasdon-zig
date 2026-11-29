#include "wasdon.hpp"
using namespace wasdon;

#define FIELDS(X) \
    X(RO, GameObject, gameObject, gameobject, WD_DEFAULT("this")) \
    X(RO, IUdonEventReceiver, behaviour, VRCUdonUdonBehaviour, WD_DEFAULT("this")) \
    X(RO, GameObject, target, gameobject, WD_EXPORT) \
    X(RW, bool, switchOn, bool, WD_EXPORT WD_SYNC(none)) \
    X(RO, VRCPlayerApi, onPlayerJoinedPlayer, VRCSDKBaseVRCPlayerApi, "")
#define EVENTS(X) X(start, _start) X(interact, _interact) \
    X(deserialized, _onDeserialization) X(joined, _onPlayerJoined)
WD_BEHAVIOUR(manual, FIELDS, EVENTS)

static void apply() {
    auto target = field::target();
    if (target.isValid()) target.setActive(field::switchOn());
}
void start() {
    log("Hello from Wasdon");
    apply();
}
void interact() {
    auto go = field::gameObject();
    takeOwnership(go);
    if (isOwner(go)) {
        field::set_switchOn(!field::switchOn());
        apply();
        requestSerialization(field::behaviour());
    }
}
void deserialized() { apply(); }
void joined() {
    auto player = field::onPlayerJoinedPlayer();
    if (player.isValid()) log(player.get_displayName());
}
