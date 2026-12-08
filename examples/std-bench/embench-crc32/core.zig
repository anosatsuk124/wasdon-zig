const input = @import("input");

fn advance(crc: u32) u32 {
    const polynomial = 0xedb88320;
    return (crc >> 1) ^ ((0 -% (crc & 1)) & polynomial);
}

const table = blk: {
    @setEvalBranchQuota(5000);
    var result: [256]u32 = undefined;
    for (&result, 0..) |*entry, i| {
        var crc: u32 = @intCast(i);
        for (0..8) |_| crc = advance(crc);
        entry.* = crc;
    }
    break :blk result;
};

pub const State = struct {
    bytes: [2048]u8,
    output: [2]u32,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.bytes) |*byte| byte.* = @truncate(input.next(&rng) >> 24);
    }

    pub fn valid(self: *const State) bool {
        return self.output[0] == self.output[1];
    }

    pub fn run(self: *State) void {
        var lookup: u32 = 0xffffffff;
        var bitwise = lookup;
        for (&self.bytes) |byte| {
            lookup = table[(lookup ^ byte) & 255] ^ (lookup >> 8);
            bitwise ^= byte;
            for (0..8) |_| bitwise = advance(bitwise);
        }
        self.output = .{ ~lookup, ~bitwise };
    }
};
