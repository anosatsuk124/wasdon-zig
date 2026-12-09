//! Shared traversal for the Wasm pre-passes. Preserve instruction identity in
//! unchanged subtrees. Clones get distinct instruction addresses for CFG facts.
const std = @import("std");
const wasm = @import("wasm");
pub const I = wasm.Instruction;
pub const A = std.mem.Allocator;
pub const List = std.ArrayList(I);
pub const Code = wasm.module.Code;

/// Handler labels and exceptional exits need separate edges in local rewrites.
pub fn hasExceptions(body: []const I) bool {
    for (body) |op| switch (op) {
        .try_, .try_table, .throw_, .throw_ref, .rethrow => return true,
        .block, .loop => |b| if (hasExceptions(b.body)) return true,
        .if_ => |b| if (hasExceptions(b.then_body) or (b.else_body != null and hasExceptions(b.else_body.?))) return true,
        else => {},
    };
    return false;
}

pub fn count(body: []const I) usize {
    var n = body.len;
    for (body) |ins| switch (ins) {
        .block, .loop => |b| n += count(b.body),
        .if_ => |b| n += count(b.then_body) + if (b.else_body) |e| count(e) else 0,
        else => {},
    };
    return n;
}

pub fn localCount(code: Code, params: usize) usize {
    var n = params;
    for (code.locals) |g| n += g.count;
    return n;
}

pub const Site = struct {
    body: []const I,
    index: usize,
    parent: ?*const Site,
    depth: u32,
    in_loop: bool,
    tail: bool,
};

/// Visit children first. A visitor can expand one instruction, keeping the
/// surrounding lexical path available for branch targets and preheaders.
pub fn rewrite(a: A, ctx: anytype, body: []const I, parent: ?*const Site) A.Error![]const I {
    var out: List = .empty;
    var changed = false;
    for (body, 0..) |original, i| {
        const site: Site = .{
            .body = body,
            .index = i,
            .parent = parent,
            .depth = if (parent) |p| p.depth + 1 else 0,
            .in_loop = if (parent) |p| p.in_loop or p.body[p.index] == .loop else false,
            .tail = if (i + 1 == body.len) parent == null or parent.?.tail else body[i + 1] == .return_,
        };
        var op = original;
        var child_changed = false;
        switch (op) {
            .loop, .block => |*b| {
                const child = try rewrite(a, ctx, b.body, &site);
                child_changed = child.ptr != b.body.ptr;
                b.body = child;
            },
            .if_ => |*b| {
                const t = try rewrite(a, ctx, b.then_body, &site);
                child_changed = t.ptr != b.then_body.ptr;
                b.then_body = t;
                if (b.else_body) |e| {
                    b.else_body = try rewrite(a, ctx, e, &site);
                    child_changed = child_changed or b.else_body.?.ptr != e.ptr;
                }
            },
            else => {},
        }
        var replacement: List = .empty;
        const replaced = try ctx.visit(a, site, op, &replacement);
        if (!changed) {
            if (!child_changed and !replaced) continue;
            try out.appendSlice(a, body[0..i]);
            changed = true;
        }
        if (replaced) try out.appendSlice(a, replacement.items) else try out.append(a, op);
    }
    return if (changed) out.items else body;
}

pub fn get(l: u32) I {
    return .{ .local_get = l };
}
pub fn set(l: u32) I {
    return .{ .local_set = l };
}
pub fn literal(v: i32) I {
    return .{ .i32_const = v };
}

pub fn writes(ins: I, l: u32) bool {
    return switch (ins) {
        .local_set, .local_tee => |v| v == l,
        else => false,
    };
}

pub fn written(body: []const I, local: u32) bool {
    return wasm.instruction.any(body, local, struct {
        fn visit(l: u32, op: I) bool {
            return writes(op, l);
        }
    }.visit);
}

pub const Step = struct { local: u32, delta: i32 };

pub fn stepAt(s: []const I) ?Step {
    if (s.len < 4) return null;
    const l = switch (s[3]) {
        .local_set, .local_tee => |l| l,
        else => return null,
    };
    const delta = if (s[0] == .local_get and s[0].local_get == l and s[1] == .i32_const) switch (s[2]) {
        .i32_add => s[1].i32_const,
        .i32_sub => -%s[1].i32_const,
        else => return null,
    } else if (s[1] == .local_get and s[1].local_get == l and s[0] == .i32_const and s[2] == .i32_add)
        s[0].i32_const
    else
        return null;
    return if (delta != 0) .{ .local = l, .delta = delta } else null;
}

/// Work duplicated inside an innermost loop. No call or second backedge
/// may cross copies. Direct outward branches can be retargeted by unrolling;
/// primary IV rebasing requires all such paths to reach the equality latch.
pub fn copyable(body: []const I, depth: u32, exits: enum { closed, outward }) bool {
    for (body) |op| switch (op) {
        .try_, .try_table, .throw_, .throw_ref, .rethrow, .loop, .call, .call_indirect, .return_call, .return_call_indirect => return false,
        .br, .br_if => |d| if (d == depth or (d > depth and exits == .closed)) return false,
        .br_table => |b| {
            if (b.default >= depth) return false;
            for (b.labels) |d| if (d >= depth) return false;
        },
        .block => |b| if (b.bt == .type_index or !copyable(b.body, depth + 1, exits)) return false,
        .if_ => |b| {
            if (b.bt == .type_index or !copyable(b.then_body, depth + 1, exits)) return false;
            if (b.else_body) |e| if (!copyable(e, depth + 1, exits)) return false;
        },
        else => {},
    };
    return true;
}

pub const Mem = struct {
    ty: wasm.types.ValType,
    width: u32,
    offset: u32,
    store: bool,
    full: bool,

    pub fn of(op: I) ?Mem {
        @setEvalBranchQuota(10000);
        return switch (op) {
            inline else => |arg, tag| if (comptime @TypeOf(arg) == wasm.instruction.MemArg) blk: {
                if (arg.atomic) return null;
                const name = @tagName(tag);
                const ty = comptime std.meta.stringToEnum(wasm.types.ValType, name[0..3]).?;
                const store = comptime std.mem.startsWith(u8, name[4..], "store");
                const suffix = name[if (store) 9 else 8..];
                const width: u32 = if (suffix.len == 0)
                    (if (ty == .i64 or ty == .f64) 8 else 4)
                else if (comptime std.mem.startsWith(u8, suffix, "8")) 1 else if (comptime std.mem.startsWith(u8, suffix, "16")) 2 else if (comptime std.mem.startsWith(u8, suffix, "32")) 4 else @compileError("unclassified scalar memory width");
                break :blk .{ .ty = ty, .width = width, .offset = std.math.cast(u32, arg.offset) orelse return null, .store = store, .full = suffix.len == 0 };
            } else null,
        };
    }
};

/// Locally pure operand producers. An instruction outside this list is a
/// visibility barrier even when we can determine its stack effect.
pub fn pureInputs(op: I) ?usize {
    return switch (op) {
        .local_get, .global_get, .i32_const, .i64_const, .f32_const, .f64_const, .memory_size => 0,
        .simd => |s| @import("simd.zig").primitiveInputs(s.op),
        .pack_words => 2,
        .select, .select_t => 3,
        .local_tee, .i32_eqz, .i64_eqz, .i32_wrap_i64, .i64_extend_i32_s, .i64_extend_i32_u => 1,
        .i32_clz, .i32_ctz, .i32_popcnt, .i64_clz, .i64_ctz, .i64_popcnt => 1,
        .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s => 1,
        .f32_abs, .f64_abs, .f32_neg, .f64_neg, .f32_sqrt, .f64_sqrt => 1,
        .i32_reinterpret_f32, .f32_reinterpret_i32, .i64_reinterpret_f64, .f64_reinterpret_i64 => 1,
        .i32_add, .i32_sub, .i32_mul, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr => 2,
        .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr => 2,
        .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u => 2,
        .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => 2,
        .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_eq, .f32_ne, .f32_lt, .f32_le, .f32_gt, .f32_ge => 2,
        .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_eq, .f64_ne, .f64_lt, .f64_le, .f64_gt, .f64_ge => 2,
        else => null,
    };
}

// Locate the address underneath a store's value without moving its evaluation.
pub fn operandInputs(op: I) ?usize {
    return switch (op) {
        .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => 2,
        .f32_min, .f32_max, .f32_copysign, .f64_min, .f64_max, .f64_copysign => 2,
        .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest => 1,
        .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_trunc_f64_s, .i32_trunc_f64_u => 1,
        .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_f64_s, .i64_trunc_f64_u => 1,
        .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u, .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u => 1,
        .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u => 1,
        .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s, .f32_convert_i64_u, .f32_demote_f64 => 1,
        .f64_convert_i32_s, .f64_convert_i32_u, .f64_convert_i64_s, .f64_convert_i64_u, .f64_promote_f32 => 1,
        else => if (Mem.of(op)) |m| (if (m.store) null else 1) else pureInputs(op),
    };
}

pub fn operandStart(body: []const I, end: usize) ?usize {
    var need: usize = 1;
    var j = end;
    while (need != 0 and j != 0) {
        j -= 1;
        need = need - 1 + (operandInputs(body[j]) orelse return null);
    }
    return if (need == 0) j else null;
}
