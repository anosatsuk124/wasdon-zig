const stretch_depth = 8;
const nil = 0;
const Node = struct { value: u32, left: u32, right: u32 };

pub const State = struct {
    arena: [1 << (stretch_depth + 1)]Node,
    used: u32,
    seed: u32,
    output: [5]u32,

    pub fn init(self: *State, seed: u32) void {
        self.seed = seed;
    }

    fn build(self: *State, depth: u32, value: u32) u32 {
        const root = self.used;
        self.used += 1;
        const left = if (depth == 0) nil else self.build(depth - 1, value *% 2);
        const right = if (depth == 0) nil else self.build(depth - 1, value *% 2 +% 1);
        self.arena[root] = .{ .value = value, .left = left, .right = right };
        return root;
    }

    fn check(self: *const State, root: u32) u32 {
        const node = self.arena[root];
        if (node.left == nil) return node.value;
        return node.value +% 3 *% self.check(node.left) +% self.check(node.right);
    }

    pub fn run(self: *State) void {
        self.used = 1;
        self.output[0] = self.check(self.build(stretch_depth, self.seed));
        for (0..self.output.len - 1) |i| {
            const depth: u5 = @intCast(4 + i);
            const repeats = @as(u32, 1) << (stretch_depth - depth);
            var checksum: u32 = 0;
            for (0..repeats) |j| {
                self.used = 1;
                checksum +%= self.check(self.build(depth, self.seed +% @as(u32, @intCast(j))));
            }
            self.output[i + 1] = checksum;
        }
    }
};
