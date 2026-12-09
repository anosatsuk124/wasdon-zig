//! Translator tests: build a WASM module in memory, translate it, check the
//! result against the Udon Assembly rules, execute it in the emulator, and
//! compare with WebAssembly semantics computed here.
//!
//! Numeric instructions are tested differentially: each one is evaluated on
//! a grid of edge-case operands, with the operands supplied three ways
//! (globals, constants, locals) because each reaches a different lowering
//! path (shared slots, constant folding, in-place local updates).

const std = @import("std");
const wasm = @import("wasm");
const udon = @import("udon");
const translate_ = @import("translate.zig");

const testing = std.testing;
const I = wasm.Instruction;
const ValType = wasm.types.ValType;
const FuncType = wasm.types.FuncType;
const Vm = udon.vm.Vm;
const Value = udon.vm.Value;

// ----------------------------------------------------------------------
//  Harness
// ----------------------------------------------------------------------

pub const Program = struct {
    arena: std.heap.ArenaAllocator,
    text: []const u8,
    prog: *udon.program.Program,
    vm: *Vm,

    pub fn deinit(self: *Program) void {
        self.vm.deinit();
        self.prog.deinit();
        self.arena.deinit();
    }

    pub fn global(self: *Program, name: []const u8) Value {
        return self.vm.getVar(name) orelse std.debug.panic("no Udon variable {s}", .{name});
    }
};

/// Ways to translate recursion, which every test of it goes through: frames
/// saved at every level; three levels with slots of their own and frames
/// below them; and the default.
const unroll_depths = [_]u32{ 0, 3, 64 };

fn unrolled(depth: u32) wasm.UdonMeta {
    return .{ .version = 1, .options = .{ .recursion_unroll = depth } };
}

/// Translate, check and load a module. Any checker finding fails the test.
pub fn load(mod: wasm.Module, meta: ?wasm.UdonMeta) !Program {
    return loadWith(mod, meta, .{});
}

/// Exercise an inspected module through the same checker and VM as the
/// lowering tests.
pub fn expectRunGlobal(mod: wasm.Module, name: []const u8, expected: Value) !void {
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expect(try p.vm.runEvent("run"));
    try testing.expectEqual(expected, p.global(name));
}

fn loadWith(mod: wasm.Module, meta: ?wasm.UdonMeta, disable: translate_.Disable) !Program {
    return loadOptions(mod, meta, .{ .disable = disable });
}

fn loadOptions(mod: wasm.Module, meta: ?wasm.UdonMeta, opts: translate_.Options) !Program {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var diag: translate_.Diagnostics = .init(a);
    var out: std.Io.Writer.Allocating = .init(a);
    var options = opts;
    options.diagnostics = &diag;
    _ = translate_.translate(testing.allocator, mod, meta, &out.writer, options) catch |e| {
        std.debug.print("translation failed: {t}: {s}\n", .{ e, diag.message });
        return e;
    };
    const text = out.written();
    const prog = try a.create(udon.program.Program);
    prog.* = try udon.program.parse(testing.allocator, text, null);
    errdefer prog.deinit();
    var report = try udon.check.check(testing.allocator, prog);
    defer report.deinit();
    if (!report.ok()) {
        for (report.errors[0..@min(report.errors.len, 10)]) |e| std.debug.print("check: line {d}: {s}\n", .{ e.line, e.message });
        std.debug.print("{s}\n", .{text[0..@min(text.len, 6000)]});
        return error.TestUnexpectedResult;
    }
    const vm = try Vm.init(testing.allocator, prog, .{ .max_steps = 50_000_000 });
    return .{ .arena = arena, .text = text, .prog = prog, .vm = vm };
}

fn bitsOf(v: Value) u64 {
    return switch (v) {
        .int32 => |x| @as(u32, @bitCast(x)),
        .int64 => |x| @bitCast(x),
        .single => |x| @as(u32, @bitCast(x)),
        .double => |x| @bitCast(x),
        .boolean => |x| @intFromBool(x),
        else => std.debug.panic("unexpected value type {s}", .{v.typeName()}),
    };
}

fn valueOf(ty: ValType, bits: u64) Value {
    return switch (ty) {
        .funcref, .externref => unreachable,
        .v128 => unreachable,
        .i32 => .{ .int32 = @bitCast(@as(u32, @truncate(bits))) },
        .i64 => .{ .int64 = @bitCast(bits) },
        .f32 => .{ .single = @bitCast(@as(u32, @truncate(bits))) },
        .f64 => .{ .double = @bitCast(bits) },
        .exnref, .exnref_nonnull => .null_,
    };
}

fn constOf(ty: ValType, bits: u64) I {
    return switch (ty) {
        .funcref, .externref => unreachable,
        .v128 => .{ .simd = .{ .op = .v128_const, .bytes = @bitCast([2]u64{ bits, 0 }) } },
        .i32 => .{ .i32_const = @bitCast(@as(u32, @truncate(bits))) },
        .i64 => .{ .i64_const = @bitCast(bits) },
        .f32 => .{ .f32_const = @bitCast(@as(u32, @truncate(bits))) },
        .f64 => .{ .f64_const = @bitCast(bits) },
        .exnref, .exnref_nonnull => .{ .ref_null = .exnref },
    };
}

const void_type: FuncType = .{ .params = &.{}, .results = &.{} };

/// A module with one exported nullary function `run` and mutable exported
/// globals `g0…`, one per entry of `globals`.
fn simpleModule(a: std.mem.Allocator, globals: []const ValType, locals: []const wasm.module.LocalGroup, body: []const I) !wasm.Module {
    const gs = try a.alloc(wasm.module.Global, globals.len);
    const exports = try a.alloc(wasm.module.Export, globals.len + 1);
    for (globals, 0..) |ty, i| {
        const init = try a.alloc(I, 1);
        init[0] = constOf(ty, 0);
        gs[i] = .{ .ty = .{ .valtype = ty, .mut = .mutable }, .init = init };
        exports[i] = .{ .name = try std.fmt.allocPrint(a, "g{d}", .{i}), .desc = .{ .global = @intCast(i) } };
    }
    exports[globals.len] = .{ .name = "run", .desc = .{ .func = 0 } };
    const types = try a.dupe(FuncType, &.{void_type});
    const funcs = try a.dupe(u32, &.{0});
    const codes = try a.dupe(wasm.module.Code, &.{.{ .locals = locals, .body = body }});
    const mems = try a.dupe(wasm.types.MemType, &.{.{ .min = 1, .max = 4 }});
    return .{ .types_ = types, .funcs = funcs, .codes = codes, .globals = gs, .exports = exports, .memories = mems };
}

// ----------------------------------------------------------------------
//  Reference semantics
// ----------------------------------------------------------------------

/// How a reference result is to be compared.
const Expect = union(enum) {
    value: u64,
    /// WASM traps; the Udon program must fault.
    trap,
    /// Behaviour the translator documents as differing from WASM
    /// (`docs/spec_numeric_conversion.md` §4); not compared.
    unspecified,
};

fn val(x: anytype) Expect {
    const T = @TypeOf(x);
    return .{ .value = switch (T) {
        bool => @intFromBool(x),
        i32 => @as(u32, @bitCast(x)),
        u32 => x,
        i64 => @bitCast(x),
        u64 => x,
        f32 => @as(u32, @bitCast(x)),
        f64 => @bitCast(x),
        else => @compileError("unsupported " ++ @typeName(T)),
    } };
}

fn intBinary(comptime T: type, op: []const u8, a: T, b: T) Expect {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const S = std.math.Log2Int(T);
    const ua: U = @bitCast(a);
    const ub: U = @bitCast(b);
    const sh: S = @truncate(ub);
    const eql = std.mem.eql;
    if (eql(u8, op, "add")) return val(a +% b);
    if (eql(u8, op, "sub")) return val(a -% b);
    if (eql(u8, op, "mul")) return val(a *% b);
    if (eql(u8, op, "and")) return val(a & b);
    if (eql(u8, op, "or")) return val(a | b);
    if (eql(u8, op, "xor")) return val(a ^ b);
    if (eql(u8, op, "shl")) return val(a << sh);
    if (eql(u8, op, "shr_s")) return val(a >> sh);
    if (eql(u8, op, "shr_u")) return val(ua >> sh);
    if (eql(u8, op, "rotl")) return val(std.math.rotl(U, ua, sh));
    if (eql(u8, op, "rotr")) return val(std.math.rotr(U, ua, sh));
    if (eql(u8, op, "div_s")) return if (b == 0 or (a == std.math.minInt(T) and b == -1)) .trap else val(@divTrunc(a, b));
    if (eql(u8, op, "div_u")) return if (b == 0) .trap else val(ua / ub);
    if (eql(u8, op, "rem_s")) return if (b == 0) .trap else if (b == -1) val(@as(T, 0)) else val(@rem(a, b));
    if (eql(u8, op, "rem_u")) return if (b == 0) .trap else val(ua % ub);
    if (eql(u8, op, "eq")) return val(a == b);
    if (eql(u8, op, "ne")) return val(a != b);
    if (eql(u8, op, "lt_s")) return val(a < b);
    if (eql(u8, op, "le_s")) return val(a <= b);
    if (eql(u8, op, "gt_s")) return val(a > b);
    if (eql(u8, op, "ge_s")) return val(a >= b);
    if (eql(u8, op, "lt_u")) return val(ua < ub);
    if (eql(u8, op, "le_u")) return val(ua <= ub);
    if (eql(u8, op, "gt_u")) return val(ua > ub);
    if (eql(u8, op, "ge_u")) return val(ua >= ub);
    unreachable;
}

fn intUnary(comptime T: type, op: []const u8, a: T) Expect {
    const eql = std.mem.eql;
    if (eql(u8, op, "eqz")) return val(a == 0);
    const r: T = if (eql(u8, op, "clz")) @clz(a) else if (eql(u8, op, "ctz")) @ctz(a) else if (eql(u8, op, "popcnt")) @popCount(a) else unreachable;
    return val(r);
}

fn nearest(comptime T: type, x: T) T {
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5) return 2.0 * @round(x / 2.0);
    return r;
}

fn floatBinary(comptime T: type, op: []const u8, a: T, b: T) Expect {
    const eql = std.mem.eql;
    if (eql(u8, op, "add")) return val(a + b);
    if (eql(u8, op, "sub")) return val(a - b);
    if (eql(u8, op, "mul")) return val(a * b);
    if (eql(u8, op, "div")) return val(a / b);
    if (eql(u8, op, "min") or eql(u8, op, "max")) {
        if (std.math.isNan(a) or std.math.isNan(b)) return val(std.math.nan(T));
        // The sign of a zero result follows .NET, not WASM.
        if (a == 0 and b == 0) return .unspecified;
        return val(if (eql(u8, op, "min")) @min(a, b) else @max(a, b));
    }
    if (eql(u8, op, "copysign")) return val(std.math.copysign(a, b));
    if (eql(u8, op, "eq")) return val(a == b);
    if (eql(u8, op, "ne")) return val(a != b);
    if (eql(u8, op, "lt")) return val(a < b);
    if (eql(u8, op, "le")) return val(a <= b);
    if (eql(u8, op, "gt")) return val(a > b);
    if (eql(u8, op, "ge")) return val(a >= b);
    unreachable;
}

fn floatUnary(comptime T: type, op: []const u8, a: T) Expect {
    const eql = std.mem.eql;
    if (eql(u8, op, "abs")) return val(@abs(a));
    if (eql(u8, op, "neg")) return val(-a);
    if (eql(u8, op, "ceil")) return val(@ceil(a));
    if (eql(u8, op, "floor")) return val(@floor(a));
    if (eql(u8, op, "trunc")) return val(@trunc(a));
    if (eql(u8, op, "nearest")) return val(nearest(T, a));
    if (eql(u8, op, "sqrt")) return val(@sqrt(a));
    unreachable;
}

/// `iNN.trunc_fMM_{s,u}`: trap outside the open interval the result fits.
fn truncate(comptime To: type, comptime signed: bool, x: f64, saturating: bool) Expect {
    const Target = if (signed) To else std.meta.Int(.unsigned, @bitSizeOf(To));
    const lo: f64 = @floatFromInt(std.math.minInt(Target));
    const hi: f64 = std.math.ldexp(@as(f64, 1), @bitSizeOf(To) - @as(i32, @intFromBool(signed)));
    if (std.math.isNan(x)) return if (saturating) val(@as(To, 0)) else .trap;
    const t = @trunc(x);
    if (t < lo or t >= hi) {
        if (!saturating) {
            // Unsigned conversions are lowered through the signed 64-bit
            // one and accept some out-of-range inputs.
            return if (signed) .trap else .unspecified;
        }
        const clamped: Target = if (t < lo) std.math.minInt(Target) else std.math.maxInt(Target);
        return val(@as(To, @bitCast(clamped)));
    }
    return val(@as(To, @bitCast(@as(Target, @intFromFloat(t)))));
}

// ----------------------------------------------------------------------
//  Operand grids
// ----------------------------------------------------------------------

const i32_values = [_]i32{ 0, 1, -1, 2, 7, 31, 32, 33, 100, -100, 0xFF, 0x10000, 0x55555555, std.math.maxInt(i32), std.math.minInt(i32), std.math.minInt(i32) + 1 };
const i64_values = [_]i64{ 0, 1, -1, 2, 63, 64, 65, 1000, -1000, 0xFFFF_FFFF, 0x1_0000_0000, 0x5555_5555_5555_5555, std.math.maxInt(i64), std.math.minInt(i64), std.math.minInt(i64) + 1, -0x1_0000_0000 };
const f32_values = [_]f32{ 0, -0.0, 1, -1, 0.5, 1.5, 2.5, -2.5, 3.7, -3.7, 1e10, -1e10, 16777216, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) };
const f64_values = [_]f64{ 0, -0.0, 1, -1, 0.5, 1.5, 2.5, -2.5, 3.7, -3.7, 1e300, -1e300, 2147483647.5, 4294967296.0, -2147483649.0, 9223372036854775808.0, -9223372036854775809.0, 18446744073709551616.0, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) };

fn bitsList(comptime T: type, comptime values: []const T) [values.len]u64 {
    var out: [values.len]u64 = undefined;
    for (values, 0..) |x, i| out[i] = val(x).value;
    return out;
}

fn grid(ty: ValType) []const u64 {
    const lists = struct {
        const i32_ = bitsList(i32, &i32_values);
        const i64_ = bitsList(i64, &i64_values);
        const f32_ = bitsList(f32, &f32_values);
        const f64_ = bitsList(f64, &f64_values);
    };
    return switch (ty) {
        .funcref, .externref => unreachable,
        .v128 => unreachable,
        .i32 => &lists.i32_,
        .i64 => &lists.i64_,
        .f32 => &lists.f32_,
        .f64 => &lists.f64_,
        .exnref, .exnref_nonnull => unreachable,
    };
}

fn isNanBits(ty: ValType, bits: u64) bool {
    return switch (ty) {
        .f32 => std.math.isNan(@as(f32, @bitCast(@as(u32, @truncate(bits))))),
        .f64 => std.math.isNan(@as(f64, @bitCast(bits))),
        else => false,
    };
}

// ----------------------------------------------------------------------
//  Differential driver
// ----------------------------------------------------------------------

const Form = enum {
    globals,
    constant_rhs,
    locals,
    /// Operands are unsigned bytes read from memory (i32 only): the
    /// lowering applies byte operators to them.
    bytes,
    /// The same, with a constant right operand.
    byte_constant_rhs,
};

/// Operand values for the byte forms.
const byte_values = [_]u64{ 0, 1, 2, 7, 31, 32, 33, 127, 128, 200, 255 };

const Case = struct {
    name: []const u8,
    op: I,
    in: []const ValType,
    out: ValType,
    reference: *const fn (args: []const u64) Expect,
};

/// The module for one case and operand form. With `.constant_rhs` the last
/// operand is the constant `rhs`; otherwise every operand comes from a
/// global, so one module serves the whole grid.
fn caseModule(a: std.mem.Allocator, c: Case, form: Form, rhs: u64) !wasm.Module {
    // Globals: one per operand, then the result.
    var global_types: std.ArrayList(ValType) = .empty;
    try global_types.appendSlice(a, c.in);
    try global_types.append(a, c.out);

    var body: std.ArrayList(I) = .empty;
    var locals: std.ArrayList(wasm.module.LocalGroup) = .empty;
    switch (form) {
        .globals => for (c.in, 0..) |_, i| try body.append(a, .{ .global_get = @intCast(i) }),
        .constant_rhs => for (c.in, 0..) |ty, i| {
            const last = i + 1 == c.in.len;
            try body.append(a, if (last) constOf(ty, rhs) else .{ .global_get = @intCast(i) });
        },
        .locals => {
            for (c.in, 0..) |ty, i| {
                try locals.append(a, .{ .count = 1, .ty = ty });
                try body.append(a, .{ .global_get = @intCast(i) });
                try body.append(a, .{ .local_set = @intCast(i) });
            }
            for (c.in, 0..) |_, i| try body.append(a, .{ .local_get = @intCast(i) });
        },
        .bytes, .byte_constant_rhs => {
            const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
            // Put each operand in memory first: 0x55 guard bytes around
            // them would show a load of the wrong width.
            try body.appendSlice(a, &.{ .{ .i32_const = 16 }, .{ .i32_const = 0x55555555 }, .{ .i32_store = m0 } });
            for (c.in, 0..) |_, i| try body.appendSlice(a, &.{ .{ .i32_const = @intCast(17 + i) }, .{ .global_get = @intCast(i) }, .{ .i32_store8 = m0 } });
            for (c.in, 0..) |ty, i| {
                const constant = form == .byte_constant_rhs and i + 1 == c.in.len;
                if (constant) {
                    try body.append(a, constOf(ty, rhs));
                } else try body.appendSlice(a, &.{ .{ .i32_const = @intCast(17 + i) }, .{ .i32_load8_u = m0 } });
            }
        },
    }
    try body.append(a, c.op);
    // Write the result back over the first operand's local when the types
    // allow, exercising in-place updates.
    if (form == .locals and c.in[0] == c.out) try body.append(a, .{ .local_tee = 0 });
    try body.append(a, .{ .global_set = @intCast(c.in.len) });
    return simpleModule(a, global_types.items, locals.items, body.items);
}

fn describe(c: Case, form: Form, args: []const u64) void {
    std.debug.print("  {s} [{t}] args:", .{ c.name, form });
    for (args) |x| std.debug.print(" 0x{x}", .{x});
    std.debug.print("\n", .{});
}

/// Evaluate the case on `args` in an already loaded program and compare
/// with the reference. Returns false if the program faulted (and so must be
/// reloaded before its next use).
fn evalCase(p: *Program, c: Case, form: Form, args: []const u64) !bool {
    const names = [_][]const u8{ "__G__g0", "__G__g1", "__G__g2" };
    for (c.in, 0..) |ty, i| try testing.expect(p.vm.setVar(names[i], valueOf(ty, args[i])));
    const want = c.reference(args);
    const outcome = p.vm.runEvent("run");
    const result_name = names[c.in.len];
    switch (want) {
        .unspecified => {},
        .trap => if (outcome) |_| {
            describe(c, form, args);
            std.debug.print("  expected a trap, got 0x{x}\n", .{bitsOf(p.global(result_name))});
            return error.TestUnexpectedResult;
        } else |_| {},
        .value => |expected| {
            _ = outcome catch |e| {
                describe(c, form, args);
                std.debug.print("  expected 0x{x}, faulted: {t}: {s}\n", .{ expected, e, if (p.vm.fault) |f| f.message else "" });
                return error.TestUnexpectedResult;
            };
            const got = bitsOf(p.global(result_name));
            const both_nan = isNanBits(c.out, expected) and isNanBits(c.out, got);
            if (got != expected and !both_nan) {
                describe(c, form, args);
                std.debug.print("  expected 0x{x}, got 0x{x}\n", .{ expected, got });
                return error.TestUnexpectedResult;
            }
        },
    }
    return !p.vm.halted;
}

/// Run the case over `lhs × rhs` in one program, reloading only after a
/// fault (a halted behaviour runs nothing further).
fn runForm(c: Case, form: Form, lhs: []const u64, rhs: []const u64) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // The constant operand is the last one: the right operand of a binary
    // instruction, the only operand of a unary one.
    const mod = try caseModule(arena.allocator(), c, form, if (c.in.len == 2) rhs[0] else lhs[0]);
    var p = try load(mod, null);
    defer p.deinit();
    for (lhs) |x| for (rhs) |y| {
        const args = [2]u64{ x, y };
        if (!try evalCase(&p, c, form, args[0..c.in.len])) {
            p.deinit();
            p = try load(mod, null);
        }
    };
}

fn runGrid(c: Case) !void {
    const g0 = grid(c.in[0]);
    const g1: []const u64 = if (c.in.len == 2) grid(c.in[1]) else &.{0};
    try runForm(c, .globals, g0, g1);
    try runForm(c, .locals, g0, g1);
    // A constant right operand is part of the module: one module per value.
    if (c.in.len == 2) {
        for (g1) |y| try runForm(c, .constant_rhs, g0, &.{y});
    } else for (g0) |x| try runForm(c, .constant_rhs, &.{x}, &.{0});

    if (c.in[0] != .i32) return;
    try runForm(c, .bytes, &byte_values, if (c.in.len == 2) &byte_values else &.{0});
    // A constant that fits a byte takes the byte operator; a larger one
    // must not.
    if (c.in.len == 2) for ([_]u64{ 0, 1, 24, 31, 200, 255, 256, 0xFFFF_FFFF }) |y| try runForm(c, .byte_constant_rhs, &byte_values, &.{y});
}

// Reference adapters, generated per instruction name.

fn asInt(comptime T: type, bits: u64) T {
    return @bitCast(@as(std.meta.Int(.unsigned, @bitSizeOf(T)), @truncate(bits)));
}

fn asFloat(comptime T: type, bits: u64) T {
    return @bitCast(@as(std.meta.Int(.unsigned, @bitSizeOf(T)), @truncate(bits)));
}

fn IntRef(comptime T: type, comptime op: []const u8, comptime arity: usize) type {
    return struct {
        fn f(args: []const u64) Expect {
            return if (arity == 2) intBinary(T, op, asInt(T, args[0]), asInt(T, args[1])) else intUnary(T, op, asInt(T, args[0]));
        }
    };
}

fn FloatRef(comptime T: type, comptime op: []const u8, comptime arity: usize) type {
    return struct {
        fn f(args: []const u64) Expect {
            return if (arity == 2) floatBinary(T, op, asFloat(T, args[0]), asFloat(T, args[1])) else floatUnary(T, op, asFloat(T, args[0]));
        }
    };
}

fn instr(comptime tag: []const u8) I {
    return @unionInit(I, tag, {});
}

test "integer instructions match WebAssembly semantics" {
    const binary = [_][]const u8{ "add", "sub", "mul", "div_s", "div_u", "rem_s", "rem_u", "and", "or", "xor", "shl", "shr_s", "shr_u", "rotl", "rotr" };
    const compare = [_][]const u8{ "eq", "ne", "lt_s", "lt_u", "gt_s", "gt_u", "le_s", "le_u", "ge_s", "ge_u" };
    const unary = [_][]const u8{ "clz", "ctz", "popcnt" };
    inline for (.{ .{ i32, ValType.i32, "i32_" }, .{ i64, ValType.i64, "i64_" } }) |t| {
        const T = t[0];
        const ty = t[1];
        inline for (binary) |op| try runGrid(.{ .name = t[2] ++ op, .op = instr(t[2] ++ op), .in = &.{ ty, ty }, .out = ty, .reference = IntRef(T, op, 2).f });
        inline for (compare) |op| try runGrid(.{ .name = t[2] ++ op, .op = instr(t[2] ++ op), .in = &.{ ty, ty }, .out = .i32, .reference = IntRef(T, op, 2).f });
        inline for (unary) |op| try runGrid(.{ .name = t[2] ++ op, .op = instr(t[2] ++ op), .in = &.{ty}, .out = ty, .reference = IntRef(T, op, 1).f });
        try runGrid(.{ .name = t[2] ++ "eqz", .op = instr(t[2] ++ "eqz"), .in = &.{ty}, .out = .i32, .reference = IntRef(T, "eqz", 1).f });
    }
}

test "float instructions match WebAssembly semantics" {
    const binary = [_][]const u8{ "add", "sub", "mul", "div", "min", "max", "copysign" };
    const compare = [_][]const u8{ "eq", "ne", "lt", "gt", "le", "ge" };
    const unary = [_][]const u8{ "abs", "neg", "ceil", "floor", "trunc", "nearest", "sqrt" };
    inline for (.{ .{ f32, ValType.f32, "f32_" }, .{ f64, ValType.f64, "f64_" } }) |t| {
        const T = t[0];
        const ty = t[1];
        inline for (binary) |op| try runGrid(.{ .name = t[2] ++ op, .op = instr(t[2] ++ op), .in = &.{ ty, ty }, .out = ty, .reference = FloatRef(T, op, 2).f });
        inline for (compare) |op| try runGrid(.{ .name = t[2] ++ op, .op = instr(t[2] ++ op), .in = &.{ ty, ty }, .out = .i32, .reference = FloatRef(T, op, 2).f });
        inline for (unary) |op| try runGrid(.{ .name = t[2] ++ op, .op = instr(t[2] ++ op), .in = &.{ty}, .out = ty, .reference = FloatRef(T, op, 1).f });
    }
}

const conversions = struct {
    fn wrap(a: []const u64) Expect {
        return val(@as(u32, @truncate(a[0])));
    }
    fn extendS(a: []const u64) Expect {
        return val(@as(i64, asInt(i32, a[0])));
    }
    fn extendU(a: []const u64) Expect {
        return val(@as(u64, @as(u32, @truncate(a[0]))));
    }
    fn Trunc(comptime To: type, comptime From: type, comptime signed: bool, comptime saturating: bool) type {
        return struct {
            fn f(a: []const u64) Expect {
                return truncate(To, signed, asFloat(From, a[0]), saturating);
            }
        };
    }
    fn Convert(comptime To: type, comptime From: type, comptime signed: bool) type {
        return struct {
            fn f(a: []const u64) Expect {
                const x = asInt(From, a[0]);
                if (signed) return val(@as(To, @floatFromInt(x)));
                const U = std.meta.Int(.unsigned, @bitSizeOf(From));
                return val(@as(To, @floatFromInt(@as(U, @bitCast(x)))));
            }
        };
    }
    fn demote(a: []const u64) Expect {
        return val(@as(f32, @floatCast(asFloat(f64, a[0]))));
    }
    fn promote(a: []const u64) Expect {
        return val(@as(f64, asFloat(f32, a[0])));
    }
    fn same(a: []const u64) Expect {
        return .{ .value = a[0] };
    }
    fn SignExtend(comptime T: type, comptime Narrow: type) type {
        return struct {
            fn f(a: []const u64) Expect {
                return val(@as(T, @as(Narrow, @truncate(asInt(T, a[0])))));
            }
        };
    }
};

test "conversion instructions match WebAssembly semantics" {
    const C = conversions;
    const cases = [_]Case{
        .{ .name = "i32.wrap_i64", .op = .i32_wrap_i64, .in = &.{.i64}, .out = .i32, .reference = C.wrap },
        .{ .name = "i64.extend_i32_s", .op = .i64_extend_i32_s, .in = &.{.i32}, .out = .i64, .reference = C.extendS },
        .{ .name = "i64.extend_i32_u", .op = .i64_extend_i32_u, .in = &.{.i32}, .out = .i64, .reference = C.extendU },
        .{ .name = "i32.trunc_f32_s", .op = .i32_trunc_f32_s, .in = &.{.f32}, .out = .i32, .reference = C.Trunc(i32, f32, true, false).f },
        .{ .name = "i32.trunc_f32_u", .op = .i32_trunc_f32_u, .in = &.{.f32}, .out = .i32, .reference = C.Trunc(i32, f32, false, false).f },
        .{ .name = "i32.trunc_f64_s", .op = .i32_trunc_f64_s, .in = &.{.f64}, .out = .i32, .reference = C.Trunc(i32, f64, true, false).f },
        .{ .name = "i32.trunc_f64_u", .op = .i32_trunc_f64_u, .in = &.{.f64}, .out = .i32, .reference = C.Trunc(i32, f64, false, false).f },
        .{ .name = "i64.trunc_f32_s", .op = .i64_trunc_f32_s, .in = &.{.f32}, .out = .i64, .reference = C.Trunc(i64, f32, true, false).f },
        .{ .name = "i64.trunc_f32_u", .op = .i64_trunc_f32_u, .in = &.{.f32}, .out = .i64, .reference = C.Trunc(i64, f32, false, false).f },
        .{ .name = "i64.trunc_f64_s", .op = .i64_trunc_f64_s, .in = &.{.f64}, .out = .i64, .reference = C.Trunc(i64, f64, true, false).f },
        .{ .name = "i64.trunc_f64_u", .op = .i64_trunc_f64_u, .in = &.{.f64}, .out = .i64, .reference = C.Trunc(i64, f64, false, false).f },
        .{ .name = "i32.trunc_sat_f32_s", .op = .i32_trunc_sat_f32_s, .in = &.{.f32}, .out = .i32, .reference = C.Trunc(i32, f32, true, true).f },
        .{ .name = "i32.trunc_sat_f32_u", .op = .i32_trunc_sat_f32_u, .in = &.{.f32}, .out = .i32, .reference = C.Trunc(i32, f32, false, true).f },
        .{ .name = "i32.trunc_sat_f64_s", .op = .i32_trunc_sat_f64_s, .in = &.{.f64}, .out = .i32, .reference = C.Trunc(i32, f64, true, true).f },
        .{ .name = "i32.trunc_sat_f64_u", .op = .i32_trunc_sat_f64_u, .in = &.{.f64}, .out = .i32, .reference = C.Trunc(i32, f64, false, true).f },
        .{ .name = "i64.trunc_sat_f32_s", .op = .i64_trunc_sat_f32_s, .in = &.{.f32}, .out = .i64, .reference = C.Trunc(i64, f32, true, true).f },
        .{ .name = "i64.trunc_sat_f32_u", .op = .i64_trunc_sat_f32_u, .in = &.{.f32}, .out = .i64, .reference = C.Trunc(i64, f32, false, true).f },
        .{ .name = "i64.trunc_sat_f64_s", .op = .i64_trunc_sat_f64_s, .in = &.{.f64}, .out = .i64, .reference = C.Trunc(i64, f64, true, true).f },
        .{ .name = "i64.trunc_sat_f64_u", .op = .i64_trunc_sat_f64_u, .in = &.{.f64}, .out = .i64, .reference = C.Trunc(i64, f64, false, true).f },
        .{ .name = "f32.convert_i32_s", .op = .f32_convert_i32_s, .in = &.{.i32}, .out = .f32, .reference = C.Convert(f32, i32, true).f },
        .{ .name = "f32.convert_i32_u", .op = .f32_convert_i32_u, .in = &.{.i32}, .out = .f32, .reference = C.Convert(f32, i32, false).f },
        .{ .name = "f32.convert_i64_s", .op = .f32_convert_i64_s, .in = &.{.i64}, .out = .f32, .reference = C.Convert(f32, i64, true).f },
        .{ .name = "f32.convert_i64_u", .op = .f32_convert_i64_u, .in = &.{.i64}, .out = .f32, .reference = C.Convert(f32, i64, false).f },
        .{ .name = "f64.convert_i32_s", .op = .f64_convert_i32_s, .in = &.{.i32}, .out = .f64, .reference = C.Convert(f64, i32, true).f },
        .{ .name = "f64.convert_i32_u", .op = .f64_convert_i32_u, .in = &.{.i32}, .out = .f64, .reference = C.Convert(f64, i32, false).f },
        .{ .name = "f64.convert_i64_s", .op = .f64_convert_i64_s, .in = &.{.i64}, .out = .f64, .reference = C.Convert(f64, i64, true).f },
        .{ .name = "f64.convert_i64_u", .op = .f64_convert_i64_u, .in = &.{.i64}, .out = .f64, .reference = C.Convert(f64, i64, false).f },
        .{ .name = "f32.demote_f64", .op = .f32_demote_f64, .in = &.{.f64}, .out = .f32, .reference = C.demote },
        .{ .name = "f64.promote_f32", .op = .f64_promote_f32, .in = &.{.f32}, .out = .f64, .reference = C.promote },
        .{ .name = "i32.reinterpret_f32", .op = .i32_reinterpret_f32, .in = &.{.f32}, .out = .i32, .reference = C.same },
        .{ .name = "i64.reinterpret_f64", .op = .i64_reinterpret_f64, .in = &.{.f64}, .out = .i64, .reference = C.same },
        .{ .name = "f32.reinterpret_i32", .op = .f32_reinterpret_i32, .in = &.{.i32}, .out = .f32, .reference = C.same },
        .{ .name = "f64.reinterpret_i64", .op = .f64_reinterpret_i64, .in = &.{.i64}, .out = .f64, .reference = C.same },
        .{ .name = "i32.extend8_s", .op = .i32_extend8_s, .in = &.{.i32}, .out = .i32, .reference = C.SignExtend(i32, i8).f },
        .{ .name = "i32.extend16_s", .op = .i32_extend16_s, .in = &.{.i32}, .out = .i32, .reference = C.SignExtend(i32, i16).f },
        .{ .name = "i64.extend8_s", .op = .i64_extend8_s, .in = &.{.i64}, .out = .i64, .reference = C.SignExtend(i64, i8).f },
        .{ .name = "i64.extend16_s", .op = .i64_extend16_s, .in = &.{.i64}, .out = .i64, .reference = C.SignExtend(i64, i16).f },
        .{ .name = "i64.extend32_s", .op = .i64_extend32_s, .in = &.{.i64}, .out = .i64, .reference = C.SignExtend(i64, i32).f },
    };
    for (cases) |c| try runGrid(c);
}

// ----------------------------------------------------------------------
//  Memory
// ----------------------------------------------------------------------

/// Run `body` in a module with one page of memory and i32 globals g0…g3;
/// g0 is the conventional result.
fn runBody(a: std.mem.Allocator, body: []const I, locals: []const wasm.module.LocalGroup) !Program {
    const mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, locals, body);
    var p = try load(mod, null);
    errdefer p.deinit();
    _ = try p.vm.runEvent("run");
    return p;
}

test "low-word arithmetic commutes with modular operations and keeps 64-bit shift counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]I{ .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_u, .i64_shr_s };
    const inputs = [_]i64{ 0, 1, -1, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, -0x8000_0001, std.math.minInt(i64), std.math.maxInt(i64) };
    for (cases) |op| for ([_]i64{ 0, 3, 31, 32, 33, 63, 65, 0x7fff_ffff }) |k| {
        const body = [_]I{ .{ .global_get = 0 }, .{ .i64_const = k }, op, .i32_wrap_i64, .{ .global_set = 2 } };
        var p = try load(try simpleModule(arena.allocator(), &.{ .i64, .i64, .i32 }, &.{}, &body), null);
        defer p.deinit();
        const count: u6 = @truncate(@as(u64, @bitCast(k)));
        for (inputs) |x| {
            const r = switch (op) {
                .i64_add => x +% k,
                .i64_sub => x -% k,
                .i64_mul => x *% k,
                .i64_and => x & k,
                .i64_or => x | k,
                .i64_xor => x ^ k,
                .i64_shl => x << count,
                .i64_shr_s => x >> count,
                .i64_shr_u => @as(i64, @bitCast(@as(u64, @bitCast(x)) >> count)),
                else => unreachable,
            };
            _ = p.vm.setVar("__G__g0", .{ .int64 = x });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = @truncate(r) }, p.global("__G__g2"));
        }
    };
}

test "target XOR hash yields every low word after shifting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{ .{ .global_get = 0 }, .i32_wrap_i64, .{ .global_set = 1 } };
    const mod = try simpleModule(arena.allocator(), &.{ .i64, .i32 }, &.{}, &body);
    var p = try loadOptions(mod, null, .{ .int64_xor_hash = true });
    defer p.deinit();
    try testing.expect(std.mem.indexOf(u8, p.text, "SystemInt64.__GetHashCode__SystemInt32") != null);
    for ([_]i64{ 0, 1, -1, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, -0x8000_0001, std.math.minInt(i64), std.math.maxInt(i64) }) |x| {
        _ = p.vm.setVar("__G__g0", .{ .int64 = x });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = @truncate(x) }, p.global("__G__g1"));
    }
    var prng = std.Random.DefaultPrng.init(12345);
    for (0..1024) |_| {
        const x = prng.random().int(i64);
        _ = p.vm.setVar("__G__g0", .{ .int64 = x });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = @truncate(x) }, p.global("__G__g1"));
    }
}

test "wrapped wide loads retain the original bounds at aligned and unaligned addresses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const body = [_]I{
        .{ .global_get = 0 }, .{ .i64_load = m }, .i32_wrap_i64, .{ .global_set = 1 },
    };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{}, &body);
    for ([_]i32{ 0, 1, 65527, 65528, 65529, 65532, 65535, -1 }) |addr| {
        var p = try load(mod, null);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = addr });
        if (addr >= 0 and addr <= 65528) {
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g1"));
        } else try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    }
}

test "narrow loads preserve sign and width and extensions cancel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const loads = [_]I{ .{ .i64_load8_s = m }, .{ .i64_load8_u = m }, .{ .i64_load16_s = m }, .{ .i64_load16_u = m }, .{ .i64_load32_s = m }, .{ .i64_load32_u = m }, .{ .i64_load = m } };
    const want = [_]i32{ -128, 128, -128, 65408, -128, -128, -128 };
    for (loads, want) |op, v| {
        var p = try runBody(arena.allocator(), &.{
            .{ .i32_const = 1 },  .{ .i64_const = -128 }, .{ .i64_store = m },
            .{ .i32_const = 1 },  op,                     .i32_wrap_i64,
            .{ .global_set = 2 },
        }, &.{});
        defer p.deinit();
        try testing.expectEqual(Value{ .int32 = v }, p.global("__G__g2"));
    }
    for ([_]I{ .i64_extend_i32_u, .i64_extend_i32_s }) |ext| {
        var p = try runBody(arena.allocator(), &.{
            .{ .global_get = 2 }, ext, .i32_wrap_i64, .{ .global_set = 3 },
        }, &.{});
        defer p.deinit();
        try testing.expect(std.mem.indexOf(u8, p.text, "SystemConvert.__ToInt64__SystemInt32") == null);
    }
}

test "range facts follow definitions and meet conservatively at joins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const locals = [_]wasm.module.LocalGroup{.{ .ty = .i64, .count = 1 }};
    const body = [_]I{
        .{ .global_get = 0 },                                                .{ .i64_const = 0x3fff_ffff }, .i64_and,             .{ .local_set = 0 },
        .{ .local_get = 0 },                                                 .i32_wrap_i64,                 .{ .global_set = 2 }, .{ .global_get = 3 },
        ifElse(null, &.{ .{ .global_get = 0 }, .{ .local_set = 0 } }, null), .{ .local_get = 0 },           .i32_wrap_i64,        .{ .global_set = 2 },
    };
    var p = try load(try simpleModule(arena.allocator(), &.{ .i64, .i64, .i32, .i32 }, &locals, &body), null);
    defer p.deinit();
    for ([_]i32{ 0, 1 }) |branch| {
        _ = p.vm.setVar("__G__g0", .{ .int64 = 0x1_8000_0001 });
        _ = p.vm.setVar("__G__g3", .{ .int32 = branch });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (branch == 0) 1 else -2147483647 }, p.global("__G__g2"));
    }
}

test "compound boolean expressions stay Boolean through equality, select and branches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]I{ .i32_and, .i32_or, .i32_xor }) |op| {
        const body = [_]I{
            .{ .i32_const = 0 },                                                                                            .{ .i32_const = 1 },
            .{ .global_get = 0 },                                                                                           .i32_eqz,
            .{ .global_get = 1 },                                                                                           .i32_eqz,
            op,                                                                                                             .{ .i32_const = 1 },
            .i32_ne,                                                                                                        .select,
            ifElse(null, &.{ .{ .i32_const = 7 }, .{ .global_set = 2 } }, &.{ .{ .i32_const = 3 }, .{ .global_set = 2 } }),
        };
        var p = try load(try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{}, &body), null);
        defer p.deinit();
        try testing.expect(std.mem.indexOf(u8, p.text, "SystemConvert.__ToInt32__SystemBoolean") == null);
        for ([_]i32{ -1, 0, 1 }) |x| for ([_]i32{ -3, 0, 4 }) |y| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = x });
            _ = p.vm.setVar("__G__g1", .{ .int32 = y });
            _ = try p.vm.runEvent("run");
            const test_value = switch (op) {
                .i32_and => x == 0 and y == 0,
                .i32_or => x == 0 or y == 0,
                else => (x == 0) != (y == 0),
            };
            try testing.expectEqual(Value{ .int32 = if (test_value) 7 else 3 }, p.global("__G__g2"));
        };
    }
}

test "modular add reassociation, low-byte stores and UInt16 truth tests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const body = [_]I{
        .{ .global_get = 0 }, .{ .i32_const = 0x7fff_ffff }, .i32_add,             .{ .i32_const = 3 },  .i32_add,                .{ .global_set = 1 },
        .{ .i32_const = 9 },  .{ .i64_const = 0x123400 },    .{ .i64_store8 = m }, .{ .i32_const = 10 }, .{ .i32_const = 0x101 }, .{ .i32_store8 = m },
        .{ .i32_const = 9 },  .{ .i32_load16_u = m },        .i32_eqz,             .{ .global_set = 2 },
    };
    var p = try loadWith(try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{}, &body), null, .{ .store_coalescing = true });
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = -2147483647 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g2"));
    try testing.expect(std.mem.indexOf(u8, p.text, "SystemByteArray.__Set__") != null);
    try testing.expect(std.mem.indexOf(u8, p.text, "SystemConvert.__ToBoolean__SystemUInt16") != null);
}

test "memory immediates use 33-bit addresses and unused or truncated reads still trap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 1 };
    const z = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const big = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0x8000_0000 };
    const bodies = [_][]const I{
        &.{ .{ .i32_const = -1 }, .{ .i64_load = m }, .i32_wrap_i64, .{ .global_set = 1 } },
        &.{ .{ .i32_const = 0 }, .{ .i32_load8_u = big }, .drop },
        &.{ .{ .global_get = 0 }, .{ .i64_load = m }, .i32_wrap_i64, .{ .global_set = 1 } },
        &.{ .{ .global_get = 0 }, .{ .i32_const = 1 }, .{ .i32_store8 = m } },
        &.{ .{ .global_get = 0 }, .{ .i32_load8_u = m }, .drop },
        &.{ .{ .i32_const = 65532 }, .{ .i64_load = z }, .drop },
        &.{ .{ .i32_const = 3 }, .{ .i32_const = 65532 }, .{ .i64_load = z }, .{ .i64_store32 = z } },
        &.{ .{ .i32_const = 65532 }, .{ .i64_load = z }, .{ .i64_const = 5 }, .{ .i32_const = 0 }, .select, .drop },
        &.{.{ .block = .{ .bt = .empty, .body = &.{ .{ .i32_const = 65532 }, .{ .i64_load = z }, .{ .br = 0 } } } }},
    };
    for (bodies) |body| {
        var p = try load(try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{}, body), null);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    }
}

test "loads and stores of every width round-trip at unaligned addresses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 3 };
    const value: i64 = @bitCast(@as(u64, 0x8877_6655_F4E3_D2C1));

    const Width = struct { store: I, load_u: I, load_s: I, bits: u7 };
    const widths = [_]Width{
        .{ .store = .{ .i64_store8 = m }, .load_u = .{ .i64_load8_u = m }, .load_s = .{ .i64_load8_s = m }, .bits = 8 },
        .{ .store = .{ .i64_store16 = m }, .load_u = .{ .i64_load16_u = m }, .load_s = .{ .i64_load16_s = m }, .bits = 16 },
        .{ .store = .{ .i64_store32 = m }, .load_u = .{ .i64_load32_u = m }, .load_s = .{ .i64_load32_s = m }, .bits = 32 },
        .{ .store = .{ .i64_store = m }, .load_u = .{ .i64_load = m }, .load_s = .{ .i64_load = m }, .bits = 64 },
    };
    for (widths) |w| {
        // Dynamic value and address (from globals), unaligned (10 + 3).
        const body = [_]I{
            .{ .i64_const = value }, .{ .global_set = 0 },
            .{ .i32_const = 10 },    .{ .global_set = 2 },
            .{ .global_get = 2 },    .{ .global_get = 0 },
            w.store,                 .{ .global_get = 2 },
            w.load_u,                .{ .global_set = 0 },
            .{ .global_get = 2 },    w.load_s,
            .{ .global_set = 1 },
        };
        var p = try runBody(a, &body, &.{});
        defer p.deinit();
        const mask: u64 = if (w.bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(w.bits)) - 1;
        const raw: u64 = @as(u64, @bitCast(value)) & mask;
        try testing.expectEqual(raw, bitsOf(p.global("__G__g0")));
        const shift: u6 = @intCast(64 - @as(u8, w.bits));
        const sign_extended: i64 = @as(i64, @bitCast(raw << shift)) >> shift;
        try testing.expectEqual(@as(u64, @bitCast(sign_extended)), bitsOf(p.global("__G__g1")));
    }
}

test "i32 narrow loads, constant stores and float stores" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const m1 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 1 };
    const body = [_]I{
        // Constant address and value: both sides folded.
        .{ .i32_const = 101 },                               .{ .i32_const = @bitCast(@as(u32, 0xA1B2C3D4)) }, .{ .i32_store = m0 },
        // i32.load16_s / load8_u / load8_s read parts of it back.
        .{ .i32_const = 100 },                               .{ .i32_load16_s = m1 },                          .{ .global_set = 2 },
        .{ .i32_const = 103 },                               .{ .i32_load8_u = m1 },                           .{ .i32_const = 100 },
        .{ .i32_load8_s = .{ .@"align" = 0, .offset = 4 } }, .i32_add,                                         .{ .global_set = 3 },
        // f64 round trip through memory.
        .{ .i32_const = 200 },                               .{ .f64_const = -1234.5 },                        .{ .f64_store = m1 },
        .{ .i32_const = 201 },                               .{ .i64_load = m0 },                              .{ .global_set = 0 },
        // f32 store, read back as its bits.
        .{ .i32_const = 300 },                               .{ .f32_const = 0.1 },                            .{ .f32_store = m0 },
        .{ .i32_const = 300 },                               .{ .i32_load = m0 },                              .i64_extend_i32_u,
        .{ .global_set = 1 },
    };
    var p = try runBody(a, &body, &.{});
    defer p.deinit();
    try testing.expectEqual(Value{ .int32 = @as(i16, @bitCast(@as(u16, 0xC3D4))) }, p.global("__G__g2"));
    // 0xA1 unsigned + 0xA1 signed
    try testing.expectEqual(Value{ .int32 = 0xA1 + @as(i32, @as(i8, @bitCast(@as(u8, 0xA1)))) }, p.global("__G__g3"));
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, -1234.5))), bitsOf(p.global("__G__g0")));
    try testing.expectEqual(@as(u64, @as(u32, @bitCast(@as(f32, 0.1)))), bitsOf(p.global("__G__g1")));
}

test "a load reads memory as it was, whatever is stored before its value is used" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const m4 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    const body = [_]I{
        .{ .i32_const = 100 }, .{ .i32_const = 111 }, .{ .i32_store = m0 },
        .{ .i32_const = 104 }, .{ .i32_const = 333 }, .{ .i32_store = m0 },
        // Constant address: load [100], overwrite [100], then use the load.
        .{ .i32_const = 100 }, .{ .i32_load = m0 },   .{ .i32_const = 100 },
        .{ .i32_const = 222 }, .{ .i32_store = m0 },
        .{ .global_set = 2 }, // 111
        // Address in a local that moves on before the value is used.
        .{ .i32_const = 100 },
        .{ .local_set = 0 },
        .{ .local_get = 0 }, .{ .i32_load = m0 }, // 222
        .{ .local_get = 0 }, .{ .i32_const = 4 },
        .i32_add,            .{ .local_set = 0 },
        .{ .local_get = 0 }, .{ .i32_load = m0 }, // 333
        .i32_add,
        .{ .global_set = 3 }, // 555
        // A load, then a store through the same local to the same field,
        // then both values used: 333 and 7.
        .{ .local_get = 0 },
        .{ .i32_load = m0 },
        .{ .local_get = 0 },
        .{ .i32_const = 7 },
        .{ .i32_store = m0 },
        .{ .local_get = 0 },
        .{ .i32_load = m0 },
        .{ .i32_const = 1000 },
        .i32_mul,
        .i32_add,
        .i64_extend_i32_s,
        .{ .global_set = 0 }, // 333 + 7000
        // A load left pending across a call that writes the address.
        .{ .i32_const = 96 }, .{ .i32_load = m4 }, // [100] = 222
        .{ .call = 1 }, // stores 9 to [100]
        .{ .i32_const = 100 },   .{ .i32_load = m0 }, // 9
        .{ .i32_const = 10000 }, .i32_mul,
        .i32_add,                .i64_extend_i32_s,
        .{ .global_set = 1 }, // 222 + 90000
    };
    const callee = [_]I{ .{ .i32_const = 100 }, .{ .i32_const = 9 }, .{ .i32_store = m0 } };
    var mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &body);
    mod.funcs = try a.dupe(u32, &.{ 0, 0 });
    mod.codes = try a.dupe(wasm.module.Code, &.{ mod.codes[0], .{ .locals = &.{}, .body = &callee } });
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 111 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 555 }, p.global("__G__g3"));
    try testing.expectEqual(Value{ .int64 = 7333 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int64 = 90222 }, p.global("__G__g1"));
}

test "following a pointer through its own local: p = p.next; p.next" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 2, .offset = 0 };
    const m8 = wasm.instruction.MemArg{ .@"align" = 2, .offset = 8 };
    // Three nodes at 100, 200, 300, each with `next` at offset 8.
    const body = [_]I{
        .{ .i32_const = 108 }, .{ .i32_const = 200 }, .{ .i32_store = m0 },
        .{ .i32_const = 208 }, .{ .i32_const = 300 }, .{ .i32_store = m0 },
        .{ .i32_const = 308 }, .{ .i32_const = 777 }, .{ .i32_store = m0 },
        .{ .i32_const = 100 }, .{ .local_set = 0 },
        // p = p.next — the load is still pending when p is assigned.
          .{ .local_get = 0 },
        .{ .i32_load = m8 },   .{ .local_set = 0 },
        // q = p.next must use the new p.
          .{ .local_get = 0 },
        .{ .i32_load = m8 },   .{ .global_set = 2 },  .{ .local_get = 0 },
        .{ .i32_load = m8 },   .{ .local_tee = 0 },   .{ .i32_load = m8 },
        .{ .global_set = 3 },
    };
    var p = try runBody(a, &body, &.{.{ .count = 1, .ty = .i32 }});
    defer p.deinit();
    try testing.expectEqual(Value{ .int32 = 300 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 777 }, p.global("__G__g3"));
}

test "a loaded value stored straight back is a copy within memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const m1 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 1 };
    const Pair = struct { load: I, store: I, size: usize };
    const pairs = [_]Pair{
        .{ .load = .{ .i32_load = m1 }, .store = .{ .i32_store = m0 }, .size = 4 },
        .{ .load = .{ .i64_load = m1 }, .store = .{ .i64_store = m0 }, .size = 8 },
        .{ .load = .{ .f32_load = m1 }, .store = .{ .f32_store = m0 }, .size = 4 },
        .{ .load = .{ .f64_load = m1 }, .store = .{ .f64_store = m0 }, .size = 8 },
        .{ .load = .{ .i32_load8_u = m1 }, .store = .{ .i32_store8 = m0 }, .size = 1 },
        .{ .load = .{ .i32_load8_s = m1 }, .store = .{ .i32_store8 = m0 }, .size = 1 },
        .{ .load = .{ .i32_load16_u = m1 }, .store = .{ .i32_store16 = m0 }, .size = 2 },
        .{ .load = .{ .i32_load16_s = m1 }, .store = .{ .i32_store16 = m0 }, .size = 2 },
        .{ .load = .{ .i64_load32_u = m1 }, .store = .{ .i64_store32 = m0 }, .size = 4 },
        .{ .load = .{ .i64_load16_s = m1 }, .store = .{ .i64_store8 = m0 }, .size = 1 },
        // Wider load than store: the low bytes.
        .{ .load = .{ .i32_load = m1 }, .store = .{ .i32_store16 = m0 }, .size = 2 },
        .{ .load = .{ .i64_load = m1 }, .store = .{ .i64_store32 = m0 }, .size = 4 },
        // Narrower load than store: zero- or sign-extended, not a copy.
        .{ .load = .{ .i32_load8_u = m1 }, .store = .{ .i32_store = m0 }, .size = 0 },
    };
    for (pairs) |pair| {
        const body = [_]I{
            // Source bytes at 41..48 (address 40 + offset 1), all distinct
            // and with high bits set.
            .{ .i32_const = 41 }, .{ .i64_const = @bitCast(@as(u64, 0xF8E7_D6C5_B4A3_9281)) }, .{ .i64_store = m0 },
            // Destination 80..87 prefilled so untouched bytes show.
            .{ .i32_const = 80 }, .{ .i64_const = 0x1111_1111_1111_1111 },                     .{ .i64_store = m0 },
            // Destination address from a local, source from a global.
            .{ .i32_const = 80 }, .{ .local_set = 0 },                                         .{ .i32_const = 40 },
            .{ .global_set = 2 }, .{ .local_get = 0 },                                         .{ .global_get = 2 },
            pair.load,            pair.store,
                // And an overlapping copy within the source, constant addresses:
                // [43..] <- [41..].
                                                             .{ .i32_const = 43 },
            .{ .i32_const = 40 }, pair.load,                                                   pair.store,
            .{ .i32_const = 80 }, .{ .i64_load = m0 },                                         .{ .global_set = 0 },
            .{ .i32_const = 41 }, .{ .i64_load = m0 },                                         .{ .global_set = 1 },
        };
        var p = try runBody(a, &body, &.{.{ .count = 1, .ty = .i32 }});
        defer p.deinit();
        const src = [8]u8{ 0x81, 0x92, 0xA3, 0xB4, 0xC5, 0xD6, 0xE7, 0xF8 };
        var dst: [8]u8 = @splat(0x11);
        var after = src;
        if (pair.size == 0) {
            // i32.load8_u then i32.store: the byte, zero-extended.
            std.mem.writeInt(u32, dst[0..4], src[0], .little);
            std.mem.writeInt(u32, after[2..6], src[0], .little);
        } else {
            @memcpy(dst[0..pair.size], src[0..pair.size]);
            // The window read back is eight bytes; a long copy runs past it.
            const n = @min(pair.size, after.len - 2);
            @memcpy(after[2..][0..n], src[0..n]);
        }
        try testing.expectEqual(std.mem.readInt(u64, &dst, .little), bitsOf(p.global("__G__g0")));
        try testing.expectEqual(std.mem.readInt(u64, &after, .little), bitsOf(p.global("__G__g1")));
    }
}

test "a copy to a global address plus an offset keeps its source address" {
    // The load's address is a temporary the load frees when the copy takes
    // it; the store's address is a global, so adding the store's offset
    // needs a temporary of its own, which must not be that one. Fuzzing
    // found it with a hoisted loop invariant in place of the global
    // (docs/fuzzing.md).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const m15 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 15 };
    const body = [_]I{
        // Source bytes at 41..48.
        .{ .i32_const = 41 },
        .{ .i64_const = @bitCast(@as(u64, 0xF8E7_D6C5_B4A3_9281)) },
        .{ .i64_store = m0 },
        .{ .i32_const = 41 },
        .{ .local_set = 0 },
        // Destination 80 + 15.
        .{ .i32_const = 80 },
        .{ .global_set = 2 },
        .{ .global_get = 2 },
        // Source address computed into a temporary.
        .{ .local_get = 0 },
        .{ .i32_const = 0xFF },
        .i32_and,
        .{ .i64_load = m0 },
        .{ .i64_store = m15 },
        .{ .i32_const = 95 },
        .{ .i64_load = m0 },
        .{ .global_set = 0 },
    };
    var p = try runBody(a, &body, &.{.{ .count = 1, .ty = .i32 }});
    defer p.deinit();
    try testing.expectEqual(0xF8E7_D6C5_B4A3_9281, bitsOf(p.global("__G__g0")));
}

test "a byte in memory is tested without being loaded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const i32_block: wasm.types.BlockType = .{ .value = .i32 };
    for ([_]i32{ 0, 1, 0x80, 0xFF }) |byte| {
        const flag = [_]I{ .{ .i32_const = 50 }, .{ .i32_load8_u = m0 } };
        const body = [_]I{
            // Bytes around it are non-zero: a wider read would see them.
            .{ .i32_const = 48 }, .{ .i32_const = -1 },   .{ .i32_store = m0 },
            .{ .i32_const = 50 }, .{ .i32_const = byte }, .{ .i32_store8 = m0 },
        } ++ flag ++ [_]I{
            // if (byte) 10 else 20
            .{ .if_ = .{ .bt = i32_block, .then_body = &.{.{ .i32_const = 10 }}, .else_body = &.{.{ .i32_const = 20 }} } },
        } ++ flag ++ [_]I{
            // + (byte == 0 ? 1 : 2) via eqz and select
            .i32_eqz,
            .{ .if_ = .{ .bt = i32_block, .then_body = &.{.{ .i32_const = 1 }}, .else_body = &.{.{ .i32_const = 2 }} } },
            .i32_add,
            .{ .i32_const = 100 },
            .{ .i32_const = 200 },
        } ++ flag ++ [_]I{
            .select,                                                                                                                   .i32_add,
            // br_if on the byte and on its negation
            .{ .block = .{ .bt = .empty, .body = &(flag ++ [_]I{ .{ .br_if = 0 }, .{ .i32_const = 1000 }, .{ .global_set = 3 } }) } }, .{ .block = .{ .bt = .empty, .body = &(flag ++ [_]I{ .i32_eqz, .{ .br_if = 0 }, .{ .global_get = 3 }, .{ .i32_const = 5000 }, .i32_add, .{ .global_set = 3 } }) } },
            .{ .global_set = 2 },
        } ++ flag ++ [_]I{
            // The byte's value itself still loads correctly afterwards.
            .i64_extend_i32_u, .{ .global_set = 0 },
        };
        var p = try runBody(a, &body, &.{});
        defer p.deinit();
        const set = byte != 0;
        const expected: i32 = (if (set) @as(i32, 10) else 20) + (if (set) @as(i32, 2) else 1) + (if (set) @as(i32, 100) else 200);
        try testing.expectEqual(Value{ .int32 = expected }, p.global("__G__g2"));
        try testing.expectEqual(Value{ .int32 = if (set) 5000 else 1000 }, p.global("__G__g3"));
        try testing.expectEqual(Value{ .int64 = byte }, p.global("__G__g0"));
    }
}

test "passive data segments: memory.init copies, data.drop empties" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const body = [_]I{
        // memory[100..104] = segment 1 [2..6]
        .{ .i32_const = 100 }, .{ .i32_const = 2 },   .{ .i32_const = 4 },   .{ .memory_init = 1 },
        .{ .i32_const = 100 }, .{ .i32_load = m0 },   .{ .global_set = 2 },
        // The active segment was placed at startup; segment 1 was not.
         .{ .i32_const = 8 },
        .{ .i32_load = m0 },   .{ .global_set = 3 },
        // After data.drop a zero-length init still succeeds…
         .{ .data_drop = 1 },   .{ .i32_const = 200 },
        .{ .i32_const = 0 },   .{ .i32_const = 0 },   .{ .memory_init = 1 }, .{ .i64_const = 1 },
        .{ .global_set = 0 },
        // …and any other traps.
         .{ .i32_const = 200 }, .{ .i32_const = 0 },   .{ .i32_const = 1 },
        .{ .memory_init = 1 }, .{ .i64_const = 2 },   .{ .global_set = 0 },
    };
    var mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{}, &body);
    const offset = try a.dupe(I, &.{.{ .i32_const = 8 }});
    mod.datas = try a.dupe(wasm.module.Data, &.{
        .{ .memory_index = 0, .offset = offset, .init = "\x11\x22\x33\x44" },
        .{ .memory_index = 0, .offset = &.{}, .init = "abcdefgh", .passive = true },
    });
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(Value{ .int32 = std.mem.readInt(i32, "cdef", .little) }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 0x44332211 }, p.global("__G__g3"));
    try testing.expectEqual(Value{ .int64 = 1 }, p.global("__G__g0"));
}

test "memory.copy overlaps correctly; memory.fill; memory.size and grow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const body = [_]I{
        // bytes 0..8 = 01 02 … 08
        .{ .i32_const = 0 },   .{ .i64_const = 0x0807060504030201 }, .{ .i64_store = m0 },
        // overlapping forward copy: [2..10) ← [0..8)
        .{ .i32_const = 2 },   .{ .i32_const = 0 },                  .{ .i32_const = 8 },
        .memory_copy,          .{ .i32_const = 2 },                  .{ .i64_load = m0 },
        .{ .global_set = 0 },
        // fill 13 bytes with 0xAB starting at 100, then read 8 from 105
         .{ .i32_const = 100 },                .{ .i32_const = 0x1AB },
        .{ .i32_const = 13 },  .memory_fill,                         .{ .i32_const = 105 },
        .{ .i64_load = m0 },   .{ .global_set = 1 },
        // zero fill over part of it
                        .{ .i32_const = 108 },
        .{ .i32_const = 0 },   .{ .i32_const = 2 },                  .memory_fill,
        .{ .i32_const = 106 }, .{ .i32_load = m0 },                  .{ .global_set = 2 },
        // grow by 2 (max is 4 pages): returns 1; size is then 3; growing
        // past the maximum returns -1.
        .{ .i32_const = 2 },   .memory_grow,                         .memory_size,
        .i32_add,              .{ .i32_const = 5 },                  .memory_grow,
        .{ .i32_const = 100 }, .i32_mul,                             .i32_add,
        .{ .global_set = 3 },
        // The grown memory is usable and old contents survived.
         .{ .i32_const = 3 * 65536 - 4 },      .{ .i32_const = 77 },
        .{ .i32_store = m0 },
    };
    var p = try runBody(a, &body, &.{});
    defer p.deinit();
    try testing.expectEqual(@as(u64, 0x0807060504030201), bitsOf(p.global("__G__g0")));
    try testing.expectEqual(@as(u64, 0xABABABABABABABAB), bitsOf(p.global("__G__g1")));
    // Bytes 106..110 are AB AB 00 00 after the zero fill.
    try testing.expectEqual(Value{ .int32 = 0xABAB }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 1 + 3 - 100 }, p.global("__G__g3"));
    try testing.expectEqual(@as(u32, 3 * 65536), p.global("__G__memory").array.len);
    try testing.expectEqual(@as(u8, 3), p.global("__G__memory").array.bytes[4]);
}

test "out-of-bounds access faults like a trap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = [_]I{ .{ .i32_const = 65533 }, .{ .i32_load = .{ .@"align" = 0, .offset = 0 } }, .{ .global_set = 2 } };
    const mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{}, &body);
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
}

fn memory64Module(a: std.mem.Allocator, globals: []const ValType, body: []const I) !wasm.Module {
    var mod = try simpleModule(a, globals, &.{.{ .count = 1, .ty = .i64 }}, body);
    mod.memories = &.{.{ .min = 1, .max = 4, .memory64 = true }};
    return mod;
}

test "memory32 rejects u64 offsets even in unreachable code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{}, &.{}, &.{
        .return_, .{ .i32_const = 0 }, .{ .i32_load = .{ .@"align" = 2, .offset = 1 << 32 } }, .drop,
    });
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try testing.expectError(error.Invalid, translate_.translate(testing.allocator, mod, null, &out.writer, .{}));
}

test "memory64 and table64 reject initial ranges outside the backing arrays" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try memory64Module(arena.allocator(), &.{}, &.{});
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    mod.memories = &.{.{ .min = 1 << 32, .max = null, .memory64 = true }};
    try testing.expectError(error.Unsupported, translate_.translate(testing.allocator, mod, null, &out.writer, .{}));
    mod.memories = &.{.{ .min = 1, .max = 2, .memory64 = true }};
    mod.datas = &.{.{ .memory_index = 0, .offset = &.{.{ .i64_const = 65536 }}, .init = "X" }};
    try testing.expectError(error.Invalid, translate_.translate(testing.allocator, mod, null, &out.writer, .{}));
    mod.datas = &.{};
    mod.tables = &.{.{ .elem = .funcref, .limits = .{ .min = 2, .max = null, .memory64 = true } }};
    mod.elements = &.{.{ .table_index = 0, .offset = &.{.{ .i64_const = -1 }}, .init = &.{.{ .ref_func = 0 }} }};
    try testing.expectError(error.Invalid, translate_.translate(testing.allocator, mod, null, &out.writer, .{}));
}

test "memory64 active segments initialize in order and are empty afterwards" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{
        .{ .data_drop = 1 },   .{ .i64_const = 65536 }, .{ .i32_const = 0 }, .{ .i32_const = 0 }, .{ .memory_init = 1 },
        .{ .i32_const = 1 },   .{ .global_set = 1 },    .{ .i64_const = 0 }, .{ .i32_const = 0 }, .{ .i32_const = 1 },
        .{ .memory_init = 1 },
    };
    var mod = try memory64Module(arena.allocator(), &.{ .i64, .i32 }, &body);
    const globals = try arena.allocator().dupe(wasm.module.Global, mod.globals);
    globals[0] = .{ .ty = .{ .valtype = .i64, .mut = .immutable }, .init = &.{.{ .i64_const = 5 }} };
    mod.globals = globals;
    mod.datas = &.{
        .{ .offset = &.{.{ .global_get = 0 }}, .memory_index = 0, .init = "abc" },
        .{ .offset = &.{.{ .i64_const = 6 }}, .memory_index = 0, .init = "\x00z" },
    };
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(1, p.global("__G__g1").int32);
    try testing.expectEqualSlices(u8, "a\x00z", p.global("__G__memory").array.bytes[5..8]);
}

test "memory64 scalar accesses of every width and pending load-to-store copies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Bytes with their high bits set exercise both extensions. Floating-point
    // loads are compared bit-for-bit with their little-endian representation.
    const data = [_]u8{ 0x81, 0x92, 0xa3, 0xb4, 0xc5, 0xd6, 0xe7, 0xf8 };
    const Access = struct { load: std.meta.Tag(I), store: std.meta.Tag(I), ty: ValType, width: u8, signed: bool = false };
    const accesses = [_]Access{
        .{ .load = .i32_load, .store = .i32_store, .ty = .i32, .width = 4 },
        .{ .load = .i64_load, .store = .i64_store, .ty = .i64, .width = 8 },
        .{ .load = .f32_load, .store = .f32_store, .ty = .f32, .width = 4 },
        .{ .load = .f64_load, .store = .f64_store, .ty = .f64, .width = 8 },
        .{ .load = .i32_load8_s, .store = .i32_store8, .ty = .i32, .width = 1, .signed = true },
        .{ .load = .i32_load8_u, .store = .i32_store8, .ty = .i32, .width = 1 },
        .{ .load = .i32_load16_s, .store = .i32_store16, .ty = .i32, .width = 2, .signed = true },
        .{ .load = .i32_load16_u, .store = .i32_store16, .ty = .i32, .width = 2 },
        .{ .load = .i64_load8_s, .store = .i64_store8, .ty = .i64, .width = 1, .signed = true },
        .{ .load = .i64_load8_u, .store = .i64_store8, .ty = .i64, .width = 1 },
        .{ .load = .i64_load16_s, .store = .i64_store16, .ty = .i64, .width = 2, .signed = true },
        .{ .load = .i64_load16_u, .store = .i64_store16, .ty = .i64, .width = 2 },
        .{ .load = .i64_load32_s, .store = .i64_store32, .ty = .i64, .width = 4, .signed = true },
        .{ .load = .i64_load32_u, .store = .i64_store32, .ty = .i64, .width = 4 },
    };
    inline for (accesses) |op| {
        const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
        const m3 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 3 };
        const body = [_]I{
            .{ .global_get = 0 },                 .{ .local_set = 0 },
            .{ .local_get = 0 },                  @unionInit(I, @tagName(op.load), m3),
            .{ .global_set = 1 },                 .{ .i64_const = 40 },
            .{ .global_get = 1 },                 @unionInit(I, @tagName(op.store), m0),
            .{ .local_get = 0 },                  .{ .i64_const = 32 },
            .i64_add,                             .{ .i64_const = 40 },
            @unionInit(I, @tagName(op.load), m0), @unionInit(I, @tagName(op.store), m3),
        };
        var mod = try memory64Module(a, &.{ .i64, op.ty }, &body);
        mod.datas = &.{.{ .memory_index = 0, .offset = &.{.{ .i64_const = 13 }}, .init = &data }};
        var p = try load(mod, null);
        defer p.deinit();
        try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = 10 }));
        _ = try p.vm.runEvent("run");
        const UInt = std.meta.Int(.unsigned, op.width * 8);
        const raw = std.mem.readInt(UInt, data[0..op.width], .little);
        var bits: u64 = if (op.signed) @bitCast(@as(i64, @as(std.meta.Int(.signed, op.width * 8), @bitCast(raw)))) else raw;
        if (op.ty == .i32) bits &= 0xffffffff;
        try testing.expectEqual(bits, bitsOf(p.global("__G__g1")));
        const mem = p.global("__G__memory").array.bytes;
        try testing.expectEqualSlices(u8, data[0..op.width], mem[45..][0..op.width]);
    }
}

test "memory64 effective addresses trap on 65-bit overflow and unrepresentable CLR indices" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Address = struct { base: i64, offset: u64 };
    for ([_]Address{
        .{ .base = -1, .offset = 1 },
        .{ .base = 1 << 32, .offset = 0 },
        .{ .base = 0, .offset = 1 << 32 },
        .{ .base = std.math.maxInt(i32), .offset = 1 },
        .{ .base = -1, .offset = std.math.maxInt(u64) },
        .{ .base = -1, .offset = 0 },
    }) |case| {
        const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = case.offset };
        for ([_]I{ .{ .global_get = 0 }, .{ .i64_const = case.base } }) |addr| {
            for ([_]bool{ false, true }) |store| {
                const body = if (store) [_]I{ addr, .{ .i32_const = 42 }, .{ .i32_store8 = m } } else [_]I{ addr, .{ .i32_load8_u = m }, .drop };
                var p = try load(try memory64Module(arena.allocator(), &.{.i64}, &body), null);
                defer p.deinit();
                try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = case.base }));
                try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
                try testing.expectEqual(0, p.global("__G__memory").array.bytes[0]);
            }
        }
    }
}

test "memory64 low-word projections leave the full pointer and modular i64 arithmetic intact" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const body = [_]I{
        .{ .global_get = 0 }, .{ .local_set = 0 },
        .{ .local_get = 0 },  .i32_wrap_i64,
        .{ .global_set = 1 }, .{ .local_get = 0 },
        .i32_wrap_i64,        .{ .global_set = 2 },
        .{ .local_get = 0 },  .{ .i64_const = 1 },
        .i64_add,             .{ .i32_load8_u = m },
        .{ .global_set = 3 },
    };
    var mod = try memory64Module(arena.allocator(), &.{ .i64, .i32, .i32, .i32 }, &body);
    mod.datas = &.{.{ .memory_index = 0, .offset = &.{.{ .i64_const = 0 }}, .init = "AB" }};
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = -1 }));
    _ = try p.vm.runEvent("run");
    try testing.expectEqual('A', p.global("__G__g3").int32);
    try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = 1 << 32 }));
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(0, p.global("__G__g1").int32);
    try testing.expectEqual(0, p.global("__G__g2").int32);
    try testing.expectEqual('A', p.global("__G__g3").int32);
}

test "memory64 grow returns i64 and refuses oversized deltas without changing memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{ .{ .global_get = 0 }, .memory_grow, .{ .global_set = 1 }, .memory_size, .{ .global_set = 2 } };
    var mod = try memory64Module(arena.allocator(), &.{ .i64, .i64, .i64 }, &body);
    mod.datas = &.{.{ .memory_index = 0, .offset = &.{.{ .i64_const = 5 }}, .init = "M" }};
    for ([_]u64{ 4, 1 << 40 }) |max| {
        mod.memories = &.{.{ .min = 1, .max = max, .memory64 = true }};
        var p = try load(mod, null);
        defer p.deinit();
        const limit_delta: i64 = if (max == 4) 3 else 32766;
        for ([_][3]i64{ .{ 2, 1, 3 }, .{ 0, 3, 3 }, .{ 1 << 40, -1, 3 }, .{ -1, -1, 3 }, .{ limit_delta, -1, 3 } }) |step| {
            try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = step[0] }));
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int64 = step[1] }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int64 = step[2] }, p.global("__G__g2"));
            const mem = p.global("__G__memory").array.bytes;
            try testing.expectEqual(3 * 65536, mem.len);
            try testing.expectEqual('M', mem[5]);
            try testing.expectEqual(0, mem[mem.len - 1]);
        }
    }
}

test "memory64 bulk copy, fills, init and drop use their respective index widths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{
        .{ .i64_const = 0 },   .{ .i32_const = 1 },     .{ .i32_const = 5 },     .{ .memory_init = 0 },
        .{ .i64_const = 2 },   .{ .i64_const = 0 },     .{ .i64_const = 5 },     .memory_copy,
        .{ .i64_const = 1 },   .{ .i32_const = 'x' },   .{ .i64_const = 3 },     .memory_fill,
        .{ .i64_const = 3 },   .{ .i32_const = 0 },     .{ .i64_const = 2 },     .memory_fill,
        .{ .data_drop = 0 },   .{ .i64_const = 65536 }, .{ .i32_const = 0 },     .{ .i32_const = 0 },
        .{ .memory_init = 0 }, .{ .i64_const = 65536 }, .{ .i32_const = 42 },    .{ .i64_const = 0 },
        .memory_fill,          .{ .i64_const = 65536 }, .{ .i64_const = 65536 }, .{ .i64_const = 0 },
        .memory_copy,          .{ .i32_const = 1 },     .{ .global_set = 0 },    .{ .i64_const = 0 },
        .{ .i32_const = 0 },   .{ .i32_const = 1 },     .{ .memory_init = 0 },
    };
    var mod = try memory64Module(arena.allocator(), &.{.i32}, &body);
    mod.datas = &.{.{ .passive = true, .offset = &.{}, .memory_index = 0, .init = "abcdef" }};
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(1, p.global("__G__g0").int32);
    try testing.expectEqualSlices(u8, "bxx\x00\x00ef", p.global("__G__memory").array.bytes[0..7]);
}

test "memory64 bulk operations validate empty ranges and trap before changing a partial range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const index: I = .{ .global_get = 0 };
    const zero: I = .{ .i64_const = 0 };
    const byte: I = .{ .i32_const = 0 };
    const invalid = [_][4]I{
        .{ index, zero, zero, .memory_copy },                .{ zero, index, zero, .memory_copy },
        .{ zero, zero, index, .memory_copy },                .{ index, byte, zero, .memory_fill },
        .{ index, .{ .i32_const = 7 }, zero, .memory_fill }, .{ zero, byte, index, .memory_fill },
        .{ zero, .{ .i32_const = 7 }, index, .memory_fill }, .{ index, byte, byte, .{ .memory_init = 0 } },
    };
    for (invalid) |body| {
        var mod = try memory64Module(arena.allocator(), &.{.i64}, &body);
        mod.datas = &.{.{ .memory_index = 0, .offset = &.{}, .passive = true, .init = "X" }};
        for ([_]i64{ -1, 65537, 1 << 40 }) |bad| {
            var p = try load(mod, null);
            defer p.deinit();
            try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = bad }));
            try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
            try testing.expectEqual(0, p.global("__G__memory").array.bytes[0]);
        }
    }
}

test "memory64 atomic read-modify-write on imported shared memory uses an i64 address" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 2, .offset = 4 };
    const body = [_]I{
        .{ .global_get = 0 },      .{ .i32_const = 20 },                        .{ .atomic = .{ .op = 0x17, .memarg = m } },
        .{ .global_get = 0 },      .{ .i32_const = 3 },                         .{ .atomic = .{ .op = 0x1e, .memarg = m } },
        .{ .global_set = 1 },      .{ .global_get = 0 },                        .{ .i32_const = 23 },
        .{ .i32_const = 42 },      .{ .atomic = .{ .op = 0x48, .memarg = m } }, .{ .global_set = 2 },
        .{ .i64_const = 1 << 32 }, .{ .i32_const = 0 },                         atomic(0),
        .drop,
    };
    var mod = try memory64Module(arena.allocator(), &.{ .i64, .i32, .i32 }, &body);
    mod.memories = &.{};
    mod.imports = &.{.{ .module = "env", .name = "memory", .desc = .{ .memory = .{ .min = 1, .max = 4, .shared = true, .memory64 = true } } }};
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = 16 }));
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(20, p.global("__G__g1").int32);
    try testing.expectEqual(23, p.global("__G__g2").int32);
    try testing.expectEqual(42, word(&p, 20));
}

test "memory64 atomic accesses require natural alignment after adding their offset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 2, .offset = 3 };
    const body = [_]I{ .{ .global_get = 0 }, .{ .i32_const = 23 }, .{ .atomic = .{ .op = 0x17, .memarg = m } }, .{ .i32_const = 1 }, .{ .global_set = 1 } };
    var mod = try memory64Module(arena.allocator(), &.{ .i64, .i32 }, &body);
    mod.memories = &.{.{ .min = 1, .max = 1, .shared = true, .memory64 = true }};
    for ([_]i64{ 1, 2 }) |base| {
        var p = try load(mod, null);
        defer p.deinit();
        try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = base }));
        _ = try p.vm.runEvent("run");
        if (base == 1) {
            try testing.expectEqual(1, p.global("__G__g1").int32);
            try testing.expectEqual(23, word(&p, 4));
        } else {
            try testing.expectEqual(0, p.global("__G__g1").int32);
            try testing.expectEqual(0, word(&p, 5));
            try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
        }
    }
}

test "memory64 marshalling checks UTF-8 ranges and writes a ref argument through an i64 pointer" {
    const mod: wasm.Module = .{
        .types_ = &.{
            .{ .params = &.{ .i64, .i64 }, .results = &.{} },
            .{ .params = &.{ .i32, .i32, .i64 }, .results = &.{.i32} },
            void_type,
        },
        .imports = &.{
            .{ .module = "env", .name = "UnityEngineDebug.__Log__SystemString__SystemVoid", .desc = .{ .func = 0 } },
            .{ .module = "env", .name = "SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32", .desc = .{ .func = 1 } },
        },
        .memories = &.{.{ .min = 1, .max = 1, .memory64 = true }},
        .funcs = &.{2},
        .codes = &.{.{ .locals = &.{}, .body = &.{
            .{ .i64_const = 12 }, .{ .i64_const = 5 }, .{ .call = 0 },
            .{ .i32_const = 17 }, .{ .i32_const = 5 }, .{ .i64_const = 24 },
            .{ .call = 1 },       .drop,
        } }},
        .datas = &.{.{ .memory_index = 0, .offset = &.{.{ .i64_const = 12 }}, .init = "hello" }},
        .exports = &.{.{ .name = "run", .desc = .{ .func = 2 } }},
    };
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqualStrings("hello\n", try p.vm.logText());
    try testing.expectEqual(2, word(&p, 24));
}

test "memory64 SIMD whole-vector and lane accesses check the complete range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m: wasm.instruction.MemArg = .{ .@"align" = 0, .offset = 1 };
    const body = [_]I{
        .{ .global_get = 0 },                                             .{ .simd = .{ .op = .v128_const, .bytes = @splat(42) } },          .{ .simd = .{ .op = .v128_store, .memarg = m } },
        .{ .i64_const = 0 },                                              .{ .global_get = 0 },                                              .{ .simd = .{ .op = .v128_load, .memarg = m } },
        .{ .simd = .{ .op = .v128_load8_lane, .memarg = m, .lane = 3 } }, .{ .local_set = 0 },                                               .{ .i64_const = 1 },
        .{ .local_get = 0 },                                              .{ .simd = .{ .op = .v128_store8_lane, .memarg = m, .lane = 3 } }, .{ .i64_const = 2 },
        .{ .local_get = 0 },                                              .{ .simd = .{ .op = .v128_store8_lane, .memarg = m, .lane = 4 } },
    };
    var mod = try simpleModule(arena.allocator(), &.{.i64}, &.{.{ .ty = .v128, .count = 1 }}, &body);
    mod.memories = &.{.{ .min = 1, .max = 1, .memory64 = true }};
    mod.datas = &.{.{ .memory_index = 0, .offset = &.{.{ .i64_const = 1 }}, .init = "X" }};
    for ([_]i64{ 65519, 65520, -1, 1 << 32 }) |base| {
        var p = try load(mod, null);
        defer p.deinit();
        try testing.expect(p.vm.setVar("__G__g0", .{ .int64 = base }));
        _ = try p.vm.runEvent("run");
        const mem = p.global("__G__memory").array.bytes;
        try testing.expectEqual(@as(u8, if (base == 65519) 42 else 0), mem[65535]);
        try testing.expectEqual(@as(u8, if (base == 65519) 42 else 0), mem[3]);
        try testing.expectEqual(@as(u8, if (base == 65519) 'X' else 0), mem[2]);
        try testing.expectEqual(@as(usize, if (base == 65519) 0 else 1), p.vm.logs.items.len);
    }
}

test "table64 bulk operations, growth and tail dispatch preserve exceptions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const site: @FieldType(I, "call_indirect") = .{ .type_index = 0, .table = 1 };
    var mod = try callModule(arena.allocator(), &.{
        .{
            .ty = void_type,
            .body = &.{
                // Initialize from the passive segment, then copy its reference.
                .{ .i64_const = 0 },                        .{ .i32_const = 0 },       .{ .i32_const = 1 },                                                                                 .{ .table_init = .{ .elem = 0, .table = 1 } },
                .{ .i64_const = 1 },                        .{ .i64_const = 0 },       .{ .table_get = 1 },                                                                                 .{ .table_set = 1 },
                .{ .ref_null = .funcref },                  .{ .i64_const = 1 },       .{ .table_grow = 1 },                                                                                .i32_wrap_i64,
                .{ .global_set = 0 },                       .{ .table_size = 1 },      .i32_wrap_i64,                                                                                       .{ .global_set = 1 },
                .{ .ref_null = .funcref },                  .{ .i64_const = 1 << 32 }, .{ .table_grow = 1 },                                                                                .i32_wrap_i64,
                .{ .global_set = 2 },                       .{ .i32_const = 0 },       .{ .i64_const = 1 },                                                                                 .{ .i32_const = 1 },
                .{ .table_copy = .{ .dst = 0, .src = 1 } }, .{ .i64_const = 2 },       .{ .i32_const = 0 },                                                                                 .{ .table_get = 0 },
                .{ .i64_const = 1 },                        .{ .table_fill = 1 },      legacy(.empty, &.{.{ .call = 1 }}, &.{caught(0, &.{ .{ .i32_const = 99 }, .{ .global_set = 3 } })}), legacy(.empty, &.{ .{ .i64_const = -1 }, .{ .i32_load8_u = .{ .@"align" = 0, .offset = 1 } }, .drop }, &.{caught(null, &.{ .{ .i32_const = 0 }, .{ .global_set = 3 } })}),
            },
        },
        .{ .ty = void_type, .body = &.{ .{ .i64_const = 2 }, .{ .return_call_indirect = site } } },
        .{ .ty = void_type, .body = &.{.{ .throw_ = 0 }} },
    }, &.{}, null);
    mod.tags = &.{0};
    mod.memories = &.{.{ .min = 1, .max = 1, .memory64 = true }};
    mod.tables = &.{ refTable(.funcref, 1, null), .{ .elem = .funcref, .limits = .{ .min = 2, .max = 4, .memory64 = true } } };
    mod.elements = &.{.{ .mode = .passive, .init = &.{.{ .ref_func = 2 }} }};
    for ([_]translate_.Disable{ .{}, optimizationsOff }) |disable| {
        var p = try loadWith(mod, null, disable);
        defer p.deinit();
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(2, p.global("__G__g0").int32);
        try testing.expectEqual(3, p.global("__G__g1").int32);
        try testing.expectEqual(-1, p.global("__G__g2").int32);
        try testing.expectEqual(99, p.global("__G__g3").int32);
    }
}

test "table64 dispatch uses an i64 element offset and a checked i64 index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{ .{ .i64_const = 1 }, .{ .call_indirect = .{ .type_index = 1, .table = 0 } }, .{ .global_get = 1 }, .{ .call_indirect = .{ .type_index = 1, .table = 0 } } } },
        .{ .ty = void_type, .body = &.{ .{ .global_get = 0 }, .{ .i32_const = 1 }, .i32_add, .{ .global_set = 0 } } },
    };
    var mod = try callModule(arena.allocator(), &fns, &.{1}, null);
    const globals = try arena.allocator().dupe(wasm.module.Global, mod.globals);
    globals[1] = .{ .ty = .{ .valtype = .i64, .mut = .mutable }, .init = &.{.{ .i64_const = 1 }} };
    mod.globals = globals;
    mod.tables = &.{.{ .elem = .funcref, .limits = .{ .min = 2, .max = 1 << 32, .memory64 = true } }};
    mod.elements = &.{.{ .table_index = 0, .offset = &.{.{ .i64_const = 1 }}, .init = &.{.{ .ref_func = 1 }} }};
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(2, p.global("__G__g0").int32);
    try testing.expect(p.vm.setVar("__G__g1", .{ .int64 = 1 << 32 }));
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(3, p.global("__G__g0").int32);
}

// ----------------------------------------------------------------------
//  Control flow
// ----------------------------------------------------------------------

fn block(result: ?ValType, body: []const I) I {
    return .{ .block = .{ .bt = if (result) |r| .{ .value = r } else .empty, .body = body } };
}

fn loop(body: []const I) I {
    return .{ .loop = .{ .bt = .empty, .body = body } };
}

fn ifElse(result: ?ValType, then_body: []const I, else_body: ?[]const I) I {
    return .{ .if_ = .{ .bt = if (result) |r| .{ .value = r } else .empty, .then_body = then_body, .else_body = else_body } };
}

test "typed blocks consume their arguments and carry mixed result tuples" {
    const params = [_]ValType{ .i64, .f32, .f64 };
    const results = [_]ValType{ .i32, .f64, .i64 };
    const inputs = [_]I{ .{ .i64_const = -12345678901 }, .{ .f32_const = 3.25 }, .{ .f64_const = -7.5 } };
    const inputs_expected = [_]Value{ .{ .int64 = -12345678901 }, .{ .single = 3.25 }, .{ .double = -7.5 } };
    const taken = [_]I{ .{ .i32_const = 13 }, .{ .f64_const = -1.5 }, .{ .i64_const = 1099511627776 } };
    const other = [_]I{ .{ .i32_const = 7 }, .{ .f64_const = 3.5 }, .{ .i64_const = -71 } };
    const taken_expected = [_]Value{ .{ .int32 = 13 }, .{ .double = -1.5 }, .{ .int64 = 1099511627776 } };
    const other_expected = [_]Value{ .{ .int32 = 7 }, .{ .double = 3.5 }, .{ .int64 = -71 } };
    for (1..4) |n| {
        for (0..4) |m| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var body: std.ArrayList(I) = .empty;
            var inside: std.ArrayList(I) = .empty;
            try body.append(a, .{ .i32_const = 56 });
            try body.appendSlice(a, inputs[0..n]);
            for (0..n) |i| try inside.append(a, .{ .global_set = @intCast(n - 1 - i) });
            try inside.appendSlice(a, taken[0..m]);
            try inside.appendSlice(a, &.{ .{ .global_get = 7 }, .{ .br_if = 0 } });
            try inside.appendNTimes(a, .drop, m);
            try inside.appendSlice(a, other[0..m]);
            if (n == 2) try inside.append(a, .{ .br = 0 });
            try body.append(a, .{ .block = .{ .bt = .{ .type_index = 1 }, .body = inside.items } });
            for (0..m) |i| try body.append(a, .{ .global_set = @intCast(3 + m - 1 - i) });
            try body.append(a, .{ .global_set = 6 });
            var mod = try simpleModule(a, &(params ++ results ++ [_]ValType{ .i32, .i32 }), &.{}, body.items);
            mod.types_ = &.{ void_type, .{ .params = params[0..n], .results = results[0..m] } };
            var p = try load(mod, null);
            defer p.deinit();
            for ([_]i32{ 0, 1 }) |branch| {
                _ = p.vm.setVar("__G__g7", .{ .int32 = branch });
                try testing.expect(try p.vm.runEvent("run"));
                try testing.expectEqual(Value{ .int32 = 56 }, p.global("__G__g6"));
                for (inputs_expected[0..n], 0..) |v, i|
                    try testing.expectEqual(v, p.global(try std.fmt.allocPrint(a, "__G__g{d}", .{i})));
                const expected = if (branch == 1) taken_expected else other_expected;
                for (expected[0..m], 3..) |v, i|
                    try testing.expectEqual(v, p.global(try std.fmt.allocPrint(a, "__G__g{d}", .{i})));
            }
        }
    }
}

test "both if arms start with the same values and an implicit else forwards its inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pair: FuncType = .{ .params = &.{ .i32, .i32 }, .results = &.{ .i32, .i32 } };
    for ([_]bool{ false, true }) |explicit| {
        var mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32, .i32 }, &.{}, &.{
            .{ .global_get = 0 }, .{ .global_get = 1 }, .{ .global_get = 2 },
            .{ .if_ = .{
                .bt = .{ .type_index = 1 },
                .then_body = &.{ .{ .i32_const = 99 }, .{ .global_set = 0 }, .i32_sub, .{ .i32_const = 77 }, .{ .br = 0 } },
                .else_body = if (explicit) &.{ .i32_add, .{ .i32_const = 88 } } else null,
            } },
            .{ .global_set = 1 }, .{ .global_set = 3 },
        });
        mod.types_ = &.{ void_type, pair };
        var p = try load(mod, null);
        defer p.deinit();
        for ([_]i32{ 1, 0 }) |condition| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = 31 });
            _ = p.vm.setVar("__G__g1", .{ .int32 = 5 });
            _ = p.vm.setVar("__G__g2", .{ .int32 = condition });
            try testing.expect(try p.vm.runEvent("run"));
            try testing.expectEqual(Value{ .int32 = if (condition != 0) 26 else if (explicit) 36 else 31 }, p.global("__G__g3"));
            try testing.expectEqual(Value{ .int32 = if (condition != 0) 77 else if (explicit) 88 else 5 }, p.global("__G__g1"));
        }
    }
}

test "blocks carry values through br, br_if and fall-through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // g2 selects the path; result in g3.
    const body = [_]I{
        block(.i32, &.{
            .{ .i32_const = 10 },
            .{ .global_get = 2 },
            .{ .i32_const = 1 },
            .i32_eq,
            .{ .br_if = 0 }, // g2 == 1 → 10
            .drop,
            block(.i32, &.{
                .{ .i32_const = 20 },
                .{ .global_get = 2 },
                .{ .i32_const = 2 },
                .i32_eq,
                .{ .br_if = 1 }, // g2 == 2 → 20 (outer block)
                .drop,
                .{ .global_get = 2 },
                .{ .i32_const = 3 },
                .i32_eq,
                ifElse(.i32, &.{ .{ .i32_const = 30 }, .{ .br = 2 } }, &.{.{ .i32_const = 40 }}),
            }),
            .{ .i32_const = 1 },
            .i32_add, // fall-through: 41
        }),
        .{ .global_set = 3 },
    };
    const mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{}, &body);
    var p = try load(mod, null);
    defer p.deinit();
    for ([_][2]i32{ .{ 1, 10 }, .{ 2, 20 }, .{ 3, 30 }, .{ 9, 41 } }) |case| {
        _ = p.vm.setVar("__G__g2", .{ .int32 = case[0] });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = case[1] }, p.global("__G__g3"));
    }
}

test "br_if that carries a value: the value is ready on both paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m4 = wasm.instruction.MemArg{ .@"align" = 2, .offset = 4 };
    const i32_block: wasm.types.BlockType = .{ .value = .i32 };
    for ([_]i32{ 0, 1 }) |take| {
        // block (result i32)
        //   local 0 = 96;  [100] = 7
        //   (load [local0 + 4])        ← pending when the br_if is lowered
        //   global 2 (the condition)
        //   br_if 0                    ← carries the load
        //   ;; not taken: the same value is still on the stack
        //   i32.const 1000  i32.add
        //   ;; and the same field is read again through the same local
        //   local.get 0  i32.load offset=4  i32.add
        // end
        const inner = [_]I{
            .{ .i32_const = 96 },                              .{ .local_set = 0 },
            .{ .i32_const = 100 },                             .{ .i32_const = 7 },
            .{ .i32_store = .{ .@"align" = 2, .offset = 0 } }, .{ .local_get = 0 },
            .{ .i32_load = m4 },                               .{ .global_get = 2 },
            .{ .br_if = 0 },                                   .{ .i32_const = 1000 },
            .i32_add,                                          .{ .local_get = 0 },
            .{ .i32_load = m4 },                               .i32_add,
        };
        // The same with a comparison as the carried value.
        const inner2 = [_]I{
            .{ .global_get = 2 }, .{ .i32_const = 5 }, .i32_lt_s,
            .{ .global_get = 2 }, .{ .br_if = 0 },     .{ .i32_const = 40 },
            .i32_add,
        };
        const body = [_]I{
            .{ .i32_const = take },                              .{ .global_set = 2 },
            .{ .block = .{ .bt = i32_block, .body = &inner } },  .{ .global_set = 3 },
            .{ .block = .{ .bt = i32_block, .body = &inner2 } }, .i64_extend_i32_s,
            .{ .global_set = 0 },
        };
        var p = try runBody(a, &body, &.{.{ .count = 1, .ty = .i32 }});
        defer p.deinit();
        try testing.expectEqual(Value{ .int32 = if (take != 0) 7 else 1014 }, p.global("__G__g3"));
        try testing.expectEqual(Value{ .int64 = if (take != 0) 1 else 41 }, p.global("__G__g0"));
    }
}

test "br_table through a jump table: every case, the default, out of range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each case carries 1000 to a different block, which adds its own
    // number; case 5 leaves all of them.
    const labels = [_]u32{ 0, 1, 2, 3, 4, 5, 1, 3 };
    const expected = [_]i32{ 1001, 1002, 1003, 1004, 1005, 1000, 1002, 1004 };
    const indices = [_]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 100, -1, std.math.minInt(i32), std.math.maxInt(i32) };
    for (indices) |index| {
        const body = [_]I{
            .{ .i32_const = index },
            .{ .local_set = 0 },
            block(.i32, &.{
                block(.i32, &.{
                    block(.i32, &.{
                        block(.i32, &.{
                            block(.i32, &.{
                                block(.i32, &.{
                                    .{ .i32_const = 1000 },
                                    .{ .local_get = 0 },
                                    .{ .br_table = .{ .labels = &labels, .default = 2 } },
                                }),
                                .{ .i32_const = 1 },
                                .i32_add,
                                .{ .br = 4 },
                            }),
                            .{ .i32_const = 2 },
                            .i32_add,
                            .{ .br = 3 },
                        }),
                        .{ .i32_const = 3 },
                        .i32_add,
                        .{ .br = 2 },
                    }),
                    .{ .i32_const = 4 },
                    .i32_add,
                    .{ .br = 1 },
                }),
                .{ .i32_const = 5 },
                .i32_add,
            }),
            .{ .global_set = 2 },
        };
        var p = try runBody(a, &body, &.{.{ .count = 1, .ty = .i32 }});
        defer p.deinit();
        const want = if (index >= 0 and index < expected.len) expected[@intCast(index)] else 1003;
        try testing.expectEqual(Value{ .int32 = want }, p.global("__G__g2"));
        // The dispatch is an indexed jump, not a chain of comparisons.
        try testing.expect(p.vm.stats.externs <= 8);
    }
}

test "br_table through a jump table: cases that return, a loop as a case" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Depth 3 is the function. `by_default` picks which of the two tables
    // has the return as its default.
    for ([_]bool{ false, true }) |by_default| {
        const labels: []const u32 = if (by_default) &.{ 0, 1, 2, 0, 1, 2 } else &.{ 0, 1, 3, 0, 1, 2, 3 };
        const default: u32 = if (by_default) 3 else 0;
        for ([_]i32{ 0, 1, 2, 3, 4, 5, 6, 7, -5 }) |index| {
            const body = [_]I{
                .{ .i32_const = index },
                .{ .local_set = 0 },
                .{ .i32_const = 7 },
                .{ .global_set = 2 },
                loop(&.{
                    // Counts the passes: case 2 comes back here once.
                    .{ .global_get = 3 },
                    .{ .i32_const = 1 },
                    .i32_add,
                    .{ .global_set = 3 },
                    block(null, &.{
                        block(null, &.{
                            .{ .local_get = 0 },
                            .{ .local_get = 0 },
                            .{ .i32_const = 1 },
                            .i32_sub,
                            // Second pass of the loop: index - 1.
                            .{ .global_get = 3 },
                            .{ .i32_const = 1 },
                            .i32_eq,
                            .select,
                            .{ .br_table = .{ .labels = labels, .default = default } },
                        }),
                        .{ .i32_const = 1 },
                        .{ .global_set = 2 },
                        .return_,
                    }),
                    .{ .i32_const = 2 },
                    .{ .global_set = 2 },
                }),
            };
            var p = try runBody(a, &body, &.{.{ .count = 1, .ty = .i32 }});
            defer p.deinit();
            // Reference: what the same table does, followed twice at most.
            var x = index;
            var passes: i32 = 0;
            const result: i32 = while (true) {
                passes += 1;
                const i = if (passes == 1) x else x - 1;
                const d = if (i >= 0 and i < labels.len) labels[@intCast(i)] else default;
                switch (d) {
                    0 => break 1,
                    1 => break 2,
                    2 => x = i,
                    else => break 7,
                }
                if (passes > 20) return error.TestUnexpectedResult;
            };
            try testing.expectEqual(Value{ .int32 = result }, p.global("__G__g2"));
            try testing.expectEqual(Value{ .int32 = passes }, p.global("__G__g3"));
        }
    }
}

test "counted loops preserve unsigned order, wrapping addresses and live cursors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Both the same-base address expression and the unsigned comparison
    // observe i. It crosses the sign boundary during the four iterations.
    const body = [_]I{
        .{ .i32_const = 0x7fff_fffe },  .{ .local_set = 0 },
        .{ .i32_const = -0x7fff_ffff }, .{ .local_set = 1 },
        .{ .i32_const = -0x7fff_fffc }, .{ .local_set = 2 },
        .{ .i32_const = 4 },            .{ .local_set = 3 },
        .{ .i32_const = -2 },           .{ .local_set = 4 },
        loop(&.{
            .{ .local_get = 0 },  .{ .local_get = 1 }, .i32_lt_u,
            ifElse(null, &.{
                .{ .global_get = 2 }, .{ .local_get = 2 }, .{ .local_get = 0 }, .i32_add, .i32_add, .{ .global_set = 2 },
            }, null),
            .{ .local_get = 4 },  .{ .i32_const = 1 }, .i32_add,
            .{ .local_set = 4 },  .{ .local_get = 0 }, .{ .i32_const = 1 },
            .i32_add,             .{ .local_set = 0 }, .{ .local_get = 3 },
            .{ .i32_const = -1 }, .i32_add,            .{ .local_tee = 3 },
            .{ .br_if = 0 },
        }),
        .{ .local_get = 0 },            .i64_extend_i32_u,
        .{ .global_set = 0 },           .{ .local_get = 4 },
        .i64_extend_i32_s,              .{ .global_set = 1 },
        .{ .local_get = 3 },            .{ .global_set = 3 },
    };
    var p = try runBody(arena.allocator(), &body, &.{.{ .count = 5, .ty = .i32 }});
    defer p.deinit();
    try testing.expectEqual(Value{ .int32 = 2 + 3 + 4 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int64 = 0x8000_0002 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int64 = 2 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g3"));
}

test "a loop-carried comparison stays known until either operand changes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{
        .{ .i32_const = 17 }, .{ .local_set = 0 },
        loop(&.{
            .{ .local_get = 0 },                                                 .{ .i32_const = 17 }, .i32_eq,
            ifElse(null, &.{
                .{ .local_get = 2 }, .{ .i32_const = 3 }, .i32_add, .{ .local_set = 2 },
            }, &.{
                .{ .local_get = 2 }, .{ .i32_const = 1 }, .i32_add, .{ .local_set = 2 },
            }),
            .{ .local_get = 1 },                                                 .{ .i32_const = 10 }, .i32_eq,
            ifElse(null, &.{ .{ .i32_const = 18 }, .{ .local_set = 0 } }, null), .{ .local_get = 1 },  .{ .i32_const = 1 },
            .i32_add,                                                            .{ .local_tee = 1 },  .{ .i32_const = 24 },
            .i32_ne,                                                             .{ .br_if = 0 },
        }),
        .{ .local_get = 2 },  .{ .global_set = 0 },
    };
    const mod = try simpleModule(arena.allocator(), &.{.i32}, &.{.{ .count = 3, .ty = .i32 }}, &body);
    var original = try loadWith(mod, null, .{ .loop_paths = true, .loop_unroll = true });
    defer original.deinit();
    var optimized = try loadWith(mod, null, .{ .loop_unroll = true });
    defer optimized.deinit();
    for ([_]*Program{ &original, &optimized }) |p| {
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 46 }, p.global("__G__g0"));
    }
    try testing.expect(optimized.vm.stats.externs < original.vm.stats.externs);
}

test "strip-mined equality bounds retain partial steps, tails and i32 wraparound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const first: i32 = 0x7fff_fffd;
    for ([_]i32{ 1, 2, 3, 4, 5, 7, 65, 67 }) |count| {
        for ([_]i32{ -1, 0, 2, 11, 93 }) |distance| {
            const limit = first +% distance;
            const body = [_]I{
                .{ .i32_const = first }, .{ .local_set = 0 },
                .{ .i32_const = first }, .{ .local_set = 1 },
                loop(&.{
                    .{ .local_get = 0 }, .{ .i32_const = limit }, .i32_ne,
                    ifElse(null, &.{
                        .{ .local_get = 1 },                                                                               .{ .i32_const = first +% 5 }, .i32_ne,
                        ifElse(null, &.{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_add, .{ .local_set = 0 } }, null), .{ .local_get = 2 },          .{ .i32_const = 7 },
                        .i32_add,                                                                                          .{ .local_set = 2 },
                    }, &.{ .{ .local_get = 2 }, .{ .i32_const = 13 }, .i32_add, .{ .local_set = 2 } }),
                    .{ .local_get = 1 }, .{ .i32_const = 1 },     .i32_add,
                    .{ .local_set = 1 }, .{ .local_get = 1 },     .{ .i32_const = first +% count },
                    .i32_ne,             .{ .br_if = 0 },
                }),
                .{ .local_get = 2 },     .{ .global_set = 0 },
                .{ .local_get = 0 },     .{ .global_set = 1 },
            };
            const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 3, .ty = .i32 }}, &body);
            var original = try loadWith(mod, null, .{ .loop_strip_mining = true, .loop_unroll = true });
            defer original.deinit();
            var optimized = try loadWith(mod, null, .{ .loop_unroll = true });
            defer optimized.deinit();
            var cursor = first;
            var sum: i32 = 0;
            for (0..@intCast(count)) |i| {
                if (cursor != limit) {
                    if (i != 5) cursor +%= 1;
                    sum += 7;
                } else sum += 13;
            }
            for ([_]*Program{ &original, &optimized }) |p| {
                _ = try p.vm.runEvent("run");
                try testing.expectEqual(Value{ .int32 = sum }, p.global("__G__g0"));
                try testing.expectEqual(Value{ .int32 = cursor }, p.global("__G__g1"));
            }
            if (distance == 93 and count == 65) try testing.expect(optimized.vm.stats.externs < original.vm.stats.externs);
        }
    }
}

test "invariant arithmetic follows the lifetime of the outermost immutable operands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{
        .{ .i32_const = 2 }, .{ .local_set = 0 },
        loop(&.{
            .{ .i32_const = 0 }, .{ .local_set = 1 },
            loop(&.{
                .{ .local_get = 2 }, .{ .local_get = 0 }, .{ .i32_const = 5 }, .i32_mul,            .i32_add,             .{ .local_set = 2 },
                .{ .local_get = 1 }, .{ .i32_const = 1 }, .i32_add,            .{ .local_tee = 1 }, .{ .i32_const = 12 }, .i32_ne,
                .{ .br_if = 0 },
            }),
            .{ .local_get = 0 }, .{ .i32_const = 1 },
            .i32_add,            .{ .local_tee = 0 },
            .{ .i32_const = 5 }, .i32_ne,
            .{ .br_if = 0 },
        }),
        .{ .local_get = 2 }, .{ .global_set = 0 },
    };
    const mod = try simpleModule(arena.allocator(), &.{.i32}, &.{.{ .count = 3, .ty = .i32 }}, &body);
    var original = try loadWith(mod, null, .{ .loop_invariants = true, .loop_unroll = true });
    defer original.deinit();
    var optimized = try loadWith(mod, null, .{ .loop_unroll = true });
    defer optimized.deinit();
    for ([_]*Program{ &original, &optimized }) |p| {
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = (2 + 3 + 4) * 5 * 12 }, p.global("__G__g0"));
    }
    try testing.expectEqual(@as(u64, 33), original.vm.stats.externs - optimized.vm.stats.externs);
}

test "a guarded unit induction variable reaches its unsigned sentinel or stays still" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]u32{ 0x7fff_fffe, 0x8000_0001, 0x8000_0002, 0xffff_ffff }) |initial| {
        const limit: u32 = 0x8000_0001;
        const base: i32 = -0x7fff_fffc;
        const body = [_]I{
            .{ .i32_const = @bitCast(initial) }, .{ .local_set = 0 },
            .{ .i32_const = @bitCast(limit) },   .{ .local_set = 1 },
            .{ .i32_const = base },              .{ .local_set = 2 },
            .{ .i32_const = 5 },                 .{ .local_set = 3 },
            loop(&.{
                block(null, &.{
                    block(null, &.{ .{ .local_get = 0 }, .{ .local_get = 1 }, .i32_lt_u, .{ .br_if = 0 }, .{ .br = 1 } }),
                    .{ .global_get = 2 },
                    .{ .local_get = 0 },
                    .{ .local_get = 2 },
                    .i32_add,
                    .i32_add,
                    .{ .global_set = 2 },
                    .{ .local_get = 0 },
                    .{ .i32_const = 1 },
                    .i32_add,
                    .{ .local_set = 0 },
                }),
                .{ .local_get = 4 },
                .{ .i32_const = 1 },
                .i32_add,
                .{ .local_set = 4 },
                .{ .local_get = 3 },
                .{ .i32_const = -1 },
                .i32_add,
                .{ .local_tee = 3 },
                .{ .br_if = 0 },
            }),
            .{ .local_get = 0 },                 .{ .global_set = 3 },
        };
        var p = try runBody(arena.allocator(), &body, &.{.{ .count = 5, .ty = .i32 }});
        defer p.deinit();
        var i = initial;
        var sum: i32 = 0;
        for (0..5) |_| if (i < limit) {
            sum +%= @as(i32, @bitCast(i)) +% base;
            i += 1;
        };
        try testing.expectEqual(Value{ .int32 = sum }, p.global("__G__g2"));
        try testing.expectEqual(Value{ .int32 = @bitCast(i) }, p.global("__G__g3"));
    }
}

test "loops, br_table and select" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const labels = [_]u32{ 0, 1, 2 };
    // for i in 0..6: acc = acc * 10 + case(i % 5), where case is a br_table
    // with three cases and a default; then select picks by sign.
    const body = [_]I{
        loop(&.{
            block(null, &.{ // default → 7
                block(null, &.{ // 2 → 3
                    block(null, &.{ // 1 → 2
                        block(null, &.{ // 0 → 1
                            .{ .local_get = 0 },
                            .{ .i32_const = 5 },
                            .i32_rem_u,
                            .{ .br_table = .{ .labels = &labels, .default = 3 } },
                        }),
                        .{ .i32_const = 1 },
                        .{ .local_set = 2 },
                        .{ .br = 2 },
                    }),
                    .{ .i32_const = 2 },
                    .{ .local_set = 2 },
                    .{ .br = 1 },
                }),
                .{ .i32_const = 3 },
                .{ .local_set = 2 },
                .{ .br = 0 },
            }),
            // After the outer block: cases 0..2 arrive with local 2 set;
            // the default arrives with it unchanged from the last
            // iteration, so set it when it still holds the previous value.
            .{ .local_get = 0 },
            .{ .i32_const = 5 },
            .i32_rem_u,
            .{ .i32_const = 3 },
            .i32_ge_u,
            ifElse(null, &.{ .{ .i32_const = 7 }, .{ .local_set = 2 } }, null),
            .{ .local_get = 1 },
            .{ .i32_const = 10 },
            .i32_mul,
            .{ .local_get = 2 },
            .i32_add,
            .{ .local_set = 1 },
            .{ .local_get = 0 },
            .{ .i32_const = 1 },
            .i32_add,
            .{ .local_tee = 0 },
            .{ .i32_const = 6 },
            .i32_lt_s,
            .{ .br_if = 0 },
        }),
        .{ .local_get = 1 },
        .{ .global_set = 2 },
        // select(a, b, cond) with every operand form
        .{ .i32_const = 111 },
        .{ .i32_const = 222 },
        .{ .local_get = 1 },
        .{ .i32_const = 0 },
        .i32_lt_s,
        .select,
        .{ .local_get = 1 },
        .{ .local_get = 0 },
        .{ .local_get = 0 },
        .select,
        .i32_add,
        .{ .global_set = 3 },
    };
    const locals = [_]wasm.module.LocalGroup{.{ .count = 3, .ty = .i32 }};
    var p = try runBody(a, &body, &locals);
    defer p.deinit();
    // i = 0,1,2,3,4,5 → 1,2,3,7,7,1
    try testing.expectEqual(Value{ .int32 = 123771 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 222 + 123771 }, p.global("__G__g3"));
}

test "locals are zero on every call; unreachable traps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // local 0 is read before it is written, then left non-zero.
    const body = [_]I{
        .{ .local_get = 0 },  .{ .global_get = 3 }, .i32_add,             .{ .global_set = 3 },
        .{ .i32_const = 99 }, .{ .local_set = 0 },  .{ .global_get = 2 }, ifElse(null, &.{.unreachable_}, null),
    };
    const locals = [_]wasm.module.LocalGroup{.{ .count = 1, .ty = .i32 }};
    const mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &locals, &body);
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g3"));
    _ = p.vm.setVar("__G__g2", .{ .int32 = 1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
}

// ----------------------------------------------------------------------
//  Calls
// ----------------------------------------------------------------------

/// A module whose function 0 is the exported nullary `run`; the rest are
/// internal. `g0…g3` are i32 globals; one page of memory.
const Fn = struct { ty: FuncType, locals: []const wasm.module.LocalGroup = &.{}, body: []const I };

fn callModule(a: std.mem.Allocator, fns: []const Fn, table: []const u32, start: ?u32) !wasm.Module {
    const types = try a.alloc(FuncType, fns.len);
    const funcs = try a.alloc(u32, fns.len);
    const codes = try a.alloc(wasm.module.Code, fns.len);
    for (fns, 0..) |f, i| {
        types[i] = f.ty;
        funcs[i] = @intCast(i);
        codes[i] = .{ .locals = f.locals, .body = f.body };
    }
    const gs = try a.alloc(wasm.module.Global, 4);
    const exports = try a.alloc(wasm.module.Export, 5);
    for (gs, 0..) |*g, i| {
        g.* = .{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = try a.dupe(I, &.{.{ .i32_const = 0 }}) };
        exports[i] = .{ .name = try std.fmt.allocPrint(a, "g{d}", .{i}), .desc = .{ .global = @intCast(i) } };
    }
    exports[4] = .{ .name = "run", .desc = .{ .func = 0 } };
    var mod: wasm.Module = .{
        .types_ = types,
        .funcs = funcs,
        .codes = codes,
        .globals = gs,
        .exports = exports,
        .memories = try a.dupe(wasm.types.MemType, &.{.{ .min = 1, .max = 1 }}),
        .start = start,
    };
    if (table.len != 0) {
        mod.tables = try a.dupe(wasm.types.TableType, &.{.{ .elem = .funcref, .limits = .{ .min = @intCast(table.len + 2), .max = null } }});
        const refs = try a.alloc(I, table.len);
        for (refs, table) |*ref, f| ref.* = .{ .ref_func = f };
        mod.elements = try a.dupe(wasm.module.Element, &.{.{ .table_index = 0, .offset = try a.dupe(I, &.{.{ .i32_const = 1 }}), .init = refs }});
    }
    return mod;
}

const ii_i: FuncType = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} };
const i_i: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };

const optimizationsOff: translate_.Disable = blk: {
    var d: translate_.Disable = .{};
    for (std.meta.fields(translate_.Disable)) |field| @field(d, field.name) = true;
    break :blk d;
};

test "Fibonacci loop carries three operands through br, br_if and both br_table forms" {
    const triple = [_]ValType{ .i32, .i32, .i32 };
    const loop_type: FuncType = .{ .params = &triple, .results = &triple };
    const outer: FuncType = .{ .params = &.{}, .results = &triple };
    const branches = [_][]const I{
        &.{.{ .if_ = .{ .bt = .{ .type_index = 2 }, .then_body = &.{.{ .br = 1 }}, .else_body = null } }},
        &.{.{ .br_if = 0 }},
        &.{ .i32_eqz, .{ .br_table = .{ .labels = &.{ 0, 1 }, .default = 1 } } },
        &.{ .i32_eqz, .{ .br_table = .{ .labels = &.{ 0, 1, 0, 0, 0, 0 }, .default = 1 } } },
    };
    for (branches) |branch| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, I, &.{ &.{.{ .call = 1 }}, branch });
        var mod = try callModule(a, &.{
            .{ .ty = void_type, .body = &.{
                .{ .block = .{ .bt = .{ .type_index = 3 }, .body = &.{
                    .{ .i32_const = 0 },                                        .{ .i32_const = 1 }, .{ .i32_const = 10 },
                    .{ .loop = .{ .bt = .{ .type_index = 2 }, .body = body } },
                } } },
                .{ .global_set = 2 },
                .{ .global_set = 1 },
                .{ .global_set = 0 },
            } },
            // (a,b,n) -> (b,a+b,n-1,n-1). No declared locals.
            .{ .ty = .{ .params = &triple, .results = &.{ .i32, .i32, .i32, .i32 } }, .body = &.{
                .{ .local_get = 1 }, .{ .local_get = 0 }, .{ .local_get = 1 }, .i32_add,
                .{ .local_get = 2 }, .{ .i32_const = 1 }, .i32_sub,            .{ .local_get = 2 },
                .{ .i32_const = 1 }, .i32_sub,
            } },
        }, &.{}, null);
        mod.types_ = try std.mem.concat(a, FuncType, &.{ mod.types_, &.{ loop_type, outer } });
        for ([_]translate_.Disable{ .{}, optimizationsOff }) |disable| {
            var p = try loadWith(mod, null, disable);
            defer p.deinit();
            try testing.expect(try p.vm.runEvent("run"));
            try testing.expectEqual(Value{ .int32 = 55 }, p.global("__G__g0"));
            try testing.expectEqual(Value{ .int32 = 89 }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g2"));
        }
    }
}

test "br_table carries a pair from a loop to its own header or to the function return" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pair = [_]ValType{ .i32, .i32 };
    var mod = try callModule(a, &.{
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 5 }, .{ .global_set = 3 }, .{ .call = 1 }, .{ .global_set = 1 }, .{ .global_set = 0 },
        } },
        .{ .ty = .{ .params = &.{}, .results = &pair }, .body = &.{
            .{ .i32_const = 7 }, .{ .i32_const = 2 },
            .{ .loop = .{ .bt = .{ .type_index = 2 }, .body = &.{
                .{ .i32_const = 3 },                                                  .i32_add,
                .{ .global_get = 3 },                                                 .{ .i32_const = 1 },
                .i32_sub,                                                             .{ .global_set = 3 },
                .{ .global_get = 3 },                                                 .i32_eqz,
                .{ .br_table = .{ .labels = &.{ 0, 1, 0, 0, 0, 0 }, .default = 1 } },
            } } },
            .unreachable_,
        } },
    }, &.{}, null);
    mod.types_ = try std.mem.concat(a, FuncType, &.{ mod.types_, &.{.{ .params = &pair, .results = &.{.i64} }} });
    for ([_]bool{ true, false }) |chain| {
        var p = try loadWith(mod, null, .{ .jump_tables = chain });
        defer p.deinit();
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 7 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = 17 }, p.global("__G__g1"));
    }
}

test "self tail calls swap overlapping parameters and reinitialize locals at every entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 5001 }, .{ .i32_const = 42 }, .{ .i32_const = 73 }, .{ .call = 1 },
            .{ .global_set = 1 },   .{ .global_set = 0 },
        } },
        .{ .ty = .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{ .i32, .i32 } }, .locals = &.{.{ .ty = .i32, .count = 1 }}, .body = &.{
            .{ .local_get = 3 }, .{ .global_get = 2 }, .i32_add,            .{ .global_set = 2 },
            .{ .i32_const = 1 }, .{ .local_set = 3 },  .{ .local_get = 0 },
            ifElse(null, &.{
                .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .local_get = 2 }, .{ .local_get = 1 }, .{ .return_call = 1 },
            }, null),
            .{ .local_get = 1 }, .{ .local_get = 2 },
        } },
    }, &.{}, null);
    for ([_]bool{ false, true }) |disable_stack| {
        var p = try loadWith(mod, null, .{ .stack_return = disable_stack });
        defer p.deinit();
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 73 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = 42 }, p.global("__G__g1"));
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g2"));
        try testing.expect(p.vm.getVar("__frame_depth") == null);
    }
}

test "self tail entry recomputes projections of a changed i64 parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 5 }, .{ .i64_const = 0x100000009 }, .{ .call = 1 }, .{ .global_set = 0 } } },
        .{ .ty = .{ .params = &.{ .i32, .i64 }, .results = &.{.i32} }, .body = &.{
            .{ .local_get = 0 },
            ifElse(null, &.{
                .{ .local_get = 0 },   .{ .i32_const = 1 },           .i32_sub,
                .{ .local_get = 1 },   .{ .i64_const = 0x100000001 }, .i64_add,
                .{ .return_call = 1 },
            }, null),
            .{ .local_get = 1 },
            .i32_wrap_i64,
            block(null, &.{}),
            .{ .local_get = 1 },
            .i32_wrap_i64,
            .i32_add,
        } },
    }, &.{}, null);
    for ([_]translate_.Disable{ .{}, .{ .local_projections = true, .narrowing = true } }) |disable| {
        var p = try loadWith(mod, null, disable);
        defer p.deinit();
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 28 }, p.global("__G__g0"));
    }
}

test "mutual tail calls forward the original call site through direct and indirect dispatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |indirect| {
        // even -> odd has a constant index, odd -> even a dynamic one.
        const even_tail: []const I = if (indirect) &.{ .{ .i32_const = 2 }, .{ .return_call_indirect = .{ .type_index = 1 } } } else &.{.{ .return_call = 2 }};
        const odd_tail: []const I = if (indirect) &.{ .{ .global_get = 3 }, .{ .return_call_indirect = .{ .type_index = 2 } } } else &.{.{ .return_call = 1 }};
        const subtract: []const I = if (indirect)
            &.{ .{ .local_get = 0 }, .{ .local_get = 1 }, .{ .i32_const = 3 }, .{ .return_call_indirect = .{ .type_index = 3 } } }
        else
            &.{ .{ .local_get = 0 }, .{ .local_get = 1 }, .{ .return_call = 4 } };
        const dec = [_]I{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub };
        const mod = try callModule(a, &.{
            .{ .ty = void_type, .body = &.{
                .{ .i32_const = 5000 }, .{ .call = 1 },      .{ .global_set = 0 },
                .{ .i32_const = 5000 }, .{ .call = 2 },      .{ .global_set = 1 },
                .{ .i32_const = 16 },   .{ .i32_const = 3 }, .{ .call = 3 },
                .{ .global_set = 2 },
            } },
            .{ .ty = i_i, .body = &.{
                .{ .local_get = 0 }, ifElse(null, try std.mem.concat(a, I, &.{ &dec, even_tail }), null), .{ .i32_const = 1 },
            } },
            .{ .ty = i_i, .body = &.{
                .{ .local_get = 0 }, ifElse(null, try std.mem.concat(a, I, &.{ &dec, odd_tail }), null), .{ .i32_const = 0 },
            } },
            .{ .ty = ii_i, .body = subtract },
            .{ .ty = ii_i, .body = &.{ .{ .local_get = 0 }, .{ .local_get = 1 }, .i32_sub } },
        }, if (indirect) &.{ 1, 2, 4 } else &.{}, null);
        for ([_]translate_.Disable{ .{}, .{ .direct_table_calls = true }, optimizationsOff }) |disable| {
            var p = try loadWith(mod, null, disable);
            defer p.deinit();
            _ = p.vm.setVar("__G__g3", .{ .int32 = 1 });
            try testing.expect(try p.vm.runEvent("run"));
            try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g0"));
            try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int32 = 13 }, p.global("__G__g2"));
            try testing.expect(p.vm.getVar("__frame_depth") == null);
            if (indirect) for ([_]i32{ 0, 3 }, 0..) |bad, i| {
                _ = p.vm.setVar("__G__g3", .{ .int32 = bad });
                _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
                try testing.expect(try p.vm.runEvent("run"));
                try testing.expectEqual(Value{ .int32 = -1 }, p.global("__G__g0"));
                try testing.expectEqual(i + 1, p.vm.logs.items.len);
                try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[i].level);
                try testing.expectEqualStrings("wasdon: WebAssembly trap (unreachable executed or invalid function reference)", p.vm.logs.items[i].text);
            };
        }
    }
}

test "a normal call in a tail-call cycle saves live locals and block operands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mod = try callModule(a, &.{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 8 }, .{ .call = 1 }, .{ .global_set = 0 } } },
        .{ .ty = i_i, .locals = &.{.{ .ty = .i32, .count = 1 }}, .body = &.{
            .{ .local_get = 0 }, .i32_eqz,            ifElse(null, &.{ .{ .i32_const = 3 }, .return_ }, null),
            .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_mul,
            .{ .local_set = 1 }, .{ .local_get = 0 }, .{ .i32_const = 7 },
            .i32_add,            .{ .local_get = 0 }, .{ .i32_const = 1 },
            .i32_sub,
            .{ .loop = .{ .bt = .{ .type_index = 3 }, .body = &.{
                .{ .block = .{ .bt = .{ .type_index = 3 }, .body = &.{ .{ .call = 2 }, .i32_add } } },
            } } },
            .{ .local_get = 1 }, .i32_add,
        } },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .return_call = 1 } } },
    }, &.{}, null);
    mod.types_ = try std.mem.concat(a, FuncType, &.{ mod.types_, &.{ii_i} });
    var p = try load(mod, .{ .version = 1, .options = .{ .call_stack_size = 8 } });
    defer p.deinit();
    try testing.expect(try p.vm.runEvent("run"));
    try testing.expectEqual(Value{ .int32 = 167 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
}

test "tail calls to WASI shims and host externs return to the original caller" {
    const mod: wasm.Module = .{
        .types_ = &.{ void_type, i_i },
        .imports = &.{
            .{ .module = "wasi_snapshot_preview1", .name = "fd_close", .desc = .{ .func = 1 } },
            .{ .module = "env", .name = "SystemMath.__Abs__SystemInt32__SystemInt32", .desc = .{ .func = 1 } },
        },
        .funcs = &.{ 0, 1, 1, 0, 1 },
        .tables = &.{.{ .elem = .funcref, .limits = .{ .min = 1, .max = null } }},
        .elements = &.{.{ .table_index = 0, .offset = &.{.{ .i32_const = 0 }}, .init = &.{.{ .ref_func = 1 }} }},
        .codes = &.{
            .{ .locals = &.{}, .body = &.{.{ .return_call = 5 }} },
            .{ .locals = &.{}, .body = &.{ .{ .local_get = 0 }, .{ .return_call = 0 } } },
            .{ .locals = &.{}, .body = &.{ .{ .atomic = .{ .op = 3 } }, .{ .local_get = 0 }, .{ .return_call = 1 } } },
            .{ .locals = &.{}, .body = &.{
                .{ .i32_const = 2 },   .{ .call = 3 }, .{ .global_set = 0 },
                .{ .i32_const = -91 }, .{ .call = 4 }, .{ .i32_const = -7 },
                .{ .call = 6 },        .i32_add,       .{ .global_set = 1 },
            } },
            .{ .locals = &.{}, .body = &.{ .{ .local_get = 0 }, .{ .global_get = 0 }, .{ .return_call_indirect = .{ .type_index = 1 } } } },
        },
        .globals = &.{
            .{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = -1 }} },
            .{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = -1 }} },
        },
        .exports = &.{ .{ .name = "run", .desc = .{ .func = 2 } }, .{ .name = "wasi", .desc = .{ .global = 0 } }, .{ .name = "host", .desc = .{ .global = 1 } } },
    };
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expect(try p.vm.runEvent("run"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__wasi"));
    try testing.expectEqual(Value{ .int32 = 98 }, p.global("__G__host"));
}

test "multi-value tail returns preserve overlapping return registers on every branch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pair: FuncType = .{ .params = &.{}, .results = &.{ .i32, .i32 } };
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .call = 1 }, .{ .global_set = 1 }, .{ .global_set = 0 } } },
        .{ .ty = pair, .body = &.{.{ .return_call = 2 }} },
        .{ .ty = pair, .body = &.{
            .{ .i32_const = 17 }, .{ .call = 3 }, .drop, .{ .global_get = 3 }, .{ .br_if = 0 },
            .{ .i32_const = 11 }, .i32_add,
        } },
        .{ .ty = pair, .body = &.{ .{ .i32_const = 31 }, .{ .i32_const = 2 } } },
    }, &.{}, null);
    var p = try load(mod, null);
    defer p.deinit();
    for ([_]i32{ 0, 1 }) |branch| {
        _ = p.vm.setVar("__G__g3", .{ .int32 = branch });
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 17 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = if (branch == 0) 42 else 31 }, p.global("__G__g1"));
    }
}

fn refTable(ty: wasm.types.RefType, min: u32, max: ?u64) wasm.types.TableType {
    return .{ .elem = ty, .limits = .{ .min = min, .max = max } };
}

test "indirect tail call on table one returns a funcref and i32 through a typed block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pair: []const ValType = &.{ .funcref, .i32 };
    const returns_pair: FuncType = .{ .params = &.{}, .results = pair };
    var mod = try callModule(a, &.{
        .{ .ty = void_type, .locals = &.{.{ .ty = .i32, .count = 1 }}, .body = &.{
            .{ .i32_const = 0 },                                         .{ .call = 1 },
            .{ .block = .{ .bt = .{ .type_index = 4 }, .body = &.{} } }, .{ .global_set = 0 },
            .{ .table_set = 1 },                                         .{ .i32_const = 0 },
            .{ .call_indirect = .{ .type_index = 3, .table = 1 } },      .{ .global_set = 1 },
            .{ .i32_const = 1 },
            .{ .block = .{ .bt = .{ .type_index = 5 }, .body = &.{
                .drop, .{ .i32_const = 777 }, .{ .ref_func = 3 },
            } } },
            .drop,                                                       .{ .local_set = 0 },
            .{ .local_get = 0 },                                         .{ .global_set = 3 },
        } },
        .{ .ty = returns_pair, .body = &.{ .{ .global_get = 2 }, .{ .return_call_indirect = .{ .type_index = 2, .table = 1 } } } },
        .{ .ty = returns_pair, .body = &.{ .{ .ref_func = 3 }, .{ .i32_const = 42 } } },
        .{ .ty = .{ .params = &.{}, .results = &.{.i32} }, .body = &.{.{ .i32_const = 17 }} },
    }, &.{}, null);
    mod.types_ = try std.mem.concat(a, FuncType, &.{ mod.types_, &.{ .{ .params = pair, .results = pair }, .{ .params = &.{.i32}, .results = &.{ .i32, .funcref } } } });
    mod.tables = &.{ refTable(.externref, 0, null), refTable(.funcref, 1, null) };
    mod.elements = &.{.{ .table_index = 1, .offset = &.{.{ .i32_const = 0 }}, .init = &.{.{ .ref_func = 2 }} }};
    for ([_]translate_.Disable{ .{}, optimizationsOff }) |disable| {
        var p = try loadWith(mod, null, disable);
        defer p.deinit();
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 42 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = 17 }, p.global("__G__g1"));
        try testing.expectEqual(Value{ .int32 = 777 }, p.global("__G__g3"));
    }
}

test "funcref globals, recursive frames and typed selects preserve the trampoline" {
    const mod: wasm.Module = .{
        .types_ = &.{ void_type, .{ .params = &.{ .funcref, .i32 }, .results = &.{.funcref} }, .{ .params = &.{}, .results = &.{.i32} } },
        .funcs = &.{ 0, 1, 2 },
        .exports = &.{.{ .name = "run", .desc = .{ .func = 0 } }},
        .globals = &.{
            .{ .ty = .{ .valtype = .funcref, .mut = .immutable }, .init = &.{.{ .ref_func = 2 }} },
            .{ .ty = .{ .valtype = .funcref, .mut = .mutable }, .init = &.{.{ .ref_null = .funcref }} },
            .{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = -1 }} },
        },
        .tables = &.{refTable(.funcref, 1, 1)},
        .elements = &.{.{ .mode = .declarative, .init = &.{.{ .ref_func = 2 }} }},
        .codes = &.{
            .{ .locals = &.{.{ .ty = .funcref, .count = 1 }}, .body = &.{
                .{ .local_get = 0 },                                                              .ref_is_null,
                ifElse(null, &.{ .{ .global_get = 0 }, .{ .local_set = 0 } }, &.{.unreachable_}), .{ .local_get = 0 },
                .{ .i32_const = 4 },                                                              .{ .call = 1 },
                .{ .global_set = 1 },                                                             .{ .i32_const = 0 },
                .{ .global_get = 1 },                                                             .{ .table_set = 0 },
                .{ .i32_const = 0 },                                                              .{ .call_indirect = .{ .type_index = 2 } },
                .{ .global_set = 2 },
            } },
            .{ .locals = &.{}, .body = &.{
                .{ .local_get = 1 },
                ifElse(null, &.{ .{ .ref_null = .funcref }, .{ .local_get = 1 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 1 }, .drop }, null),
                .{ .local_get = 0 },
                .{ .ref_null = .funcref },
                .{ .local_get = 1 },
                .{ .select_t = &.{.funcref} },
            } },
            .{ .locals = &.{}, .body = &.{ .{ .i32_const = 42 }, .{ .i32_const = 17 }, .{ .global_get = 1 }, .ref_is_null, .i32_eqz, .{ .select_t = &.{.i32} } } },
        },
    };
    var p = try load(mod, unrolled(0));
    defer p.deinit();
    for (0..2) |_| {
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 42 }, p.global("__G__g2"));
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
    }
}

test "imported externref table, host object results and passive global.get retain object identity" {
    const mod: wasm.Module = .{
        .types_ = &.{ .{ .params = &.{ .externref, .i32 }, .results = &.{.externref} }, void_type },
        .imports = &.{
            .{ .module = "env", .name = "SystemObjectArray.__Get__SystemInt32__SystemObject", .desc = .{ .func = 0 } },
            .{ .module = "env", .name = "input", .desc = .{ .global = .{ .valtype = .externref, .mut = .immutable } } },
            .{ .module = "env", .name = "refs", .desc = .{ .table = refTable(.externref, 1, 5) } },
        },
        .funcs = &.{1},
        .exports = &.{.{ .name = "run", .desc = .{ .func = 1 } }},
        .globals = &.{
            .{ .ty = .{ .valtype = .externref, .mut = .mutable }, .init = &.{.{ .global_get = 0 }} },
            .{ .ty = .{ .valtype = .externref, .mut = .mutable }, .init = &.{.{ .ref_null = .externref }} },
        },
        .elements = &.{.{ .mode = .passive, .ty = .externref, .init = &.{.{ .global_get = 0 }} }},
        .codes = &.{.{ .locals = &.{.{ .count = 1, .ty = .externref }}, .body = &.{
            .{ .global_get = 1 },                          .{ .i32_const = 0 }, .{ .call = 0 },       .{ .local_set = 0 },
            .{ .local_get = 0 },                           .{ .i32_const = 2 }, .{ .table_grow = 0 }, .drop,
            .{ .i32_const = 1 },                           .{ .table_get = 0 }, .{ .i32_const = 0 },  .{ .table_get = 0 },
            .{ .local_get = 0 },                           .ref_is_null,        .i32_eqz,             .{ .select_t = &.{.externref} },
            .{ .global_set = 2 },                          .{ .i32_const = 1 }, .{ .global_get = 2 }, .{ .i32_const = 2 },
            .{ .table_fill = 0 },                          .{ .i32_const = 2 }, .{ .i32_const = 1 },  .{ .i32_const = 1 },
            .{ .table_copy = .{ .dst = 0, .src = 0 } },    .{ .i32_const = 1 }, .{ .i32_const = 0 },  .{ .i32_const = 1 },
            .{ .table_init = .{ .elem = 0, .table = 0 } },
        } }},
    };
    var p = try load(mod, null);
    defer p.deinit();
    const input = try p.vm.newArray("SystemObjectArray", 1);
    const obj = Value{ .object = try p.vm.newObject("UnityEngineGameObject") };
    input.values[0] = obj;
    const initial = try p.vm.newArray("SystemObjectArray", 1);
    _ = p.vm.setVar("__G__imp_input", .{ .array = input });
    _ = p.vm.setVar("__table_0", .{ .array = initial });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(obj, p.global("__G__g2"));
    const refs = p.global("__table_0").array.values;
    try testing.expectEqual(@as(usize, 3), refs.len);
    try testing.expectEqual(Value.null_, refs[0]);
    try testing.expectEqual(Value{ .array = input }, refs[1]);
    try testing.expectEqual(obj, refs[2]);
}

test "mutations of table one, overlap in both directions and cross-table dispatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try callModule(arena.allocator(), &.{
        .{
            .ty = void_type,
            .body = &.{
                // Start with A B C _, then copy A B C one slot to the right.
                .{ .i32_const = 1 },                        .{ .i32_const = 0 },                                    .{ .i32_const = 3 },                                    .{ .table_copy = .{ .dst = 1, .src = 1 } },
                .{ .i32_const = 3 },                        .{ .call_indirect = .{ .type_index = 1, .table = 1 } }, .{ .global_set = 0 },
                // Copy back to the left. Table one is now A B C C.
                                                  .{ .i32_const = 0 },
                .{ .i32_const = 1 },                        .{ .i32_const = 3 },                                    .{ .table_copy = .{ .dst = 1, .src = 1 } },             .{ .i32_const = 0 },
                .{ .i32_const = 0 },                        .{ .i32_const = 3 },                                    .{ .table_copy = .{ .dst = 0, .src = 1 } },             .{ .i32_const = 0 },
                .{ .call_indirect = .{ .type_index = 1 } }, .{ .global_set = 1 },                                   .{ .i32_const = 1 },                                    .{ .call_indirect = .{ .type_index = 1 } },
                .{ .global_set = 2 },
                // Change a constant-index target twice, then call it.
                                      .{ .i32_const = 0 },                                    .{ .ref_func = 3 },                                     .{ .i32_const = 3 },
                .{ .table_fill = 1 },                       .{ .i32_const = 0 },                                    .{ .i32_const = 1 },                                    .{ .table_get = 0 },
                .{ .table_set = 1 },                        .{ .i32_const = 0 },                                    .{ .call_indirect = .{ .type_index = 1, .table = 1 } }, .{ .global_set = 3 },
            },
        },
        .{ .ty = .{ .params = &.{}, .results = &.{.i32} }, .body = &.{.{ .i32_const = 10 }} },
        .{ .ty = .{ .params = &.{}, .results = &.{.i32} }, .body = &.{.{ .i32_const = 20 }} },
        .{ .ty = .{ .params = &.{}, .results = &.{.i32} }, .body = &.{.{ .i32_const = 30 }} },
    }, &.{}, null);
    mod.tables = &.{ refTable(.funcref, 3, null), refTable(.funcref, 4, null), refTable(.externref, 2, null) };
    mod.elements = &.{.{ .table_index = 1, .offset = &.{.{ .i32_const = 0 }}, .init = &.{ .{ .ref_func = 1 }, .{ .ref_func = 2 }, .{ .ref_func = 3 } } }};
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 30 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 10 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 20 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 20 }, p.global("__G__g3"));
}

test "growing an imported table updates its aliases and respects their limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try callModule(arena.allocator(), &.{.{ .ty = void_type, .body = &.{
        .{ .ref_null = .externref }, .{ .i32_const = 1 },  .{ .table_grow = 0 },        .{ .global_set = 0 },
        .{ .table_size = 1 },        .{ .global_set = 1 }, .{ .ref_null = .externref }, .{ .i32_const = 1 },
        .{ .table_grow = 0 },        .{ .global_set = 2 }, .{ .table_size = 2 },        .{ .global_set = 3 },
    } }}, &.{}, null);
    mod.imports = &.{
        .{ .module = "env", .name = "a", .desc = .{ .table = refTable(.externref, 1, 3) } },
        .{ .module = "env", .name = "b", .desc = .{ .table = refTable(.externref, 1, 2) } },
        .{ .module = "env", .name = "c", .desc = .{ .table = refTable(.externref, 1, 1) } },
    };
    var p = try load(mod, null);
    defer p.deinit();
    const shared = Value{ .array = try p.vm.newArray("SystemObjectArray", 1) };
    _ = p.vm.setVar("__table_0", shared);
    _ = p.vm.setVar("__table_1", shared);
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = -1 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g3"));
    try testing.expectEqual(p.global("__table_0"), p.global("__table_1"));
}

test "table.grow returns the old size, initializes the suffix and rejects unsigned overflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{
            .{ .table_size = 0 }, .{ .ref_func = 1 },                         .{ .i32_const = 2 },       .{ .table_grow = 0 },      .i32_add,             .{ .global_set = 0 },
            .{ .i32_const = 2 },  .{ .call_indirect = .{ .type_index = 1 } }, .{ .global_set = 1 },      .{ .ref_null = .funcref }, .{ .i32_const = 1 },  .{ .table_grow = 0 },
            .drop,                .{ .i32_const = 3 },                        .{ .table_get = 0 },       .ref_is_null,              .{ .global_set = 2 }, .{ .ref_func = 1 },
            .{ .i32_const = 1 },  .{ .table_grow = 0 },                       .{ .ref_null = .funcref }, .{ .i32_const = -1 },      .{ .table_grow = 0 }, .i32_add,
            .{ .global_set = 3 },
        } },
        .{ .ty = .{ .params = &.{}, .results = &.{.i32} }, .body = &.{.{ .i32_const = 88 }} },
    }, &.{}, null);
    mod.tables = &.{refTable(.funcref, 1, 4)};
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 88 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = -2 }, p.global("__G__g3"));
    try testing.expectEqual(Value{ .int32 = 4 }, p.global("__table_0_size"));
}

test "binary reference operations initialize a passive segment then drop it" {
    // Types () -> i32 and () -> (). Function 0 returns 37. Function 1
    // runs the encoded sequence against table 1 and records its progress.
    const body = "\x00" ++
        "\x41\x00\x41\x00\x41\x01\xfc\x0c\x00\x01" ++ // table.init 0 1
        "\x41\x00\x11\x00\x01\x24\x00" ++ // call_indirect (type 0) (table 1)
        "\xfc\x0d\x00\xfc\x0d\x00" ++ // dropping twice is idempotent
        "\x41\x01\x41\x00\x41\x00\xfc\x0c\x00\x01" ++ // empty source, end of destination
        "\x02\x70\xd0\x70\xd2\x00\x41\x00\x1c\x01\x70\x0b" ++ // block and select funcref
        "\xd1\x45\x24\x01" ++ // non-null -> progress = 1
        "\x41\x00\x41\x00\x41\x01\xfc\x0c\x00\x01\x0b"; // trapped read after drop
    const binary = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x08\x02\x60\x00\x01\x7f\x60\x00\x00" ++
        "\x03\x03\x02\x00\x01" ++
        "\x04\x07\x02\x6f\x00\x00\x70\x00\x01" ++
        "\x06\x0b\x02\x7f\x01\x41\x00\x0b\x7f\x01\x41\x00\x0b" ++
        "\x07\x07\x01\x03run\x00\x01" ++
        "\x09\x0b\x02\x05\x70\x01\xd2\x00\x0b\x03\x00\x01\x00" ++
        "\x0a" ++ [_]u8{7 + body.len} ++ "\x02\x04\x00\x41\x25\x0b" ++ [_]u8{body.len} ++ body;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try wasm.parseModule(arena.allocator(), binary);
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(Value{ .int32 = 37 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g1"));
}

test "null and wrong-signature funcrefs trap after dynamic insertion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]I{ .{ .ref_null = .funcref }, .{ .ref_func = 1 } }, 0..) |ref, i| {
        var mod = try callModule(arena.allocator(), &.{
            .{
                .ty = void_type,
                .body = &.{
                    .{ .i32_const = 0 },  ref,                                        .{ .table_set = 0 },
                    .{ .i32_const = 0 },  .{ .table_get = 0 },                        .ref_is_null,
                    .{ .global_set = 0 }, .{ .i32_const = 0 },                        .{ .call_indirect = .{ .type_index = 0 } },
                    .{ .i32_const = 42 }, .{ .global_set = 1 },
                    // Makes the second signature reachable to the dispatch planner.
                                          .{ .i32_const = 1 },
                    .{ .i32_const = 0 },  .{ .call_indirect = .{ .type_index = 1 } }, .drop,
                },
            },
            .{ .ty = i_i, .body = &.{.{ .local_get = 0 }} },
        }, &.{}, null);
        mod.tables = &.{refTable(.funcref, 1, null)};
        mod.elements = &.{.{ .mode = .declarative, .init = &.{.{ .ref_func = 1 }} }};
        var p = try load(mod, null);
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = @intFromBool(i == 0) }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g1"));
        try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
    }
}

test "indirect host calls preserve externrefs across recursive calls" {
    const ref_i_ref: FuncType = .{ .params = &.{ .externref, .i32 }, .results = &.{.externref} };
    const mod: wasm.Module = .{
        .types_ = &.{ ref_i_ref, void_type },
        .imports = &.{
            .{ .name = "SystemObjectArray.__Get__SystemInt32__SystemObject", .module = "env", .desc = .{ .func = 0 } },
            .{ .name = "objects", .module = "env", .desc = .{ .global = .{ .valtype = .externref, .mut = .immutable } } },
        },
        .funcs = &.{ 1, 0 },
        .exports = &.{.{ .name = "run", .desc = .{ .func = 1 } }},
        .tables = &.{refTable(.funcref, 1, null)},
        .globals = &.{.{ .ty = .{ .valtype = .externref, .mut = .mutable }, .init = &.{.{ .ref_null = .externref }} }},
        .elements = &.{.{ .mode = .declarative, .init = &.{.{ .ref_func = 0 }} }},
        .codes = &.{
            .{ .locals = &.{}, .body = &.{
                .{ .i32_const = 0 },                        .{ .ref_func = 0 },  .{ .table_set = 0 },
                .{ .global_get = 0 },                       .{ .i32_const = 0 }, .{ .i32_const = 0 },
                .{ .call_indirect = .{ .type_index = 0 } }, .{ .i32_const = 3 }, .{ .call = 2 },
                .{ .global_set = 1 },
            } },
            .{ .locals = &.{}, .body = &.{
                .{ .local_get = 1 },
                ifElse(null, &.{ .{ .ref_null = .externref }, .{ .local_get = 1 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 2 }, .drop }, null),
                .{ .local_get = 0 },
            } },
        },
    };
    var p = try load(mod, unrolled(0));
    defer p.deinit();
    const arr = try p.vm.newArray("SystemObjectArray", 1);
    arr.values[0] = .{ .object = try p.vm.newObject("UnityEngineTransform") };
    _ = p.vm.setVar("__G__imp_objects", .{ .array = arr });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(arr.values[0], p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
}

test "each table mutation blocks constant-index devirtualization for its destination" {
    const zero: I = .{ .i32_const = 0 };
    const one: I = .{ .i32_const = 1 };
    const replacement: I = .{ .ref_func = 2 };
    const changes = [_][]const I{
        &.{ zero, replacement, .{ .table_set = 0 } },
        &.{ zero, replacement, one, .{ .table_fill = 0 } },
        &.{ zero, one, one, .{ .table_copy = .{ .dst = 0, .src = 0 } } },
        &.{ zero, zero, one, .{ .table_init = .{ .table = 0, .elem = 1 } } },
        &.{ replacement, zero, .{ .table_grow = 0 }, .drop },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (changes, 0..) |change, k| {
        var code: std.ArrayList(I) = .empty;
        // A write in a nested body must also disqualify the outer call.
        try code.appendSlice(a, &.{ one, ifElse(null, change, null), zero, .{ .call_indirect = .{ .type_index = 1 } }, .{ .global_set = 0 } });
        const result: FuncType = .{ .params = &.{}, .results = &.{.i32} };
        var mod = try callModule(a, &.{
            .{ .ty = void_type, .body = code.items },
            .{ .ty = result, .body = &.{one} },
            .{ .ty = result, .body = &.{.{ .i32_const = 2 }} },
        }, &.{}, null);
        mod.tables = &.{refTable(.funcref, 2, 3)};
        mod.elements = &.{
            .{ .offset = &.{zero}, .init = &.{ .{ .ref_func = 1 }, replacement } },
            .{ .mode = .passive, .init = &.{replacement} },
        };
        var p = try load(mod, null);
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (k + 1 == changes.len) 1 else 2 }, p.global("__G__g0"));
        const rewritten = try @import("callgraph.zig").directTableCalls(a, mod, 0);
        try testing.expectEqual(I.call_indirect, std.meta.activeTag(rewritten[0].body[3]));
    }
}

fn tableLookups(vm: *Vm) !u64 {
    for (try vm.profile()) |ext| if (std.mem.eql(u8, ext.text, "SystemUInt32Array.__Get__SystemInt32__SystemUInt32")) return ext.count;
    return 0;
}

test "linking remaps ref.func in globals, segments and bodies with imported table offsets" {
    const mod: wasm.Module = .{
        .types_ = &.{ .{ .params = &.{}, .results = &.{.i32} }, i_i, void_type },
        .imports = &.{
            .{ .module = "env", .name = "answer", .desc = .{ .func = 0 } },
            .{ .module = "env", .name = "SystemMath.__Abs__SystemInt32__SystemInt32", .desc = .{ .func = 1 } },
            .{ .module = "env", .name = "offset", .desc = .{ .global = .{ .valtype = .i32, .mut = .immutable } } },
        },
        .funcs = &.{2},
        .globals = &.{
            .{ .ty = .{ .valtype = .funcref, .mut = .immutable }, .init = &.{.{ .ref_func = 0 }} },
            .{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = -1 }} },
        },
        .tables = &.{refTable(.funcref, 3, null)},
        .elements = &.{
            .{ .offset = &.{.{ .global_get = 0 }}, .init = &.{.{ .ref_func = 0 }} },
            .{ .mode = .passive, .init = &.{.{ .global_get = 1 }} },
        },
        .exports = &.{.{ .name = "run", .desc = .{ .func = 2 } }},
        .codes = &.{.{ .locals = &.{}, .body = &.{
            .{ .i32_const = 0 },                           .{ .ref_func = 0 },                         .{ .table_set = 0 },
            .{ .i32_const = 2 },                           .{ .i32_const = 0 },                        .{ .i32_const = 1 },
            .{ .table_init = .{ .elem = 1, .table = 0 } }, .{ .i32_const = 0 },                        .{ .call_indirect = .{ .type_index = 0 } },
            .{ .i32_const = 1 },                           .{ .call_indirect = .{ .type_index = 0 } }, .i32_add,
            .{ .i32_const = 2 },                           .{ .call_indirect = .{ .type_index = 0 } }, .i32_add,
            .{ .global_set = 2 },
        } }},
    };
    var p = try load(mod, .{ .version = 1, .imports = &.{.{ .pattern = "env.answer", .returns = 27 }} });
    defer p.deinit();
    _ = p.vm.setVar("__G__imp_offset", .{ .int32 = 1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 81 }, p.global("__G__g2"));
}

test "out-of-bounds table operations trap before modifying a destination" {
    const zero: I = .{ .i32_const = 0 };
    const one: I = .{ .i32_const = 1 };
    const two: I = .{ .i32_const = 2 };
    const neg: I = .{ .i32_const = -1 };
    const nullref: I = .{ .ref_null = .funcref };
    const copy: I = .{ .table_copy = .{ .src = 0, .dst = 0 } };
    const init: I = .{ .table_init = .{ .elem = 0, .table = 0 } };
    const cases = [_][]const I{
        &.{ neg, .{ .table_get = 0 }, .drop },
        &.{ one, nullref, .{ .table_set = 0 } },
        &.{ zero, nullref, two, .{ .table_fill = 0 } },
        &.{ neg, nullref, two, .{ .table_fill = 0 } },
        &.{ zero, nullref, neg, .{ .table_fill = 0 } },
        &.{ two, nullref, zero, .{ .table_fill = 0 } },
        &.{ one, zero, one, copy },
        &.{ zero, one, one, copy },
        &.{ neg, one, zero, copy },
        &.{ zero, zero, neg, copy },
        // An active segment was dropped by instantiation. Even when n=0
        // its source offset must be within its current length.
        &.{ zero, one, zero, init },
        &.{ zero, zero, one, init },
        &.{ zero, zero, one, .{ .table_init = .{ .elem = 1, .table = 0 } } },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (cases) |ops| {
        var code: std.ArrayList(I) = .empty;
        try code.appendSlice(arena.allocator(), ops);
        try code.appendSlice(arena.allocator(), &.{ one, .{ .global_set = 0 } });
        var mod = try callModule(arena.allocator(), &.{
            .{ .ty = void_type, .body = code.items }, .{ .ty = void_type, .body = &.{} },
        }, &.{}, null);
        mod.tables = &.{refTable(.funcref, 1, 1)};
        mod.elements = &.{
            .{ .offset = &.{zero}, .init = &.{.{ .ref_func = 1 }} },
            .{ .mode = .declarative, .init = &.{.{ .ref_func = 0 }} },
        };
        var p = try load(mod, null);
        defer p.deinit();
        if (ops[ops.len - 1] == .table_fill) {
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
        } else try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g0"));
        try testing.expectEqual(p.global("__ref_1"), try udon.externs.arrayGet(p.vm, p.global("__table_0").array, 0));
    }
}

test "active elements cannot extend a table or publish a failed instance" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 1 }, .{ .global_set = 0 } } },
    }, &.{}, null);
    mod.tables = &.{refTable(.funcref, 1, 8)};
    mod.elements = &.{.{ .offset = &.{.{ .i32_const = 1 }}, .init = &.{.{ .ref_func = 0 }} }};
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(Value{ .boolean = false }, p.global("__inited"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g0"));
    try testing.expectEqual(@as(u32, 1), p.global("__table_0").array.len);
}

const Catch = wasm.instruction.Catch;

fn legacy(bt: wasm.types.BlockType, body: []const I, catches: []const Catch) I {
    return .{ .try_ = .{ .bt = bt, .body = body, .catches = catches } };
}

fn caught(tag: ?u32, body: []const I) Catch {
    return .{ .tag = tag, .target = .{ .body = body } };
}

fn tableTry(body: []const I, clauses: []const Catch) I {
    return .{ .try_table = .{ .bt = .empty, .body = body, .catches = clauses } };
}

test "EH: typed payloads, imported tag, empty catch, and normal result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Exercise the binary decoder on the same bodies that are checked and executed.
    var reader = wasm.Reader.init(&.{
        0x06, 0x40, // try
        0x41, 11,
        0x42, 22,
        0x43, 0,
        0,    0x60,
        0x40, 0x44,
        0,    0,
        0,    0,
        0,    0,
        0x12, 0x40,
        0x08, 1, 0x07, 1, // throw (11, 22, 3.5, 4.5); catch
        0x24, 3, 0x24, 2,
        0x24, 1, 0x24, 0,
        0x0b,
        0x06, 0x7f, 0x08, 0, 0x07, 0, 0x41, 12, 0x0b, // imported, nullary tag
        0x06, 0x7f, 0x41, 13,   0x19, 0x41, 0, 0x0b, // successful try (result i32)
        0x6a, 0x24, 4,    0x0b,
    });
    var mod = try simpleModule(arena.allocator(), &.{ .i32, .i64, .f32, .f64, .i32 }, &.{}, try wasm.decodeExpr(arena.allocator(), &reader));
    mod.types_ = &.{ void_type, .{ .params = &.{ .i32, .i64, .f32, .f64 }, .results = &.{} } };
    mod.imports = &.{.{ .module = "env", .name = "error", .desc = .{ .tag = 0 } }};
    mod.tags = &.{1};
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 11 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int64 = 22 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .single = 3.5 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .double = 4.5 }, p.global("__G__g3"));
    try testing.expectEqual(Value{ .int32 = 25 }, p.global("__G__g4"));
}

test "EH: direct and indirect callees propagate through mismatching tags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{legacy(.empty, &.{.{ .call = 1 }}, &.{caught(null, &.{ .{ .i32_const = 88 }, .{ .global_set = 0 } })})} },
        .{ .ty = void_type, .body = &.{legacy(.empty, &.{.{ .call = 2 }}, &.{caught(0, &.{.unreachable_})})} },
        .{ .ty = void_type, .body = &.{ .{ .global_get = 1 }, .{ .i32_const = 1 }, .i32_add, .{ .call_indirect = .{ .type_index = 0 } } } },
        .{ .ty = void_type, .body = &.{.{ .throw_ = 1 }} },
    };
    var mod = try callModule(arena.allocator(), &fns, &.{3}, null);
    mod.tags = &.{ 0, 0 };
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 88 }, p.global("__G__g0"));
    try testing.expectEqual(@as(usize, 0), p.vm.logs.items.len);
}

test "exception payload preserves both vector words through an exception table and tail transfer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const vector = I{ .simd = .{ .op = .v128_const, .bytes = @bitCast([2]u64{ 37, 91 }) } };
    const fns = [_]Fn{
        .{ .ty = void_type, .locals = &.{.{ .ty = .v128, .count = 1 }}, .body = &.{
            .{ .i32_const = 0 },
            block(.exnref_nonnull, &.{ tableTry(&.{.{ .call = 1 }}, &.{.{ .tag = null, .with_ref = true, .target = .{ .label = 0 } }}), .unreachable_ }),
            .{ .ref_null = .exnref },
            .{ .i32_const = 1 },
            .{ .select_t = &.{.exnref} },
            .{ .table_set = 1 },
            legacy(.empty, &.{ .{ .i32_const = 0 }, .{ .table_get = 1 }, .throw_ref }, &.{caught(0, &.{
                .{ .local_tee = 0 }, .{ .simd = .{ .op = .i64x2_extract_lane, .lane = 0 } }, .i32_wrap_i64, .{ .global_set = 0 },
                .{ .local_get = 0 }, .{ .simd = .{ .op = .i64x2_extract_lane, .lane = 1 } }, .i32_wrap_i64, .{ .global_set = 1 },
            })}),
        } },
        .{ .ty = void_type, .body = &.{legacy(.empty, &.{ .{ .i32_const = 1 }, .{ .return_call_indirect = .{ .type_index = 0 } } }, &.{caught(null, &.{.unreachable_})})} },
        .{ .ty = void_type, .body = &.{ vector, .{ .throw_ = 0 } } },
    };
    var mod = try callModule(arena.allocator(), &fns, &.{2}, null);
    mod.types_ = &.{ void_type, void_type, void_type, .{ .params = &.{.v128}, .results = &.{} } };
    mod.tags = &.{3};
    mod.tables = &.{ refTable(.funcref, 3, null), refTable(.exnref, 1, null) };
    for ([_]translate_.Disable{ .{}, optimizationsOff }) |disable| {
        var p = try loadWith(mod, null, disable);
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 37 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = 91 }, p.global("__G__g1"));
    }
}

test "multi-value try and try_table carry parameters and results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pair = [_]ValType{ .i32, .i64 };
    // On the exceptional path the legacy catch receives the same tuple as
    // the normal result. The try_table receives and returns both parameters.
    const body = [_]I{
        .{ .i32_const = 23 },                                                             .{ .i64_const = 49 },
        legacy(.{ .type_index = 1 }, &.{
            .{ .global_get = 0 }, ifElse(null, &.{ .{ .i32_const = 7 }, .{ .i64_const = 83 }, .{ .throw_ = 0 } }, null),
        }, &.{caught(0, &.{})}),
        .{ .try_table = .{ .bt = .{ .type_index = 1 }, .body = &.{}, .catches = &.{} } }, .{ .global_set = 2 },
        .{ .global_set = 1 },
    };
    var mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i64 }, &.{}, &body);
    mod.types_ = &.{ void_type, .{ .params = &pair, .results = &pair }, .{ .params = &pair, .results = &.{} } };
    mod.tags = &.{2};
    var p = try load(mod, null);
    defer p.deinit();
    for (0..2) |i| {
        _ = p.vm.setVar("__G__g0", .{ .int32 = @intCast(i) });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (i == 0) 23 else 7 }, p.global("__G__g1"));
        try testing.expectEqual(Value{ .int64 = if (i == 0) 49 else 83 }, p.global("__G__g2"));
    }
}

test "EH: recursive unwind restores catch-only locals at each depth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 0 }, .{ .call = 1 } } },
        .{
            .ty = .{ .params = &.{.i32}, .results = &.{} },
            .locals = &.{.{ .ty = .i32, .count = 1 }},
            .body = &.{
                .{ .local_get = 0 }, .{ .i32_const = 10 }, .i32_add, .{ .local_set = 1 },
                legacy(.empty, &.{
                    .{ .local_get = 0 },                                                                   .{ .i32_const = 5 }, .i32_eq,
                    ifElse(null, &.{ .{ .i32_const = 99 }, .{ .local_set = 1 }, .{ .throw_ = 0 } }, null), .{ .local_get = 0 }, .{ .i32_const = 1 },
                    .i32_add,                                                                              .{ .call = 1 },
                    .{ .i32_const = -1 }, .{ .local_set = 1 }, // kill on the normal edge
                }, &.{caught(0, &.{
                    .{ .local_get = 0 }, ifElse(null, &.{.{ .rethrow = 1 }}, null),
                    .{ .local_get = 1 }, .{ .global_set = 0 },
                })}),
            },
        },
    };
    var mod = try callModule(arena.allocator(), &fns, &.{}, null);
    mod.tags = &.{0};
    for (unroll_depths) |depth| for ([_]bool{ false, true }) |indirect| {
        var p = try loadWith(mod, unrolled(depth), .{ .stack_return = indirect });
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 10 }, p.global("__G__g0"));
        if (depth == 0) try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
        try testing.expectEqual(@as(usize, 0), p.vm.logs.items.len);
    };
}

test "EH: rethrow recovers the original exception after a nested catch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]u32{ 0, 1 }) |depth| {
        const a = arena.allocator();
        const inner = legacy(.empty, &.{ .{ .i32_const = 42 }, .{ .throw_ = 1 } }, &.{caught(1, if (depth == 1) &.{ .drop, .{ .rethrow = 1 } } else &.{.drop})});
        const handler = if (depth == 0) try a.dupe(I, &.{ .drop, inner, .{ .rethrow = 0 } }) else try a.dupe(I, &.{ .drop, inner });
        const protected = legacy(.empty, &.{ .{ .i32_const = 17 }, .{ .throw_ = 0 } }, try a.dupe(Catch, &.{caught(0, handler)}));
        var mod = try simpleModule(a, &.{.i32}, &.{}, &.{legacy(.empty, &.{protected}, &.{caught(0, &.{.{ .global_set = 0 }})})});
        mod.types_ = &.{ void_type, .{ .params = &.{.i32}, .results = &.{} } };
        mod.tags = &.{ 1, 1 };
        var p = try load(mod, null);
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 17 }, p.global("__G__g0"));
    }
}

test "EH: delegate terminates its try and selects the outer scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..2) |depth| {
        const a = arena.allocator();
        var r = wasm.Reader.init(&.{ 0x06, 0x40, 0x06, 0x40, 0x08, 0, 0x18, @intCast(depth), 0x19, 0x41, 11, 0x24, 0, 0x0b, 0x0b });
        const fns = [_]Fn{
            .{ .ty = void_type, .body = &.{legacy(.empty, &.{.{ .call = 1 }}, &.{caught(null, &.{ .{ .i32_const = 22 }, .{ .global_set = 0 } })})} },
            .{ .ty = void_type, .body = try wasm.decodeExpr(a, &r) },
        };
        var mod = try callModule(a, &fns, &.{}, null);
        mod.tags = &.{0};
        var p = try load(mod, null);
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (depth == 0) 11 else 22 }, p.global("__G__g0"));
    }
}

test "EH: try_table catch, catch_ref, catch_all and catch_all_ref" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..4) |kind| {
        const a = arena.allocator();
        const typed = kind < 2;
        const with_ref = kind % 2 == 1;
        const target_types: []const ValType = switch (kind) {
            0 => &.{.i32},
            1 => &.{ .i32, .exnref },
            2 => &.{},
            else => &.{.exnref},
        };
        const table = tableTry(&.{ .{ .i32_const = 37 }, .{ .throw_ = 0 } }, &.{
            .{ .tag = 1, .target = .{ .label = 0 } },
            .{ .tag = if (typed) 0 else null, .with_ref = with_ref, .target = .{ .label = 0 } },
        });
        // The normal path traps. A matching clause branches outside the try_table.
        var body: std.ArrayList(I) = .empty;
        try body.append(a, .{ .block = .{ .bt = .{ .type_index = 2 }, .body = &.{ table, .unreachable_ } } });
        if (with_ref) try body.append(a, .{ .local_set = 0 });
        if (typed) try body.append(a, .{ .global_set = 0 });
        if (with_ref) {
            try body.append(a, legacy(.empty, &.{ .{ .i32_const = 9 }, .{ .throw_ = 0 } }, &.{caught(null, &.{})}));
            try body.append(a, legacy(.empty, &.{ .{ .local_get = 0 }, .throw_ref }, &.{caught(0, &.{.{ .global_set = 1 }})}));
        }
        try body.appendSlice(a, &.{ .{ .i32_const = 1 }, .{ .global_set = 2 } });
        var mod = try simpleModule(a, &.{ .i32, .i32, .i32 }, &.{.{ .ty = .exnref, .count = 1 }}, body.items);
        mod.types_ = &.{ void_type, .{ .params = &.{.i32}, .results = &.{} }, .{ .params = &.{}, .results = target_types }, .{ .params = target_types, .results = &.{} } };
        mod.tags = &.{ 1, 3 };
        var p = try load(mod, null);
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (typed) 37 else 0 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = if (with_ref) 37 else 0 }, p.global("__G__g1"));
        try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g2"));
        try testing.expectEqual(@as(usize, 0), p.vm.logs.items.len);
    }
}

test "EH: uncaught event and null throw_ref take the WebAssembly trap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |null_ref| {
        const body: []const I = if (null_ref) &.{legacy(.empty, &.{ .{ .ref_null = .exnref }, .throw_ref }, &.{caught(null, &.{})})} else &.{.{ .throw_ = 0 }};
        const fns = [_]Fn{
            .{ .ty = void_type, .body = &.{ .{ .call = 1 }, .{ .i32_const = 1 }, .{ .global_set = 0 } } },
            .{ .ty = void_type, .body = body },
        };
        var mod = try callModule(arena.allocator(), &fns, &.{}, null);
        mod.tags = &.{0};
        var p = try load(mod, null);
        defer p.deinit();
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expect(p.vm.fault != null and p.vm.halted);
        try testing.expectEqual(@as(usize, 0), p.vm.sp);
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g0"));
        try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
    }
}

test "EH: unreachable throwers allocate no exception runtime" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 1 }, .{ .global_set = 0 } } },
        .{ .ty = void_type, .body = &.{.{ .throw_ = 0 }} },
    }, &.{}, null);
    mod.tags = &.{0};
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g0"));
    try testing.expect(p.vm.getVar("__exn_active") == null);
}

test "EH: parse and execute a modern binary with a non-null branch result" {
    // wasm-tools output for a catch_all_ref branch to (block (result (ref exn))).
    // Save the reference to a nullable local, throw_ref and branch via catch_all.
    const bytes = [_]u8{ 0, 'a', 's', 'm', 1, 0, 0, 0, 1, 4, 1, 0x60, 0, 0, 3, 2, 1, 0, 13, 3, 1, 0, 0, 6, 6, 1, 0x7f, 1, 0x41, 0, 0x0b, 7, 22, 3, 5, 'e', 'r', 'r', 'o', 'r', 4, 0, 4, 's', 'e', 'e', 'n', 3, 0, 3, 'r', 'u', 'n', 0, 0, 10, 38, 1, 36, 1, 1, 0x69, 0x02, 0x64, 0x69, 0x1f, 0x40, 1, 3, 0, 0x08, 0, 0x0b, 0, 0x0b, 0x21, 0, 0x02, 0x40, 0x1f, 0x40, 1, 2, 0, 0x20, 0, 0x0a, 0x0b, 0, 0x0b, 0x41, 7, 0x24, 0, 0x0b };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try load(try wasm.parseModule(arena.allocator(), &bytes), null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 7 }, p.global("__G__seen"));
    try testing.expectEqual(@as(usize, 0), p.vm.logs.items.len);
}

test "EH: catch identity survives recursive execution of the same catch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const i_void: FuncType = .{ .params = &.{.i32}, .results = &.{} };
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{legacy(.empty, &.{ .{ .i32_const = 5 }, .{ .call = 1 } }, &.{caught(0, &.{.{ .global_set = 0 }})})} },
        .{ .ty = i_void, .body = &.{legacy(.empty, &.{ .{ .local_get = 0 }, .{ .throw_ = 0 } }, &.{caught(0, &.{
            .drop,             .{ .local_get = 0 },
            ifElse(null, &.{legacy(.empty, &.{
                .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 1 },
            }, &.{caught(null, &.{})})}, null),
            .{ .rethrow = 0 },
        })})} },
    };
    var mod = try callModule(arena.allocator(), &fns, &.{}, null);
    mod.tags = &.{1};
    var p = try load(mod, unrolled(0));
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 5 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
}

test "EH: a throwing recursive event unwinds to its event return address" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |null_ref| for ([_]bool{ false, true }) |indirect| {
        const leaf: []const I = if (null_ref) &.{ .{ .ref_null = .exnref }, .throw_ref } else &.{.{ .throw_ = 0 }};
        // G0 counts recursive entries. At depth 4, exit every frame through
        // its exceptional edge; a catch_all must let a null trap through.
        const recursive_call = if (null_ref)
            legacy(.empty, &.{.{ .call = 0 }}, &.{caught(null, &.{ .{ .i32_const = 99 }, .{ .global_set = 0 } })})
        else
            I{ .call = 0 };
        var mod = try callModule(arena.allocator(), &.{.{ .ty = void_type, .body = &.{
            .{ .global_get = 0 }, .{ .i32_const = 1 }, .i32_add, .{ .global_set = 0 },
            .{ .global_get = 0 }, .{ .i32_const = 4 }, .i32_eq,  ifElse(null, leaf, &.{recursive_call}),
        } }}, &.{}, null);
        mod.tags = &.{0};
        var p = try loadWith(mod, unrolled(0), .{ .stack_return = indirect });
        defer p.deinit();
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 4 }, p.global("__G__g0"));
        try testing.expectEqual(@as(usize, 0), p.vm.sp);
        if (indirect) try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
    };
}

test "EH: a try_table branch keeps handler locals live across mutual recursion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const i_void: FuncType = .{ .params = &.{.i32}, .results = &.{} };
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 0 }, .{ .call = 1 } } },
        .{ .ty = i_void, .locals = &.{.{ .ty = .i32, .count = 1 }}, .body = &.{
            .{ .local_get = 0 }, .{ .i32_const = 101 }, .i32_add, .{ .local_set = 1 },
            .{ .local_get = 0 },
            ifElse(null, &.{
                .{ .local_get = 0 },                      .{ .i32_const = 3 }, .i32_eq,
                ifElse(null, &.{.{ .throw_ = 0 }}, null), .{ .local_get = 0 }, .{ .call = 2 },
                .return_,
            }, null),
            block(null, &.{tableTry(&.{
                .{ .local_get = 0 }, .{ .call = 2 }, .{ .i32_const = -1 }, .{ .local_set = 1 }, .return_,
            }, &.{.{ .tag = 0, .target = .{ .label = 0 } }})}),
            .{ .local_get = 1 }, .{ .global_set = 0 },
        } },
        .{ .ty = i_void, .body = &.{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_add, .{ .call = 1 } } },
    };
    var mod = try callModule(arena.allocator(), &fns, &.{}, null);
    mod.tags = &.{0};
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 101 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
}

test "EH: a normally returning throwing call adds two VM instructions and zero externs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var instructions: [2]u64 = undefined;
    var externs: [2]u64 = undefined;
    for (0..2) |i| {
        const failure: I = if (i == 1) .{ .throw_ = 0 } else .unreachable_;
        const fns = [_]Fn{
            .{ .ty = void_type, .body = &.{ .{ .call = 1 }, .{ .i32_const = 1 }, .{ .global_set = 0 } } },
            .{ .ty = void_type, .body = &.{ .{ .global_get = 1 }, ifElse(null, &.{failure}, null) } },
        };
        var mod = try callModule(arena.allocator(), &fns, &.{}, null);
        mod.tags = &.{0};
        var p = try load(mod, null);
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        const before = p.vm.stats;
        _ = try p.vm.runEvent("run");
        instructions[i] = p.vm.stats.instrs - before.instrs;
        externs[i] = p.vm.stats.externs - before.externs;
        try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g0"));
    }
    try testing.expectEqual(instructions[0] + 2, instructions[1]);
    try testing.expectEqual(externs[0], externs[1]);
}

test "direct calls, argument order, results, and the start function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fns = [_]Fn{
        .{
            .ty = void_type,
            .body = &.{
                // sub(100, 1) called twice (two call sites → indirect return)
                .{ .i32_const = 100 }, .{ .i32_const = 1 }, .{ .call = 1 },
                .{ .i32_const = 7 }, .{ .global_get = 0 }, .{ .call = 1 }, // sub(7, g0)
                .i32_mul,            .{ .global_set = 1 },
                // once(5) has a single call site → direct return
                .{ .i32_const = 5 },
                .{ .call = 2 },      .{ .global_set = 2 },
            },
        },
        .{ .ty = ii_i, .body = &.{ .{ .local_get = 0 }, .{ .local_get = 1 }, .i32_sub } },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .i32_const = 3 }, .i32_shl } },
        // start: g0 = 2
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 2 }, .{ .global_set = 0 } } },
    };
    var p = try load(try callModule(a, &fns, &.{}, 3), null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 99 * 5 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 40 }, p.global("__G__g2"));
    // The start function ran once, before the first event.
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g0"));
}

test "recursion keeps operands and locals live across the call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 15 }, .{ .call = 1 }, .{ .global_set = 0 },
            .{ .i32_const = 6 },  .{ .call = 2 }, .{ .global_set = 1 },
            .{ .i32_const = 9 },  .{ .call = 3 }, .{ .global_set = 2 },
        } },
        // fib(n) = n < 2 ? n : fib(n-1) + fib(n-2): the first result is an
        // operand that must survive the second call.
        .{ .ty = i_i, .body = &.{
            .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_lt_s,
            ifElse(.i32, &.{.{ .local_get = 0 }}, &.{
                .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 1 },
                .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_sub, .{ .call = 1 },
                .i32_add,
            }),
        } },
        // fact(n) with the parameter used after the call.
        .{ .ty = i_i, .locals = &.{.{ .count = 1, .ty = .i32 }}, .body = &.{
            .{ .local_get = 0 }, .i32_eqz,
            ifElse(.i32, &.{.{ .i32_const = 1 }}, &.{
                .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub,            .{ .call = 2 },
                .{ .local_set = 1 }, .{ .local_get = 1 }, .{ .local_get = 0 }, .i32_mul,
            }),
        } },
        // Mutual recursion: even(n) / odd(n), returning n's parity.
        .{ .ty = i_i, .body = &.{
            .{ .local_get = 0 },                                                                                             .i32_eqz,
            ifElse(.i32, &.{.{ .i32_const = 0 }}, &.{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 4 } }),
        } },
        .{ .ty = i_i, .body = &.{
            .{ .local_get = 0 },                                                                                             .i32_eqz,
            ifElse(.i32, &.{.{ .i32_const = 1 }}, &.{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 3 } }),
        } },
    };
    var externs: [unroll_depths.len]u64 = undefined;
    for (unroll_depths, &externs) |depth, *n| {
        var p = try load(try callModule(a, &fns, &.{}, null), unrolled(depth));
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 610 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = 720 }, p.global("__G__g1"));
        try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g2"));
        // The frame stack is back where it started.
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
        n.* = p.vm.stats.externs;
    }
    // Every level that has its own slots saves that much work.
    try testing.expect(externs[1] < externs[0] and externs[2] < externs[1]);
}

test "a signature mismatch traps even when the table function is reachable directly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Two indirect signatures occur. The first call passes the wrong
    // signature for slot 1, which holds the separately reachable function 1.
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 5 },                        .{ .call = 1 },                             .drop,
            .{ .global_get = 3 },                       .{ .call_indirect = .{ .type_index = 0 } }, .{ .i32_const = 99 },
            .{ .global_set = 0 },                       .{ .i32_const = 4 },                        .{ .global_get = 3 },
            .{ .call_indirect = .{ .type_index = 1 } }, .drop,
        } },
        .{ .ty = i_i, .body = &.{.{ .local_get = 0 }} },
        .{ .ty = void_type, .body = &.{} },
    }, &.{ 1, 2 }, null);
    var p = try load(mod, null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g3", .{ .int32 = 1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g0"));
    try testing.expect(std.mem.indexOf(u8, try p.vm.logText(), "WebAssembly trap") != null);
}

test "single-signature indirect call traps on mismatched table entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 5 },  .{ .call = 1 },                             .drop,
            .{ .global_get = 3 }, .{ .call_indirect = .{ .type_index = 0 } }, .{ .i32_const = 99 },
            .{ .global_set = 0 },
        } },
        .{ .ty = i_i, .body = &.{.{ .local_get = 0 }} },
        .{ .ty = void_type, .body = &.{} },
    }, &.{ 1, 2 }, null);
    var p = try load(mod, null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g3", .{ .int32 = 1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g0"));
    try testing.expect(std.mem.indexOf(u8, try p.vm.logText(), "WebAssembly trap") != null);
}

test "an import field can export the existing memory symbol" {
    const mod: wasm.Module = .{
        .types_ = &.{ .{ .params = &.{}, .results = &.{.i32} }, void_type },
        .funcs = &.{1},
        .imports = &.{.{ .module = "fields", .name = "bytes", .desc = .{ .func = 0 } }},
        .exports = &.{.{ .name = "run", .desc = .{ .func = 1 } }},
        .codes = &.{.{ .locals = &.{}, .body = &.{ .{ .call = 0 }, .drop } }},
        .memories = &.{.{ .min = 1, .max = 1 }},
    };
    const meta = wasm.UdonMeta{ .version = 1, .fields = &.{.{
        .key = "bytes",
        .udon_name = "__G__memory",
        .type_name = "SystemByteArray",
        .is_export = true,
        .source = .{ .kind = .import, .module = "fields", .name = "bytes" },
    }} };
    var p = try load(mod, meta);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, p.text, ".export __G__memory\n"));

    // Aliasing with a different CLR type is rejected.
    const bad_meta = wasm.UdonMeta{ .version = 1, .fields = &.{.{
        .key = "bytes",
        .udon_name = "__G__memory",
        .type_name = "SystemInt32",
        .is_export = true,
        .source = .{ .kind = .import, .module = "fields", .name = "bytes" },
    }} };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.Invalid, translate_.translate(testing.allocator, mod, bad_meta, &out.writer, .{}));
}

test "stub_unknown_imports translates unbound host imports as halting stubs" {
    const mod: wasm.Module = .{
        .types_ = &.{ .{ .params = &.{.i32}, .results = &.{.i64} }, void_type },
        .funcs = &.{1},
        .imports = &.{.{ .module = "host", .name = "unbound_fn", .desc = .{ .func = 0 } }},
        .globals = &.{.{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = 0 }} }},
        .exports = &.{.{ .name = "run", .desc = .{ .func = 1 } }},
        .codes = &.{.{ .locals = &.{}, .body = &.{
            .{ .global_get = 0 },
            ifElse(null, &.{ .{ .i32_const = 1 }, .{ .call = 0 }, .drop }, null),
            .{ .i32_const = 42 },
            .{ .global_set = 0 },
        } }},
    };
    // Without stub_unknown_imports, translation aborts with error.Unsupported.
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectError(error.Unsupported, translate_.translate(testing.allocator, mod, null, &out.writer, .{}));
    }
    // With stub_unknown_imports, translation succeeds, passes the checker, runs
    // non-stubbed paths normally, and halts cleanly with an error log if called.
    var p = try loadOptions(mod, null, .{ .stub_unknown_imports = true });
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 42 }, p.global("__G__g0"));
    _ = p.vm.setVar("__G__g0", .{ .int32 = 1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g0"));
    try testing.expect(std.mem.indexOf(u8, try p.vm.logText(), "host.unbound_fn") != null);
}

test "typed frame columns preserve opaque handles alongside every Wasm numeric type" {
    const h: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    const recur: FuncType = .{ .params = &.{ .i32, .i32, .i64, .f32, .f64 }, .results = &.{.i32} };
    const mod: wasm.Module = .{
        .types_ = &.{ h, void_type, recur },
        .funcs = &.{ 1, 2 },
        .imports = &.{
            .{ .module = "wasdon.v1", .name = "SystemByteArray.__ctor__SystemInt32__SystemByteArray", .desc = .{ .func = 0 } },
            .{ .module = "wasdon.v1", .name = "SystemByteArray.__get_Length__SystemInt32", .desc = .{ .func = 0 } },
        },
        .globals = &.{.{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = 0 }} }},
        .exports = &.{ .{ .name = "run", .desc = .{ .func = 2 } }, .{ .name = "result", .desc = .{ .global = 0 } } },
        .codes = &.{
            .{ .locals = &.{}, .body = &.{ .{ .i32_const = 23 }, .{ .call = 0 }, .{ .i32_const = 2 }, .{ .i64_const = 100 }, .{ .f32_const = 1 }, .{ .f64_const = 2 }, .{ .call = 3 }, .{ .global_set = 0 } } },
            .{ .locals = &.{}, .body = &.{
                .{ .local_get = 1 }, .i32_eqz,
                ifElse(.i32, &.{ .{ .local_get = 0 }, .{ .call = 1 } }, &.{
                    .{ .local_get = 1 }, .{ .call = 0 },      .{ .local_get = 1 }, .{ .i32_const = 1 }, .i32_sub,
                    .{ .local_get = 2 }, .{ .i64_const = 1 }, .i64_add,            .{ .local_get = 3 }, .{ .f32_const = 1 },
                    .f32_add,            .{ .local_get = 4 }, .{ .f64_const = 1 }, .f64_add,            .{ .call = 3 },
                    .{ .local_get = 0 }, .{ .call = 1 },      .i32_add,            .{ .local_get = 1 }, .i32_add,
                    .{ .local_get = 2 }, .i32_wrap_i64,       .i32_add,            .{ .local_get = 3 }, .i32_trunc_f32_s,
                    .i32_add,            .{ .local_get = 4 }, .i32_trunc_f64_s,    .i32_add,
                }),
            } },
        },
    };
    var p = try load(mod, unrolled(0));
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 238 }, p.global("__G__result"));
    for ([_][]const u8{ "SystemObjectArray", "SystemInt32Array", "SystemInt64Array", "SystemSingleArray", "SystemDoubleArray" }) |t| {
        var buf: [128]u8 = undefined;
        const needle = try std.fmt.bufPrint(&buf, "{s}.__Set__", .{t});
        try testing.expect(std.mem.indexOf(u8, p.text, needle) != null);
    }
}

test "low-word caches respect definitions, joins, tee values and wide consumers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b = [_]I{
        .{ .global_get = 0 }, .{ .local_set = 0 },
        .{ .local_get = 0 },  .i32_wrap_i64,
        .{ .local_get = 0 },  .i32_wrap_i64,
        .i32_add,             .{ .global_set = 2 },
        .{ .global_get = 3 }, ifElse(null, &.{ .{ .global_get = 1 }, .{ .local_set = 0 } }, null),
        .{ .local_get = 0 },  .{ .global_set = 1 },
        .{ .local_get = 0 },  .i32_wrap_i64,
        .{ .local_get = 0 },  .i32_wrap_i64,
        .i32_add,             .{ .local_get = 0 },
        .i32_wrap_i64,        .i32_add,
        .{ .global_get = 2 }, .i32_add,
        .{ .global_set = 2 }, .{ .i64_const = 0x2_8000_0001 },
        .{ .local_tee = 0 },  .i32_wrap_i64,
        .{ .global_set = 3 },
    };
    for ([_]translate_.Disable{ .{}, .{ .projection_cse = true }, .{ .local_projections = true } }) |disable| {
        var p = try loadWith(try simpleModule(arena.allocator(), &.{ .i64, .i64, .i32, .i32 }, &.{.{ .ty = .i64, .count = 1 }}, &b), null, disable);
        defer p.deinit();
        for ([_]i32{ 0, 1 }) |branch| {
            _ = p.vm.setVar("__G__g0", .{ .int64 = 0x1_0000_0002 });
            _ = p.vm.setVar("__G__g1", .{ .int64 = -3 });
            _ = p.vm.setVar("__G__g3", .{ .int32 = branch });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if (branch == 0) 10 else -5 }, p.global("__G__g2"));
            try testing.expectEqual(Value{ .int64 = if (branch == 0) 0x1_0000_0002 else -3 }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int32 = -2147483647 }, p.global("__G__g3"));
        }
    }
}

test "private constant table slots use the final element and structural type equality" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 1 }, .{ .call_indirect = .{ .type_index = 1 } } } },
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 3 }, .{ .global_set = 0 } } },
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 7 }, .{ .global_set = 0 } } },
    }, &.{1}, null);
    var overlay = mod;
    var last = mod.elements[0];
    last.init = &.{.{ .ref_func = 2 }};
    overlay.elements = &.{ mod.elements[0], last };
    var p = try load(overlay, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 7 }, p.global("__G__g0"));
    try testing.expectEqual(@as(u64, 0), try tableLookups(p.vm));
}

test "a nested invocation may overwrite a rematerialized caller constant" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 1 }, .{ .call = 1 }, .{ .global_set = 0 } } },
        .{ .ty = i_i, .locals = &.{.{ .ty = .i32, .count = 1 }}, .body = &.{
            .{ .local_get = 0 },
            ifElse(.i32, &.{
                .{ .i32_const = 77 }, .{ .local_set = 1 }, .{ .i32_const = 0 }, .{ .call = 1 }, .{ .local_get = 1 }, .i32_add,
            }, &.{ .{ .i32_const = -3 }, .{ .local_tee = 1 } }),
        } },
    }, &.{}, null);
    var p = try load(mod, unrolled(0));
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 74 }, p.global("__G__g0"));
    try testing.expect(std.mem.indexOf(u8, p.text, "__frame_depth:") == null);
}

test "address expression reuse observes local writes and wrapping sums" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{
        .{ .global_get = 0 }, .{ .local_set = 0 },
        .{ .local_get = 0 },  .{ .i32_const = 7 },
        .i32_add,             .{ .i32_const = 7 },
        .{ .local_get = 0 },  .i32_add,
        .i32_add,             .{ .i32_const = -3 },
        .{ .local_set = 0 },  .{ .local_get = 0 },
        .{ .i32_const = 7 },  .i32_add,
        .{ .local_get = 0 },  .{ .i32_const = 7 },
        .i32_add,             .i32_add,
        .i32_add,             .{ .global_set = 1 },
    };
    var p = try load(try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .ty = .i32, .count = 1 }}, &body), null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = 2147483647 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 20 }, p.global("__G__g1"));
}

test "zero-extending a previously sign-extended mask invalidates the signed-fit proof" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{
        .{ .global_get = 0 }, .i64_extend_i32_s,   .{ .i64_const = -2 }, .i64_and,             .{ .i64_const = 0xffff_ffff }, .i64_and,
        .{ .local_set = 0 },  .{ .local_get = 0 }, .i32_wrap_i64,        .{ .global_set = 1 },
    };
    var p = try load(try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .ty = .i64, .count = 1 }}, &body), null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = -2 }, p.global("__G__g1"));
}

test "recursion: a local read before the call but used after it survives" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // f(n) = n == 0 ? 0 : n + f(n - 1), written so that `n` is pushed
    // before the recursive call and never read again in the instruction
    // stream: only the pending operand keeps it alive.
    const i32_block: wasm.types.BlockType = .{ .value = .i32 };
    const f_body = [_]I{
        .{ .local_get = 0 }, .i32_eqz,
        .{ .if_ = .{ .bt = i32_block, .then_body = &.{.{ .i32_const = 0 }}, .else_body = &.{
            .{ .local_get = 0 },
            .{ .local_get = 0 },
            .{ .i32_const = 1 },
            .i32_sub,
            .{ .call = 1 },
            .i32_add,
        } } },
    };
    const run_body = [_]I{ .{ .i32_const = 10 }, .{ .call = 1 }, .{ .global_set = 2 } };
    var mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{}, &run_body);
    mod.types_ = try a.dupe(FuncType, &.{ void_type, .{ .params = &.{.i32}, .results = &.{.i32} } });
    mod.funcs = try a.dupe(u32, &.{ 0, 1 });
    mod.codes = try a.dupe(wasm.module.Code, &.{ mod.codes[0], .{ .locals = &.{}, .body = &f_body } });
    for (unroll_depths) |depth| {
        var p = try load(mod, unrolled(depth));
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 55 }, p.global("__G__g2"));
    }
}

test "a self call may pass its own parameters in a different order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 3 }, .{ .i32_const = 10 }, .{ .call = 1 }, .{ .global_set = 0 } } },
        // f(a, b) = a == 0 ? b : f(b - 1 - a + a, a - 1) … written so the
        // recursive call swaps the parameters: f(a, b) = a == 0 ? b : f(b, a - 1) + 0
        .{ .ty = ii_i, .body = &.{
            .{ .local_get = 0 },                                                                                                                  .i32_eqz,
            ifElse(.i32, &.{.{ .local_get = 1 }}, &.{ .{ .local_get = 1 }, .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 1 } }),
        } },
    };
    for (unroll_depths) |depth| {
        var p = try load(try callModule(a, &fns, &.{}, null), unrolled(depth));
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        // f(3,10) → f(10,2) → f(2,9) → f(9,1) → f(1,8) → f(8,0) → f(0,7) = 7
        try testing.expectEqual(Value{ .int32 = 7 }, p.global("__G__g0"));
    }
}

test "unrolled recursion: levels with slots of their own save nothing; the original takes over below them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sum(n) = n == 0 ? 0 : n + sum(n - 1), with n live across the call.
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 20 }, .{ .call = 1 }, .{ .global_set = 0 } } },
        .{ .ty = i_i, .body = &.{
            .{ .local_get = 0 },                                                                                                                            .i32_eqz,
            ifElse(.i32, &.{.{ .i32_const = 0 }}, &.{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 1 }, .{ .local_get = 0 }, .i32_add }),
        } },
    };
    const mod = try callModule(a, &fns, &.{}, null);
    var cost: [3]u64 = undefined;
    for ([_]u32{ 0, 8, 64 }, &cost) |depth, *n| {
        var p = try loadWith(mod, unrolled(depth), .{ .recursion_peel = true });
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 210 }, p.global("__G__g0"));
        n.* = p.vm.stats.externs;
        // Deep enough copies: no frame is ever saved, so the frame stack
        // is not even declared — the original function is still there for
        // a deeper recursion, but this one never reaches it.
        if (depth == 64) try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
    }
    // 20 levels each cost a subtraction, a test and an addition; a saved
    // frame costs four externs more (one slot and the depth, each way).
    try testing.expectEqual(@as(u64, 4 * 20), cost[0] - cost[2]);
    try testing.expectEqual(@as(u64, 4 * 8), cost[0] - cost[1]);
}

test "unrolled recursion: mutual recursion and functions reached through the table are left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unroll = @import("unroll.zig");
    // 1: self-recursive, small. 2 ⇄ 3: mutually recursive. 4: calls itself
    // and, through the table, could be called back by 5, which calls 4.
    const self_call = [_]I{ .{ .local_get = 0 }, .{ .call = 1 } };
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 1 }, .{ .call = 1 }, .drop, .{ .i32_const = 1 }, .{ .call = 4 }, .drop } },
        .{ .ty = i_i, .body = &self_call },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .call = 3 } } },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .call = 2 } } },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .call = 4 }, .{ .i32_const = 1 }, .{ .call_indirect = .{ .type_index = 1 } } } },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .call = 4 } } },
    };
    const mod = try callModule(a, &fns, &.{5}, null);
    const out = try unroll.unroll(a, mod, .{ .depth = 4 });
    // Four copies of function 1 and nothing else.
    try testing.expectEqual(mod.funcs.len + 4, out.funcs.len);
    // Callers go to the first copy, each copy to the next, the last to
    // the original, which still calls itself.
    try testing.expectEqual(@as(u32, 6), out.codes[0].body[1].call);
    try testing.expectEqual(@as(u32, 4), out.codes[0].body[4].call);
    try testing.expectEqual(@as(u32, 7), out.codes[6].body[1].call);
    try testing.expectEqual(@as(u32, 1), out.codes[9].body[1].call);
    try testing.expectEqual(@as(u32, 1), out.codes[1].body[1].call);
    // A function too large for enough copies within the budget is left
    // alone.
    try testing.expectEqual(mod.funcs.len, (try unroll.unroll(a, mod, .{ .depth = 4, .budget = 7 })).funcs.len);
    try testing.expectEqual(mod.funcs.len, (try unroll.unroll(a, mod, .{ .budget = 16 })).funcs.len);
}

test "call_indirect dispatches through the table; an empty slot traps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fns = [_]Fn{
        .{
            .ty = void_type,
            .body = &.{
                // table = [_, f1, f2, _]; index from g3
                .{ .i32_const = 21 }, .{ .global_get = 3 }, .{ .call_indirect = .{ .type_index = 1 } }, .{ .global_set = 0 },
            },
        },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_mul } },
        .{ .ty = i_i, .body = &.{ .{ .i32_const = 0 }, .{ .local_get = 0 }, .i32_sub } },
    };
    var p = try load(try callModule(a, &fns, &.{ 1, 2 }, null), null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g3", .{ .int32 = 1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 42 }, p.global("__G__g0"));
    _ = p.vm.setVar("__G__g3", .{ .int32 = 2 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = -21 }, p.global("__G__g0"));
    // Slot 0 is empty: the trap routine logs and ends the event.
    _ = p.vm.setVar("__G__g3", .{ .int32 = 0 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
    try testing.expectEqual(Value{ .int32 = -21 }, p.global("__G__g0"));
}

test "unreachable functions are not translated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 1 }, .{ .global_set = 0 } } },
        .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_div_u, .i32_popcnt } },
    };
    var p = try load(try callModule(a, &fns, &.{}, null), null);
    defer p.deinit();
    try testing.expect(std.mem.indexOf(u8, p.text, "__f1_") == null);
    try testing.expect(std.mem.indexOf(u8, p.text, "op_Division") == null);
}

// ----------------------------------------------------------------------
//  Globals and constants
// ----------------------------------------------------------------------

test "constant pool includes values used only to initialize globals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try simpleModule(arena.allocator(), &.{ .f32, .i64, .f64 }, &.{}, &.{});
    mod.globals = &.{
        .{ .ty = .{ .valtype = .f32, .mut = .mutable }, .init = &.{.{ .f32_const = 0.1 }} },
        .{ .ty = .{ .valtype = .i64, .mut = .mutable }, .init = &.{.{ .i64_const = 42 }} },
        .{ .ty = .{ .valtype = .f64, .mut = .mutable }, .init = &.{.{ .f64_const = -0.0 }} },
    };
    var p = try load(mod, null);
    defer p.deinit();
    try testing.expect(try p.vm.runEvent("run"));
    try testing.expectEqual(@as(f32, 0.1), p.global("__G__g0").single);
    try testing.expectEqual(@as(i64, 42), p.global("__G__g1").int64);
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, -0.0))), bitsOf(p.global("__G__g2")));
}

test "64-bit and float constants and global initializers are exact" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = [_]I{
        .{ .i64_const = @bitCast(@as(u64, 0xFEDC_BA98_7654_3210)) }, .{ .global_set = 0 },
        .{ .f64_const = 0.1 },                                       .i64_reinterpret_f64,
        .{ .global_set = 1 },                                        .{ .f32_const = 0.1 },
        .i32_reinterpret_f32,                                        .{ .global_set = 2 },
        .{ .f32_const = -0.0 },                                      .i32_reinterpret_f32,
        .{ .global_set = 3 },
    };
    var p = try runBody(a, &body, &.{});
    defer p.deinit();
    try testing.expectEqual(@as(u64, 0xFEDC_BA98_7654_3210), bitsOf(p.global("__G__g0")));
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 0.1))), bitsOf(p.global("__G__g1")));
    try testing.expectEqual(@as(u64, @as(u32, @bitCast(@as(f32, 0.1)))), bitsOf(p.global("__G__g2")));
    try testing.expectEqual(@as(u64, 0x8000_0000), bitsOf(p.global("__G__g3")));
}

// ----------------------------------------------------------------------
//  WASI preview 1
// ----------------------------------------------------------------------

const wasi_module = "wasi_snapshot_preview1";

fn wasiImport(name: []const u8, type_index: u32) wasm.module.Import {
    return .{ .module = wasi_module, .name = name, .desc = .{ .func = type_index } };
}

/// A module importing WASI functions (types by index into `wasi_types`),
/// with `_start` as function `imports.len` and an optional helper after it.
const wasi_types = [_]FuncType{
    .{ .params = &.{}, .results = &.{} }, // 0
    .{ .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, // 1: fd_write, fd_read
    .{ .params = &.{.i32}, .results = &.{} }, // 2: proc_exit
    .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, // 3: *_sizes_get, random_get, fd_fdstat_get
    .{ .params = &.{ .i32, .i64, .i32 }, .results = &.{.i32} }, // 4: clock_time_get
    .{ .params = &.{ .i32, .i64, .i32, .i32 }, .results = &.{.i32} }, // 5: fd_seek
    .{ .params = &.{ .i32, .i32, .i32, .i32, .i32, .i64, .i64, .i32, .i32 }, .results = &.{.i32} }, // 6: path_open
    .{ .params = &.{.i32}, .results = &.{.i32} }, // 7: fd_close
};

fn wasiModule(a: std.mem.Allocator, imports: []const wasm.module.Import, body: []const I, data: []const u8) !wasm.Module {
    var mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{}, body);
    mod.types_ = &wasi_types;
    mod.imports = imports;
    const exports = try a.dupe(wasm.module.Export, mod.exports);
    exports[exports.len - 1] = .{ .name = "_start", .desc = .{ .func = @intCast(imports.len) } };
    mod.exports = exports;
    const offset = try a.dupe(I, &.{.{ .i32_const = 0 }});
    mod.datas = try a.dupe(wasm.module.Data, &.{.{ .memory_index = 0, .offset = offset, .init = data }});
    return mod;
}

test "WASI: fd_write reaches the log a line at a time; proc_exit ends the event" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 2, .offset = 0 };
    // Memory: text at 0, three iovecs at 64, nwritten at 96.
    //   "Hello, " | "Udon!\nsecond line\nno newline" | " yet"
    const text = "Hello, Udon!\nsecond line\nno newline yet" ++ "warn\n";
    var data: [128]u8 = @splat(0);
    @memcpy(data[0..text.len], text);
    const iov = [_]u32{ 0, 7, 7, 28, 35, 4, 39, 5 };
    for (iov, 0..) |x, i| std.mem.writeInt(u32, data[64 + i * 4 ..][0..4], x, .little);

    const fd_write = 0;
    const proc_exit = 1;
    const body = [_]I{
        // Two iovecs in one call: one complete line straddles them, a
        // second line follows, and a third is left unfinished.
        .{ .i32_const = 1 },   .{ .i32_const = 64 }, .{ .i32_const = 2 },  .{ .i32_const = 96 },  .{ .call = fd_write },
        .{ .global_set = 2 },  .{ .i32_const = 96 }, .{ .i32_load = m0 },  .{ .global_set = 3 },
        // stderr is a separate stream.
         .{ .i32_const = 2 },
        .{ .i32_const = 88 },  .{ .i32_const = 1 },  .{ .i32_const = 96 }, .{ .call = fd_write }, .drop,
        // The rest of the third line arrives without a newline;
        // proc_exit shows it.
        .{ .i32_const = 1 },   .{ .i32_const = 80 }, .{ .i32_const = 1 },  .{ .i32_const = 96 },  .{ .call = fd_write },
        .drop,
        // A descriptor that does not exist.
                        .{ .i32_const = 7 },  .{ .i32_const = 64 }, .{ .i32_const = 1 },   .{ .i32_const = 96 },
        .{ .call = fd_write }, .i64_extend_i32_u,    .{ .global_set = 0 }, .{ .i32_const = 3 },   .{ .call = proc_exit },
        // Never reached.
        .{ .i64_const = 99 },  .{ .global_set = 1 },
    };
    const mod = try wasiModule(a, &.{ wasiImport("fd_write", 1), wasiImport("proc_exit", 2) }, &body, &data);
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("_start");
    try testing.expectEqualStrings("Hello, Udon!\nsecond line\nwarn\nno newline yet\n", try p.vm.logText());
    try testing.expectEqual(udon.vm.LogLevel.warning, p.vm.logs.items[2].level);
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g2")); // errno
    try testing.expectEqual(Value{ .int32 = 35 }, p.global("__G__g3")); // bytes written
    try testing.expectEqual(Value{ .int64 = 8 }, p.global("__G__g0")); // badf
    try testing.expectEqual(Value{ .int64 = 0 }, p.global("__G__g1"));
}

test "WASI: clocks, random bytes, descriptors, and what a system without files answers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const imports = [_]wasm.module.Import{
        wasiImport("clock_time_get", 4), wasiImport("random_get", 3), wasiImport("fd_fdstat_get", 3),
        wasiImport("fd_seek", 5),        wasiImport("path_open", 6),  wasiImport("environ_sizes_get", 3),
        wasiImport("fd_close", 7),       wasiImport("fd_read", 1),    wasiImport("fd_prestat_get", 3),
    };
    const body = [_]I{
        // Monotonic clock → g0, wall clock → g1.
        .{ .i32_const = 1 },  .{ .i64_const = 0 },  .{ .i32_const = 16 }, .{ .call = 0 },         .drop,
        .{ .i32_const = 16 }, .{ .i64_load = m0 },  .{ .global_set = 0 }, .{ .i32_const = 0 },    .{ .i64_const = 0 },
        .{ .i32_const = 16 }, .{ .call = 0 },       .drop,                .{ .i32_const = 16 },   .{ .i64_load = m0 },
        .{ .global_set = 1 },
        // errno sum → g2: CPU clock (28) + fdstat of fd 9 (8) + seek (70)
        // + path_open (52) + environ_sizes_get (0) + close (0) + read of
        // stdin (0) + prestat (8) + random (0) + fdstat of stdout (0).
        .{ .i32_const = 2 },  .{ .i64_const = 0 },  .{ .i32_const = 16 },   .{ .call = 0 },
        .{ .i32_const = 9 },  .{ .i32_const = 32 }, .{ .call = 2 },       .i32_add,               .{ .i32_const = 1 },
        .{ .i64_const = 5 },  .{ .i32_const = 0 },  .{ .i32_const = 16 }, .{ .call = 3 },         .i32_add,
        .{ .i32_const = 3 },  .{ .i32_const = 0 },  .{ .i32_const = 0 },  .{ .i32_const = 0 },    .{ .i32_const = 0 },
        .{ .i64_const = 0 },  .{ .i64_const = 0 },  .{ .i32_const = 0 },  .{ .i32_const = 16 },   .{ .call = 4 },
        .i32_add,             .{ .i32_const = 60 }, .{ .i32_const = 64 }, .{ .call = 5 },         .i32_add,
        .{ .i32_const = 1 },  .{ .call = 6 },       .i32_add,             .{ .i32_const = 0 },    .{ .i32_const = 16 },
        .{ .i32_const = 0 },  .{ .i32_const = 60 }, .{ .call = 7 },       .i32_add,               .{ .i32_const = 3 },
        .{ .i32_const = 16 }, .{ .call = 8 },       .i32_add,             .{ .i32_const = 100 },  .{ .i32_const = 16 },
        .{ .call = 1 },       .i32_add,             .{ .i32_const = 1 },  .{ .i32_const = 40 },   .{ .call = 2 },
        .i32_add,             .{ .global_set = 2 },
        // The file type of stdout (character device = 2) → g3.
        .{ .i32_const = 40 }, .{ .i32_load8_u = m0 }, .{ .global_set = 3 },
    };
    var data: [128]u8 = @splat(0xEE);
    const mod = try wasiModule(a, &imports, &body, &data);
    var p = try load(mod, null);
    defer p.deinit();
    p.vm.host.time = 2.5;
    _ = try p.vm.runEvent("_start");
    try testing.expectEqual(Value{ .int64 = 2_500_000_000 }, p.global("__G__g0"));
    // 2024-01-01T00:00:02.5Z in nanoseconds since 1970.
    try testing.expectEqual(Value{ .int64 = 1_704_067_202_500_000_000 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 28 + 8 + 70 + 52 + 8 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g3"));
    // random_get filled exactly its 16 bytes; the rest of fdstat is zero.
    const memory = p.global("__G__memory").array.bytes;
    try testing.expect(!std.mem.allEqual(u8, memory[100..116], 0xEE));
    try testing.expectEqual(@as(u8, 0xEE), memory[116]);
    try testing.expect(std.mem.allEqual(u8, memory[41..64], 0));
}

test "WASI: an import the interface does not have is refused in strict mode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = [_]I{ .{ .i32_const = 0 }, .{ .call = 0 }, .drop };
    const mod = try wasiModule(a, &.{wasiImport("fd_frobnicate", 7)}, &body, "");
    var diag: translate_.Diagnostics = .init(a);
    var out: std.Io.Writer.Allocating = .init(a);
    try testing.expectError(error.Unsupported, translate_.translate(testing.allocator, mod, null, &out.writer, .{ .strict = true, .diagnostics = &diag }));
    try testing.expect(std.mem.indexOf(u8, diag.message, "fd_frobnicate") != null);
    // Otherwise it answers "not implemented".
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("_start");
}

// ----------------------------------------------------------------------
//  Threads, for one thread
// ----------------------------------------------------------------------

fn atomic(op: u32) I {
    return .{ .atomic = .{ .op = op, .memarg = .{ .@"align" = 0, .offset = 0 } } };
}

pub fn word(p: *Program, address: usize) u32 {
    return std.mem.readInt(u32, p.global("__G__memory").array.bytes[address..][0..4], .little);
}

test {
    _ = @import("threads_tests.zig");
}

test "atomics on one thread: loads, stores, read-modify-write, compare-exchange, wait and notify" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 2, .offset = 0 };
    // The cell is at 16; each instruction's result goes to 64, 68, ….
    const rmw = struct {
        fn f(comptime result_at: i32, comptime op: u32, comptime operand: i32) [5]I {
            return .{ .{ .i32_const = result_at }, .{ .i32_const = 16 }, .{ .i32_const = operand }, atomic(op), .{ .i32_store = .{ .@"align" = 2, .offset = 0 } } };
        }
    }.f;
    const body = [_]I{ .{ .i32_const = 16 }, .{ .i32_const = 100 }, atomic(0x17) } ++
        rmw(64, 0x1E, 5) ++ // add:  100 → 105
        rmw(68, 0x25, 3) ++ // sub:  105 → 102
        rmw(72, 0x2C, 0x0F) ++ // and:  102 → 6
        rmw(76, 0x33, 0x30) ++ // or:   6 → 54
        rmw(80, 0x3A, 0xFF) ++ // xor:  54 → 201
        rmw(84, 0x41, 7) ++ // xchg: 201 → 7
        [_]I{
            // cmpxchg that succeeds (7 → 9), then one that does not.
            .{ .i32_const = 88 },  .{ .i32_const = 16 },      .{ .i32_const = 7 },     .{ .i32_const = 9 },    atomic(0x48),          .{ .i32_store = m0 },
            .{ .i32_const = 92 },  .{ .i32_const = 16 },      .{ .i32_const = 7 },     .{ .i32_const = 11 },   atomic(0x48),          .{ .i32_store = m0 },
            .{ .i32_const = 96 },  .{ .i32_const = 16 },      atomic(0x10),            .{ .i32_store = m0 },
            // One byte of a word: 0x1FF + 2 wraps within the byte.
              .{ .i32_const = 32 },  .{ .i32_const = 0x1FF },
            .{ .i32_store = m0 },  .{ .i32_const = 100 },     .{ .i32_const = 32 },    .{ .i32_const = 2 },    atomic(0x20),          .{ .i32_store = m0 },
            // cmpxchg8 compares only the byte: 0x701 matches 0x01.
            .{ .i32_const = 104 }, .{ .i32_const = 32 },      .{ .i32_const = 0x701 }, .{ .i32_const = 0x55 }, atomic(0x4A),          .{ .i32_store = m0 },
            // 64 bits.
            .{ .i32_const = 40 },  .{ .i64_const = 1 << 40 }, .{ .i64_store = m0 },    .{ .i32_const = 40 },   .{ .i64_const = 1 },   atomic(0x1F),
            .{ .global_set = 0 },  .{ .i32_const = 40 },      atomic(0x11),            .{ .global_set = 1 },
            // Nobody to wake; a wait on a different value, and one that
            // times out.
              .{ .i32_const = 108 }, .{ .i32_const = 16 },
            .{ .i32_const = 1 },   atomic(0x00),              .{ .i32_const = 40 },    .i32_add,               .{ .i32_store = m0 },  .{ .i32_const = 112 },
            .{ .i32_const = 16 },  .{ .i32_const = 8 },       .{ .i64_const = -1 },    atomic(0x01),           .{ .i32_store = m0 },  .{ .i32_const = 116 },
            .{ .i32_const = 16 },  .{ .i32_const = 9 },       .{ .i64_const = 1000 },  atomic(0x01),           .{ .i32_store = m0 },  atomic(0x03),
        };
    var p = try runBody(a, &body, &.{});
    defer p.deinit();
    const expected = [_]u32{ 100, 105, 102, 6, 54, 201, 7, 9, 9, 0xFF, 0x01, 40, 1, 2 };
    for (expected, 0..) |want, i| try testing.expectEqual(want, word(&p, 64 + i * 4));
    try testing.expectEqual(@as(u32, 9), word(&p, 16));
    try testing.expectEqual(@as(u32, 0x155), word(&p, 32));
    try testing.expectEqual(Value{ .int64 = 1 << 40 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int64 = (1 << 40) + 1 }, p.global("__G__g1"));
}

test "atomics on one thread: a wait nobody can end is a trap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = [_]I{ .{ .i32_const = 16 }, .{ .i32_const = 0 }, .{ .i64_const = -1 }, atomic(0x01), .{ .global_set = 2 } };
    const mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{}, &body);
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    // The trap routine logs and ends the event; the result was never set.
    try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g2"));
}

// ----------------------------------------------------------------------
//  Imports of a module with its own host (`__udon_meta.imports`)
// ----------------------------------------------------------------------

const host_types = [_]FuncType{
    void_type,
    .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} },
    .{ .params = &.{}, .results = &.{.i64} },
    .{ .params = &.{.i32}, .results = &.{.i32} },
    .{ .params = &.{.i32}, .results = &.{} },
};

const host_imports = [_]wasm.module.Import{
    .{ .module = "env", .name = "console_put", .desc = .{ .func = 1 } },
    .{ .module = "env", .name = "now", .desc = .{ .func = 2 } },
    .{ .module = "env", .name = "sys_frob", .desc = .{ .func = 3 } },
    .{ .module = "env", .name = "die", .desc = .{ .func = 4 } },
    .{ .module = "env", .name = "spawn", .desc = .{ .func = 1 } },
};

const host_meta: wasm.UdonMeta = .{
    .version = 1,
    .imports = &.{
        .{ .pattern = "env.console_put", .as = .write },
        .{ .pattern = "env.now", .as = .clock },
        .{ .pattern = "env.die", .as = .panic },
        .{ .pattern = "env.sys_*", .returns = -38 },
        // Whatever else the module wants from its host.
        .{ .pattern = "env.*", .as = .halt },
    },
};

fn hostModule(a: std.mem.Allocator, body: []const I) !wasm.Module {
    var mod = try simpleModule(a, &.{ .i64, .i64, .i32, .i32 }, &.{}, body);
    mod.types_ = &host_types;
    mod.imports = &host_imports;
    const exports = try a.dupe(wasm.module.Export, mod.exports);
    exports[exports.len - 1] = .{ .name = "run", .desc = .{ .func = host_imports.len } };
    mod.exports = exports;
    // The first line ends the way a console driver ends lines.
    const text = "boot: one\r\n" ++ "\x00" ** 5 ++ "partial" ++ "\x00" ** 9 ++ "Out of cheese\x00";
    mod.datas = try a.dupe(wasm.module.Data, &.{.{ .memory_index = 0, .offset = try a.dupe(I, &.{.{ .i32_const = 0 }}), .init = text }});
    return mod;
}

test "host imports bound by metadata: console, clock, constant answers, and a call nobody can serve" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = [_]I{
        .{ .i32_const = 0 },  .{ .i32_const = 11 }, .{ .call = 0 },       .{ .global_set = 2 },
        .{ .call = 1 },       .{ .global_set = 0 }, .{ .i32_const = 1 },  .{ .call = 2 },
        .{ .global_set = 3 },
        // An unfinished line is shown before the event ends.
        .{ .i32_const = 16 }, .{ .i32_const = 7 },  .{ .call = 0 },
        .drop,                .{ .i32_const = 1 },  .{ .i32_const = 2 },  .{ .call = 4 },
        .drop,                .{ .i64_const = 99 }, .{ .global_set = 1 },
    };
    var p = try load(try hostModule(a, &body), host_meta);
    defer p.deinit();
    p.vm.host.time = 1.5;
    _ = try p.vm.runEvent("run");
    try testing.expectEqualStrings(
        "boot: one\npartial\nenv.spawn was called: this host does not have it, and the event ends here\n",
        try p.vm.logText(),
    );
    try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[2].level);
    try testing.expectEqual(Value{ .int32 = 11 }, p.global("__G__g2"));
    try testing.expectEqual(Value{ .int64 = 1_500_000_000 }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = -38 }, p.global("__G__g3"));
    try testing.expectEqual(Value{ .int64 = 0 }, p.global("__G__g1"));
}

test "host imports bound by metadata: a panic logs its C string and ends the event" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = [_]I{ .{ .i32_const = 32 }, .{ .call = 3 }, .{ .i64_const = 99 }, .{ .global_set = 1 } };
    var p = try load(try hostModule(a, &body), host_meta);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqualStrings("Out of cheese\n", try p.vm.logText());
    try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
    try testing.expectEqual(Value{ .int64 = 0 }, p.global("__G__g1"));
}

test "host imports bound by metadata: a type the host function does not have is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mod = try hostModule(a, &.{});
    var diag: translate_.Diagnostics = .init(a);
    var out: std.Io.Writer.Allocating = .init(a);
    const meta: wasm.UdonMeta = .{ .version = 1, .imports = &.{.{ .pattern = "env.now", .as = .write }} };
    try testing.expectError(error.Invalid, translate_.translate(testing.allocator, mod, meta, &out.writer, .{ .diagnostics = &diag }));
    try testing.expect(std.mem.indexOf(u8, diag.message, "now") != null);
}

test "a string field backed by memory is written after the start function, with its terminator" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    // The start function fills the buffer, as a module that sets up its
    // own data does; `run` reads the first byte and the one after the text.
    const fns = [_]Fn{
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 200 }, .{ .i32_load8_u = m0 }, .{ .global_set = 0 },
            .{ .i32_const = 211 }, .{ .i32_load8_u = m0 }, .{ .global_set = 1 },
            .{ .i32_const = 212 }, .{ .i32_load8_u = m0 }, .{ .global_set = 2 },
        } },
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 200 }, .{ .i32_const = 0xEE }, .{ .i32_const = 32 }, .memory_fill } },
    };
    var mod = try callModule(a, &fns, &.{}, 1);
    const globals = try a.alloc(wasm.module.Global, mod.globals.len + 1);
    @memcpy(globals[0..mod.globals.len], mod.globals);
    globals[mod.globals.len] = .{ .ty = .{ .valtype = .i32, .mut = .immutable }, .init = try a.dupe(I, &.{.{ .i32_const = 200 }}) };
    const exports = try a.alloc(wasm.module.Export, mod.exports.len + 1);
    @memcpy(exports[0..mod.exports.len], mod.exports);
    exports[mod.exports.len] = .{ .name = "command_line", .desc = .{ .global = @intCast(mod.globals.len) } };
    mod.globals = globals;
    mod.exports = exports;
    const meta: wasm.UdonMeta = .{ .version = 1, .fields = &.{.{
        .key = "commandLine",
        .source = .{ .kind = .symbol, .name = "command_line" },
        .type_name = "SystemString",
        .default = .{ .string = "console=hvc" },
    }} };
    var p = try load(mod, meta);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 'c' }, p.global("__G__g0"));
    try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 0xEE }, p.global("__G__g2"));
}

test "signed remainder evaluates a pending dividend on the minus-one path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    for ([_]I{ .{ .i32_const = -1 }, .{ .global_get = 1 } }) |divisor| {
        const body = [_]I{
            .{ .global_get = 0 }, .{ .local_set = 0 },
            .{ .i32_const = 16 }, .{ .i32_const = 127 },
            .{ .i32_store = m },  .{ .local_get = 0 },
            .{ .i32_load = m },   divisor,
            .i32_rem_s,           .drop,
            .{ .local_get = 0 },  .{ .i32_load = m },
            .{ .global_set = 2 },
        };
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &body);
        for ([_]i32{ 16, 65535 }) |addr| {
            var p = try load(mod, null);
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", .{ .int32 = addr });
            _ = p.vm.setVar("__G__g1", .{ .int32 = -1 });
            if (addr == 16) {
                _ = try p.vm.runEvent("run");
                try testing.expectEqual(Value{ .int32 = 127 }, p.global("__G__g2"));
            } else try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        }
    }
}

test "a guarded cursor with two increments may skip its sentinel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const twice = [_]I{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_add, .{ .local_set = 0 } } ** 2;
    const access = [_]I{ .{ .local_get = 0 }, .{ .local_get = 2 }, .i32_add, .{ .global_set = 0 } };
    const guarded_body = access ++ twice;
    // Exercise both the direct if and its br_if-to-inner-block form.
    const cond = [_]I{ .{ .local_get = 0 }, .{ .local_get = 1 }, .i32_lt_u };
    const blocks = [_]I{block(null, &cond ++ &[_]I{ .{ .br_if = 0 }, .{ .br = 1 } })} ++ guarded_body;
    const direct = cond ++ [_]I{ifElse(null, &guarded_body, null)};
    for ([_][]const I{ &direct, &.{block(null, &blocks)} }) |guard| {
        const tail = [_]I{ .{ .local_get = 3 }, .{ .i32_const = -1 }, .i32_add, .{ .local_tee = 3 }, .{ .br_if = 0 } };
        const body = [_]I{ .{ .i32_const = 1 }, .{ .local_set = 1 }, .{ .i32_const = 5 }, .{ .local_set = 2 }, .{ .i32_const = 3 }, .{ .local_set = 3 }, loop(try std.mem.concat(arena.allocator(), I, &.{ guard, &tail })), .{ .local_get = 0 }, .{ .global_set = 1 } };
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .ty = .i32, .count = 4 }}, &body);
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, null, .{ .induction = off });
            defer p.deinit();
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g1"));
        }
    }
}

test "memory.fill validates empty and unsigned-large ranges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][2]i32{ .{ 65536, 0 }, .{ 65537, 0 }, .{ 0, -1 } }) |args| {
        var p = try load(try simpleModule(arena.allocator(), &.{}, &.{}, &.{ .{ .i32_const = args[0] }, .{ .i32_const = 1 }, .{ .i32_const = args[1] }, .memory_fill }), null);
        defer p.deinit();
        if (args[0] == 65536) {
            _ = try p.vm.runEvent("run");
        } else try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    }
}

test "an invalid data.drop reports its segment index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{}, &.{}, &.{.{ .data_drop = 0 }});
    try testing.expectError(error.Invalid, load(mod, null));
}

test "dead constant bitwise operations preserve each explicit host call" {
    const sig = "SystemInt32.__op_LogicalAnd__SystemInt32_SystemInt32__SystemInt32";
    for ([_]I{ .{ .call = 0 }, .i32_and }, [_]usize{ 2, 0 }) |op, expected| {
        const mod: wasm.Module = .{
            .types_ = &.{ .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, void_type },
            .imports = &.{.{ .module = "udon", .name = sig, .desc = .{ .func = 0 } }},
            .funcs = &.{1},
            .exports = &.{.{ .name = "run", .desc = .{ .func = 1 } }},
            .codes = &.{.{ .locals = &.{}, .body = &.{
                .{ .i32_const = 6 }, .{ .i32_const = 3 }, op, .drop,
                .{ .i32_const = 6 }, .{ .i32_const = 3 }, op, .drop,
            } }},
        };
        var p = try load(mod, null);
        defer p.deinit();
        try testing.expectEqual(expected, std.mem.count(u8, p.text, "EXTERN, \"" ++ sig ++ "\""));
    }
}

test "a reentrant host event preserves pending global reads" {
    const global = wasm.module.Global{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = 7 }} };
    const mod: wasm.Module = .{
        .types_ = &.{ .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{} }, void_type },
        .imports = &.{ .{ .module = "udon.instance", .name = "VRCUdonCommonInterfacesIUdonEventReceiver.__SendCustomEvent__SystemString__SystemVoid", .desc = .{ .func = 0 } }, .{ .module = "fields", .name = "self", .desc = .{ .global = .{ .valtype = .i32, .mut = .immutable } } } },
        .globals = &.{ global, global },
        .funcs = &.{ 1, 1 },
        .exports = &.{ .{ .name = "run", .desc = .{ .func = 1 } }, .{ .name = "change", .desc = .{ .func = 2 } } },
        .codes = &.{
            .{ .locals = &.{}, .body = &.{ .{ .global_get = 1 }, .{ .global_get = 0 }, .{ .i32_const = 0 }, .{ .i32_const = 6 }, .{ .call = 0 }, .{ .global_set = 2 } } },
            .{ .locals = &.{}, .body = &.{ .{ .i32_const = 21 }, .{ .global_set = 1 } } },
        },
        .memories = &.{.{ .min = 1, .max = 1 }},
        .datas = &.{.{ .memory_index = 0, .offset = &.{.{ .i32_const = 0 }}, .init = "change" }},
    };
    var p = try load(mod, .{ .version = 1, .fields = &.{.{ .key = "self", .source = .{ .kind = .import, .name = "self" }, .type_name = udon.nodes.behaviour_type, .default = .{ .string = "this" } }} });
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 21 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 7 }, p.global("__G__g2"));
}

test "conditional branch tests both bytes of a halfword without Boolean negation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{}, &.{ .{ .i32_const = 0 }, .{ .global_get = 0 }, .{ .i32_store16 = m }, block(null, &.{ .{ .i32_const = 0 }, .{ .i32_load16_u = m }, .{ .br_if = 0 }, .{ .i32_const = 1 }, .{ .global_set = 1 } }) });
    for ([_]i32{ 0, 256 }) |value| {
        var p = try load(mod, null);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = value });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = @intFromBool(value == 0) }, p.global("__G__g1"));
        try testing.expect(std.mem.indexOf(u8, p.text, "__op_UnaryNegation__") == null);
    }
}

test "parallel translations keep byte operator options per invocation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{.i32}, &.{}, &.{ .{ .i32_const = 0 }, .{ .i32_load8_u = m }, .{ .i32_const = 5 }, .i32_add, .{ .global_set = 0 } });
    const Worker = struct {
        fn check(module: wasm.Module, disable: bool, result: *anyerror!void) void {
            result.* = run(module, disable);
        }
        fn run(module: wasm.Module, disable: bool) !void {
            for (0..4) |_| {
                var p = try loadWith(module, null, .{ .byte_operators = disable });
                defer p.deinit();
                _ = try p.vm.runEvent("run");
                try testing.expectEqual(Value{ .int32 = 5 }, p.global("__G__g0"));
                try testing.expectEqual(!disable, std.mem.indexOf(u8, p.text, "SystemByte.__op_Addition__") != null);
            }
        }
    };
    var first: anyerror!void = {};
    const thread = try std.Thread.spawn(.{}, Worker.check, .{ mod, true, &first });
    const second = Worker.run(mod, false);
    thread.join();
    try first;
    try second;
}

fn externCount(p: *Program, name: []const u8) u64 {
    for (p.vm.resolved) |ext| if (std.mem.eql(u8, ext.text, name)) return ext.count;
    return 0;
}

const address_guard = "SystemConvert.__ToUInt32__SystemInt32__SystemUInt32";

test "only an unavoidable first address check moves into a loop preheader" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 1 };
    const access = [_]I{ .{ .local_get = 0 }, .{ .i32_load8_u = m }, .drop };
    const tail = [_]I{ .{ .local_get = 1 }, .{ .i32_const = 1 }, .i32_sub, .{ .local_tee = 1 }, .{ .br_if = 0 } };
    for ([_]bool{ false, true }) |conditional| {
        const inside: []const I = if (conditional) &.{ .{ .global_get = 1 }, ifElse(null, &access, null) } else &access;
        const code = [_]I{ .{ .global_get = 0 }, .{ .local_set = 0 }, .{ .i32_const = 4 }, .{ .local_set = 1 }, loop(try std.mem.concat(arena.allocator(), I, &.{ inside, &tail })) };
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, &code);
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, null, .{ .dataflow = off, .induction = true, .loop_paths = true, .loop_unroll = true });
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", .{ .int32 = if (conditional) -1 else 8 });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(@as(u64, if (conditional) 0 else if (off) 4 else 1), externCount(&p, address_guard));
            _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
            _ = p.vm.setVar("__G__g1", .{ .int32 = 1 });
            try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        }
    }
}

test "a prior access proves the local base and br_if preserves its pending trap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const zero = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const four = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 },                                                                                        .{ .local_set = 0 },
        block(null, &.{ .{ .local_get = 0 }, .{ .i32_load = zero }, .{ .global_get = 1 }, .{ .br_if = 0 }, .drop }), .{ .local_get = 0 },
        .{ .i32_load = four },                                                                                       .drop,
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off, .guard_elimination = true });
        defer p.deinit();
        _ = p.vm.setVar("__G__g1", .{ .int32 = 1 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(@as(u64, @intFromBool(off)), externCount(&p, address_guard));
        _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    }
}

test "unsigned remainder uses refined branch operands and still traps on zero" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, &.{
        .{ .global_get = 0 }, .{ .local_set = 0 }, .{ .global_get = 1 }, .{ .local_set = 1 },
        block(null, &.{
            .{ .local_get = 0 }, .{ .i32_const = 0 },  .i32_lt_s, .{ .br_if = 0 },
            .{ .local_get = 1 }, .{ .i32_const = 20 }, .i32_lt_u, ifElse(null, &.{ .{ .local_get = 0 }, .{ .local_get = 1 }, .i32_rem_u, .{ .global_set = 2 } }, null),
        }),
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 100 });
        _ = p.vm.setVar("__G__g1", .{ .int32 = 7 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g2"));
        try testing.expectEqual(@as(u64, @intFromBool(!off)), externCount(&p, "SystemInt32.__op_Remainder__SystemInt32_SystemInt32__SystemInt32"));
        _ = p.vm.setVar("__G__g1", .{ .int32 = 0 });
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    }
}

test "known-zero masks and dispatch bounds survive arithmetic and local assignments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 }, .{ .i32_const = 31 }, .i32_shr_u, .{ .i32_const = 2 }, .i32_mul, .{ .i32_const = 1 }, .i32_add, .{ .local_set = 0 },
        block(null, &.{ block(null, &.{
            .{ .local_get = 0 },                                                        .{ .i32_const = 7 }, .i32_and, .{ .i32_const = 1 }, .i32_shr_u,
            .{ .br_table = .{ .labels = &.{ 0, 1, 0, 1, 0, 1, 0, 1 }, .default = 2 } },
        }), .{ .i32_const = 1 }, .{ .global_set = 1 } }),
    });
    var counts: [2]u64 = undefined;
    for ([_]bool{ false, true }, 0..) |off, i| {
        var p = try loadWith(mod, null, .{ .dataflow = off });
        defer p.deinit();
        for ([_]i32{ 0, -1 }) |n| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = n });
            _ = p.vm.setVar("__G__g1", .{ .int32 = 0 });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = @intFromBool(n == 0) }, p.global("__G__g1"));
        }
        counts[i] = p.vm.stats.externs;
        try testing.expectEqual(@as(u64, if (off) 2 else 0), externCount(&p, "SystemInt32.__op_LessThan__SystemInt32_SystemInt32__SystemBoolean"));
    }
    try testing.expect(counts[0] < counts[1]);
}

test "only private immutable global literals propagate into arithmetic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{}, &.{ .{ .global_get = 0 }, .{ .i32_const = 3 }, .i32_mul, .{ .global_get = 1 }, .i32_add, .{ .global_set = 2 } });
    const gs = try arena.allocator().dupe(wasm.module.Global, mod.globals);
    gs[0].ty.mut = .immutable;
    gs[0].init = &.{.{ .i32_const = 7 }};
    gs[1].ty.mut = .immutable;
    mod.globals = gs;
    mod.exports = mod.exports[1..];
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g1", .{ .int32 = 9 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 30 }, p.global("__G__g2"));
        try testing.expectEqual(@as(u64, @intFromBool(off)), externCount(&p, "SystemInt32.__op_Multiplication__SystemInt32_SystemInt32__SystemInt32"));
    }
}

test "an overwritten local loses predicate provenance and an if result meets both wide ranges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i64, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 }, .{ .local_set = 0 }, .{ .local_get = 0 },                                                                                                      .{ .i32_const = 9 }, .i32_eq,
        .{ .global_get = 1 }, .{ .local_set = 0 }, ifElse(.i64, &.{ .{ .local_get = 0 }, .i64_extend_i32_s }, &.{ .{ .global_get = 2 }, .{ .i64_const = 33 }, .i64_shr_u }), .i32_wrap_i64,       .{ .global_set = 3 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g1", .{ .int32 = -13 });
        _ = p.vm.setVar("__G__g2", .{ .int64 = -1 });
        for ([_]i32{ 9, 10 }) |n| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = n });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if (n == 9) -13 else 2147483647 }, p.global("__G__g3"));
        }
    }
}

test "br_if taken edge carries equality into its block exit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 },                                                                            .{ .local_set = 0 },
        block(null, &.{ .{ .i32_const = 7 }, .{ .local_get = 0 }, .i32_eq, .{ .br_if = 0 }, .return_ }), .{ .local_get = 0 },
        .{ .i32_const = 3 },                                                                             .i32_mul,
        .{ .global_set = 1 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off });
        defer p.deinit();
        for ([_]i32{ 8, 7 }) |n| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = n });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if (n == 7) 21 else 0 }, p.global("__G__g1"));
        }
        try testing.expectEqual(@as(u64, @intFromBool(off)), externCount(&p, "SystemInt32.__op_Multiplication__SystemInt32_SystemInt32__SystemInt32"));
    }
}

test "a sign-extended wide load and an unsigned wide load meet conservatively" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i64 }, &.{.{ .count = 1, .ty = .i64 }}, &.{
        .{ .i32_const = 0 },  .{ .i32_const = -1 },                                                                                               .{ .i32_store = m },
        .{ .global_get = 0 }, ifElse(.i64, &.{ .{ .i32_const = 0 }, .{ .i64_load16_s = m } }, &.{ .{ .i32_const = 0 }, .{ .i64_load16_u = m } }), .{ .local_set = 0 },
        .{ .local_get = 0 },  .{ .i64_const = 65535 },                                                                                            .i64_and,
        .{ .global_set = 1 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off });
        defer p.deinit();
        for ([_]i32{ 1, 0 }) |n| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = n });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int64 = 65535 }, p.global("__G__g1"));
        }
        try testing.expectEqual(@as(u64, 2), externCount(&p, "SystemInt64.__op_LogicalAnd__SystemInt64_SystemInt64__SystemInt64"));
    }
}

test "an address guard stays after an observable loop-prefix write" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 2 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 },                                                                                   .{ .local_set = 0 },
        loop(&.{ .{ .i32_const = 37 }, .{ .global_set = 1 }, .{ .local_get = 0 }, .{ .i32_load = m }, .drop }),
    });
    var p = try load(mod, null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
    try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    try testing.expectEqual(Value{ .int32 = 37 }, p.global("__G__g1"));
}

test "a delayed address proof cannot reach an observable global write before the load" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 1 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .ty = .i32, .count = 1 }}, &.{
        .{ .global_get = 0 }, .{ .local_tee = 0 }, .{ .i32_load = m },
        .{ .local_get = 0 },  .{ .i32_const = 2 }, .i32_div_u,
        .{ .global_set = 1 }, .drop,
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
        _ = p.vm.setVar("__G__g1", .{ .int32 = 41 });
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 41 }, p.global("__G__g1"));
    }
}

test "loop bounds converge for a billion-trip limit and keep the live counter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        loop(&.{
            .{ .local_get = 0 },             .{ .i32_const = 1 }, .i32_add,                                                                                        .{ .local_tee = 0 },
            .{ .i32_const = 1_000_000_000 }, .i32_lt_u,           ifElse(null, &.{ .{ .local_get = 0 }, .{ .global_get = 0 }, .i32_lt_u, .{ .br_if = 1 } }, null),
        }),
        .{ .local_get = 0 },
        .{ .global_set = 1 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off, .induction = true });
        defer p.deinit();
        for ([_]i32{ 0, 1, 9, 37 }) |limit| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = limit });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = @max(1, limit) }, p.global("__G__g1"));
        }
    }
}

test "a predicate stops describing its right local after the local is overwritten" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 2 }}, &.{
        .{ .global_get = 0 }, .{ .i32_const = 31 }, .i32_and,            .{ .local_set = 0 },
        .{ .global_get = 1 }, .{ .local_set = 1 },  .{ .local_get = 0 }, .{ .local_get = 1 },
        .i32_ge_u,            .{ .global_get = 2 }, .{ .local_set = 1 }, ifElse(null, &.{ .{ .local_get = 1 }, .{ .i32_const = 0 }, .i32_gt_u, .{ .global_set = 1 } }, null),
    });
    var p = try load(mod, null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = 24 });
    _ = p.vm.setVar("__G__g1", .{ .int32 = 20 });
    _ = p.vm.setVar("__G__g2", .{ .int32 = -1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g1"));
}

test "a proven nonwrapping subtraction and left shift remove the address guard" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 },                                                                                                                                     .{ .i32_const = 31 }, .i32_and, .{ .local_tee = 0 }, .{ .i32_const = 8 }, .i32_ge_u,
        ifElse(null, &.{ .{ .local_get = 0 }, .{ .i32_const = 8 }, .i32_sub, .{ .i32_const = 3 }, .i32_shl, .{ .i32_load8_u = m }, .{ .global_set = 1 } }, null),
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .dataflow = off, .byte_operators = true });
        defer p.deinit();
        for ([_]i32{ 7, 8, 31, -1 }) |x| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = x });
            _ = p.vm.setVar("__G__g1", .{ .int32 = -1 });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if ((x & 31) < 8) -1 else 0 }, p.global("__G__g1"));
        }
        try testing.expectEqual(@as(u64, if (off) 3 else 0), externCount(&p, address_guard));
    }
}

test "a relational upper bound admits the default in a padded jump table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, &.{
        .{ .global_get = 0 }, .{ .local_set = 0 }, .{ .global_get = 1 }, .{ .i32_const = 15 }, .i32_and, .{ .local_set = 1 },
        .{ .local_get = 0 },  .{ .local_get = 1 }, .i32_le_u,
        ifElse(null, &.{block(null, &.{
            block(null, &.{
                .{ .local_get = 0 }, .{ .br_table = .{ .labels = &.{ 0, 1, 0 }, .default = 2 } },
            }),
            .{ .i32_const = 7 },
            .{ .global_set = 2 },
        })}, null),
    });
    for ([_]bool{ false, true }) |disabled| {
        var p = try loadWith(mod, null, .{ .direct_jump_tables = disabled });
        defer p.deinit();
        _ = p.vm.setVar("__G__g1", .{ .int32 = 15 });
        for ([_]i32{ 0, 1, 2, 3, 15, 16, -1 }) |x| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = x });
            _ = p.vm.setVar("__G__g2", .{ .int32 = 0 });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if (x == 0 or x == 2) 7 else 0 }, p.global("__G__g2"));
        }
        try testing.expectEqual(@as(u64, if (disabled) 0 else 5), externCount(&p, "SystemUInt32Array.__Get__SystemInt32__SystemUInt32"));
    }
}

test "unsigned copy webs shift high-bit values at both widths and cross the signed ABI" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (.{ ValType.i32, ValType.i64 }) |ty| {
        const count: I = if (ty == .i32) .{ .i32_const = 1 } else .{ .i64_const = 1 };
        const shift: I = if (ty == .i32) .i32_shr_u else .i64_shr_u;
        const mod = try simpleModule(arena.allocator(), &.{ ty, ty }, &.{ .{ .count = 2, .ty = ty }, .{ .count = 1, .ty = .i32 } }, &.{
            .{ .global_get = 0 }, .{ .local_set = 0 },  .{ .i32_const = 3 }, .{ .local_set = 2 },
            loop(&.{
                .{ .local_get = 0 }, .{ .local_set = 1 }, .{ .local_get = 1 }, count,               shift,           .{ .local_set = 0 },
                .{ .local_get = 2 }, .{ .i32_const = 1 }, .i32_sub,            .{ .local_tee = 2 }, .{ .br_if = 0 },
            }),
            .{ .local_get = 0 },  .{ .global_set = 1 },
        });
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, null, .{ .unsigned_locals = off, .loop_unroll = true });
            defer p.deinit();
            const bits: u64 = if (ty == .i32) 0xf0000078 else 0xf000000000000078;
            _ = p.vm.setVar("__G__g0", valueOf(ty, bits));
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(bits >> 3, bitsOf(p.global("__G__g1")));
            const typ = comptime translate_.uintType(ty);
            try testing.expectEqual(@as(u64, if (off) 0 else 3), externCount(&p, typ ++ ".__op_RightShift__" ++ typ ++ "_SystemInt32__" ++ typ));
        }
    }
}

test "store coalescing retains partial writes on the bounds trap and reads overlapping copies in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const four = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    const eight = wasm.instruction.MemArg{ .@"align" = 0, .offset = 8 };
    const mod = try simpleModule(arena.allocator(), &.{.i32}, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 },    .{ .local_set = 0 },
        .{ .local_get = 0 },     .{ .i32_const = 123 },
        .{ .i32_store = m },     .{ .local_get = 0 },
        .{ .i32_const = 254 },   .{ .i32_store = four },
        .{ .local_get = 0 },     .{ .i32_const = -9 },
        .{ .i32_store = eight }, .{ .i32_const = 4 },
        .{ .i32_const = 0 },     .{ .i32_load = m },
        .{ .i32_store = m },     .{ .i32_const = 8 },
        .{ .i32_const = 4 },     .{ .i32_load = m },
        .{ .i32_store = m },     .{ .i32_const = 16 },
        .{ .i32_const = 0 },     .{ .i32_load = m },
        .{ .i32_store = m },     .{ .i32_const = 20 },
        .{ .i32_const = 4 },     .{ .i32_load = m },
        .{ .i32_store = m },     .{ .i32_const = 0 },
        .{ .i32_const = 0 },     .{ .i32_store = m },
        .{ .i32_const = 4 },     .{ .i32_const = 0 },
        .{ .i32_store = m },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .store_coalescing = off });
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(@as(u32, 0), word(&p, 4));
        for ([_]usize{ 8, 16, 20 }) |addr| try testing.expectEqual(@as(u32, 123), word(&p, addr));
        try testing.expectEqual(@as(u64, @intFromBool(!off)), externCount(&p, "SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid"));
        _ = p.vm.setVar("__G__g0", .{ .int32 = 65532 });
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(@as(u32, 123), word(&p, 65532));
    }
}

test "BigMul, signed DivRem and ordered selects agree on negative operands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i64, .i32, .i32, .i32, .i32 }, &.{}, &.{
        .{ .global_get = 0 }, .i64_extend_i32_s,    .{ .global_get = 1 }, .i64_extend_i32_s,    .i64_mul,             .{ .global_set = 2 },
        .{ .global_get = 0 }, .{ .global_get = 1 }, .i32_div_s,           .{ .global_set = 3 }, .{ .global_get = 0 }, .{ .global_get = 1 },
        .i32_rem_s,           .{ .global_set = 4 }, .{ .global_get = 0 }, .{ .global_get = 1 }, .{ .global_get = 0 }, .{ .global_get = 1 },
        .i32_lt_s,            .select,              .{ .global_set = 5 }, .{ .global_get = 0 }, .{ .global_get = 1 }, .{ .global_get = 1 },
        .{ .global_get = 0 }, .i32_le_s,            .select,              .{ .global_set = 6 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .extern_fusions = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = -23 });
        _ = p.vm.setVar("__G__g1", .{ .int32 = 7 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int64 = -161 }, p.global("__G__g2"));
        for ([_][]const u8{ "__G__g3", "__G__g4", "__G__g5", "__G__g6" }, [_]i32{ -3, -2, -23, 7 }) |name, n|
            try testing.expectEqual(Value{ .int32 = n }, p.global(name));
        for ([_][]const u8{ "SystemMath.__BigMul__SystemInt32_SystemInt32__SystemInt64", "SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32", "SystemMath.__Min__SystemInt32_SystemInt32__SystemInt32", "SystemMath.__Max__SystemInt32_SystemInt32__SystemInt32" }) |name|
            try testing.expectEqual(@as(u64, @intFromBool(!off)), externCount(&p, name));
    }
}

test "unused fused quotient and remainder still trap before a visible store" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (.{ ValType.i32, ValType.i64 }) |ty| {
        const mod = try simpleModule(arena.allocator(), &.{ ty, ty, .i32 }, &.{}, &.{
            .{ .global_get = 0 }, .{ .global_get = 1 }, if (ty == .i32) .i32_div_s else .i64_div_s, .drop,
            .{ .global_get = 0 }, .{ .global_get = 1 }, if (ty == .i32) .i32_rem_s else .i64_rem_s, .drop,
            .{ .i32_const = 1 },  .{ .global_set = 2 },
        });
        const min: u64 = if (ty == .i32) 1 << 31 else 1 << 63;
        for ([_]u64{ 0, std.math.maxInt(u64), 1 }) |divisor| {
            var p = try load(mod, null);
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", valueOf(ty, min));
            _ = p.vm.setVar("__G__g1", valueOf(ty, divisor));
            if (divisor == 1) {
                _ = try p.vm.runEvent("run");
                try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g2"));
            } else {
                try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
                try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g2"));
            }
        }
    }
}

test "transitive loop invariants keep a byte address pending and float chains execute in the preheader" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .f64, .f64, .i32 }, &.{ .{ .count = 2, .ty = .i32 }, .{ .count = 1, .ty = .f64 } }, &.{
        .{ .global_get = 0 }, .{ .local_set = 0 },   .{ .global_get = 1 }, .{ .local_set = 2 },
        .{ .i32_const = 10 }, .{ .i32_const = 255 }, .{ .i32_store8 = m }, .{ .i32_const = 3 },
        .{ .local_set = 1 },
        .{ .loop = .{ .bt = .{ .value = .f64 }, .body = &.{
            .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_mul,            .{ .i32_const = 4 }, .i32_add,  .{ .i32_load8_u = m }, .i32_eqz,            .{ .global_set = 3 },
            .{ .local_get = 2 }, .f64_abs,            .{ .f64_const = 4 }, .f64_mul,            .f64_sqrt, .{ .local_get = 1 },   .{ .i32_const = 1 }, .i32_sub,
            .{ .local_tee = 1 }, .{ .br_if = 0 },
        } } },
        .{ .global_set = 2 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .loop_invariants = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 3 });
        _ = p.vm.setVar("__G__g1", .{ .double = -9 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .double = 6 }, p.global("__G__g2"));
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g3"));
        try testing.expectEqual(@as(u64, 3), externCount(&p, "SystemBitConverter.__ToBoolean__SystemByteArray_SystemInt32__SystemBoolean"));
        try testing.expectEqual(@as(u64, if (off) 3 else 1), externCount(&p, "SystemMath.__Sqrt__SystemDouble__SystemDouble"));
    }
}

test "multi-caller stack returns preserve caller temporaries while callees share scratch slots" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const compute = [_]I{ .{ .local_get = 0 }, .{ .i32_const = 5 }, .i32_mul, .{ .i32_const = 3 }, .i32_sub };
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{
            .{ .global_get = 0 }, .{ .i32_const = 9 }, .i32_mul,
            .{ .i32_const = 3 },  .{ .call = 1 },      .i32_add,
            .{ .i32_const = 4 },  .{ .call = 1 },      .i32_add,
            .{ .i32_const = 5 },  .{ .call = 2 },      .i32_add,
            .{ .global_set = 1 },
        } },
        .{ .ty = i_i, .body = &compute },
        .{ .ty = i_i, .body = &compute },
    }, &.{}, null);
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .inlining = true, .stack_return = off, .shared_temps = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 2 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 69 }, p.global("__G__g1"));
        try testing.expectEqual(!off, p.vm.getVar("__return_to") != null);
        try testing.expectEqual(!off, p.vm.getVar("__tmp_SystemInt32_0") != null);
    }
}

test "signed byte loads sign extend each possible byte at both widths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i64 }, &.{}, &.{
        .{ .i32_const = 3 }, .{ .global_get = 0 },  .{ .i32_store8 = m },
        .{ .i32_const = 3 }, .{ .i32_load8_s = m }, .{ .global_set = 1 },
        .{ .i32_const = 3 }, .{ .i64_load8_s = m }, .{ .global_set = 2 },
    });
    for ([_]bool{ false, true }) |without_assembly| {
        var p = try loadWith(mod, null, .{ .assembly = without_assembly });
        defer p.deinit();
        for (0..256) |i| {
            const byte: u8 = @intCast(i);
            _ = p.vm.setVar("__G__g0", .{ .int32 = byte });
            _ = try p.vm.runEvent("run");
            const expected: i8 = @bitCast(byte);
            try testing.expectEqual(Value{ .int32 = expected }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int64 = expected }, p.global("__G__g2"));
        }
        // Both widths can reuse the same shifted byte in the assembly pass.
        try testing.expectEqual(@as(u64, if (without_assembly) 512 else 256), externCount(&p, "SystemByte.__op_LeftShift__SystemByte_SystemByte__SystemInt32"));
    }
}

test "Boolean tees and selects and masked byte copies preserve their narrow values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .ty = .i32, .count = 5 }}, &.{
        .{ .global_get = 0 }, .i32_eqz,             .{ .local_tee = 0 },                                                                                            .{ .local_set = 1 },
        .{ .local_get = 1 },  .{ .global_get = 0 }, .{ .i32_const = 3 },                                                                                            .i32_eq,
        .i32_or,              .{ .local_get = 0 },  .{ .global_get = 0 },                                                                                           .select,
        .{ .local_set = 2 },  .{ .global_get = 0 }, .{ .i32_const = 63 },                                                                                           .i32_and,
        .{ .local_set = 3 },  .{ .local_get = 3 },  .{ .local_set = 4 },                                                                                            .{ .i32_const = 0 },
        .{ .local_get = 3 },  .{ .i32_store8 = m }, .{ .i32_const = 1 },                                                                                            .{ .local_get = 4 },
        .{ .i32_store8 = m }, .{ .local_get = 2 },  ifElse(null, &.{ .{ .i32_const = 1 }, .{ .global_set = 1 } }, &.{ .{ .i32_const = 0 }, .{ .global_set = 1 } }),
    });
    var p = try load(mod, null);
    defer p.deinit();
    for ([_]i32{ 0, 1, 3, -1, 67 }) |n| {
        _ = p.vm.setVar("__G__g0", .{ .int32 = n });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = @intFromBool(n == 0 or n == 3) }, p.global("__G__g1"));
        try testing.expectEqual(@as(u32, @intCast(n & 63)) * 257, word(&p, 0));
    }
    try testing.expectEqual(@as(u64, 0), externCount(&p, "SystemConvert.__ToInt32__SystemBoolean__SystemInt32"));
}

test "absorbing integer identities still execute trapping loads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    for ([_]I{ .i32_mul, .i32_and, .i32_or, .i32_rem_u }) |op| {
        const rhs: i32 = if (op == .i32_or) -1 else if (op == .i32_rem_u) 1 else 0;
        const mod = try simpleModule(arena.allocator(), &.{.i32}, &.{}, &.{ .{ .global_get = 0 }, .{ .i32_load = m }, .{ .i32_const = rhs }, op, .drop });
        var p = try load(mod, null);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 65533 });
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
    }
}

test "all unsigned scalar operators and staging overloads are available in the target and emulator" {
    inline for (.{ "SystemUInt32", "SystemUInt64" }) |t| {
        inline for (.{ "Addition", "Subtraction", "Multiplication", "Division", "LogicalAnd", "LogicalOr", "LogicalXor", "LeftShift", "RightShift", "LessThan", "LessThanOrEqual", "GreaterThan", "GreaterThanOrEqual", "Equality", "Inequality" }, 0..) |name, i| {
            const rhs = if (i == 7 or i == 8) "SystemInt32" else t;
            const result = if (i >= 9) "SystemBoolean" else t;
            const sig = t ++ ".__op_" ++ name ++ "__" ++ t ++ "_" ++ rhs ++ "__" ++ result;
            try testing.expect(udon.nodes.exists(sig));
            try testing.expect(udon.externs.lookup(sig) != null);
        }
        inline for (.{ "SystemByte", "SystemSingle", "SystemDouble", "SystemInt32", "SystemInt64" }) |dst| {
            const sig = "SystemConvert.__To" ++ dst["System".len..] ++ "__" ++ t ++ "__" ++ dst;
            try testing.expect(udon.nodes.exists(sig));
            try testing.expect(udon.externs.lookup(sig) != null);
        }
        inline for (.{ "SystemUInt16", "SystemInt32", "SystemInt64" }) |src| {
            const sig = "SystemConvert.__To" ++ t["System".len..] ++ "__" ++ src ++ "__" ++ t;
            try testing.expect(udon.nodes.exists(sig));
            try testing.expect(udon.externs.lookup(sig) != null);
        }
        // Typed arrays use dynamicCall's common ctor/Get/Set implementation.
        // The high-bit copy-web test exercises these arrays in both directions.
        inline for (.{ t ++ "Array.__ctor__SystemInt32__" ++ t ++ "Array", t ++ "Array.__Get__SystemInt32__" ++ t, t ++ "Array.__Set__SystemInt32_" ++ t ++ "__SystemVoid" }) |sig|
            try testing.expect(udon.nodes.exists(sig));
        inline for (.{ "SystemBitConverter.__To" ++ t["System".len..] ++ "__SystemByteArray_SystemInt32__" ++ t, "SystemConvert.__To" ++ t["System".len..] ++ "__SystemByte__" ++ t, "SystemMath.__Min__" ++ t ++ "_" ++ t ++ "__" ++ t, "SystemMath.__Max__" ++ t ++ "_" ++ t ++ "__" ++ t }) |sig| {
            try testing.expect(udon.nodes.exists(sig));
            try testing.expect(udon.externs.lookup(sig) != null);
        }
    }
}

test "a pending byte load dispatches through a complete byte-domain table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{}, &.{
        .{ .i32_const = 0 }, .{ .global_get = 0 }, .{ .i32_store8 = m },
        block(null, &.{ block(null, &.{
            .{ .i32_const = 0 }, .{ .i32_load8_u = m }, .{ .br_table = .{ .labels = &.{ 0, 1, 0 }, .default = 1 } },
        }), .{ .i32_const = 1 }, .{ .global_set = 1 } }),
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .direct_jump_tables = off });
        defer p.deinit();
        for ([_]i32{ 0, 1, 2, 3, 128, 255 }) |n| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = n });
            _ = p.vm.setVar("__G__g1", .{ .int32 = 0 });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = @intFromBool(n == 0 or n == 2) }, p.global("__G__g1"));
        }
        try testing.expectEqual(@as(u64, if (off) 0 else 6), externCount(&p, "SystemUInt32Array.__Get__SystemInt32__SystemUInt32"));
    }
}

test "signed remainder first preserves intervening effects on division overflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (.{ ValType.i32, ValType.i64 }) |ty| {
        const mod = try simpleModule(arena.allocator(), &.{ ty, ty, ty, ty }, &.{}, &.{
            .{ .global_get = 0 }, .{ .global_get = 1 }, if (ty == .i32) .i32_rem_s else .i64_rem_s, .{ .global_set = 2 },
            .{ .global_get = 0 }, .{ .global_get = 1 }, if (ty == .i32) .i32_div_s else .i64_div_s, .{ .global_set = 3 },
        });
        var p = try load(mod, null);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", valueOf(ty, if (ty == .i32) 1 << 31 else 1 << 63));
        _ = p.vm.setVar("__G__g1", valueOf(ty, std.math.maxInt(u64)));
        _ = p.vm.setVar("__G__g2", valueOf(ty, 42));
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(@as(u64, 0), bitsOf(p.global("__G__g2")));
    }
}

test "folded float expressions preserve negative zero, square roots and comparisons" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .f32, .f64, .i32 }, &.{}, &.{
        .{ .f32_const = 0.0 },  .f32_neg,                            .{ .f32_const = 4.0 }, .f32_div, .{ .global_set = 0 },
        .{ .f64_const = -2.0 }, .f64_abs,                            .{ .f64_const = 8.0 }, .f64_mul, .f64_sqrt,
        .{ .global_set = 1 },   .{ .f64_const = std.math.nan(f64) }, .{ .f64_const = 4.0 }, .f64_lt,  .{ .global_set = 2 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .extern_fusions = off });
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(@as(u64, 0x80000000), bitsOf(p.global("__G__g0")));
        try testing.expectEqual(Value{ .double = 4.0 }, p.global("__G__g1"));
        try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g2"));
        try testing.expectEqual(@as(u64, @intFromBool(off)), externCount(&p, "SystemMath.__Sqrt__SystemDouble__SystemDouble"));
    }
}

test "a loaded word flows through XOR and logical shift without a signed boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{}, &.{
        .{ .i32_const = 0 },          .{ .global_get = 0 }, .{ .i32_store = m },
        .{ .i32_const = 4 },          .{ .i32_const = 0 },  .{ .i32_load = m },
        .{ .i32_const = 0x12345678 }, .i32_xor,             .{ .i32_const = 4 },
        .i32_shr_u,                   .{ .i32_store = m },  .{ .i32_const = 4 },
        .{ .i32_load = m },           .{ .global_set = 1 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .unsigned_locals = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 0x0edcba98 }, p.global("__G__g1"));
        try testing.expectEqual(@as(u64, @intFromBool(!off)), externCount(&p, "SystemUInt32.__op_LogicalXor__SystemUInt32_SystemUInt32__SystemUInt32"));
    }
}

test "portable wraps feed a shared mask on either arm of a Wasm if" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i64, .i32 }, &.{}, &.{
        .{ .global_get = 0 },
        ifElse(.i32, &.{ .{ .global_get = 1 }, .i32_wrap_i64 }, &.{.{ .i32_const = -17 }}),
        .{ .i32_const = 255 },
        .i32_and,
        .{ .global_set = 2 },
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .merge_wrap_masks = off, .unsigned_locals = true });
        defer p.deinit();
        _ = p.vm.setVar("__G__g1", .{ .int64 = 0x1357_2468_9abc_def0 });
        for ([_]i32{ 0, 1 }) |condition| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = condition });
            try testing.expect(try p.vm.runEvent("run"));
            try testing.expectEqual(Value{ .int32 = if (condition == 0) 239 else 240 }, p.global("__G__g2"));
        }
        const shift = "SystemInt64.__op_RightShift__SystemInt64_SystemInt32__SystemInt64";
        try testing.expectEqual(@as(u64, @intFromBool(off)), externCount(&p, shift));
    }
}

test "unsigned min and max retain high-bit order at both widths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (.{ ValType.i32, ValType.i64 }) |ty| {
        const shr: I = if (ty == .i32) .i32_shr_u else .i64_shr_u;
        const shift0 = [_]I{ .{ .local_get = 0 }, .{ .global_get = 2 }, shr, .{ .local_set = 0 } };
        const shift1 = [_]I{ .{ .local_get = 1 }, .{ .global_get = 2 }, shr, .{ .local_set = 1 } };
        const choose = [_]I{ .{ .local_get = 0 }, .{ .local_get = 1 }, .{ .local_get = 0 }, .{ .local_get = 1 } };
        const body = shift0 ++ shift1 ++ shift0 ++ shift1 ++ choose ++ [_]I{ if (ty == .i32) .i32_lt_u else .i64_lt_u, .select, .{ .global_set = 3 } } ++ choose ++
            [_]I{ if (ty == .i32) .i32_ge_u else .i64_ge_u, .select, .{ .global_set = 4 }, .{ .local_get = 2 }, .{ .i32_const = 1 }, .i32_sub, .{ .local_tee = 2 }, .{ .br_if = 0 } };
        const mod = try simpleModule(arena.allocator(), &.{ ty, ty, ty, ty, ty }, &.{ .{ .count = 2, .ty = ty }, .{ .count = 1, .ty = .i32 } }, &.{
            .{ .global_get = 0 }, .{ .local_set = 0 }, .{ .global_get = 1 }, .{ .local_set = 1 }, .{ .i32_const = 2 }, .{ .local_set = 2 }, loop(&body),
        });
        var p = try load(mod, null);
        defer p.deinit();
        const high: u64 = if (ty == .i32) 0xfedcba98 else 0xfedcba9876543210;
        _ = p.vm.setVar("__G__g0", valueOf(ty, high));
        _ = p.vm.setVar("__G__g1", valueOf(ty, 17));
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(@as(u64, 17), bitsOf(p.global("__G__g3")));
        try testing.expectEqual(high, bitsOf(p.global("__G__g4")));
        const typ = comptime translate_.uintType(ty);
        inline for (.{ "Min", "Max" }) |name|
            try testing.expectEqual(@as(u64, 2), externCount(&p, "SystemMath.__" ++ name ++ "__" ++ typ ++ "_" ++ typ ++ "__" ++ typ));
    }
}

test "a negated floating condition selects the mask for unordered inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .f64, .i32, .i32 }, &.{}, &.{
        .{ .i32_const = 0 },  .{ .global_get = 0 },                                                                                           .{ .f64_const = 1 },  .f64_lt,              .i32_eqz,            .i32_sub,
        .{ .i32_const = 42 }, .i32_and,                                                                                                       .{ .global_set = 1 }, .{ .global_get = 0 }, .{ .f64_const = 1 }, .f64_lt,
        .i32_eqz,             ifElse(null, &.{ .{ .i32_const = 1 }, .{ .global_set = 2 } }, &.{ .{ .i32_const = 0 }, .{ .global_set = 2 } }),
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .extern_fusions = off });
        defer p.deinit();
        for ([_]f64{ -1, 1, std.math.nan(f64) }) |x| {
            _ = p.vm.setVar("__G__g0", .{ .double = x });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if (x < 1) 0 else 42 }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int32 = if (x < 1) 0 else 1 }, p.global("__G__g2"));
        }
        try testing.expectEqual(@as(u64, if (off) 3 else 0), externCount(&p, "SystemInt32.__op_Subtraction__SystemInt32_SystemInt32__SystemInt32"));
    }
}

test "a concrete DivRem reference keeps the live recursion parameter in an Int32 frame" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .global_get = 0 }, .{ .call = 1 }, .{ .global_set = 1 } } },
        .{ .ty = i_i, .body = &.{
            .{ .local_get = 0 }, .i32_eqz,
            ifElse(.i32, &.{.{ .i32_const = 0 }}, &.{
                .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_div_s, .drop,
                .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_rem_s, .drop,
                .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub,   .{ .call = 1 },
                .{ .local_get = 0 }, .i32_add,
            }),
        } },
    }, &.{}, null);
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, unrolled(0), .{ .typed_frames = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 4 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 10 }, p.global("__G__g1"));
        try testing.expectEqual(@as(u64, 4), externCount(&p, "SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32"));
        try testing.expectEqual(@as(u64, if (off) 4 else 0), externCount(&p, "SystemObjectArray.__Set__SystemInt32_SystemObject__SystemVoid"));
    }
}

test "a widened signed invariant feeds an Int64 multiply in the preheader" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i64 }, &.{.{ .ty = .i32, .count = 2 }}, &.{
        .{ .global_get = 0 },                                                                                                                                                                              .{ .local_set = 0 }, .{ .i32_const = 3 }, .{ .local_set = 1 },
        loop(&.{ .{ .local_get = 0 }, .i64_extend_i32_s, .{ .i64_const = 3 }, .i64_mul, .{ .global_set = 1 }, .{ .local_get = 1 }, .{ .i32_const = 1 }, .i32_sub, .{ .local_tee = 1 }, .{ .br_if = 0 } }),
    });
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .loop_invariants = off, .loop_unroll = true });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = -17 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int64 = -51 }, p.global("__G__g1"));
        try testing.expectEqual(@as(u64, if (off) 3 else 1), externCount(&p, "SystemConvert.__ToInt64__SystemInt32__SystemInt64"));
        try testing.expectEqual(@as(u64, if (off) 3 else 1), externCount(&p, "SystemInt64.__op_Multiplication__SystemInt64_SystemInt64__SystemInt64"));
    }
}

test "tail calls rotate arguments, reset locals, and keep the original function label" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const recurse = [_]I{
        .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub,
        .{ .local_get = 2 }, .{ .local_get = 1 }, .{ .call = 1 },
    };
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{
            .{ .global_get = 1 }, .{ .i32_const = 17 }, .{ .i32_const = 29 }, .{ .call = 1 }, .{ .global_set = 0 },
        } },
        .{
            .ty = .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} },
            .locals = &.{.{ .count = 1, .ty = .i64 }},
            .body = &.{
                .{ .local_get = 3 },                                          .i64_eqz,             .i32_eqz,
                ifElse(null, &.{ .{ .i32_const = -1 }, .{ .br = 1 } }, null), .{ .i64_const = 42 }, .{ .local_set = 3 },
                .{ .local_get = 0 },                                          .i32_eqz,             ifElse(.i32, &.{.{ .local_get = 1 }}, &.{block(.i32, &recurse)}),
            },
        },
    }, &.{}, null);
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, unrolled(0), .{ .tail_rec = off, .inlining = true });
        defer p.deinit();
        // The module initializer itself returns indirectly once.
        _ = try p.vm.runEvent("run");
        const warm = p.vm.stats;
        for ([_]i32{ 0, 1, 20, if (off) 31 else 10_001 }) |n| {
            _ = p.vm.setVar("__G__g1", .{ .int32 = n });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if (n & 1 == 0) 17 else 29 }, p.global("__G__g0"));
        }
        if (!off) {
            try testing.expect(p.vm.getVar("__frame_depth") == null);
            try testing.expectEqual(@as(u64, 0), p.vm.stats.sub(warm).ops[@intFromEnum(udon.vm.Opcode.jump_indirect)]);
        }
    }
}

test "inlined returns and branch tables preserve caller operands and fresh locals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .locals = &.{.{ .count = 1, .ty = .i32 }}, .body = &.{
            loop(&.{ .{ .global_get = 0 }, .{ .i32_const = 7 }, .{ .local_get = 0 }, .{ .call = 1 }, .i32_add, .i32_add, .{ .global_set = 0 }, .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_add, .{ .local_tee = 0 }, .{ .i32_const = 4 }, .i32_ne, .{ .br_if = 0 } }),
        } },
        .{ .ty = i_i, .locals = &.{.{ .count = 1, .ty = .f64 }}, .body = &.{
            .{ .local_get = 1 },                                      .{ .f64_const = 0 },                                                                                                    .f64_ne,             ifElse(null, &.{ .{ .i32_const = -500 }, .return_ }, null),
            .{ .f64_const = 3 },                                      .{ .local_set = 1 },                                                                                                    .{ .local_get = 0 }, .i32_eqz,
            ifElse(null, &.{ .{ .i32_const = 10 }, .return_ }, null), block(.i32, &.{ .{ .i32_const = 20 }, .{ .local_get = 0 }, .{ .br_table = .{ .labels = &.{ 1, 0 }, .default = 1 } } }), .{ .i32_const = 1 }, .i32_add,
        } },
    }, &.{}, null);
    for ([_]bool{ true, false }) |off| {
        var p = try loadWith(mod, null, .{ .inlining = off, .loop_unroll = true });
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 99 }, p.global("__G__g0"));
        try testing.expectEqual(off, p.vm.getVar("__f1_P0__") != null);
    }
}

test "primary and secondary affine IVs cross signed wrap and keep the exit value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const x: i32 = 0x7fff_fffc;
    const limit = x +% 32;
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .count = 4, .ty = .i32 }}, &.{
        .{ .global_get = 1 }, .{ .local_set = 1 },  .{ .i32_const = x }, .{ .local_set = 0 },
        block(null, &.{loop(&.{
            .{ .local_get = 0 },  .{ .i32_const = limit }, .i32_eq,                  .{ .br_if = 1 },
            .{ .local_get = 1 },  .{ .local_get = 0 },     .i32_add,                 .{ .local_tee = 3 },
            .{ .i32_const = 32 }, .i32_add,                .{ .local_get = 3 },      .{ .i32_const = -17 },
            .i32_add,             .i32_xor,                .{ .local_get = 1 },      .{ .local_get = 0 },
            .{ .i32_const = 34 }, .i32_shl,                .i32_add,                 .{ .i32_const = 7 },
            .i32_add,             .i32_xor,                .{ .i32_const = x +% 6 }, .{ .local_get = 0 },
            .i32_eq,              .i32_add,                .{ .local_get = 2 },      .i32_add,
            .{ .local_set = 2 },  .{ .i32_const = 2 },     .{ .local_get = 0 },      .i32_add,
            .{ .local_set = 0 },  .{ .br = 0 },
        })}),
        .{ .local_get = 2 },  .{ .global_set = 0 }, .{ .local_get = 0 }, .{ .global_set = 2 },
    });
    var counts: [2]u64 = undefined;
    for ([_]bool{ true, false }, &counts) |off, *cost| {
        var p = try loadWith(mod, null, .{ .iv_strength_reduction = off, .induction = true, .loop_unroll = true });
        defer p.deinit();
        const base: i32 = -0x7fff_ffe0;
        _ = p.vm.setVar("__G__g1", .{ .int32 = base });
        _ = try p.vm.runEvent("run");
        var sum: i32 = 0;
        for (0..16) |i| {
            const iv = x +% @as(i32, @intCast(2 * i));
            sum +%= (base +% iv +% 32) ^ (base +% iv -% 17) ^ (base +% (iv *% 4) +% 7);
            sum +%= @intFromBool(i == 3);
        }
        try testing.expectEqual(Value{ .int32 = sum }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = limit }, p.global("__G__g2"));
        cost.* = p.vm.stats.externs;
    }
    try testing.expect(counts[1] < counts[0]);
}

test "rebased memory addresses retain the unsigned nonwrapping memarg offset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, &.{
        .{ .global_get = 0 }, .{ .local_set = 1 }, .{ .i32_const = -2 }, .{ .local_set = 0 },
        block(null, &.{loop(&.{
            .{ .local_get = 0 },  .i32_eqz,             .{ .br_if = 1 },
            .{ .local_get = 1 },  .{ .local_get = 0 },  .i32_add,
            .{ .i32_const = 1 },  .i32_add,             .{ .i32_load8_u = .{ .@"align" = 0, .offset = 8 } },
            .drop,                .{ .global_get = 1 }, .{ .i32_const = 1 },
            .i32_add,             .{ .global_set = 1 }, .{ .local_get = 0 },
            .{ .i32_const = -1 }, .i32_sub,             .{ .local_set = 0 },
            .{ .br = 0 },
        })}),
    });
    const rebased = try @import("iv_sr.zig").optimize(arena.allocator(), mod.codes[0], &.{}, mod, false);
    try testing.expect(rebased.locals.len > mod.codes[0].locals.len);
    for ([_]translate_.Disable{
        .{ .iv_strength_reduction = true, .loop_unroll = true },
        .{ .loop_unroll = true },
        .{},
    }) |disable| {
        var p = try loadWith(mod, null, disable);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 1 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g1"));
        _ = p.vm.setVar("__G__g0", .{ .int32 = 0 });
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 2 }, p.global("__G__g1"));
    }
}

test "full and partial counted loops preserve discarded traps, branch depth and the final IV" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]i32{ 0, 1, 4, 8, 16, 32 }) |n| {
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
            .{ .i32_const = n }, .{ .local_set = 0 },
            block(null, &.{
                block(null, &.{loop(&.{
                    .{ .local_get = 0 }, .i32_eqz, .{ .br_if = 2 },
                    .{ .global_get = 2 }, .{ .i32_load8_u = .{ .@"align" = 0, .offset = 0 } }, // discarded by the backedge
                    .{ .global_get = 0 }, .{ .local_get = 0 },
                    .i32_add,             .{ .global_set = 0 },
                    .{ .local_get = 0 },  .{ .i32_const = 1 },
                    .i32_sub,             .{ .local_set = 0 },
                    .{ .br = 0 },
                })}),
                .{ .i32_const = -999 },
                .{ .global_set = 0 },
            }),
            .{ .local_get = 0 }, .{ .global_set = 1 },
        });
        var counts: [2]u64 = undefined;
        for ([_]bool{ true, false }, &counts) |off, *cost| {
            var p = try loadWith(mod, null, .{ .loop_unroll = off, .iv_strength_reduction = true });
            defer p.deinit();
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = @divExact(n * (n + 1), 2) }, p.global("__G__g0"));
            try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g1"));
            cost.* = p.vm.stats.ops[@intFromEnum(udon.vm.Opcode.jump_if_false)];
            _ = p.vm.setVar("__G__g2", .{ .int32 = -1 });
            if (n > 0) try testing.expectError(error.UdonFault, p.vm.runEvent("run")) else _ = try p.vm.runEvent("run");
        }
        if (n >= 4) try testing.expect(counts[1] < counts[0]);
    }
}

test "dynamic unrolling handles wrap, unsigned distance, short tails and mandatory first iterations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |bottom| {
        for ([_]I{ .i32_ne, .i32_lt_s, .i32_lt_u }) |comparison| {
            const work = [_]I{ .{ .global_get = 2 }, .{ .i32_const = 1 }, .i32_add, .{ .global_set = 2 }, .{ .global_get = 2 }, .{ .i32_const = 12 }, .i32_eq, ifElse(null, &.{.return_}, null), .{ .local_get = 0 }, .{ .i32_const = 2 }, .i32_add, .{ .local_set = 0 } };
            const check = [_]I{ .{ .local_get = 0 }, .{ .local_get = 1 }, comparison, .{ .br_if = 0 } };
            const opposite: I = switch (comparison) {
                .i32_ne => .i32_eq,
                .i32_lt_s => .i32_ge_s,
                else => .i32_ge_u,
            };
            const guard = [_]I{ .{ .local_get = 0 }, .{ .local_get = 1 }, opposite, .{ .br_if = 1 } };
            const top = guard ++ work ++ [_]I{.{ .br = 0 }};
            const post = work ++ check;
            const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, &.{
                .{ .global_get = 0 },                               .{ .local_set = 0 }, .{ .global_get = 1 }, .{ .local_set = 1 },
                block(null, &.{loop(if (bottom) &post else &top)}), .{ .local_get = 0 }, .{ .global_set = 3 },
            });
            const code = mod.codes[0];
            const expanded = try @import("loop_unroll.zig").optimize(arena.allocator(), code);
            try testing.expect(expanded.body.ptr != code.body.ptr);
            const grouped = try @import("loop_unroll.zig").optimizeGroups(arena.allocator(), code, 0, mod);
            try testing.expect(grouped.locals.len > code.locals.len);
            try expectNoDistanceTest(grouped.body);
            for ([_]bool{ false, true }) |disable_iv| {
                var p = try loadWith(mod, null, .{ .induction = true, .iv_strength_reduction = disable_iv });
                defer p.deinit();
                for ([_][2]i32{ .{ 0, 0 }, .{ 6, 0 }, .{ 0, 2 }, .{ 0, 4 }, .{ 0, 6 }, .{ 0, 8 }, .{ 0, 10 }, .{ 0, 14 }, .{ 0, 16 }, .{ 0, 18 }, .{ -12, 6 }, .{ -4, 4 }, .{ -3, 4 }, .{ 0x7fff_fff8, -0x7fff_fff6 }, .{ 0x7fff_fffe, -0x7fff_fff8 } }) |bounds| {
                    var iv = bounds[0];
                    var n: i32 = 0;
                    while (bottom and n == 0 or switch (comparison) {
                        .i32_ne => iv != bounds[1],
                        .i32_lt_s => iv < bounds[1],
                        else => @as(u32, @bitCast(iv)) < @as(u32, @bitCast(bounds[1])),
                    }) {
                        n += 1;
                        if (n == 12) break;
                        iv +%= 2;
                    }
                    _ = p.vm.setVar("__G__g0", .{ .int32 = bounds[0] });
                    _ = p.vm.setVar("__G__g1", .{ .int32 = bounds[1] });
                    _ = p.vm.setVar("__G__g2", .{ .int32 = 0 });
                    _ = p.vm.setVar("__G__g3", .{ .int32 = 99 });
                    _ = try p.vm.runEvent("run");
                    try testing.expectEqual(Value{ .int32 = n }, p.global("__G__g2"));
                    try testing.expectEqual(Value{ .int32 = if (n == 12) 99 else iv }, p.global("__G__g3"));
                }
            }
        }
    }
}

test "noninjective primary scaling cannot stop an equality loop at an earlier residue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]i32{ 5, 0x4000_0001 }) |limit| {
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
            .{ .i32_const = 0 }, .{ .local_set = 0 },
            block(null, &.{loop(&.{
                .{ .local_get = 0 },  .{ .i32_const = limit }, .i32_eq,  .{ .br_if = 1 },
                .{ .local_get = 0 },  .{ .i32_const = 2 },     .i32_shl, .{ .global_set = 0 },
                .{ .global_get = 1 }, .{ .i32_const = 1 },     .i32_add, .{ .global_set = 1 },
                .{ .global_get = 1 }, .{ .i32_const = 6 },     .i32_eq,  ifElse(null, &.{.return_}, null),
                .{ .local_get = 0 },  .{ .i32_const = 1 },     .i32_add, .{ .local_set = 0 },
                .{ .br = 0 },
            })}),
        });
        var p = try loadWith(mod, null, .{ .loop_unroll = true });
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (limit == 5) 16 else 20 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = if (limit == 5) 5 else 6 }, p.global("__G__g1"));
    }
}

test "constant equality counts distinguish zero from a complete modular period" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const unroll = @import("loop_unroll.zig");
    const Update = struct { stride: i32, limit: i32, count: ?u64 };
    for ([_]Update{
        .{ .stride = 1, .limit = 0, .count = @as(u64, 1) << 32 },
        .{ .stride = 6, .limit = 0, .count = @as(u64, 1) << 31 },
        .{ .stride = -3, .limit = -15, .count = 5 },
        .{ .stride = 2, .limit = 3, .count = null },
    }) |case| {
        const work = [_]I{
            .{ .global_get = 0 },         .{ .i32_const = 1 },           .i32_add,        .{ .global_set = 0 },
            .{ .global_get = 0 },         .{ .i32_const = 9 },           .i32_eq,         ifElse(null, &.{.return_}, null),
            .{ .local_get = 0 },          .{ .i32_const = case.stride }, .i32_add,        .{ .local_tee = 0 },
            .{ .i32_const = case.limit }, .i32_ne,                       .{ .br_if = 0 },
        };
        const body = [_]I{ .{ .i32_const = 0 }, .{ .local_set = 0 }, loop(&work) };
        const c = unroll.Counted.parse(&work).?;
        try testing.expectEqual(case.count, unroll.exactTrips(c, .{ .body = &body, .index = 2, .parent = null, .depth = 0, .in_loop = false, .tail = true }));
        const mod = try simpleModule(arena.allocator(), &.{.i32}, &.{.{ .ty = .i32, .count = 1 }}, &body);
        var p = try loadWith(mod, null, .{ .iv_strength_reduction = true });
        defer p.deinit();
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (case.count == 5) 5 else 9 }, p.global("__G__g0"));
    }
}

test "explicit tail returns coexist with non-tail self calls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const call = [_]I{ .{ .local_get = 0 }, .{ .i32_const = 1 }, .i32_sub, .{ .call = 1 } };
    const even = call ++ [_]I{.return_};
    const body = [_]I{
        .{ .local_get = 0 }, .i32_eqz,                  ifElse(null, &.{ .{ .i32_const = 1 }, .return_ }, null),
        .{ .local_get = 0 }, .{ .i32_const = 1 },       .i32_and,
        .i32_eqz,            ifElse(null, &even, null),
    } ++ call ++ [_]I{ .{ .i32_const = 7 }, .i32_add };
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .i32_const = 10 }, .{ .call = 1 }, .{ .global_set = 0 } } },
        .{ .ty = i_i, .body = &body },
    }, &.{}, null);
    const code = try @import("inline.zig").tailRecToLoop(arena.allocator(), mod.codes[1], 1, i_i);
    var calls: usize = 0;
    wasm.instruction.forEach(code.body, &calls, struct {
        fn count(n: *usize, op: I) void {
            if (op == .call and op.call == 1) n.* += 1;
        }
    }.count);
    try testing.expectEqual(@as(usize, 1), calls);
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 36 }, p.global("__G__g0"));
}

const frame_entry = [_]I{ .{ .global_get = 0 }, .{ .i32_const = 16 }, .i32_sub, .{ .local_tee = 0 }, .{ .global_set = 0 } };
const frame_exit = [_]I{ .{ .local_get = 0 }, .{ .i32_const = 16 }, .i32_add, .{ .global_set = 0 } };

test "shadow-stack replacements preserve typed bytes, loop-carried reads and externally visible final stores" {
    const ast = @import("wasm_pass.zig");
    const mem = wasm.instruction.MemArg{ .@"align" = 0, .offset = 2 };
    inline for (.{ ValType.i32, ValType.i64, ValType.f32, ValType.f64 }) |ty| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const load_op: I = @unionInit(I, @tagName(ty) ++ "_load", mem);
        const store_op: I = @unionInit(I, @tagName(ty) ++ "_store", mem);
        const address = [_]I{ ast.get(0), ast.literal(1), .i32_add };
        const iterations = address ++ address ++ [_]I{ load_op, constOf(ty, switch (ty) {
            .v128, .funcref, .externref, .exnref, .exnref_nonnull => unreachable,
            .i32, .i64 => 1,
            .f32 => @as(u32, @bitCast(@as(f32, 1))),
            .f64 => @as(u64, @bitCast(@as(f64, 1))),
        }), instr(@tagName(ty) ++ "_add"), store_op, ast.get(1), ast.literal(1), .i32_add, .{ .local_tee = 1 }, ast.literal(16), .i32_ne, .{ .br_if = 0 } };
        const body = frame_entry ++ address ++ [_]I{ constOf(ty, 0), store_op, loop(&iterations) } ++ address ++ [_]I{ load_op, .{ .global_set = 1 } } ++ frame_exit;
        const mod = try simpleModule(a, &.{ .i32, ty }, &.{.{ .ty = .i32, .count = 2 }}, &body);
        const reduced = try @import("sroa.zig").optimize(a, mod.codes[0], 0);
        try testing.expectEqual(@as(usize, 3), ast.localCount(reduced, 0));
        var costs: [2]u64 = undefined;
        for ([_]bool{ true, false }, &costs) |off, *cost| {
            var p = try loadWith(mod, null, .{ .sroa = off, .loop_unroll = true });
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", .{ .int32 = 24 });
            _ = try p.vm.runEvent("run");
            const expected: u64 = switch (ty) {
                .v128, .funcref, .externref, .exnref, .exnref_nonnull => unreachable,
                .i32, .i64 => 16,
                .f32 => @as(u32, @bitCast(@as(f32, 16))),
                .f64 => @bitCast(@as(f64, 16)),
            };
            try testing.expectEqual(expected, bitsOf(p.global("__G__g1")));
            const T = if (ty == .i32 or ty == .f32) u32 else u64;
            try testing.expectEqual(expected, std.mem.readInt(T, p.global("__G__memory").array.bytes[11..][0..@sizeOf(T)], .little));
            try testing.expectEqual(Value{ .int32 = 24 }, p.global("__G__g0"));
            cost.* = p.vm.stats.externs;
        }
        try testing.expect(costs[1] < costs[0]);
    }
}

test "a conditional first frame access faults in place and dirty bytes survive later traps and aliases" {
    const ast = @import("wasm_pass.zig");
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const store: I = .{ .i32_store = m };
    const read: I = .{ .i32_load = m };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = frame_entry ++ [_]I{
        ast.literal(27), .{ .global_set = 2 }, .{ .global_get = 1 },
        ifElse(null, &.{
            ast.get(0), read, .{ .global_set = 3 }, ast.get(0), ast.literal(99), store, ast.get(0), ast.literal(101), store,
            .{ .global_get = 4 }, read,            .{ .global_set = 5 }, // may alias or trap
            .{ .global_get = 4 }, ast.literal(71), store,
            ast.get(0),           read,            .{ .global_set = 6 },
        }, null),
    } ++ frame_exit;
    const mod = try simpleModule(a, &.{ .i32, .i32, .i32, .i32, .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 1 }}, &body);
    try testing.expect((try @import("sroa.zig").optimize(a, mod.codes[0], 0)).body.ptr != mod.codes[0].body.ptr);
    for ([_]bool{ false, true }) |off| {
        for ([_]i32{ -1, 32, 0 }) |alias| {
            var p = try loadWith(mod, null, .{ .sroa = off });
            defer p.deinit();
            _ = try p.vm.runEvent("run"); // sp == 0, skipped access
            try testing.expectEqual(Value{ .int32 = 0 }, p.global("__G__g0"));
            _ = p.vm.setVar("__G__g1", .{ .int32 = 1 });
            _ = p.vm.setVar("__G__g2", .{ .int32 = 0 });
            if (alias == 0) {
                try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
                try testing.expectEqual(Value{ .int32 = 27 }, p.global("__G__g2"));
                try testing.expectEqual(Value{ .int32 = -16 }, p.global("__G__g0"));
                continue;
            }
            std.mem.writeInt(u32, p.global("__G__memory").array.bytes[32..36], 62, .little);
            _ = p.vm.setVar("__G__g0", .{ .int32 = 48 });
            _ = p.vm.setVar("__G__g4", .{ .int32 = alias });
            if (alias == -1) {
                try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
                try testing.expectEqual(Value{ .int32 = 62 }, p.global("__G__g3"));
                try testing.expectEqual(@as(u32, 101), word(&p, 32));
            } else {
                _ = try p.vm.runEvent("run");
                try testing.expectEqual(Value{ .int32 = 101 }, p.global("__G__g5"));
                try testing.expectEqual(Value{ .int32 = 71 }, p.global("__G__g6"));
            }
        }
    }
}

test "escaping and overlapping frame slots stay coherent through arbitrary addresses and disjoint fills" {
    const ast = @import("wasm_pass.zig");
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const reg = [_]I{ ast.get(0), ast.literal(1), .{ .i32_store = m } };
    const read = [_]I{ ast.get(0), .{ .i32_load = m }, .{ .global_set = 2 } };
    const cases = [_][]const I{
        &.{ ast.get(0), .{ .global_set = 1 }, .{ .global_get = 1 }, ast.literal(23), .{ .i32_store = m } },
        &.{ ast.get(0), ast.literal(23), .{ .i32_store8 = m } },
        &.{ ast.get(0), ast.literal(23), ast.literal(1), .memory_fill },
        &.{ ast.get(0), ast.literal(8), .i32_add, ast.literal(23), ast.literal(1), .memory_fill },
    };
    for (cases, 0..) |middle, i| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const b = try std.mem.concat(a, I, &.{ &frame_entry, &reg, &read, middle, &read, &frame_exit });
        const mod = try simpleModule(a, &.{ .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 1 }}, b);
        const optimized = try @import("sroa.zig").optimize(a, mod.codes[0], 0);
        try testing.expectEqual(i == 0 or i == 3, optimized.body.ptr != b.ptr);
        var p = try load(mod, null);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 32 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (i == 3) 1 else 23 }, p.global("__G__g2"));
    }
}

test "derived IVs follow nested updates, ordered comparisons and two invariant bases" {
    const ast = @import("wasm_pass.zig");
    for ([_]I{ .i32_lt_s, .i32_lt_u, .i32_le_s, .i32_le_u, .i32_gt_s, .i32_gt_u }) |cmp| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const descending = cmp == .i32_gt_s or cmp == .i32_gt_u;
        const inclusive = cmp == .i32_le_s or cmp == .i32_le_u;
        const work = [_]I{
            ast.get(1),                                                                    ast.get(2), .i32_add,             ast.get(0), ast.literal(3),       .i32_mul,                                                                                    .i32_add,
            block(.i32, &.{ ast.get(2), ast.get(0), ast.literal(2), .i32_shl, .i32_add }), .i32_add,   .{ .global_get = 2 }, .i32_add,   .{ .global_set = 2 }, block(null, &.{ ast.get(0), ast.literal(if (descending) -1 else 1), .i32_add, ast.set(0) }), ast.get(0),
            ast.literal(if (descending) 0 else if (inclusive) 7 else 8),                   cmp,        .{ .br_if = 0 },
        };
        const mod = try simpleModule(a, &.{ .i32, .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 3 }}, &.{
            .{ .global_get = 0 }, ast.set(1), .{ .global_get = 1 }, ast.set(2), ast.literal(if (descending) 8 else 0), ast.set(0),
            loop(&work),          ast.get(0), .{ .global_set = 3 },
        });
        const code = try @import("iv_sr.zig").optimize(a, mod.codes[0], &.{}, mod, false);
        try testing.expect(ast.localCount(code, 0) >= 5);
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, null, .{ .iv_strength_reduction = off, .loop_unroll = true, .induction = true });
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", .{ .int32 = 4 });
            _ = p.vm.setVar("__G__g1", .{ .int32 = -3 });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = 8 * (4 - 6) + 7 * @as(i32, if (descending) 36 else 28) }, p.global("__G__g2"));
            try testing.expectEqual(Value{ .int32 = if (descending) 0 else 8 }, p.global("__G__g3"));
        }
    }
}

test "early exits before and after a folded step carry the right IV in every copy and scalar tail" {
    const ast = @import("wasm_pass.zig");
    for ([_]?i32{ 4, 32, null }) |limit| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const bound: I = if (limit) |l| ast.literal(l) else ast.get(1);
        const work = [_]I{
            ast.get(0),                                                                    .{ .global_get = 1 }, .i32_eq,  .{ .br_if = 1 },
            ast.get(0),                                                                    ast.literal(1),       .i32_add, ast.set(0),
            block(null, &.{ ast.get(0), .{ .global_get = 2 }, .i32_eq, .{ .br_if = 2 } }), ast.get(0),           bound,    .i32_ne,
            .{ .br_if = 0 },
        };
        const mod = try simpleModule(a, &.{ .i32, .i32, .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, &.{
            .{ .global_get = 0 }, ast.set(1), ast.literal(0), ast.set(0), block(null, &.{loop(&work)}), ast.get(0), .{ .global_set = 3 },
        });
        const exp = try @import("loop_unroll.zig").optimize(a, mod.codes[0]);
        try testing.expect(exp.body.ptr != mod.codes[0].body.ptr);
        for ([_]bool{ false, true }) |disable_iv| {
            var p = try loadWith(mod, null, .{ .induction = true, .iv_strength_reduction = disable_iv });
            defer p.deinit();
            const n = limit orelse 15;
            _ = p.vm.setVar("__G__g0", .{ .int32 = n });
            for (0..@intCast(n + 1)) |k| for ([_]bool{ false, true }) |after| {
                const v: i32 = @intCast(k);
                _ = p.vm.setVar("__G__g1", .{ .int32 = if (after) -1 else v });
                _ = p.vm.setVar("__G__g2", .{ .int32 = if (after) v else -1 });
                _ = try p.vm.runEvent("run");
                try testing.expectEqual(Value{ .int32 = if (after and v == 0) n else v }, p.global("__G__g3"));
            };
        }
    }
}

test "five-trip pointer loop substitutes every address before the final write to the IV" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body: ast.List = .empty;
    for (0..7) |k| try body.appendSlice(a, &.{ ast.get(0), ast.literal(@intCast(8 * k)), .i32_add, ast.get(0), .{ .i32_store = .{ .@"align" = 0, .offset = 0 } } });
    try body.appendSlice(a, &.{ ast.get(0), ast.literal(56), .i32_add, .{ .local_tee = 0 }, ast.literal(33432), .i32_ne, .{ .br_if = 0 } });
    const mod = try simpleModule(a, &.{.i32}, &.{.{ .count = 1, .ty = .i32 }}, &.{ ast.literal(33152), ast.set(0), loop(body.items), ast.get(0), .{ .global_set = 0 } });
    const expanded = try @import("loop_unroll.zig").optimize(a, mod.codes[0]);
    for (expanded.body[2 .. expanded.body.len - 2]) |op| try testing.expect(op != .loop and op != .local_get);
    var p = try load(mod, null);
    defer p.deinit();
    _ = try p.vm.runEvent("run");
    for (0..5) |k| for (0..7) |field| {
        const address = 33152 + k * 56;
        try testing.expectEqual(@as(u32, @intCast(address)), word(&p, address + 8 * field));
    };
    try testing.expectEqual(Value{ .int32 = 33432 }, p.global("__G__g0"));
}

test "one-level recursive inlining preserves explicit returns, live locals and deep frame fallback" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{ .{ .global_get = 0 }, .{ .call = 1 }, .{ .global_set = 1 } } },
        .{ .ty = i_i, .locals = &.{.{ .count = 1, .ty = .i64 }}, .body = &.{
            ast.get(1),     .i64_eqz,   .i32_eqz,                                           ifElse(null, &.{ ast.literal(-999), .return_ }, null),
            ast.get(0),     .i32_eqz,   ifElse(null, &.{ ast.literal(0), .return_ }, null), .{ .i64_const = 1 },
            ast.set(1),     ast.get(0), ast.literal(1),                                     .i32_sub,
            .{ .call = 1 }, ast.get(0), .i32_add,
        } },
    }, &.{}, null);
    for ([_]u32{ 0, 8 }) |clone_depth| {
        var jumps: [2]u64 = undefined;
        for ([_]bool{ true, false }, &jumps) |off, *cost| {
            var p = try loadWith(mod, unrolled(clone_depth), .{ .recursion_peel = off, .inlining = true });
            defer p.deinit();
            _ = try p.vm.runEvent("run");
            const depth: i32 = 123;
            _ = p.vm.setVar("__G__g0", .{ .int32 = depth });
            const pre = p.vm.stats;
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = @divExact(depth * (depth + 1), 2) }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
            cost.* = p.vm.stats.sub(pre).ops[@intFromEnum(udon.vm.Opcode.jump_indirect)];
        }
        try testing.expect(jumps[1] < jumps[0]);
    }
}

test "a callee that reads the stack pointer observes dirty frame bytes and can overwrite them" {
    const ast = @import("wasm_pass.zig");
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = frame_entry ++ [_]I{
        ast.get(0),     ast.literal(10), .{ .i32_store = m }, ast.get(0),           ast.literal(20), .{ .i32_store = m },
        .{ .call = 1 }, ast.get(0),      .{ .i32_load = m },  .{ .global_set = 2 },
    } ++ frame_exit;
    const mod = try callModule(a, &.{ .{ .ty = void_type, .locals = &.{.{ .ty = .i32, .count = 1 }}, .body = &body }, .{ .ty = void_type, .body = &.{ .{ .global_get = 0 }, .{ .i32_load = m }, .{ .global_set = 1 }, .{ .global_get = 0 }, ast.literal(42), .{ .i32_store = m } } } }, &.{}, null);
    try testing.expect((try @import("sroa.zig").optimize(a, mod.codes[0], 0)).body.ptr != mod.codes[0].body.ptr);
    var p = try loadWith(mod, null, .{ .inlining = true });
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = 64 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 20 }, p.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 42 }, p.global("__G__g2"));
    try testing.expectEqual(@as(u32, 42), word(&p, 52));
}

test "value-carrying early exits retain the branch operand and observable counter" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const work = [_]I{
        ast.get(0), ast.literal(100), .i32_add, ast.get(0),          .{ .global_get = 0 }, .i32_eq, .{ .br_if = 1 }, .drop,
        ast.get(0), ast.literal(1),   .i32_add, .{ .local_tee = 0 }, ast.literal(32),      .i32_ne, .{ .br_if = 0 },
    };
    const mod = try simpleModule(a, &.{ .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 1 }}, &.{
        ast.literal(0), ast.set(0), block(.i32, &.{ loop(&work), ast.literal(-1) }), .{ .global_set = 1 }, ast.get(0), .{ .global_set = 2 },
    });
    try testing.expect((try @import("loop_unroll.zig").optimize(a, mod.codes[0])).body.ptr != mod.codes[0].body.ptr);
    var p = try loadWith(mod, null, .{ .induction = true, .iv_strength_reduction = true });
    defer p.deinit();
    for ([_]i32{ 0, 3, 7, 31, 32 }) |k| {
        _ = p.vm.setVar("__G__g0", .{ .int32 = k });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (k == 32) -1 else 100 + k }, p.global("__G__g1"));
        try testing.expectEqual(Value{ .int32 = k }, p.global("__G__g2"));
    }
}

test "post-unroll affine reduction recognizes scaled per-copy offsets in an ordered loop" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const work = [_]I{ .{ .global_get = 1 }, ast.get(1), ast.get(0), ast.literal(1), .i32_shl, .i32_add, .i32_add, .{ .global_set = 1 }, ast.get(0), ast.literal(1), .i32_add, .{ .local_tee = 0 }, ast.literal(32), .i32_lt_u, .{ .br_if = 0 } };
    const mod = try simpleModule(a, &.{ .i32, .i32 }, &.{.{ .ty = .i32, .count = 2 }}, &.{ .{ .global_get = 0 }, ast.set(1), ast.literal(0), ast.set(0), loop(&work) });
    const unrolled_code = try @import("loop_unroll.zig").optimize(a, mod.codes[0]);
    const reduced = try @import("iv_sr.zig").afterUnroll(a, unrolled_code, 0, mod);
    try testing.expect(unrolled_code.body.ptr != mod.codes[0].body.ptr);
    try testing.expect(ast.localCount(reduced, 0) > ast.localCount(unrolled_code, 0));
    var p = try loadWith(mod, null, .{ .induction = true });
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = -1 });
    _ = try p.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 960 }, p.global("__G__g1"));
}

test "SROA retains a wrapping address add before its nonwrapping memory immediate" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const address = [_]I{ ast.literal(-4), ast.get(0), .i32_add };
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    const entry = [_]I{ .{ .global_get = 0 }, ast.literal(16), .i32_sub, ast.set(0), ast.get(0), .{ .global_set = 0 } };
    const body = entry ++ address ++ [_]I{ ast.literal(33), .{ .i32_store = m } } ++ address ++ [_]I{ .{ .i32_load = m }, .{ .global_set = 1 } } ++ frame_exit;
    const mod = try simpleModule(a, &.{ .i32, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &body);
    try testing.expect((try @import("sroa.zig").optimize(a, mod.codes[0], 0)).body.ptr != mod.codes[0].body.ptr);
    for ([_]bool{ true, false }) |off| {
        var p = try loadWith(mod, null, .{ .sroa = off });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 32 });
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = 33 }, p.global("__G__g1"));
        _ = p.vm.setVar("__G__g0", .{ .int32 = 16 }); // frame = 0; unsigned(-4) + 4 traps
        try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        try testing.expectEqual(@as(u32, 0), word(&p, 0));
    }
}

test "a single unavoidable frame load in a loop reads old memory once" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const work = [_]I{
        ast.get(0), .{ .i32_load = .{ .@"align" = 0, .offset = 4 } }, .{ .global_get = 1 }, .i32_add,            .{ .global_set = 1 },
        ast.get(1), ast.literal(1),                                   .i32_add,             .{ .local_tee = 1 }, ast.literal(16),
        .i32_ne,    .{ .br_if = 0 },
    };
    const mod = try simpleModule(a, &.{ .i32, .i32 }, &.{.{ .ty = .i32, .count = 2 }}, &(frame_entry ++ [_]I{loop(&work)} ++ frame_exit));
    try testing.expect((try @import("sroa.zig").optimize(a, mod.codes[0], 0)).body.ptr != mod.codes[0].body.ptr);
    const load_sig = "SystemBitConverter.__ToInt32__SystemByteArray_SystemInt32__SystemInt32";
    for ([_]bool{ true, false }) |sroa_off| {
        for ([_]bool{ true, false }) |assembly_off| {
            var p = try loadWith(mod, null, .{ .sroa = sroa_off, .assembly = assembly_off, .loop_unroll = true });
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", .{ .int32 = 32 });
            _ = try p.vm.runEvent("run");
            std.mem.writeInt(u32, p.global("__G__memory").array.bytes[20..24], 11, .little);
            const before = externCount(&p, load_sig);
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = 176 }, p.global("__G__g1"));
            try testing.expectEqual(@as(u64, if (sroa_off and assembly_off) 16 else 1), externCount(&p, load_sig) - before);
        }
    }
}

fn expectNoDistanceTest(body: []const I) !void {
    for (body) |op| switch (op) {
        .loop => |b| {
            const inside = wasm.instruction.any(b.body, {}, struct {
                fn subtraction(_: void, i: I) bool {
                    return i == .i32_sub;
                }
            }.subtraction);
            try testing.expect(!inside);
        },
        .block => |b| try expectNoDistanceTest(b.body),
        else => {},
    };
}

test "four-copy sliding loads take the disjoint version and preserve overlaps and OOB prefixes" {
    const ast = @import("wasm_pass.zig");
    const load_sig = "SystemBitConverter.__ToInt32__SystemByteArray_SystemInt32__SystemInt32";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = [_]I{
        ast.get(2),                                       .{ .global_get = 2 },                             .i32_eq,                                          .{ .br_if = 1 },
        ast.get(1),                                       ast.get(0),                                       ast.literal(-4),                                  .i32_add,
        .{ .i32_load = .{ .@"align" = 0, .offset = 4 } }, ast.get(0),                                       .{ .i32_load = .{ .@"align" = 0, .offset = 4 } }, .i32_add,
        ast.get(0),                                       .{ .i32_load = .{ .@"align" = 0, .offset = 8 } }, .i32_add,                                         .{ .global_get = 3 },
        ast.get(2),                                       .i32_sub,                                         .i32_div_s,                                       .{ .i32_store = .{ .@"align" = 0, .offset = 0 } },
        ast.get(0),                                       ast.literal(4),                                   .i32_add,                                         ast.set(0),
        ast.get(1),                                       ast.literal(4),                                   .i32_add,                                         ast.set(1),
        ast.get(2),                                       ast.literal(1),                                   .i32_add,                                         ast.set(2),
        .{ .br = 0 },
    };
    const mod = try simpleModule(a, &.{ .i32, .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 3 }}, &.{
        .{ .global_get = 0 }, ast.set(0), .{ .global_get = 1 }, ast.set(1), block(null, &.{loop(&body)}),
    });
    const grouped = try @import("loop_unroll.zig").optimizeGroups(a, mod.codes[0], 0, mod);
    var memory_sizes: usize = 0;
    wasm.instruction.forEach(grouped.body, &memory_sizes, struct {
        fn count(n: *usize, op: I) void {
            n.* += @intFromBool(op == .memory_size);
        }
    }.count);
    try testing.expectEqual(@as(usize, 1), memory_sizes);

    var shared = mod;
    shared.memories = &.{.{ .min = 1, .max = 4, .shared = true }};
    const concurrent = try @import("loop_unroll.zig").optimizeGroups(a, mod.codes[0], 0, shared);
    try testing.expect(!wasm.instruction.any(concurrent.body, {}, struct {
        fn size(_: void, op: I) bool {
            return op == .memory_size;
        }
    }.size));

    for ([_][2]i32{ .{ 16, 128 }, .{ 16, 56 }, .{ 16, 20 }, .{ 16, 12 }, .{ 16, 16 }, .{ 65520, 0 }, .{ 65504, 0 }, .{ 16, 65528 }, .{ 0, 128 }, .{ 16, 128 } }, 0..) |starts, case| {
        var reference = try loadWith(mod, null, .{ .loop_unroll = true, .iv_strength_reduction = true, .induction = true });
        defer reference.deinit();
        var optimized = try loadWith(mod, null, .{ .induction = true });
        defer optimized.deinit();
        for ([2]*Program{ &reference, &optimized }) |pr| {
            _ = try pr.vm.runEvent("run"); // zero iterations initialize memory
            for (pr.global("__G__memory").array.bytes, 0..) |*v, i| v.* = @truncate(i *% 29 +% 17);
            _ = pr.vm.setVar("__G__g0", .{ .int32 = starts[0] });
            _ = pr.vm.setVar("__G__g1", .{ .int32 = starts[1] });
            _ = pr.vm.setVar("__G__g2", .{ .int32 = 8 });
            _ = pr.vm.setVar("__G__g3", .{ .int32 = if (case == 9) 2 else 100 });
        }
        const before = externCount(&optimized, load_sig);
        for ([2]*Program{ &reference, &optimized }) |pr| {
            if (case >= 5) try testing.expectError(error.UdonFault, pr.vm.runEvent("run")) else _ = try pr.vm.runEvent("run");
        }
        try testing.expectEqualSlices(u8, reference.global("__G__memory").array.bytes, optimized.global("__G__memory").array.bytes);
        if (case == 9) try testing.expectEqual(@as(u64, 6), externCount(&optimized, load_sig) - before);
        if (case < 5) try testing.expectEqual(@as(u64, if (case < 2) 12 else 24), externCount(&optimized, load_sig) - before);
    }
}

test "bounded frame indices preserve a disjoint scalar slot and reject intersecting writes" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scalar = wasm.instruction.MemArg{ .@"align" = 0, .offset = 12 };
    for ([_]i32{ 7, 15 }) |mask| {
        const body = frame_entry ++ [_]I{
            ast.get(0),                                         ast.literal(47),      .{ .i32_store = scalar },
            ast.get(0),                                         .{ .global_get = 1 }, ast.literal(mask),
            .i32_and,                                           .i32_add,             ast.literal(99),
            .{ .i32_store8 = .{ .@"align" = 0, .offset = 0 } }, ast.get(0),           .{ .i32_load = scalar },
            .{ .global_set = 2 },
        } ++ frame_exit;
        const mod = try simpleModule(a, &.{ .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 1 }}, &body);
        const reduced = try @import("sroa.zig").optimize(a, mod.codes[0], 0);
        try testing.expectEqual(mask == 7, reduced.body.ptr != mod.codes[0].body.ptr);
        var pr = try load(mod, null);
        defer pr.deinit();
        _ = pr.vm.setVar("__G__g0", .{ .int32 = 256 });
        _ = pr.vm.setVar("__G__g1", .{ .int32 = 12 });
        _ = try pr.vm.runEvent("run");
        try testing.expectEqual(Value{ .int32 = if (mask == 7) 47 else 99 }, pr.global("__G__g2"));
    }
}

test "two deferred cursors in one operand expression retain their in-copy values" {
    const ast = @import("wasm_pass.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = [_]I{
        ast.get(0),   .{ .global_get = 0 }, .i32_eq,    .{ .br_if = 1 },
        ast.get(0),   ast.get(1),           .i32_add,   .{ .global_get = 1 },
        .i32_add,     .{ .global_set = 1 }, ast.get(1), ast.literal(7),
        .i32_add,     ast.set(1),           ast.get(0), ast.get(1),
        .i32_add,     .{ .global_get = 1 }, .i32_add,   .{ .global_set = 1 },
        ast.get(0),   ast.literal(1),       .i32_add,   ast.set(0),
        .{ .br = 0 },
    };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 2 }}, &.{
        ast.literal(-21), ast.set(1), block(null, &.{loop(&body)}), ast.get(1), .{ .global_set = 2 },
    });
    var program = try loadWith(mod, null, .{ .induction = true });
    defer program.deinit();
    _ = program.vm.setVar("__G__g0", .{ .int32 = 9 });
    _ = try program.vm.runEvent("run");
    try testing.expectEqual(Value{ .int32 = 16 * 36 - 35 * 9 }, program.global("__G__g1"));
    try testing.expectEqual(Value{ .int32 = 42 }, program.global("__G__g2"));
}

test "unsigned loads and stack expressions coexist with a transitive opaque return" {
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod: wasm.Module = .{
        .types_ = &.{ i_i, void_type },
        .imports = &.{
            .{ .module = "wasdon.v1", .name = "SystemByteArray.__ctor__SystemInt32__SystemByteArray", .desc = .{ .func = 0 } },
            .{ .module = "wasdon.v1", .name = "SystemByteArray.__get_Length__SystemInt32", .desc = .{ .func = 0 } },
        },
        .funcs = &.{ 0, 1 },
        .memories = &.{.{ .min = 1, .max = 1 }},
        .globals = &.{ .{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = 0 }} }, .{ .ty = .{ .valtype = .i64, .mut = .mutable }, .init = &.{.{ .i64_const = 0 }} } },
        .exports = &.{ .{ .name = "run", .desc = .{ .func = 3 } }, .{ .name = "word", .desc = .{ .global = 0 } }, .{ .name = "wide", .desc = .{ .global = 1 } } },
        .codes = &.{
            .{ .locals = &.{}, .body = &.{ .{ .local_get = 0 }, .{ .call = 0 } } },
            .{ .locals = &.{.{ .ty = .i32, .count = 1 }}, .body = &.{
                .{ .i32_const = 5 },  .{ .call = 2 },       .{ .local_set = 0 },
                .{ .i32_const = 0 },  .{ .global_get = 1 }, .{ .i64_store = m },
                .{ .i32_const = 8 },  .{ .i32_const = 0 },  .{ .i32_load = m },
                .{ .i32_const = 3 },  .i32_rotr,            .{ .i32_store = m },
                .{ .i32_const = 16 }, .{ .i32_const = 0 },  .{ .i64_load = m },
                .{ .i64_const = 7 },  .i64_shr_u,           .{ .i64_store = m },
                .{ .i32_const = 8 },  .{ .i32_load = m },   .{ .local_get = 0 },
                .{ .call = 1 },       .i32_xor,             .{ .global_set = 0 },
                .{ .i32_const = 16 }, .{ .i64_load = m },   .{ .global_set = 1 },
            } },
        },
    };
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .unsigned_locals = off, .inlining = true });
        defer p.deinit();
        const bits: u64 = 0x8000000180000003;
        _ = p.vm.setVar("__G__wide", valueOf(.i64, bits));
        _ = try p.vm.runEvent("run");
        try testing.expectEqual(@as(u64, std.math.rotr(u32, @truncate(bits), 3) ^ 5), bitsOf(p.global("__G__word")));
        try testing.expectEqual(bits >> 7, bitsOf(p.global("__G__wide")));
        inline for (.{ "SystemUInt32", "SystemUInt64" }) |t| try testing.expectEqual(@as(u64, @intFromBool(!off)), externCount(&p, t ++ ".__op_RightShift__" ++ t ++ "_SystemInt32__" ++ t));
    }
}

test "an unsigned min and a nonzero guard bound both subtraction and modular decrement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    for ([_]bool{ false, true }) |negative_add| {
        const offset: I = if (negative_add) .{ .i32_const = -1 } else .{ .i32_const = 1 };
        const op: I = if (negative_add) .i32_add else .i32_sub;
        const guard: []const I = if (negative_add) &.{ .{ .i32_const = 0 }, .i32_ne } else &.{};
        const then_body = [_]I{ .{ .local_get = 1 }, offset, op, .{ .local_tee = 0 }, .{ .i32_const = 42 }, .{ .i32_store8 = m }, .{ .i32_const = 24 }, .{ .local_get = 0 }, .i32_sub, .{ .global_set = 1 } };
        const select_min = [_]I{ .{ .global_get = 0 }, .{ .local_tee = 0 }, .{ .i32_const = 24 }, .{ .local_get = 0 }, .{ .i32_const = 24 }, .i32_lt_u, .select, .{ .local_tee = 1 } };
        const body = try std.mem.concat(arena.allocator(), I, &.{ &select_min, guard, &.{ifElse(null, &then_body, null)} });
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, body);
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, null, .{ .dataflow = off, .unsigned_locals = true });
            defer p.deinit();
            for ([_]i32{ 0, 1, 24, -1 }) |x| {
                _ = p.vm.setVar("__G__g0", .{ .int32 = x });
                _ = try p.vm.runEvent("run");
                const cap: i32 = @intCast(@min(@as(u32, @bitCast(x)), 24));
                try testing.expectEqual(Value{ .int32 = if (cap == 0) 0 else 25 - cap }, p.global("__G__g1"));
            }
            try testing.expectEqual(@as(u64, if (off) 3 else 0), externCount(&p, address_guard));
        }
    }
}

test "successful modular address arithmetic retains both possible base intervals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raw = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const four = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i64, .i32 }, &.{.{ .count = 1, .ty = .i32 }}, &.{
        .{ .global_get = 0 },    .{ .local_tee = 0 },  .{ .i32_const = 4 },      .i32_add,
        .{ .i32_load8_u = raw }, .{ .global_set = 2 }, .{ .local_get = 0 },      .i64_extend_i32_u,
        .{ .global_set = 1 },    .{ .local_get = 0 },  .{ .i32_load8_u = four }, .{ .global_set = 2 },
    });
    for ([_]i32{ 0, 123, -4, -1 }) |x| {
        var p = try load(mod, null);
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = x });
        if (x < 0) try testing.expectError(error.UdonFault, p.vm.runEvent("run")) else _ = try p.vm.runEvent("run");
        try testing.expectEqual(@as(u64, @as(u32, @bitCast(x))), bitsOf(p.global("__G__g1")));
    }
}

test "disconnected word loads may shift unsigned while a joined definition retains the incoming word" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const load_word = [_]I{ .{ .i32_const = 0 }, .{ .i32_load = m }, .{ .local_set = 0 } };
    const consume = [_]I{ .{ .i32_const = 4 }, .{ .local_get = 0 }, .{ .i32_const = 3 }, .i32_rotr, .{ .i32_store = m } };
    for ([_]bool{ false, true }) |joined| {
        const mid: []const I = if (joined) &.{ .{ .global_get = 1 }, ifElse(null, &load_word, null) } else &load_word;
        const body = try std.mem.concat(arena.allocator(), I, &.{ &.{
            .{ .i32_const = 0 },  .{ .global_get = 0 }, .{ .i32_store = m },
            .{ .global_get = 1 }, .{ .local_tee = 0 },  .{ .global_set = 2 },
        }, mid, &consume });
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .ty = .i32, .count = 1 }}, body);
        const split = try @import("liveness.zig").splitWordRanges(arena.allocator(), testing.allocator, mod.codes[0], 0, 1);
        try testing.expectEqual(@as(usize, if (joined) 1 else 2), split.locals.len);
        var p = try load(mod, null);
        defer p.deinit();
        for ([_]i32{ -1, 0 }) |x| {
            _ = p.vm.setVar("__G__g0", .{ .int32 = -123 });
            _ = p.vm.setVar("__G__g1", .{ .int32 = x });
            _ = try p.vm.runEvent("run");
            const bits: u32 = @bitCast(@as(i32, if (joined and x == 0) x else -123));
            try testing.expectEqual(std.math.rotr(u32, bits, 3), word(&p, 4));
            try testing.expectEqual(Value{ .int32 = x }, p.global("__G__g2"));
        }
    }
}

test "private calls preserve high bits through a 64-bit rotate, wrap and 32-bit rotate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const wide = FuncType{ .params = &.{.i64}, .results = &.{.i64} };
    const mod = try callModule(arena.allocator(), &.{
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 0 }, .{ .global_get = 0 }, .{ .i32_store = m },
            .{ .i32_const = 4 }, .{ .global_get = 1 }, .{ .i32_store = m },
            .{ .i32_const = 8 }, .{ .i32_const = 0 },  .{ .i64_load = m },
            .{ .call = 1 },      .i32_wrap_i64,        .{ .i32_const = 7 },
            .i32_rotr,           .{ .i32_store = m },
        } },
        .{ .ty = wide, .body = &.{ .{ .local_get = 0 }, .{ .i64_const = 5 }, .i64_rotl } },
    }, &.{}, null);
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{ .inlining = true, .unsigned_locals = off });
        defer p.deinit();
        for ([_]u64{ 0, 0x80000000, 0x80000000ffffffff, 0xffffffffffffffff }) |bits| {
            _ = p.vm.setVar("__G__g0", valueOf(.i32, @as(u32, @truncate(bits))));
            _ = p.vm.setVar("__G__g1", valueOf(.i32, bits >> 32));
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(std.math.rotr(u32, @truncate(std.math.rotl(u64, bits, 5)), 7), word(&p, 8));
        }
    }
}

test "consecutive recursive calls share parked locals until their next use" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Mode = enum { parked, read, rewrite };
    const call = [_]I{ .{ .i32_const = 0 }, .{ .call = 1 }, .drop };
    for (std.enums.values(Mode)) |mode| {
        const mid: []const I = switch (mode) {
            .parked => &.{},
            .read => &.{ .{ .local_get = 0 }, .{ .global_set = 2 } },
            .rewrite => &.{ .{ .local_get = 0 }, .{ .i32_const = 3 }, .i32_add, .{ .local_set = 0 } },
        };
        const recur = try std.mem.concat(arena.allocator(), I, &.{ &call, mid, &call, &call, &.{.{ .local_get = 0 }} });
        const mod = try callModule(arena.allocator(), &.{
            .{ .ty = void_type, .body = &.{ .{ .global_get = 0 }, .{ .call = 1 }, .{ .global_set = 1 } } },
            .{ .ty = i_i, .body = &.{ .{ .local_get = 0 }, .i32_eqz, ifElse(.i32, &.{.{ .i32_const = 7 }}, recur) } },
        }, &.{}, null);
        for ([_]bool{ false, true }) |off| {
            // Keep the recursive calls that exercise the frame saves and restores.
            var p = try loadWith(mod, unrolled(0), .{ .frame_coalescing = off, .inlining = true, .tail_rec = true, .recursion_peel = true });
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", .{ .int32 = 11 });
            _ = try p.vm.runEvent("run");
            try testing.expectEqual(Value{ .int32 = if (mode == .rewrite) 14 else 11 }, p.global("__G__g1"));
            try testing.expectEqual(Value{ .int32 = if (mode == .read) 11 else 0 }, p.global("__G__g2"));
            try testing.expectEqual(Value{ .int32 = 0 }, p.global("__frame_depth"));
            const saves: u64 = if (off) 3 else if (mode == .rewrite) 2 else 1;
            const restores: u64 = if (off) 3 else if (mode == .parked) 1 else 2;
            try testing.expectEqual(saves, externCount(&p, "SystemInt32Array.__Set__SystemInt32_SystemInt32__SystemVoid"));
            try testing.expectEqual(restores, externCount(&p, "SystemInt32Array.__Get__SystemInt32__SystemInt32"));
        }
    }
}

// The init event constructs the program's arrays. No vector operation may
// construct another array or get a newly allocated byte array from an extern.
fn arrayConstructions(vm: *Vm) u64 {
    var count: u64 = 0;
    for (vm.resolved) |r| {
        if (std.mem.indexOf(u8, r.text, ".__ctor__") != null or
            std.mem.indexOf(u8, r.text, ".__GetBytes__") != null or
            std.mem.indexOf(u8, r.text, ".__FromBase64String__") != null) count += r.count;
    }
    return count;
}

// Generated by tools/simd_oracle.mjs using wasm-tools and a native Wasm VM.
// Each opcode has its own binary module. Each event exercises one immediate.
test "SIMD differential execution for every fixed-width opcode" {
    var source = std.Io.Reader.fixed(@embedFile("testdata/simd-oracle.gz"));
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder = std.compress.flate.Decompress.init(&source, .gzip, &window);
    const fixture = try decoder.reader.allocRemaining(testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(fixture);
    var data = wasm.Reader.init(fixture);
    const n = try data.readByte();
    const inputs = try data.readBytes(@as(usize, n) * 48);
    var seen = [_]bool{false} ** 256;
    while (!data.eof()) {
        const sub = try data.readByte();
        const op = std.enums.fromInt(wasm.opcode.SimdOp, sub).?;
        try testing.expect(!seen[sub]);
        seen[sub] = true;
        const variants = try data.readByte();
        const nan_width = try data.readByte();
        const len = std.mem.readInt(u32, (try data.readBytes(4))[0..4], .little);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const mod = try wasm.parseModule(arena.allocator(), try data.readBytes(len));
        var p = try load(mod, null);
        defer p.deinit();
        try testing.expect(try p.vm.runEvent("init"));
        const allocations = arrayConstructions(p.vm);
        const mem = p.global("__G__memory").array.bytes;
        for (0..variants) |v| {
            var buf: [8]u8 = undefined;
            const event = try std.fmt.bufPrint(&buf, "v{d}", .{v});
            for (0..n) |i| {
                @memcpy(mem[0..48], inputs[i * 48 ..][0..48]);
                @memset(mem[64..84], 0x5a);
                const expected = try data.readBytes(20);
                errdefer std.debug.print("while executing {t}, lane {d}, input {d}\n", .{ op, v, i });
                try testing.expect(try p.vm.runEvent(event));
                try testing.expectEqual(0, p.vm.logs.items.len);
                var actual: [20]u8 = mem[64..84].*;
                if (nan_width != 0) {
                    var k: usize = 0;
                    while (k < 16) : (k += nan_width) {
                        const ty: ValType = if (nan_width == 4) .f32 else .f64;
                        const exp = std.mem.readVarInt(u64, expected[k..][0..nan_width], .little);
                        const got = std.mem.readVarInt(u64, actual[k..][0..nan_width], .little);
                        const quiet_bit: u64 = if (nan_width == 4) 1 << 22 else 1 << 51;
                        if (isNanBits(ty, exp) and isNanBits(ty, got) and got & quiet_bit != 0) @memcpy(actual[k..][0..nan_width], expected[k..][0..nan_width]);
                    }
                }
                try testing.expectEqualSlices(u8, expected, &actual);
            }
        }
        try testing.expectEqual(allocations, arrayConstructions(p.vm));
    }
    try testing.expectEqual(@typeInfo(wasm.opcode.SimdOp).@"enum".fields.len, std.mem.count(bool, &seen, &.{true}));
}

test "SIMD globals, vector joins, direct and indirect recursion, and dot-product kernel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mod = try wasm.parseModule(arena.allocator(), @embedFile("testdata/simd-control.wasm"));
    const expanded = try @import("simd.zig").expand(arena.allocator(), mod);
    for (mod.exports) |exp| {
        if (!std.mem.eql(u8, exp.name, "shuffle")) continue;
        var helper: ?u32 = null;
        var sites: usize = 0;
        for (expanded.codes[exp.desc.func].body) |ins| {
            if (ins != .call) continue;
            if (helper) |first| try testing.expectEqual(first, ins.call);
            helper = ins.call;
            sites += 1;
        }
        try testing.expectEqual(2, sites);
    }
    const seed: [2]u64 = .{ 0x0102030405060708, 0xfedcba9876543210 };
    const other: [2]u64 = .{ 0x8888888888888888, 0x1111111111111111 };
    for ([_]u32{ 0, 3 }) |depth| {
        var p = try load(mod, unrolled(depth));
        defer p.deinit();
        try testing.expect(try p.vm.runEvent("zero"));
        try testing.expectEqual(Value{ .int64 = 0 }, p.global("__G__result"));
        try testing.expectEqual(Value{ .int64 = 0 }, p.global("__G__result<hi>"));
        for (0..2) |choice| {
            try testing.expect(p.vm.setVar("__G__choice", .{ .int32 = @intCast(choice) }));
            try testing.expect(try p.vm.runEvent("run"));
            for (0..2) |lane| {
                var x = seed[lane] +% if (choice == 0) other[lane] else seed[lane];
                var expected: u64 = 0;
                for (0..5) |_| {
                    expected +%= (x +% seed[lane]) +% (x ^ other[lane]) +% x;
                    x +%= other[lane];
                }
                expected +%= x;
                const got = p.global(if (lane == 0) "__G__result" else "__G__result<hi>");
                try testing.expectEqual(expected, @as(u64, @bitCast(got.int64)));
            }
        }
        try testing.expect(try p.vm.runEvent("tuple"));
        try testing.expectEqual(seed[0] +% (other[0] *% 2), bitsOf(p.global("__G__result")));
        try testing.expectEqual(seed[1] +% (other[1] *% 2), bitsOf(p.global("__G__result<hi>")));
        try testing.expect(try p.vm.runEvent("pair"));
        try testing.expectEqual(other[0], bitsOf(p.global("__G__result")));
        try testing.expectEqual(other[1], bitsOf(p.global("__G__result<hi>")));
        try testing.expect(try p.vm.runEvent("shuffle"));
        try testing.expectEqual(@byteSwap(seed[0]), bitsOf(p.global("__G__result")));
        try testing.expectEqual(other[1], bitsOf(p.global("__G__result<hi>")));
        try testing.expectEqual(@as(i64, 42), p.global("__G__result_hi").int64);
        var columns: usize = 0;
        for (p.prog.vars) |v| if (std.mem.startsWith(u8, v.name, "__frame") and std.mem.eql(u8, v.type_name, "SystemInt64Array")) {
            columns += 1;
        };
        try testing.expect(columns >= 6);

        const memory = p.global("__G__memory").array.bytes;
        var expected: i32 = 0;
        for (0..32) |i| {
            const a: i16 = @intCast(@as(i32, @intCast(i)) * 1891 - 30000);
            const b: i16 = @intCast(@as(i32, @intCast(i)) * -1439 + 21000);
            std.mem.writeInt(i16, memory[i * 2 ..][0..2], a, .little);
            std.mem.writeInt(i16, memory[64 + i * 2 ..][0..2], b, .little);
            expected +%= @as(i32, a) * b;
        }
        try testing.expect(try p.vm.runEvent("dot"));
        try testing.expectEqual(expected, p.global("__G__sum").int32);
        try testing.expectEqual(0, p.vm.logs.items.len);

        try testing.expect(p.vm.setVar("__G__index", .{ .int32 = 1 }));
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(1, p.vm.logs.items.len);
        try testing.expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
    }
}

test "SIMD memory checks the whole access before writing and before 32-bit narrowing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.enums.values(wasm.opcode.SimdOp)) |op| {
        const s: wasm.instruction.Simd = .{ .op = op, .lane = 0, .memarg = .{ .@"align" = 0, .offset = 9 } };
        if (!s.hasMemArg()) continue;
        const sub = @intFromEnum(op);
        const is_store = op == .v128_store or (sub >= 88 and sub <= 91);
        const width: u32 = switch (sub) {
            0, 11 => 16,
            1...6, 10, 87, 91, 93 => 8,
            7, 84, 88 => 1,
            8, 85, 89 => 2,
            9, 86, 90, 92 => 4,
            else => unreachable,
        };
        var body: std.ArrayList(I) = .empty;
        try body.append(a, .{ .global_get = 0 });
        if (is_store or s.laneCount() != 0) try body.append(a, .{ .simd = .{ .op = .v128_const, .bytes = @splat(0xaa) } });
        try body.append(a, .{ .simd = s });
        if (!is_store) try body.append(a, .drop);
        try body.appendSlice(a, &.{ .{ .i32_const = 1 }, .{ .global_set = 1 } });
        var p = try load(try simpleModule(a, &.{ .i32, .i32 }, &.{}, body.items), null);
        defer p.deinit();
        const last: u32 = 65536 - width - 9;
        for ([_]u32{ last, last + 1, 0xfffffff8 }, 0..) |address, i| {
            try testing.expect(p.vm.setVar("__G__g0", .{ .int32 = @bitCast(address) }));
            try testing.expect(p.vm.setVar("__G__g1", .{ .int32 = 0 }));
            const before = p.vm.logs.items.len;
            try testing.expect(try p.vm.runEvent("run"));
            const memory = p.global("__G__memory").array.bytes;
            if (i == 0) {
                try testing.expectEqual(before, p.vm.logs.items.len);
                try testing.expectEqual(1, p.global("__G__g1").int32);
                @memset(memory, 0x55);
            } else {
                errdefer std.debug.print("bounds for {t} at {x}\n", .{ op, address });
                try testing.expectEqual(before + 1, p.vm.logs.items.len);
                try testing.expectEqual(0, p.global("__G__g1").int32);
                try testing.expect(std.mem.allEqual(u8, memory, 0x55));
            }
        }
    }
}

test "eager integer loads and stores share an unsigned web" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    inline for (.{ ValType.i32, ValType.i64 }) |ty| {
        const read: I = if (ty == .i32) .{ .i32_load = m } else .{ .i64_load = m };
        const write: I = if (ty == .i32) .{ .i32_store = m } else .{ .i64_store = m };
        const shift: I = if (ty == .i32) .i32_shr_u else .i64_shr_u;
        const high: Value = if (ty == .i32) .{ .int32 = -123456789 } else .{ .int64 = -123456789012345 };
        const count: Value = if (ty == .i32) .{ .int32 = 0 } else .{ .int64 = 0 };
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, ty, ty }, &.{}, &.{
            .{ .global_get = 1 }, .{ .global_get = 0 }, read,
            .{ .global_get = 2 }, shift,                write,
            .{ .i32_const = 16 }, read,                 .{ .global_set = 3 },
        });
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, null, .{ .unsigned_memory = off });
            defer p.deinit();
            _ = p.vm.setVar("__G__g1", .{ .int32 = 16 });
            _ = p.vm.setVar("__G__g2", count);
            try testing.expect(try p.vm.runEvent("run"));
            const reader = if (ty == .i32) "SystemBitConverter.__ToUInt32__SystemByteArray_SystemInt32__SystemUInt32" else "SystemBitConverter.__ToUInt64__SystemByteArray_SystemInt32__SystemUInt64";
            const writer = if (ty == .i32) "SystemUInt32Array.__Set__SystemInt32_SystemUInt32__SystemVoid" else "SystemUInt64Array.__Set__SystemInt32_SystemUInt64__SystemVoid";
            const reader_before = externCount(&p, reader);
            const T = if (ty == .i32) i32 else i64;
            std.mem.writeInt(T, p.global("__G__memory").array.bytes[0..@sizeOf(T)], if (ty == .i32) high.int32 else high.int64, .little);
            try testing.expect(try p.vm.runEvent("run"));
            try testing.expectEqual(high, p.global("__G__g3"));
            try testing.expectEqual(!off, externCount(&p, reader) != reader_before);
            if (!off) try testing.expect(externCount(&p, writer) != 0);
            _ = p.vm.setVar("__G__g0", .{ .int32 = 65534 });
            try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
            _ = p.vm.setVar("__G__g0", .{ .int32 = 0 });
            _ = p.vm.setVar("__G__g1", .{ .int32 = 65534 });
            try testing.expectError(error.UdonFault, p.vm.runEvent("run"));
        }
    }
}

test "native halfword operators preserve exact i32 arithmetic and order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const cases = [_]struct { unsigned: bool, lhs: i32, rhs: i32, op: I, want: i32, method: ?[]const u8 }{
        .{ .unsigned = false, .lhs = -32768, .rhs = -1, .op = .i32_add, .want = -32769, .method = "Addition" },
        .{ .unsigned = false, .lhs = -32768, .rhs = -1, .op = .i32_mul, .want = 32768, .method = "Multiplication" },
        .{ .unsigned = false, .lhs = -1, .rhs = 32767, .op = .i32_and, .want = 32767, .method = "LogicalAnd" },
        .{ .unsigned = false, .lhs = -32768, .rhs = 32767, .op = .i32_or, .want = -1, .method = "LogicalOr" },
        .{ .unsigned = false, .lhs = -32768, .rhs = -1, .op = .i32_xor, .want = 32767, .method = "LogicalXor" },
        .{ .unsigned = false, .lhs = -32768, .rhs = 0, .op = .i32_lt_s, .want = 1, .method = "LessThan" },
        .{ .unsigned = false, .lhs = -32768, .rhs = 0, .op = .i32_lt_u, .want = 0, .method = null },
        .{ .unsigned = false, .lhs = 32767, .rhs = 32768, .op = .i32_lt_s, .want = 1, .method = null },
        .{ .unsigned = true, .lhs = 32768, .rhs = 65535, .op = .i32_lt_s, .want = 1, .method = "LessThan" },
        .{ .unsigned = true, .lhs = 65535, .rhs = 32768, .op = .i32_ge_u, .want = 1, .method = "GreaterThanOrEqual" },
        .{ .unsigned = true, .lhs = 32768, .rhs = 65535, .op = .i32_sub, .want = -32767, .method = "Subtraction" },
        .{ .unsigned = true, .lhs = 65535, .rhs = 65535, .op = .i32_mul, .want = -131071, .method = null },
        .{ .unsigned = true, .lhs = 65535, .rhs = 65536, .op = .i32_ne, .want = 1, .method = null },
    };
    for (cases) |case| {
        const read: I = if (case.unsigned) .{ .i32_load16_u = m } else .{ .i32_load16_s = m };
        const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32 }, &.{}, &.{
            .{ .i32_const = 0 }, .{ .global_get = 0 }, .{ .i32_store16 = m },
            .{ .i32_const = 0 }, read,                 .{ .i32_const = case.rhs },
            case.op,             .{ .global_set = 1 },
        });
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, null, .{ .short_operators = off });
            defer p.deinit();
            _ = p.vm.setVar("__G__g0", .{ .int32 = case.lhs });
            try testing.expect(try p.vm.runEvent("run"));
            try testing.expectEqual(Value{ .int32 = case.want }, p.global("__G__g1"));
            if (case.method) |method| {
                const ty = if (case.unsigned) "SystemUInt16" else "SystemInt16";
                const ret = if (case.op == .i32_lt_s or case.op == .i32_ge_u) "SystemBoolean" else "SystemInt32";
                const sig = try std.fmt.allocPrint(arena.allocator(), "{s}.__op_{s}__{s}_{s}__{s}", .{ ty, method, ty, ty, ret });
                try testing.expectEqual(@as(u64, @intFromBool(!off)), externCount(&p, sig));
            }
        }
    }
}

test "halfword locals survive tee, native tests, conditional widening and truncated stores" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    for ([_]bool{ false, true }) |unsigned| {
        const read: I = if (unsigned) .{ .i32_load16_u = m } else .{ .i32_load16_s = m };
        const range_error: i32 = if (unsigned) 65536 else 32768;
        for ([_]bool{ false, true }) |wide_assignment| {
            const body = [_]I{
                .{ .i32_const = 0 },                                                 .{ .global_get = 0 }, .{ .i32_store16 = m },
                .{ .i32_const = 0 },                                                 read,                 .{ .local_tee = 0 },
                .i32_eqz,                                                            .{ .global_set = 1 }, .{ .local_get = 0 },
                ifElse(null, &.{ .{ .local_get = 0 }, .{ .global_set = 3 } }, null), .{ .local_get = 0 },  .{ .i32_const = 1 },
                .i32_lt_s,                                                           .{ .global_set = 4 }, .{ .local_get = 0 },
                .{ .i32_const = 1 },                                                 .i32_lt_u,            .{ .global_set = 5 },
                .{ .i32_const = 2 },                                                 .{ .local_set = 1 },
                loop(&.{
                    .{ .i32_const = 8 },  .{ .local_get = 0 }, .{ .i32_store16 = m },
                    .{ .i32_const = 10 }, .{ .local_get = 0 }, .{ .i32_store16 = m },
                    .{ .local_get = 1 },  .{ .i32_const = 1 }, .i32_sub,
                    .{ .local_tee = 1 },  .{ .br_if = 0 },
                }),
                .{ .i32_const = range_error },                                       .{ .local_set = 0 },  .{ .local_get = 0 },
                .{ .global_set = 2 },
            };
            const end = body.len - @as(usize, if (wide_assignment) 0 else 4);
            const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32, .i32, .i32, .i32 }, &.{.{ .count = 2, .ty = .i32 }}, body[0..end]);
            const ty = if (unsigned) "SystemUInt16" else "SystemInt16";
            const widen = try std.fmt.allocPrint(arena.allocator(), "SystemConvert.__ToInt32__{s}__SystemInt32", .{ty});
            const compare = try std.fmt.allocPrint(arena.allocator(), "{s}.__op_LessThan__{s}_{s}__SystemBoolean", .{ ty, ty, ty });
            for ([_]bool{ false, true }) |off| {
                var p = try loadWith(mod, null, .{ .short_locals = off, .dataflow = true, .unsigned_locals = true, .loop_unroll = true, .loop_paths = true });
                defer p.deinit();
                for ([_]i32{ -32768, -1, 0, 32767, 32768, 65535 }) |input| {
                    const bits: u16 = @truncate(@as(u32, @bitCast(input)));
                    const value: i32 = if (unsigned) bits else @as(i16, @bitCast(bits));
                    _ = p.vm.setVar("__G__g0", .{ .int32 = input });
                    const before = externCount(&p, widen);
                    try testing.expect(try p.vm.runEvent("run"));
                    try testing.expectEqual(Value{ .int32 = @intFromBool(value == 0) }, p.global("__G__g1"));
                    if (input != 0) try testing.expectEqual(Value{ .int32 = value }, p.global("__G__g3"));
                    if (wide_assignment) try testing.expectEqual(Value{ .int32 = range_error }, p.global("__G__g2"));
                    try testing.expectEqual(Value{ .int32 = @intFromBool(value < 1) }, p.global("__G__g4"));
                    try testing.expectEqual(Value{ .int32 = @intFromBool(@as(u32, @bitCast(value)) < 1) }, p.global("__G__g5"));
                    try testing.expectEqual(bits, std.mem.readInt(u16, p.global("__G__memory").array.bytes[8..10], .little));
                    if (input == 0 and unsigned and !wide_assignment)
                        try testing.expectEqual(@as(u64, @intFromBool(off)), externCount(&p, widen) - before);
                }
                try testing.expectEqual(!off and !wide_assignment, externCount(&p, compare) != 0);
            }
        }
    }
}

test "recursive frames restore signed and unsigned halfword locals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    for ([_]bool{ false, true }) |unsigned| {
        const read: I = if (unsigned) .{ .i32_load16_u = m } else .{ .i32_load16_s = m };
        const mod = try callModule(arena.allocator(), &.{
            .{ .ty = void_type, .body = &.{
                .{ .i32_const = 0 }, .{ .i32_const = -32768 }, .{ .i32_store16 = m },
                .{ .i32_const = 2 }, .{ .i32_const = -1 },     .{ .i32_store16 = m },
                .{ .i32_const = 2 }, .{ .call = 1 },           .{ .global_set = 0 },
            } },
            .{ .ty = i_i, .locals = &.{.{ .count = 1, .ty = .i32 }}, .body = &.{
                .{ .local_get = 0 }, read,           .{ .local_set = 1 },
                .{ .local_get = 0 }, .i32_eqz,       ifElse(null, &.{ .{ .i32_const = 0 }, .return_ }, null),
                .{ .i32_const = 0 }, .{ .call = 1 }, .{ .local_get = 1 },
                .{ .i32_const = 1 }, .i32_add,       .i32_add,
            } },
        }, &.{}, null);
        for ([_]bool{ false, true }) |off| {
            var p = try loadWith(mod, unrolled(0), .{ .short_locals = off, .inlining = true, .recursion_peel = true });
            defer p.deinit();
            try testing.expect(try p.vm.runEvent("run"));
            try testing.expectEqual(Value{ .int32 = if (unsigned) 65536 else 0 }, p.global("__G__g0"));
            const get = if (unsigned) "SystemUInt16Array.__Get__SystemInt32__SystemUInt16" else "SystemInt16Array.__Get__SystemInt32__SystemInt16";
            if (udon.nodes.exists(get)) try testing.expectEqual(!off, externCount(&p, get) != 0);
        }
    }
}

test "two pending halfword loads feed one operator in operand order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{}, &.{
        .{ .i32_const = 0 },    .{ .global_get = 0 },   .{ .i32_store16 = m },
        .{ .i32_const = 2 },    .{ .global_get = 1 },   .{ .i32_store16 = m },
        .{ .i32_const = 0 },    .{ .i32_load16_u = m }, .{ .i32_const = 2 },
        .{ .i32_load16_u = m }, .i32_sub,               .{ .global_set = 2 },
    });
    var p = try load(mod, null);
    defer p.deinit();
    _ = p.vm.setVar("__G__g0", .{ .int32 = 32768 });
    _ = p.vm.setVar("__G__g1", .{ .int32 = 65535 });
    try testing.expect(try p.vm.runEvent("run"));
    try testing.expectEqual(Value{ .int32 = -32767 }, p.global("__G__g2"));
    try testing.expectEqual(1, externCount(&p, "SystemUInt16.__op_Subtraction__SystemUInt16_SystemUInt16__SystemInt32"));
}

test "interproc_dataflow propagates recursive parameter and return bounds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const m4 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    const i_ii = wasm.types.FuncType{ .params = &.{ .i32, .i32 }, .results = &.{.i32} };
    const mod = try callModule(arena.allocator(), &.{
        // f0 (run): writes mem[16] = 5, mem[20] = 7, calls recursive f1(16, 4), checks f2(16) <u 10
        .{ .ty = void_type, .body = &.{
            .{ .i32_const = 16 }, .{ .i32_const = 5 },  .{ .i32_store = m0 },
            .{ .i32_const = 20 }, .{ .i32_const = 7 },  .{ .i32_store = m0 },
            .{ .i32_const = 16 }, .{ .i32_const = 4 },  .{ .call = 1 },
            .{ .global_set = 0 }, .{ .i32_const = 16 }, .{ .call = 2 },
            .{ .i32_const = 10 }, .i32_lt_u,            .{ .global_set = 1 },
        } },
        // f1 (recursive): reads mem[ptr + 4] and recurses with (ptr, n - 1)
        .{ .ty = i_ii, .body = &.{
            .{ .local_get = 1 },                                     .i32_eqz,
            ifElse(null, &.{ .{ .i32_const = 0 }, .return_ }, null), .{ .local_get = 0 },
            .{ .i32_load = m4 },                                     .{ .local_get = 0 },
            .{ .local_get = 1 },                                     .{ .i32_const = 1 },
            .i32_sub,                                                .{ .call = 1 },
            .i32_add,
        } },
        // f2 (helper returning byte in 0..255)
        .{ .ty = i_i, .body = &.{
            .{ .local_get = 0 }, .{ .i32_load8_u = m0 },
        } },
    }, &.{}, null);
    const guard_sig = "SystemConvert.__ToUInt32__SystemInt32__SystemUInt32";
    const xor_sig = "SystemInt32.__op_LogicalXor__SystemInt32_SystemInt32__SystemInt32";
    var guards_on: u64 = 0;
    var guards_off: u64 = 0;
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, unrolled(0), .{
            .interproc_dataflow = off,
            .inlining = true,
            .recursion_peel = true,
            .unsigned_locals = true,
        });
        defer p.deinit();
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 28 }, p.global("__G__g0"));
        try testing.expectEqual(Value{ .int32 = 1 }, p.global("__G__g1"));
        if (off) {
            guards_off = externCount(&p, guard_sig);
        } else {
            guards_on = externCount(&p, guard_sig);
            try testing.expectEqual(@as(u64, 0), externCount(&p, xor_sig));
        }
    }
    try testing.expect(guards_on < guards_off);
}

test "loop_reassoc hoists invariant base offset out of indexed loop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m0 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 0 };
    const m4 = wasm.instruction.MemArg{ .@"align" = 0, .offset = 4 };
    // Initialize 4 structs at base=32 (stride 8, field at +4) and sum field+4 in a loop.
    const body = [_]I{
        .{ .i32_const = 36 }, .{ .i32_const = 10 }, .{ .i32_store = m0 },
        .{ .i32_const = 44 }, .{ .i32_const = 20 }, .{ .i32_store = m0 },
        .{ .i32_const = 52 }, .{ .i32_const = 30 }, .{ .i32_store = m0 },
        .{ .i32_const = 60 }, .{ .i32_const = 40 }, .{ .i32_store = m0 },
        .{ .global_get = 0 }, .{ .i32_const = 255 }, .i32_and, .{ .local_set = 0 }, // base in 0..255 (invariant in loop)
        .{ .i32_const = 0 }, .{ .local_set = 1 }, // i = 0
        .{ .i32_const = 0 }, .{ .local_set = 2 }, // sum = 0
        loop(&.{
            // sum += mem[(base + ((i & 3) << 3)) + 4]
            .{ .local_get = 2 },
            .{ .local_get = 0 },
            .{ .local_get = 1 },
            .{ .i32_const = 3 },
            .i32_and,
            .{ .i32_const = 3 },
            .i32_shl,
            .i32_add,
            .{ .i32_load = m4 },
            .i32_add,
            .{ .local_set = 2 },
            .{ .local_get = 1 },
            .{ .i32_const = 1 },
            .i32_add,
            .{ .local_tee = 1 },
            .{ .global_get = 1 },
            .i32_lt_s,
            .{ .br_if = 0 },
        }),
        .{ .local_get = 2 }, .{ .global_set = 2 },
    };
    const mod = try simpleModule(arena.allocator(), &.{ .i32, .i32, .i32 }, &.{.{ .count = 3, .ty = .i32 }}, &body);
    const add_sig = "SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32";
    var adds_on: u64 = 0;
    var adds_off: u64 = 0;
    for ([_]bool{ false, true }) |off| {
        var p = try loadWith(mod, null, .{
            .loop_reassoc = off,
            .iv_strength_reduction = true,
            .loop_unroll = true,
        });
        defer p.deinit();
        _ = p.vm.setVar("__G__g0", .{ .int32 = 32 });
        _ = p.vm.setVar("__G__g1", .{ .int32 = 4 });
        try testing.expect(try p.vm.runEvent("run"));
        try testing.expectEqual(Value{ .int32 = 100 }, p.global("__G__g2"));
        if (off) adds_off = externCount(&p, add_sig) else adds_on = externCount(&p, add_sig);
    }
    try testing.expect(adds_on < adds_off);
}
