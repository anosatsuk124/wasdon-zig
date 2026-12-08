//! Decompose fixed-width SIMD into scalar Wasm before call-graph analysis.
//! Complex operations share a module-local function. Its parameters, result
//! and locals use the same ABI as user functions. The only primitives the
//! backend needs are two-word copies, packing, word reads and wordwise ALU.
const std = @import("std");
const wasm = @import("wasm");
const I = wasm.Instruction;
const Op = wasm.opcode.SimdOp;
const Simd = wasm.instruction.Simd;
const V = wasm.types.ValType;
const FT = wasm.types.FuncType;
const A = std.mem.Allocator;
const E = A.Error;
const Group = wasm.module.LocalGroup;

const Kind = enum {
    memory,
    constant,
    shuffle,
    swizzle,
    splat,
    extract,
    replace,
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    not,
    @"and",
    andnot,
    @"or",
    xor,
    bitselect,
    any,
    abs,
    neg,
    popcnt,
    all,
    bitmask,
    narrow,
    ceil,
    floor,
    trunc,
    nearest,
    shl,
    shr,
    add,
    add_sat,
    sub,
    sub_sat,
    min,
    max,
    avgr,
    extadd,
    q15mulr,
    extend,
    mul,
    extmul,
    dot,
    sqrt,
    div,
    pmin,
    pmax,
    demote,
    promote,
    convert,
    trunc_sat,
};

const Info = struct {
    kind: Kind,
    width: u8,
    float: bool,
    unsigned: bool,
    high: bool,

    fn scalar(i: Info) V {
        if (i.float) return if (i.width == 64) .f64 else .f32;
        return if (i.width == 64) .i64 else .i32;
    }

    fn signature(i: Info, s: Simd, wide: bool) FT {
        const p: []const V = switch (i.kind) {
            .memory => if (s.op == .v128_store or s.laneCount() > 0) (if (wide) &.{ .i64, .v128 } else &.{ .i32, .v128 }) else (if (wide) &.{.i64} else &.{.i32}),
            .splat => switch (i.scalar()) {
                .i32 => &.{.i32},
                .i64 => &.{.i64},
                .f32 => &.{.f32},
                .f64 => &.{.f64},
                .v128, .funcref, .externref, .exnref, .exnref_nonnull => unreachable,
            },
            .replace => switch (i.scalar()) {
                .i32 => &.{ .v128, .i32 },
                .i64 => &.{ .v128, .i64 },
                .f32 => &.{ .v128, .f32 },
                .f64 => &.{ .v128, .f64 },
                .v128, .funcref, .externref, .exnref, .exnref_nonnull => unreachable,
            },
            .shl, .shr => &.{ .v128, .i32 },
            .shuffle, .bitselect => &.{ .v128, .v128, .v128 },
            .swizzle, .eq, .ne, .lt, .gt, .le, .ge, .@"and", .andnot, .@"or", .xor, .narrow, .add, .add_sat, .sub, .sub_sat, .min, .max, .avgr, .q15mulr, .mul, .extmul, .dot, .div, .pmin, .pmax => &.{ .v128, .v128 },
            .constant => &.{},
            else => &.{.v128},
        };
        const r: []const V = switch (i.kind) {
            .memory => if (s.op == .v128_store or (@intFromEnum(s.op) >= 88 and @intFromEnum(s.op) <= 91)) &.{} else &.{.v128},
            .extract => switch (i.scalar()) {
                .i32 => &.{.i32},
                .i64 => &.{.i64},
                .f32 => &.{.f32},
                .f64 => &.{.f64},
                .v128, .funcref, .externref, .exnref, .exnref_nonnull => unreachable,
            },
            .all, .bitmask, .any => &.{.i32},
            else => &.{.v128},
        };
        return .{ .params = p, .results = r };
    }
};

fn operationKind(comptime op: []const u8) Kind {
    if (std.mem.startsWith(u8, op, "load") or std.mem.startsWith(u8, op, "store")) return .memory;
    if (std.mem.eql(u8, op, "const")) return .constant;
    inline for (.{ Kind.trunc_sat, Kind.add_sat, Kind.sub_sat }) |kind| {
        if (std.mem.startsWith(u8, op, @tagName(kind))) return kind;
    }
    const stem = op[0 .. std.mem.indexOfScalar(u8, op, '_') orelse op.len];
    return std.meta.stringToEnum(Kind, stem).?;
}

fn describe(comptime name: []const u8) Info {
    const sep = std.mem.indexOfScalar(u8, name, '_').?;
    const shape = name[0..sep];
    const op = name[sep + 1 ..];
    return .{
        .kind = operationKind(op),
        .width = if (shape[0] == 'v') 64 else std.fmt.parseInt(u8, shape[1..std.mem.indexOfScalar(u8, shape, 'x').?], 10) catch unreachable,
        .float = shape[0] == 'f',
        .unsigned = std.mem.endsWith(u8, op, "_u") or std.mem.endsWith(u8, op, "_u_zero"),
        .high = std.mem.indexOf(u8, op, "_high_") != null,
    };
}

const infos = blk: {
    @setEvalBranchQuota(300_000);
    var table: [256]Info = undefined;
    for (@typeInfo(Op).@"enum".fields) |field| table[field.value] = describe(field.name);
    break :blk table;
};

pub fn primitiveInputs(op: Op) ?usize {
    return switch (op) {
        .v128_const => 0,
        .i64x2_extract_lane => 1,
        .v128_and, .v128_or, .v128_xor, .i64x2_add, .i64x2_sub => 2,
        else => null,
    };
}

fn hasSimd(body: []const I) bool {
    return wasm.instruction.any(body, {}, struct {
        fn found(_: void, ins: I) bool {
            return ins == .simd;
        }
    }.found);
}

pub fn expand(a: A, mod: wasm.Module) (E || error{Invalid})!wasm.Module {
    for (mod.codes) |code| {
        if (hasSimd(code.body)) break;
    } else return mod;
    var pass: Pass = .{ .a = a, .memory64 = mod.usesMemory64() };
    for (mod.imports) |imp| if (imp.desc == .func) {
        pass.imports += 1;
    };
    try pass.codes.appendSlice(a, mod.codes);
    try pass.types.appendSlice(a, mod.types_);
    try pass.funcs.appendSlice(a, mod.funcs);
    for (mod.codes, 0..) |code, index| {
        if (!hasSimd(code.body)) continue;
        if (index >= mod.funcs.len or mod.funcs[index] >= mod.types_.len) return error.Invalid;
        var first: u32 = @intCast(mod.types_[mod.funcs[index]].params.len);
        for (code.locals) |g| first = std.math.add(u32, first, g.count) catch return error.Invalid;
        var ctx = Context{ .pass = &pass, .locals = .{ .first = first } };
        const body = try wasm.instruction.rewrite(a, code.body, &ctx, Context.replace);
        var groups: std.ArrayList(Group) = .empty;
        try groups.appendSlice(a, code.locals);
        try groups.appendSlice(a, ctx.locals.groups.items);
        pass.codes.items[index] = .{ .body = body, .locals = groups.items };
    }
    var result = mod;
    result.codes = pass.codes.items;
    result.types_ = pass.types.items;
    result.funcs = pass.funcs.items;
    return result;
}

const Pass = struct {
    memory64: bool,
    a: A,
    imports: u32 = 0,
    codes: std.ArrayList(wasm.module.Code) = .empty,
    funcs: std.ArrayList(u32) = .empty,
    types: std.ArrayList(FT) = .empty,
    helpers: [256]?u32 = @splat(null),

    fn helper(p: *Pass, s: Simd, info: Info, ft: FT) E!u32 {
        const key = @intFromEnum(s.op);
        if (p.helpers[key]) |id| return id;
        var body: std.ArrayList(I) = .empty;
        var locals: Locals = .{ .first = @intCast(ft.params.len) };
        var b: Builder = .{ .a = p.a, .out = &body, .info = info, .locals = &locals, .args = .{ 0, 1, 2 } };
        try b.emit(s);
        const id = p.imports + @as(u32, @intCast(p.funcs.items.len));
        try p.funcs.append(p.a, @intCast(p.types.items.len));
        try p.types.append(p.a, ft);
        try p.codes.append(p.a, .{ .locals = locals.groups.items, .body = body.items });
        p.helpers[key] = id;
        return id;
    }
};

// Scratch slots are shared by successive expansions in one function.
// Columns 0..2 stage inline operands and 3 and 4 hold intermediate results.
const Locals = struct {
    first: u32,
    groups: std.ArrayList(Group) = .empty,
    slots: [5][5]?u32 = @splat(@splat(null)),

    fn get(l: *Locals, a: A, ty: V, column: usize) E!u32 {
        const slot = &l.slots[0x7f - @intFromEnum(ty)][column];
        if (slot.* == null) {
            slot.* = l.first + @as(u32, @intCast(l.groups.items.len));
            try l.groups.append(a, .{ .count = 1, .ty = ty });
        }
        return slot.*.?;
    }
};

const Context = struct {
    pass: *Pass,
    locals: Locals,
    fn replace(ctx: *Context, ins: I, out: *std.ArrayList(I), a: A) E!void {
        if (ins != .simd) return out.append(a, ins);
        if (primitiveInputs(ins.simd.op) != null) return out.append(a, ins);
        const s = ins.simd;
        const info = infos[@intFromEnum(s.op)];
        const ft = info.signature(s, ctx.pass.memory64);
        switch (info.kind) {
            .memory, .extract, .replace, .splat, .not, .andnot, .bitselect, .any => {
                var b: Builder = .{ .a = a, .out = out, .memory64 = ctx.pass.memory64, .locals = &ctx.locals, .info = info };
                var k = ft.params.len;
                while (k > 0) {
                    k -= 1;
                    b.args[k] = try ctx.locals.get(a, ft.params[k], k);
                    try b.one(.{ .local_set = b.args[k] });
                }
                try b.emit(s);
                if (info.kind == .memory) try ctx.widenLoad(s, out, a);
            },
            else => {
                if (info.kind == .shuffle) try out.append(a, .{ .simd = .{ .op = .v128_const, .bytes = s.bytes } });
                try out.append(a, .{ .call = try ctx.pass.helper(s, info, ft) });
            },
        }
    }
    fn widenLoad(ctx: *Context, s: Simd, out: *std.ArrayList(I), a: A) E!void {
        // The eight bytes just loaded occupy the low word. Reuse the same
        // widening helper as a standalone integer extension.
        const widen_op: Op = switch (s.op) {
            .v128_load8x8_s => .i16x8_extend_low_i8x16_s,
            .v128_load8x8_u => .i16x8_extend_low_i8x16_u,
            .v128_load16x4_s => .i32x4_extend_low_i16x8_s,
            .v128_load16x4_u => .i32x4_extend_low_i16x8_u,
            .v128_load32x2_s => .i64x2_extend_low_i32x4_s,
            .v128_load32x2_u => .i64x2_extend_low_i32x4_u,
            else => return,
        };
        const extend: Simd = .{ .op = widen_op };
        const info = infos[@intFromEnum(widen_op)];
        try out.append(a, .{ .call = try ctx.pass.helper(extend, info, info.signature(extend, false)) });
    }
};

fn mask(width: u8) i64 {
    return if (width == 64) -1 else (@as(i64, 1) << @intCast(width)) - 1;
}

const Builder = struct {
    memory64: bool = false,
    a: A,
    out: *std.ArrayList(I),
    locals: *Locals,
    info: Info,
    args: [3]u32 = undefined,

    fn one(b: *Builder, ins: I) E!void {
        try b.out.append(b.a, ins);
    }
    fn seq(b: *Builder, ins: []const I) E!void {
        try b.out.appendSlice(b.a, ins);
    }
    fn arg(b: *Builder, i: usize) E!void {
        try b.one(.{ .local_get = b.args[i] });
    }
    fn tmp(b: *Builder, ty: V, column: usize) E!u32 {
        return b.locals.get(b.a, ty, column);
    }
    fn word(b: *Builder, arg_index: usize, high: u8) E!void {
        try b.arg(arg_index);
        try b.one(.{ .simd = .{ .op = .i64x2_extract_lane, .lane = high } });
    }
    fn shift(b: *Builder, bits: u8, op: I) E!void {
        if (bits != 0) try b.seq(&.{ .{ .i64_const = bits }, op });
    }
    fn masked(b: *Builder, width: u8) E!void {
        if (width < 64) try b.seq(&.{ .{ .i64_const = mask(width) }, .i64_and });
    }
    // The stack receives one i64, either zero- or sign-extended.
    fn lane(b: *Builder, operand: usize, width: u8, index: u8, signed: bool) E!void {
        const offset = (index * width) % 64;
        try b.word(operand, index * width / 64);
        if (signed) {
            try b.shift(64 - offset - width, .i64_shl);
            try b.shift(64 - width, .i64_shr_s);
        } else {
            try b.shift(offset, .i64_shr_s);
            try b.masked(width);
        }
    }
    fn floatLane(b: *Builder, operand: usize, width: u8, index: u8) E!void {
        try b.lane(operand, width, index, false);
        if (width == 32) try b.seq(&.{ .i32_wrap_i64, .f32_reinterpret_i32 }) else try b.one(.f64_reinterpret_i64);
    }
    fn rawFloat(b: *Builder, width: u8) E!void {
        if (width == 32) try b.seq(&.{ .i32_reinterpret_f32, .i64_extend_i32_u }) else try b.one(.i64_reinterpret_f64);
    }

    fn emit(b: *Builder, s: Simd) E!void {
        const w = b.info.width;
        switch (b.info.kind) {
            .memory => return b.memory(s),
            .extract => {
                if (b.info.float) return b.floatLane(0, w, s.lane);
                try b.lane(0, w, s.lane, !b.info.unsigned);
                if (w < 64) try b.one(.i32_wrap_i64);
            },
            .replace => {
                try b.arg(1);
                if (b.info.float) try b.rawFloat(w) else if (w < 64) try b.one(.i64_extend_i32_u);
                try b.replaceLane(0, w, s.lane);
            },
            .splat => {
                try b.arg(0);
                if (b.info.float) try b.rawFloat(w) else if (w < 64) try b.one(.i64_extend_i32_u);
                try b.splat(w);
            },
            .any => {
                try b.word(0, 0);
                try b.word(0, 1);
                try b.seq(&.{ .i64_or, .i64_eqz, .i32_eqz });
            },
            .not, .andnot, .bitselect => {
                for (0..2) |j| {
                    const k: u8 = @intCast(j);
                    try b.word(0, k);
                    switch (b.info.kind) {
                        .not => try b.seq(&.{ .{ .i64_const = -1 }, .i64_xor }),
                        .andnot => {
                            try b.word(1, k);
                            try b.seq(&.{ .{ .i64_const = -1 }, .i64_xor, .i64_and });
                        },
                        .bitselect => {
                            // b ^ ((a ^ b) & mask)
                            try b.word(1, k);
                            try b.one(.i64_xor);
                            try b.word(2, k);
                            try b.one(.i64_and);
                            try b.word(1, k);
                            try b.one(.i64_xor);
                        },
                        else => unreachable,
                    }
                }
                try b.one(.pack_words);
            },
            .bitmask, .all => {
                for (0..128 / w) |j| {
                    const k: u8 = @intCast(j);
                    try b.lane(0, w, k, false);
                    if (b.info.kind == .all) {
                        try b.seq(&.{ .i64_eqz, .i32_eqz });
                        if (k != 0) try b.one(.i32_and);
                    } else {
                        try b.shift(w - 1, .i64_shr_u);
                        try b.one(.i32_wrap_i64);
                        if (k != 0) try b.seq(&.{ .{ .i32_const = k }, .i32_shl, .i32_or });
                    }
                }
            },
            else => {
                for (0..128 / w) |j| {
                    const k: u8 = @intCast(j);
                    try b.computeLane(s.op, k);
                    try b.masked(w);
                    const offset = (k * w) % 64;
                    if (offset != 0) {
                        try b.shift(offset, .i64_shl);
                        try b.one(.i64_or);
                    }
                }
                try b.one(.pack_words);
            },
        }
    }

    fn splat(b: *Builder, w: u8) E!void {
        try b.masked(w);
        if (w < 64) {
            const rep: u64 = std.math.maxInt(u64) / @as(u64, @bitCast(mask(w)));
            try b.seq(&.{ .{ .i64_const = @bitCast(rep) }, .i64_mul });
        }
        const slot = try b.tmp(.i64, 3);
        try b.seq(&.{ .{ .local_tee = slot }, .{ .local_get = slot }, .pack_words });
    }

    fn replaceLane(b: *Builder, operand: usize, w: u8, index: u8) E!void {
        const part = (index * w) / 64;
        const offset = (index * w) % 64;
        try b.masked(w);
        try b.shift(offset, .i64_shl);
        const value = try b.tmp(.i64, 3);
        try b.one(.{ .local_set = value });
        for (0..2) |k| {
            if (k != part) {
                try b.word(operand, @intCast(k));
            } else {
                if (w < 64) {
                    try b.word(operand, part);
                    try b.seq(&.{ .{ .i64_const = ~(mask(w) << @intCast(offset)) }, .i64_and });
                }
                try b.one(.{ .local_get = value });
                if (w < 64) try b.one(.i64_or);
            }
        }
        try b.one(.pack_words);
    }

    // Check the unsigned effective address and exclusive end
    // before either half of a store is written, including unaligned stores.
    fn memory(b: *Builder, s: Simd) E!void {
        const n = @intFromEnum(s.op);
        const width: u8 = switch (n) {
            0, 11 => 16,
            1...6, 10, 87, 91, 93 => 8,
            7, 84, 88 => 1,
            8, 85, 89 => 2,
            9, 86, 90, 92 => 4,
            else => unreachable,
        };
        const addr = try b.tmp(if (b.memory64) .i64 else .i32, 3);
        const wide = try b.tmp(.i64, 4);
        try b.arg(0);
        if (b.memory64) {
            // Both summands must independently fit the maximum backing array.
            // Checking before addition also catches unsigned 65-bit overflow.
            if (s.memarg.offset > std.math.maxInt(i32)) return b.one(.unreachable_);
            try b.seq(&.{ .{ .i64_const = std.math.maxInt(i32) }, .i64_gt_u });
            try b.one(.{ .if_ = .{ .bt = .empty, .then_body = &.{.unreachable_}, .else_body = null } });
            try b.arg(0);
        } else try b.one(.i64_extend_i32_u);
        try b.seq(&.{ .{ .i64_const = @intCast(s.memarg.offset) }, .i64_add, .{ .local_tee = wide } });
        try b.seq(&.{ .{ .i64_const = width }, .i64_add, .memory_size });
        if (!b.memory64) try b.one(.i64_extend_i32_u);
        try b.seq(&.{ .{ .i64_const = 16 }, .i64_shl, .i64_gt_s });
        try b.one(.{ .if_ = .{ .bt = .empty, .then_body = &.{.unreachable_}, .else_body = null } });
        try b.one(.{ .local_get = wide });
        if (!b.memory64) try b.one(.i32_wrap_i64);
        try b.one(.{ .local_set = addr });
        const m: wasm.instruction.MemArg = .{ .@"align" = 0, .offset = 0 };
        const second: wasm.instruction.MemArg = .{ .@"align" = 0, .offset = 8 };
        try b.one(.{ .local_get = addr });
        switch (n) {
            0 => try b.seq(&.{ .{ .i64_load = m }, .{ .local_get = addr }, .{ .i64_load = second }, .pack_words }),
            11 => {
                try b.word(1, 0);
                try b.seq(&.{ .{ .i64_store = m }, .{ .local_get = addr } });
                try b.word(1, 1);
                try b.one(.{ .i64_store = second });
            },
            1...6 => try b.seq(&.{ .{ .i64_load = m }, .{ .i64_const = 0 }, .pack_words }),
            88...91 => {
                try b.lane(1, width * 8, s.lane, false);
                try b.one(switch (width) {
                    1 => .{ .i64_store8 = m },
                    2 => .{ .i64_store16 = m },
                    4 => .{ .i64_store32 = m },
                    8 => .{ .i64_store = m },
                    else => unreachable,
                });
            },
            else => {
                try b.one(switch (width) {
                    1 => .{ .i64_load8_u = m },
                    2 => .{ .i64_load16_u = m },
                    4 => .{ .i64_load32_u = m },
                    8 => .{ .i64_load = m },
                    else => unreachable,
                });
                if (n <= 10) try b.splat(width * 8) else if (n <= 87) try b.replaceLane(1, width * 8, s.lane) else try b.seq(&.{ .{ .i64_const = 0 }, .pack_words });
            },
        }
    }

    // Clamp a signed i64 to the signed or unsigned result lane's range.
    fn clamp(b: *Builder, w: u8, unsigned: bool) E!void {
        const x = try b.tmp(.i64, 3);
        const limit = (@as(i64, 1) << @intCast(w - 1));
        const low: i64 = if (unsigned) 0 else -limit;
        const high: i64 = if (unsigned) mask(w) else limit - 1;
        try b.seq(&.{ .{ .local_set = x }, .{ .i64_const = low }, .{ .local_get = x }, .{ .local_get = x }, .{ .i64_const = low }, .i64_lt_s, .select });
        try b.seq(&.{ .{ .local_set = x }, .{ .i64_const = high }, .{ .local_get = x }, .{ .local_get = x }, .{ .i64_const = high }, .i64_gt_s, .select });
    }

    fn computeLane(b: *Builder, op: Op, k: u8) E!void {
        const info = b.info;
        const w = info.width;
        const signed = !info.unsigned;
        switch (info.kind) {
            .demote, .promote, .convert, .trunc_sat => return b.convert(op, k),
            .shuffle, .swizzle => return b.shuffle(k),
            .extadd, .dot => {
                for (0..2) |j| {
                    const source = k * 2 + @as(u8, @intCast(j));
                    try b.lane(0, w / 2, source, signed);
                    if (info.kind == .dot) {
                        try b.lane(1, w / 2, source, true);
                        try b.one(.i64_mul);
                    }
                }
                try b.one(.i64_add);
            },
            .extend, .extmul => {
                const source = k + if (info.high) 128 / w else @as(u8, 0);
                try b.lane(0, w / 2, source, signed);
                if (info.kind == .extmul) {
                    try b.lane(1, w / 2, source, signed);
                    try b.one(.i64_mul);
                }
            },
            .narrow => {
                const count = 64 / w;
                // Both narrow variants interpret their input lanes as signed.
                try b.lane(k / count, 2 * w, k % count, true);
                try b.clamp(w, info.unsigned);
            },
            else => {
                if (info.float) return b.floatOp(k);
                try b.integerOp(k);
            },
        }
    }

    fn integerOp(b: *Builder, k: u8) E!void {
        const info = b.info;
        const w = info.width;
        const op = info.kind;
        // Modular operations can use zero-extended operands. Arithmetic
        // right shift, signed compares, saturation and abs need a sign.
        const signed = !info.unsigned and switch (op) {
            .abs, .shr, .min, .max, .lt, .gt, .le, .ge, .add_sat, .sub_sat, .q15mulr => true,
            else => false,
        };
        try b.lane(0, w, k, signed);
        switch (op) {
            .neg => try b.seq(&.{ .{ .i64_const = -1 }, .i64_mul }),
            .abs => {
                const x = try b.tmp(.i64, 3);
                // With sign = x >> 63, (x ^ sign) - sign wraps at INT_MIN.
                const sign = try b.tmp(.i64, 4);
                try b.seq(&.{ .{ .local_tee = x }, .{ .i64_const = 63 }, .i64_shr_s, .{ .local_tee = sign }, .{ .local_get = x }, .i64_xor, .{ .local_get = sign }, .i64_sub });
            },
            .popcnt => try b.seq(&.{ .i32_wrap_i64, .i32_popcnt, .i64_extend_i32_u }),
            .shl, .shr => {
                try b.arg(1);
                try b.seq(&.{ .{ .i32_const = w - 1 }, .i32_and, .i64_extend_i32_u, if (op == .shl) .i64_shl else if (info.unsigned) .i64_shr_u else .i64_shr_s });
            },
            else => {
                try b.lane(1, w, k, signed);
                switch (op) {
                    .eq, .ne, .lt, .gt, .le, .ge => {
                        try b.one(switch (op) {
                            .eq => .i64_eq,
                            .ne => .i64_ne,
                            .lt => .i64_lt_s,
                            .gt => .i64_gt_s,
                            .le => .i64_le_s,
                            .ge => .i64_ge_s,
                            else => unreachable,
                        });
                        try b.seq(&.{ .i64_extend_i32_u, .{ .i64_const = -1 }, .i64_mul });
                    },
                    .add, .sub, .mul => try b.one(if (op == .add) .i64_add else if (op == .sub) .i64_sub else .i64_mul),
                    .add_sat, .sub_sat => {
                        try b.one(if (op == .add_sat) .i64_add else .i64_sub);
                        try b.clamp(w, info.unsigned);
                    },
                    .q15mulr => {
                        try b.seq(&.{ .i64_mul, .{ .i64_const = 0x4000 }, .i64_add, .{ .i64_const = 15 }, .i64_shr_s });
                        try b.clamp(16, false);
                    },
                    .avgr => try b.seq(&.{ .i64_add, .{ .i64_const = 1 }, .i64_add, .{ .i64_const = 1 }, .i64_shr_s }),
                    .min, .max => {
                        const x = try b.tmp(.i64, 3);
                        const y = try b.tmp(.i64, 4);
                        try b.seq(&.{ .{ .local_set = y }, .{ .local_tee = x }, .{ .local_get = y }, .{ .local_get = x }, .{ .local_get = y }, if (op == .min) .i64_lt_s else .i64_gt_s, .select });
                    },
                    else => unreachable,
                }
            },
        }
    }

    // Some CLR rounding and min/max methods can return their operand
    // unchanged, even a signaling NaN. IEEE multiplication by one quiets
    // it while preserving finite values, infinities and both signed zeros.
    fn quietFloat(b: *Builder, width: u8) E!void {
        if (width == 32) try b.seq(&.{ .{ .f32_const = 1 }, .f32_mul }) else try b.seq(&.{ .{ .f64_const = 1 }, .f64_mul });
    }

    fn floatOp(b: *Builder, k: u8) E!void {
        const w = b.info.width;
        const f32lane = w == 32;
        const op = b.info.kind;
        if (op == .abs or op == .neg) {
            // Bitwise float ops preserve NaN payloads (including sNaNs).
            try b.lane(0, w, k, false);
            const sign: i64 = @as(i64, 1) << @intCast(w - 1);
            try b.seq(&.{ .{ .i64_const = if (op == .abs) ~sign else sign }, if (op == .abs) .i64_and else .i64_xor });
            return;
        }
        try b.floatLane(0, w, k);
        switch (op) {
            .ceil, .floor, .nearest, .trunc, .sqrt => try b.one(switch (op) {
                .ceil => if (f32lane) .f32_ceil else .f64_ceil,
                .floor => if (f32lane) .f32_floor else .f64_floor,
                .nearest => if (f32lane) .f32_nearest else .f64_nearest,
                .trunc => if (f32lane) .f32_trunc else .f64_trunc,
                .sqrt => if (f32lane) .f32_sqrt else .f64_sqrt,
                else => unreachable,
            }),
            else => {
                try b.floatLane(1, w, k);
                switch (op) {
                    .eq, .ne, .lt, .gt, .le, .ge => {
                        try b.one(switch (op) {
                            .eq => if (f32lane) .f32_eq else .f64_eq,
                            .ne => if (f32lane) .f32_ne else .f64_ne,
                            .lt => if (f32lane) .f32_lt else .f64_lt,
                            .gt => if (f32lane) .f32_gt else .f64_gt,
                            .le => if (f32lane) .f32_le else .f64_le,
                            .ge => if (f32lane) .f32_ge else .f64_ge,
                            else => unreachable,
                        });
                        return b.seq(&.{ .i64_extend_i32_u, .{ .i64_const = -1 }, .i64_mul });
                    },
                    .add, .sub, .mul, .div => try b.one(switch (op) {
                        .add => if (f32lane) .f32_add else .f64_add,
                        .sub => if (f32lane) .f32_sub else .f64_sub,
                        .mul => if (f32lane) .f32_mul else .f64_mul,
                        .div => if (f32lane) .f32_div else .f64_div,
                        else => unreachable,
                    }),
                    .pmin, .pmax => {
                        // Keep the first operand for ties and unordered pairs.
                        try b.floatLane(0, w, k);
                        try b.floatLane(1, w, k);
                        try b.one(if (op == .pmin) (if (f32lane) .f32_gt else .f64_gt) else (if (f32lane) .f32_lt else .f64_lt));
                        try b.seq(&.{ .i32_eqz, .select });
                    },
                    .min, .max => {
                        // Math.Min/Max propagate NaN. For equal operands a
                        // bitwise OR/AND also orders the two signed zeros.
                        try b.one(if (op == .min) (if (f32lane) .f32_min else .f64_min) else (if (f32lane) .f32_max else .f64_max));
                        try b.quietFloat(w);
                        try b.rawFloat(w);
                        try b.lane(0, w, k, false);
                        try b.lane(1, w, k, false);
                        try b.one(if (op == .min) .i64_or else .i64_and);
                        try b.floatLane(0, w, k);
                        try b.floatLane(1, w, k);
                        try b.one(if (f32lane) .f32_ne else .f64_ne);
                        return b.one(.select);
                    },
                    else => unreachable,
                }
            },
        }
        switch (op) {
            .ceil, .floor, .trunc, .nearest => try b.quietFloat(w),
            else => {},
        }
        try b.rawFloat(w);
    }

    fn convert(b: *Builder, op: Op, k: u8) E!void {
        switch (op) {
            .f32x4_demote_f64x2_zero, .i32x4_trunc_sat_f64x2_s_zero, .i32x4_trunc_sat_f64x2_u_zero => {
                if (k >= 2) return b.one(.{ .i64_const = 0 });
                try b.floatLane(0, 64, k);
                if (op == .f32x4_demote_f64x2_zero) {
                    try b.one(.f32_demote_f64);
                    return b.rawFloat(32);
                }
                try b.one(if (b.info.unsigned) .i32_trunc_sat_f64_u else .i32_trunc_sat_f64_s);
                try b.one(.i64_extend_i32_u);
            },
            .f64x2_promote_low_f32x4 => {
                try b.floatLane(0, 32, k);
                try b.one(.f64_promote_f32);
                try b.rawFloat(64);
            },
            .i32x4_trunc_sat_f32x4_s, .i32x4_trunc_sat_f32x4_u => {
                try b.floatLane(0, 32, k);
                try b.one(if (b.info.unsigned) .i32_trunc_sat_f32_u else .i32_trunc_sat_f32_s);
                try b.one(.i64_extend_i32_u);
            },
            else => {
                try b.lane(0, 32, k, !b.info.unsigned);
                try b.one(if (b.info.width == 32) .f32_convert_i64_s else .f64_convert_i64_s);
                try b.rawFloat(b.info.width);
            },
        }
    }

    fn shuffle(b: *Builder, k: u8) E!void {
        const two = b.info.kind == .shuffle;
        const index = try b.tmp(.i64, 3);
        try b.lane(if (two) 2 else 1, 8, k, false);
        try b.one(.{ .local_set = index });
        const count: usize = if (two) 2 else 1;
        for (0..count) |arg_idx| {
            try b.word(arg_idx, 0);
            try b.word(arg_idx, 1);
            try b.seq(&.{ .{ .local_get = index }, .{ .i64_const = 8 }, .i64_and, .i64_eqz, .select });
        }
        if (two) try b.seq(&.{ .{ .local_get = index }, .{ .i64_const = 16 }, .i64_lt_s, .select });
        try b.seq(&.{ .{ .local_get = index }, .{ .i64_const = 3 }, .i64_shl, .i64_shr_s });
        if (!two) try b.seq(&.{ .{ .i64_const = 0 }, .{ .local_get = index }, .{ .i64_const = 16 }, .i64_lt_s, .select });
    }
};
