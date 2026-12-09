//! Reference tables and element segment instances, in Wasm index order.
const std = @import("std");
const wasm = @import("wasm");
const udon = @import("udon");
const tr = @import("translate.zig");
const T = tr.Translator;
const E = tr.Error;
const Sym = udon.asm_.Sym;
const Ref = wasm.types.RefType;
const Routine = T.Routine;
const array_limit = 0x7fefffff;

pub const copy = "SystemArray.__Copy__SystemArray_SystemInt32_SystemArray_SystemInt32_SystemInt32__SystemVoid";
const add = "SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32";
const sub = "SystemInt32.__op_Subtraction__SystemInt32_SystemInt32__SystemInt32";
const le = "SystemInt32.__op_LessThanOrEqual__SystemInt32_SystemInt32__SystemBoolean";
const lt = "SystemInt32.__op_LessThan__SystemInt32_SystemInt32__SystemBoolean";
pub const object_eq = "SystemObject.__op_Equality__SystemObject_SystemObject__SystemBoolean";

const ArrayOps = struct { array: []const u8, ctor: []const u8, get: []const u8, set: []const u8 };

fn signatures(comptime scalar: []const u8) ArrayOps {
    const a = scalar ++ "Array";
    return .{
        .array = a,
        .ctor = a ++ ".__ctor__SystemInt32__" ++ a,
        .get = a ++ ".__Get__SystemInt32__" ++ scalar,
        .set = a ++ ".__Set__SystemInt32_" ++ scalar ++ "__SystemVoid",
    };
}

pub fn ops(ty: Ref) ArrayOps {
    return switch (ty) {
        .funcref => signatures("SystemUInt32"),
        .exnref, .externref => signatures("SystemObject"),
    };
}

pub const Table = struct {
    ty: wasm.types.TableType,
    array: Sym,
    size: Sym,
    imported: bool,
    grow: ?Routine = null,
    fill: ?Routine = null,

    fn maximum(self: Table) i32 {
        return @intCast(@min(array_limit, self.ty.limits.max orelse array_limit));
    }
};

fn declare(t: *T, i: usize, ty: wasm.types.TableType, imported: bool) E!Table {
    if (ty.limits.min > (ty.limits.max orelse std.math.maxInt(u32)) or ty.limits.shared)
        return t.fail(error.Invalid, "invalid limits for table {d}", .{i});
    if (ty.limits.min > array_limit)
        return t.fail(error.Unsupported, "table {d} minimum exceeds the managed array limit", .{i});
    return .{
        .ty = ty,
        .imported = imported,
        .array = try t.a.declare(.{ .name = try t.name("__table_{d}", .{i}), .type_name = ops(ty.elem).array, .is_export = imported }),
        .size = try t.a.declare(.{ .name = try t.name("__table_{d}_size", .{i}), .type_name = "SystemInt32", .init = .{ .int32 = @intCast(ty.limits.min) } }),
    };
}

pub fn collect(t: *T) E!void {
    var all: std.ArrayList(Table) = .empty;
    for (t.mod.imports) |imp| if (imp.desc == .table) {
        try all.append(t.arena(), try declare(t, all.items.len, imp.desc.table, true));
    };
    for (t.mod.tables) |ty| try all.append(t.arena(), try declare(t, all.items.len, ty, false));
    t.tables_ = all.items;
    for (t.mod.exports) |exp| if (exp.desc == .table) {
        const table = try get(t, exp.desc.table);
        t.a.vars.items[table.array].is_export = true;
    };
    t.elem_arrays = try t.arena().alloc(?Sym, t.mod.elements.len);
    @memset(t.elem_arrays, null);
}

pub fn get(t: *T, index: u32) E!*Table {
    if (index >= t.tables_.len) return t.fail(error.Invalid, "unknown table {d}", .{index});
    return &t.tables_[index];
}

pub fn segment(t: *T, i: u32) E!Sym {
    if (i >= t.mod.elements.len) return t.fail(error.Invalid, "unknown element segment {d}", .{i});
    if (t.elem_arrays[i] == null) t.elem_arrays[i] = try t.a.declare(.{
        .name = try t.name("__elem_{d}", .{i}),
        .type_name = ops(t.mod.elements[i].ty).array,
    });
    return t.elem_arrays[i].?;
}

pub fn empty(t: *T, ty: Ref) E!Sym {
    const slot = t.empty_elems.getPtr(ty);
    if (slot.* == null) slot.* = try t.a.declare(.{ .name = try t.name("__empty_{t}", .{ty}), .type_name = ops(ty).array });
    return slot.*.?;
}

pub fn refValue(t: *T, ty: wasm.types.ValType, ins: wasm.Instruction) E!Sym {
    switch (ins) {
        .ref_func => |f| if (ty == .funcref) return t.funcRef(f),
        .ref_null => |r| if (ty == r.valType()) return t.constSym(ty, 0),
        .global_get => |g| if (g < t.globals.len and t.globals[g].ty == ty) return t.globals[g].sym,
        else => {},
    }
    return t.fail(error.Invalid, "expected a {t} constant expression", .{ty});
}

fn offsetValue(t: *T, expr: []const wasm.Instruction, wide: bool) E!Sym {
    if (expr.len == 1) switch (expr[0]) {
        .i32_const => |x| if (!wide) return t.constI32(x),
        .i64_const => |x| if (wide) return t.constI32(std.math.cast(u31, x) orelse return t.fail(error.Invalid, "table64 offset exceeds the managed array limit", .{})),
        .global_get => |g| if (g < t.globals.len and t.globals[g].ty == (if (wide) wasm.types.ValType.i64 else .i32)) {
            if (!wide) return t.globals[g].sym;
            const index = try t.rtVar("SystemInt32");
            try t.a.call("SystemConvert.__ToInt32__SystemInt64__SystemInt32", &.{ t.globals[g].sym, index });
            return index;
        },
        else => {},
    };
    return t.fail(error.Invalid, "element offset must match the table index type", .{});
}

fn populate(t: *T, index: usize, e: wasm.module.Element, dst: Sym, len: Sym, image: *?Sym) E!void {
    const sig = ops(e.ty);
    try t.a.call(sig.ctor, &.{ len, dst });
    // Pack static function vectors into a single image, irrespective of size.
    if (e.ty == .funcref and e.init.len >= 2 and e.init.len <= std.math.maxInt(i32) / 4) packed_image: {
        for (e.init) |ins| if (ins != .ref_func and (ins != .ref_null or ins.ref_null != .funcref)) break :packed_image;
        const labels = try t.arena().alloc(udon.asm_.Label, e.init.len);
        for (e.init, labels) |ins, *l| {
            if (ins == .ref_null) {
                l.* = try t.trapLabel();
                continue;
            }
            if (ins.ref_func >= t.funcs.len) return t.fail(error.Invalid, "invalid ref.func index {d}", .{ins.ref_func});
            l.* = t.funcs[ins.ref_func].trampoline;
        }
        const src = try t.a.declare(.{ .name = try t.name("__elem_image_{d}", .{index}), .type_name = "SystemString", .init = .{ .address_table = labels } });
        if (image.* == null) image.* = try t.rtVar("SystemByteArray");
        const bytes = image.*.?;
        const zero = try t.constI32(0);
        try t.a.call("SystemConvert.__FromBase64String__SystemString__SystemByteArray", &.{ src, bytes });
        try t.a.call(tr.block_copy, &.{ bytes, zero, dst, zero, try t.constI32(@intCast(labels.len * 4)) });
        return;
    }
    for (e.init, 0..) |ins, i| {
        const value = try refValue(t, e.ty.valType(), ins);
        if (ins != .ref_null) try t.a.call(sig.set, &.{ dst, try t.constI32(@intCast(i)), value });
    }
}

pub fn initialize(t: *T) E!void {
    const zero = try t.constI32(0);
    for (t.tables_) |tbl| {
        if (!tbl.imported) {
            try t.a.call(ops(tbl.ty.elem).ctor, &.{ tbl.size, tbl.array });
            continue;
        }
        const provided = try t.a.newLabel();
        const done = try t.a.newLabel();
        const ok = try t.rtVar("SystemBoolean");
        try t.a.call(object_eq, &.{ tbl.array, try t.constSym(.externref, 0), ok });
        try t.a.jumpIfFalse(ok, provided);
        try t.a.call(ops(tbl.ty.elem).ctor, &.{ tbl.size, tbl.array });
        try t.a.jump(done);
        t.a.bind(provided);
        try t.a.call("SystemArray.__get_Length__SystemInt32", &.{ tbl.array, tbl.size });
        try t.a.call(le, &.{ try t.constI32(@intCast(tbl.ty.limits.min)), tbl.size, ok });
        try t.a.jumpIfFalse(ok, try t.trapLabel());
        try t.a.call(le, &.{ tbl.size, try t.constI32(tbl.maximum()), ok });
        try t.a.jumpIfFalse(ok, try t.trapLabel());
        t.a.bind(done);
    }
    var scratch = std.EnumArray(Ref, ?Sym).initFill(null);
    var image: ?Sym = null;
    for (t.mod.elements, t.elem_arrays, 0..) |e, retained, i| {
        const len = std.math.cast(i32, e.init.len) orelse return t.fail(error.Unsupported, "element segment {d} exceeds the managed array limit", .{i});
        if (e.mode == .active) {
            const tbl = try get(t, e.table_index);
            if (e.ty != tbl.ty.elem) return t.fail(error.Invalid, "element {d} and table {d} have different types", .{ i, e.table_index });
            const src = scratch.getPtr(e.ty);
            if (src.* == null) src.* = try t.rtVar(ops(e.ty).array);
            try populate(t, i, e, src.*.?, try t.constI32(len), &image);
            try t.a.call(copy, &.{ src.*.?, zero, tbl.array, try offsetValue(t, e.offset, tbl.ty.limits.memory64), try t.constI32(len) });
        }
        if (retained) |s| {
            if (e.mode == .passive) {
                try populate(t, i, e, s, try t.constI32(len), &image);
            } else _ = try empty(t, e.ty);
        }
    }
    // One typed empty array per kind can clear all active segment scratch
    // and back every dropped segment of that kind.
    for ([_]Ref{ .funcref, .externref, .exnref }) |ty| {
        if (scratch.get(ty) != null) _ = try empty(t, ty);
        if (t.empty_elems.get(ty)) |s| {
            try t.a.call(ops(ty).ctor, &.{ zero, s });
            if (scratch.get(ty)) |tmp| try t.a.copy(s, tmp);
        }
    }
    if (image) |bytes| try t.a.call("SystemByteArray.__ctor__SystemInt32__SystemByteArray", &.{ zero, bytes });
    for (t.mod.elements, t.elem_arrays) |e, slot| if (slot != null and e.mode != .passive) {
        try t.a.copy(try empty(t, e.ty), slot.?);
    };
}

pub fn routine(t: *T, tbl: *Table, grow: bool) E!Routine {
    const slot = if (grow) &tbl.grow else &tbl.fill;
    if (slot.* == null) {
        // Reserve the pooled i64 bound before emitting initialization.
        if (grow and tbl.ty.limits.memory64) _ = try t.constSym(.i64, @intCast(tbl.maximum()));
        const value = try t.rtVar(tr.udonType(tbl.ty.elem.valType()));
        const index = try t.rtVar(if (grow and tbl.ty.limits.memory64) "SystemInt64" else "SystemInt32");
        slot.* = .{
            .label = try t.a.newLabel(),
            .ra = try t.rtVar("SystemUInt32"),
            .args = if (grow) .{ value, index, index } else .{ index, value, try t.rtVar("SystemInt32") },
        };
    }
    return slot.*.?;
}

fn fillRange(t: *T, ty: Ref, array: Sym, pos: Sym, end: Sym, value: Sym, ok: Sym) E!void {
    const loop = try t.a.newLabel();
    const done = try t.a.newLabel();
    t.a.bind(loop);
    try t.a.call(lt, &.{ pos, end, ok });
    try t.a.jumpIfFalse(ok, done);
    try t.a.call(ops(ty).set, &.{ array, pos, value });
    try t.a.call(add, &.{ pos, try t.constI32(1), pos });
    try t.a.jump(loop);
    t.a.bind(done);
}

pub fn emitRoutines(t: *T) E!void {
    for (t.tables_) |tbl| {
        if (tbl.grow == null and tbl.fill == null) continue;
        const ok = try t.rtVar("SystemBoolean");
        const end = try t.rtVar("SystemInt32");
        const zero = try t.constI32(0);
        if (tbl.fill) |r| {
            const dst, const value, const n = r.args;
            t.a.bind(r.label);
            const trap = try t.trapLabel();
            // Both indices must be representable signed lengths. Compare
            // n <= size - dst before forming dst + n or changing any slot.
            for ([_]Sym{ dst, n }) |arg| {
                try t.a.call(le, &.{ zero, arg, ok });
                try t.a.jumpIfFalse(ok, trap);
            }
            try t.a.call(sub, &.{ tbl.size, dst, end });
            try t.a.call(le, &.{ n, end, ok });
            try t.a.jumpIfFalse(ok, trap);
            try t.a.call(add, &.{ dst, n, end });
            try fillRange(t, tbl.ty.elem, tbl.array, dst, end, value, ok);
            try t.a.jumpIndirect(r.ra);
        }
        if (tbl.grow) |r| {
            const value, const input, _ = r.args;
            var delta = input;
            const fail = try t.a.newLabel();
            const done = try t.a.newLabel();
            const ret = try t.retSym(0, .i32);
            const new = try t.rtVar(ops(tbl.ty.elem).array);
            const pos = try t.rtVar("SystemInt32");
            t.a.bind(r.label);
            if (tbl.ty.limits.memory64) {
                try t.a.call("SystemInt64.__op_GreaterThanOrEqual__SystemInt64_SystemInt64__SystemBoolean", &.{ input, try t.constSym(.i64, 0), ok });
                try t.a.jumpIfFalse(ok, fail);
                try t.a.call("SystemInt64.__op_LessThanOrEqual__SystemInt64_SystemInt64__SystemBoolean", &.{ input, try t.constSym(.i64, @intCast(tbl.maximum())), ok });
                try t.a.jumpIfFalse(ok, fail);
                delta = try t.rtVar("SystemInt32");
                try t.a.call("SystemConvert.__ToInt32__SystemInt64__SystemInt32", &.{ input, delta });
            }
            try t.a.copy(tbl.size, ret);
            try t.a.call(le, &.{ zero, delta, ok });
            try t.a.jumpIfFalse(ok, fail);
            try t.a.call(lt, &.{ zero, delta, ok });
            try t.a.jumpIfFalse(ok, done);
            try t.a.call(sub, &.{ try t.constI32(tbl.maximum()), tbl.size, end });
            try t.a.call(le, &.{ delta, end, ok });
            try t.a.jumpIfFalse(ok, fail);
            try t.a.call(add, &.{ tbl.size, delta, end });

            // Two imports can name the same table instance. Remember which
            // fields share its array before publishing a replacement.
            const Alias = struct { table: Table, matches: Sym };
            var aliases: std.ArrayList(Alias) = .empty;
            if (tbl.imported) for (t.tables_) |other| {
                if (!other.imported or other.ty.elem != tbl.ty.elem or other.array == tbl.array) continue;
                const matches = try t.rtVar("SystemBoolean");
                try t.a.call(object_eq, &.{ tbl.array, other.array, matches });
                try aliases.append(t.arena(), .{ .table = other, .matches = matches });
                if (other.maximum() < tbl.maximum()) {
                    const next = try t.a.newLabel();
                    try t.a.jumpIfFalse(matches, next);
                    try t.a.call(le, &.{ end, try t.constI32(other.maximum()), ok });
                    try t.a.jumpIfFalse(ok, fail);
                    t.a.bind(next);
                }
            };
            try t.a.call(ops(tbl.ty.elem).ctor, &.{ end, new });
            try t.a.call(copy, &.{ tbl.array, zero, new, zero, tbl.size });
            try t.a.copy(tbl.size, pos);
            try fillRange(t, tbl.ty.elem, new, pos, end, value, ok);
            try t.a.copy(new, tbl.array);
            try t.a.copy(end, tbl.size);
            for (aliases.items) |alias| {
                const next = try t.a.newLabel();
                try t.a.jumpIfFalse(alias.matches, next);
                try t.a.copy(new, alias.table.array);
                try t.a.copy(end, alias.table.size);
                t.a.bind(next);
            }
            t.a.bind(done);
            try t.a.jumpIndirect(r.ra);
            t.a.bind(fail);
            try t.a.copy(try t.constI32(-1), ret);
            try t.a.jumpIndirect(r.ra);
        }
    }
}
