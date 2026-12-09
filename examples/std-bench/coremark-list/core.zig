const input = @import("input");

const count = 128;
const nil = count;
const Node = struct { key: u32, next: u32 };

pub const State = struct {
    nodes: [count]Node,
    output: [count + 1]u32,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.nodes) |*node| node.key = input.next(&rng) >> 16;
    }

    pub fn run(self: *State) void {
        var head: u32 = nil;
        for (0..count) |i| {
            self.nodes[i].next = head;
            head = @intCast(i);
        }

        var reversed: u32 = nil;
        var checksum: u32 = 2166136261;
        while (head != nil) {
            const next = self.nodes[head].next;
            checksum = (checksum ^ self.nodes[head].key) *% 16777619;
            self.nodes[head].next = reversed;
            reversed = head;
            head = next;
        }

        var width: u32 = 1;
        head = reversed;
        while (width < count) : (width *= 2) {
            var left = head;
            var tail: u32 = nil;
            while (left != nil) {
                var right = left;
                var left_count: u32 = 0;
                while (left_count < width and right != nil) : (left_count += 1) right = self.nodes[right].next;
                var right_count = width;
                while (left_count != 0 or (right_count != 0 and right != nil)) {
                    const take_left = left_count != 0 and (right_count == 0 or right == nil or self.nodes[left].key <= self.nodes[right].key);
                    const pick = if (take_left) left else right;
                    if (take_left) {
                        left = self.nodes[left].next;
                        left_count -= 1;
                    } else {
                        right = self.nodes[right].next;
                        right_count -= 1;
                    }
                    if (tail == nil) head = pick else self.nodes[tail].next = pick;
                    tail = pick;
                }
                left = right;
            }
            self.nodes[tail].next = nil;
        }

        self.output[0] = checksum;
        for (self.output[1..]) |*value| {
            value.* = self.nodes[head].key;
            head = self.nodes[head].next;
        }
    }
};
