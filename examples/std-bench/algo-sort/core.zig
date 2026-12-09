const std = @import("std");
const input = @import("input");

const count = 256;

fn quicksort(values: []u32) void {
    if (values.len < 2) return;
    const last = values.len - 1;
    std.mem.swap(u32, &values[last], &values[last / 2]);
    const pivot = values[last];
    var split: usize = 0;
    for (0..last) |i| {
        if (values[i] >= pivot) continue;
        std.mem.swap(u32, &values[i], &values[split]);
        split += 1;
    }
    std.mem.swap(u32, &values[last], &values[split]);
    quicksort(values[0..split]);
    quicksort(values[split + 1 ..]);
}

fn sift(values: []u32, start: usize) void {
    var root = start;
    while (root * 2 + 1 < values.len) {
        var child = root * 2 + 1;
        if (child + 1 < values.len and values[child + 1] > values[child]) child += 1;
        if (values[root] >= values[child]) break;
        std.mem.swap(u32, &values[root], &values[child]);
        root = child;
    }
}

fn heapsort(values: []u32) void {
    var i = values.len / 2;
    while (i != 0) {
        i -= 1;
        sift(values, i);
    }
    i = values.len - 1;
    while (i != 0) : (i -= 1) {
        std.mem.swap(u32, &values[0], &values[i]);
        sift(values[0..i], 0);
    }
}

pub const State = struct {
    values: [count]u32,
    output: [2 * count]u32,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.values) |*value| value.* = input.next(&rng);
    }

    pub fn run(self: *State) void {
        @memcpy(self.output[0..count], &self.values);
        @memcpy(self.output[count..], &self.values);
        quicksort(self.output[0..count]);
        heapsort(self.output[count..]);
    }
};
