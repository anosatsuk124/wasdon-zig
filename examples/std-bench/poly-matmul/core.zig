const input = @import("input");

const side = 16;

pub const State = struct {
    a: [side][side]i32,
    b: [side][side]i32,
    x: [side][side]f32,
    y: [side][side]f32,
    output: [2 * side * side]u32,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (0..side) |i| {
            for (0..side) |j| {
                self.a[i][j] = @as(i32, @intCast(input.next(&rng) >> 24)) - 128;
                self.b[i][j] = @as(i32, @intCast(input.next(&rng) >> 24)) - 128;
                self.x[i][j] = @as(f32, @floatFromInt(self.a[i][j])) / 127.0;
                self.y[i][j] = @as(f32, @floatFromInt(self.b[i][j])) / 127.0;
            }
        }
    }

    pub fn run(self: *State) void {
        for (0..side) |i| {
            for (0..side) |j| {
                var integer: i32 = 0;
                var real: f32 = 0;
                for (0..side) |k| {
                    integer += self.a[i][k] * self.b[k][j];
                    real += self.x[i][k] * self.y[k][j];
                }
                self.output[i * side + j] = @bitCast(integer);
                self.output[side * side + i * side + j] = @bitCast(real);
            }
        }
    }
};
