const Body = struct { x: f64, y: f64, z: f64, vx: f64, vy: f64, vz: f64, mass: f64 };

pub const State = struct {
    bodies: [5]Body,
    output: [5 * 6]u64,

    pub fn init(self: *State, seed: u32) void {
        const perturb = @as(f64, @floatFromInt(seed & 255)) * 0.000001;
        // Sun and four giant planets, in scaled orbital units.
        self.bodies = .{
            .{ .x = 0, .y = 0, .z = 0, .vx = 0, .vy = 0, .vz = 0, .mass = 39.47841760435743 },
            .{ .x = 4.84 + perturb, .y = -1.16, .z = -0.104, .vx = 0.606, .vy = 2.811, .vz = -0.025, .mass = 0.03769 },
            .{ .x = 8.34, .y = 4.12, .z = -0.403, .vx = -1.010, .vy = 1.825, .vz = 0.008, .mass = 0.01129 },
            .{ .x = 12.89, .y = -15.11, .z = -0.223, .vx = 1.082, .vy = 0.869, .vz = -0.011, .mass = 0.00172 },
            .{ .x = 15.38, .y = -25.92, .z = 0.179, .vx = 0.979, .vy = 0.595, .vz = -0.034, .mass = 0.00203 },
        };
        const sun = &self.bodies[0];
        for (self.bodies[1..]) |body| {
            sun.vx -= body.vx * body.mass / sun.mass;
            sun.vy -= body.vy * body.mass / sun.mass;
            sun.vz -= body.vz * body.mass / sun.mass;
        }
    }

    pub fn run(self: *State) void {
        const dt = 0.01;
        for (0..200) |_| {
            for (&self.bodies, 0..) |*a, i| {
                for (self.bodies[i + 1 ..]) |*b| {
                    const dx = a.x - b.x;
                    const dy = a.y - b.y;
                    const dz = a.z - b.z;
                    const distance2 = dx * dx + dy * dy + dz * dz;
                    const mag = dt / (distance2 * @sqrt(distance2));
                    const ma = a.mass * mag;
                    const mb = b.mass * mag;
                    a.vx -= dx * mb;
                    a.vy -= dy * mb;
                    a.vz -= dz * mb;
                    b.vx += dx * ma;
                    b.vy += dy * ma;
                    b.vz += dz * ma;
                }
            }
            for (&self.bodies) |*body| {
                body.x += dt * body.vx;
                body.y += dt * body.vy;
                body.z += dt * body.vz;
            }
        }
        for (self.bodies, 0..) |body, i| {
            self.output[i * 6 ..][0..6].* = .{
                @bitCast(body.x),  @bitCast(body.y),  @bitCast(body.z),
                @bitCast(body.vx), @bitCast(body.vy), @bitCast(body.vz),
            };
        }
    }
};
