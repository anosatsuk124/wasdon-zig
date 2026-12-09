const input = @import("input");

const modulus: u64 = (1 << 61) - 1;
const nprime: u64 = blk: {
    var inverse: u64 = 1;
    for (0..6) |_| inverse *%= 2 -% modulus *% inverse;
    break :blk 0 -% inverse;
};

/// Upper word of a 64 × 64 product, using 32-bit limbs.
fn highProduct(a: u64, b: u64) u64 {
    const a_lo: u64 = @as(u32, @truncate(a));
    const b_lo: u64 = @as(u32, @truncate(b));
    const a_hi = a >> 32;
    const b_hi = b >> 32;
    const mid = a_hi * b_lo + ((a_lo * b_lo) >> 32);
    const cross = a_lo * b_hi + @as(u32, @truncate(mid));
    return a_hi * b_hi + (mid >> 32) + (cross >> 32);
}

// Return a*b/R mod modulus for R=2^64. Both inputs are below modulus.
fn multiply(a: u64, b: u64) u64 {
    const low = a *% b;
    const correction = low *% nprime;
    const carry: u64 = @intFromBool(low != 0);
    const reduced = highProduct(a, b) + highProduct(correction, modulus) + carry;
    return if (reduced >= modulus) reduced - modulus else reduced;
}

pub const State = struct {
    factors: [512]u64,
    output: [4]u64,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        for (&self.factors) |*factor| {
            const high: u64 = input.next(&rng) >> 4;
            factor.* = (high << 32) | input.next(&rng);
        }
    }

    pub fn run(self: *State) void {
        const fnv_prime = 1099511628211;
        var hash: u64 = 14695981039346656037;
        var product: u64 = 1;
        var squared: u64 = 1;
        var low_words: u32 = 0;
        for (&self.factors) |factor| {
            product = multiply(product, factor);
            squared = multiply(product, product);
            var word = product ^ ((squared << 13) | (squared >> 51));
            for (0..8) |_| {
                hash = (hash ^ @as(u8, @truncate(word))) *% fnv_prime;
                word >>= 8;
            }
            low_words +%= @truncate(hash);
        }
        self.output = .{ product, squared, hash, low_words };
    }
};
