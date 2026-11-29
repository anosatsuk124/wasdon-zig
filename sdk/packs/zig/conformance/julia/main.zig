const w = @import("wasdon");
const B = w.Behaviour(.none, .{
    .memory = w.memoryField,
    .data = w.Field{ .T = w.ByteArray, .public = true },
    .side = w.Field{ .T = i32, .public = true, .initial = .{ .integer = 64 } },
    .cre = w.Field{ .T = i32, .public = true, .initial = .{ .integer = -3277 } },
    .cim = w.Field{ .T = i32, .public = true, .initial = .{ .integer = 639 } },
    .maxIter = w.Field{ .T = i32, .public = true, .initial = .{ .integer = 32 } },
    .rowsPerStep = w.Field{ .T = i32, .public = true, .initial = .{ .integer = 8 } },
    .finished = w.Field{ .T = i32, .public = true, .writable = true },
}, .{ .Load = Load, .Step = Step, .Run = Run, .Read = Read, .SelfTest = SelfTest });
comptime {
    B.install();
}

const max_side = 256;
var pixels: [max_side * max_side]u8 = undefined;
var side: i32 = 0;
var cre: i32 = 0;
var cim: i32 = 0;
var max_iter: i32 = 0;
var row: i32 = 0;

/// Iterations before |z| exceeds 2, in Q12 fixed point (4096 = 1.0).
fn escape(x: i32, y: i32) u8 {
    var zr = @divTrunc((2 * x + 1 - side) * 6144, side);
    var zi = @divTrunc((2 * y + 1 - side) * 6144, side);
    var n: i32 = 0;
    while (n < max_iter) : (n += 1) {
        const zr2 = (zr * zr) >> 12;
        const zi2 = (zi * zi) >> 12;
        if (zr2 + zi2 > 16384) break;
        zi = ((zr * zi) >> 11) + cim;
        zr = zr2 - zi2 + cre;
    }
    return @intCast(n);
}

fn rows(count: i32) void {
    const end = row + @min(count, side - row);
    while (row < end) : (row += 1) {
        var x: i32 = 0;
        while (x < side) : (x += 1) pixels[@intCast(row * side + x)] = escape(x, row);
    }
    B.field("finished").set(@intFromBool(row >= side));
}

fn Load() callconv(.c) void {
    side = @max(1, @min(B.field("side").get(), max_side));
    cre = B.field("cre").get();
    cim = B.field("cim").get();
    max_iter = @max(1, @min(B.field("maxIter").get(), 255));
    row = 0;
    B.field("finished").set(0);
}

fn Step() callconv(.c) void {
    rows(@max(1, B.field("rowsPerStep").get()));
}

fn Run() callconv(.c) void {
    rows(side);
}

fn Read() callconv(.c) void {
    const target = B.field("data").get();
    const n = side * side;
    if (target.isValid() and target.get_Length() >= n)
        w.copyToArray(B, pixels[0..@intCast(n)], target, 0);
}

fn SelfTest() callconv(.c) void {
    Load();
    Run();
    var hash: u32 = 0x811C9DC5;
    for (pixels[0..@intCast(side * side)]) |p| hash = (hash ^ p) *% 16777619;
    var text = "julia 000x000 iter=000 fnv=0x00000000".*;
    decimal(text[6..9], @intCast(side));
    decimal(text[10..13], @intCast(side));
    decimal(text[19..22], @intCast(max_iter));
    const hex = "0123456789abcdef";
    for (0..8) |i| text[29 + i] = hex[(hash >> @intCast(28 - 4 * i)) & 15];
    w.log(&text);
}

fn decimal(out: []u8, value: u32) void {
    var v = value;
    var i = out.len;
    while (i > 0) {
        i -= 1;
        out[i] = @intCast('0' + v % 10);
        v /= 10;
    }
}
