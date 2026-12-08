const input = @import("input");

const patterns = [_][]const u8{ "ababaca", "abacab", "aaaaab", "cababaaba" };

fn prefix(pattern: []const u8, table: []usize) void {
    var matched: usize = 0;
    table[0] = 0;
    for (1..pattern.len) |i| {
        while (matched != 0 and pattern[i] != pattern[matched]) matched = table[matched - 1];
        if (pattern[i] == pattern[matched]) matched += 1;
        table[i] = matched;
    }
}

pub const State = struct {
    text: [2048]u8,
    // Number of matches and ordered digest of match offsets, per pattern.
    output: [2 * patterns.len]u32,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.text) |*byte| byte.* = "aaaaabbbbbc"[(input.next(&rng) >> 24) % 11];
        for (0..16) |i| {
            const pattern = patterns[i % patterns.len];
            @memcpy(self.text[i * 97 ..][0..pattern.len], pattern);
        }
    }

    pub fn run(self: *State) void {
        for (&patterns, 0..) |pattern, p| {
            var table: [16]usize = undefined;
            prefix(pattern, &table);
            var count: u32 = 0;
            var digest: u32 = 2166136261;
            var matched: usize = 0;
            for (&self.text, 0..) |byte, i| {
                while (matched != 0 and byte != pattern[matched]) matched = table[matched - 1];
                if (byte == pattern[matched]) matched += 1;
                if (matched == pattern.len) {
                    count += 1;
                    digest = (digest ^ @as(u32, @intCast(i + 1 - matched))) *% 16777619;
                    matched = table[matched - 1];
                }
            }
            self.output[p * 2 ..][0..2].* = .{ count, digest };
        }
    }
};
