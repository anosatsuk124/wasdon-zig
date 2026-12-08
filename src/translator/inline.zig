//! Replace calls with structured Wasm, before frame allocation.
const std = @import("std");
const wasm = @import("wasm");
const ast = @import("wasm_pass.zig");
const tr = @import("translate.zig");
const A = ast.A;
const I = ast.I;
const Code = ast.Code;
const List = ast.List;
const Bits = std.DynamicBitSetUnmanaged;
const FuncType = wasm.types.FuncType;

fn resultType(ty: FuncType) wasm.types.BlockType {
    return if (ty.results.len == 0) .empty else .{ .value = ty.results[0] };
}

/// The operands were evaluated in Wasm order before reaching the call.
fn enter(a: A, out: *List, ty: FuncType, code: Code, base: u32, live: *?Bits) !void {
    var i: u32 = @intCast(ty.params.len);
    while (i != 0) {
        i -= 1;
        try out.append(a, ast.set(base + i));
    }
    if (code.locals.len == 0) return;
    if (live.* == null) {
        const n = ast.localCount(code, ty.params.len);
        live.* = (try @import("liveness.zig").analyze(a, n, code.body)).entry;
    }
    var l = base + @as(u32, @intCast(ty.params.len));
    for (code.locals) |group| {
        const zero: I = switch (group.ty) {
            .v128 => .{ .simd = .{ .op = .v128_const } },
            .funcref => .{ .ref_null = .funcref },
            .externref => .{ .ref_null = .externref },
            .exnref, .exnref_nonnull => .{ .ref_null = .exnref },
            .i32 => ast.literal(0),
            .i64 => .{ .i64_const = 0 },
            .f32 => .{ .f32_const = 0 },
            .f64 => .{ .f64_const = 0 },
        };
        for (0..group.count) |_| {
            if (live.*.?.isSet(l - base)) try out.appendSlice(a, &.{ zero, ast.set(l) });
            l += 1;
        }
    }
}

const Tail = struct {
    index: u32,
    ty: FuncType,
    code: Code,

    live: ?Bits = null,

    pub fn visit(t: *Tail, a: A, site: ast.Site, op: I, out: *List) !bool {
        if (op != .call or op.call != t.index or !site.tail) return false;
        try enter(a, out, t.ty, t.code, 0, &t.live);
        // The result block occupies the original implicit function label.
        try out.append(a, .{ .br = site.depth + 1 });
        return true;
    }
};

pub fn tailRecToLoop(a: A, code: Code, index: u32, ty: FuncType) !Code {
    if (ast.hasExceptions(code.body) or ty.results.len > 1 or ast.localCount(code, ty.params.len) >= std.math.maxInt(u32)) return code;
    var tail: Tail = .{ .index = index, .ty = ty, .code = code };
    const body = try ast.rewrite(a, &tail, code.body, null);
    if (body.ptr == code.body.ptr) return code;
    const bt = resultType(ty);
    const block = try a.dupe(I, &.{.{ .block = .{ .bt = bt, .body = body } }});
    return .{ .locals = code.locals, .body = try a.dupe(I, &.{.{ .loop = .{ .bt = bt, .body = block } }}) };
}

const Clone = struct {
    base: u32,
    pub fn visit(c: Clone, a: A, site: ast.Site, op: I, out: *List) !bool {
        try out.append(a, switch (op) {
            .local_get => |l| ast.get(c.base + l),
            .local_set => |l| ast.set(c.base + l),
            .local_tee => |l| .{ .local_tee = c.base + l },
            .return_ => .{ .br = site.depth },
            else => op,
        });
        return true;
    }
};

// An inlined tail transfer would return from the enclosing caller.
fn hasTailTransfer(body: []const I) bool {
    return wasm.instruction.any(body, {}, struct {
        fn visit(_: void, op: I) bool {
            return op == .return_call or op == .return_call_indirect;
        }
    }.visit);
}

const Inliner = struct {
    t: *tr.Translator,
    codes: []Code,
    caller: u32,
    sizes: []usize,
    live: []?Bits,
    locals: std.ArrayList(wasm.module.LocalGroup) = .empty,
    next: u32,
    caller_budget: usize,
    module_budget: *usize,
    changed: bool = false,

    pub fn visit(p: *Inliner, a: A, site: ast.Site, op: I, out: *List) !bool {
        if (op != .call) return false;
        const g = op.call;
        if (p.t.scheduler) |s| if (s.isBuiltin(g)) return false;
        if (g == p.caller or g < p.t.num_imported_funcs or g >= p.t.funcs.len or p.t.cg.recursive[g]) return false;
        const f = p.t.funcs[g];
        if (f.ty.results.len > 1) return false;
        const def = g - p.t.num_imported_funcs;
        const code = p.codes[def];
        const single = f.direct_callers == 1 and !f.in_table and f.event_uses == 0 and p.t.mod.start != g;
        const size = p.sizes[def];
        const n = ast.localCount(code, f.ty.params.len);
        if (p.t.cg.can_throw[g] or ast.hasExceptions(code.body) or size > 512 or hasTailTransfer(code.body)) return false;
        if (n > 512 or n >= std.math.maxInt(u32) - p.next) return false;
        const cost = 1 + size + 2 * n - f.ty.params.len;
        if (single) {
            if (cost > 1024) return false;
        } else {
            const cap: usize = if (site.in_loop) 80 else 40;
            if (size > cap or cost > p.caller_budget or cost > p.module_budget.*) return false;
            p.caller_budget -= cost;
            p.module_budget.* -= cost;
        }
        if (!p.changed) try p.locals.appendSlice(a, p.codes[p.caller - p.t.num_imported_funcs].locals);
        p.changed = true;
        try appendCall(a, out, &p.locals, f.ty, code, p.next, &p.live[def]);
        p.next += @intCast(n);
        return true;
    }
};

fn appendCall(a: A, out: *List, locals: *std.ArrayList(wasm.module.LocalGroup), ty: FuncType, code: Code, base: u32, live: *?Bits) !void {
    for (ty.params) |param| try locals.append(a, .{ .ty = param, .count = 1 });
    try locals.appendSlice(a, code.locals);
    try enter(a, out, ty, code, base, live);
    const body = try ast.rewrite(a, Clone{ .base = base }, code.body, null);
    try out.append(a, .{ .block = .{ .bt = resultType(ty), .body = body } });
}

const Peel = struct {
    index: u32,
    code: Code,
    ty: FuncType,
    locals: std.ArrayList(wasm.module.LocalGroup),
    next: u32,
    live: ?Bits = null,

    pub fn visit(p: *Peel, a: A, _: ast.Site, op: I, out: *List) !bool {
        if (op != .call or op.call != p.index) return false;
        try appendCall(a, out, &p.locals, p.ty, p.code, p.next, &p.live);
        p.next += @intCast(ast.localCount(p.code, p.ty.params.len));
        return true;
    }
};

// Memory accesses lower to an address computation and an extern call.
// Stores also need a byte representation for the value being written.
fn peelCost(body: []const I) usize {
    var cost = ast.count(body);
    wasm.instruction.forEach(body, &cost, struct {
        fn add(n: *usize, op: I) void {
            if (ast.Mem.of(op)) |m| n.* += if (m.store) @as(usize, 3) else 2;
        }
    }.add);
    return cost;
}

/// Expand only calls in the original body. Self calls in the inserted
/// copy remain calls, including when several copies occur in one expression.
pub fn peelRecursion(t: *tr.Translator, codes: []Code, tail_converted: []const bool) !bool {
    const a = t.arena();
    const members = try a.alloc(u32, t.cg.scc.len);
    @memset(members, 0);
    for (t.cg.scc) |scc| members[scc] += 1;
    var changed = false;
    for (codes, tail_converted, t.num_imported_funcs..) |*code, converted, index| {
        const f = t.funcs[index];
        if (converted or !f.reachable or f.event_uses != 0 or !t.cg.recursive[index] or members[t.cg.scc[index]] != 1 or f.ty.results.len > 1) continue;
        const size = peelCost(code.body);
        if (t.cg.can_throw[index] or ast.hasExceptions(code.body) or size > 40 or hasTailTransfer(code.body)) continue;
        const sites = std.mem.count(u32, t.cg.directCallees(@intCast(index)), &.{@intCast(index)});
        if (sites == 0 or size + sites * (size + f.ty.params.len) > 140) continue;
        const n = ast.localCount(code.*, f.ty.params.len);
        if (n > 512) continue;
        var p: Peel = .{ .index = @intCast(index), .code = code.*, .ty = f.ty, .next = @intCast(n), .locals = .empty };
        try p.locals.appendSlice(a, code.locals);
        const body = try ast.rewrite(a, &p, code.body, null);
        if (ast.count(body) > 140) continue;
        code.* = .{ .body = body, .locals = p.locals.items };
        changed = true;
    }
    return changed;
}

pub fn inlineFunctions(t: *tr.Translator, codes: []Code) !bool {
    const a = t.arena();
    const live = try a.alloc(?Bits, codes.len);
    @memset(live, null);
    const sizes = try a.alloc(usize, codes.len);
    for (codes, sizes) |code, *size| size.* = ast.count(code.body);
    // Tarjan numbers components in callee-first order. Resolve chains of
    // helpers bottom-up, charging the expanded size at every duplicated site.
    const order = try a.alloc(u32, codes.len);
    for (order, t.num_imported_funcs..) |*v, i| v.* = @intCast(i);
    std.mem.sort(u32, order, t.cg.scc, struct {
        fn less(scc: []u32, x: u32, y: u32) bool {
            return scc[x] < scc[y];
        }
    }.less);
    var budget: usize = 8192;
    var changed = false;
    for (order) |index| {
        const def = index - t.num_imported_funcs;
        if (!t.funcs[index].reachable or t.cg.directCallees(index).len == 0) continue;
        const code = codes[def];
        const n = ast.localCount(code, t.funcs[index].ty.params.len);
        if (n >= std.math.maxInt(u32)) continue;
        var p: Inliner = .{ .t = t, .codes = codes, .caller = index, .sizes = sizes, .live = live, .next = @intCast(n), .caller_budget = @min(512, @max(40, sizes[def])), .module_budget = &budget };
        const body = try ast.rewrite(a, &p, code.body, null);
        if (!p.changed) continue;
        codes[def] = .{ .locals = p.locals.items, .body = body };
        sizes[def] = ast.count(body);
        changed = true;
    }
    return changed;
}
