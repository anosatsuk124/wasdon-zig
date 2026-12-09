//! SDK signatures and operand effects used by the assembly optimizer.
const std = @import("std");
const nodes = @import("nodes.zig");

const eq = std.mem.eql;
fn one(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (eq(u8, name, n)) return true;
    return false;
}

const numbers = &.{ "SystemInt32", "SystemUInt32", "SystemInt64", "SystemUInt64", "SystemSingle", "SystemDouble", "SystemBoolean", "SystemByte", "SystemInt16", "SystemUInt16" };
const floats = &.{ "SystemSingle", "SystemDouble" };

pub const Effect = enum { unknown, pure, checked, guard, div_rem, read, get, set, write_array, block_copy };

pub const IntOp = enum {
    add,
    sub,
    mul,
    and_,
    or_,
    xor,
    shl,
    shr,
    eq_,
    ne,
    lt,
    le,
    gt,
    ge,

    fn of(s: *const nodes.Signature) ?IntOp {
        const t = s.type_name;
        if (!one(t, &.{ "SystemInt32", "SystemUInt32" }) or s.args_len != 2 or !eq(u8, s.args()[0].type_name, t)) return null;
        const ops = std.StaticStringMap(IntOp).initComptime(.{
            .{ "op_Addition", .add },    .{ "op_Subtraction", .sub },       .{ "op_Multiplication", .mul },
            .{ "op_LogicalAnd", .and_ }, .{ "op_LogicalOr", .or_ },         .{ "op_LogicalXor", .xor },
            .{ "op_LeftShift", .shl },   .{ "op_RightShift", .shr },        .{ "op_Equality", .eq_ },
            .{ "op_Inequality", .ne },   .{ "op_LessThan", .lt },           .{ "op_LessThanOrEqual", .le },
            .{ "op_GreaterThan", .gt },  .{ "op_GreaterThanOrEqual", .ge },
        });
        const op = ops.get(s.method) orelse return null;
        if (!eq(u8, s.args()[1].type_name, if (op == .shl or op == .shr) "SystemInt32" else t) or
            !eq(u8, s.ret, if (op.comparison()) "SystemBoolean" else t)) return null;
        return op;
    }

    pub fn comparison(op: IntOp) bool {
        return @intFromEnum(op) >= @intFromEnum(IntOp.eq_);
    }

    pub fn eval(op: IntOp, a: u32, b: u32, signed: bool) u32 {
        const x: i32 = @bitCast(a);
        const y: i32 = @bitCast(b);
        const n: u5 = @truncate(b);
        return switch (op) {
            .add => a +% b,
            .sub => a -% b,
            .mul => a *% b,
            .and_ => a & b,
            .or_ => a | b,
            .xor => a ^ b,
            .shl => a << n,
            .shr => if (signed) @bitCast(x >> n) else a >> n,
            .eq_ => @intFromBool(a == b),
            .ne => @intFromBool(a != b),
            .lt => @intFromBool(if (signed) x < y else a < b),
            .le => @intFromBool(if (signed) x <= y else a <= b),
            .gt => @intFromBool(if (signed) x > y else a > b),
            .ge => @intFromBool(if (signed) x >= y else a >= b),
        };
    }
};

pub const Family = enum {
    unknown,
    byte,
    i16_,
    u16_,
    i32_,
    u32_,
    i64_,
    u64_,
    f32_,
    f64_,
    boolean,
    object,

    pub fn of(t: []const u8) Family {
        const names = std.StaticStringMap(Family).initComptime(.{
            .{ "SystemByteArray", .byte },     .{ "SystemInt32Array", .i32_ },
            .{ "SystemInt16Array", .i16_ },    .{ "SystemUInt16Array", .u16_ },
            .{ "SystemUInt32Array", .u32_ },   .{ "SystemInt64Array", .i64_ },
            .{ "SystemUInt64Array", .u64_ },   .{ "SystemSingleArray", .f32_ },
            .{ "SystemDoubleArray", .f64_ },   .{ "SystemBooleanArray", .boolean },
            .{ "SystemObjectArray", .object },
        });
        return names.get(t) orelse .unknown;
    }
};

pub const Conversion = enum {
    widen,
    narrow,
    unsigned,
    signed,
    byte,
    from_byte,

    pub fn reverses(c: Conversion, first: Conversion) bool {
        return switch (c) {
            .narrow => first == .widen,
            .widen => first == .narrow,
            .unsigned => first == .signed,
            .from_byte => first == .byte,
            else => false,
        };
    }
};

pub const Reflexive = enum { none, true_, false_, identity, zero };
pub const EqKind = enum { none, eq, ne };

pub const Info = struct {
    argc: u8 = 255,
    reads: u32 = 0,
    writes: u32 = 0,
    types: [nodes.Signature.max_args + 2][]const u8 = undefined,
    effect: Effect = .unknown,
    family: Family = .unknown,
    shift64_left: bool = false,
    commutes: bool = false,
    inverse: ?[]const u8 = null,
    reflects_heap: bool = false,
    int_op: ?IntOp = null,
    reflexive: Reflexive = .none,
    eq_kind: EqKind = .none,
    conversion: ?Conversion = null,
    converts_u32: bool = false,
    bool_to_int: bool = false,
    allocates: bool = false,
    from_base64: bool = false,
    clear: bool = false,
    width: u8 = 0,

    pub fn init(name: []const u8) Info {
        const sig = nodes.parseSignature(name) orelse return .{};
        var ports = nodes.ports(name) orelse return .{};
        var info: Info = .{ .argc = 0, .reflects_heap = one(sig.method, &.{ "GetProgramVariable", "SetProgramVariable", "GetProgramVariableType", "GetProgramVariableNames" }) };
        while (ports.next()) |p| {
            if (info.argc == info.types.len) return .{};
            const mask = bit(info.argc);
            info.types[info.argc] = p.type;
            if (p.direction != .out) info.reads |= mask;
            if (p.direction != .in) info.writes |= mask;
            info.argc += 1;
        }
        info.effect = classify(&sig, &info);
        info.int_op = IntOp.of(&sig);
        if (info.effect == .pure and sig.receiver == null and sig.args_len == 2 and
            eq(u8, sig.args()[0].type_name, sig.args()[1].type_name) and
            one(sig.args()[0].type_name, numbers) and !one(sig.args()[0].type_name, floats))
        {
            const op_ty = sig.args()[0].type_name;
            if (eq(u8, sig.type_name, op_ty)) {
                if (eq(u8, sig.ret, "SystemBoolean")) {
                    if (eq(u8, sig.method, "op_Equality")) {
                        info.reflexive = .true_;
                        info.eq_kind = .eq;
                    } else if (eq(u8, sig.method, "op_Inequality")) {
                        info.reflexive = .false_;
                        info.eq_kind = .ne;
                    } else if (one(sig.method, &.{ "op_LessThanOrEqual", "op_GreaterThanOrEqual" })) {
                        info.reflexive = .true_;
                    } else if (one(sig.method, &.{ "op_LessThan", "op_GreaterThan" })) {
                        info.reflexive = .false_;
                    }
                } else if (eq(u8, sig.ret, op_ty) and one(sig.method, &.{ "op_LogicalAnd", "op_LogicalOr" })) {
                    info.reflexive = .identity;
                } else if (one(sig.ret, &.{ "SystemInt32", "SystemUInt32" }) and one(sig.method, &.{ "op_Subtraction", "op_LogicalXor" })) {
                    info.reflexive = .zero;
                }
            } else if (eq(u8, sig.type_name, "SystemMath") and eq(u8, sig.ret, op_ty) and one(sig.method, &.{ "Min", "Max" })) {
                info.reflexive = .identity;
            }
        }
        info.conversion = std.StaticStringMap(Conversion).initComptime(.{
            .{ "SystemConvert.__ToInt64__SystemInt32__SystemInt64", .widen },
            .{ "SystemConvert.__ToInt32__SystemInt64__SystemInt32", .narrow },
            .{ "SystemConvert.__ToUInt32__SystemInt32__SystemUInt32", .unsigned },
            .{ "SystemConvert.__ToInt32__SystemUInt32__SystemInt32", .signed },
            .{ "SystemConvert.__ToByte__SystemInt32__SystemByte", .byte },
            .{ "SystemConvert.__ToInt32__SystemByte__SystemInt32", .from_byte },
        }).get(name);
        info.converts_u32 = eq(u8, name, "SystemConvert.__ToUInt32__SystemInt32__SystemUInt32");
        info.shift64_left = eq(u8, name, "SystemInt64.__op_LeftShift__SystemInt64_SystemInt32__SystemInt64");
        info.bool_to_int = eq(u8, name, "SystemConvert.__ToInt32__SystemBoolean__SystemInt32");
        info.clear = eq(u8, name, "SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid");
        info.allocates = eq(u8, sig.method, "ctor") and Family.of(sig.ret) != .unknown and eq(u8, sig.ret, sig.type_name) and sig.args_len == 1 and eq(u8, sig.args()[0].type_name, "SystemInt32");
        info.from_base64 = eq(u8, name, "SystemConvert.__FromBase64String__SystemString__SystemByteArray");
        if (info.effect == .read or info.effect == .get or info.effect == .set) {
            const t = info.types[info.argc - 1];
            info.width = if (one(t, &.{ "SystemByte", "SystemBoolean" })) 1 else if (one(t, &.{ "SystemUInt16", "SystemInt16" })) 2 else if (one(t, &.{ "SystemInt32", "SystemUInt32", "SystemSingle" })) 4 else if (one(t, &.{ "SystemInt64", "SystemUInt64", "SystemDouble" })) 8 else 0;
        }
        if (info.effect != .unknown) {
            const writers: u32 = switch (info.effect) {
                .set, .write_array, .block_copy => 0,
                .div_rem => bit(2) | bit(3),
                else => if (info.argc > 0) bit(info.argc - 1) else return .{},
            };
            const ref_inputs: u32 = if (info.effect == .div_rem) bit(2) else 0;
            if (info.writes != writers or (info.writes & info.reads) != ref_inputs) info.effect = .unknown;
        }
        return info;
    }
};

pub fn bit(i: usize) u32 {
    return @as(u32, 1) << @intCast(i);
}

fn inverse(name: []const u8) ?[]const u8 {
    inline for (numbers) |t| {
        inline for (.{ .{ "Equality", "Inequality" }, .{ "LessThan", "GreaterThanOrEqual" }, .{ "GreaterThan", "LessThanOrEqual" } }, 0..) |pair, k| {
            if (comptime k != 0 and one(t, floats)) continue;
            const a = t ++ ".__op_" ++ pair[0] ++ "__" ++ t ++ "_" ++ t ++ "__SystemBoolean";
            const b = t ++ ".__op_" ++ pair[1] ++ "__" ++ t ++ "_" ++ t ++ "__SystemBoolean";
            if (eq(u8, name, a)) return if (nodes.exists(b)) b else null;
            if (eq(u8, name, b)) return if (nodes.exists(a)) a else null;
        }
    }
    return null;
}

fn classify(s: *const nodes.Signature, info: *Info) Effect {
    const m = s.method;
    const t = s.type_name;
    if (one(t, numbers) and s.receiver == null and s.args_len <= 2 and s.args_len > 0 and one(s.ret, numbers)) {
        for (s.args()) |arg| if (!one(arg.type_name, numbers)) return .unknown;
        if (eq(u8, m, "op_Division") and one(t, &.{ "SystemUInt32", "SystemUInt64" })) return .guard;
        if (one(m, &.{ "op_Addition", "op_Subtraction", "op_Multiplication", "op_LogicalAnd", "op_LogicalOr", "op_LogicalXor", "op_LeftShift", "op_RightShift", "op_UnaryMinus", "op_UnaryNegation", "op_Equality", "op_Inequality", "op_LessThan", "op_LessThanOrEqual", "op_GreaterThan", "op_GreaterThanOrEqual" })) {
            // A NaN payload can distinguish the operand order of floating arithmetic.
            info.commutes = one(m, &.{ "op_Equality", "op_Inequality" }) or
                (!one(t, floats) and one(m, &.{ "op_Addition", "op_Multiplication", "op_LogicalAnd", "op_LogicalOr", "op_LogicalXor" }));
            info.inverse = inverse(s.raw);
            return .pure;
        }
    }
    if (eq(u8, t, "SystemMath") or eq(u8, t, "UnityEngineMathf")) {
        if (eq(u8, s.raw, "SystemMath.__BigMul__SystemInt32_SystemInt32__SystemInt64")) {
            info.commutes = true;
            return .pure;
        }
        if (one(s.raw, &.{
            "SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32",
            "SystemMath.__DivRem__SystemInt64_SystemInt64_SystemInt64Ref__SystemInt64",
        })) return .div_rem;
        if (s.args_len == 1 and one(s.args()[0].type_name, floats) and eq(u8, s.ret, s.args()[0].type_name) and
            (if (eq(u8, t, "SystemMath")) one(m, &.{ "Abs", "Sqrt", "Ceiling", "Floor", "Truncate", "Round" }) else one(m, &.{ "Sqrt", "Ceil", "Floor", "Round" }))) return .pure;
        if (eq(u8, t, "SystemMath") and one(m, &.{ "Min", "Max" }) and s.args_len == 2 and one(s.ret, numbers) and
            eq(u8, s.ret, s.args()[0].type_name) and eq(u8, s.ret, s.args()[1].type_name))
        {
            info.commutes = !one(s.ret, floats);
            return .pure;
        }
    }
    if (eq(u8, t, "SystemBitConverter")) {
        if (one(m, &.{ "SingleToInt32Bits", "Int32BitsToSingle", "DoubleToInt64Bits", "Int64BitsToDouble" }) and s.args_len == 1) return .pure;
        if (one(m, &.{ "ToInt32", "ToInt64", "ToSingle", "ToDouble", "ToUInt16", "ToInt16", "ToUInt32", "ToUInt64", "ToBoolean" }) and s.args_len == 2 and
            eq(u8, s.args()[0].type_name, "SystemByteArray") and eq(u8, s.args()[1].type_name, "SystemInt32"))
        {
            info.family = .byte;
            return .read;
        }
    }
    if (eq(u8, t, "SystemConvert") and s.args_len == 1) {
        const src = s.args()[0].type_name;
        if ((eq(u8, m, "ToByte") and eq(u8, src, "SystemInt32")) or
            (eq(u8, m, "ToInt32") and eq(u8, src, "SystemInt64")) or
            (eq(u8, m, "ToUInt32") and eq(u8, src, "SystemInt32")) or
            (eq(u8, m, "ToUInt64") and eq(u8, src, "SystemInt64")) or
            (eq(u8, m, "ToInt32") and eq(u8, src, "SystemUInt32")) or
            (eq(u8, m, "ToInt64") and eq(u8, src, "SystemUInt64"))) return .guard;
        if ((eq(u8, m, "ToInt64") and one(src, &.{ "SystemInt32", "SystemByte", "SystemUInt16", "SystemInt16", "SystemUInt32" })) or
            (eq(u8, m, "ToInt32") and one(src, &.{ "SystemByte", "SystemUInt16", "SystemInt16", "SystemBoolean" })) or
            (eq(u8, m, "ToBoolean") and one(src, &.{ "SystemInt32", "SystemByte", "SystemInt16", "SystemUInt16" })) or
            (eq(u8, m, "ToDouble") and one(src, &.{ "SystemSingle", "SystemInt32", "SystemInt64" })) or
            (eq(u8, m, "ToSingle") and one(src, &.{ "SystemDouble", "SystemInt32", "SystemInt64" })) or
            (eq(u8, m, "ToUInt64") and one(src, &.{ "SystemUInt32", "SystemUInt64", "SystemUInt16", "SystemByte" })) or
            (eq(u8, m, "ToUInt32") and one(src, &.{ "SystemUInt32", "SystemUInt16", "SystemByte" }))) return .pure;
    }
    if (eq(u8, s.raw, "SystemBuffer.__BlockCopy__SystemArray_SystemInt32_SystemArray_SystemInt32_SystemInt32__SystemVoid")) return .block_copy;
    if (eq(u8, s.raw, "SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid")) return .write_array;
    info.family = Family.of(t);
    if (info.family != .unknown and s.receiver != null and s.args_len > 0 and eq(u8, s.args()[0].type_name, "SystemInt32")) {
        if (eq(u8, m, "Get") and s.args_len == 1 and eq(u8, s.ret, t[0 .. t.len - 5])) return .get;
        if (eq(u8, m, "Set") and s.args_len == 2 and eq(u8, s.args()[1].type_name, t[0 .. t.len - 5])) return .set;
    }
    if (std.mem.startsWith(u8, t, "System") and std.mem.endsWith(u8, t, "Array") and s.receiver != null and
        eq(u8, m, "Set") and s.args_len == 2 and eq(u8, s.args()[0].type_name, "SystemInt32") and
        eq(u8, s.args()[1].type_name, t[0 .. t.len - 5]) and eq(u8, s.ret, nodes.void_type)) return .write_array;
    return .unknown;
}

test "catalog distinguishes unsigned loads, widening, guards and reference writes" {
    inline for (.{ "SystemUInt32", "SystemUInt64" }) |t| {
        try std.testing.expectEqual(Effect.guard, Info.init(t ++ ".__op_Division__" ++ t ++ "_" ++ t ++ "__" ++ t).effect);
        try std.testing.expectEqual(Effect.pure, Info.init(t ++ ".__op_RightShift__" ++ t ++ "_SystemInt32__" ++ t).effect);
        const load = Info.init("SystemBitConverter.__To" ++ t["System".len..] ++ "__SystemByteArray_SystemInt32__" ++ t);
        try std.testing.expectEqual(Effect.read, load.effect);
        try std.testing.expectEqual(Family.byte, load.family);
        const get = Info.init(t ++ "Array.__Get__SystemInt32__" ++ t);
        const set = Info.init(t ++ "Array.__Set__SystemInt32_" ++ t ++ "__SystemVoid");
        try std.testing.expectEqual(Effect.get, get.effect);
        try std.testing.expectEqual(Effect.set, set.effect);
        try std.testing.expect(get.family != .unknown and get.family == set.family);
        try std.testing.expectEqual(Effect.pure, Info.init("SystemConvert.__To" ++ t["System".len..] ++ "__SystemByte__" ++ t).effect);
        try std.testing.expectEqual(Effect.pure, Info.init("SystemConvert.__To" ++ t["System".len..] ++ "__" ++ t ++ "__" ++ t).effect);
    }
    inline for (.{ "SystemInt32", "SystemUInt32", "SystemInt64", "SystemUInt64", "SystemByte", "SystemSingle", "SystemDouble" }) |t| {
        inline for (.{ "Min", "Max" }) |m| {
            try std.testing.expectEqual(Effect.pure, Info.init("SystemMath.__" ++ m ++ "__" ++ t ++ "_" ++ t ++ "__" ++ t).effect);
        }
    }
    try std.testing.expectEqual(Effect.pure, Info.init("SystemMath.__BigMul__SystemInt32_SystemInt32__SystemInt64").effect);
    inline for (.{ "Int32", "Int64" }) |t| {
        try std.testing.expectEqual(Effect.guard, Info.init("SystemConvert.__ToU" ++ t ++ "__System" ++ t ++ "__SystemU" ++ t).effect);
        try std.testing.expectEqual(Effect.guard, Info.init("SystemConvert.__To" ++ t ++ "__SystemU" ++ t ++ "__System" ++ t).effect);
        const div = Info.init("SystemMath.__DivRem__System" ++ t ++ "_System" ++ t ++ "_System" ++ t ++ "Ref__System" ++ t);
        try std.testing.expectEqual(Effect.div_rem, div.effect);
        try std.testing.expectEqual(bit(2) | bit(3), div.writes);
    }
}
