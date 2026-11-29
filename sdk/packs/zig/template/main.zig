const w = @import("wasdon");

const B = w.Behaviour(.manual, .{
    .gameObject = w.Field{ .T = w.GameObject, .initial = .this },
    .behaviour = w.Field{ .T = w.Self, .initial = .this },
    .target = w.Field{ .T = w.GameObject, .public = true },
    .switchOn = w.Field{ .T = bool, .public = true, .writable = true, .sync = .none },
    .onPlayerJoinedPlayer = w.Field{ .T = w.types.VRCSDKBaseVRCPlayerApi },
}, .{ ._start = start, ._interact = interact, ._onDeserialization = deserialize, ._onPlayerJoined = joined });
comptime {
    B.install();
}

fn apply() void {
    const target = B.field("target").get();
    if (target.isValid()) target.setActive(B.field("switchOn").get());
}
fn start() callconv(.c) void {
    w.log("Hello from Wasdon");
    apply();
}
fn interact() callconv(.c) void {
    const go = B.field("gameObject").get();
    w.takeOwnership(go);
    if (w.isOwner(go)) {
        const state = B.field("switchOn");
        state.set(!state.get());
        apply();
        w.requestSerialization(B.field("behaviour").get());
    }
}
fn deserialize() callconv(.c) void {
    apply();
}
fn joined() callconv(.c) void {
    const player = B.field("onPlayerJoinedPlayer").get();
    if (player.isValid()) w.log(player.get_displayName());
}
