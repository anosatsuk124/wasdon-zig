const std = @import("std");
const log = @extern(*const fn ([*]const u8, usize) callconv(.c) void, .{
    .library_name = "udon.static",
    .name = "UnityEngineDebug.__Log__SystemString__SystemVoid",
});
const message = std.mem.trim(u8, @embedFile("message.txt"), " \t\r\n");
comptime {
    @setEvalBranchQuota(1000 + 32 * message.len);
    if (!std.unicode.utf8ValidateSlice(message)) @compileError("message.txt must contain UTF-8 text");
}
export fn _start() void {
    log(message.ptr, message.len);
}
