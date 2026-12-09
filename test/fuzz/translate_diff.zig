//! Differential fuzzing of the translator. A module from `wasm_gen` is
//! encoded, parsed back, translated (strict), checked, and run in the
//! emulator; its memory and exported globals must equal what the reference
//! interpreter computed. Translator options that only trade speed for size
//! (`Options.disable`, `optimize`, `recursion_unroll`) are drawn too: every
//! combination must compute the same thing.
//!
//! A failure is shrunk (statements removed, expressions zeroed while it
//! still fails the same way), then printed as WAT-like text and the exact
//! module bytes, with the translator options that make it pass.

const std = @import("std");
const wasdon = @import("wasdon_zig");
const harness = @import("harness.zig");
const gen = @import("wasm_gen.zig");

const wasm = wasdon.wasm;
const udon = wasdon.udon;
const translator = wasdon.translator;
const Src = harness.Src;
const Allocator = std.mem.Allocator;

/// Reference steps a program may take; longer ones are dropped.
const fuel = 40_000;
/// Udon instructions per reference step before the run counts as a hang.
const steps_per_fuel = 2_000;

pub const Config = struct {
    disable: translator.Disable = .{},
    optimize: bool = true,
    unroll: ?u32 = null,
    int64_xor_hash: bool = false,
    trap_suite: bool = false,
    expect_trap: bool = false,

    fn plain() Config {
        var c: Config = .{ .optimize = false };
        inline for (@typeInfo(translator.Disable).@"struct".fields) |f| @field(c.disable, f.name) = true;
        return c;
    }

    fn draw(src: *Src) Config {
        var c: Config = .{ .int64_xor_hash = true };
        inline for (@typeInfo(translator.Disable).@"struct".fields) |f| {
            @field(c.disable, f.name) = src.chance(1, 8);
        }
        c.optimize = !src.chance(1, 10);
        c.unroll = switch (src.below(4)) {
            0 => 0,
            1 => 3,
            else => null,
        };
        return c;
    }

    fn describe(c: Config, w: *std.Io.Writer) !void {
        try w.print("optimize={} recursion_unroll={?d} int64_xor_hash={} trap_suite={} disable={{", .{ c.optimize, c.unroll, c.int64_xor_hash, c.trap_suite });
        inline for (@typeInfo(translator.Disable).@"struct".fields) |f| {
            if (@field(c.disable, f.name)) try w.writeAll(" " ++ f.name);
        }
        try w.writeAll(" }");
    }
};

const Failure = union(enum) {
    translate: []const u8,
    parse: []const u8,
    check: []const u8,
    fault: []const u8,
    hang,
    mismatch: []const u8,

    fn sameKind(a: Failure, b: Failure) bool {
        return std.meta.activeTag(a) == std.meta.activeTag(b);
    }

    fn describe(f: Failure, w: *std.Io.Writer) !void {
        switch (f) {
            .translate => |m| try w.print("translation failed: {s}\n", .{m}),
            .parse => |m| try w.print("the translation does not parse: {s}\n", .{m}),
            .check => |m| try w.print("udon.check findings: {s}\n", .{m}),
            .fault => |m| try w.print("the Udon program faulted: {s}\n", .{m}),
            .hang => try w.writeAll("the Udon program did not finish (step limit)\n"),
            .mismatch => |m| try w.print("result differs from the reference: {s}\n", .{m}),
        }
    }
};

/// Translate and run `bytes`; null when it computes `want`. Messages are
/// allocated in `a`.
pub fn runOne(a: Allocator, bytes: []const u8, want: gen.Outcome, exported: []const ExportedGlobal, cfg: Config) !?Failure {
    const gpa = std.testing.allocator;
    const mod = wasm.parseModule(a, bytes) catch |e|
        return .{ .translate = try std.fmt.allocPrint(a, "the module does not parse: {t}", .{e}) };
    var diag: translator.Diagnostics = .init(gpa);
    defer diag.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const meta: ?wasm.UdonMeta = if (cfg.unroll) |u| .{ .version = 1, .options = .{ .recursion_unroll = u } } else null;
    _ = translator.translate(gpa, mod, meta, &out.writer, .{
        .strict = true,
        .optimize = cfg.optimize,
        .disable = cfg.disable,
        .int64_xor_hash = cfg.int64_xor_hash,
        .diagnostics = &diag,
    }) catch |e| return .{ .translate = try std.fmt.allocPrint(a, "{t}: {s}", .{ e, diag.message }) };

    var pdiag: udon.program.Diagnostic = .{};
    var prog = udon.program.parse(gpa, out.written(), &pdiag) catch |e|
        return .{ .parse = try std.fmt.allocPrint(a, "{t} at line {d}: {s}", .{ e, pdiag.line, pdiag.message }) };
    defer prog.deinit();
    var findings = try udon.check.check(gpa, &prog);
    defer findings.deinit();
    if (!findings.ok()) {
        var msg: std.Io.Writer.Allocating = .init(a);
        for (findings.errors[0..@min(findings.errors.len, 8)]) |f| try msg.writer.print("line {d}: {s}; ", .{ f.line, f.message });
        return .{ .check = msg.written() };
    }

    const vm = try udon.vm.Vm.init(gpa, &prog, .{ .max_steps = @max(want.steps, 100) * steps_per_fuel });
    defer vm.deinit();
    const found = vm.runEvent("_start") catch |e| switch (e) {
        error.StepLimit => return .hang,
        error.UdonFault => return if (cfg.expect_trap) null else .{ .fault = try a.dupe(u8, if (vm.fault) |f| f.message else "?") },
        else => return e,
    };
    if (!found) return .{ .mismatch = "_start is not an exported event" };

    // Explicit WASM traps log and halt the event; CLR numeric/array traps fault.
    if (std.mem.indexOf(u8, try vm.logText(), "wasdon: WebAssembly trap") != null)
        return if (cfg.expect_trap) null else .{ .fault = "WebAssembly trap" };
    if (cfg.expect_trap) return .{ .mismatch = "reference trapped but translation completed" };
    var msg: std.Io.Writer.Allocating = .init(a);
    const w = &msg.writer;
    const mem = vm.getVar("__G__memory") orelse return .{ .mismatch = "no __G__memory" };
    if (mem != .array) return .{ .mismatch = "__G__memory is not an array" };
    const got = mem.array.bytes;
    if (got.len != want.memory.len) {
        try w.print("memory is {d} bytes, expected {d}; ", .{ got.len, want.memory.len });
    } else {
        var shown: u32 = 0;
        for (got, want.memory, 0..) |g, x, i| if (g != x) {
            if (shown == 8) {
                try w.writeAll("…; ");
                break;
            }
            try w.print("memory[{d}] = 0x{x:0>2}, expected 0x{x:0>2}; ", .{ i, g, x });
            shown += 1;
        };
    }
    for (exported) |eg| {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "__G__g{d}", .{eg.index}) catch unreachable;
        const v = vm.getVar(name) orelse {
            try w.print("{s} missing; ", .{name});
            continue;
        };
        const expected = want.globals[eg.index];
        const b = globalBits(v, eg.ty) orelse {
            try w.print("{s} holds a {s}, expected {t}; ", .{ name, v.typeName(), eg.ty });
            continue;
        };
        const both_nan = eg.ty.isFloat() and isNan(eg.ty, b) and isNan(eg.ty, expected);
        if (b != expected and !both_nan) try w.print("{s} = 0x{x}, expected 0x{x}; ", .{ name, b, expected });
    }
    if (msg.written().len != 0) return .{ .mismatch = msg.written() };
    return null;
}

/// The bits of an exported global's slot, if it holds the global's type.
fn globalBits(v: udon.vm.Value, ty: gen.Ty) ?u64 {
    return switch (v) {
        .int32 => |x| if (ty == .i32) @as(u32, @bitCast(x)) else null,
        .int64 => |x| if (ty == .i64) @bitCast(x) else null,
        .single => |x| if (ty == .f32) @as(u32, @bitCast(x)) else null,
        .double => |x| if (ty == .f64) @bitCast(x) else null,
        else => null,
    };
}

fn isNan(t: gen.Ty, bits: u64) bool {
    return switch (t) {
        .f32 => std.math.isNan(@as(f32, @bitCast(@as(u32, @truncate(bits))))),
        .f64 => std.math.isNan(@as(f64, @bitCast(bits))),
        else => false,
    };
}

pub const ExportedGlobal = struct { index: u32, ty: gen.Ty };

fn exportedGlobals(a: Allocator, mod: *const gen.Module) ![]ExportedGlobal {
    var list: std.ArrayList(ExportedGlobal) = .empty;
    for (mod.globals, 0..) |g, i| if (g.exported) try list.append(a, .{ .index = @intCast(i), .ty = g.ty });
    return list.items;
}

/// One generated program under one configuration: encode, evaluate, run.
/// Null when it passes or the reference gave up.
fn attempt(a: Allocator, mod: *const gen.Module, mask: *const gen.Mask, cfg: Config) !?Failure {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const s = scratch.allocator();
    var actual_cfg = cfg;
    const want: gen.Outcome = gen.evaluate(s, mod, mask, fuel) catch |e| switch (e) {
        error.OutOfFuel => return null,
        error.Trap => trap_outcome: {
            if (!cfg.trap_suite) return null; // A shrink candidate can introduce a trap.
            actual_cfg.expect_trap = true;
            break :trap_outcome .{ .memory = &.{}, .globals = &.{}, .steps = fuel };
        },
        else => return e,
    };
    const bytes = try gen.encode(s, mod, mask);
    const failure = try runOne(s, bytes, want, try exportedGlobals(s, mod), actual_cfg) orelse return null;
    // Messages outlive the scratch arena.
    return switch (failure) {
        .hang => .hang,
        inline else => |m, tag| @unionInit(Failure, @tagName(tag), try a.dupe(u8, m)),
    };
}

fn testOne(src: *Src) anyerror!void {
    return testGenerated(src, false);
}

fn testTrap(src: *Src) anyerror!void {
    return testGenerated(src, true);
}

fn testGenerated(src: *Src, traps: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mod = if (traps) try gen.generateTrap(a, src) else try gen.generate(a, src);
    var mask = try gen.Mask.init(a, &mod);
    // Require successful generation before shrinking; shrink candidates may trap.
    if (!traps) _ = gen.evaluate(a, &mod, &mask, fuel) catch |e| switch (e) {
        error.OutOfFuel => return,
        else => return e,
    };
    for ([_]Config{ .{}, Config.plain(), Config.draw(src) }) |base| {
        var cfg = base;
        cfg.trap_suite = traps;
        const failure = try attempt(a, &mod, &mask, cfg) orelse continue;
        try report(a, &mod, &mask, cfg, failure);
        return error.TranslationMismatch;
    }
}

/// Shrink, then print the reproducer.
fn report(a: Allocator, mod: *const gen.Module, mask: *gen.Mask, cfg: Config, first: Failure) !void {
    var failure = first;
    // Shrink: drop statements, then zero expressions, while the program
    // fails the same way.
    var tries: u32 = 0;
    var progress = true;
    while (progress and tries < 3000) {
        progress = false;
        for (mask.stmt, 0..) |removed, i| {
            if (removed) continue;
            mask.stmt[i] = true;
            tries += 1;
            if (try attempt(a, mod, mask, cfg)) |f| if (f.sameKind(first)) {
                failure = f;
                progress = true;
                continue;
            };
            mask.stmt[i] = false;
        }
        for (mask.expr, 0..) |zeroed, i| {
            if (zeroed) continue;
            mask.expr[i] = true;
            tries += 1;
            if (try attempt(a, mod, mask, cfg)) |f| if (f.sameKind(first)) {
                failure = f;
                progress = true;
                continue;
            };
            mask.expr[i] = false;
        }
    }

    var text: std.Io.Writer.Allocating = .init(a);
    const w = &text.writer;
    try w.writeAll("\n==== translator differential fuzzing: failure ====\n");
    try failure.describe(w);
    try w.writeAll("configuration: ");
    try cfg.describe(w);
    try w.writeAll("\npasses with:");
    var any = false;
    inline for (@typeInfo(translator.Disable).@"struct".fields) |f| {
        if (!@field(cfg.disable, f.name)) {
            var c = cfg;
            @field(c.disable, f.name) = true;
            if (try attempt(a, mod, mask, c) == null) {
                try w.writeAll(" disable." ++ f.name);
                any = true;
            }
        }
    }
    if (cfg.optimize) {
        var c = cfg;
        c.optimize = false;
        if (try attempt(a, mod, mask, c) == null) {
            try w.writeAll(" optimize=false");
            any = true;
        }
    }
    if (!any) try w.writeAll(" (no single option)");
    try w.writeAll("\n\nprogram (shrunk):\n");
    try gen.print(w, mod, mask);
    const bytes = try gen.encode(a, mod, mask);
    try w.print("\nmodule bytes ({d}):\n", .{bytes.len});
    std.debug.print("{s}", .{text.written()});
    harness.dumpHex(bytes);
    std.debug.print("\nSave the bytes (xxd -r -p) and run `wasdon translate`/`wasdon run` on them, or replay the fuzz input.\n", .{});
}

pub const corpus = [_][]const u8{};

fn translatesChecksAndRuns(bytes: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const mod = try wasm.parseModule(arena.allocator(), bytes);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try translator.translate(gpa, mod, null, &out.writer, .{ .strict = true });
    var prog = try udon.program.parse(gpa, out.written(), null);
    defer prog.deinit();
    const findings = try udon.check.check(arena.allocator(), &prog);
    try std.testing.expect(findings.ok());
    const vm = try udon.vm.Vm.init(arena.allocator(), &prog, .{});
    try std.testing.expect(try vm.runEvent("_start"));
}

test "regression: an if with results whose arms both leave has a dead end" {
    // Found by `zig build fuzz --fuzz` (docs/fuzzing.md).
    try translatesChecksAndRuns(@embedFile("corpus/wasm/if-arms-both-leave.wasm"));
}

test "regression: a self-call after br_table, unrolled, leaves no unplaced label" {
    // Found by `zig build fuzz --fuzz` (docs/fuzzing.md): the unroll pass
    // copies $f3 because of a self-call that follows an unconditional
    // br_table; the copy it reaches only through that dead call returned
    // `.direct` to a label its caller never emitted.
    const bytes = @embedFile("corpus/wasm/unroll-dead-self-call.wasm");
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const mod = try wasm.parseModule(arena.allocator(), bytes);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try translator.translate(gpa, mod, null, &out.writer, .{ .strict = true });
    var prog = try udon.program.parse(gpa, out.written(), null);
    defer prog.deinit();
    const findings = try udon.check.check(arena.allocator(), &prog);
    try std.testing.expect(findings.ok());
    const vm = try udon.vm.Vm.init(arena.allocator(), &prog, .{});
    try std.testing.expect(try vm.runEvent("_start"));
}

/// What `bytes` computes translated with every optimization off. A saved
/// reproducer keeps the module but not the generated program the
/// reference interpreter evaluates, so the translator's plainest lowering
/// stands in for it; the caller checks that it does what the module says.
fn plainOutcome(a: Allocator, bytes: []const u8, exported: []const ExportedGlobal) !gen.Outcome {
    const gpa = std.testing.allocator;
    const mod = try wasm.parseModule(a, bytes);
    var disable: translator.Disable = .{};
    inline for (@typeInfo(translator.Disable).@"struct".fields) |f| @field(disable, f.name) = true;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try translator.translate(gpa, mod, null, &out.writer, .{ .strict = true, .optimize = false, .disable = disable });
    var prog = try udon.program.parse(gpa, out.written(), null);
    defer prog.deinit();
    var findings = try udon.check.check(gpa, &prog);
    defer findings.deinit();
    try std.testing.expect(findings.ok());
    const vm = try udon.vm.Vm.init(gpa, &prog, .{});
    defer vm.deinit();
    try std.testing.expect(try vm.runEvent("_start"));
    const globals = try a.alloc(u64, mod.globals.len);
    @memset(globals, 0);
    for (exported) |eg| {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "__G__g{d}", .{eg.index}) catch unreachable;
        globals[eg.index] = globalBits(vm.getVar(name).?, eg.ty).?;
    }
    return .{ .memory = try a.dupe(u8, vm.getVar("__G__memory").?.array.bytes), .globals = globals, .steps = fuel };
}

test "regression: a load copied by a store to a hoisted address keeps its source address" {
    // Found by `zig build fuzz --fuzz` (docs/fuzzing.md): in a loop, the
    // address of `i64.store offset=15` is `local & 0`, hoisted as a loop
    // invariant, and the value is a pending `i64.load` from address 0, so
    // the pair becomes one memory copy. The store's `+ 15` took the
    // temporary the load had just freed, which still held the source
    // address: the copy went from 15 to 15 instead of from 0 to 15.
    const bytes = @embedFile("corpus/wasm/loop-store-pending-copy.wasm");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exported = [_]ExportedGlobal{.{ .index = 0, .ty = .f64 }};
    const want = try plainOutcome(a, bytes, &exported);
    // What the module does: `_start` stores 0x83 at 15, then the loop
    // copies the eight zero bytes at 0 over it; `g0` keeps its -16.5.
    try std.testing.expectEqual(0, want.memory[15]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -16.5))), want.globals[0]);
    for ([_]Config{
        .{},
        // The configuration the fuzzer drew.
        .{ .unroll = 3, .disable = .{ .liveness = true } },
    }) |cfg| if (try runOne(a, bytes, want, &exported, cfg)) |failure| {
        var text: std.Io.Writer.Allocating = .init(a);
        try cfg.describe(&text.writer);
        try text.writer.writeAll(": ");
        try failure.describe(&text.writer);
        std.debug.print("{s}", .{text.written()});
        return error.TranslationMismatch;
    };
}

test "fuzz: translator agrees with the reference interpreter" {
    try harness.run(testOne, &corpus, if (@import("builtin").mode == .Debug) 8 else 500);
}

test "generated programs evaluate, encode and parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dropped: u32 = 0;
    for (0..50) |i| {
        var src: Src = .initSeed(i + 10_000);
        const mod = try gen.generate(a, &src);
        const mask = try gen.Mask.init(a, &mod);
        _ = gen.evaluate(a, &mod, &mask, fuel) catch |e| switch (e) {
            error.OutOfFuel => {
                dropped += 1;
                continue;
            },
            else => return e,
        };
        const bytes = try gen.encode(a, &mod, &mask);
        _ = try wasm.parseModule(a, bytes);
    }
    // Programs the reference gives up on are rare.
    try std.testing.expect(dropped < 10);
}

test "fuzz: runtime traps agree with the reference interpreter" {
    try harness.run(testTrap, &corpus, if (@import("builtin").mode == .Debug) 48 else 1000);
}
