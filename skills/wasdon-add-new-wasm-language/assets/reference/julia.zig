//! Reference for the `julia` conformance case and the Unity language
//! gallery. Every pack's `conformance/julia` project implements the same
//! fields, events and integer kernel, so the pixels are identical in every
//! language and the executed instruction counts are comparable.
const ext = struct {
    fn f(comptime T: type, comptime name: []const u8) *const T {
        return @extern(*const T, .{ .library_name = "wasdon.v1", .name = name });
    }
};
const log = ext.f(fn (i32) callconv(.c) void, "UnityEngineDebug.__Log__SystemObject__SystemVoid");
const isValid = ext.f(fn (i32) callconv(.c) i32, "VRCSDKBaseUtilities.__IsValid__SystemObject__SystemBoolean");
const byteLength = ext.f(fn (i32) callconv(.c) i32, "SystemByteArray.__get_Length__SystemInt32");
const blockCopy = ext.f(fn (i32, i32, i32, i32, i32) callconv(.c) void, "SystemBuffer.__BlockCopy__SystemArray_SystemInt32_SystemArray_SystemInt32_SystemInt32__SystemVoid");
const copyString = @extern(*const fn ([*]const u8, usize) callconv(.c) i32, .{ .library_name = "udon.static", .name = "SystemString.__Copy__SystemString__SystemString" });

fn field(comptime T: type, comptime name: []const u8) *const fn () callconv(.c) T {
    return @extern(*const fn () callconv(.c) T, .{ .library_name = "wasdon.field", .name = name });
}
const memory = field(i32, "memory");
const data = field(i32, "data");
const sideField = field(i32, "side");
const creField = field(i32, "cre");
const cimField = field(i32, "cim");
const maxIterField = field(i32, "maxIter");
const rowsField = field(i32, "rowsPerStep");
const setFinished = @extern(*const fn (i32) callconv(.c) void, .{ .library_name = "wasdon.field", .name = "set_finished" });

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
    const end = @min(row + count, side);
    while (row < end) : (row += 1) {
        var x: i32 = 0;
        while (x < side) : (x += 1) pixels[@intCast(row * side + x)] = escape(x, row);
    }
    setFinished(@intFromBool(row >= side));
}

export fn Load() void {
    side = @max(1, @min(sideField(), max_side));
    cre = creField();
    cim = cimField();
    max_iter = @max(1, @min(maxIterField(), 255));
    row = 0;
    setFinished(0);
}

export fn Step() void {
    rows(@max(1, rowsField()));
}

export fn Run() void {
    rows(side);
}

export fn Read() void {
    const target = data();
    const n = side * side;
    if (isValid(target) != 0 and byteLength(target) >= n)
        blockCopy(memory(), @intCast(@intFromPtr(&pixels)), target, 0, n);
}

export fn SelfTest() void {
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
    log(copyString(&text, text.len));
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
