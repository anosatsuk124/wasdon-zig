//! The example programs as test fixtures: their WASM binaries (built by
//! `build.zig` and imported by name), the event scenario each is exercised
//! with, and what running it must produce.
//!
//! Shared by the integration tests (`examples_test.zig`) and the statistics
//! tool (`stats.zig`), so the numbers that are tracked are measured on
//! exactly the runs that are verified.

const std = @import("std");
const wasdon = @import("wasdon_zig");
const build_options = @import("build_options");

const udon = wasdon.udon;
const Vm = udon.vm.Vm;
const Value = udon.vm.Value;

pub const Category = enum { dense_numeric, bit_manipulation, control_flow, data_structures, bytes };

pub const Example = struct {
    name: []const u8,
    /// Standard benchmark category, or null for the Unity and host examples.
    category: ?Category = null,
    /// The module to translate; empty when `uasm` is given.
    wasm: []const u8 = "",
    /// `__udon_meta` JSON kept beside the module instead of in it.
    meta: ?[]const u8 = null,
    /// Udon Assembly from another compiler, run as it is. It is not held
    /// to the checker's rules for translator output (UdonSharp, for one,
    /// keeps return addresses on the VM stack across jumps).
    uasm: ?[]const u8 = null,
    /// Events to deliver, in `wasdon-zig run --events` syntax.
    scenario: []const u8,
    /// Expected `Debug.Log` output, one message per line.
    expected_log: ?[]const u8 = null,
    /// Prepare the emulated scene before the first event.
    setup: ?*const fn (*Vm) anyerror!void = null,
    /// Inspect the emulated scene after the last event.
    verify: ?*const fn (*Vm) anyerror!void = null,
    /// Built only on request (`-Drust`, `-Drhai`, `-Dmruby`): it needs a
    /// toolchain or input file not every build has.
    optional: bool = false,
};

const bench_scenario = "_start,_interact*16,_update*10";
const orbit_scenario = "_start,_update*100,_interact*2";

const zig_examples = [_]Example{
    .{
        .name = "wasm-bench",
        .wasm = @embedFile("wasm-bench.wasm"),
        .scenario = bench_scenario,
        .expected_log = @embedFile("expected/wasm-bench.log"),
    },
    .{
        .name = "udon-orbit",
        .wasm = @embedFile("udon-orbit.wasm"),
        .scenario = orbit_scenario,
        .expected_log = "udon-orbit: _start\nudon-orbit: cloned\nudon-orbit: cloned\n",
        .setup = orbitSetup,
        .verify = orbitVerify,
    },
    .{
        .name = "pi",
        .wasm = @embedFile("pi.wasm"),
        // 100 digits take 25 steps; the extra frames are idle.
        .scenario = "_start,_update*30",
        .expected_log = "pi: started\n" ++ @import("pi-core").reference_100 ++ "\n",
        .setup = piSetup,
        .verify = piVerify,
    },
    .{
        .name = "mandelbrot",
        .wasm = @embedFile("mandelbrot.wasm"),
        // 64 rows at 2 per frame: 32 frames per view.
        .scenario = "_start,_update*33,_interact,_update*33",
        .expected_log = "mandelbrot: started\nmandelbrot: view 0 done\nmandelbrot: view 1 done\n",
        .setup = rendererSetup,
        .verify = mandelbrotVerify,
    },
    .{
        .name = "image-codec",
        .wasm = @embedFile("image-codec.wasm"),
        // 2304 pixels at 96 per frame: 24 frames to decode, 24 to encode.
        .scenario = "_start,_update*50,_interact,_update*50",
        .expected_log = codecLog(),
        .setup = rendererSetup,
        .verify = codecVerify,
    },
    .{
        .name = "ragdoll",
        .wasm = @embedFile("ragdoll.wasm"),
        .scenario = std.fmt.comptimePrint("_start,_update*{d},_interact,_update*{d}", .{ ragdoll_frames[0], ragdoll_frames[1] }),
        .setup = ragdollSetup,
        .verify = ragdollVerify,
    },
    .{
        .name = "blockfall",
        .wasm = @embedFile("blockfall.wasm"),
        .scenario = blockfallScenario(),
        .setup = blockfallSetup,
        .verify = blockfallVerify,
    },
    .{ .name = "sort-bench-zig", .wasm = @embedFile("sort-bench-zig.wasm"), .scenario = "Load,Step,Read,Sort,Read", .setup = sortSetup, .verify = sortVerify },
    .{ .name = "grid-bench", .wasm = @embedFile("grid-bench.wasm"), .scenario = "Load,Step,Read,Run,Read", .setup = gridSetup, .verify = gridVerify },
    .{
        .name = "julia-reference",
        .wasm = @embedFile("julia-reference.wasm"),
        .meta = @embedFile("julia-reference.meta.json"),
        .scenario = "SelfTest",
        .expected_log = julia_self_test,
        .verify = juliaVerify,
    },
};

// ---------------------------------------------------------------------
//  Julia gallery lanes
// ---------------------------------------------------------------------

/// What every language pack's `conformance/julia` logs for `SelfTest`
/// (`sdk/conformance/expected.json`).
pub const julia_self_test = "julia 064x064 iter=032 fnv=0xb24c8a2f\n";

/// The kernel of `sdk/conformance/reference/julia.zig`: escape iterations
/// of pixel (x, y), with c in Q12 fixed point.
pub fn juliaPixel(side: i32, cre: i32, cim: i32, max_iter: i32, x: i32, y: i32) u8 {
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

const JuliaCase = struct { side: i32, cre: i32, cim: i32, max_iter: i32, rows: i32 = 8 };

/// Sizes, constants and clamps the gallery's controls produce.
const julia_cases = [_]JuliaCase{
    .{ .side = 31, .cre = -3277, .cim = 639, .max_iter = 64, .rows = 4 },
    .{ .side = 24, .cre = -3200, .cim = 640, .max_iter = 255 },
    .{ .side = 17, .cre = 1167, .cim = 2273, .max_iter = 0 }, // clamps to 1
    .{ .side = 20, .cre = 1167, .cim = 2273, .max_iter = 999 }, // clamps to 255
    .{ .side = 9, .cre = -3337, .cim = 0, .max_iter = 48, .rows = 0 }, // one row per Step
    .{ .side = 1, .cre = 0, .cim = 0, .max_iter = 16 },
};

/// The gallery interface of a Julia lane: `Load`, `Step` (in bands of
/// `rowsPerStep`, reporting `finished`), `Run`, `Read` into `data`, pixel
/// for pixel against `juliaPixel`. Any language's lane must pass it.
pub fn juliaVerify(vm: *Vm) !void {
    for (julia_cases) |case| {
        const side = @max(1, @min(case.side, 256));
        const max_iter = @max(1, @min(case.max_iter, 255));
        const count: usize = @intCast(side * side);
        var expected: [256 * 256]u8 = undefined;
        for (0..count) |i| expected[i] = juliaPixel(side, case.cre, case.cim, max_iter, @intCast(i % @as(usize, @intCast(side))), @intCast(i / @as(usize, @intCast(side))));
        for ([_]bool{ true, false }) |stepped| {
            const data = try vm.newArray("SystemByteArray", @intCast(count));
            @memset(data.bytes, 0xAA);
            try std.testing.expect(vm.setVar("data", .{ .array = data }));
            try std.testing.expect(vm.setVar("side", .{ .int32 = case.side }));
            try std.testing.expect(vm.setVar("cre", .{ .int32 = case.cre }));
            try std.testing.expect(vm.setVar("cim", .{ .int32 = case.cim }));
            try std.testing.expect(vm.setVar("maxIter", .{ .int32 = case.max_iter }));
            try std.testing.expect(vm.setVar("rowsPerStep", .{ .int32 = case.rows }));
            try std.testing.expect(try vm.runEvent("Load"));
            try std.testing.expectEqual(@as(i32, 0), vm.getVar("finished").?.int32);
            if (stepped) {
                const band: usize = @intCast(@max(1, case.rows));
                var steps: usize = 0;
                while (vm.getVar("finished").?.int32 == 0) : (steps += 1) {
                    if (steps > count) return error.JuliaNeverFinished;
                    try std.testing.expect(try vm.runEvent("Step"));
                    try std.testing.expect(try vm.runEvent("Read"));
                    // The rows done so far are final; the rest is untouched
                    // work in progress, which Read copies as it is.
                    const done = @min((steps + 1) * band, @as(usize, @intCast(side))) * @as(usize, @intCast(side));
                    try std.testing.expectEqualSlices(u8, expected[0..done], data.bytes[0..done]);
                }
                try std.testing.expectEqual((@as(usize, @intCast(side)) + band - 1) / band, steps);
                // Step after the end changes nothing.
                try std.testing.expect(try vm.runEvent("Step"));
            } else try std.testing.expect(try vm.runEvent("Run"));
            try std.testing.expect(try vm.runEvent("Read"));
            try std.testing.expectEqual(@as(i32, 1), vm.getVar("finished").?.int32);
            try std.testing.expectEqualSlices(u8, expected[0..count], data.bytes);
        }
    }
    // A destination too small for the image is left alone.
    try std.testing.expect(vm.setVar("side", .{ .int32 = 9 }));
    try std.testing.expect(try vm.runEvent("Load"));
    try std.testing.expect(try vm.runEvent("Run"));
    const small = try vm.newArray("SystemByteArray", 80);
    @memset(small.bytes, 7);
    try std.testing.expect(vm.setVar("data", .{ .array = small }));
    try std.testing.expect(try vm.runEvent("Read"));
    try std.testing.expect(std.mem.allEqual(u8, small.bytes, 7));
}

const grid_side = 31;
const grid_cells = grid_side * grid_side;
const grid_sites = [_]usize{ 0, 107, 611, grid_cells - 1 };

fn gridInput(vm: *Vm, kind: i32) !*udon.vm.Array {
    const data = try vm.newArray("SystemByteArray", grid_cells);
    @memset(data.bytes, 255);
    if (kind == 1) @memset(data.bytes[1..], 0);
    if (kind == 2) for (grid_sites) |site| {
        data.bytes[site] = 0;
    };
    try std.testing.expect(vm.setVar("data", .{ .array = data }));
    try std.testing.expect(vm.setVar("side", .{ .int32 = grid_side }));
    try std.testing.expect(vm.setVar("kind", .{ .int32 = kind }));
    return data;
}

fn gridSetup(vm: *Vm) !void {
    _ = try gridInput(vm, 0);
}

fn gridExpected(kind: i32, i: usize) u8 {
    switch (kind) {
        1 => {
            const odd = 2 * i + 1;
            if (odd == 1) return 255;
            var d: usize = 3;
            while (d * d <= odd) : (d += 2) {
                if (odd % d == 0) return 255;
            }
            return 0;
        },
        2 => {
            var distance: usize = 255;
            for (grid_sites) |site| {
                const ax = i % grid_side;
                const bx = site % grid_side;
                const ay = i / grid_side;
                const by = site / grid_side;
                distance = @min(distance, (@max(ax, bx) - @min(ax, bx)) + (@max(ay, by) - @min(ay, by)));
            }
            return @intCast(distance);
        },
        else => {
            const scale = 3.0 / @as(f64, grid_side);
            var re = (@as(f64, @floatFromInt(i % grid_side)) + 0.5) * scale - 1.5;
            var im = (@as(f64, @floatFromInt(i / grid_side)) + 0.5) * scale - 1.5;
            var count: u8 = 0;
            while (count < 64 and re * re + im * im <= 4.0) : (count += 1) {
                const new_re = re * re - im * im - 0.75;
                im = 2.0 * re * im + 0.125;
                re = new_re;
            }
            return count;
        },
    }
}

fn gridVerify(vm: *Vm) !void {
    for (0..3) |k| {
        const kind: i32 = @intCast(k);
        var expected: [grid_cells]u8 = undefined;
        for (&expected, 0..) |*pixel, i| pixel.* = gridExpected(kind, i);
        if (kind == 0) try std.testing.expectEqualSlices(u8, &expected, vm.getVar("data").?.array.bytes);
        for ([_]bool{ true, false }) |stepped| {
            const data = try gridInput(vm, kind);
            _ = try vm.runEvent("Load");
            if (stepped) {
                _ = try vm.runEvent("Step");
                _ = try vm.runEvent("Read");
                try std.testing.expectEqual(@as(i32, 0), vm.getVar("finished").?.int32);
                try std.testing.expect(!std.mem.eql(u8, &expected, data.bytes));
                // Exercise the tail of a band and Step after completion.
                for (0..2 * grid_side) |_| _ = try vm.runEvent("Step");
            } else _ = try vm.runEvent("Run");
            _ = try vm.runEvent("Read");
            try std.testing.expectEqual(@as(i32, 1), vm.getVar("finished").?.int32);
            try std.testing.expectEqualSlices(u8, &expected, data.bytes);
        }
    }
}

const sort_input = [_]u8{ 255, 42, 0, 42, 171, 1, 254, 17, 1, 16, 2 };
const sort_output = [_]u8{ 0, 1, 1, 2, 16, 17, 42, 42, 171, 254, 255 };

fn sortSetInput(vm: *Vm, input: []const u8) !*udon.vm.Array {
    const data = try vm.newArray("SystemByteArray", @intCast(input.len));
    @memcpy(data.bytes, input);
    try std.testing.expect(vm.setVar("data", .{ .array = data }));
    return data;
}

fn sortSetup(vm: *Vm) !void {
    _ = try sortSetInput(vm, &sort_input);
}

fn sortVerify(vm: *Vm) !void {
    try std.testing.expectEqualSlices(u8, &sort_output, vm.getVar("data").?.array.bytes);
    const data = try sortSetInput(vm, &sort_input);
    _ = try vm.runEvent("Load");
    _ = try vm.runEvent("Step");
    _ = try vm.runEvent("Read");
    try std.testing.expectEqualSlices(u8, &.{ 42, 255, 0, 42, 1, 171, 17, 254, 1, 16, 2 }, data.bytes);
    _ = try sortSetInput(vm, &.{});
    _ = try vm.runEvent("Load");
    _ = try vm.runEvent("Sort");
    _ = try vm.runEvent("Read");
    try std.testing.expect(vm.fault == null);
}

fn piSetup(vm: *Vm) !void {
    const text = try vm.newObject("UnityEngineUIText");
    try std.testing.expect(vm.setVar("_display", .{ .object = text }));
}

fn piVerify(vm: *Vm) !void {
    const reference = @import("pi-core").reference_100;
    // The UI text ends up holding the digits.
    const text = vm.getVar("_display").?.object;
    try std.testing.expectEqualStrings(reference, text.get("text").?.string);
}

fn mandelbrotVerify(vm: *Vm) !void {
    const core = @import("mandelbrot-core");
    const gpa = std.heap.page_allocator;
    const texture = vm.getVar("_texture").?.object;
    try std.testing.expectEqual(@as(i32, core.width), texture.get("width").?.int32);
    try std.testing.expectEqual(@as(i32, core.height), texture.get("height").?.int32);

    // The scenario leaves view 1 fully rendered; the uploaded pixels must
    // be bit-identical to the same code compiled natively.
    const reference = try gpa.create(core.State);
    defer gpa.destroy(reference);
    reference.* = .{};
    reference.init();
    reference.setView(1);
    reference.render(core.height);
    try std.testing.expectEqualSlices(u8, reference.bytes(), texture.get("rawTextureData").?.array.bytes);

    // And the renderer shows that texture.
    const material = vm.getVar("_renderer").?.object.get("material").?.object;
    try std.testing.expectEqual(texture, material.get("mainTexture").?.object);
}

/// The scene every texture example needs: a renderer to show it on.
fn rendererSetup(vm: *Vm) !void {
    const renderer = try vm.newObject("UnityEngineMeshRenderer");
    try std.testing.expect(vm.setVar("_renderer", .{ .object = renderer }));
}

const codec = @import("image-codec-core");

fn codecLog() []const u8 {
    comptime {
        var text: []const u8 = "";
        for (codec.pictures[0..2]) |pic| {
            text = text ++ std.fmt.comptimePrint(
                "image-codec: {s} decoded, {d} bytes to {d}\nimage-codec: {s} encoded again, {d} bytes, identical\n",
                .{ pic.name, pic.qoi.len, codec.pixel_count * 4, pic.name, pic.qoi.len },
            );
        }
        return text;
    }
}

fn codecVerify(vm: *Vm) !void {
    // The texture holds the second picture, exactly as painted.
    const uploaded = vm.getVar("_texture").?.object.get("rawTextureData").?.array.bytes;
    try std.testing.expectEqual(@as(usize, codec.pixel_count * 4), uploaded.len);
    for (0..codec.pixel_count) |i| {
        const want = codec.pictures[1].paint(@intCast(i % codec.side), @intCast(i / codec.side));
        try std.testing.expectEqual(want, std.mem.readInt(u32, uploaded[i * 4 ..][0..4], .little));
    }
}

const ragdoll = @import("ragdoll-core");
const ragdoll_frames = [2]u32{ 150, 250 };

fn ragdollSetup(vm: *Vm) !void {
    const a = vm.arena.allocator();
    const joints = try vm.newObject("UnityEngineTransform");
    for (0..ragdoll.joint_count) |_| try joints.children.append(a, try vm.newObject("UnityEngineTransform"));
    try std.testing.expect(vm.setVar("_joints", .{ .object = joints }));
    try std.testing.expect(vm.setVar("_line", .{ .object = try vm.newObject("UnityEngineLineRenderer") }));
}

/// Replays the scenario on the natively compiled simulation: the Udon run
/// must have logged the same transitions and left every joint at exactly
/// the same coordinates.
fn ragdollVerify(vm: *Vm) !void {
    const names = [_][]const u8{ "idle", "walking", "down", "getting up" };
    var log: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer log.deinit();
    const w = &log.writer;

    var body: ragdoll.Body = .{};
    body.init(1);
    try w.print("ragdoll: {s}\n", .{names[@intFromEnum(body.mode)]});
    for (ragdoll_frames, 0..) |frames, part| {
        if (part == 1) {
            body.hit();
            try w.writeAll("ragdoll: hit\n");
        }
        for (0..frames) |_| {
            const before = body.mode;
            if (body.advance(vm.host.delta_time) and body.mode != before)
                try w.print("ragdoll: {s}\n", .{names[@intFromEnum(body.mode)]});
        }
    }
    // The scenario covers the whole story: walking, the fall, getting up.
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "getting up\nragdoll: idle") != null);
    try std.testing.expectEqualStrings(log.written(), try vm.logText());

    const markers = vm.getVar("_joints").?.object.children.items;
    for (markers, body.pos) |marker, want| {
        const got = marker.get("localPosition").?.vec.v;
        for (want, got[0..3]) |x, y| try std.testing.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(y)));
    }
    const points = vm.getVar("_line").?.object.get("positions").?.array;
    try std.testing.expectEqual(@as(u32, ragdoll.outline.len), points.len);
    for (points.values, ragdoll.outline) |point, joint| {
        for (body.pos[joint], point.vec.v[0..3]) |x, y| try std.testing.expectEqual(x, y);
    }
}

const blockfall = @import("blockfall-core");

/// A short game: steer and drop a dozen trios.
const blockfall_script = [_][]const u8{
    "_start",     "_update*30", "MoveLeft",   "MoveLeft",   "Rotate",     "_update*10", "Drop",       "_update*40",
    "MoveRight",  "MoveRight",  "Drop",       "_update*40", "Rotate",     "Rotate",     "MoveLeft",   "Drop",
    "_update*40", "Drop",       "_update*40", "MoveRight",  "Drop",       "_update*40", "MoveLeft",   "MoveLeft",
    "MoveLeft",   "Drop",       "_update*40", "Rotate",     "Drop",       "_update*60", "Drop",       "_update*60",
    "MoveRight",  "MoveRight",  "MoveRight",  "Drop",       "_update*60", "Drop",       "_update*60", "MoveLeft",
    "Drop",       "_update*90",
};

fn blockfallScenario() []const u8 {
    comptime {
        var text: []const u8 = "";
        for (blockfall_script, 0..) |step, i| text = text ++ (if (i == 0) "" else ",") ++ step;
        return text;
    }
}

fn blockfallSetup(vm: *Vm) !void {
    try rendererSetup(vm);
    try std.testing.expect(vm.setVar("_scoreText", .{ .object = try vm.newObject("UnityEngineUIText") }));
}

fn blockfallStatus(game: *const blockfall.Game, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.print("Score {d}  Level {d}", .{ game.score, game.level + 1 });
    if (game.chain > 1) try w.print("  Chain x{d}", .{game.chain});
    if (game.phase == .over) try w.writeAll("  GAME OVER");
    return w.buffered();
}

fn expectShows(vm: *Vm, game: *const blockfall.Game) !void {
    var picture: blockfall.Picture = undefined;
    blockfall.drawFrame(&picture);
    blockfall.draw(game, &picture);
    const texture = vm.getVar("_texture").?.object;
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&picture), texture.get("rawTextureData").?.array.bytes);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings(try blockfallStatus(game, &buf), vm.getVar("_scoreText").?.object.get("text").?.string);
}

/// Plays the same script on the natively compiled game, then joins a
/// second player to the Udon one.
fn blockfallVerify(vm: *Vm) !void {
    const Game = blockfall.Game;
    var game: Game = .{};
    // What the owner last published.
    var sent: Game = .{};
    var publishes: u32 = 0;
    for (blockfall_script) |step| {
        const star = std.mem.indexOfScalar(u8, step, '*');
        const name = if (star) |i| step[0..i] else step;
        const runs = if (star) |i| try std.fmt.parseInt(u32, step[i + 1 ..], 10) else 1;
        for (0..runs) |_| {
            const changed = if (std.mem.eql(u8, name, "_start")) start: {
                game.init(1);
                break :start true;
            } else if (std.mem.eql(u8, name, "_update"))
                game.advance(vm.host.delta_time)
            else
                game.input(std.meta.stringToEnum(blockfall.Command, switch (name[0]) {
                    'M' => if (name[4] == 'L') "left" else "right",
                    'R' => "rotate",
                    else => "drop",
                }).?);
            if (changed) {
                sent = game;
                publishes += 1;
            }
        }
    }
    // The script is a real game: trios landed and at least one group cleared.
    try std.testing.expect(game.score > 0);

    try std.testing.expectEqual(publishes, vm.host.serializations);
    const state = vm.getVar("_state").?.array;
    try std.testing.expectEqualSlices(u8, sent.bytes(), state.bytes);
    try expectShows(vm, &sent);

    // A second player in the instance: not the owner, so it only draws
    // what it is sent.
    const remote = try Vm.init(std.heap.page_allocator, vm.prog, .{});
    defer remote.deinit();
    remote.host.is_owner = false;
    try blockfallSetup(remote);
    _ = try remote.runEvent("_start");
    for (0..30) |_| try remote.tick();
    try std.testing.expectEqual(@as(u32, 0), remote.host.serializations);

    const received = try remote.newArray("SystemByteArray", state.len);
    @memcpy(received.bytes, state.bytes);
    try std.testing.expect(remote.setVar("_state", .{ .array = received }));
    _ = try remote.runEvent("_onDeserialization");
    try expectShows(remote, &sent);

    // It presses a button: it becomes the owner, and the game goes on from
    // the state it was given.
    var theirs = sent;
    var theirs_sent = sent;
    var theirs_publishes: u32 = 0;
    _ = try remote.runEvent("MoveLeft");
    try remote.serialize();
    try std.testing.expect(remote.host.is_owner);
    if (theirs.input(.left)) {
        theirs_sent = theirs;
        theirs_publishes += 1;
    }
    for (0..240) |_| {
        try remote.tick();
        if (theirs.advance(remote.host.delta_time)) {
            theirs_sent = theirs;
            theirs_publishes += 1;
        }
    }
    try std.testing.expect(theirs_publishes > 2);
    try std.testing.expectEqual(theirs_publishes, remote.host.serializations);
    try std.testing.expectEqualSlices(u8, theirs_sent.bytes(), remote.getVar("_state").?.array.bytes);
    try expectShows(remote, &theirs_sent);
    try std.testing.expect(remote.fault == null);
}

// ---------------------------------------------------------------------
//  The benchmark against UdonSharp (examples/bench)
// ---------------------------------------------------------------------

/// One event per workload, so the statistics separate them.
const usharp_scenario = "Fib,Mandel,Str,Tak,Ack";

/// The integer Mandelbrot of the benchmark, as the reference.
fn benchMandel() i32 {
    var total: i32 = 0;
    var py: i32 = 0;
    while (py < 8) : (py += 1) {
        var px: i32 = 0;
        while (px < 16) : (px += 1) {
            const x0 = @divTrunc(px * 3072, 16) - 2048;
            const y0 = @divTrunc(py * 2048, 8) - 1024;
            var x: i32 = 0;
            var y: i32 = 0;
            var it: i32 = 0;
            while (it < 24) : (it += 1) {
                const xx = @divTrunc(x * x, 1024);
                const yy = @divTrunc(y * y, 1024);
                if (xx + yy > 4096) break;
                const xy = @divTrunc(x * y, 1024);
                x = xx - yy + x0;
                y = 2 * xy + y0;
            }
            total += it;
        }
    }
    return total;
}

/// UdonSharp writes heap defaults that Udon Assembly cannot express
/// straight to the heap; for this program, the recursive-method stack.
fn usharpSetup(vm: *Vm) !void {
    const stack = try vm.newArray("SystemObjectArray", 2);
    try std.testing.expect(vm.setVar("__gintnl_SystemObjectArray_0", .{ .array = stack }));
}

/// All three implementations leave the same results in the same variables.
fn benchVerify(vm: *Vm) !void {
    try std.testing.expectEqual(Value{ .int32 = 6765 }, vm.getVar("fibResult").?);
    try std.testing.expectEqual(Value{ .int32 = benchMandel() }, vm.getVar("mandelResult").?);
    try std.testing.expectEqual(Value{ .int32 = 192 }, vm.getVar("strResult").?);
    // tarai(8, 4, 0) and ack(3, 4).
    try std.testing.expectEqual(Value{ .int32 = 8 }, vm.getVar("takResult").?);
    try std.testing.expectEqual(Value{ .int32 = 125 }, vm.getVar("ackResult").?);
}

/// The programs in `examples/` that are plain WASI programs: `_start` runs
/// `main`, and what it prints is the log.
const wasi_bench_log = std.fmt.comptimePrint("fib(20) = 6765\nmandel  = {d}\nstr.len = 192\nelapsed = 0 ms\n", .{1345});

fn wasiBenchVerify(_: *Vm) !void {
    // The printed value is the reference's.
    try std.testing.expectEqual(@as(i32, 1345), benchMandel());
}

const bench_examples = [_]Example{
    .{ .name = "wasi-hello", .wasm = @embedFile("wasi-hello.wasm"), .scenario = "_start", .expected_log = "Hello, Udon!\nfib(15) = 610\n" },
    .{ .name = "bench-usharp", .uasm = @embedFile("bench-usharp.uasm"), .scenario = usharp_scenario, .setup = usharpSetup, .verify = benchVerify },
    .{ .name = "bench-zig", .wasm = @embedFile("bench-zig.wasm"), .scenario = usharp_scenario, .verify = benchVerify },
};

const rust_examples = if (build_options.with_rust) [_]Example{
    .{
        .name = "wasm-bench-rs",
        .wasm = @embedFile("wasm-bench-rs.wasm"),
        .scenario = bench_scenario,
        .expected_log = @embedFile("expected/wasm-bench-rs.log"),
        .optional = true,
    },
    .{
        .name = "wasm-bench-alloc-rs",
        .wasm = @embedFile("wasm-bench-alloc-rs.wasm"),
        .scenario = bench_scenario,
        .expected_log = @embedFile("expected/wasm-bench-alloc-rs.log"),
        .optional = true,
    },
    .{
        .name = "udon-orbit-rs",
        .wasm = @embedFile("udon-orbit-rs.wasm"),
        .scenario = orbit_scenario,
        .expected_log = "udon-orbit-rs: _start\nudon-orbit-rs: cloned\nudon-orbit-rs: cloned\n",
        .optional = true,
    },
    .{ .name = "bench-rs", .wasm = @embedFile("bench-rs.wasm"), .scenario = usharp_scenario, .verify = benchVerify, .optional = true },
    .{ .name = "sort-bench-rs", .wasm = @embedFile("sort-bench-rs.wasm"), .scenario = "Load,Step,Read,Sort,Read", .setup = sortSetup, .verify = sortVerify, .optional = true },
    .{ .name = "grid-bench-rs", .wasm = @embedFile("grid-bench-rs.wasm"), .scenario = "Load,Step,Read,Run,Read", .setup = gridSetup, .verify = gridVerify, .optional = true },
    .{ .name = "bench-wasi-rs", .wasm = @embedFile("bench-wasi-rs.wasm"), .scenario = "_start", .expected_log = wasi_bench_log, .verify = wasiBenchVerify, .optional = true },
} else [_]Example{};

/// The Rhai scripting engine interpreting the three workloads of the
/// benchmark from source. The clock of the emulator does not advance, so
/// the timings it prints are zero.
const rhai_examples = if (build_options.with_rhai) [_]Example{.{
    .name = "rhai-bench-rs",
    .wasm = @embedFile("rhai-bench-rs.wasm"),
    .scenario = "_start",
    .expected_log = "fib(20) = 6765        (0 ns)\n" ++
        "mandel  = 1345        (0 ns)\n" ++
        "str.len = 192        (0 ns)\n" ++
        "total   = 0 ns\n",
    .optional = true,
}} else [_]Example{};

/// mruby, built from C with `zig cc`, running the same workloads from
/// Ruby bytecode. Ruby's integer division rounds down where Rhai's
/// truncates, which is the one iteration of difference in `mandel`.
const mruby_examples = if (build_options.with_mruby) [_]Example{.{
    .name = "mruby-bench",
    .wasm = @embedFile("mruby-bench.wasm"),
    .scenario = "_start",
    .expected_log = "fib(20) = 6765\nmandel  = 1346\nstr.len = 192\ntotal   = 0 ns\n",
    .optional = true,
}} else [_]Example{};

/// The Linux kernel built for WebAssembly (`examples/linux`), booted as far
/// as one thread goes: all of `start_kernel`, up to the first switch to
/// another task. The binary is not in the repository; `-Dlinux=<path>`
/// names one.
const linux_examples = if (build_options.with_linux) [_]Example{.{
    .name = "linux",
    .wasm = @embedFile("vmlinux.wasm"),
    .meta = @embedFile("vmlinux.udon_meta.json"),
    .scenario = "_start",
    .verify = linuxVerify,
    .optional = true,
}} else [_]Example{};

fn linuxVerify(vm: *Vm) !void {
    const log = try vm.logText();
    // Whatever build of the kernel this is, it says so first, …
    try std.testing.expect(std.mem.startsWith(u8, log, "Linux version "));
    // … gets its command line from the Udon variable, brings up its
    // console, …
    for ([_][]const u8{ "Kernel command line: console=hvc\n", "printk: console [hvc0] enabled\n", "Mount-cache hash table entries" }) |line| {
        try std.testing.expect(std.mem.indexOf(u8, log, line) != null);
    }
    // … and stops where it needs a second thread of execution.
    try std.testing.expect(std.mem.endsWith(u8, log, "env.wasm_create_and_run_task was called: this host does not have it, and the event ends here\n"));
    try std.testing.expectEqual(udon.vm.LogLevel.err, vm.logs.items[vm.logs.items.len - 1].level);
}

const bench_seed: u32 = 0x6a09e667;
pub const bench_load = "Load";
pub const bench_run = "Run";
pub const bench_read = "Read";

const std_bench_examples = [_]Example{
    standardBenchmark("bench-poly-matmul", .dense_numeric, @embedFile("bench-poly-matmul.wasm"), @import("bench-poly-matmul-core").State),
    standardBenchmark("bench-poly-stencil", .dense_numeric, @embedFile("bench-poly-stencil.wasm"), @import("bench-poly-stencil-core").State),
    standardBenchmark("bench-embench-crc32", .bit_manipulation, @embedFile("bench-embench-crc32.wasm"), @import("bench-embench-crc32-core").State),
    standardBenchmark("bench-embench-sha256", .bit_manipulation, @embedFile("bench-embench-sha256.wasm"), @import("bench-embench-sha256-core").State),
    standardBenchmark("bench-embench-fsm", .control_flow, @embedFile("bench-embench-fsm.wasm"), @import("bench-embench-fsm-core").State),
    standardBenchmark("bench-coremark-list", .data_structures, @embedFile("bench-coremark-list.wasm"), @import("bench-coremark-list-core").State),
    standardBenchmark("bench-algo-sort", .data_structures, @embedFile("bench-algo-sort.wasm"), @import("bench-algo-sort-core").State),
    standardBenchmark("bench-algo-dijkstra", .data_structures, @embedFile("bench-algo-dijkstra.wasm"), @import("bench-algo-dijkstra-core").State),
    standardBenchmark("bench-clbg-nbody", .dense_numeric, @embedFile("bench-clbg-nbody.wasm"), @import("bench-clbg-nbody-core").State),
    standardBenchmark("bench-clbg-bintree", .data_structures, @embedFile("bench-clbg-bintree.wasm"), @import("bench-clbg-bintree-core").State),
    standardBenchmark("bench-int64-mont", .bit_manipulation, @embedFile("bench-int64-mont.wasm"), @import("bench-int64-mont-core").State),
    standardBenchmark("bench-vm-dispatch", .control_flow, @embedFile("bench-vm-dispatch.wasm"), @import("bench-vm-dispatch-core").State),
    standardBenchmark("bench-lz-codec", .bytes, @embedFile("bench-lz-codec.wasm"), @import("bench-lz-codec-core").State),
    standardBenchmark("bench-kmp-search", .bytes, @embedFile("bench-kmp-search.wasm"), @import("bench-kmp-search-core").State),
};

fn standardBenchmark(name: []const u8, category: Category, wasm: []const u8, comptime State: type) Example {
    return .{
        .name = name,
        .category = category,
        .wasm = wasm,
        .scenario = bench_load ++ "," ++ bench_run ++ "," ++ bench_read,
        .setup = Bench(State).setup,
        .verify = Bench(State).verify,
    };
}

fn Bench(comptime State: type) type {
    return struct {
        fn setup(vm: *Vm) !void {
            const output = try vm.newArray("SystemByteArray", @sizeOf(@FieldType(State, "output")));
            try std.testing.expect(vm.setVar("seed", .{ .int32 = @bitCast(bench_seed) }));
            try std.testing.expect(vm.setVar("output", .{ .array = output }));
        }

        fn verify(vm: *Vm) !void {
            var native: State = undefined;
            native.init(bench_seed);
            native.run();
            if (@hasDecl(State, "valid")) try std.testing.expect(native.valid());
            // Wasm linear memory is little-endian. Output arrays use integer
            // elements, including the raw bit patterns of floating results.
            if (@import("builtin").cpu.arch.endian() == .big) {
                for (&native.output) |*word| word.* = std.mem.nativeToLittle(@TypeOf(word.*), word.*);
            }
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&native.output), vm.getVar("output").?.array.bytes);
        }
    };
}

pub const examples = zig_examples ++ bench_examples ++ rust_examples ++ rhai_examples ++ mruby_examples ++ linux_examples ++ std_bench_examples;

pub fn find(name: []const u8) ?Example {
    for (examples) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

// ---------------------------------------------------------------------
//  Running an example
// ---------------------------------------------------------------------

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    uasm: []const u8,
    /// Size of the translation as the translator reports it; null for
    /// assembly that was not translated here.
    size: ?wasdon.Stats,
    report: udon.check.Report,
    prog: *udon.program.Program,
    vm: *Vm,
    steps: []const udon.vm.EventStat,
    /// Extern deltas for the standard benchmark Run event, in resolved order.
    work_externs: ?[]const u64 = null,
    /// Set when the scenario stopped on a fault.
    fault: ?udon.vm.Fault = null,

    pub fn deinit(self: *Result) void {
        self.vm.deinit();
        self.report.deinit();
        self.prog.deinit();
        self.arena.deinit();
    }

    pub fn log(self: *Result) ![]const u8 {
        return self.vm.logText();
    }
};

/// The shipped Unity assets (`unity/Wasdon/Examples/`).
pub fn hasUnityAsset(ex: Example) bool {
    if (ex.category != null or juliaLane(ex) != null) return false;
    return ex.uasm == null and (!ex.optional or std.mem.eql(u8, ex.name, "sort-bench-rs") or std.mem.eql(u8, ex.name, "grid-bench-rs"));
}

/// DWARF custom sections contain checkout-specific paths; the VM never
/// reads them. Preserve all other sections, including names and metadata.
pub fn packageWasm(allocator: std.mem.Allocator, module: []const u8) ![]const u8 {
    var reader = wasdon.wasm.Reader.init(module);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll(try reader.readBytes(8));
    while (!reader.eof()) {
        const start = reader.pos;
        const section = try wasdon.wasm.section.readSection(&reader);
        if (section.id == .custom) {
            var payload = wasdon.wasm.Reader.init(section.payload);
            const name = try payload.readBytes(try wasdon.wasm.readULEB128(u32, &payload));
            if (std.mem.startsWith(u8, name, ".debug")) continue;
        }
        try out.writer.writeAll(module[start..reader.pos]);
    }
    return out.toOwnedSlice();
}

/// The Julia gallery lane (`unity/Wasdon/Examples/Julia/julia-<id>.*`) an
/// example is written to, if any.
pub fn juliaLane(ex: Example) ?[]const u8 {
    if (!std.mem.startsWith(u8, ex.name, "julia-")) return null;
    return ex.name["julia-".len..];
}

/// Translate an example, check the output against the Udon Assembly rules,
/// and run its scenario in the emulator.
pub fn run(gpa: std.mem.Allocator, ex: Example, options: wasdon.Options) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var text: std.Io.Writer.Allocating = .init(a);
    const size: ?wasdon.Stats = if (ex.uasm == null) try wasdon.translateWithMeta(gpa, ex.wasm, ex.meta, &text.writer, options) else null;
    const uasm = ex.uasm orelse text.written();

    const prog = try a.create(udon.program.Program);
    prog.* = try udon.program.parse(gpa, uasm, null);
    errdefer prog.deinit();
    var report = try udon.check.check(gpa, prog);
    errdefer report.deinit();

    const vm = try Vm.init(gpa, prog, .{ .strict_stack = ex.uasm == null });
    errdefer vm.deinit();
    var result: Result = .{ .arena = arena, .uasm = uasm, .size = size, .report = report, .prog = prog, .vm = vm, .steps = &.{} };
    if (ex.uasm == null and !report.ok()) return result;

    if (ex.setup) |f| try f(vm);
    var steps: std.ArrayList(udon.vm.EventStat) = .empty;
    runScenario(&result, ex, &steps) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => result.fault = vm.fault orelse .{ .pc = 0, .message = @errorName(e) },
    };
    result.steps = steps.items;
    return result;
}

fn runScenario(result: *Result, ex: Example, steps: *std.ArrayList(udon.vm.EventStat)) !void {
    const vm = result.vm;
    if (ex.category == null) return vm.runScenario(ex.scenario, steps);

    try vm.runScenario(bench_load, steps);
    const counts = try result.arena.allocator().alloc(u64, vm.resolved.len);
    for (counts, vm.resolved) |*saved, ext| saved.* = ext.count;
    try vm.runScenario(bench_run, steps);
    for (counts, vm.resolved) |*saved, ext| saved.* = ext.count - saved.*;
    result.work_externs = counts;
    try vm.runScenario(bench_read, steps);
}

// ---------------------------------------------------------------------
//  Scene setup and checks
// ---------------------------------------------------------------------

fn orbitSetup(vm: *Vm) !void {
    // An Inspector override: the default radius in the binary is 1.5.
    try std.testing.expect(vm.setVar("_radius", .{ .single = 2.0 }));
}

fn orbitVerify(vm: *Vm) !void {
    // 100 frames at 1/60 s and 2 rad/s put the phase at 10/3 rad; the
    // transform sits on a circle of the overridden radius around the origin.
    const pos = vm.host.transform.get("position").?.vec.v;
    const phase: f32 = 100.0 * (2.0 / 60.0);
    // The centre moves every frame (the example orbits around wherever it
    // currently is), so compare against the same accumulation.
    var x: f32 = 0;
    var z: f32 = 0;
    var p: f32 = 0;
    for (0..100) |_| {
        p += 2.0 * (1.0 / 60.0);
        x += 2.0 * @cos(p);
        z += 2.0 * @sin(p);
    }
    try std.testing.expectApproxEqAbs(phase, p, 1e-3);
    try std.testing.expectApproxEqAbs(x, pos[0], 1e-2);
    try std.testing.expectApproxEqAbs(z, pos[2], 1e-2);
    try std.testing.expectEqual(udon.vm.Value{ .int32 = 2 }, vm.getVar("_cloneCount").?);
    // Two clones were instantiated.
    var clones: usize = 0;
    for (vm.calls.items) |c| {
        if (std.mem.startsWith(u8, c.sig, "VRCInstantiate.")) clones += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), clones);
}
