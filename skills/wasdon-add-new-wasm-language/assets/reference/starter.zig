//! Reference for the starter template (`template/`): a synced switch that
//! shows or hides `target`. Written against the bare `wasdon.v1` ABI.
const ext = struct {
    fn f(comptime T: type, comptime name: []const u8) *const T {
        return @extern(*const T, .{ .library_name = "wasdon.v1", .name = name });
    }
};
const log = ext.f(fn (i32) callconv(.c) void, "UnityEngineDebug.__Log__SystemObject__SystemVoid");
const isValid = ext.f(fn (i32) callconv(.c) i32, "VRCSDKBaseUtilities.__IsValid__SystemObject__SystemBoolean");
const setActive = ext.f(fn (i32, i32) callconv(.c) void, "UnityEngineGameObject.__SetActive__SystemBoolean__SystemVoid");
const localPlayer = ext.f(fn () callconv(.c) i32, "VRCSDKBaseNetworking.__get_LocalPlayer__VRCSDKBaseVRCPlayerApi");
const setOwner = ext.f(fn (i32, i32) callconv(.c) void, "VRCSDKBaseNetworking.__SetOwner__VRCSDKBaseVRCPlayerApi_UnityEngineGameObject__SystemVoid");
const isOwner = ext.f(fn (i32) callconv(.c) i32, "VRCSDKBaseNetworking.__IsOwner__UnityEngineGameObject__SystemBoolean");
const requestSerialization = ext.f(fn (i32) callconv(.c) void, "VRCUdonCommonInterfacesIUdonEventReceiver.__RequestSerialization__SystemVoid");
const displayName = ext.f(fn (i32) callconv(.c) i32, "VRCSDKBaseVRCPlayerApi.__get_displayName__SystemString");
const copyString = @extern(*const fn ([*]const u8, usize) callconv(.c) i32, .{ .library_name = "udon.static", .name = "SystemString.__Copy__SystemString__SystemString" });

fn field(comptime name: []const u8) *const fn () callconv(.c) i32 {
    return @extern(*const fn () callconv(.c) i32, .{ .library_name = "wasdon.field", .name = name });
}
const gameObject = field("gameObject");
const behaviour = field("behaviour");
const target = field("target");
const switchOn = field("switchOn");
const joinedPlayer = field("onPlayerJoinedPlayer");
const setSwitch = @extern(*const fn (i32) callconv(.c) void, .{ .library_name = "wasdon.field", .name = "set_switchOn" });

fn apply() void {
    const object = target();
    if (isValid(object) != 0) setActive(object, switchOn());
}

export fn _start() void {
    const text = "Hello from Wasdon";
    log(copyString(text, text.len));
    apply();
}

export fn _interact() void {
    setOwner(localPlayer(), gameObject());
    if (isOwner(gameObject()) != 0) {
        setSwitch(@intFromBool(switchOn() == 0));
        apply();
        requestSerialization(behaviour());
    }
}

export fn _onDeserialization() void {
    apply();
}

export fn _onPlayerJoined() void {
    const player = joinedPlayer();
    if (isValid(player) != 0) log(displayName(player));
}
