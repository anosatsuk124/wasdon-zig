//! Choose integer representations after tracing opaque host references through
//! the guest ABI. Both analyses use the same structured operand-stack walk.
const std = @import("std");
const wasm = @import("wasm");
const nodes = @import("udon").nodes;
const tr = @import("translate.zig");
const I = wasm.Instruction;
const Ty = wasm.types.ValType;
const A = std.mem.Allocator;

fn binary(op: I) bool {
    return switch (op) {
        .i32_eq,
        .i32_ne,
        .i32_lt_s,
        .i32_le_s,
        .i32_gt_s,
        .i32_ge_s,
        .i32_lt_u,
        .i32_le_u,
        .i32_gt_u,
        .i32_ge_u,
        .i64_eq,
        .i64_ne,
        .i64_lt_s,
        .i64_le_s,
        .i64_gt_s,
        .i64_ge_s,
        .i64_lt_u,
        .i64_le_u,
        .i64_gt_u,
        .i64_ge_u,
        .f32_eq,
        .f32_ne,
        .f32_lt,
        .f32_le,
        .f32_gt,
        .f32_ge,
        .f64_eq,
        .f64_ne,
        .f64_lt,
        .f64_le,
        .f64_gt,
        .f64_ge,
        .i32_add,
        .i32_sub,
        .i32_mul,
        .i32_div_s,
        .i32_div_u,
        .i32_rem_s,
        .i32_rem_u,
        .i32_and,
        .i32_or,
        .i32_xor,
        .i32_shl,
        .i32_shr_s,
        .i32_shr_u,
        .i32_rotl,
        .i32_rotr,
        .i64_add,
        .i64_sub,
        .i64_mul,
        .i64_div_s,
        .i64_div_u,
        .i64_rem_s,
        .i64_rem_u,
        .i64_and,
        .i64_or,
        .i64_xor,
        .i64_shl,
        .i64_shr_s,
        .i64_shr_u,
        .i64_rotl,
        .i64_rotr,
        .f32_add,
        .f32_sub,
        .f32_mul,
        .f32_div,
        .f32_min,
        .f32_max,
        .f32_copysign,
        .f64_add,
        .f64_sub,
        .f64_mul,
        .f64_div,
        .f64_min,
        .f64_max,
        .f64_copysign,
        => true,
        else => false,
    };
}

fn loopWeight(body: []const I) i64 {
    // A loop that starts by testing an exit can skip its useful work.
    // A body that updates state first pays for at least one iteration.
    for (body) |op| switch (op) {
        .br, .br_if, .br_table, .block, .loop, .if_, .return_, .return_call, .return_call_indirect, .unreachable_ => return 2,
        .local_set, .local_tee, .global_set, .call, .call_indirect, .memory_copy, .memory_fill, .i32_store, .i64_store, .i32_store8, .i64_store8, .i32_store16, .i64_store16, .i64_store32, .f32_store, .f64_store => return 8,
        else => {},
    };
    return 2;
}

fn Walk(comptime P: type) type {
    return struct {
        const Self = @This();
        const V = P.Value;
        const Stack = std.ArrayList(V);
        t: *tr.Translator,
        pass: *P,
        max_weight: i64 = 4096,
        labels: std.ArrayList([]V) = .empty,

        fn pop(s: *Stack) V {
            return s.pop() orelse P.unknown;
        }

        fn carry(m: *Self, dst: []V, s: *Stack, w: i64) !void {
            if (dst.len > s.items.len) return;
            for (dst, s.items[s.items.len - dst.len ..]) |*d, v| try m.pass.join(d, v, w);
        }

        fn branch(m: *Self, d: u32, s: *Stack, w: i64) !void {
            if (d < m.labels.items.len) try m.carry(m.labels.items[m.labels.items.len - 1 - d], s, w);
        }

        fn scan(m: *Self, body: []const I, inputs: []const V, results: []V, w: i64, loop: bool) tr.Error!void {
            const a = m.t.gpa;
            try m.labels.append(a, if (loop) &.{} else results);
            defer _ = m.labels.pop();
            var s: Stack = .empty;
            defer s.deinit(a);
            try s.appendSlice(a, inputs);
            const p = m.pass;
            for (body) |*site| {
                const op = site.*;
                if (P == Model) p.site = site;
                const value: V = switch (op) {
                    .nop, .data_drop => continue,
                    .throw_, .throw_ref, .rethrow, .unreachable_ => return,
                    .br, .br_if => |d| {
                        if (op == .br_if) _ = pop(&s);
                        try m.branch(d, &s, w);
                        if (op == .br) return;
                        continue;
                    },
                    .br_table => |b| {
                        p.boundary(pop(&s), w);
                        try m.branch(b.default, &s, w);
                        for (b.labels) |d| try m.branch(d, &s, w);
                        return;
                    },
                    .return_ => {
                        try m.carry(m.labels.items[0], &s, w);
                        return;
                    },
                    .block, .loop, .if_, .try_, .try_table => {
                        const bt = switch (op) {
                            .block, .loop => |b| b.bt,
                            .if_ => |b| b.bt,
                            .try_, .try_table => |b| b.bt,
                            else => unreachable,
                        };
                        const n = switch (bt) {
                            .empty => @as(usize, 0),
                            .value => 1,
                            .type_index => |i| if (i < m.t.mod.types_.len) m.t.mod.types_[i].results.len else return error.Invalid,
                        };
                        if (op == .if_) _ = pop(&s);
                        const nparams = if (bt == .type_index) m.t.mod.types_[bt.type_index].params.len else 0;
                        const params = try a.alloc(V, nparams);
                        defer a.free(params);
                        for (0..nparams) |i| {
                            const input = pop(&s);
                            // A backedge may supply a different value, including an opaque handle.
                            params[nparams - 1 - i] = if (op != .loop) input else if (P == HandleFlow) true else P.unknown;
                        }
                        const outs = try a.alloc(V, n);
                        defer a.free(outs);
                        @memset(outs, P.unknown);
                        switch (op) {
                            .if_ => |b| {
                                try m.scan(b.then_body, params, outs, w, false);
                                try m.scan(b.else_body orelse &.{}, params, outs, w, false);
                            },
                            .block => |b| try m.scan(b.body, params, outs, w, false),
                            .try_, .try_table => |b| {
                                try m.scan(b.body, params, outs, w, false);
                                for (b.catches) |c| {
                                    const payload = if (c.tag) |tag| try m.t.tagParams(tag) else &.{};
                                    const values = try a.alloc(V, payload.len + @intFromBool(c.with_ref));
                                    defer a.free(values);
                                    @memset(values, if (P == HandleFlow) true else P.unknown);
                                    switch (c.target) {
                                        .body => |handler| try m.scan(handler, values, outs, w, false),
                                        .label => |d| if (d < m.labels.items.len) {
                                            const dst = m.labels.items[m.labels.items.len - 1 - d];
                                            if (dst.len == values.len) for (dst, values) |*to, v| try p.join(to, v, w);
                                        },
                                    }
                                }
                            },
                            .loop => |b| {
                                if (P == Model) try p.enterLoop(b.body, w);
                                defer {
                                    if (P == Model) _ = p.loops.pop();
                                }
                                try m.scan(b.body, params, outs, @min(w * loopWeight(b.body), m.max_weight), true);
                            },
                            else => unreachable,
                        }
                        try s.appendSlice(a, outs);
                        continue;
                    },
                    .call, .call_indirect, .return_call, .return_call_indirect => {
                        const direct = op == .call or op == .return_call;
                        const call: I = switch (op) {
                            .return_call => |i| .{ .call = i },
                            .return_call_indirect => |target| .{ .call_indirect = target },
                            else => op,
                        };
                        const i = if (direct) call.call else call.call_indirect.type_index;
                        const ty = if (direct) blk: {
                            if (i >= m.t.funcs.len) return error.Invalid;
                            break :blk m.t.funcs[i].ty;
                        } else blk: {
                            p.boundary(pop(&s), w);
                            if (i >= m.t.mod.types_.len) return error.Invalid;
                            break :blk m.t.mod.types_[i];
                        };
                        // A block with only escaping predecessors can leave
                        // a polymorphic unreachable suffix in the input.
                        if (s.items.len < ty.params.len) try s.appendNTimes(a, P.unknown, ty.params.len - s.items.len);
                        const below = s.items.len - ty.params.len;
                        const args = s.items[below..];
                        try p.arguments(call, args, w);
                        s.shrinkRetainingCapacity(below);
                        for (ty.results, 0..) |_, k| try s.append(a, p.result(call, k));
                        if (op == .return_call or op == .return_call_indirect) {
                            try m.carry(m.labels.items[0], &s, w);
                            return;
                        }
                        continue;
                    },
                    .drop => {
                        _ = pop(&s);
                        continue;
                    },
                    .select, .select_t => blk: {
                        _ = pop(&s);
                        const rhs = pop(&s);
                        break :blk try p.selectArms(pop(&s), rhs, w);
                    },
                    .local_get, .global_get => |i| p.get(op == .global_get, i),
                    .local_set, .local_tee, .global_set => |i| blk: {
                        const v = pop(&s);
                        try p.set(op == .global_set, i, v, w);
                        if (op != .local_tee) continue;
                        break :blk p.get(false, i);
                    },
                    .elem_drop => continue,
                    .ref_null, .ref_func, .table_size => P.unknown,
                    .ref_is_null, .table_get => blk: {
                        p.boundary(pop(&s), w);
                        break :blk P.unknown;
                    },
                    .table_grow => blk: {
                        p.boundary(pop(&s), w);
                        p.boundary(pop(&s), w);
                        break :blk P.unknown;
                    },
                    .table_set => {
                        p.boundary(pop(&s), w);
                        p.boundary(pop(&s), w);
                        continue;
                    },
                    .table_copy, .table_init, .table_fill => {
                        p.boundary(pop(&s), w);
                        p.boundary(pop(&s), w);
                        p.boundary(pop(&s), w);
                        continue;
                    },
                    .memory_copy, .memory_fill, .memory_init => {
                        for (0..3) |_| p.boundary(pop(&s), w);
                        continue;
                    },
                    .i32_store, .i32_store8, .i32_store16, .i64_store, .i64_store8, .i64_store16, .i64_store32, .f32_store, .f64_store => {
                        _ = pop(&s);
                        const addr = pop(&s);
                        if (P == Model) p.address(addr, w);
                        continue;
                    },
                    .simd, .pack_words => blk: {
                        for (0..@import("wasm_pass.zig").pureInputs(op).?) |_| p.boundary(pop(&s), w);
                        break :blk P.unknown;
                    },
                    .atomic => return error.Unsupported, // rewritten before function planning
                    .i32_const, .i64_const => P.literal,
                    .f32_const, .f64_const, .memory_size => P.unknown,
                    else => blk: {
                        const rhs = pop(&s);
                        const lhs = if (binary(op)) pop(&s) else P.unknown;
                        break :blk try p.numeric(op, lhs, rhs, w);
                    },
                };
                var observed = value;
                if (P == Model) if (p.facts.values.get(site)) |fact| {
                    observed.nonneg = fact.nonneg;
                    observed.bits = fact.const_val;
                };
                try s.append(a, observed);
            }
            try m.carry(results, &s, w);
        }
    };
}

const HandleFlow = struct {
    const Value = bool;
    const unknown = false;
    const literal = false;
    t: *const tr.Translator,
    locals: [][]bool,
    results: [][]bool,
    fields: []bool,
    index: usize = 0,
    changed: bool = false,

    fn mark(p: *HandleFlow, dst: *bool, value: bool) void {
        if (value and !dst.*) {
            dst.* = true;
            p.changed = true;
        }
    }
    fn get(p: *HandleFlow, global: bool, i: u32) bool {
        if (global) return i < p.t.globals.len and p.fields[p.t.globals[i].sym];
        return i < p.locals[p.index].len and p.locals[p.index][i];
    }
    fn set(p: *HandleFlow, global: bool, i: u32, v: bool, _: i64) !void {
        if (global) {
            if (i < p.t.globals.len) p.mark(&p.fields[p.t.globals[i].sym], v);
        } else if (i < p.locals[p.index].len) p.mark(&p.locals[p.index][i], v);
    }
    fn argsTo(p: *HandleFlow, i: u32, args: []const bool) void {
        if (p.t.field_access.get(i)) |f| if (f.is_setter and args.len == 1) p.mark(&p.fields[f.sym], args[0]);
        for (args, p.locals[i][0..args.len]) |v, *dst| p.mark(dst, v);
    }
    fn targets(p: *HandleFlow, i: u32) []const u32 {
        return p.t.cg.sigFuncs(p.t.cg.canonical_type[i]);
    }
    fn arguments(p: *HandleFlow, op: I, args: []const bool, _: i64) !void {
        if (op == .call) p.argsTo(op.call, args) else for (p.targets(op.call_indirect.type_index)) |i| p.argsTo(i, args);
    }
    fn returned(p: *HandleFlow, i: u32, k: usize) bool {
        if (p.t.field_access.get(i)) |f| if (!f.is_setter) return p.fields[f.sym];
        return p.results[i][k];
    }
    fn result(p: *HandleFlow, op: I, k: usize) bool {
        if (op == .call) return p.returned(op.call, k);
        for (p.targets(op.call_indirect.type_index)) |i| if (p.returned(i, k)) return true;
        return false;
    }
    fn join(_: *HandleFlow, d: *bool, v: bool, _: i64) !void {
        d.* = d.* or v;
    }
    fn selectArms(_: *HandleFlow, x: bool, y: bool, _: i64) !bool {
        return x or y;
    }
    fn numeric(_: *HandleFlow, _: I, _: bool, _: bool, _: i64) !bool {
        return false;
    }
    fn boundary(_: *HandleFlow, _: bool, _: i64) void {}
};

fn flags(a: A, n: usize) ![]bool {
    const r = try a.alloc(bool, n);
    @memset(r, false);
    return r;
}

/// Opaque values flow only through copies. A numeric instruction starts a
/// new value even when its operand came from a handle-capable local.
const Handles = struct { locals: [][]bool, results: [][]bool };

fn handleLocals(t: *tr.Translator) tr.Error!?Handles {
    const a = t.arena();
    const locals = try a.alloc([]bool, t.funcs.len);
    const returns = try a.alloc([]bool, t.funcs.len);
    var p = HandleFlow{ .t = t, .locals = locals, .results = returns, .fields = try flags(a, t.a.vars.items.len) };
    for (t.globals) |g| p.mark(&p.fields[g.sym], nodes.AbiType.of(t.a.vars.items[g.sym].type_name) == .handle);
    for (t.funcs, 0..) |f, i| {
        const count = if (f.import != null) f.ty.params.len else @import("wasm_pass.zig").localCount(t.mod.codes[i - t.num_imported_funcs], f.ty.params.len);
        locals[i] = try flags(a, count);
        returns[i] = try flags(a, f.ty.results.len);
        if (!f.reachable or f.import == null or f.ty.results.len == 0) continue;
        if (t.field_access.get(@intCast(i))) |field| {
            // Field getters copy the raw CLR slot. Only an Int32 slot is
            // guaranteed to contain the Wasm i32 representation.
            p.mark(&p.fields[field.sym], f.ty.results[0] == .i32 and !std.mem.eql(u8, field.type_name, "SystemInt32") and !std.mem.eql(u8, field.type_name, "SystemBoolean"));
        } else if (nodes.parseSignature(f.import.?.name)) |sig| {
            p.mark(&returns[i][0], sig.returnsValue() and nodes.AbiType.of(sig.ret) == .handle);
        }
    }
    if (!p.changed) return null;
    var walk = Walk(HandleFlow){ .t = t, .pass = &p };
    defer walk.labels.deinit(t.gpa);
    while (p.changed) {
        p.changed = false;
        const imports = t.globals.len - t.mod.globals.len;
        for (t.mod.globals, t.globals[imports..]) |g, dst| {
            if (g.init.len == 1 and g.init[0] == .global_get) p.mark(&p.fields[dst.sym], p.get(true, g.init[0].global_get));
        }
        for (t.mod.codes, t.funcs[t.num_imported_funcs..], t.num_imported_funcs..) |code, f, i| {
            if (!f.reachable) continue;
            p.index = i;
            const outs = try flags(t.gpa, f.ty.results.len);
            defer t.gpa.free(outs);
            try walk.scan(code.body, &.{}, outs, 1, false);
            for (outs, returns[i]) |v, *dst| p.mark(dst, v);
        }
    }
    return .{ .locals = locals, .results = returns };
}

const Model = struct {
    const Invariants = @import("lower.zig").LoopInvariants;
    const Node = struct { first: usize = none, score: i64 = 0, bias_credit: i64 = 0, site: ?*const I = null };
    const Edge = struct { to: usize, next: usize, capacity: i64 };
    const none = std.math.maxInt(usize);
    const Value = struct { node: ?usize = null, cheap: bool = false, literal: bool = false, nonneg: bool = false, bits: ?u64 = null, flip_weight: i64 = std.math.maxInt(i64), local_source: ?usize = null };
    const unknown: Value = .{};
    const literal: Value = .{ .cheap = true, .literal = true };
    a: A,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    t: *tr.Translator,
    bases: []usize,
    returns: []Value,
    loops: std.ArrayList(struct { region: Invariants, weight: i64 }) = .empty,
    function: usize = 0,
    site: *const I = undefined,
    facts: @import("dataflow.zig").Analysis,

    fn edge(m: *Model, from: usize, to: usize, forward: i64, reverse: i64) !void {
        if (from == to) return;
        const first = m.edges.items.len;
        try m.edges.appendSlice(m.a, &.{ .{ .to = to, .next = m.nodes.items[from].first, .capacity = forward }, .{ .to = from, .next = m.nodes.items[to].first, .capacity = reverse } });
        m.nodes.items[from].first = first;
        m.nodes.items[to].first = first + 1;
    }
    fn charge(m: *Model, v: Value, cost: i64) void {
        if (v.node) |i| m.nodes.items[i].score += cost;
    }
    fn connect(m: *Model, node: usize, v: Value, weight: i64) !void {
        const cost = weight * @as(i64, if (v.nonneg) 1 else 4);
        const forward = switch (m.site.*) {
            // An immutable signed word can be widened, masked and converted
            // once in the preheader. All three operations are nontrapping.
            .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u => @min(cost, @min(weight, v.flip_weight) * 3),
            else => cost,
        };
        if (v.node) |src| try m.edge(node, src, forward, cost) else if (!v.cheap) {
            m.nodes.items[node].score -= forward;
        }
    }
    // A representation boundary cuts an edge; its weight is the cost of
    // converting the value. Dinic's residual source side minimizes the sum
    // of conversion costs and operator costs. The DFS path is explicit so
    // deeply unrolled expressions do not consume the translator call stack.
    fn solve(m: *Model) ![]usize {
        const n = m.nodes.items.len;
        const src = n;
        const sink = n + 1;
        try m.nodes.appendNTimes(m.a, .{}, 2);
        for (0..n) |i| {
            const cost = m.nodes.items[i].score;
            if (cost > 0) try m.edge(src, i, cost, 0) else if (cost < 0) try m.edge(i, sink, -cost, 0);
        }
        const level = try m.a.alloc(usize, n + 2);
        const queue = try m.a.alloc(usize, n + 2);
        const cursor = try m.a.alloc(usize, n + 2);
        const path = try m.a.alloc(usize, n + 2);
        while (true) {
            @memset(level, none);
            level[src] = 0;
            queue[0] = src;
            var len: usize = 1;
            var head: usize = 0;
            while (head < len) : (head += 1) {
                const u = queue[head];
                var i = m.nodes.items[u].first;
                while (i != none) {
                    const e = m.edges.items[i];
                    if (e.capacity > 0 and level[e.to] == none) {
                        level[e.to] = level[u] + 1;
                        queue[len] = e.to;
                        len += 1;
                    }
                    i = e.next;
                }
            }
            if (level[sink] == none) return level;
            for (m.nodes.items, cursor) |node, *c| c.* = node.first;
            var depth: usize = 0;
            var u = src;
            while (true) {
                if (u == sink) {
                    var pushed: i64 = std.math.maxInt(i64);
                    for (path[0..depth]) |i| pushed = @min(pushed, m.edges.items[i].capacity);
                    for (path[0..depth]) |i| {
                        m.edges.items[i].capacity -= pushed;
                        m.edges.items[i ^ 1].capacity += pushed;
                    }
                    depth = 0;
                    u = src;
                    continue;
                }
                const i = cursor[u];
                if (i == none) {
                    if (depth == 0) break;
                    depth -= 1;
                    const prev = path[depth];
                    u = m.edges.items[prev ^ 1].to;
                    cursor[u] = m.edges.items[prev].next;
                } else {
                    const e = m.edges.items[i];
                    if (e.capacity > 0 and level[e.to] == level[u] + 1) {
                        path[depth] = i;
                        depth += 1;
                        u = e.to;
                    } else cursor[u] = e.next;
                }
            }
        }
    }
    fn enterLoop(m: *Model, body: []const I, weight: i64) !void {
        var region = Invariants{ .writes = try std.DynamicBitSetUnmanaged.initEmpty(m.a, m.t.funcs[m.function].unsigned.len) };
        wasm.instruction.forEach(body, &region, Invariants.inspect);
        try m.loops.append(m.a, .{ .region = region, .weight = weight });
    }

    fn get(m: *Model, global: bool, i: u32) Value {
        if (global) return .{};
        var v = m.local(m.function, i);
        if (i < m.t.funcs[m.function].unsigned.len) v.local_source = m.bases[m.function] + i;
        if (!m.t.options.disable.loop_invariants) {
            for (m.loops.items) |loop| if (!loop.region.calls and i < loop.region.writes.capacity() and !loop.region.writes.isSet(i)) {
                v.flip_weight = loop.weight;
                break;
            };
        }
        return v;
    }
    fn local(m: *Model, f: usize, i: usize) Value {
        const fs = m.t.funcs[f].unsigned;
        return if (i < fs.len and fs[i]) .{ .node = m.bases[f] + i } else .{};
    }
    fn set(m: *Model, global: bool, i: u32, v: Value, w: i64) !void {
        const dst = m.get(global, i);
        if (dst.local_source) |j| m.nodes.items[j].bias_credit = w;
        if (dst.node) |n| try m.connect(n, v, w) else m.boundary(v, w);
    }
    fn arguments(m: *Model, op: I, args: []const Value, w: i64) !void {
        for (args, 0..) |v, i| {
            if (op == .call) {
                if (m.local(op.call, i).node) |n| {
                    try m.connect(n, v, w);
                    continue;
                }
            }
            m.boundary(v, w);
        }
    }
    fn result(m: *Model, op: I, k: usize) Value {
        return if (op == .call and k == 0) m.returns[op.call] else .{};
    }
    fn address(m: *Model, v: Value, w: i64) void {
        // Checked UInt32-to-Int32 conversion is also a valid bounds trap.
        m.charge(v, -w);
    }
    fn boundary(m: *Model, v: Value, w: i64) void {
        m.charge(v, -@as(i64, if (v.nonneg) 1 else 4) * w);
    }
    fn join(m: *Model, dst: *Value, v: Value, w: i64) !void {
        if (dst.node) |n| try m.connect(n, v, w) else m.boundary(v, w);
    }
    fn selectArms(m: *Model, x: Value, y: Value, w: i64) !Value {
        return m.web(x, y, w, 0, false);
    }
    fn web(m: *Model, x: Value, y: Value, w: i64, win: i64, shift: bool) !Value {
        const n = m.nodes.items.len;
        try m.nodes.append(m.a, .{ .site = m.site, .score = w * win });
        try m.connect(n, x, w);
        if (shift) m.boundary(y, w) else try m.connect(n, y, w);
        return .{ .node = n };
    }
    fn biasSaving(m: *Model, v: Value, w: i64) i64 {
        if (v.literal) return 0;
        var saved = @min(w, v.flip_weight);
        // The signed lowerer caches a local's sign-biased view. A
        // repeated read cannot claim another conversion per comparison.
        if (v.local_source) |j| {
            const credit = &m.nodes.items[j].bias_credit;
            saved = @min(saved, credit.*);
            credit.* -= saved;
        }
        return saved;
    }
    fn numeric(m: *Model, op: I, lhs: Value, rhs: Value, w: i64) !Value {
        const shift = switch (op) {
            .i32_shl, .i64_shl, .i32_shr_u, .i64_shr_u, .i32_rotl, .i64_rotl, .i32_rotr, .i64_rotr => true,
            else => false,
        };
        const win: i64 = switch (op) {
            .i32_add, .i64_add, .i32_sub, .i64_sub, .i32_mul, .i64_mul, .i32_and, .i64_and, .i32_or, .i64_or, .i32_xor, .i64_xor, .i32_shl, .i64_shl, .i32_eq, .i64_eq, .i32_ne, .i64_ne => 0,
            .i32_shr_u, .i64_shr_u => if (lhs.nonneg) 0 else if (rhs.literal) 1 else 4,
            .i32_rotl, .i64_rotl, .i32_rotr, .i64_rotr => 1,
            .i32_div_u, .i32_rem_u, .i64_div_u, .i64_rem_u => if (rhs.bits != null and rhs.bits.? != 0 and std.math.isPowerOfTwo(rhs.bits.?))
                @intFromBool((op == .i32_div_u or op == .i64_div_u) and !lhs.nonneg and rhs.bits.? > 1)
            else if (lhs.nonneg and rhs.nonneg) 0 else if (op == .i64_div_u or op == .i64_rem_u) 12 else 4,
            .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u, .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u => {
                const v = try m.web(lhs, rhs, w, 0, false);
                if (!(lhs.nonneg and rhs.nonneg)) {
                    // A signed comparison biases each nonliteral operand.
                    // Loop-invariant operands pay this cost in the preheader.
                    m.charge(v, m.biasSaving(lhs, w) + m.biasSaving(rhs, w));
                }
                return .{};
            },
            .i32_load, .i64_load, .i32_load8_u, .i64_load8_u, .i32_load16_u, .i64_load16_u, .i64_load32_u => {
                m.address(rhs, w);
                if (m.t.options.disable.unsigned_memory) return .{ .cheap = true };
                const n = m.nodes.items.len;
                // The load can enter either representation at the same
                // cost, even when its address forces eager materialization.
                try m.nodes.append(m.a, .{ .site = m.site });
                return .{ .node = n };
            },
            .i32_wrap_i64, .i64_extend_i32_u => {
                const n = m.nodes.items.len;
                try m.nodes.append(m.a, .{ .site = m.site });
                if (op == .i64_extend_i32_u) {
                    // An unsigned input widens to either Int64 or UInt64 in one extern.
                    if (!rhs.nonneg) m.charge(rhs, w);
                    if (rhs.node) |src| try m.edge(n, src, w, 0) else if (!rhs.cheap and !rhs.nonneg) {
                        m.nodes.items[n].score -= w;
                    }
                } else if (rhs.node) |src| try m.edge(src, n, w, 0);
                return .{ .node = n };
            },
            .i32_eqz, .i64_eqz => return .{},
            else => {
                m.boundary(lhs, w);
                m.boundary(rhs, w);
                return .{};
            },
        };
        const v = try m.web(lhs, rhs, w, win, shift);
        return switch (op) {
            .i32_eq, .i64_eq, .i32_ne, .i64_ne => .{},
            else => v,
        };
    }
};

// Weight a private callee in the same units as its callers. Recursive
// components are independent roots because their trip counts are unknown.
fn countCalls(t: *tr.Translator, body: []const I, w: i64, weights: []i64) void {
    for (body) |op| switch (op) {
        .call, .return_call => |i| if (i < t.funcs.len and !t.cg.recursive[i]) {
            weights[i] = @min(4096, weights[i] + w);
        },
        .loop => |b| countCalls(t, b.body, @min(4096, w * loopWeight(b.body)), weights),
        .block => |b| countCalls(t, b.body, w, weights),
        .if_ => |b| {
            countCalls(t, b.then_body, w, weights);
            if (b.else_body) |e| countCalls(t, e, w, weights);
        },
        else => {},
    };
}

pub fn select(t: *tr.Translator) tr.Error!void {
    if (!t.options.disable.dataflow) {
        try @import("dataflow.zig").globalAlignment(t);
        if (!t.options.disable.interproc_dataflow) try @import("dataflow.zig").analyzeInterproc(t);
    }
    const domains = !t.options.disable.unsigned_locals;
    const handles = if (domains) try handleLocals(t) else null;
    var scratch = std.heap.ArenaAllocator.init(t.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const n = t.funcs.len;
    var m = Model{ .a = a, .t = t, .bases = try a.alloc(usize, n), .returns = try a.alloc(Model.Value, n), .facts = .{} };
    @memset(m.returns, .{});
    const ops = try a.alloc(struct { start: usize, end: usize }, n);
    const incoming = try a.alloc(usize, n);
    const weights = try a.alloc(i64, n);
    @memset(weights, 0);
    @memset(incoming, 0);
    for (t.funcs, 0..) |f, i| {
        if (f.import != null or !f.reachable) continue;
        for (t.cg.directCallees(@intCast(i))) |j| if (!t.cg.recursive[j]) {
            incoming[j] += 1;
        };
        if (!domains) continue;
        m.bases[i] = m.nodes.items.len;
        try m.nodes.appendNTimes(a, .{}, f.unsigned.len);
        for (f.unsigned, f.local_types, 0..) |*v, ty, k| {
            const private = k >= f.ty.params.len or (!t.schedulerEntry(i) and !f.in_table and f.event_uses == 0);
            v.* = private and (ty == .i32 or ty == .i64) and !f.bool_locals[k] and !f.byte_locals[k] and f.short_locals[k] == null and !(handles != null and handles.?.locals[i][k]);
        }
        if (!t.schedulerEntry(i) and !f.tail_target and !f.forwards_ra and !f.in_table and f.event_uses == 0 and f.ty.results.len == 1 and
            (f.ty.results[0] == .i32 or f.ty.results[0] == .i64) and !(handles != null and handles.?.results[i][0]))
        {
            m.returns[i] = .{ .node = m.nodes.items.len };
            try m.nodes.append(a, .{});
        }
    }
    var queue: std.ArrayList(usize) = .empty;
    for (t.funcs, 0..) |f, i| if (f.reachable and incoming[i] == 0) try queue.append(a, i);
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const i = queue.items[head];
        if (t.funcs[i].import != null) continue;
        if (domains) countCalls(t, t.mod.codes[i - t.num_imported_funcs].body, @max(1, weights[i]), weights);
        for (t.cg.directCallees(@intCast(i))) |j| if (!t.cg.recursive[j]) {
            incoming[j] -= 1;
            if (incoming[j] == 0) try queue.append(a, j);
        };
    }
    for (queue.items) |i| {
        const f = &t.funcs[i];
        if (f.import != null or !f.reachable) continue;
        var flow_arena = std.heap.ArenaAllocator.init(t.gpa);
        defer flow_arena.deinit();
        const body = t.mod.codes[i - t.num_imported_funcs].body;
        m.function = i;
        m.facts = if (t.options.disable.dataflow) .{} else try @import("dataflow.zig").analyze(flow_arena.allocator(), t, f, body, t.options.disable.interproc_dataflow);
        if (!domains) continue;
        ops[i].start = m.nodes.items.len;
        const w = @max(1, weights[i]);
        for (m.nodes.items[m.bases[i]..][0..f.unsigned.len]) |*node| node.bias_credit = w;
        var walk = Walk(Model){ .t = t, .pass = &m, .max_weight = 4096 * w };
        defer walk.labels.deinit(t.gpa);
        const results = try a.alloc(Model.Value, f.ty.results.len);
        @memset(results, .{});
        if (results.len == 1) results[0] = m.returns[i];
        try walk.scan(body, &.{}, results, w, false);
        ops[i].end = m.nodes.items.len;
    }
    if (!domains) return;
    const side = try m.solve();
    for (t.funcs, 0..) |*f, i| {
        if (f.import != null or !f.reachable) continue;
        for (f.unsigned, 0..) |*v, k| v.* = v.* and side[m.bases[i] + k] != Model.none;
        if (m.returns[i].node) |r| if (side[r] != Model.none) {
            const ty = tr.uintType(f.ty.results[0]);
            f.unsigned_return = try t.a.declare(.{ .name = try t.name("__{s}_unsigned_result", .{f.name}), .type_name = ty, .init = if (f.ty.results[0] == .i32) .{ .uint32 = 0 } else .null_ });
        };
        for (m.nodes.items[ops[i].start..ops[i].end], ops[i].start..) |node, j| if (node.site) |site| {
            try f.unsigned_ops.put(t.arena(), site, side[j] != Model.none);
        };
    }
}
