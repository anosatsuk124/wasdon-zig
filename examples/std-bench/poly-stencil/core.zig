const input = @import("input");

const side = 24;
const cells = side * side;

pub const State = struct {
    front: [cells]u64,
    back: [cells]u64,
    output: [cells]u64,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (0..cells) |i| {
            const value = @as(f64, @floatFromInt(input.next(&rng) >> 16)) / 65535.0;
            self.front[i] = @bitCast(value);
            self.back[i] = self.front[i];
        }
    }

    pub fn run(self: *State) void {
        var src = &self.front;
        var dst = &self.back;
        for (0..8) |_| {
            for (1..side - 1) |row| {
                for (1..side - 1) |col| {
                    const i = row * side + col;
                    const center: f64 = @bitCast(src[i]);
                    const north: f64 = @bitCast(src[i - side]);
                    const south: f64 = @bitCast(src[i + side]);
                    const west: f64 = @bitCast(src[i - 1]);
                    const east: f64 = @bitCast(src[i + 1]);
                    dst[i] = @bitCast((center + north + south + west + east) * 0.2);
                }
            }
            const old = src;
            src = dst;
            dst = old;
        }
        @memcpy(&self.output, src);
    }
};
