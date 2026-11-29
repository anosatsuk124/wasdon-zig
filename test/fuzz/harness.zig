//! What every fuzz target shares: running a target over its seed corpus and
//! a fixed number of deterministic inputs (`zig build test`) or under the
//! fuzzer (`zig build fuzz --fuzz`), a source of choices for the
//! structure-aware generators, and an allocator that bounds what one input
//! may allocate.
//!
//! See `docs/fuzzing.md`.

const std = @import("std");
const builtin = @import("builtin");

pub const Smith = std.testing.Smith;

/// Fewer deterministic iterations in unoptimized builds, where everything
/// runs an order of magnitude slower.
pub fn iterations(comptime release: u32) u32 {
    return if (builtin.mode == .Debug) @max(1, release / 8) else release;
}

/// A seed in the form `Smith` reads: the target's first value is a byte
/// slice, a little-endian `u32` length followed by the bytes. Seeds are
/// checked in as plain files; this frames them.
pub inline fn framed(comptime raw: []const u8) []const u8 {
    comptime {
        const n: u32 = raw.len;
        const len = [4]u8{ @truncate(n), @truncate(n >> 8), @truncate(n >> 16), @truncate(n >> 24) };
        const out = len ++ raw[0..raw.len].*;
        return &out;
    }
}

/// Run `testOne` the way `zig build test` and `zig build fuzz` expect.
///
/// Under `--fuzz`, the fuzzer takes over, starting from `corpus`.
/// Otherwise the corpus is replayed, then `n` inputs drawn from a PRNG with
/// fixed seeds: the same inputs on every run, so a failure reproduces.
/// `testOne` receives a `Src` either way; the structure-aware generators
/// read their choices from it, the byte-oriented targets one slice.
pub fn run(
    comptime testOne: fn (*Src) anyerror!void,
    corpus: []const []const u8,
    n: u32,
) !void {
    const Wrap = struct {
        fn one(_: void, smith: *Smith) anyerror!void {
            var src: Src = .{ .backend = .{ .smith = smith } };
            return testOne(&src);
        }
    };
    try std.testing.fuzz({}, Wrap.one, .{ .corpus = corpus });
    if (builtin.fuzz) return;
    for (0..n) |i| {
        var src: Src = .initSeed(i);
        testOne(&src) catch |e| {
            std.debug.print("fuzz: deterministic input {d} (Src.initSeed({d})) failed\n", .{ i, i });
            return e;
        };
    }
}

/// Where a generator's choices come from: the fuzzer (`Smith`, which also
/// replays saved inputs) or a seeded PRNG.
pub const Src = struct {
    backend: union(enum) {
        smith: *Smith,
        prng: std.Random.DefaultPrng,
    },

    pub fn initSeed(seed: u64) Src {
        return .{ .backend = .{ .prng = .init(0x5EED_0000 +% seed *% 0x9E3779B97F4A7C15) } };
    }

    /// Each call site gets its own identity in the fuzzer's model.
    inline fn site(ret: usize) u32 {
        return @truncate(std.hash.int(@as(u64, ret)));
    }

    /// A value in `[0, n)`; `n` must be nonzero.
    pub noinline fn below(s: *Src, n: u64) u64 {
        std.debug.assert(n != 0);
        return switch (s.backend) {
            .smith => |sm| sm.valueRangeLessThanWithHash(u64, 0, n, site(@returnAddress())),
            .prng => |*p| p.random().uintLessThan(u64, n),
        };
    }

    /// True with probability `num / den`.
    pub noinline fn chance(s: *Src, num: u64, den: u64) bool {
        std.debug.assert(num <= den and den != 0);
        if (num == 0) return false;
        if (num == den) return true;
        return switch (s.backend) {
            .smith => |sm| sm.boolWeightedWithHash(den - num, num, site(@returnAddress())),
            .prng => |*p| p.random().uintLessThan(u64, den) < num,
        };
    }

    /// Any value of the integer type `T`.
    pub noinline fn int(s: *Src, comptime T: type) T {
        return switch (s.backend) {
            .smith => |sm| sm.valueWithHash(T, site(@returnAddress())),
            .prng => |*p| p.random().int(T),
        };
    }

    /// Fill `buf` with a prefix of up to `buf.len` bytes and return it.
    pub noinline fn bytes(s: *Src, buf: []u8) []u8 {
        switch (s.backend) {
            .smith => |sm| {
                const n = sm.sliceWithHash(buf, site(@returnAddress()));
                return buf[0..n];
            },
            .prng => |*p| {
                const r = p.random();
                // Mostly short inputs, sometimes long ones.
                const cap: u64 = if (r.uintLessThan(u8, 8) == 0) buf.len else @min(buf.len, 64);
                const n: usize = @intCast(r.uintAtMost(u64, cap));
                r.bytes(buf[0..n]);
                return buf[0..n];
            },
        }
    }

    pub fn pick(s: *Src, comptime T: type, items: []const T) T {
        return items[@intCast(s.below(items.len))];
    }

    pub fn range(s: *Src, comptime T: type, lo: T, hi: T) T {
        const span: u64 = @intCast(@as(i128, hi) - @as(i128, lo) + 1);
        return @intCast(@as(i128, lo) + s.below(span));
    }
};

/// An allocator that fails once more than `limit` bytes are live, and
/// remembers that it did. Inputs of a few kilobytes that make a parser
/// reserve gigabytes are bugs; this makes them findable.
pub const Budget = struct {
    child: std.mem.Allocator,
    limit: usize,
    live: usize = 0,
    exceeded: bool = false,

    pub fn init(child: std.mem.Allocator, limit: usize) Budget {
        return .{ .child = child, .limit = limit };
    }

    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn admit(self: *Budget, extra: usize) bool {
        if (extra > self.limit - self.live) {
            self.exceeded = true;
            return false;
        }
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (!self.admit(len)) return null;
        const p = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.live += len;
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.admit(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret)) return false;
        self.live = self.live - memory.len + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.admit(new_len - memory.len)) return null;
        const p = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        self.live = self.live - memory.len + new_len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
        self.live -= memory.len;
    }
};

/// Print `bytes` as hex, 32 per line, for reproducers.
pub fn dumpHex(bytes: []const u8) void {
    var i: usize = 0;
    while (i < bytes.len) : (i += 32) {
        const end = @min(bytes.len, i + 32);
        std.debug.print("  {x}\n", .{bytes[i..end]});
    }
}

test "Src draws in range from both backends" {
    var p: Src = .initSeed(1);
    for (0..1000) |_| try std.testing.expect(p.below(7) < 7);
    const raw = [_]u8{ 5, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 9, 0, 0, 0, 0, 0, 0, 0 };
    var sm: Smith = .{ .in = &raw };
    var s: Src = .{ .backend = .{ .smith = &sm } };
    try std.testing.expectEqual(@as(u64, 5), s.below(7));
    // Out of range: the fuzzer's encoding falls back to the minimum.
    try std.testing.expectEqual(@as(u64, 0), s.below(7));
    // Exhausted.
    try std.testing.expectEqual(@as(u64, 0), s.below(7));
}

test "Budget fails past its limit and says so" {
    var b: Budget = .init(std.testing.allocator, 100);
    const a = b.allocator();
    const x = try a.alloc(u8, 60);
    defer a.free(x);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 60));
    try std.testing.expect(b.exceeded);
}
