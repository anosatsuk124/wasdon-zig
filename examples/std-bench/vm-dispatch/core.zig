const input = @import("input");

const Op = enum(u8) { load, swap, add, xor_, rotate, mul, decrement_jump, store };
const program = [_]Op{ .load, .add, .swap, .xor_, .rotate, .mul, .decrement_jump, .store };

noinline fn interpret(code: []const Op, source: u32) u32 {
    var a: u32 = source;
    var b: u32 = 1;
    var remaining = 12 + (source & 7);
    var pc: usize = 0;
    while (true) {
        const op = code[pc];
        pc += 1;
        switch (op) {
            .load => b = source,
            .swap => {
                const old = a;
                a = b;
                b = old;
            },
            .add => a +%= b,
            .xor_ => a ^= b,
            .rotate => b = (b << 5) | (b >> 27),
            .mul => b *%= 33,
            .decrement_jump => {
                remaining -= 1;
                if (remaining != 0) pc = 1;
            },
            .store => return a ^ b,
        }
    }
}

pub const State = struct {
    code: [program.len]Op,
    source: [48]u32,
    output: [48]u32,

    pub fn init(self: *State, seed: u32) void {
        self.code = program;
        var rng = seed;
        for (&self.source) |*value| value.* = input.next(&rng);
    }

    pub fn run(self: *State) void {
        for (&self.output, &self.source) |*value, source| value.* = interpret(&self.code, source);
    }
};
