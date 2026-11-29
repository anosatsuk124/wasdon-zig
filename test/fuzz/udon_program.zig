//! Robustness of the Udon side: `udon.program.parse` on arbitrary text,
//! and `udon.check.check` and the emulator on what parses. The emulator
//! runs any program that parses without issues, as `wasdon run` does, so
//! it must fault — never crash — whatever the program does; its steps and
//! its memory are bounded.
//!
//! Random text rarely parses, so most inputs come from a generator of
//! programs: typed variables with literals of every form, and code that
//! pushes, copies, jumps and calls externs the emulator implements, mostly
//! with arguments of the right types.

const std = @import("std");
const wasdon = @import("wasdon_zig");
const harness = @import("harness.zig");

const udon = wasdon.udon;
const Src = harness.Src;
const framed = harness.framed;

const max_steps = 20_000;

/// Parse, check, and run every exported label of `text`.
pub fn exercise(text: []const u8) !void {
    const gpa = std.testing.allocator;
    var diag: udon.program.Diagnostic = .{};
    var prog = udon.program.parse(gpa, text, &diag) catch |e| switch (e) {
        error.SyntaxError => return,
        error.OutOfMemory => return e,
    };
    defer prog.deinit();
    var report = try udon.check.check(gpa, &prog);
    report.deinit();
    if (prog.issues.len != 0) return;

    // Arrays the program allocates are bounded; running out is an error the
    // emulator reports, not a crash.
    var budget: harness.Budget = .init(gpa, 64 << 20);
    const vm = udon.vm.Vm.init(budget.allocator(), &prog, .{ .max_steps = max_steps }) catch |e| switch (e) {
        error.OutOfMemory => return,
        else => return e,
    };
    defer vm.deinit();
    for (prog.labels) |l| {
        if (!l.is_export) continue;
        _ = vm.runEvent(l.name) catch |e| switch (e) {
            error.UdonFault, error.StepLimit, error.OutOfMemory => {},
        };
    }
    var steps: std.ArrayList(udon.vm.EventStat) = .empty;
    vm.runScenario("_update*2,_interact", &steps) catch {};
}

var text_buf: [1 << 16]u8 = undefined;

fn textOne(src: *Src) anyerror!void {
    try exercise(src.bytes(&text_buf));
}

const text_seeds = [_][]const u8{
    framed(@embedFile("corpus/udon/hello.uasm")),
    framed(@embedFile("corpus/udon/meta.uasm")),
};

test "fuzz: Udon Assembly text" {
    try harness.run(textOne, &text_seeds, harness.iterations(200));
}

// ----------------------------------------------------------------------
//  Generated programs
// ----------------------------------------------------------------------

const VarType = struct { name: []const u8, literals: []const []const u8 };

const var_types = [_]VarType{
    .{ .name = "SystemInt32", .literals = &.{ "0", "1", "-1", "7", "2147483647", "-2147483648", "0x80000000", "0xFFFFFFFF", "null", "2147483648", "0x1FFFFFFFF", "-0x80000000" } },
    .{ .name = "SystemUInt32", .literals = &.{ "0", "1u", "0xFFFFFFFCu", "4294967295u", "0x10u", "null", "-1", "4294967296u" } },
    .{ .name = "SystemInt64", .literals = &.{ "null", "0", "5", "-0x8000000000000000", "0x7FFFFFFFFFFFFFFF", "0xFFFFFFFFFFFFFFFF", "-9223372036854775808" } },
    .{ .name = "SystemUInt64", .literals = &.{ "null", "0", "0xFFFFFFFFFFFFFFFFu" } },
    .{ .name = "SystemSingle", .literals = &.{ "0", "1.5", "-0.0", "3.4e38", "1e39", "null", "7", "-1e-45", "0.1" } },
    .{ .name = "SystemDouble", .literals = &.{ "null", "0", "2.5", "1e308", "-1e309" } },
    .{ .name = "SystemBoolean", .literals = &.{ "true", "false", "null" } },
    .{ .name = "SystemString", .literals = &.{ "null", "\"\"", "\"abc\"", "\"a\\nb\"", "\"_start\"", "\"_update\"", "\"_interact\"", "\"v0\"", "\"\\u\"", "\"x\\\"y\"" } },
    .{ .name = "SystemChar", .literals = &.{ "'a'", "'\xc3\xa9'", "null", "'ab'" } },
    .{ .name = "SystemByte", .literals = &.{ "null", "0", "255", "256" } },
    .{ .name = "SystemSByte", .literals = &.{ "null", "-128", "127" } },
    .{ .name = "SystemInt16", .literals = &.{ "null", "-32768", "40000" } },
    .{ .name = "SystemUInt16", .literals = &.{ "null", "65535" } },
    .{ .name = "SystemByteArray", .literals = &.{"null"} },
    .{ .name = "SystemInt32Array", .literals = &.{"null"} },
    .{ .name = "SystemObjectArray", .literals = &.{"null"} },
    .{ .name = "SystemStringArray", .literals = &.{"null"} },
    .{ .name = "SystemObject", .literals = &.{ "null", "this" } },
    .{ .name = "SystemType", .literals = &.{"null"} },
    .{ .name = "UnityEngineGameObject", .literals = &.{ "this", "null" } },
    .{ .name = "UnityEngineTransform", .literals = &.{ "this", "null" } },
    .{ .name = "VRCUdonUdonBehaviour", .literals = &.{ "this", "null" } },
    .{ .name = "UnityEngineVector3", .literals = &.{"null"} },
    .{ .name = "VRCSDKBaseVRCPlayerApi", .literals = &.{"null"} },
    .{ .name = "SystemNotAType", .literals = &.{"null"} },
};

/// Externs the emulator has no native implementation of: they reach the
/// generic object model.
const dynamic_externs = [_][]const u8{
    "SystemByteArray.__ctor__SystemInt32__SystemByteArray",
    "SystemInt32Array.__ctor__SystemInt32__SystemInt32Array",
    "SystemObjectArray.__ctor__SystemInt32__SystemObjectArray",
    "SystemInt32Array.__Get__SystemInt32__SystemInt32",
    "SystemInt32Array.__Set__SystemInt32_SystemInt32__SystemVoid",
    "SystemObjectArray.__Get__SystemInt32__SystemObject",
    "SystemObjectArray.__Set__SystemInt32_SystemObject__SystemVoid",
    "SystemArray.__get_Length__SystemInt32",
    "UnityEngineTransform.__get_position__UnityEngineVector3",
    "UnityEngineTransform.__set_position__UnityEngineVector3__SystemVoid",
    "UnityEngineGameObject.__get_transform__UnityEngineTransform",
    "UnityEngineGameObject.__SetActive__SystemBoolean__SystemVoid",
    "VRCSDKBaseNetworking.__get_LocalPlayer__VRCSDKBaseVRCPlayerApi",
    "VRCSDKBaseVRCPlayerApi.__get_displayName__SystemString",
    "NotAType.__Nothing__SystemVoid",
    "SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32__Extra",
    "not a signature",
};

const Gen = struct {
    a: std.mem.Allocator,
    src: *Src,
    /// Variables: name is `v{index}`.
    vars: std.ArrayList(struct { ty: []const u8, lit: []const u8, exported: bool }) = .empty,
    code: std.Io.Writer.Allocating,
    n_labels: u32,

    fn varOf(g: *Gen, ty: []const u8) !u32 {
        if (!g.src.chance(1, 8)) {
            var cands: [64]u32 = undefined;
            var n: usize = 0;
            for (g.vars.items, 0..) |v, i| if (std.mem.eql(u8, v.ty, ty) and n < cands.len) {
                cands[n] = @intCast(i);
                n += 1;
            };
            if (n != 0 and g.src.chance(3, 4)) return cands[@intCast(g.src.below(n))];
        }
        return g.newVar(ty);
    }

    fn newVar(g: *Gen, ty: []const u8) !u32 {
        const lits: []const []const u8 = for (var_types) |vt| {
            if (std.mem.eql(u8, vt.name, ty)) break vt.literals;
        } else &.{"null"};
        try g.vars.append(g.a, .{ .ty = ty, .lit = g.src.pick([]const u8, lits), .exported = g.src.chance(1, 8) });
        return @intCast(g.vars.items.len - 1);
    }

    fn anyVar(g: *Gen) !u32 {
        if (g.vars.items.len == 0 or g.src.chance(1, 6)) return g.newVar(g.src.pick(VarType, &var_types).name);
        return @intCast(g.src.below(g.vars.items.len));
    }

    fn operand(g: *Gen) ![]const u8 {
        return switch (g.src.below(20)) {
            0 => try std.fmt.allocPrint(g.a, "{d}", .{g.src.below(g.vars.items.len + 4)}),
            1 => "\"lit\"",
            2 => "undeclared",
            else => try std.fmt.allocPrint(g.a, "v{d}", .{try g.anyVar()}),
        };
    }

    fn label(g: *Gen) ![]const u8 {
        return switch (g.src.below(10)) {
            0 => "0xFFFFFFFC",
            1 => try std.fmt.allocPrint(g.a, "{d}", .{g.src.below(64) * 4}),
            2 => "nowhere",
            else => try std.fmt.allocPrint(g.a, "L{d}", .{g.src.below(g.n_labels)}),
        };
    }

    fn instr(g: *Gen) !void {
        const w = &g.code.writer;
        switch (g.src.below(24)) {
            0...3 => try w.print("    PUSH, {s}\n", .{try g.operand()}),
            4 => try w.writeAll("    POP\n"),
            5 => try w.writeAll("    NOP\n"),
            6, 7 => try w.print("    PUSH, {s}\n    PUSH, {s}\n    COPY\n", .{ try g.operand(), try g.operand() }),
            8 => try w.print("    JUMP, {s}\n", .{try g.label()}),
            9, 10 => try w.print("    PUSH, v{d}\n    JUMP_IF_FALSE, {s}\n", .{ try g.varOf("SystemBoolean"), try g.label() }),
            11 => try w.print("    JUMP_INDIRECT, {s}\n", .{try g.operand()}),
            12 => try w.print("    ANNOTATION, \"note\"\n", .{}),
            13 => {
                // An extern without regard to its arguments.
                const sig = g.src.pick([]const u8, &dynamic_externs);
                for (0..g.src.below(4)) |_| try w.print("    PUSH, {s}\n", .{try g.operand()});
                try w.print("    EXTERN, \"{s}\"\n", .{sig});
            },
            else => try g.typedCall(),
        }
    }

    /// An implemented or generic-model extern with arguments of the types
    /// its signature names (mostly).
    fn typedCall(g: *Gen) !void {
        const w = &g.code.writer;
        const implemented = udon.externs.implemented();
        const sig_text = if (g.src.chance(4, 5))
            implemented[@intCast(g.src.below(implemented.len))]
        else
            g.src.pick([]const u8, dynamic_externs[0..14]);
        const sig = udon.nodes.parseSignature(sig_text) orelse return;
        const impl = udon.externs.lookup(sig_text);
        const static_n = sig.staticParamCount();
        // Instance methods take `this` first.
        const n_args: u32 = if (impl) |i| i.argc else static_n;
        if (n_args > static_n) try w.print("    PUSH, v{d}\n", .{try g.varOf(sig.type_name)});
        for (sig.args()) |arg| try w.print("    PUSH, v{d}\n", .{try g.varOf(arg.type_name)});
        if (sig.returnsValue()) try w.print("    PUSH, v{d}\n", .{try g.varOf(sig.ret)});
        try w.print("    EXTERN, \"{s}\"\n", .{sig_text});
    }

    fn program(g: *Gen) ![]const u8 {
        g.n_labels = @intCast(g.src.range(u32, 1, 6));
        const events = [_][]const u8{ "_start", "_update", "_interact", "Custom" };
        var placed: u32 = 0;
        const n = g.src.range(u32, 1, 40);
        for (0..n) |i| {
            if (placed < g.n_labels and (g.src.chance(1, 6) or i + g.n_labels >= n + placed)) {
                const ev = if (placed < events.len) events[placed] else "";
                if (ev.len != 0) try g.code.writer.print("    .export {s}\n  {s}:\n", .{ ev, ev });
                try g.code.writer.print("  L{d}:\n", .{placed});
                placed += 1;
            }
            try g.instr();
        }
        while (placed < g.n_labels) : (placed += 1) try g.code.writer.print("  L{d}:\n", .{placed});
        try g.code.writer.writeAll("    JUMP, 0xFFFFFFFC\n");

        var out: std.Io.Writer.Allocating = .init(g.a);
        const w = &out.writer;
        try w.writeAll(".data_start\n");
        for (g.vars.items, 0..) |v, i| {
            if (v.exported) try w.print("    .export v{d}\n", .{i});
            if (g.src.chance(1, 16)) try w.print("    .sync v{d}, {s}\n", .{ i, g.src.pick([]const u8, &.{ "none", "linear", "smooth" }) });
            try w.print("    v{d}: %{s}, {s}\n", .{ i, v.ty, v.lit });
        }
        try w.writeAll(".data_end\n.code_start\n");
        try w.writeAll(g.code.written());
        try w.writeAll(".code_end\n");
        return out.written();
    }
};

fn generatedOne(src: *Src) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g: Gen = .{ .a = a, .src = src, .code = .init(a), .n_labels = 1 };
    const text = try g.program();
    exercise(text) catch |e| {
        std.debug.print("program:\n{s}\n", .{text});
        return e;
    };
}

test "fuzz: generated Udon programs through the checker and the emulator" {
    try harness.run(generatedOne, &.{}, harness.iterations(100));
}
