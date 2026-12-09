const std = @import("std");
const input = @import("input");

pub const State = struct {
    message: [511]u8,
    output: [32]u8,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.message) |*byte| byte.* = @truncate(input.next(&rng) >> 24);
    }

    pub fn run(self: *State) void {
        std.crypto.hash.sha2.Sha256.hash(&self.message, &self.output, .{});
    }
};
