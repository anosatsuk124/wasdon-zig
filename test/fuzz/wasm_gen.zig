//! Small valid WebAssembly modules for differential testing of the
//! translator: a generator driven by a `Src`, a reference interpreter that
//! knows nothing of Udon, an encoder to the binary format, and a WAT-like
//! printer for reproducers.
//!
//! Programs terminate and never trap, by construction:
//!
//!   * every function but `_start` takes a depth budget as parameter 0 and
//!     returns a constant when it is not positive; calls pass it minus one;
//!   * loops either count a private counter down (and may be re-entered with
//!     `br_if` only while it is positive) or step a private induction
//!     variable to a bound it reaches;
//!   * divisors that could be zero (or −1 under `MIN`) are replaced by 1, and
//!     operands of trapping float→int truncations by 0 when out of range,
//!     with `select`s in the program itself;
//!   * addresses are masked into the first kilobyte of the one page.
//! A separate generator supplies guarded and unguarded paths for trap agreement.
//!
//! Behaviour the translator documents as different from WebAssembly
//! (`docs/spec_numeric_conversion.md` §4) is kept out of what is compared:
//! a float is canonicalized (NaN → the canonical NaN) before its bits can
//! be observed (stores, `reinterpret`, the sign operand of `copysign`), and
//! the zero result of `min`/`max` loses its sign (`+ 0.0`).
//!
//! The reference interpreter is the oracle. Everything the program does
//! ends up in linear memory (results of every function and the final value
//! of every global are stored by `_start`) or in exported globals.

const std = @import("std");
const Src = @import("harness.zig").Src;
const Allocator = std.mem.Allocator;

pub const Ty = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,

    pub fn isFloat(t: Ty) bool {
        return t == .f32 or t == .f64;
    }
};

const all_types = [_]Ty{ .i32, .i64, .f32, .f64 };

// ----------------------------------------------------------------------
//  Numeric operators
// ----------------------------------------------------------------------

pub const Kind = enum { unary, binary, compare, test_, convert };

/// What has to surround an operator for the program to stay trap-free and
/// inside what the comparison can check.
pub const Guard = enum { none, div_s, div_zero, trunc, canon_operand, canon_sign, unsigned_zero };

pub const OpInfo = struct {
    wat: []const u8,
    code: u8,
    /// 0xFC-prefixed; `code` is the sub-opcode.
    fc: bool = false,
    kind: Kind,
    /// Operand type (both operands for binary operators).
    a: Ty,
    r: Ty,
    guard: Guard = .none,
};

fn tyOf(comptime s: []const u8) Ty {
    for (all_types) |t| if (std.mem.eql(u8, @tagName(t), s)) return t;
    @compileError("bad type " ++ s);
}

fn guardOf(comptime wat: []const u8) Guard {
    const op = wat[4..];
    const eql = std.mem.eql;
    if (eql(u8, op, "div_s")) return .div_s;
    if (eql(u8, op, "div_u") or eql(u8, op, "rem_s") or eql(u8, op, "rem_u")) return .div_zero;
    if (std.mem.startsWith(u8, op, "trunc_f")) return .trunc;
    if (eql(u8, wat, "i32.reinterpret_f32") or eql(u8, wat, "i64.reinterpret_f64")) return .canon_operand;
    if (eql(u8, op, "copysign")) return .canon_sign;
    if (eql(u8, op, "min") or eql(u8, op, "max")) return .unsigned_zero;
    return .none;
}

fn family(comptime prefix: []const u8, comptime names: []const []const u8, comptime first: u8, comptime kind: Kind) [names.len]OpInfo {
    var out: [names.len]OpInfo = undefined;
    const t = tyOf(prefix);
    for (names, 0..) |n, i| {
        const wat = prefix ++ "." ++ n;
        out[i] = .{
            .wat = wat,
            .code = first + i,
            .kind = kind,
            .a = t,
            .r = switch (kind) {
                .compare, .test_ => .i32,
                else => t,
            },
            .guard = guardOf(wat),
        };
    }
    return out;
}

fn conversions(comptime names: []const []const u8, comptime first: u8, comptime fc: bool) [names.len]OpInfo {
    var out: [names.len]OpInfo = undefined;
    for (names, 0..) |wat, i| {
        const r = tyOf(wat[0..3]);
        const suffix = wat[4..];
        const a: Ty = for (all_types) |t| {
            if (std.mem.indexOf(u8, suffix, @tagName(t)) != null) break t;
        } else r;
        out[i] = .{ .wat = wat, .code = first + i, .fc = fc, .kind = .convert, .a = a, .r = r, .guard = guardOf(wat) };
    }
    return out;
}

const int_cmp = [_][]const u8{ "eq", "ne", "lt_s", "lt_u", "gt_s", "gt_u", "le_s", "le_u", "ge_s", "ge_u" };
const float_cmp = [_][]const u8{ "eq", "ne", "lt", "gt", "le", "ge" };
const int_un = [_][]const u8{ "clz", "ctz", "popcnt" };
const int_bin = [_][]const u8{ "add", "sub", "mul", "div_s", "div_u", "rem_s", "rem_u", "and", "or", "xor", "shl", "shr_s", "shr_u", "rotl", "rotr" };
const float_un = [_][]const u8{ "abs", "neg", "ceil", "floor", "trunc", "nearest", "sqrt" };
const float_bin = [_][]const u8{ "add", "sub", "mul", "div", "min", "max", "copysign" };

pub const ops = blk: {
    @setEvalBranchQuota(100_000);
    break :blk family("i32", &.{"eqz"}, 0x45, .test_) ++ family("i32", &int_cmp, 0x46, .compare) ++
        family("i64", &.{"eqz"}, 0x50, .test_) ++ family("i64", &int_cmp, 0x51, .compare) ++
        family("f32", &float_cmp, 0x5B, .compare) ++ family("f64", &float_cmp, 0x61, .compare) ++
        family("i32", &int_un, 0x67, .unary) ++ family("i32", &int_bin, 0x6A, .binary) ++
        family("i64", &int_un, 0x79, .unary) ++ family("i64", &int_bin, 0x7C, .binary) ++
        family("f32", &float_un, 0x8B, .unary) ++ family("f32", &float_bin, 0x92, .binary) ++
        family("f64", &float_un, 0x99, .unary) ++ family("f64", &float_bin, 0xA0, .binary) ++
        conversions(&.{
            "i32.wrap_i64",        "i32.trunc_f32_s",     "i32.trunc_f32_u",     "i32.trunc_f64_s",
            "i32.trunc_f64_u",     "i64.extend_i32_s",    "i64.extend_i32_u",    "i64.trunc_f32_s",
            "i64.trunc_f32_u",     "i64.trunc_f64_s",     "i64.trunc_f64_u",     "f32.convert_i32_s",
            "f32.convert_i32_u",   "f32.convert_i64_s",   "f32.convert_i64_u",   "f32.demote_f64",
            "f64.convert_i32_s",   "f64.convert_i32_u",   "f64.convert_i64_s",   "f64.convert_i64_u",
            "f64.promote_f32",     "i32.reinterpret_f32", "i64.reinterpret_f64", "f32.reinterpret_i32",
            "f64.reinterpret_i64",
        }, 0xA7, false) ++
        conversions(&.{ "i32.extend8_s", "i32.extend16_s", "i64.extend8_s", "i64.extend16_s", "i64.extend32_s" }, 0xC0, false) ++
        conversions(&.{
            "i32.trunc_sat_f32_s", "i32.trunc_sat_f32_u", "i32.trunc_sat_f64_s", "i32.trunc_sat_f64_u",
            "i64.trunc_sat_f32_s", "i64.trunc_sat_f32_u", "i64.trunc_sat_f64_s", "i64.trunc_sat_f64_u",
        }, 0x00, true);
};

pub const Op = u8;

comptime {
    std.debug.assert(ops.len <= 256);
}

inline fn opIndex(comptime wat: []const u8) Op {
    comptime {
        @setEvalBranchQuota(100_000);
        for (ops, 0..) |o, i| if (std.mem.eql(u8, o.wat, wat)) return i;
        @compileError("no operator " ++ wat);
    }
}

/// Operators producing each type, by result type.
fn producing(comptime t: Ty) []const Op {
    comptime {
        @setEvalBranchQuota(20_000);
        var list: []const Op = &.{};
        for (ops, 0..) |o, i| if (o.r == t) {
            list = list ++ [_]Op{i};
        };
        return list;
    }
}

const ops_producing = [_][]const Op{ producing(.i32), producing(.i64), producing(.f32), producing(.f64) };

fn typeIndex(t: Ty) usize {
    return switch (t) {
        .i32 => 0,
        .i64 => 1,
        .f32 => 2,
        .f64 => 3,
    };
}

// ---- reference semantics ----

pub const Trap = error{Trap};

fn get(comptime T: type, bits: u64) T {
    return @bitCast(@as(std.meta.Int(.unsigned, @bitSizeOf(T)), @truncate(bits)));
}

fn put(x: anytype) u64 {
    const T = @TypeOf(x);
    if (T == bool) return @intFromBool(x);
    return @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(x));
}

fn TypeOf(comptime t: Ty) type {
    return switch (t) {
        .i32 => i32,
        .i64 => i64,
        .f32 => f32,
        .f64 => f64,
    };
}

pub fn evalOp(op: Op, a: u64, b: u64) Trap!u64 {
    switch (op) {
        inline 0...ops.len - 1 => |i| return evalInfo(ops[i], a, b),
        else => unreachable,
    }
}

fn evalInfo(comptime e: OpInfo, a: u64, b: u64) Trap!u64 {
    const name = comptime e.wat[4..];
    const A = TypeOf(e.a);
    return switch (e.kind) {
        .binary, .compare => if (comptime e.a.isFloat()) floatBin(A, name, a, b) else intBin(A, name, a, b),
        .unary, .test_ => if (comptime e.a.isFloat()) floatUn(A, name, a) else intUn(A, name, a),
        .convert => convert(e, a),
    };
}

fn intBin(comptime T: type, comptime op: []const u8, ab: u64, bb: u64) Trap!u64 {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const S = std.math.Log2Int(T);
    const a = get(T, ab);
    const b = get(T, bb);
    const ua: U = @bitCast(a);
    const ub: U = @bitCast(b);
    const sh: S = @truncate(ub);
    const eql = std.mem.eql;
    if (comptime eql(u8, op, "add")) return put(a +% b);
    if (comptime eql(u8, op, "sub")) return put(a -% b);
    if (comptime eql(u8, op, "mul")) return put(a *% b);
    if (comptime eql(u8, op, "div_s")) {
        if (b == 0 or (a == std.math.minInt(T) and b == -1)) return error.Trap;
        return put(@divTrunc(a, b));
    }
    if (comptime eql(u8, op, "div_u")) return if (ub == 0) error.Trap else put(ua / ub);
    if (comptime eql(u8, op, "rem_s")) {
        if (b == 0) return error.Trap;
        if (b == -1) return put(@as(T, 0));
        return put(@rem(a, b));
    }
    if (comptime eql(u8, op, "rem_u")) return if (ub == 0) error.Trap else put(ua % ub);
    if (comptime eql(u8, op, "and")) return put(a & b);
    if (comptime eql(u8, op, "or")) return put(a | b);
    if (comptime eql(u8, op, "xor")) return put(a ^ b);
    if (comptime eql(u8, op, "shl")) return put(ua << sh);
    if (comptime eql(u8, op, "shr_s")) return put(a >> sh);
    if (comptime eql(u8, op, "shr_u")) return put(ua >> sh);
    if (comptime eql(u8, op, "rotl")) return put(std.math.rotl(U, ua, sh));
    if (comptime eql(u8, op, "rotr")) return put(std.math.rotr(U, ua, sh));
    if (comptime eql(u8, op, "eq")) return put(a == b);
    if (comptime eql(u8, op, "ne")) return put(a != b);
    if (comptime eql(u8, op, "lt_s")) return put(a < b);
    if (comptime eql(u8, op, "lt_u")) return put(ua < ub);
    if (comptime eql(u8, op, "gt_s")) return put(a > b);
    if (comptime eql(u8, op, "gt_u")) return put(ua > ub);
    if (comptime eql(u8, op, "le_s")) return put(a <= b);
    if (comptime eql(u8, op, "le_u")) return put(ua <= ub);
    if (comptime eql(u8, op, "ge_s")) return put(a >= b);
    if (comptime eql(u8, op, "ge_u")) return put(ua >= ub);
    @compileError("no semantics for " ++ op);
}

fn intUn(comptime T: type, comptime op: []const u8, ab: u64) u64 {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const ua = get(U, ab);
    const eql = std.mem.eql;
    if (comptime eql(u8, op, "eqz")) return put(ua == 0);
    if (comptime eql(u8, op, "clz")) return put(@as(U, @clz(ua)));
    if (comptime eql(u8, op, "ctz")) return put(@as(U, @ctz(ua)));
    if (comptime eql(u8, op, "popcnt")) return put(@as(U, @popCount(ua)));
    @compileError("no semantics for " ++ op);
}

fn nearest(comptime T: type, x: T) T {
    if (@abs(x - @trunc(x)) == 0.5) return 2.0 * @round(x / 2.0);
    return @round(x);
}

fn fmin(comptime T: type, a: T, b: T) T {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(T);
    if (a == 0 and b == 0) return if (std.math.signbit(a)) a else b;
    return if (a < b) a else b;
}

fn fmax(comptime T: type, a: T, b: T) T {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(T);
    if (a == 0 and b == 0) return if (std.math.signbit(a)) b else a;
    return if (a > b) a else b;
}

fn floatBin(comptime T: type, comptime op: []const u8, ab: u64, bb: u64) u64 {
    const a = get(T, ab);
    const b = get(T, bb);
    const eql = std.mem.eql;
    if (comptime eql(u8, op, "add")) return put(a + b);
    if (comptime eql(u8, op, "sub")) return put(a - b);
    if (comptime eql(u8, op, "mul")) return put(a * b);
    if (comptime eql(u8, op, "div")) return put(a / b);
    if (comptime eql(u8, op, "min")) return put(fmin(T, a, b));
    if (comptime eql(u8, op, "max")) return put(fmax(T, a, b));
    if (comptime eql(u8, op, "copysign")) return put(std.math.copysign(a, b));
    if (comptime eql(u8, op, "eq")) return put(a == b);
    if (comptime eql(u8, op, "ne")) return put(a != b);
    if (comptime eql(u8, op, "lt")) return put(a < b);
    if (comptime eql(u8, op, "gt")) return put(a > b);
    if (comptime eql(u8, op, "le")) return put(a <= b);
    if (comptime eql(u8, op, "ge")) return put(a >= b);
    @compileError("no semantics for " ++ op);
}

fn floatUn(comptime T: type, comptime op: []const u8, ab: u64) u64 {
    const a = get(T, ab);
    const eql = std.mem.eql;
    if (comptime eql(u8, op, "abs")) return put(@abs(a));
    if (comptime eql(u8, op, "neg")) return put(-a);
    if (comptime eql(u8, op, "ceil")) return put(@ceil(a));
    if (comptime eql(u8, op, "floor")) return put(@floor(a));
    if (comptime eql(u8, op, "trunc")) return put(@trunc(a));
    if (comptime eql(u8, op, "nearest")) return put(nearest(T, a));
    if (comptime eql(u8, op, "sqrt")) return put(@sqrt(a));
    @compileError("no semantics for " ++ op);
}

/// `iN.trunc[_sat]_fM_{s,u}`.
fn truncate(comptime I: type, x: f64, comptime saturating: bool) Trap!I {
    if (std.math.isNan(x)) return if (saturating) 0 else error.Trap;
    const t = @trunc(x);
    const lo: f64 = @floatFromInt(std.math.minInt(I));
    const value_bits: i32 = @bitSizeOf(I) - @as(i32, if (@typeInfo(I).int.signedness == .signed) 1 else 0);
    const hi: f64 = std.math.ldexp(@as(f64, 1), value_bits);
    if (t < lo) return if (saturating) std.math.minInt(I) else error.Trap;
    if (t >= hi) return if (saturating) std.math.maxInt(I) else error.Trap;
    return @intFromFloat(t);
}

fn convert(comptime e: OpInfo, ab: u64) Trap!u64 {
    const n = comptime e.wat[4..];
    const R = TypeOf(e.r);
    const starts = std.mem.startsWith;
    const unsigned = comptime std.mem.endsWith(u8, n, "_u");
    if (comptime starts(u8, n, "wrap")) return put(@as(u32, @truncate(ab)));
    if (comptime starts(u8, n, "extend_i32")) return if (unsigned) put(@as(u64, get(u32, ab))) else put(@as(i64, get(i32, ab)));
    if (comptime starts(u8, n, "extend8")) return put(@as(R, get(i8, ab)));
    if (comptime starts(u8, n, "extend16")) return put(@as(R, get(i16, ab)));
    if (comptime starts(u8, n, "extend32")) return put(@as(R, get(i32, ab)));
    if (comptime starts(u8, n, "trunc")) {
        const x: f64 = switch (e.a) {
            .f32 => get(f32, ab),
            .f64 => get(f64, ab),
            else => unreachable,
        };
        const I = std.meta.Int(if (unsigned) .unsigned else .signed, @bitSizeOf(R));
        const sat = comptime starts(u8, n, "trunc_sat");
        return put(@as(R, @bitCast(try truncate(I, x, sat))));
    }
    if (comptime starts(u8, n, "convert")) {
        const I = std.meta.Int(if (unsigned) .unsigned else .signed, if (e.a == .i32) 32 else 64);
        return put(@as(R, @floatFromInt(get(I, ab))));
    }
    if (comptime starts(u8, n, "demote")) return put(@as(f32, @floatCast(get(f64, ab))));
    if (comptime starts(u8, n, "promote")) return put(@as(f64, get(f32, ab)));
    if (comptime starts(u8, n, "reinterpret")) return ab;
    @compileError("no semantics for " ++ e.wat);
}

/// `select` keeps the operand of a trapping truncation only strictly
/// between these bounds, where the result fits.
fn truncBounds(o: OpInfo) struct { lo: f64, hi: f64 } {
    const unsigned = std.mem.endsWith(u8, o.wat, "_u");
    if (unsigned) return .{ .lo = -1.0, .hi = if (o.r == .i32) 4294967296.0 else 18446744073709551616.0 };
    if (o.r == .i32) return .{ .lo = if (o.a == .f64) -2147483649.0 else -2147483904.0, .hi = 2147483648.0 };
    return .{ .lo = if (o.a == .f64) -9223372036854777856.0 else -9223373136366403584.0, .hi = 9223372036854775808.0 };
}

fn floatBits(t: Ty, x: f64) u64 {
    return if (t == .f32) put(@as(f32, @floatCast(x))) else put(x);
}

fn isNan(t: Ty, bits: u64) bool {
    return switch (t) {
        .f32 => std.math.isNan(get(f32, bits)),
        .f64 => std.math.isNan(get(f64, bits)),
        else => false,
    };
}

pub fn canonicalNan(t: Ty) u64 {
    return if (t == .f32) 0x7FC0_0000 else 0x7FF8_0000_0000_0000;
}

// ---- memory operators ----

pub const MemInfo = struct { wat: []const u8, code: u8, ty: Ty, width: u8, signed: bool = false };

pub const loads = [_]MemInfo{
    .{ .wat = "i32.load", .code = 0x28, .ty = .i32, .width = 4 },
    .{ .wat = "i64.load", .code = 0x29, .ty = .i64, .width = 8 },
    .{ .wat = "f32.load", .code = 0x2A, .ty = .f32, .width = 4 },
    .{ .wat = "f64.load", .code = 0x2B, .ty = .f64, .width = 8 },
    .{ .wat = "i32.load8_s", .code = 0x2C, .ty = .i32, .width = 1, .signed = true },
    .{ .wat = "i32.load8_u", .code = 0x2D, .ty = .i32, .width = 1 },
    .{ .wat = "i32.load16_s", .code = 0x2E, .ty = .i32, .width = 2, .signed = true },
    .{ .wat = "i32.load16_u", .code = 0x2F, .ty = .i32, .width = 2 },
    .{ .wat = "i64.load8_s", .code = 0x30, .ty = .i64, .width = 1, .signed = true },
    .{ .wat = "i64.load8_u", .code = 0x31, .ty = .i64, .width = 1 },
    .{ .wat = "i64.load16_s", .code = 0x32, .ty = .i64, .width = 2, .signed = true },
    .{ .wat = "i64.load16_u", .code = 0x33, .ty = .i64, .width = 2 },
    .{ .wat = "i64.load32_s", .code = 0x34, .ty = .i64, .width = 4, .signed = true },
    .{ .wat = "i64.load32_u", .code = 0x35, .ty = .i64, .width = 4 },
};

pub const stores = [_]MemInfo{
    .{ .wat = "i32.store", .code = 0x36, .ty = .i32, .width = 4 },
    .{ .wat = "i64.store", .code = 0x37, .ty = .i64, .width = 8 },
    .{ .wat = "f32.store", .code = 0x38, .ty = .f32, .width = 4 },
    .{ .wat = "f64.store", .code = 0x39, .ty = .f64, .width = 8 },
    .{ .wat = "i32.store8", .code = 0x3A, .ty = .i32, .width = 1 },
    .{ .wat = "i32.store16", .code = 0x3B, .ty = .i32, .width = 2 },
    .{ .wat = "i64.store8", .code = 0x3C, .ty = .i64, .width = 1 },
    .{ .wat = "i64.store16", .code = 0x3D, .ty = .i64, .width = 2 },
    .{ .wat = "i64.store32", .code = 0x3E, .ty = .i64, .width = 4 },
};

// ----------------------------------------------------------------------
//  Programs
// ----------------------------------------------------------------------

pub const Expr = struct {
    /// Index into `Mask.expr`.
    id: u32,
    ty: Ty,
    node: Node,

    pub const Node = union(enum) {
        konst: u64,
        local_get: u32,
        global_get: u32,
        op: struct { op: Op, a: *Expr, b: ?*Expr = null },
        select: struct { a: *Expr, b: *Expr, c: *Expr },
        load: struct { op: u8, addr: *Expr, offset: u32, align_: u32 },
        local_tee: struct { local: u32, value: *Expr },
        call: struct { func: u32, args: []*Expr },
        call_indirect: struct { signature: u32, args: []*Expr, index: *Expr },
        /// `block (result T)`.
        block: struct { label: u32, body: []const Stmt, value: *Expr },
        /// `if (result T)`.
        if_: struct { label: u32, cond: *Expr, then_body: []const Stmt, then_value: *Expr, else_body: []const Stmt, else_value: *Expr },
        /// `br_if` to a label with a result: its value when not taken.
        br_if: struct { label: u32, value: *Expr, cond: *Expr },
        memory_size,
        memory_grow: *Expr,
        /// Integer division or remainder with its divisor guarded through
        /// temporaries (`ta` is only used by `div_s`).
        div: struct { op: Op, a: *Expr, b: *Expr, ta: u32, tb: u32 },
        /// Trapping truncation with its operand guarded through `t`.
        trunc: struct { op: Op, a: *Expr, t: u32 },
        /// NaN → the canonical NaN, through `t`.
        canon: struct { a: *Expr, t: u32 },
    };
};

pub const Stmt = struct {
    /// Index into `Mask.stmt`.
    id: u32,
    node: Node,

    pub const Node = union(enum) {
        local_set: struct { local: u32, value: *Expr },
        global_set: struct { global: u32, value: *Expr },
        store: struct { op: u8, addr: *Expr, value: *Expr, offset: u32, align_: u32 },
        drop: *Expr,
        block: struct { label: u32, body: []const Stmt },
        /// Counts `counter` down from `trips` at the top of every pass; goes
        /// round again while it is positive.
        loop: struct { label: u32, counter: u32, trips: u32, body: []const Stmt, bottom: bool = false },
        /// `iv = start; block exit { loop label { [exit unless iv cmp end]
        /// body; iv += step; [again while iv cmp end] } }`.
        for_: struct { exit: u32, label: u32, iv: u32, start: i32, end: i32, step: i32, cmp: Op, bottom: bool, body: []const Stmt },
        if_: struct { label: u32, cond: *Expr, then_body: []const Stmt, else_body: []const Stmt },
        br: u32,
        br_if: struct { label: u32, cond: *Expr },
        br_table: struct { labels: []const u32, default: u32, index: *Expr, value: ?*Expr = null },
        /// `br_if label` taken when `cond` holds and the loop's counter is
        /// positive.
        continue_: struct { label: u32, counter: u32, cond: *Expr },
        return_: ?*Expr,
        call: struct { func: u32, args: []*Expr },
        fill: struct { dst: *Expr, val: *Expr, len: *Expr },
        copy: struct { dst: *Expr, src: *Expr, len: *Expr },
        memory_init: struct { segment: u32, dst: *Expr, src: *Expr, len: *Expr },
        data_drop: u32,
        unreachable_,
    };
};

pub const Func = struct {
    params: []const Ty,
    result: ?Ty,
    /// Every local, parameters first.
    locals: []const Ty,
    body: []const Stmt,
    /// The value a function with a result ends with.
    value: ?*Expr,
    /// What it returns when its depth budget is spent.
    default: u64,
    is_start: bool,
    /// Label of the function body.
    label: u32,
};

pub const Global = struct { ty: Ty, mutable: bool, init: u64, exported: bool };

pub const Module = struct {
    funcs: []Func,
    globals: []Global,
    data: []const u8,
    data_offset: u32,
    passive: []const []const u8 = &.{},
    /// The active element segment starts at zero. The final table slot is null.
    elements: []const u32 = &.{},
    max_pages: u32,
    n_stmts: u32,
    n_exprs: u32,
};

/// Statements removed and expressions replaced by zero, for shrinking a
/// failing program without rebuilding it.
pub const Mask = struct {
    stmt: []bool,
    expr: []bool,

    pub fn init(a: Allocator, mod: *const Module) !Mask {
        const m: Mask = .{ .stmt = try a.alloc(bool, mod.n_stmts), .expr = try a.alloc(bool, mod.n_exprs) };
        @memset(m.stmt, false);
        @memset(m.expr, false);
        return m;
    }
};

pub const results_base: u32 = 1024;
pub const page_size: u32 = 65536;

// ----------------------------------------------------------------------
//  Generator
// ----------------------------------------------------------------------

const LabelKind = union(enum) {
    /// `br`, `br_if`, `br_table` may target it.
    void_,
    /// `br_if` with a value of this type may target it.
    result: Ty,
    /// Down-counting loop: only `continue_`.
    loop: u32,
    /// Not a branch target.
    none,
};

const Label = struct { id: u32, kind: LabelKind };

const Sig = struct { params: []const Ty, result: ?Ty };

pub fn generate(a: Allocator, src: *Src) !Module {
    var g: Gen = .{ .a = a, .src = src };
    return g.module();
}

pub fn generateTrap(a: Allocator, src: *Src) !Module {
    var g: Gen = .{ .a = a, .src = src };
    return g.trapModule();
}

const Gen = struct {
    a: Allocator,
    src: *Src,
    sigs: []Sig = &.{},
    globals: []Global = &.{},
    n_stmts: u32 = 0,
    n_exprs: u32 = 0,
    next_label: u32 = 0,
    // Per function.
    locals: std.ArrayList(Ty) = .empty,
    writable: std.ArrayList(bool) = .empty,
    labels: std.ArrayList(Label) = .empty,
    budget: i32 = 0,
    nesting: u32 = 0,
    in_start: bool = false,
    addr_local: ?u32 = null,

    fn module(g: *Gen) !Module {
        const a = g.a;
        const n_helpers = g.src.below(5);
        g.sigs = try a.alloc(Sig, n_helpers);
        for (g.sigs) |*s| {
            const n_params = g.src.below(4);
            const params = try a.alloc(Ty, n_params + 1);
            params[0] = .i32;
            for (params[1..]) |*p| p.* = g.ty();
            s.* = .{ .params = params, .result = if (g.src.chance(3, 4)) g.ty() else null };
        }
        g.globals = try a.alloc(Global, g.src.below(6));
        for (g.globals) |*gl| {
            const t = g.ty();
            gl.* = .{ .ty = t, .mutable = g.src.chance(4, 5), .init = g.constant(t), .exported = g.src.chance(1, 2) };
        }
        const funcs = try a.alloc(Func, n_helpers + 4);
        for (funcs[0..n_helpers], 0..) |*f, i| f.* = try g.helper(@intCast(i));
        funcs[n_helpers] = try g.tableHelper(.i32);
        funcs[n_helpers + 1] = try g.tableHelper(.i64);
        funcs[n_helpers + 2] = try g.recursiveHelper(@intCast(n_helpers + 2));
        const passive = try a.alloc([]const u8, 1 + g.src.below(2));
        for (passive) |*segment| segment.* = try g.dataBytes(g.src.range(usize, 1, 32));
        funcs[n_helpers + 3] = try g.start(n_helpers, passive);

        return .{
            .funcs = funcs,
            .globals = g.globals,
            .data = try g.dataBytes(g.src.below(97)),
            .data_offset = @intCast(g.src.below(160)),
            .passive = passive,
            .elements = try a.dupe(u32, &.{ @intCast(n_helpers), @intCast(n_helpers + 1), @intCast(n_helpers) }),
            .max_pages = if (g.src.chance(1, 2)) 1 else 2,
            .n_stmts = g.n_stmts,
            .n_exprs = g.n_exprs,
        };
    }

    fn dataBytes(g: *Gen, len: usize) ![]u8 {
        const data = try g.a.alloc(u8, len);
        for (data) |*b| b.* = if (g.src.chance(1, 3)) 0 else g.src.int(u8);
        return data;
    }

    fn trapModule(g: *Gen) !Module {
        const a = g.a;
        const funcs = try a.alloc(Func, 3);
        funcs[0] = try g.tableHelper(.i32);
        funcs[1] = try g.tableHelper(.i64);
        const label = try g.beginFunc(&.{});
        const bad = g.src.chance(2, 3);
        const dynamic = g.src.chance(1, 2);
        var body: std.ArrayList(Stmt) = .empty;
        var result: ?*Expr = null;
        switch (g.src.below(9)) {
            0...3 => |kind| {
                const op: u8 = @intCast(g.src.below(4));
                const width = loads[op].width;
                const address_: u32, const offset: u32 = switch (kind) {
                    0, 1 => .{ page_size - width + @as(u32, @intFromBool(bad)), 0 },
                    2 => if (bad) .{ 0x7fff_fffd, g.src.range(u32, 3, 16) } else .{ 4, g.src.range(u32, 1, 32) },
                    else => if (bad) .{ 0xffff_ffff - g.src.range(u32, 0, 7), g.src.range(u32, 8, 20) } else .{ 4, g.src.range(u32, 1, 32) },
                };
                const addr = try g.trapOperand(&body, .i32, address_, dynamic);
                const store = kind == 1 or (kind >= 2 and g.src.chance(1, 2));
                const align_ = g.alignFor(width);
                if (store) {
                    const ty_ = stores[op].ty;
                    const value = try g.konst(ty_, if (ty_.isFloat()) floatBits(ty_, 1.5) else g.constant(ty_));
                    try body.append(a, g.stmt(.{ .store = .{ .op = op, .addr = addr, .offset = offset, .align_ = align_, .value = value } }));
                } else {
                    result = try g.node(loads[op].ty, .{ .load = .{ .op = op, .addr = addr, .offset = offset, .align_ = align_ } });
                }
            },
            4, 5 => |kind| {
                const slot: u32 = if (!bad) 0 else if (kind == 4) 2 else 1;
                const index = try g.trapOperand(&body, .i32, slot, dynamic);
                result = try g.indirect(.i32, 0, index, &.{ try g.konst(.i32, 1), try g.konst(.i32, g.constant(.i32)) });
            },
            6 => {
                const cond = try g.trapOperand(&body, .i32, @intFromBool(bad), dynamic);
                try body.append(a, g.stmt(.{ .if_ = .{
                    .label = g.newLabel(),
                    .cond = cond,
                    .then_body = try g.statements(&.{g.stmt(.unreachable_)}),
                    .else_body = &.{},
                } }));
            },
            7 => {
                const op = g.src.pick(Op, &.{ opIndex("i32.div_s"), opIndex("i64.div_s"), opIndex("i32.div_u"), opIndex("i64.div_u") });
                const ty_ = ops[op].a;
                const overflow = bad and ops[op].guard == .div_s and g.src.chance(1, 2);
                const min: u64 = if (ty_ == .i32) 0x8000_0000 else 0x8000_0000_0000_0000;
                const lhs = try g.trapOperand(&body, ty_, if (overflow) min else g.constant(ty_), dynamic);
                const rhs = try g.trapOperand(&body, ty_, if (overflow) min | (min - 1) else if (bad) 0 else 3, dynamic);
                result = try g.node(ty_, .{ .op = .{ .op = op, .a = lhs, .b = rhs } });
            },
            else => {
                const op = g.src.pick(Op, &.{
                    opIndex("i32.trunc_f32_s"), opIndex("i32.trunc_f64_s"), opIndex("i64.trunc_f32_s"), opIndex("i64.trunc_f64_s"),
                    opIndex("i32.trunc_f32_u"), opIndex("i32.trunc_f64_u"), opIndex("i64.trunc_f32_u"), opIndex("i64.trunc_f64_u"),
                });
                // Stay well clear of the documented unsigned boundary deviations.
                const invalid = g.src.pick(f64, &.{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), 0x1p+80, -0x1p+80 });
                const value = floatBits(ops[op].a, if (bad) invalid else 127.75);
                result = try g.unary(op, try g.trapOperand(&body, ops[op].a, value, dynamic));
            },
        }
        if (result) |value| try body.append(a, try g.storeAt(results_base, value));
        g.globals = try a.dupe(Global, &.{.{ .ty = .i32, .mutable = true, .init = 0, .exported = true }});
        try body.append(a, g.stmt(.{ .global_set = .{ .global = 0, .value = try g.konst(.i32, g.constant(.i32)) } }));
        funcs[2] = .{
            .params = &.{},
            .result = null,
            .locals = try a.dupe(Ty, g.locals.items),
            .body = body.items,
            .value = null,
            .default = 0,
            .is_start = true,
            .label = label,
        };
        return .{
            .funcs = funcs,
            .globals = g.globals,
            .data = try g.dataBytes(g.src.below(32)),
            .data_offset = 0,
            .elements = &.{ 0, 1 },
            .max_pages = 1,
            .n_stmts = g.n_stmts,
            .n_exprs = g.n_exprs,
        };
    }

    fn trapOperand(g: *Gen, body: *std.ArrayList(Stmt), ty_: Ty, bits: u64, dynamic: bool) !*Expr {
        const value = try g.konst(ty_, bits);
        if (!dynamic) return value;
        const index = try g.newLocal(ty_);
        try body.append(g.a, g.setLocal(index, value));
        return g.local(index);
    }

    fn ty(g: *Gen) Ty {
        return all_types[@intCast(g.src.below(4))];
    }

    fn beginFunc(g: *Gen, params: []const Ty) !u32 {
        g.locals.clearRetainingCapacity();
        g.writable.clearRetainingCapacity();
        g.labels.clearRetainingCapacity();
        g.addr_local = null;
        for (params, 0..) |p, i| {
            try g.locals.append(g.a, p);
            try g.writable.append(g.a, i != 0);
        }
        for (0..g.src.below(7)) |_| {
            try g.locals.append(g.a, g.ty());
            try g.writable.append(g.a, true);
        }
        g.budget = @intCast(g.src.range(u32, 8, 140));
        g.nesting = 0;
        const label = g.newLabel();
        return label;
    }

    fn helper(g: *Gen, index: u32) !Func {
        const sig = g.sigs[index];
        g.in_start = false;
        const label = try g.beginFunc(sig.params);
        try g.labels.append(g.a, .{ .id = label, .kind = if (sig.result) |r| .{ .result = r } else .void_ });
        const body = try g.stmts(6);
        const value = if (sig.result) |r| try g.expr(r, 4) else null;
        return .{
            .params = sig.params,
            .result = sig.result,
            .locals = try g.a.dupe(Ty, g.locals.items),
            .body = body,
            .value = value,
            .default = if (sig.result) |r| g.constant(r) else 0,
            .is_start = false,
            .label = label,
        };
    }

    /// `_start`: local 0 is the depth budget for the calls it makes; it
    /// runs random statements, then stores every helper's result and every
    /// global's value from `results_base` on, 8 bytes each.
    fn start(g: *Gen, n_helpers: usize, passive: []const []const u8) !Func {
        g.in_start = true;
        const label = try g.beginFunc(&.{.i32});
        try g.labels.append(g.a, .{ .id = label, .kind = .none });
        var body: std.ArrayList(Stmt) = .empty;
        try body.append(g.a, g.stmt(.{ .local_set = .{ .local = 0, .value = try g.konst(.i32, g.src.range(u64, 0, 3)) } }));
        const addr = try g.newLocal(.i32);
        try body.append(g.a, g.setLocal(addr, try g.masked(try g.load(0, try g.konst(.i32, g.src.below(128))), 0xFF)));
        g.addr_local = addr;
        try body.appendSlice(g.a, try g.stmts(8));
        var slot: u32 = results_base;
        for (g.sigs[0..n_helpers], 0..) |sig, k| {
            const args = try g.a.alloc(*Expr, sig.params.len);
            args[0] = try g.node(.i32, .{ .local_get = 0 });
            for (args[1..], sig.params[1..]) |*arg, p| arg.* = try g.expr(p, 3);
            if (sig.result) |r| {
                const call = try g.node(r, .{ .call = .{ .func = @intCast(k), .args = args } });
                try body.append(g.a, try g.storeAt(slot, call));
            } else try body.append(g.a, g.stmt(.{ .call = .{ .func = @intCast(k), .args = args } }));
            slot += 8;
        }
        for (g.globals, 0..) |gl, i| {
            try body.append(g.a, try g.storeAt(slot, try g.node(gl.ty, .{ .global_get = @intCast(i) })));
            slot += 8;
        }
        try g.passCases(&body, @intCast(n_helpers), passive);
        return .{
            .params = &.{},
            .result = null,
            .locals = try g.a.dupe(Ty, g.locals.items),
            .body = body.items,
            .value = null,
            .default = 0,
            .is_start = true,
            .label = label,
        };
    }

    fn storeAt(g: *Gen, addr: u32, value: *Expr) !Stmt {
        const op: u8 = switch (value.ty) {
            .i32 => 0,
            .i64 => 1,
            .f32 => 2,
            .f64 => 3,
        };
        const v = if (value.ty.isFloat()) try g.canon(value) else value;
        return g.stmt(.{ .store = .{ .op = op, .addr = try g.konst(.i32, addr), .value = v, .offset = 0, .align_ = 0 } });
    }

    fn local(g: *Gen, index: u32) !*Expr {
        return g.node(g.locals.items[index], .{ .local_get = index });
    }

    fn setLocal(g: *Gen, index: u32, value: *Expr) Stmt {
        return g.stmt(.{ .local_set = .{ .local = index, .value = value } });
    }

    fn bin(g: *Gen, comptime name: []const u8, lhs: *Expr, rhs: *Expr) !*Expr {
        const op = opIndex(name);
        return g.node(ops[op].r, .{ .op = .{ .op = op, .a = lhs, .b = rhs } });
    }

    fn unary(g: *Gen, op: Op, value: *Expr) !*Expr {
        return g.node(ops[op].r, .{ .op = .{ .op = op, .a = value } });
    }

    fn load(g: *Gen, op: u8, addr: *Expr) !*Expr {
        return g.node(loads[op].ty, .{ .load = .{ .op = op, .addr = addr, .offset = 0, .align_ = 0 } });
    }

    fn storeByte(g: *Gen, addr: *Expr, offset: u32, value: *Expr) Stmt {
        return g.stmt(.{ .store = .{ .op = 4, .addr = addr, .offset = offset, .value = value, .align_ = 0 } });
    }

    fn statements(g: *Gen, items: []const Stmt) ![]const Stmt {
        return g.a.dupe(Stmt, items);
    }

    fn stepLocal(g: *Gen, index: u32) !Stmt {
        return g.setLocal(index, try g.bin("i32.add", try g.local(index), try g.konst(.i32, 1)));
    }

    fn direct(g: *Gen, ty_: Ty, func: u32, args: []const *Expr) !*Expr {
        return g.node(ty_, .{ .call = .{ .func = func, .args = try g.a.dupe(*Expr, args) } });
    }

    fn indirect(g: *Gen, ty_: Ty, signature: u32, index: *Expr, args: []const *Expr) !*Expr {
        return g.node(ty_, .{ .call_indirect = .{
            .signature = signature,
            .index = index,
            .args = try g.a.dupe(*Expr, args),
        } });
    }

    fn tableHelper(g: *Gen, comptime ty_: Ty) !Func {
        const params: []const Ty = &.{ .i32, ty_ };
        const label = try g.beginFunc(params);
        const op = if (ty_ == .i32) "i32.xor" else "i64.add";
        return .{
            .params = params,
            .result = ty_,
            .locals = params,
            .body = &.{},
            .value = try g.bin(op, try g.local(1), try g.konst(ty_, g.constant(ty_))),
            .default = 0,
            .is_start = false,
            .label = label,
        };
    }

    fn recursiveHelper(g: *Gen, index: u32) !Func {
        const params: []const Ty = &.{ .i32, .i64 };
        const label = try g.beginFunc(params);
        const fixed = try g.newLocal(.i64);
        const body = try g.statements(&.{g.setLocal(fixed, try g.konst(.i64, g.constant(.i64)))});
        const depth = try g.bin("i32.sub", try g.local(0), try g.konst(.i32, 1));
        const next = try g.bin("i64.add", try g.local(1), try g.konst(.i64, 1));
        const recurse = try g.direct(.i64, index, &.{ depth, next });
        const live = try g.bin("i64.xor", try g.local(fixed), try g.local(1));
        return .{
            .params = params,
            .result = .i64,
            .locals = try g.a.dupe(Ty, g.locals.items),
            .body = body,
            .value = try g.bin("i64.add", recurse, live),
            .default = g.constant(.i64),
            .is_start = false,
            .label = label,
        };
    }

    fn passCases(g: *Gen, body: *std.ArrayList(Stmt), table: u32, passive: []const []const u8) !void {
        const a = g.a;
        const addr = g.addr_local.?;
        for (passive, 1..) |segment, i| {
            const dst = 320 + 32 * i;
            const src = g.src.below(segment.len);
            try body.appendSlice(a, &.{
                g.stmt(.{ .memory_init = .{
                    .segment = @intCast(i),
                    .dst = try g.konst(.i32, dst),
                    .src = try g.konst(.i32, src),
                    .len = try g.konst(.i32, segment.len - src),
                } }),
                g.stmt(.{ .data_drop = @intCast(i) }),
            });
        }
        const first = try g.indirect(.i32, table, try g.konst(.i32, 0), &.{ try g.konst(.i32, 1), try g.local(addr) });
        const dynamic = try g.bin("i32.and", try g.local(addr), try g.konst(.i32, 2));
        const second = try g.indirect(.i32, table, dynamic, &.{ try g.konst(.i32, 1), try g.konst(.i32, g.constant(.i32)) });
        const wide = try g.indirect(.i64, table + 1, try g.konst(.i32, 1), &.{ try g.konst(.i32, 1), try g.konst(.i64, g.constant(.i64)) });
        const depth = try g.konst(.i32, g.src.range(u64, 0, 10));
        const recurse = try g.direct(.i64, table + 2, &.{ depth, wide });
        try body.appendSlice(a, &.{
            try g.storeAt(520, try g.bin("i32.xor", first, second)),
            try g.storeAt(528, recurse),
        });
        try g.addressCases(body, addr);
        try g.countedCase(body);
        try g.stripCase(body);
        try g.projectionCases(body, addr);
        try g.branchCases(body, addr);
    }

    fn addressCases(g: *Gen, body: *std.ArrayList(Stmt), addr: u32) !void {
        const b = try g.newLocal(.i32);
        const flag = try g.newLocal(.i32);
        const addend = g.src.range(u64, 1, 16);
        const folded = try g.bin("i32.add", try g.bin("i32.add", try g.local(addr), try g.konst(.i32, addend)), try g.konst(.i32, 4));
        const repeated = try g.bin("i32.add", try g.local(addr), try g.konst(.i32, addend));
        const again = try g.bin("i32.add", try g.local(addr), try g.konst(.i32, addend));
        const compare = try g.bin("i32.eq", try g.local(b), try g.konst(.i32, g.src.below(256)));
        const other = try g.bin("i32.ne", try g.local(b), try g.konst(.i32, g.src.below(256)));
        const selected = try g.node(.i32, .{ .select = .{
            .a = try g.local(b),
            .b = try g.konst(.i32, 0),
            .c = try g.unary(opIndex("i32.eqz"), try g.local(flag)),
        } });
        const load_at_offset = try g.node(.i32, .{ .load = .{ .op = 5, .addr = try g.local(addr), .offset = 2, .align_ = 0 } });
        try body.appendSlice(g.a, &.{
            g.setLocal(b, try g.load(5, try g.local(addr))),
            g.setLocal(flag, compare),
            g.storeByte(try g.local(addr), 2, try g.local(b)),
            g.storeByte(try g.local(addr), 2, load_at_offset),
            g.storeByte(repeated, 0, try g.konst(.i32, g.constant(.i32))),
            g.storeByte(again, 1, try g.local(b)),
            g.storeByte(folded, 0, selected),
            g.stmt(.{ .if_ = .{
                .label = g.newLabel(),
                .cond = try g.local(flag),
                .then_body = try g.statements(&.{g.setLocal(flag, try g.konst(.i32, g.src.below(2)))}),
                .else_body = &.{},
            } }),
            try g.storeAt(536, try g.bin("i32.and", compare, other)),
            try g.storeAt(544, try g.load(5, try g.local(addr))),
        });
    }

    fn countedCase(g: *Gen, body: *std.ArrayList(Stmt)) !void {
        const cursor = try g.newLocal(.i32);
        const scan = try g.newLocal(.i32);
        const limit = try g.newLocal(.i32);
        const count = try g.newLocal(.i32);
        const base = try g.newLocal(.i32);
        const trips = g.src.range(u32, 1, 16);
        const start_at = g.src.below(16);
        const read = try g.bin("i32.add", try g.local(base), try g.local(cursor));
        const write = try g.bin("i32.add", try g.local(base), try g.local(cursor));
        const scan_addr = try g.bin("i32.add", try g.local(base), try g.local(scan));
        const scan_body = try g.statements(&.{
            g.storeByte(scan_addr, 48, try g.konst(.i32, g.src.below(256))),
            try g.stepLocal(scan),
        });
        const loop_body = try g.statements(&.{
            g.storeByte(write, 32, try g.load(5, read)),
            try g.stepLocal(cursor),
            g.stmt(.{ .if_ = .{
                .label = g.newLabel(),
                .cond = try g.bin("i32.lt_u", try g.local(scan), try g.local(limit)),
                .then_body = scan_body,
                .else_body = &.{},
            } }),
        });
        try body.appendSlice(g.a, &.{
            g.setLocal(cursor, try g.konst(.i32, start_at)),
            g.setLocal(scan, try g.konst(.i32, start_at)),
            g.setLocal(limit, try g.konst(.i32, start_at + g.src.below(20))),
            g.setLocal(base, try g.local(g.addr_local.?)),
            g.stmt(.{ .loop = .{ .label = g.newLabel(), .counter = count, .trips = trips, .body = loop_body, .bottom = true } }),
            try g.storeAt(552, try g.local(cursor)),
            try g.storeAt(556, try g.local(count)),
        });
    }

    fn stripCase(g: *Gen, body: *std.ArrayList(Stmt)) !void {
        const start_at: i32 = g.src.pick(i32, &.{ 0, -12, 0x7fff_fffa });
        const trips = g.src.range(i32, 1, 16);
        const cursor = try g.newLocal(.i32);
        const iv = try g.newLocal(.i32);
        const sum = try g.newLocal(.i32);
        const bound = start_at +% g.src.range(i32, -1, 20);
        const at_bound = if (g.src.chance(1, 2)) opIndex("i32.ne") else opIndex("i32.eq");
        const condition = try g.node(.i32, .{ .op = .{ .op = at_bound, .a = try g.local(cursor), .b = try g.konst(.i32, put(bound)) } });
        const advance = try g.statements(&.{
            try g.stepLocal(cursor),
            g.setLocal(sum, try g.bin("i32.add", try g.local(sum), try g.konst(.i32, 7))),
        });
        const stay = try g.statements(&.{g.setLocal(sum, try g.bin("i32.add", try g.local(sum), try g.konst(.i32, 13)))});
        const work = try g.statements(&.{g.stmt(.{ .if_ = .{
            .label = g.newLabel(),
            .cond = condition,
            .then_body = if (at_bound == opIndex("i32.ne")) advance else stay,
            .else_body = if (at_bound == opIndex("i32.ne")) stay else advance,
        } })});
        try body.appendSlice(g.a, &.{
            g.setLocal(cursor, try g.konst(.i32, put(start_at))),
            g.stmt(.{ .for_ = .{
                .exit = g.newLabel(),
                .label = g.newLabel(),
                .iv = iv,
                .start = start_at,
                .end = start_at +% trips,
                .step = 1,
                .cmp = opIndex("i32.ne"),
                .bottom = true,
                .body = work,
            } }),
            try g.storeAt(560, try g.local(sum)),
            try g.storeAt(564, try g.local(cursor)),
        });
    }

    fn projectionCases(g: *Gen, body: *std.ArrayList(Stmt), addr: u32) !void {
        const wide = try g.newLocal(.i64);
        const wrap = opIndex("i32.wrap_i64");
        const from_load = try g.load(g.src.pick(u8, &.{ 1, 9, 11, 12, 13 }), try g.local(addr));
        const extend = g.src.pick(Op, &.{ opIndex("i64.extend_i32_s"), opIndex("i64.extend_i32_u") });
        const extended = try g.unary(extend, try g.local(addr));
        const narrowed = try g.unary(wrap, try g.bin("i64.add", extended, from_load));
        const repeated = try g.bin("i32.add", try g.unary(wrap, try g.local(wide)), try g.unary(wrap, try g.local(wide)));
        const invariant = try g.bin("i32.mul", try g.local(addr), try g.konst(.i32, g.src.range(u64, 2, 17)));
        var inner = try g.statements(&.{try g.storeAt(580, try g.bin("i32.xor", invariant, try g.unary(wrap, try g.local(wide))))});
        for (0..g.src.range(usize, 2, 4)) |_| {
            const counter = try g.newLocal(.i32);
            inner = try g.statements(&.{g.stmt(.{ .loop = .{ .label = g.newLabel(), .counter = counter, .trips = g.src.range(u32, 1, 3), .body = inner } })});
        }
        try body.appendSlice(g.a, &.{
            g.setLocal(wide, try g.load(1, try g.local(addr))),
            try g.storeAt(572, narrowed),
            try g.storeAt(576, repeated),
        });
        try body.appendSlice(g.a, inner);
    }

    fn branchCases(g: *Gen, body: *std.ArrayList(Stmt), addr: u32) !void {
        const outer = g.newLabel();
        const inner = g.newLabel();
        const loop = g.newLabel();
        const exit = g.newLabel();
        const counter = try g.newLocal(.i32);
        const labels = try g.a.alloc(u32, g.src.range(usize, 5, 12));
        const loop_labels = try g.a.alloc(u32, labels.len);
        for (labels, loop_labels) |*target, *loop_target| {
            target.* = g.src.pick(u32, &.{ inner, outer });
            loop_target.* = g.src.pick(u32, &.{ loop, exit });
        }
        labels[0] = inner;
        labels[1] = outer;
        loop_labels[0] = loop;
        loop_labels[1] = exit;
        const values = try g.node(.i32, .{ .block = .{
            .label = inner,
            .body = try g.statements(&.{g.stmt(.{ .br_table = .{
                .labels = labels,
                .default = outer,
                .index = try g.bin("i32.and", try g.local(addr), try g.konst(.i32, 15)),
                .value = try g.konst(.i32, g.constant(.i32)),
            } })}),
            .value = try g.konst(.i32, 0),
        } });
        const computed = try g.node(.i32, .{ .block = .{
            .label = outer,
            .body = &.{},
            .value = try g.bin("i32.add", values, try g.konst(.i32, 1)),
        } });
        const dispatch = try g.statements(&.{
            g.stmt(.{ .br_if = .{ .label = exit, .cond = try g.unary(opIndex("i32.eqz"), try g.local(counter)) } }),
            g.stmt(.{ .br_table = .{ .labels = loop_labels, .default = exit, .index = try g.bin("i32.and", try g.local(addr), try g.konst(.i32, 15)) } }),
        });
        const loops = try g.statements(&.{g.stmt(.{ .loop = .{ .label = loop, .counter = counter, .trips = 4, .body = dispatch } })});
        try body.appendSlice(g.a, &.{
            try g.storeAt(584, computed),
            g.stmt(.{ .block = .{ .label = exit, .body = loops } }),
            try g.storeAt(588, try g.local(counter)),
        });
    }

    fn newLabel(g: *Gen) u32 {
        defer g.next_label += 1;
        return g.next_label;
    }

    fn newLocal(g: *Gen, t: Ty) !u32 {
        try g.locals.append(g.a, t);
        try g.writable.append(g.a, false);
        return @intCast(g.locals.items.len - 1);
    }

    fn stmt(g: *Gen, n: Stmt.Node) Stmt {
        defer g.n_stmts += 1;
        return .{ .id = g.n_stmts, .node = n };
    }

    fn node(g: *Gen, t: Ty, n: Expr.Node) !*Expr {
        const e = try g.a.create(Expr);
        e.* = .{ .id = g.n_exprs, .ty = t, .node = n };
        g.n_exprs += 1;
        return e;
    }

    fn konst(g: *Gen, t: Ty, bits: u64) !*Expr {
        return g.node(t, .{ .konst = bits });
    }

    fn constant(g: *Gen, t: Ty) u64 {
        const s = g.src;
        switch (t) {
            .i32 => {
                const special = [_]i32{ 0, 1, -1, 2, 3, 7, 8, 15, 16, 31, 32, 33, 63, 64, 100, 127, 128, 255, 256, 1000, 0x7FFF, 0x8000, 0xFFFF, 0x10000, -128, -129, -32768, std.math.maxInt(i32), std.math.minInt(i32), std.math.minInt(i32) + 1, 0x55555555, @bitCast(@as(u32, 0xAAAAAAAA)), 0x01000000 };
                return switch (s.below(4)) {
                    0, 1 => put(s.pick(i32, &special)),
                    2 => put(s.range(i32, -20, 40)),
                    else => put(s.int(i32)),
                };
            },
            .i64 => {
                const special = [_]i64{ 0, 1, -1, 2, 7, 31, 32, 33, 63, 64, 65, 255, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x100000000, -0x80000000, -0x80000001, std.math.maxInt(i64), std.math.minInt(i64), std.math.minInt(i64) + 1, 0x5555555555555555, 0x0123456789ABCDEF, 1 << 53, (1 << 53) + 1, (1 << 60) + (1 << 36) + 1 };
                return switch (s.below(4)) {
                    0, 1 => put(s.pick(i64, &special)),
                    2 => put(s.range(i64, -20, 40)),
                    else => put(s.int(i64)),
                };
            },
            .f32 => {
                const special = [_]f32{ 0, -0.0, 1, -1, 0.5, -0.5, 1.5, 2.5, -2.5, 3.7, -3.7, 0.1, 1e10, -1e10, 16777216, 16777218, 2147483520, 2147483648, -2147483648, -2147483904, 4294967040, 4294967296, 9223371487098961920, 9223372036854775808, -9223372036854775808, 1.0e-45, std.math.floatMin(f32), std.math.floatMax(f32), std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) };
                return switch (s.below(4)) {
                    0, 1 => put(s.pick(f32, &special)),
                    2 => put(@as(f32, @floatFromInt(s.range(i32, -40, 40))) / @as(f32, @floatFromInt(s.range(i32, 1, 4)))),
                    else => put(s.int(u32)),
                };
            },
            .f64 => {
                const special = [_]f64{ 0, -0.0, 1, -1, 0.5, -0.5, 1.5, 2.5, -2.5, 3.7, -3.7, 0.1, 1e300, -1e300, 2147483647.5, 2147483648.0, -2147483648.5, -2147483649.0, 4294967295.5, 4294967296.0, 9007199254740993.0, 9223372036854774784.0, 9223372036854775808.0, -9223372036854775808.0, -9223372036854777856.0, 18446744073709549568.0, 18446744073709551616.0, 5e-324, std.math.floatMin(f64), std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) };
                return switch (s.below(4)) {
                    0, 1 => put(s.pick(f64, &special)),
                    2 => put(@as(f64, @floatFromInt(s.range(i32, -40, 40))) / @as(f64, @floatFromInt(s.range(i32, 1, 4)))),
                    else => put(s.int(u64)),
                };
            },
        }
    }

    // ---- statements ----

    fn stmts(g: *Gen, max: u64) anyerror![]const Stmt {
        var list: std.ArrayList(Stmt) = .empty;
        const n = g.src.below(max + 1);
        for (0..n) |_| {
            if (g.budget <= 0) break;
            if (try g.genStmt()) |s| try list.append(g.a, s);
        }
        return list.items;
    }

    fn findLabels(g: *Gen, comptime tag: std.meta.Tag(LabelKind), buf: []u32) []u32 {
        var n: usize = 0;
        for (g.labels.items) |l| if (l.kind == tag and n < buf.len) {
            buf[n] = l.id;
            n += 1;
        };
        return buf[0..n];
    }

    fn writableOf(g: *Gen, t: ?Ty) ?u32 {
        var buf: [64]u32 = undefined;
        var n: usize = 0;
        for (g.locals.items, g.writable.items, 0..) |lt, w, i| {
            if (w and (t == null or lt == t.?) and n < buf.len) {
                buf[n] = @intCast(i);
                n += 1;
            }
        }
        if (n == 0) return null;
        return buf[@intCast(g.src.below(n))];
    }

    fn genStmt(g: *Gen) anyerror!?Stmt {
        g.budget -= 1;
        const deep = g.nesting >= 4;
        var buf: [32]u32 = undefined;
        switch (g.src.below(100)) {
            0...19 => {
                const l = g.writableOf(null) orelse return null;
                return g.stmt(.{ .local_set = .{ .local = l, .value = try g.expr(g.locals.items[l], 4) } });
            },
            20...25 => {
                var muts: [8]u32 = undefined;
                var n: usize = 0;
                for (g.globals, 0..) |gl, i| if (gl.mutable) {
                    muts[n] = @intCast(i);
                    n += 1;
                };
                if (n == 0) return null;
                const i = muts[@intCast(g.src.below(n))];
                return g.stmt(.{ .global_set = .{ .global = i, .value = try g.expr(g.globals[i].ty, 4) } });
            },
            26...39 => {
                const op: u8 = @intCast(g.src.below(stores.len));
                const info = stores[op];
                var value = try g.expr(info.ty, 4);
                if (info.ty.isFloat()) value = try g.canon(value);
                return g.stmt(.{ .store = .{ .op = op, .addr = try g.address(), .value = value, .offset = @intCast(g.src.below(33)), .align_ = g.alignFor(info.width) } });
            },
            40...42 => return g.stmt(.{ .drop = try g.expr(g.ty(), 4) }),
            43...48 => {
                if (deep) return null;
                const label = g.newLabel();
                return g.stmt(.{ .block = .{ .label = label, .body = try g.nested(label, .void_, 5) } });
            },
            49...54 => {
                if (deep) return null;
                const label = g.newLabel();
                const counter = try g.newLocal(.i32);
                const trips: u32 = @intCast(g.src.range(u32, 1, 4));
                return g.stmt(.{ .loop = .{ .label = label, .counter = counter, .trips = trips, .body = try g.nested(label, .{ .loop = counter }, 5) } });
            },
            55...60 => {
                if (deep) return null;
                return g.stmt(try g.forLoop());
            },
            61...70 => {
                if (deep) return null;
                const cond = try g.expr(.i32, 3);
                const label = g.newLabel();
                const then_body = try g.nested(label, .void_, 4);
                const else_body = if (g.src.chance(1, 2)) try g.nested(label, .void_, 4) else &.{};
                return g.stmt(.{ .if_ = .{ .label = label, .cond = cond, .then_body = then_body, .else_body = else_body } });
            },
            71 => {
                const ls = g.findLabels(.void_, &buf);
                if (ls.len == 0) return null;
                return g.stmt(.{ .br = g.src.pick(u32, ls) });
            },
            72...76 => {
                const ls = g.findLabels(.void_, &buf);
                if (ls.len == 0) return null;
                return g.stmt(.{ .br_if = .{ .label = g.src.pick(u32, ls), .cond = try g.expr(.i32, 3) } });
            },
            77...79 => {
                const ls = g.findLabels(.void_, &buf);
                if (ls.len == 0) return null;
                const targets = try g.a.alloc(u32, g.src.range(usize, 5, 12));
                for (targets) |*t| t.* = g.src.pick(u32, ls);
                return g.stmt(.{ .br_table = .{ .labels = targets, .default = g.src.pick(u32, ls), .index = try g.expr(.i32, 3) } });
            },
            80...82 => {
                var loops: [16]Label = undefined;
                var n: usize = 0;
                for (g.labels.items) |l| if (l.kind == .loop and n < loops.len) {
                    loops[n] = l;
                    n += 1;
                };
                if (n == 0) return null;
                const l = loops[@intCast(g.src.below(n))];
                return g.stmt(.{ .continue_ = .{ .label = l.id, .counter = l.kind.loop, .cond = try g.expr(.i32, 3) } });
            },
            83 => {
                if (g.in_start) return null;
                const r = g.labels.items[0].kind;
                return g.stmt(.{ .return_ = if (r == .result) try g.expr(r.result, 3) else null });
            },
            84...92 => {
                if (g.sigs.len == 0) return null;
                const f: u32 = @intCast(g.src.below(g.sigs.len));
                const args = try g.callArgs(f);
                if (g.sigs[f].result) |r| return g.stmt(.{ .drop = try g.node(r, .{ .call = .{ .func = f, .args = args } }) });
                return g.stmt(.{ .call = .{ .func = f, .args = args } });
            },
            93...95 => {
                const len = try g.masked(try g.expr(.i32, 2), 31);
                if (g.src.chance(1, 2)) return g.stmt(.{ .fill = .{ .dst = try g.address(), .val = try g.expr(.i32, 2), .len = len } });
                return g.stmt(.{ .copy = .{ .dst = try g.address(), .src = try g.address(), .len = len } });
            },
            else => return null,
        }
    }

    fn nested(g: *Gen, label: u32, kind: LabelKind, max: u64) anyerror![]const Stmt {
        try g.labels.append(g.a, .{ .id = label, .kind = kind });
        g.nesting += 1;
        defer {
            g.nesting -= 1;
            _ = g.labels.pop();
        }
        return g.stmts(max);
    }

    fn forLoop(g: *Gen) !Stmt.Node {
        const exit = g.newLabel();
        const label = g.newLabel();
        const iv = try g.newLocal(.i32);
        const start_: i32 = g.src.range(i32, -4, 8);
        const trips: i32 = g.src.range(i32, 0, 6);
        const bottom = trips > 0 and g.src.chance(1, 3);
        var step: i32 = g.src.pick(i32, &.{ 1, 1, 2, 4, -1 });
        var cmp: Op = undefined;
        var end: i32 = undefined;
        if (step < 0) {
            end = start_ - trips;
            cmp = opIndex("i32.gt_s");
        } else {
            end = start_ + trips * step;
            const choice = g.src.below(if (bottom) 2 else 4);
            cmp = switch (choice) {
                0 => opIndex("i32.lt_s"),
                1 => opIndex("i32.le_s"),
                2 => opIndex("i32.lt_u"),
                else => opIndex("i32.ne"),
            };
            if (cmp == opIndex("i32.le_s")) end -= 1;
            if (cmp == opIndex("i32.lt_u") and start_ < 0) step = 1;
            if (cmp == opIndex("i32.lt_u") and start_ < 0) end = start_ + trips;
        }
        try g.labels.append(g.a, .{ .id = exit, .kind = .void_ });
        defer _ = g.labels.pop();
        const body = try g.nested(label, .none, 5);
        return .{ .for_ = .{ .exit = exit, .label = label, .iv = iv, .start = start_, .end = end, .step = step, .cmp = cmp, .bottom = bottom, .body = body } };
    }

    fn callArgs(g: *Gen, f: u32) ![]*Expr {
        const sig = g.sigs[f];
        const args = try g.a.alloc(*Expr, sig.params.len);
        // The depth budget: one less than this function's.
        args[0] = try g.node(.i32, .{ .op = .{ .op = opIndex("i32.sub"), .a = try g.node(.i32, .{ .local_get = 0 }), .b = try g.konst(.i32, 1) } });
        for (args[1..], sig.params[1..]) |*arg, p| arg.* = try g.expr(p, 2);
        return args;
    }

    fn alignFor(g: *Gen, width: u8) u32 {
        return @intCast(g.src.below(std.math.log2_int(u8, width) + 1));
    }

    fn masked(g: *Gen, e: *Expr, mask: u32) !*Expr {
        return g.node(.i32, .{ .op = .{ .op = opIndex("i32.and"), .a = e, .b = try g.konst(.i32, mask) } });
    }

    /// An address in the first 256 bytes (offsets add at most 32).
    fn address(g: *Gen) !*Expr {
        if (g.addr_local) |address_local| switch (g.src.below(5)) {
            0 => return g.local(address_local),
            1 => return g.bin("i32.add", try g.local(address_local), try g.konst(.i32, g.src.range(u64, 1, 16))),
            2 => return g.bin("i32.add", try g.bin("i32.add", try g.local(address_local), try g.konst(.i32, g.src.range(u64, 1, 16))), try g.konst(.i32, g.src.range(u64, 1, 16))),
            else => {},
        };
        if (g.src.chance(1, 3)) return g.konst(.i32, g.src.below(257));
        return g.masked(try g.expr(.i32, 2), g.src.pick(u32, &.{ 0xFF, 0x7F, 0xFC, 0xF8, 0x1F, 0xF0 }));
    }

    // ---- expressions ----

    fn leaf(g: *Gen, t: Ty) !*Expr {
        const r = g.src.below(10);
        if (r < 4) {
            var buf: [64]u32 = undefined;
            var n: usize = 0;
            for (g.locals.items, 0..) |lt, i| if (lt == t and n < buf.len) {
                buf[n] = @intCast(i);
                n += 1;
            };
            if (n != 0) return g.node(t, .{ .local_get = buf[@intCast(g.src.below(n))] });
        } else if (r < 6) {
            var buf: [8]u32 = undefined;
            var n: usize = 0;
            for (g.globals, 0..) |gl, i| if (gl.ty == t) {
                buf[n] = @intCast(i);
                n += 1;
            };
            if (n != 0) return g.node(t, .{ .global_get = buf[@intCast(g.src.below(n))] });
        }
        return g.konst(t, g.constant(t));
    }

    fn canon(g: *Gen, e: *Expr) !*Expr {
        return g.node(e.ty, .{ .canon = .{ .a = e, .t = try g.newLocal(e.ty) } });
    }

    fn expr(g: *Gen, t: Ty, depth: u32) anyerror!*Expr {
        g.budget -= 1;
        if (depth == 0 or g.budget <= 0) return g.leaf(t);
        var buf: [32]u32 = undefined;
        switch (g.src.below(100)) {
            0...24 => return g.leaf(t),
            25...57 => return g.opExpr(t, depth),
            58...62 => return g.node(t, .{ .select = .{ .a = try g.expr(t, depth - 1), .b = try g.expr(t, depth - 1), .c = try g.expr(.i32, depth - 1) } }),
            63...71 => {
                var cands: [loads.len]u8 = undefined;
                var n: usize = 0;
                for (loads, 0..) |l, i| if (l.ty == t) {
                    cands[n] = @intCast(i);
                    n += 1;
                };
                const op = cands[@intCast(g.src.below(n))];
                return g.node(t, .{ .load = .{ .op = op, .addr = try g.address(), .offset = @intCast(g.src.below(33)), .align_ = g.alignFor(loads[op].width) } });
            },
            72...75 => {
                const l = g.writableOf(t) orelse return g.leaf(t);
                return g.node(t, .{ .local_tee = .{ .local = l, .value = try g.expr(t, depth - 1) } });
            },
            76...82 => {
                var cands: [8]u32 = undefined;
                var n: usize = 0;
                for (g.sigs, 0..) |s, i| if (s.result == t) {
                    cands[n] = @intCast(i);
                    n += 1;
                };
                if (n == 0) return g.leaf(t);
                const f = cands[@intCast(g.src.below(n))];
                return g.node(t, .{ .call = .{ .func = f, .args = try g.callArgs(f) } });
            },
            83...87 => {
                if (g.nesting >= 4) return g.leaf(t);
                const label = g.newLabel();
                try g.labels.append(g.a, .{ .id = label, .kind = .{ .result = t } });
                g.nesting += 1;
                defer {
                    g.nesting -= 1;
                    _ = g.labels.pop();
                }
                const body = try g.stmts(3);
                return g.node(t, .{ .block = .{ .label = label, .body = body, .value = try g.expr(t, depth - 1) } });
            },
            88...91 => {
                if (g.nesting >= 4) return g.leaf(t);
                const cond = try g.expr(.i32, depth - 1);
                const label = g.newLabel();
                try g.labels.append(g.a, .{ .id = label, .kind = .{ .result = t } });
                g.nesting += 1;
                defer {
                    g.nesting -= 1;
                    _ = g.labels.pop();
                }
                const then_body = try g.stmts(2);
                const then_value = try g.expr(t, depth - 1);
                const else_body = try g.stmts(2);
                const else_value = try g.expr(t, depth - 1);
                return g.node(t, .{ .if_ = .{ .label = label, .cond = cond, .then_body = then_body, .then_value = then_value, .else_body = else_body, .else_value = else_value } });
            },
            92...95 => {
                var n: usize = 0;
                for (g.labels.items) |l| if (l.kind == .result and l.kind.result == t and n < buf.len) {
                    buf[n] = l.id;
                    n += 1;
                };
                if (n == 0) return g.leaf(t);
                return g.node(t, .{ .br_if = .{ .label = buf[@intCast(g.src.below(n))], .value = try g.expr(t, depth - 1), .cond = try g.expr(.i32, depth - 1) } });
            },
            96, 97 => {
                if (t != .i32) return g.leaf(t);
                if (g.src.chance(1, 2)) return g.node(.i32, .{ .memory_size = {} });
                return g.node(.i32, .{ .memory_grow = try g.konst(.i32, g.src.below(2)) });
            },
            else => return g.leaf(t),
        }
    }

    fn opExpr(g: *Gen, t: Ty, depth: u32) !*Expr {
        const list = ops_producing[typeIndex(t)];
        const op = list[@intCast(g.src.below(list.len))];
        const info = ops[op];
        const a = try g.expr(info.a, depth - 1);
        const b: ?*Expr = if (info.kind == .binary or info.kind == .compare) try g.expr(info.a, depth - 1) else null;
        switch (info.guard) {
            .none => return g.node(t, .{ .op = .{ .op = op, .a = a, .b = b } }),
            .div_s => return g.node(t, .{ .div = .{ .op = op, .a = a, .b = b.?, .ta = try g.newLocal(t), .tb = try g.newLocal(t) } }),
            .div_zero => return g.node(t, .{ .div = .{ .op = op, .a = a, .b = b.?, .ta = std.math.maxInt(u32), .tb = try g.newLocal(t) } }),
            .trunc => return g.node(t, .{ .trunc = .{ .op = op, .a = a, .t = try g.newLocal(info.a) } }),
            .canon_operand => return g.node(t, .{ .op = .{ .op = op, .a = try g.canon(a) } }),
            .canon_sign => return g.node(t, .{ .op = .{ .op = op, .a = a, .b = try g.canon(b.?) } }),
            .unsigned_zero => {
                const mm = try g.node(t, .{ .op = .{ .op = op, .a = a, .b = b } });
                const add = if (t == .f32) opIndex("f32.add") else opIndex("f64.add");
                return g.node(t, .{ .op = .{ .op = add, .a = mm, .b = try g.konst(t, 0) } });
            },
        }
    }
};

// ----------------------------------------------------------------------
//  Reference interpreter
// ----------------------------------------------------------------------

pub const Outcome = struct {
    memory: []u8,
    globals: []u64,
    steps: u64,
};

pub const RefError = error{ Trap, OutOfFuel, OutOfMemory };

pub fn evaluate(a: Allocator, mod: *const Module, mask: *const Mask, fuel: u64) RefError!Outcome {
    var it: Interp = .{ .a = a, .mod = mod, .mask = mask, .fuel = fuel };
    it.memory = try a.alloc(u8, page_size);
    @memset(it.memory, 0);
    @memcpy(it.memory[mod.data_offset..][0..mod.data.len], mod.data);
    it.globals = try a.alloc(u64, mod.globals.len);
    for (it.globals, mod.globals) |*v, gl| v.* = gl.init;
    _ = try it.call(@intCast(mod.funcs.len - 1), &.{});
    return .{ .memory = it.memory, .globals = it.globals, .steps = fuel - it.fuel };
}

const Interp = struct {
    a: Allocator,
    mod: *const Module,
    mask: *const Mask,
    fuel: u64,
    memory: []u8 = &.{},
    globals: []u64 = &.{},
    dropped: [2]bool = @splat(false),
    /// A branch or return on its way out.
    pending: union(enum) { none, br: u32, ret } = .none,
    /// The value it carries.
    carry: u64 = 0,
    depth: u32 = 0,

    fn tick(it: *Interp) RefError!void {
        if (it.fuel == 0) return error.OutOfFuel;
        it.fuel -= 1;
    }

    fn call(it: *Interp, f: u32, args: []const u64) RefError!u64 {
        const func = &it.mod.funcs[f];
        const frame = try it.a.alloc(u64, func.locals.len);
        defer it.a.free(frame);
        @memset(frame, 0);
        @memcpy(frame[0..args.len], args);
        if (!func.is_start and get(i32, frame[0]) <= 0) return func.default;
        it.depth += 1;
        defer it.depth -= 1;
        if (it.depth > 64) return error.OutOfFuel;
        if (try it.block(func.body, frame)) {
            if (func.value) |v| {
                if (try it.eval(v, frame)) |r| return r;
            } else return 0;
        }
        switch (it.pending) {
            .ret => {},
            .br => |l| std.debug.assert(l == func.label),
            .none => unreachable,
        }
        it.pending = .none;
        return it.carry;
    }

    /// False when a branch or return leaves the block.
    fn block(it: *Interp, body: []const Stmt, fr: []u64) RefError!bool {
        for (body) |*s| {
            if (it.mask.stmt[s.id]) continue;
            if (!try it.stmt(s, fr)) return false;
        }
        return true;
    }

    /// Whether a pending branch targets `label`; consumes it if so.
    fn caught(it: *Interp, label: u32) bool {
        if (it.pending == .br and it.pending.br == label) {
            it.pending = .none;
            return true;
        }
        return false;
    }

    fn i32Of(it: *Interp, e: *const Expr, fr: []u64) RefError!?i32 {
        const v = try it.eval(e, fr) orelse return null;
        return get(i32, v);
    }

    fn stmt(it: *Interp, s: *const Stmt, fr: []u64) RefError!bool {
        try it.tick();
        switch (s.node) {
            .local_set => |x| fr[x.local] = try it.eval(x.value, fr) orelse return false,
            .global_set => |x| it.globals[x.global] = try it.eval(x.value, fr) orelse return false,
            .store => |x| {
                const addr = try it.i32Of(x.addr, fr) orelse return false;
                const v = try it.eval(x.value, fr) orelse return false;
                const w = stores[x.op].width;
                const ea = @as(u64, @as(u32, @bitCast(addr))) + x.offset;
                if (ea + w > it.memory.len) return error.Trap;
                for (0..w) |k| it.memory[@intCast(ea + k)] = @truncate(v >> @intCast(8 * k));
            },
            .drop => |e| _ = try it.eval(e, fr) orelse return false,
            .block => |x| if (!try it.block(x.body, fr)) return it.caught(x.label),
            .loop => |x| {
                fr[x.counter] = x.trips;
                while (true) {
                    try it.tick();
                    if (!x.bottom) fr[x.counter] = put(get(i32, fr[x.counter]) -% 1);
                    if (!try it.block(x.body, fr)) {
                        if (it.caught(x.label)) continue;
                        return false;
                    }
                    if (x.bottom) {
                        fr[x.counter] = put(get(i32, fr[x.counter]) -% 1);
                        if (fr[x.counter] != 0) continue;
                    } else if (get(i32, fr[x.counter]) > 0) continue;
                    break;
                }
            },
            .for_ => |x| {
                fr[x.iv] = put(x.start);
                while (true) {
                    try it.tick();
                    if (!x.bottom and (try evalOp(x.cmp, fr[x.iv], put(x.end))) == 0) break;
                    if (!try it.block(x.body, fr)) return it.caught(x.exit);
                    fr[x.iv] = put(get(i32, fr[x.iv]) +% x.step);
                    if (x.bottom and (try evalOp(x.cmp, fr[x.iv], put(x.end))) == 0) break;
                }
            },
            .if_ => |x| {
                const c = try it.i32Of(x.cond, fr) orelse return false;
                if (!try it.block(if (c != 0) x.then_body else x.else_body, fr)) return it.caught(x.label);
            },
            .br => |l| {
                it.pending = .{ .br = l };
                return false;
            },
            .br_if => |x| {
                const c = try it.i32Of(x.cond, fr) orelse return false;
                if (c != 0) {
                    it.pending = .{ .br = x.label };
                    return false;
                }
            },
            .br_table => |x| {
                if (x.value) |value| it.carry = try it.eval(value, fr) orelse return false;
                // Evaluating the index can itself branch and overwrite carry.
                const v = it.carry;
                const i: u32 = @bitCast(try it.i32Of(x.index, fr) orelse return false);
                it.carry = v;
                it.pending = .{ .br = if (i < x.labels.len) x.labels[i] else x.default };
                return false;
            },
            .continue_ => |x| {
                const c = try it.i32Of(x.cond, fr) orelse return false;
                if (c != 0 and get(i32, fr[x.counter]) > 0) {
                    it.pending = .{ .br = x.label };
                    return false;
                }
            },
            .return_ => |v| {
                if (v) |e| it.carry = try it.eval(e, fr) orelse return false;
                it.pending = .ret;
                return false;
            },
            .call => |x| _ = try it.callWith(x.func, x.args, fr) orelse return false,
            .fill => |x| {
                const d: u32 = @bitCast(try it.i32Of(x.dst, fr) orelse return false);
                const v = try it.i32Of(x.val, fr) orelse return false;
                const n: u32 = @bitCast(try it.i32Of(x.len, fr) orelse return false);
                if (@as(u64, d) + n > it.memory.len) return error.Trap;
                @memset(it.memory[d..][0..n], @truncate(@as(u32, @bitCast(v))));
            },
            .copy => |x| {
                const d: u32 = @bitCast(try it.i32Of(x.dst, fr) orelse return false);
                const sa: u32 = @bitCast(try it.i32Of(x.src, fr) orelse return false);
                const n: u32 = @bitCast(try it.i32Of(x.len, fr) orelse return false);
                if (@as(u64, d) + n > it.memory.len or @as(u64, sa) + n > it.memory.len) return error.Trap;
                if (d <= sa)
                    std.mem.copyForwards(u8, it.memory[d..][0..n], it.memory[sa..][0..n])
                else
                    std.mem.copyBackwards(u8, it.memory[d..][0..n], it.memory[sa..][0..n]);
            },
            .memory_init => |x| {
                const dst: u32 = @bitCast(try it.i32Of(x.dst, fr) orelse return false);
                const src: u32 = @bitCast(try it.i32Of(x.src, fr) orelse return false);
                const len: u32 = @bitCast(try it.i32Of(x.len, fr) orelse return false);
                const i = x.segment - 1;
                const data = if (it.dropped[i]) "" else it.mod.passive[i];
                if (@as(u64, dst) + len > it.memory.len or @as(u64, src) + len > data.len) return error.Trap;
                @memcpy(it.memory[dst..][0..len], data[src..][0..len]);
            },
            .data_drop => |i| it.dropped[i - 1] = true,
            .unreachable_ => return error.Trap,
        }
        return true;
    }

    fn callWith(it: *Interp, f: u32, args: []const *Expr, fr: []u64) RefError!?u64 {
        var vals: [8]u64 = undefined;
        for (args, 0..) |arg, i| vals[i] = try it.eval(arg, fr) orelse return null;
        return try it.call(f, vals[0..args.len]);
    }

    /// Null when a branch or return interrupts the expression.
    fn eval(it: *Interp, e: *const Expr, fr: []u64) RefError!?u64 {
        if (it.mask.expr[e.id]) return 0;
        try it.tick();
        switch (e.node) {
            .konst => |k| return k,
            .local_get => |l| return fr[l],
            .global_get => |i| return it.globals[i],
            .op => |x| {
                const av = try it.eval(x.a, fr) orelse return null;
                const bv = if (x.b) |b| try it.eval(b, fr) orelse return null else 0;
                return try evalOp(x.op, av, bv);
            },
            .select => |x| {
                const av = try it.eval(x.a, fr) orelse return null;
                const bv = try it.eval(x.b, fr) orelse return null;
                const c = try it.i32Of(x.c, fr) orelse return null;
                return if (c != 0) av else bv;
            },
            .load => |x| {
                const info = loads[x.op];
                const addr: u32 = @bitCast(try it.i32Of(x.addr, fr) orelse return null);
                const ea = @as(u64, addr) + x.offset;
                if (ea + info.width > it.memory.len) return error.Trap;
                var v: u64 = 0;
                for (0..info.width) |k| v |= @as(u64, it.memory[@intCast(ea + k)]) << @intCast(8 * k);
                if (info.signed) {
                    const sh: u6 = @intCast(64 - 8 * @as(u32, info.width));
                    v = @bitCast(@as(i64, @bitCast(v << sh)) >> sh);
                }
                return if (info.ty == .i32) v & 0xFFFF_FFFF else v;
            },
            .local_tee => |x| {
                const v = try it.eval(x.value, fr) orelse return null;
                fr[x.local] = v;
                return v;
            },
            .call => |x| return it.callWith(x.func, x.args, fr),
            .call_indirect => |x| {
                var vals: [8]u64 = undefined;
                for (x.args, 0..) |arg, i| vals[i] = try it.eval(arg, fr) orelse return null;
                const index: u32 = @bitCast(try it.i32Of(x.index, fr) orelse return null);
                if (index >= it.mod.elements.len) return error.Trap;
                const target = it.mod.elements[index];
                const actual = &it.mod.funcs[target];
                const expected = &it.mod.funcs[x.signature];
                if (!std.mem.eql(Ty, actual.params, expected.params) or actual.result != expected.result) return error.Trap;
                return try it.call(target, vals[0..x.args.len]);
            },
            .block => |x| {
                if (try it.block(x.body, fr)) {
                    if (try it.eval(x.value, fr)) |v| return v;
                }
                return if (it.caught(x.label)) it.carry else null;
            },
            .if_ => |x| {
                const c = try it.i32Of(x.cond, fr) orelse return null;
                const body = if (c != 0) x.then_body else x.else_body;
                if (try it.block(body, fr)) {
                    if (try it.eval(if (c != 0) x.then_value else x.else_value, fr)) |v| return v;
                }
                return if (it.caught(x.label)) it.carry else null;
            },
            .br_if => |x| {
                const v = try it.eval(x.value, fr) orelse return null;
                const c = try it.i32Of(x.cond, fr) orelse return null;
                if (c == 0) return v;
                it.carry = v;
                it.pending = .{ .br = x.label };
                return null;
            },
            .memory_size => return it.memory.len / page_size,
            .memory_grow => |n_e| {
                const n: u32 = @bitCast(try it.i32Of(n_e, fr) orelse return null);
                const pages: u32 = @intCast(it.memory.len / page_size);
                if (@as(u64, pages) + n > it.mod.max_pages) return 0xFFFF_FFFF;
                const grown = try it.a.alloc(u8, (pages + n) * page_size);
                @memcpy(grown[0..it.memory.len], it.memory);
                @memset(grown[it.memory.len..], 0);
                it.a.free(it.memory);
                it.memory = grown;
                return pages;
            },
            .div => |x| {
                const t = e.ty;
                const av = try it.eval(x.a, fr) orelse return null;
                if (ops[x.op].guard == .div_s) fr[x.ta] = av;
                const bv = try it.eval(x.b, fr) orelse return null;
                fr[x.tb] = bv;
                const zero = bv == 0;
                const bad = zero or (ops[x.op].guard == .div_s and switch (t) {
                    .i32 => get(i32, bv) == -1 and get(i32, av) == std.math.minInt(i32),
                    else => get(i64, bv) == -1 and get(i64, av) == std.math.minInt(i64),
                });
                return try evalOp(x.op, av, if (bad) 1 else bv);
            },
            .trunc => |x| {
                const info = ops[x.op];
                const v = try it.eval(x.a, fr) orelse return null;
                fr[x.t] = v;
                const f: f64 = if (info.a == .f32) get(f32, v) else get(f64, v);
                const b = truncBounds(info);
                const lo: f64 = if (info.a == .f32) @as(f32, @floatCast(b.lo)) else b.lo;
                const hi: f64 = if (info.a == .f32) @as(f32, @floatCast(b.hi)) else b.hi;
                const ok = f > lo and f < hi;
                return try evalOp(x.op, if (ok) v else 0, 0);
            },
            .canon => |x| {
                const v = try it.eval(x.a, fr) orelse return null;
                fr[x.t] = v;
                return if (isNan(e.ty, v)) canonicalNan(e.ty) else v;
            },
        }
    }
};

// ----------------------------------------------------------------------
//  Encoder
// ----------------------------------------------------------------------

const Out = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn byte(o: *Out, b: u8) !void {
        try o.buf.append(o.a, b);
    }
    fn bytes(o: *Out, b: []const u8) !void {
        try o.buf.appendSlice(o.a, b);
    }
    fn uleb(o: *Out, v: u64) !void {
        var x = v;
        while (true) {
            const b: u8 = @truncate(x & 0x7F);
            x >>= 7;
            if (x == 0) return o.byte(b);
            try o.byte(b | 0x80);
        }
    }
    fn sleb(o: *Out, v: i64) !void {
        var x = v;
        while (true) {
            const b: u8 = @truncate(@as(u64, @bitCast(x)) & 0x7F);
            x >>= 7;
            const done = (x == 0 and b & 0x40 == 0) or (x == -1 and b & 0x40 != 0);
            if (done) return o.byte(b);
            try o.byte(b | 0x80);
        }
    }
    fn section(o: *Out, id: u8, payload: []const u8) !void {
        try o.byte(id);
        try o.uleb(payload.len);
        try o.bytes(payload);
    }
};

pub fn encode(a: Allocator, mod: *const Module, mask: *const Mask) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const s = arena.allocator();
    var out: Out = .{ .a = a };
    errdefer out.buf.deinit(a);
    try out.bytes(&.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // Types: one per distinct signature.
    var type_of = try s.alloc(u32, mod.funcs.len);
    var types: std.ArrayList(usize) = .empty;
    for (mod.funcs, 0..) |f, i| {
        type_of[i] = for (types.items, 0..) |j, k| {
            const o = mod.funcs[j];
            if (std.mem.eql(Ty, o.params, f.params) and std.meta.eql(o.result, f.result)) break @intCast(k);
        } else blk: {
            try types.append(s, i);
            break :blk @intCast(types.items.len - 1);
        };
    }
    {
        var p: Out = .{ .a = s };
        try p.uleb(types.items.len);
        for (types.items) |j| {
            const f = mod.funcs[j];
            try p.byte(0x60);
            try p.uleb(f.params.len);
            for (f.params) |t| try p.byte(@intFromEnum(t));
            if (f.result) |r| {
                try p.uleb(1);
                try p.byte(@intFromEnum(r));
            } else try p.uleb(0);
        }
        try out.section(1, p.buf.items);
    }
    {
        var p: Out = .{ .a = s };
        try p.uleb(mod.funcs.len);
        for (type_of) |t| try p.uleb(t);
        try out.section(3, p.buf.items);
    }
    if (mod.elements.len != 0) {
        var p: Out = .{ .a = s };
        try p.bytes(&.{ 0x01, 0x70, 0x00 });
        try p.uleb(mod.elements.len + 1);
        try out.section(4, p.buf.items);
    }
    {
        var p: Out = .{ .a = s };
        try p.bytes(&.{ 0x01, 0x01, 0x01 });
        try p.uleb(mod.max_pages);
        try out.section(5, p.buf.items);
    }
    if (mod.globals.len != 0) {
        var p: Out = .{ .a = s };
        try p.uleb(mod.globals.len);
        for (mod.globals) |gl| {
            try p.byte(@intFromEnum(gl.ty));
            try p.byte(@intFromBool(gl.mutable));
            try constInstr(&p, gl.ty, gl.init);
            try p.byte(0x0B);
        }
        try out.section(6, p.buf.items);
    }
    {
        var p: Out = .{ .a = s };
        var n: usize = 1;
        for (mod.globals) |gl| n += @intFromBool(gl.exported);
        try p.uleb(n);
        try p.uleb(6);
        try p.bytes("_start");
        try p.byte(0x00);
        try p.uleb(mod.funcs.len - 1);
        for (mod.globals, 0..) |gl, i| if (gl.exported) {
            var name_buf: [16]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "g{d}", .{i}) catch unreachable;
            try p.uleb(name.len);
            try p.bytes(name);
            try p.byte(0x03);
            try p.uleb(i);
        };
        try out.section(7, p.buf.items);
    }
    if (mod.elements.len != 0) {
        var p: Out = .{ .a = s };
        try p.bytes(&.{ 0x01, 0x00, 0x41, 0x00, 0x0B });
        try p.uleb(mod.elements.len);
        for (mod.elements) |func| try p.uleb(func);
        try out.section(9, p.buf.items);
    }
    if (mod.passive.len != 0) {
        var p: Out = .{ .a = s };
        try p.uleb(mod.passive.len + 1);
        try out.section(12, p.buf.items);
    }
    {
        var p: Out = .{ .a = s };
        try p.uleb(mod.funcs.len);
        for (mod.funcs) |*f| {
            var body: Out = .{ .a = s };
            var e: Enc = .{ .o = &body, .mask = mask, .mod = mod, .type_of = type_of };
            try e.func(f);
            try p.uleb(body.buf.items.len);
            try p.bytes(body.buf.items);
        }
        try out.section(10, p.buf.items);
    }
    {
        var p: Out = .{ .a = s };
        try p.uleb(mod.passive.len + 1);
        try p.byte(0x00);
        try p.byte(0x41);
        try p.sleb(mod.data_offset);
        try p.byte(0x0B);
        try p.uleb(mod.data.len);
        try p.bytes(mod.data);
        for (mod.passive) |data| {
            try p.byte(0x01);
            try p.uleb(data.len);
            try p.bytes(data);
        }
        try out.section(11, p.buf.items);
    }
    return out.buf.toOwnedSlice(a);
}

fn constInstr(o: *Out, t: Ty, bits: u64) !void {
    switch (t) {
        .i32 => {
            try o.byte(0x41);
            try o.sleb(get(i32, bits));
        },
        .i64 => {
            try o.byte(0x42);
            try o.sleb(get(i64, bits));
        },
        .f32 => {
            try o.byte(0x43);
            try o.bytes(&std.mem.toBytes(std.mem.nativeToLittle(u32, @truncate(bits))));
        },
        .f64 => {
            try o.byte(0x44);
            try o.bytes(&std.mem.toBytes(std.mem.nativeToLittle(u64, bits)));
        },
    }
}

const Enc = struct {
    o: *Out,
    mask: *const Mask,
    mod: *const Module,
    type_of: []const u32,
    /// Open labels, innermost last; `null` for structure the generator did
    /// not label (the depth check of a function's prologue).
    labels: std.ArrayList(?u32) = .empty,

    fn rel(e: *Enc, label: u32) !u64 {
        var i = e.labels.items.len;
        while (i > 0) {
            i -= 1;
            if (e.labels.items[i] == label) return e.labels.items.len - 1 - i;
        }
        return error.UnknownLabel;
    }

    fn push(e: *Enc, label: ?u32) !void {
        try e.labels.append(e.o.a, label);
    }

    fn pop(e: *Enc) !void {
        _ = e.labels.pop();
        try e.o.byte(0x0B);
    }

    fn op(e: *Enc, o: Op) !void {
        const info = ops[o];
        if (info.fc) {
            try e.o.byte(0xFC);
            try e.o.uleb(info.code);
        } else try e.o.byte(info.code);
    }

    fn i32c(e: *Enc, v: i32) !void {
        try e.o.byte(0x41);
        try e.o.sleb(v);
    }

    fn localGet(e: *Enc, l: u32) !void {
        try e.o.byte(0x20);
        try e.o.uleb(l);
    }

    fn func(e: *Enc, f: *const Func) !void {
        // Locals after the parameters, in runs of one type.
        const decl = f.locals[f.params.len..];
        var runs: usize = 0;
        var i: usize = 0;
        while (i < decl.len) : (runs += 1) {
            const t = decl[i];
            while (i < decl.len and decl[i] == t) i += 1;
        }
        try e.o.uleb(runs);
        i = 0;
        while (i < decl.len) {
            const t = decl[i];
            var n: usize = 0;
            while (i < decl.len and decl[i] == t) : (i += 1) n += 1;
            try e.o.uleb(n);
            try e.o.byte(@intFromEnum(t));
        }
        try e.push(f.label);
        if (!f.is_start) {
            // if (depth <= 0) return default
            try e.localGet(0);
            try e.i32c(0);
            try e.o.byte(0x4C);
            try e.o.bytes(&.{ 0x04, 0x40 });
            try e.push(null);
            if (f.result) |r| try constInstr(e.o, r, f.default);
            try e.o.byte(0x0F);
            try e.pop();
        }
        try e.body(f.body);
        if (f.value) |v| try e.expr(v);
        try e.pop();
    }

    fn body(e: *Enc, list: []const Stmt) anyerror!void {
        for (list) |*s| {
            if (e.mask.stmt[s.id]) continue;
            try e.stmt(s);
        }
    }

    fn blockType(e: *Enc, t: ?Ty) !void {
        try e.o.byte(if (t) |x| @intFromEnum(x) else 0x40);
    }

    fn memarg(e: *Enc, align_: u32, offset: u32) !void {
        try e.o.uleb(align_);
        try e.o.uleb(offset);
    }

    fn stmt(e: *Enc, s: *const Stmt) anyerror!void {
        const o = e.o;
        switch (s.node) {
            .local_set => |x| {
                try e.expr(x.value);
                try o.byte(0x21);
                try o.uleb(x.local);
            },
            .global_set => |x| {
                try e.expr(x.value);
                try o.byte(0x24);
                try o.uleb(x.global);
            },
            .store => |x| {
                try e.expr(x.addr);
                try e.expr(x.value);
                try o.byte(stores[x.op].code);
                try e.memarg(x.align_, x.offset);
            },
            .drop => |x| {
                try e.expr(x);
                try o.byte(0x1A);
            },
            .block => |x| {
                try o.bytes(&.{ 0x02, 0x40 });
                try e.push(x.label);
                try e.body(x.body);
                try e.pop();
            },
            .loop => |x| {
                try e.i32c(@intCast(x.trips));
                try o.byte(0x21);
                try o.uleb(x.counter);
                try o.bytes(&.{ 0x03, 0x40 });
                try e.push(x.label);
                if (!x.bottom) {
                    try e.localGet(x.counter);
                    try e.i32c(1);
                    try o.byte(0x6B);
                    try o.byte(0x21);
                    try o.uleb(x.counter);
                }
                try e.body(x.body);
                try e.localGet(x.counter);
                if (x.bottom) {
                    try e.i32c(-1);
                    try o.bytes(&.{ 0x6A, 0x22 });
                    try o.uleb(x.counter);
                } else {
                    try e.i32c(0);
                    try o.byte(0x4A);
                }
                try o.byte(0x0D);
                try o.uleb(0);
                try e.pop();
            },
            .for_ => |x| {
                try e.i32c(x.start);
                try o.byte(0x21);
                try o.uleb(x.iv);
                try o.bytes(&.{ 0x02, 0x40 });
                try e.push(x.exit);
                try o.bytes(&.{ 0x03, 0x40 });
                try e.push(x.label);
                if (!x.bottom) {
                    try e.localGet(x.iv);
                    try e.i32c(x.end);
                    try e.op(x.cmp);
                    try o.byte(0x45);
                    try o.byte(0x0D);
                    try o.uleb(1);
                }
                try e.body(x.body);
                try e.localGet(x.iv);
                try e.i32c(x.step);
                try o.byte(0x6A);
                try o.byte(0x21);
                try o.uleb(x.iv);
                if (x.bottom) {
                    try e.localGet(x.iv);
                    try e.i32c(x.end);
                    try e.op(x.cmp);
                    try o.byte(0x0D);
                    try o.uleb(0);
                } else {
                    try o.byte(0x0C);
                    try o.uleb(0);
                }
                try e.pop();
                try e.pop();
            },
            .if_ => |x| {
                try e.expr(x.cond);
                try o.bytes(&.{ 0x04, 0x40 });
                try e.push(x.label);
                try e.body(x.then_body);
                if (x.else_body.len != 0) {
                    try o.byte(0x05);
                    try e.body(x.else_body);
                }
                try e.pop();
            },
            .br => |l| {
                try o.byte(0x0C);
                try o.uleb(try e.rel(l));
            },
            .br_if => |x| {
                try e.expr(x.cond);
                try o.byte(0x0D);
                try o.uleb(try e.rel(x.label));
            },
            .br_table => |x| {
                if (x.value) |v| try e.expr(v);
                try e.expr(x.index);
                try o.byte(0x0E);
                try o.uleb(x.labels.len);
                for (x.labels) |l| try o.uleb(try e.rel(l));
                try o.uleb(try e.rel(x.default));
            },
            .continue_ => |x| {
                try e.expr(x.cond);
                try o.bytes(&.{ 0x45, 0x45 });
                try e.localGet(x.counter);
                try e.i32c(0);
                try o.byte(0x4A);
                try o.byte(0x71);
                try o.byte(0x0D);
                try o.uleb(try e.rel(x.label));
            },
            .return_ => |v| {
                if (v) |x| try e.expr(x);
                try o.byte(0x0F);
            },
            .call => |x| {
                for (x.args) |arg| try e.expr(arg);
                try o.byte(0x10);
                try o.uleb(x.func);
            },
            .fill => |x| {
                try e.expr(x.dst);
                try e.expr(x.val);
                try e.expr(x.len);
                try o.bytes(&.{ 0xFC, 0x0B, 0x00 });
            },
            .copy => |x| {
                try e.expr(x.dst);
                try e.expr(x.src);
                try e.expr(x.len);
                try o.bytes(&.{ 0xFC, 0x0A, 0x00, 0x00 });
            },
            .memory_init => |x| {
                try e.expr(x.dst);
                try e.expr(x.src);
                try e.expr(x.len);
                try o.bytes(&.{ 0xFC, 0x08 });
                try o.uleb(x.segment);
                try o.byte(0x00);
            },
            .data_drop => |i| {
                try o.bytes(&.{ 0xFC, 0x09 });
                try o.uleb(i);
            },
            .unreachable_ => try o.byte(0x00),
        }
    }

    fn expr(e: *Enc, x: *const Expr) anyerror!void {
        const o = e.o;
        if (e.mask.expr[x.id]) return constInstr(o, x.ty, 0);
        switch (x.node) {
            .konst => |k| try constInstr(o, x.ty, k),
            .local_get => |l| try e.localGet(l),
            .global_get => |g| {
                try o.byte(0x23);
                try o.uleb(g);
            },
            .op => |n| {
                try e.expr(n.a);
                if (n.b) |b| try e.expr(b);
                try e.op(n.op);
            },
            .select => |n| {
                try e.expr(n.a);
                try e.expr(n.b);
                try e.expr(n.c);
                try o.byte(0x1B);
            },
            .load => |n| {
                try e.expr(n.addr);
                try o.byte(loads[n.op].code);
                try e.memarg(n.align_, n.offset);
            },
            .local_tee => |n| {
                try e.expr(n.value);
                try o.byte(0x22);
                try o.uleb(n.local);
            },
            .call => |n| {
                for (n.args) |arg| try e.expr(arg);
                try o.byte(0x10);
                try o.uleb(n.func);
            },
            .call_indirect => |n| {
                for (n.args) |arg| try e.expr(arg);
                try e.expr(n.index);
                try o.byte(0x11);
                try o.uleb(e.type_of[n.signature]);
                try o.byte(0x00);
            },
            .block => |n| {
                try o.byte(0x02);
                try e.blockType(x.ty);
                try e.push(n.label);
                try e.body(n.body);
                try e.expr(n.value);
                try e.pop();
            },
            .if_ => |n| {
                try e.expr(n.cond);
                try o.byte(0x04);
                try e.blockType(x.ty);
                try e.push(n.label);
                try e.body(n.then_body);
                try e.expr(n.then_value);
                try o.byte(0x05);
                try e.body(n.else_body);
                try e.expr(n.else_value);
                try e.pop();
            },
            .br_if => |n| {
                try e.expr(n.value);
                try e.expr(n.cond);
                try o.byte(0x0D);
                try o.uleb(try e.rel(n.label));
            },
            .memory_size => try o.bytes(&.{ 0x3F, 0x00 }),
            .memory_grow => |n| {
                try e.expr(n);
                try o.bytes(&.{ 0x40, 0x00 });
            },
            .div => |n| {
                // a [tee ta] b tee tb; select(tb, 1, !bad); op
                const wide = x.ty == .i64;
                try e.expr(n.a);
                const div_s = ops[n.op].guard == .div_s;
                if (div_s) {
                    try o.byte(0x22);
                    try o.uleb(n.ta);
                }
                try e.expr(n.b);
                try o.byte(0x22);
                try o.uleb(n.tb);
                try constInstr(o, x.ty, 1);
                try e.localGet(n.tb);
                try o.byte(if (wide) 0x50 else 0x45); // eqz
                if (div_s) {
                    // | (tb == -1 & ta == MIN)
                    try e.localGet(n.tb);
                    try constInstr(o, x.ty, if (wide) put(@as(i64, -1)) else put(@as(i32, -1)));
                    try o.byte(if (wide) 0x51 else 0x46);
                    try e.localGet(n.ta);
                    try constInstr(o, x.ty, if (wide) put(@as(i64, std.math.minInt(i64))) else put(@as(i32, std.math.minInt(i32))));
                    try o.byte(if (wide) 0x51 else 0x46);
                    try o.byte(0x71);
                    try o.byte(0x72);
                }
                try o.byte(0x45);
                try o.byte(0x1B);
                try e.op(n.op);
            },
            .trunc => |n| {
                // a tee t; select(t, 0, t > lo & t < hi); op
                const info = ops[n.op];
                const b = truncBounds(info);
                const f = info.a;
                try e.expr(n.a);
                try o.byte(0x22);
                try o.uleb(n.t);
                try constInstr(o, f, 0);
                try e.localGet(n.t);
                try constInstr(o, f, floatBits(f, b.lo));
                try o.byte(if (f == .f32) 0x5E else 0x64); // gt
                try e.localGet(n.t);
                try constInstr(o, f, floatBits(f, b.hi));
                try o.byte(if (f == .f32) 0x5D else 0x63); // lt
                try o.byte(0x71);
                try o.byte(0x1B);
                try e.op(n.op);
            },
            .canon => |n| {
                // a tee t; select(t, nan, t == t)
                try e.expr(n.a);
                try o.byte(0x22);
                try o.uleb(n.t);
                try constInstr(o, x.ty, canonicalNan(x.ty));
                try e.localGet(n.t);
                try e.localGet(n.t);
                try o.byte(if (x.ty == .f32) 0x5B else 0x61); // eq
                try o.byte(0x1B);
            },
        }
    }
};

// ----------------------------------------------------------------------
//  Printer
// ----------------------------------------------------------------------

/// A WAT-like rendering. The guards and loop shapes the generator uses are
/// printed as pseudo-instructions (`guard.div`, `loop.down`, `for`); the
/// module's bytes, printed with it, are exact.
pub fn print(w: *std.Io.Writer, mod: *const Module, mask: *const Mask) !void {
    var p: Printer = .{ .w = w, .mask = mask };
    try w.print("(module\n  (memory 1 {d})\n", .{mod.max_pages});
    for (mod.globals, 0..) |gl, i| {
        try w.print("  (global $g{d} ", .{i});
        if (gl.exported) try w.print("(export \"g{d}\") ", .{i});
        if (gl.mutable) try w.print("(mut {t}) ", .{gl.ty}) else try w.print("{t} ", .{gl.ty});
        try p.konst(gl.ty, gl.init);
        try w.writeAll(")\n");
    }
    try w.print("  (data (i32.const {d}) \"", .{mod.data_offset});
    for (mod.data) |b| try w.print("\\{x:0>2}", .{b});
    try w.writeAll("\")\n");
    for (mod.passive) |data| {
        try w.writeAll("  (data \"");
        for (data) |b| try w.print("\\{x:0>2}", .{b});
        try w.writeAll("\")\n");
    }
    if (mod.elements.len != 0) {
        try w.print("  (table {d} funcref)\n  (elem (i32.const 0)", .{mod.elements.len + 1});
        for (mod.elements) |func| try w.print(" $f{d}", .{func});
        try w.writeAll(")\n");
    }
    for (mod.funcs, 0..) |*f, i| {
        try w.print("  (func $f{d}", .{i});
        if (f.is_start) try w.writeAll(" (export \"_start\")");
        for (f.params) |t| try w.print(" (param {t})", .{t});
        if (f.result) |r| try w.print(" (result {t})", .{r});
        try w.print(" ;; label $L{d}\n", .{f.label});
        if (f.locals.len > f.params.len) {
            try w.writeAll("    (local");
            for (f.locals[f.params.len..]) |t| try w.print(" {t}", .{t});
            try w.writeAll(")\n");
        }
        if (!f.is_start) {
            try w.writeAll("    (if (i32.le_s (local.get 0) (i32.const 0)) (then (return ");
            if (f.result) |r| try p.konst(r, f.default);
            try w.writeAll(")))\n");
        }
        try p.body(f.body, 2);
        if (f.value) |v| {
            try p.indent(2);
            try p.expr(v);
            try w.writeAll("\n");
        }
        try w.writeAll("  )\n");
    }
    try w.writeAll(")\n");
}

const Printer = struct {
    w: *std.Io.Writer,
    mask: *const Mask,

    fn indent(p: *Printer, n: usize) !void {
        for (0..n) |_| try p.w.writeAll("  ");
    }

    fn konst(p: *Printer, t: Ty, bits: u64) !void {
        switch (t) {
            .i32 => try p.w.print("(i32.const {d})", .{get(i32, bits)}),
            .i64 => try p.w.print("(i64.const {d})", .{get(i64, bits)}),
            .f32 => try p.w.print("(f32.const {e} (;0x{x:0>8};))", .{ get(f32, bits), @as(u32, @truncate(bits)) }),
            .f64 => try p.w.print("(f64.const {e} (;0x{x:0>16};))", .{ get(f64, bits), bits }),
        }
    }

    fn body(p: *Printer, list: []const Stmt, depth: usize) anyerror!void {
        for (list) |*s| {
            if (p.mask.stmt[s.id]) continue;
            try p.indent(depth);
            try p.stmt(s, depth);
            try p.w.writeAll("\n");
        }
    }

    fn stmt(p: *Printer, s: *const Stmt, d: usize) anyerror!void {
        const w = p.w;
        switch (s.node) {
            .local_set => |x| {
                try w.print("(local.set {d} ", .{x.local});
                try p.expr(x.value);
                try w.writeAll(")");
            },
            .global_set => |x| {
                try w.print("(global.set $g{d} ", .{x.global});
                try p.expr(x.value);
                try w.writeAll(")");
            },
            .store => |x| {
                try w.print("({s} offset={d} align={d} ", .{ stores[x.op].wat, x.offset, @as(u32, 1) << @intCast(x.align_) });
                try p.expr(x.addr);
                try w.writeAll(" ");
                try p.expr(x.value);
                try w.writeAll(")");
            },
            .drop => |x| {
                try w.writeAll("(drop ");
                try p.expr(x);
                try w.writeAll(")");
            },
            .block => |x| {
                try w.print("(block $L{d}\n", .{x.label});
                try p.body(x.body, d + 1);
                try p.indent(d);
                try w.writeAll(")");
            },
            .loop => |x| {
                try w.print("(loop.down $L{d} counter={d} trips={d} bottom={}\n", .{ x.label, x.counter, x.trips, x.bottom });
                try p.body(x.body, d + 1);
                try p.indent(d);
                try w.writeAll(")");
            },
            .for_ => |x| {
                try w.print("(for $L{d} (exit $L{d}) iv={d} from={d} {s} {d} step={d} {s}\n", .{ x.label, x.exit, x.iv, x.start, ops[x.cmp].wat, x.end, x.step, if (x.bottom) "bottom-tested" else "top-tested" });
                try p.body(x.body, d + 1);
                try p.indent(d);
                try w.writeAll(")");
            },
            .if_ => |x| {
                try w.print("(if $L{d} ", .{x.label});
                try p.expr(x.cond);
                try w.writeAll("\n");
                try p.indent(d + 1);
                try w.writeAll("(then\n");
                try p.body(x.then_body, d + 2);
                try p.indent(d + 1);
                try w.writeAll(")");
                if (x.else_body.len != 0) {
                    try w.writeAll("\n");
                    try p.indent(d + 1);
                    try w.writeAll("(else\n");
                    try p.body(x.else_body, d + 2);
                    try p.indent(d + 1);
                    try w.writeAll(")");
                }
                try w.writeAll(")");
            },
            .br => |l| try w.print("(br $L{d})", .{l}),
            .br_if => |x| {
                try w.print("(br_if $L{d} ", .{x.label});
                try p.expr(x.cond);
                try w.writeAll(")");
            },
            .br_table => |x| {
                try w.writeAll("(br_table");
                for (x.labels) |l| try w.print(" $L{d}", .{l});
                try w.print(" $L{d} ", .{x.default});
                if (x.value) |v| {
                    try p.expr(v);
                    try w.writeAll(" ");
                }
                try p.expr(x.index);
                try w.writeAll(")");
            },
            .continue_ => |x| {
                try w.print("(continue $L{d} if counter {d} > 0 and ", .{ x.label, x.counter });
                try p.expr(x.cond);
                try w.writeAll(")");
            },
            .return_ => |v| {
                try w.writeAll("(return");
                if (v) |x| {
                    try w.writeAll(" ");
                    try p.expr(x);
                }
                try w.writeAll(")");
            },
            .data_drop => |i| try w.print("(data.drop {d})", .{i}),
            .unreachable_ => try w.writeAll("(unreachable)"),
            .memory_init => |x| {
                try w.print("(memory.init {d} ", .{x.segment});
                try p.expr(x.dst);
                try w.writeAll(" ");
                try p.expr(x.src);
                try w.writeAll(" ");
                try p.expr(x.len);
                try w.writeAll(")");
            },
            .call => |x| try p.call(x.func, x.args),
            .fill => |x| {
                try w.writeAll("(memory.fill ");
                try p.expr(x.dst);
                try w.writeAll(" ");
                try p.expr(x.val);
                try w.writeAll(" ");
                try p.expr(x.len);
                try w.writeAll(")");
            },
            .copy => |x| {
                try w.writeAll("(memory.copy ");
                try p.expr(x.dst);
                try w.writeAll(" ");
                try p.expr(x.src);
                try w.writeAll(" ");
                try p.expr(x.len);
                try w.writeAll(")");
            },
        }
    }

    fn call(p: *Printer, f: u32, args: []const *Expr) !void {
        try p.w.print("(call $f{d}", .{f});
        for (args) |arg| {
            try p.w.writeAll(" ");
            try p.expr(arg);
        }
        try p.w.writeAll(")");
    }

    fn expr(p: *Printer, x: *const Expr) anyerror!void {
        const w = p.w;
        if (p.mask.expr[x.id]) return p.konst(x.ty, 0);
        switch (x.node) {
            .konst => |k| try p.konst(x.ty, k),
            .local_get => |l| try w.print("(local.get {d})", .{l}),
            .global_get => |g| try w.print("(global.get $g{d})", .{g}),
            .op => |n| {
                try w.print("({s} ", .{ops[n.op].wat});
                try p.expr(n.a);
                if (n.b) |b| {
                    try w.writeAll(" ");
                    try p.expr(b);
                }
                try w.writeAll(")");
            },
            .select => |n| {
                try w.writeAll("(select ");
                try p.expr(n.a);
                try w.writeAll(" ");
                try p.expr(n.b);
                try w.writeAll(" ");
                try p.expr(n.c);
                try w.writeAll(")");
            },
            .load => |n| {
                try w.print("({s} offset={d} align={d} ", .{ loads[n.op].wat, n.offset, @as(u32, 1) << @intCast(n.align_) });
                try p.expr(n.addr);
                try w.writeAll(")");
            },
            .local_tee => |n| {
                try w.print("(local.tee {d} ", .{n.local});
                try p.expr(n.value);
                try w.writeAll(")");
            },
            .call_indirect => |n| {
                try w.print("(call_indirect (signature $f{d})", .{n.signature});
                for (n.args) |arg| {
                    try w.writeAll(" ");
                    try p.expr(arg);
                }
                try w.writeAll(" ");
                try p.expr(n.index);
                try w.writeAll(")");
            },
            .call => |n| try p.call(n.func, n.args),
            .block => |n| {
                try w.print("(block $L{d} (result {t}) (; ", .{ n.label, x.ty });
                for (n.body) |*s| if (!p.mask.stmt[s.id]) {
                    try p.stmt(s, 0);
                    try w.writeAll(" ");
                };
                try w.writeAll(";) ");
                try p.expr(n.value);
                try w.writeAll(")");
            },
            .if_ => |n| {
                try w.print("(if $L{d} (result {t}) ", .{ n.label, x.ty });
                try p.expr(n.cond);
                try w.writeAll(" (then (; ");
                for (n.then_body) |*s| if (!p.mask.stmt[s.id]) {
                    try p.stmt(s, 0);
                    try w.writeAll(" ");
                };
                try w.writeAll(";) ");
                try p.expr(n.then_value);
                try w.writeAll(") (else (; ");
                for (n.else_body) |*s| if (!p.mask.stmt[s.id]) {
                    try p.stmt(s, 0);
                    try w.writeAll(" ");
                };
                try w.writeAll(";) ");
                try p.expr(n.else_value);
                try w.writeAll("))");
            },
            .br_if => |n| {
                try w.print("(br_if $L{d} ", .{n.label});
                try p.expr(n.value);
                try w.writeAll(" ");
                try p.expr(n.cond);
                try w.writeAll(")");
            },
            .memory_size => try w.writeAll("(memory.size)"),
            .memory_grow => |n| {
                try w.writeAll("(memory.grow ");
                try p.expr(n);
                try w.writeAll(")");
            },
            .div => |n| {
                try w.print("(guard.div {s} ", .{ops[n.op].wat});
                try p.expr(n.a);
                try w.writeAll(" ");
                try p.expr(n.b);
                try w.writeAll(")");
            },
            .trunc => |n| {
                try w.print("(guard.trunc {s} ", .{ops[n.op].wat});
                try p.expr(n.a);
                try w.writeAll(")");
            },
            .canon => |n| {
                try w.writeAll("(canon.nan ");
                try p.expr(n.a);
                try w.writeAll(")");
            },
        }
    }
};

test "operator table matches the opcode map" {
    try std.testing.expectEqualStrings("i32.rotr", ops[opIndex("i32.rotr")].wat);
    try std.testing.expectEqual(@as(u8, 0x78), ops[opIndex("i32.rotr")].code);
    try std.testing.expectEqual(@as(u8, 0x8A), ops[opIndex("i64.rotr")].code);
    try std.testing.expectEqual(@as(u8, 0xA6), ops[opIndex("f64.copysign")].code);
    try std.testing.expectEqual(@as(u8, 0xBF), ops[opIndex("f64.reinterpret_i64")].code);
    try std.testing.expectEqual(@as(u8, 0xC4), ops[opIndex("i64.extend32_s")].code);
    try std.testing.expectEqual(Ty.i64, ops[opIndex("i64.extend32_s")].a);
    try std.testing.expectEqual(Ty.f32, ops[opIndex("i64.trunc_sat_f32_u")].a);
    try std.testing.expectEqual(@as(u8, 7), ops[opIndex("i64.trunc_sat_f64_u")].code);
}
