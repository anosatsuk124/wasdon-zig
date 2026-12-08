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
    if (ty.results.len > 1 or ast.localCount(code, ty.params.len) >= std.math.maxInt(u32)) return code;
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
        if (g == p.caller or g < p.t.num_imported_funcs or g >= p.t.funcs.len or p.t.cg.recursive[g]) return false;
        const f = p.t.funcs[g];
        if (f.ty.results.len > 1) return false;
        const def = g - p.t.num_imported_funcs;
        const code = p.codes[def];
        const single = f.direct_callers == 1 and !f.in_table and f.event_uses == 0 and p.t.mod.start != g;
        const size = p.sizes[def];
        const n = ast.localCount(code, f.ty.params.len);
        if (n > 512 or n >= std.math.maxInt(u32) - p.next) return false;
        const cost = 1 + size + 2 * n - f.ty.params.len;
        if (single) {
            if (size > 512 or cost > 1024) return false;
        } else {
            const cap: usize = if (site.in_loop) 80 else 40;
            if (size > cap or cost > p.caller_budget or cost > p.module_budget.*) return false;
            p.caller_budget -= cost;
            p.module_budget.* -= cost;
        }
        if (!p.changed) try p.locals.appendSlice(a, p.codes[p.caller - p.t.num_imported_funcs].locals);
        p.changed = true;
        for (f.ty.params) |ty| try p.locals.append(a, .{ .ty = ty, .count = 1 });
        try p.locals.appendSlice(a, code.locals);
        try enter(a, out, f.ty, code, p.next, &p.live[def]);
        const body = try ast.rewrite(a, Clone{ .base = p.next }, code.body, null);
        try out.append(a, .{ .block = .{ .bt = resultType(f.ty), .body = body } });
        p.next += @intCast(n);
        return true;
    }
};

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
