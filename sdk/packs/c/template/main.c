/* Starter behaviour: a synced switch that shows or hides `target`.
 * Interact to toggle; the owner serializes `switchOn`, everyone applies it. */
#include "bindings/udon.h"

#define FIELDS(F)                                                                    \
  F(gameObject,           GameObject,    "gameobject",             UDON_THIS)        \
  F(behaviour,            UdonBehaviour, "VRCUdonUdonBehaviour",   UDON_THIS)        \
  F(target,               GameObject,    "gameobject",             UDON_EXPORT)      \
  F(switchOn,             bool,          "bool",                   UDON_EXPORT UDON_SYNC) \
  F(onPlayerJoinedPlayer, VRCPlayerApi,  "VRCSDKBaseVRCPlayerApi", UDON_PRIVATE)
UDON_BEHAVIOUR(UDON_SYNC_MANUAL, FIELDS)

static void apply(void) {
  GameObject t = target();
  if (udon_valid(t)) GameObject_set_active(t, switchOn());
}

UDON_EVENT(_start) {
  udon_log("Hello from Wasdon");
  apply();
}

UDON_EVENT(_interact) {
  udon_take_ownership(gameObject());
  if (udon_is_owner(gameObject())) {
    set_switchOn(!switchOn());
    apply();
    udon_request_serialization(behaviour());
  }
}

UDON_EVENT(_onDeserialization) { apply(); }

UDON_EVENT(_onPlayerJoined) {
  VRCPlayerApi player = onPlayerJoinedPlayer();
  if (udon_valid(player)) udon_log(VRCPlayerApi_get_display_name(player));
}
