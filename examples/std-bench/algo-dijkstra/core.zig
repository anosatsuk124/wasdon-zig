const std = @import("std");
const input = @import("input");

const vertices = 64;
const degree = 6;
const searches = 4;
const Edge = struct { target: u32, weight: u32 };
const Entry = struct { node: u32, distance: u32 };

const Heap = struct {
    data: [vertices * degree + 1]Entry = undefined,
    len: usize = 0,

    fn push(self: *Heap, entry: Entry) void {
        var i = self.len;
        self.len += 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (self.data[parent].distance <= entry.distance) break;
            self.data[i] = self.data[parent];
            i = parent;
        }
        self.data[i] = entry;
    }

    fn pop(self: *Heap) Entry {
        const first = self.data[0];
        self.len -= 1;
        const last = self.data[self.len];
        var i: usize = 0;
        while (i * 2 + 1 < self.len) {
            var child = i * 2 + 1;
            if (child + 1 < self.len and self.data[child + 1].distance < self.data[child].distance) child += 1;
            if (last.distance <= self.data[child].distance) break;
            self.data[i] = self.data[child];
            i = child;
        }
        self.data[i] = last;
        return first;
    }
};

pub const State = struct {
    graph: [vertices][degree]Edge,
    output: [searches * vertices]u32,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.graph, 0..) |*edges, i| {
            for (edges, 0..) |*edge, j| {
                // A directed ring makes every node reachable from every source.
                edge.* = .{
                    .target = if (j == 0) @intCast((i + 1) % vertices) else (input.next(&rng) >> 16) % vertices,
                    .weight = 1 + (input.next(&rng) >> 24) % 63,
                };
            }
        }
    }

    pub fn run(self: *State) void {
        for (0..searches) |search| {
            const distance = self.output[search * vertices ..][0..vertices];
            @memset(distance, std.math.maxInt(u32));
            const source: u32 = @intCast(search * 13);
            distance[source] = 0;
            var heap: Heap = .{};
            heap.push(.{ .node = source, .distance = 0 });
            while (heap.len != 0) {
                const current = heap.pop();
                if (current.distance != distance[current.node]) continue;
                for (&self.graph[current.node]) |edge| {
                    const candidate = current.distance + edge.weight;
                    if (candidate >= distance[edge.target]) continue;
                    distance[edge.target] = candidate;
                    heap.push(.{ .node = edge.target, .distance = candidate });
                }
            }
        }
    }
};
