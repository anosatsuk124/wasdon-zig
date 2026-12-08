const std = @import("std");
const input = @import("input");

const length = 1536;
const window = 32;
const max_match = 24;
// Tag 0 + length + literal bytes, or tag 1 + length + backward distance.
// Distance 1 encodes a repeated byte.
const literal_max = 24;
const capacity = 3 * length;

fn encode(source: []const u8, dest: []u8) usize {
    var start: usize = 0;
    var pos: usize = 0;
    var written: usize = 0;
    while (pos < source.len) {
        const limit = @min(max_match, source.len - pos);
        var best_length: usize = 0;
        var best_distance: usize = 0;
        for (1..@min(pos, window) + 1) |distance| {
            var len: usize = 0;
            while (len < limit and source[pos + len] == source[pos + len - distance]) : (len += 1) {}
            if (len > best_length) {
                best_length = len;
                best_distance = distance;
                if (len == limit) break;
            }
        }
        if (best_length >= 3 or pos + 1 - start == literal_max or pos + 1 == source.len) {
            const end = if (best_length >= 3) pos else pos + 1;
            if (start < end) {
                const len = end - start;
                dest[written] = 0;
                dest[written + 1] = @intCast(len);
                @memcpy(dest[written + 2 ..][0..len], source[start..end]);
                written += 2 + len;
            }
            if (best_length >= 3) {
                dest[written] = 1;
                dest[written + 1] = @intCast(best_length);
                dest[written + 2] = @intCast(best_distance);
                written += 3;
                pos += best_length;
            } else pos = end;
            start = pos;
        } else pos += 1;
    }
    return written;
}

fn decode(source: []const u8, dest: []u8) usize {
    var read: usize = 0;
    var written: usize = 0;
    while (read < source.len) {
        const tag = source[read];
        const len: usize = source[read + 1];
        read += 2;
        if (tag == 0) {
            @memcpy(dest[written..][0..len], source[read..][0..len]);
            read += len;
        } else {
            const distance: usize = source[read];
            read += 1;
            // Overlapping matches may refer to bytes just produced.
            for (written..written + len) |i| dest[i] = dest[i - distance];
        }
        written += len;
    }
    return written;
}

pub const State = struct {
    source: [length]u8,
    output: [length + capacity + 3]u8,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.source, 0..) |*byte, i| {
            byte.* = switch (i % 48) {
                0...7 => @truncate(input.next(&rng) >> 24),
                8...19 => "wasm"[i % 4],
                20...31 => '!',
                else => self.source[i - 24],
            };
        }
    }

    pub fn valid(self: *const State) bool {
        return self.output[length + capacity] == 1;
    }

    pub fn run(self: *State) void {
        const encoded = self.output[length..][0..capacity];
        @memset(encoded, 0);
        const size = encode(&self.source, encoded);
        const decoded = self.output[0..length];
        const recovered = decode(encoded[0..size], decoded);
        self.output[length + capacity] = @intFromBool(recovered == length and std.mem.eql(u8, &self.source, decoded));
        self.output[length + capacity + 1] = @truncate(size);
        self.output[length + capacity + 2] = @truncate(size >> 8);
    }
};
