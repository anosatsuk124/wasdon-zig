/* Starter template: synced switch toggling `target`, with a Faust DSP included.
 *
 * Fields are declared in `wasdon.meta.json` (or via UDON_META(...) in C).
 * The Faust DSP (`dsp.dsp`) is compiled to `dsp_dsp.h` by `faust -lang c -cn dsp`.
 */
#include "udon.h"
#include "udon_faust.h"
#include "dsp_dsp.h"

UDON_FIELD_SELF_GAMEOBJECT(gameObject);
UDON_FIELD_SELF_BEHAVIOUR(behaviour);
UDON_FIELD_HANDLE(GameObject, target);
UDON_FIELD_BOOL_RW(switchOn);
UDON_FIELD_EVENT_ARG(VRCPlayerApi, onPlayerJoinedPlayer);

static dsp_dsp g_dsp;

static void apply(void) {
    GameObject obj = target();
    if (GameObject_is_valid(obj)) {
        GameObject_SetActive(obj, switchOn());
    }
}

UDON_EVENT(_start) {
    udon_log_str("Hello from Wasdon");
    initdsp_dsp(&g_dsp, 48000);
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

UDON_EVENT(_onDeserialization) {
    apply();
}

UDON_EVENT(_onPlayerJoined) {
    VRCPlayerApi player = onPlayerJoinedPlayer();
    if (VRCPlayerApi_is_valid(player)) {
        udon_log_s(VRCPlayerApi_get_displayName(player));
    }
}
