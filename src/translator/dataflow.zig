//! Forward interpretation of the final structured Wasm body. Each label
//! meets the locals and carried operands of its reachable predecessors.
const std = @import("std");
const wasm = @import("wasm");
const tr = @import("translate.zig");
const I = wasm.Instruction;
const Ty = wasm.types.ValType;
const A = std.mem.Allocator;
const max32: u32 = std.math.maxInt(u32);
const signed_max = std.math.maxInt(i32);

pub const Fact = struct {
    const_val: ?u64 = null,
    known_zero: u64 = 0,
    u32_max: u32 = max32,
    u32_min: u32 = 0,
    nonneg: bool = false,
    fits_i32: bool = false,
    /// The unsigned word is <= this local (or < it when strict).
    upper_local: ?u32 = null,
    strict: bool = false,

    fn constant(ty: Ty, bits: u64) Fact {
        const value = if (ty == .i32 or ty == .f32) bits & max32 else bits;
        if (ty == .f32 or ty == .f64) return .{ .const_val = value };
        return .{
            .const_val = value,
            .known_zero = ~value,
            .nonneg = if (ty == .i32) value <= signed_max else value <= std.math.maxInt(i64),
            .fits_i32 = ty == .i32 or std.math.cast(i32, @as(i64, @bitCast(value))) != null,
            .u32_min = if (ty == .i32) @intCast(value) else 0,
            .u32_max = if (ty == .i32) @intCast(value) else max32,
        };
    }

    fn meet(a: Fact, b: Fact) Fact {
        return .{
            .const_val = if (a.const_val == b.const_val) a.const_val else null,
            .nonneg = a.nonneg and b.nonneg,
            .fits_i32 = a.fits_i32 and b.fits_i32,
            .known_zero = a.known_zero & b.known_zero,
            .u32_max = @max(a.u32_max, b.u32_max),
            .u32_min = @min(a.u32_min, b.u32_min),
            .upper_local = if (a.upper_local == b.upper_local) a.upper_local else null,
            .strict = a.upper_local != null and a.upper_local == b.upper_local and a.strict and b.strict,
        };
    }

    fn normalize(f: Fact, ty: Ty) Fact {
        var r = f;
        if (ty == .i32) {
            r.u32_max = @min(r.u32_max, @as(u32, @truncate(~r.known_zero)));
            if (r.nonneg) r.u32_max = @min(r.u32_max, signed_max);
            if (r.u32_min > r.u32_max) return .{};
            r.nonneg = r.u32_max <= signed_max;
            r.known_zero |= ~(@as(u64, max32) >> @clz(r.u32_max));
        } else if (ty == .i64) {
            r.nonneg = r.nonneg or r.known_zero >> 63 == 1;
            if (r.nonneg) r.known_zero |= @as(u64, 1) << 63;
            r.fits_i32 = r.fits_i32 or ~r.known_zero <= signed_max;
        }
        return r;
    }

    fn bound(n: u32) Fact {
        return (Fact{ .u32_max = n }).normalize(.i32);
    }
};

const Rel = enum {
    eq,
    ne,
    lt_s,
    ge_s,
    gt_s,
    le_s,
    lt_u,
    ge_u,
    gt_u,
    le_u,
    fn inverse(r: Rel) Rel {
        return switch (r) {
            .eq => .ne,
            .ne => .eq,
            .lt_s => .ge_s,
            .ge_s => .lt_s,
            .gt_s => .le_s,
            .le_s => .gt_s,
            .lt_u => .ge_u,
            .ge_u => .lt_u,
            .gt_u => .le_u,
            .le_u => .gt_u,
        };
    }
    fn swap(r: Rel) Rel {
        return switch (r) {
            .eq, .ne => r,
            .lt_s => .gt_s,
            .ge_s => .le_s,
            .gt_s => .lt_s,
            .le_s => .ge_s,
            .lt_u => .gt_u,
            .ge_u => .le_u,
            .gt_u => .lt_u,
            .le_u => .ge_u,
        };
    }
};

const Predicate = struct { local: u32, ty: Ty, rel: Rel, c: u64 = 0, other: ?u32 = null };
const Value = struct {
    fact: Fact = .{},
    local: ?u32 = null,
    /// An i32 address computed as (local + offset) modulo 2^32.
    base: ?u32 = null,
    offset: u32 = 0,
    pred: ?Predicate = null,
};
const Stack = std.ArrayList(Value);

fn pop(stack: *Stack) Value {
    return stack.pop() orelse .{};
}

// Intersect the unsigned intervals implied by an ordered pair. A signed
// ordering gives the same bounds when both operands are nonnegative.
fn refinePair(lo: *Fact, hi: *Fact, strict: bool) void {
    const delta: u32 = @intFromBool(strict);
    if (lo.u32_min > hi.u32_max or (strict and lo.u32_min == hi.u32_max)) return;
    lo.u32_max = @min(lo.u32_max, hi.u32_max -| delta);
    hi.u32_min = @max(hi.u32_min, lo.u32_min +| delta);
    lo.* = lo.normalize(.i32);
    hi.* = hi.normalize(.i32);
}

fn condition(c: Value) Value {
    if (c.pred == null and c.local != null) return .{ .fact = c.fact, .pred = .{ .local = c.local.?, .ty = .i32, .rel = .ne, .c = 0 } };
    return c;
}

// Refine each selected operand under the predicate that selects it. This
// also handles clamping one operand against a literal and reversed arms.
fn selectFact(a: Value, b: Value, c: Value, locals: []Fact) Value {
    if (c.fact.const_val) |n| return if (n != 0) a else b;
    const p = c.pred orelse return .{ .fact = a.fact.meet(b.fact) };
    if (p.ty == .i32) {
        const a_rhs = if (p.other) |i| a.local == i else a.fact.const_val == p.c;
        const b_rhs = if (p.other) |i| b.local == i else b.fact.const_val == p.c;
        const direct = a.local == p.local and b_rhs;
        const swapped = b.local == p.local and a_rhs;
        if (direct or swapped) {
            const r = if (direct) p.rel else p.rel.swap();
            const nonneg = a.fact.nonneg and b.fact.nonneg;
            const min = r == .lt_u or r == .le_u or (nonneg and (r == .lt_s or r == .le_s));
            const max = r == .gt_u or r == .ge_u or (nonneg and (r == .gt_s or r == .ge_s));
            if (min or max) {
                var f = a.fact.meet(b.fact);
                if (min) f.u32_max = @min(a.fact.u32_max, b.fact.u32_max) else f.u32_min = @max(a.fact.u32_min, b.fact.u32_min);
                return .{ .fact = f.normalize(.i32) };
            }
        }
    }
    const saved = locals[p.local];
    const other = if (p.other) |i| locals[i] else Fact{};
    refine(locals, c, true);
    const yes = if (a.local) |i| locals[i] else a.fact;
    locals[p.local] = saved;
    if (p.other) |i| locals[i] = other;
    refine(locals, c, false);
    const no = if (b.local) |i| locals[i] else b.fact;
    locals[p.local] = saved;
    if (p.other) |i| locals[i] = other;
    return .{ .fact = yes.meet(no) };
}

fn refine(locals: []Fact, cond: Value, yes: bool) void {
    const p = cond.pred orelse return;
    if (p.local >= locals.len) return;
    const r = if (yes) p.rel else p.rel.inverse();
    const f = &locals[p.local];
    if (p.other) |other| {
        if (p.ty != .i32 or other == p.local) return;
        const g = &locals[other];
        if (r == .lt_s or r == .le_s) g.nonneg = g.nonneg or f.nonneg;
        if (r == .gt_s or r == .ge_s) f.nonneg = f.nonneg or g.nonneg;
        // Track an order established on this edge. Disequality strengthens
        // an existing non-strict bound, including one implied by intervals.
        const forward = r == .lt_u or r == .le_u or ((r == .lt_s or r == .le_s) and f.nonneg and g.nonneg) or
            (r == .ne and (f.upper_local == other or f.u32_max <= g.u32_min));
        const backward = r == .gt_u or r == .ge_u or ((r == .gt_s or r == .ge_s) and f.nonneg and g.nonneg) or
            (r == .ne and (g.upper_local == p.local or g.u32_max <= f.u32_min));
        if (forward) {
            f.upper_local = other;
            f.strict = r == .lt_u or r == .lt_s or r == .ne;
            refinePair(f, g, f.strict);
        } else if (backward) {
            g.upper_local = p.local;
            g.strict = r == .gt_u or r == .gt_s or r == .ne;
            refinePair(g, f, g.strict);
        }
        switch (r) {
            .eq => {
                const lower = @max(f.u32_min, g.u32_min);
                const upper = @min(f.u32_max, g.u32_max);
                if (lower > upper) return;
                f.u32_min = lower;
                g.u32_min = lower;
                f.u32_max = upper;
                g.u32_max = upper;
                f.* = f.normalize(.i32);
                g.* = g.normalize(.i32);
            },
            else => {},
        }
        return;
    }
    if (r == .eq) {
        if (p.ty == .i32 and (p.c < f.u32_min or p.c > f.u32_max)) return;
        f.* = Fact.constant(p.ty, p.c);
        return;
    }
    if (p.ty != .i32 and p.ty != .i64) return;
    const c: i64 = if (p.ty == .i32) @as(i32, @bitCast(@as(u32, @truncate(p.c)))) else @bitCast(p.c);
    if ((r == .ge_s and c >= 0) or (r == .gt_s and c >= -1)) f.nonneg = true;
    if (p.ty == .i32) {
        const n: u32 = @truncate(p.c);
        const limit: u32 = switch (r) {
            .lt_u => n -| 1,
            .le_u => n,
            .ne => if (n == f.u32_max) n -| 1 else max32,
            .lt_s => if (f.nonneg and c > 0) n - 1 else max32,
            .le_s => if (f.nonneg and c >= 0) n else max32,
            else => max32,
        };
        const lower: u32 = switch (r) {
            .gt_u => n +| 1,
            .ge_u => n,
            .ne => if (n == f.u32_min) n +| 1 else 0,
            .gt_s => if (c >= 0) n +| 1 else 0,
            .ge_s => if (c >= 0) n else 0,
            else => 0,
        };
        if (@max(f.u32_min, lower) > @min(f.u32_max, limit)) return;
        f.u32_min = @max(f.u32_min, lower);
        f.u32_max = @min(f.u32_max, limit);
    } else if ((r == .lt_u or r == .le_u) and p.c <= signed_max) {
        f.nonneg = true;
        f.fits_i32 = true;
    }
    f.* = f.normalize(p.ty);
}

const Snapshots = std.AutoHashMapUnmanaged(*const I, []Fact);
pub const Analysis = struct {
    headers: Snapshots = .empty,
    exits: Snapshots = .empty,
    then_entries: Snapshots = .empty,
    else_entries: Snapshots = .empty,
    values: std.AutoHashMapUnmanaged(*const I, Fact) = .empty,
    guards: std.AutoHashMapUnmanaged(*const I, u32) = .empty,
};

fn merge(dst: []Fact, incoming: []const Fact, widen: bool) bool {
    var changed = false;
    for (dst, incoming) |*old, new| {
        var joined = old.meet(new);
        if (widen and joined.u32_max > old.u32_max) {
            // The finite storage-width thresholds retain byte and halfword
            // inductions while bounding the number of widening iterations.
            for ([_]u32{ 255, 65535, signed_max, max32 }) |limit| if (joined.u32_max <= limit) {
                joined.u32_max = limit;
                break;
            };
        }
        if (widen and joined.u32_min < old.u32_min) joined.u32_min = 0;
        if (old.upper_local orelse new.upper_local) |limit| {
            // A literal initial value can satisfy the loop-carried relation
            // even though the relation was first discovered on a backedge.
            if ((old.upper_local == limit or old.u32_max <= dst[limit].u32_min) and
                (new.upper_local == limit or new.u32_max <= incoming[limit].u32_min))
            {
                joined.upper_local = limit;
                joined.u32_max = @min(joined.u32_max, @max(dst[limit].u32_max, incoming[limit].u32_max));
                joined = joined.normalize(.i32);
            }
        }
        changed = changed or !std.meta.eql(old.*, joined);
        old.* = joined;
    }
    return changed;
}

// An absent label state denotes an unreachable edge. A branch carries the
// suffix of the source operand stack matching the target's result arity.
const Join = struct {
    arity: usize,
    locals: ?[]Fact = null,
    results: []Fact = &.{},
    fn add(j: *Join, a: A, locals: []const Fact, stack: []const Value) A.Error!void {
        if (j.locals) |dst| {
            _ = merge(dst, locals, false);
            for (j.results, 0..) |*r, i| r.* = r.meet(carried(stack, j.arity, i));
        } else {
            j.locals = try a.dupe(Fact, locals);
            j.results = try a.alloc(Fact, j.arity);
            for (j.results, 0..) |*r, i| r.* = carried(stack, j.arity, i);
        }
    }
    fn carried(stack: []const Value, arity: usize, i: usize) Fact {
        return if (stack.len >= arity - i) stack[stack.len - (arity - i)].fact else .{};
    }
    fn deinit(j: Join, a: A) void {
        if (j.locals) |s| a.free(s);
        a.free(j.results);
    }
};

const Interproc = struct {
    param_eligible: []const bool,
    queued: []bool,
    visits: []u8,
    work: *std.ArrayList(usize),
    work_alloc: A,
};

const Pass = struct {
    t: *tr.Translator,
    scratch: A,
    arena: A,
    result: Analysis = .{},
    call_facts: bool = false,
    interproc: ?Interproc = null,
    collect_returns: bool = false,
    alignment_changed: ?*bool = null,
    memory_limit: u32 = signed_max,
    labels: std.ArrayList(*Join) = .empty,

    fn save(p: *Pass, map: *Snapshots, site: *const I, locals: []const Fact) ![]Fact {
        const slot = try map.getOrPut(p.arena, site);
        if (!slot.found_existing) slot.value_ptr.* = try p.arena.dupe(Fact, locals) else _ = merge(slot.value_ptr.*, locals, false);
        return slot.value_ptr.*;
    }
    fn branch(p: *Pass, d: u32, ls: []const Fact, stack: Stack) !void {
        if (d < p.labels.items.len) try p.labels.items[p.labels.items.len - 1 - d].add(p.scratch, ls, stack.items);
    }
    fn arity(p: *Pass, bt: wasm.types.BlockType) usize {
        return switch (bt) {
            .empty => 0,
            .value => 1,
            .type_index => |i| if (i < p.t.mod.types_.len) p.t.mod.types_[i].results.len else 0,
        };
    }
    fn observe(p: *Pass, site: *const I, f: Fact) !void {
        const g = try p.result.values.getOrPut(p.arena, site);
        g.value_ptr.* = if (g.found_existing) g.value_ptr.meet(f) else f;
    }
    // Analyze only the operands visible inside this region.
    // Values below the region survive by value, but a local they referenced
    // may have changed inside it. Drop that provenance on return.
    fn structured(p: *Pass, site: *const I, locals: []Fact, stack: *Stack, prefix: *?*const I) tr.Error!bool {
        const ins = site.*;
        const bt = switch (ins) {
            .block, .loop => |b| b.bt,
            .try_, .try_table => |b| b.bt,
            .if_ => |b| b.bt,
            else => unreachable,
        };
        const c = if (ins == .if_) condition(pop(stack)) else Value{};
        const params = if (bt == .type_index and bt.type_index < p.t.mod.types_.len) p.t.mod.types_[bt.type_index].params.len else 0;
        for (0..params) |_| _ = pop(stack);
        var exit = Join{ .arity = p.arity(bt) };
        defer exit.deinit(p.scratch);
        var body: Stack = .empty;
        defer body.deinit(p.scratch);
        if (ins == .loop) {
            const header = try p.save(&p.result.headers, site, locals);
            var round: usize = 0;
            while (true) : (round += 1) {
                @memcpy(locals, header);
                body.clearRetainingCapacity();
                try body.appendNTimes(p.scratch, .{}, params);
                var back = Join{ .arity = 0 };
                defer back.deinit(p.scratch);
                try p.labels.append(p.scratch, &back);
                var loop_prefix: ?*const I = site;
                const falls = try p.scan(ins.loop.body, locals, &body, &loop_prefix);
                _ = p.labels.pop();
                if (falls) try exit.add(p.scratch, locals, body.items);
                if (back.locals == null or !merge(header, back.locals.?, round >= 2)) break;
            }
        } else {
            try body.appendNTimes(p.scratch, .{}, params);
            try p.labels.append(p.scratch, &exit);
            defer _ = p.labels.pop();
            if (ins == .if_) {
                const no = try p.scratch.dupe(Fact, locals);
                defer p.scratch.free(no);
                if (c.fact.const_val == null or c.fact.const_val.? != 0) {
                    refine(locals, c, true);
                    _ = try p.save(&p.result.then_entries, site, locals);
                    if (try p.scan(ins.if_.then_body, locals, &body, prefix)) try exit.add(p.scratch, locals, body.items);
                }
                if (c.fact.const_val == null or c.fact.const_val.? == 0) {
                    refine(no, c, false);
                    body.clearRetainingCapacity();
                    try body.appendNTimes(p.scratch, .{}, params);
                    if (ins.if_.else_body != null) _ = try p.save(&p.result.else_entries, site, no);
                    if (try p.scan(ins.if_.else_body orelse &.{}, no, &body, prefix)) try exit.add(p.scratch, no, body.items);
                }
            } else if (ins == .try_ or ins == .try_table) {
                const protected = if (ins == .try_) ins.try_ else ins.try_table;
                if (try p.scan(protected.body, locals, &body, prefix)) try exit.add(p.scratch, locals, body.items);
                for (protected.catches) |clause| {
                    // Any throwing operation may enter the handler with its current locals.
                    @memset(locals, .{});
                    body.clearRetainingCapacity();
                    const payload = if (clause.tag) |tag| try p.t.tagParams(tag) else &.{};
                    try body.appendNTimes(p.scratch, .{}, payload.len + @intFromBool(clause.with_ref));
                    switch (clause.target) {
                        .body => |handler| if (try p.scan(handler, locals, &body, prefix)) try exit.add(p.scratch, locals, body.items),
                        .label => |d| if (d < p.labels.items.len - 1) try p.branch(d + 1, locals, body),
                    }
                }
            } else if (try p.scan(ins.block.body, locals, &body, prefix)) try exit.add(p.scratch, locals, body.items);
        }
        const ls = exit.locals orelse return false;
        @memcpy(locals, ls);
        _ = try p.save(&p.result.exits, site, ls);
        for (stack.items) |*v| {
            v.local = null;
            v.base = null;
            v.pred = null;
            v.fact.upper_local = null;
            v.fact.strict = false;
        }
        for (exit.results) |f| try stack.append(p.scratch, .{ .fact = f });
        if (exit.results.len == 1) try p.observe(site, exit.results[0]);
        return true;
    }

    fn scan(p: *Pass, code: []const I, locals: []Fact, stack: *Stack, prefix: *?*const I) tr.Error!bool {
        for (code) |*site| {
            const ins = site.*;
            // Only the first access on the loop's unavoidable entry path may
            // donate a trapping check to the preheader.
            const entry_loop = prefix.*;
            if (!safeBeforeGuard(ins)) prefix.* = null;
            const value: Value = switch (ins) {
                .block, .loop, .if_, .try_, .try_table => {
                    if (!try p.structured(site, locals, stack, prefix)) return false;
                    continue;
                },
                .br => |d| {
                    try p.branch(d, locals, stack.*);
                    return false;
                },
                .br_table => |table| {
                    _ = pop(stack);
                    try p.branch(table.default, locals, stack.*);
                    for (table.labels) |d| try p.branch(d, locals, stack.*);
                    return false;
                },
                .br_if => |d| {
                    const c = condition(pop(stack));
                    if (c.fact.const_val == null or c.fact.const_val.? != 0) {
                        const saved = if (c.pred) |q| locals[q.local] else Fact{};
                        const other = if (c.pred) |q| q.other else null;
                        const saved_other = if (other) |i| locals[i] else Fact{};
                        refine(locals, c, true);
                        try p.branch(d, locals, stack.*);
                        if (c.pred) |q| locals[q.local] = saved;
                        if (other) |i| locals[i] = saved_other;
                    }
                    if (c.fact.const_val != null and c.fact.const_val.? != 0) return false;
                    refine(locals, c, false);
                    _ = try p.save(&p.result.exits, site, locals);
                    continue;
                },
                .throw_, .throw_ref, .rethrow, .unreachable_ => {
                    return false;
                },
                .return_ => {
                    if (p.collect_returns and p.labels.items.len != 0)
                        try p.labels.items[0].add(p.scratch, locals, stack.items);
                    return false;
                },
                .return_call => |i| {
                    if (p.collect_returns and p.labels.items.len != 0) {
                        const dst = p.labels.items[0];
                        if (i < p.t.funcs.len) {
                            const callee = &p.t.funcs[i];
                            const rets = if (!p.t.options.disable.interproc_dataflow) callee.return_facts else null;
                            var tmp: Stack = .empty;
                            defer tmp.deinit(p.scratch);
                            for (0..dst.arity) |k| try tmp.append(p.scratch, .{ .fact = if (rets != null and k < rets.?.len) rets.?[k] else .{} });
                            try dst.add(p.scratch, locals, tmp.items);
                        } else {
                            var tmp: Stack = .empty;
                            defer tmp.deinit(p.scratch);
                            try tmp.appendNTimes(p.scratch, .{}, dst.arity);
                            try dst.add(p.scratch, locals, tmp.items);
                        }
                    }
                    return false;
                },
                .return_call_indirect => {
                    if (p.collect_returns and p.labels.items.len != 0) {
                        const dst = p.labels.items[0];
                        var tmp: Stack = .empty;
                        defer tmp.deinit(p.scratch);
                        try tmp.appendNTimes(p.scratch, .{}, dst.arity);
                        try dst.add(p.scratch, locals, tmp.items);
                    }
                    return false;
                },
                .nop => continue,
                .data_drop => {
                    continue;
                },
                .drop => {
                    _ = pop(stack);
                    continue;
                },
                .local_get => |i| blk: {
                    if (i >= locals.len) break :blk .{};
                    var f = locals[i];
                    if (f.upper_local) |j| {
                        f.u32_max = @min(f.u32_max, locals[j].u32_max -| @intFromBool(f.strict));
                        f = f.normalize(.i32);
                    }
                    break :blk .{ .fact = f, .local = i };
                },
                .local_set, .local_tee => |i| blk: {
                    var v = pop(stack);
                    // Bounds describe current local values. A write changes
                    // their meaning even when the bounded word is unchanged.
                    for (locals) |*l| if (l.upper_local == i) {
                        l.upper_local = null;
                        l.strict = false;
                    };
                    if (v.fact.upper_local == i) {
                        v.fact.upper_local = null;
                        v.fact.strict = false;
                    }
                    if (i < locals.len) locals[i] = v.fact;
                    for (stack.items) |*old| {
                        if (old.local == i) old.local = null;
                        if (old.base == i) old.base = null;
                        if (old.fact.upper_local == i) {
                            old.fact.upper_local = null;
                            old.fact.strict = false;
                        }
                        if (old.pred != null and (old.pred.?.local == i or old.pred.?.other == i)) old.pred = null;
                    }
                    if (ins == .local_set) continue;
                    break :blk .{ .fact = v.fact, .local = if (i < locals.len) i else null };
                },
                .global_get => |i| if (i >= p.t.globals.len) .{} else if (p.t.globals[i].constant) |bits| .{ .fact = Fact.constant(p.t.globals[i].ty, bits) } else .{ .fact = (Fact{ .known_zero = p.t.globals[i].aligned_zero }).normalize(p.t.globals[i].ty) },
                .global_set => |i| {
                    const v = pop(stack);
                    if (p.alignment_changed) |changed| if (i < p.t.globals.len) {
                        const mask = &p.t.globals[i].aligned_zero;
                        const both = mask.* & @as(u32, @truncate(v.fact.known_zero));
                        changed.* = changed.* or mask.* != both;
                        mask.* = both;
                    };
                    continue;
                },
                .i32_const => |n| .{ .fact = Fact.constant(.i32, @as(u32, @bitCast(n))) },
                .i64_const => |n| .{ .fact = Fact.constant(.i64, @bitCast(n)) },
                .f32_const => |n| .{ .fact = Fact.constant(.f32, @as(u32, @bitCast(n))) },
                .f64_const => |n| .{ .fact = Fact.constant(.f64, @bitCast(n)) },
                .select, .select_t => blk: {
                    const c = pop(stack);
                    const b = pop(stack);
                    const a = pop(stack);
                    break :blk selectFact(a, b, condition(c), locals);
                },
                .call, .call_indirect => {
                    const i = if (ins == .call) ins.call else ins.call_indirect.type_index;
                    const ty = if (ins == .call) (if (i < p.t.funcs.len) p.t.funcs[i].ty else return false) else t: {
                        _ = pop(stack);
                        break :t if (i < p.t.mod.types_.len) p.t.mod.types_[i] else return false;
                    };
                    if (ins == .call and ty.params.len != 0 and stack.items.len >= ty.params.len) {
                        const callee = &p.t.funcs[i];
                        if (p.interproc) |ip| {
                            if (ip.param_eligible[i]) {
                                const first = callee.parameter_facts == null;
                                if (first) callee.parameter_facts = try p.t.arena().alloc(Fact, ty.params.len);
                                var changed = first;
                                const widen = ip.visits[i] >= 2;
                                const drop_bits = ip.visits[i] >= 4;
                                for (callee.parameter_facts.?, stack.items[stack.items.len - ty.params.len ..], ty.params) |*dst, v, param_ty| {
                                    var f = v.fact;
                                    f.const_val = null;
                                    f.upper_local = null;
                                    f.strict = false;
                                    f = f.normalize(param_ty);
                                    if (first) {
                                        dst.* = f;
                                        continue;
                                    }
                                    var joined = dst.meet(f);
                                    if (widen and joined.u32_max > dst.u32_max) {
                                        for ([_]u32{ 255, 65535, signed_max, max32 }) |limit| if (joined.u32_max <= limit) {
                                            joined.u32_max = limit;
                                            break;
                                        };
                                    }
                                    if (widen and joined.u32_min < dst.u32_min) joined.u32_min = 0;
                                    if (drop_bits and !std.meta.eql(dst.*, joined)) joined = .{};
                                    joined = joined.normalize(param_ty);
                                    if (!std.meta.eql(dst.*, joined)) {
                                        dst.* = joined;
                                        changed = true;
                                    }
                                }
                                if (changed and !ip.queued[i]) {
                                    ip.queued[i] = true;
                                    try ip.work.append(ip.work_alloc, i);
                                }
                            }
                        } else if (p.call_facts and callee.import == null and !p.t.schedulerEntry(i) and !callee.tail_target and !callee.in_table and callee.event_uses == 0 and !p.t.cg.recursive[i]) {
                            const first = callee.parameter_facts == null;
                            if (first) callee.parameter_facts = try p.t.arena().alloc(Fact, ty.params.len);
                            for (callee.parameter_facts.?, stack.items[stack.items.len - ty.params.len ..]) |*dst, v| {
                                // Argument provenance belongs to the caller. Only
                                // representation-independent scalar bounds cross.
                                var f = v.fact;
                                f.const_val = null;
                                f.upper_local = null;
                                f.strict = false;
                                dst.* = if (first) f else dst.meet(f);
                            }
                        }
                    }
                    for (ty.params) |_| _ = pop(stack);
                    if (ins == .call and !p.t.options.disable.interproc_dataflow and i < p.t.funcs.len) {
                        if (p.t.funcs[i].return_facts) |rets| {
                            if (rets.len == ty.results.len) {
                                for (rets) |rf| try stack.append(p.scratch, .{ .fact = rf });
                                if (rets.len == 1) try p.observe(site, rets[0]);
                                continue;
                            }
                        }
                    }
                    for (ty.results) |_| try stack.append(p.scratch, .{});
                    continue;
                },
                .memory_size => .{ .fact = Fact.bound(p.t.max_pages) },
                .memory_grow => blk: {
                    _ = pop(stack);
                    break :blk .{};
                },
                .elem_drop => continue,
                .ref_null, .ref_func, .table_size => .{},
                .ref_is_null, .table_get => blk: {
                    _ = pop(stack);
                    break :blk .{};
                },
                .table_grow => blk: {
                    _ = pop(stack);
                    _ = pop(stack);
                    break :blk .{};
                },
                .table_set => {
                    _ = pop(stack);
                    _ = pop(stack);
                    continue;
                },
                .table_copy, .table_init, .table_fill => {
                    _ = pop(stack);
                    _ = pop(stack);
                    _ = pop(stack);
                    continue;
                },
                .memory_copy, .memory_fill, .memory_init => {
                    const size = pop(stack);
                    const src = pop(stack);
                    const dst = pop(stack);
                    if (p.t.memory64) continue;
                    const length = p.memory_limit;
                    accessed(locals, dst, length -| size.fact.u32_min);
                    if (ins == .memory_copy) accessed(locals, src, length -| size.fact.u32_min);
                    accessed(locals, size, length -| @max(dst.fact.u32_min, if (ins == .memory_copy) src.fact.u32_min else 0));
                    continue;
                },
                .simd, .pack_words => blk: {
                    for (0..@import("wasm_pass.zig").pureInputs(ins).?) |_| _ = pop(stack);
                    break :blk .{};
                },
                .atomic => return false,
                inline else => |arg, tag| blk: {
                    const name = comptime @tagName(tag);
                    if (comptime @TypeOf(arg) == wasm.instruction.MemArg) {
                        const store = comptime std.mem.startsWith(u8, name[4..], "store");
                        if (store) _ = pop(stack);
                        const address = pop(stack);
                        if (!p.t.memory64 and arg.offset <= signed_max) {
                            if (address.local) |l| if (entry_loop) |loop| if (arg.offset != 0) try p.result.guards.put(p.arena, loop, l);
                            const bytes = comptime if (std.mem.indexOf(u8, name[4..], "8") != null) 1 else if (std.mem.indexOf(u8, name[4..], "16") != null) 2 else if (std.mem.indexOf(u8, name[4..], "32") != null or name[1] == '3') 4 else 8;
                            accessed(locals, address, p.memory_limit -| bytes -| @as(u32, @intCast(arg.offset)));
                        }
                        if (store) continue;
                        break :blk .{ .fact = loadFact(name) };
                    }
                    break :blk numeric(name, stack);
                },
            };
            try stack.append(p.scratch, value);
            try p.observe(site, value.fact);
        }
        return true;
    }
};

pub fn analyze(arena: A, t: *tr.Translator, f: *const tr.Func, body: []const I, call_facts: bool) !Analysis {
    var p = Pass{ .arena = arena, .scratch = t.gpa, .t = t, .call_facts = call_facts };
    return scanFunction(&p, f, body);
}

fn accessed(locals: []Fact, v: Value, max: u32) void {
    const i = v.local orelse v.base orelse return;
    const f = &locals[i];
    // Translate the successful address interval [0,max] back into the
    // base's domain. It may straddle zero after modular subtraction.
    const lo = 0 -% v.offset;
    const hi = max -% v.offset;
    if (lo <= hi) {
        if (lo > f.u32_max or hi < f.u32_min) return;
        f.u32_min = @max(f.u32_min, lo);
        f.u32_max = @min(f.u32_max, hi);
    } else if (f.u32_max < lo) {
        if (f.u32_min > hi) return;
        f.u32_max = @min(f.u32_max, hi);
    } else if (f.u32_min > hi) {
        f.u32_min = @max(f.u32_min, lo);
    }
    f.* = f.normalize(.i32);
}

fn memoryLimit(t: *tr.Translator) u32 {
    const mem = t.mem orelse return signed_max;
    const slot = t.a.vars.items[mem];
    if (slot.is_export or slot.sync != null) return signed_max;
    var fields = t.field_access.valueIterator();
    while (fields.next()) |f| if (f.sym == mem and f.is_setter) return signed_max;
    for (t.mod.imports) |imp| if (std.mem.indexOf(u8, imp.name, "__SetProgramVariable__") != null or std.mem.indexOf(u8, imp.name, "Ref") != null) return signed_max;
    return t.max_pages << 16;
}

fn scanFunction(p: *Pass, f: *const tr.Func, body: []const I) !Analysis {
    const t = p.t;
    p.memory_limit = memoryLimit(t);
    defer p.labels.deinit(t.gpa);
    const locals = try t.gpa.alloc(Fact, f.locals.len);
    defer t.gpa.free(locals);
    for (locals, f.local_types, 0..) |*fact, ty, i| fact.* = if (i < f.ty.params.len or ty == .v128) .{} else Fact.constant(ty, 0);
    if (f.parameter_facts) |params| @memcpy(locals[0..params.len], params);
    var ret_join = Join{ .arity = f.ty.results.len };
    defer ret_join.deinit(t.gpa);
    if (p.collect_returns) try p.labels.append(t.gpa, &ret_join);
    var stack: Stack = .empty;
    defer stack.deinit(t.gpa);
    var prefix: ?*const I = null;
    const falls = try p.scan(body, locals, &stack, &prefix);
    if (p.collect_returns) {
        if (falls) try ret_join.add(t.gpa, locals, stack.items);
        if (ret_join.locals != null and f.ty.results.len != 0) {
            const out = try t.arena().alloc(Fact, f.ty.results.len);
            for (out, ret_join.results, f.ty.results) |*dst, r, ty| {
                var clean = r;
                clean.const_val = null;
                clean.upper_local = null;
                clean.strict = false;
                dst.* = clean.normalize(ty);
            }
            @constCast(f).return_facts = out;
        }
    }
    return p.result;
}

/// Interprocedural fixed-point parameter and return bounds across direct calls,
/// including recursive SCCs whose members are not externally callable.
pub fn analyzeInterproc(t: *tr.Translator) !void {
    const n = t.funcs.len;
    if (n == 0) return;
    var scratch = std.heap.ArenaAllocator.init(t.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    // Callee-first order from Tarjan SCC numbering.
    var order: std.ArrayList(usize) = .empty;
    for (t.funcs, 0..) |f, i| {
        if (f.import == null and f.reachable) try order.append(a, i);
    }
    std.mem.sort(usize, order.items, t.cg.scc, struct {
        fn less(scc: []u32, x: usize, y: usize) bool {
            return scc[x] < scc[y];
        }
    }.less);

    // Phase 1: conservative bottom-up return facts under top parameter facts.
    for (order.items) |i| {
        const f = &t.funcs[i];
        if (f.ty.results.len == 0) continue;
        var flow_arena = std.heap.ArenaAllocator.init(t.gpa);
        defer flow_arena.deinit();
        var p = Pass{ .arena = flow_arena.allocator(), .scratch = t.gpa, .t = t, .collect_returns = true };
        _ = try scanFunction(&p, f, t.mod.codes[i - t.num_imported_funcs].body);
    }

    // Phase 2: monotone worklist fixed-point for parameter facts.
    const param_eligible = try a.alloc(bool, n);
    const queued = try a.alloc(bool, n);
    const visits = try a.alloc(u8, n);
    @memset(param_eligible, false);
    @memset(queued, false);
    @memset(visits, 0);
    var work: std.ArrayList(usize) = .empty;
    for (t.funcs, 0..) |f, i| {
        if (f.import != null or !f.reachable) continue;
        const eligible = !t.schedulerEntry(i) and !f.tail_target and !f.in_table and f.event_uses == 0 and t.mod.start != @as(u32, @intCast(i)) and f.ty.params.len != 0;
        param_eligible[i] = eligible;
        if (!eligible) {
            queued[i] = true;
            try work.append(a, i);
        }
    }
    while (work.pop()) |i| {
        queued[i] = false;
        visits[i] +|= 1;
        const f = &t.funcs[i];
        var flow_arena = std.heap.ArenaAllocator.init(t.gpa);
        defer flow_arena.deinit();
        var p = Pass{
            .arena = flow_arena.allocator(),
            .scratch = t.gpa,
            .t = t,
            .interproc = .{
                .param_eligible = param_eligible,
                .queued = queued,
                .visits = visits,
                .work = &work,
                .work_alloc = a,
            },
        };
        _ = try scanFunction(&p, f, t.mod.codes[i - t.num_imported_funcs].body);
    }

    // Phase 3: refine return facts once under the converged parameter facts.
    for (order.items) |i| {
        const f = &t.funcs[i];
        if (f.ty.results.len == 0) continue;
        var flow_arena = std.heap.ArenaAllocator.init(t.gpa);
        defer flow_arena.deinit();
        var p = Pass{ .arena = flow_arena.allocator(), .scratch = t.gpa, .t = t, .collect_returns = true };
        _ = try scanFunction(&p, f, t.mod.codes[i - t.num_imported_funcs].body);
    }
}

/// Inductive low bits of a private mutable global, such as an aligned
/// stack pointer. Each reachable write must preserve every surviving bit.
pub fn globalAlignment(t: *tr.Translator) !void {
    for (t.mod.imports) |imp| if (std.mem.indexOf(u8, imp.name, "__SetProgramVariable__") != null) return;
    const first = t.globals.len - t.mod.globals.len;
    for (t.mod.globals, t.globals[first..]) |g, *dst| {
        if (g.ty.mut != .mutable or g.init.len != 1 or g.init[0] != .i32_const) continue;
        const x: u32 = @bitCast(g.init[0].i32_const);
        dst.aligned_zero = ~x & (x -% 1);
    }
    for (t.mod.exports) |e| if (e.desc == .global and e.desc.global < t.globals.len) {
        t.globals[e.desc.global].aligned_zero = 0;
    };
    var fields = t.field_access.valueIterator();
    while (fields.next()) |field| for (t.globals[first..]) |*g| {
        if (field.sym == g.sym) g.aligned_zero = 0;
    };
    const Write = struct {
        fn matches(globals: []const tr.Global, op: I) bool {
            return op == .global_set and op.global_set < globals.len and globals[op.global_set].aligned_zero != 0;
        }
    };
    var writers: std.ArrayList(usize) = .empty;
    defer writers.deinit(t.gpa);
    for (t.mod.codes, t.num_imported_funcs..) |code, i| {
        if (t.funcs[i].reachable and wasm.instruction.any(code.body, t.globals, Write.matches)) try writers.append(t.gpa, i);
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (writers.items) |i| {
            var arena = std.heap.ArenaAllocator.init(t.gpa);
            defer arena.deinit();
            var p = Pass{ .arena = arena.allocator(), .scratch = t.gpa, .t = t, .alignment_changed = &changed };
            _ = try scanFunction(&p, &t.funcs[i], t.mod.codes[i - t.num_imported_funcs].body);
        }
    }
}

fn safeBeforeGuard(ins: I) bool {
    return switch (ins) {
        .nop, .block, .drop, .local_get, .global_get, .memory_size, .i32_const, .i64_const, .f32_const, .f64_const, .i32_eqz, .i64_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_le_s, .i32_gt_s, .i32_ge_s, .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u, .i64_eq, .i64_ne, .i64_lt_s, .i64_le_s, .i64_gt_s, .i64_ge_s, .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u => true,
        .i32_add, .i32_sub, .i32_mul, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr, .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr => true,
        else => false,
    };
}

fn loadFact(comptime name: []const u8) Fact {
    const ty = comptime std.meta.stringToEnum(Ty, name[0..3]).?;
    const op = name[4..];
    if (ty != .i32 and ty != .i64) return .{};
    const mask: u64 = if (comptime std.mem.eql(u8, op, "load8_u"))
        255
    else if (comptime std.mem.eql(u8, op, "load16_u"))
        65535
    else if (comptime std.mem.eql(u8, op, "load32_u"))
        max32
    else
        return .{ .fits_i32 = ty == .i64 and !std.mem.eql(u8, op, "load") };
    return (Fact{ .known_zero = ~mask }).normalize(ty);
}

pub const Op = enum { add, sub, mul, div_s, div_u, rem_s, rem_u, @"and", @"or", xor, shl, shr_s, shr_u, rotl, rotr, div, min, max, copysign };

pub fn fold(ty: Ty, op: Op, a: u64, b: u64) ?u64 {
    return switch (ty) {
        .i32 => exactBinary(u32, op, @truncate(a), @truncate(b)),
        .i64 => exactBinary(u64, op, a, b),
        else => null,
    };
}

fn exactBinary(comptime U: type, op: Op, a: U, b: U) ?u64 {
    const S = std.meta.Int(.signed, @bitSizeOf(U));
    const x: S = @bitCast(a);
    const y: S = @bitCast(b);
    const k: std.math.Log2Int(U) = @truncate(b);
    const v: U = switch (op) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .@"and" => a & b,
        .@"or" => a | b,
        .xor => a ^ b,
        .shl => a << k,
        .shr_s => @bitCast(x >> k),
        .shr_u => a >> k,
        .rotl => std.math.rotl(U, a, k),
        .rotr => std.math.rotr(U, a, k),
        .div_u => if (b != 0) a / b else return null,
        .rem_u => if (b != 0) a % b else return null,
        .div_s => if (y != 0 and !(x == std.math.minInt(S) and y == -1)) @bitCast(@divTrunc(x, y)) else return null,
        .rem_s => if (y == -1) 0 else if (y != 0) @bitCast(@rem(x, y)) else return null,
        else => return null,
    };
    return v;
}

fn binary(comptime ty: Ty, comptime op: Op, a: Fact, b: Fact) Fact {
    if (ty != .i32 and ty != .i64) return .{};
    const U = if (ty == .i32) u32 else u64;
    if (a.const_val) |x| if (b.const_val) |y| if (fold(ty, op, x, y)) |v| return Fact.constant(ty, v);
    const width = @bitSizeOf(U);
    const k: ?std.math.Log2Int(U) = if (b.const_val) |n| @truncate(n) else null;
    const zeros: U = @truncate(a.known_zero);
    var f: Fact = .{};
    switch (op) {
        .@"and" => {
            f.known_zero = a.known_zero | b.known_zero;
            f.u32_max = @min(a.u32_max, b.u32_max);
            f.nonneg = a.nonneg or b.nonneg;
            f.fits_i32 = a.fits_i32 and b.fits_i32;
        },
        .@"or", .xor => {
            f.known_zero = a.known_zero & b.known_zero;
            f.nonneg = a.nonneg and b.nonneg;
            f.fits_i32 = a.fits_i32 and b.fits_i32;
        },
        .add, .mul => if (ty == .i32) {
            const high = if (op == .add) @as(u64, a.u32_max) + b.u32_max else @as(u64, a.u32_max) * b.u32_max;
            const low = if (op == .add) @as(u64, a.u32_min) + b.u32_min else @as(u64, a.u32_min) * b.u32_min;
            // The image stays an interval if every result wraps equally
            // often. In particular x + (-1) is bounded on x != 0.
            if (low >> 32 == high >> 32) {
                f.u32_min = @truncate(low);
                f.u32_max = @truncate(high);
            }
        },
        .sub => if (ty == .i32 and a.u32_min >= b.u32_max) {
            f.u32_min = a.u32_min - b.u32_max;
            f.u32_max = a.u32_max - b.u32_min;
        },
        .shl => if (k) |s| {
            if (ty == .i32 and a.u32_max <= max32 >> s) {
                f.u32_max = a.u32_max << s;
                f.u32_min = a.u32_min << s;
            }
            f.known_zero = ~(~zeros << s);
        },
        .shr_u => {
            f.nonneg = a.nonneg;
            if (k) |s| {
                f.known_zero = ~(~zeros >> s);
                if (ty == .i32) {
                    f.u32_max = a.u32_max >> s;
                    f.u32_min = a.u32_min >> s;
                }
            }
        },
        .shr_s => {
            f.nonneg = a.nonneg;
            f.fits_i32 = a.fits_i32 or (k != null and k.? >= width - 32);
            if (k) |s| {
                f.known_zero = if (a.nonneg) ~(~zeros >> s) else zeros >> s;
                if (ty == .i32 and a.nonneg) {
                    f.u32_max = a.u32_max >> s;
                    f.u32_min = a.u32_min >> s;
                }
            }
        },
        .rotl, .rotr => if (k) |s| {
            f.known_zero = if (op == .rotl) std.math.rotl(U, zeros, s) else std.math.rotr(U, zeros, s);
        },
        .div_s, .rem_s => f.nonneg = a.nonneg and b.nonneg,
        .div_u, .rem_u => {
            f.nonneg = a.nonneg;
            f.u32_max = a.u32_max;
        },
        else => {},
    }
    // Modular addition and subtraction preserve common low zero bits
    // even when their unsigned intervals cross a wrap boundary.
    if (op == .add or op == .sub) {
        const unknown = ~a.known_zero | ~b.known_zero;
        f.known_zero |= (unknown -% 1) & ~unknown;
    }
    return f.normalize(ty);
}

fn relation(comptime ty: Ty, r: Rel, x: u64, y: u64) bool {
    const S = if (ty == .i32) i32 else i64;
    const U = std.meta.Int(.unsigned, @bitSizeOf(S));
    const a: S = @bitCast(@as(U, @truncate(x)));
    const b: S = @bitCast(@as(U, @truncate(y)));
    return switch (r) {
        .eq => x == y,
        .ne => x != y,
        .lt_s => a < b,
        .le_s => a <= b,
        .ge_s => a >= b,
        .gt_s => a > b,
        .lt_u => x < y,
        .le_u => x <= y,
        .ge_u => x >= y,
        .gt_u => x > y,
    };
}

fn intervalComparison(r: Rel, a: Value, b: Value) ?bool {
    if (a.local != null and a.local == b.local) return relation(.i32, r, 0, 0);
    const signed_order = r == .lt_s or r == .le_s or r == .gt_s or r == .ge_s;
    if (!signed_order or (a.fact.nonneg and b.fact.nonneg)) {
        const direct = b.local != null and a.fact.upper_local == b.local;
        const reverse = a.local != null and b.fact.upper_local == a.local;
        if (direct or reverse) {
            const strict = if (direct) a.fact.strict else b.fact.strict;
            switch (if (direct) r else r.swap()) {
                .le_u, .le_s => return true,
                .gt_u, .gt_s => return false,
                .lt_u, .lt_s, .ne => if (strict) return true,
                .ge_u, .ge_s, .eq => if (strict) return false,
            }
        }
    }
    var x = a.fact.u32_min;
    var y = a.fact.u32_max;
    var u = b.fact.u32_min;
    var v = b.fact.u32_max;
    const sign: u32 = 1 << 31;
    switch (r) {
        .lt_s, .le_s, .gt_s, .ge_s => {
            if ((x ^ y) & sign != 0 or (u ^ v) & sign != 0) return null;
            x ^= sign;
            y ^= sign;
            u ^= sign;
            v ^= sign;
        },
        else => {},
    }
    return switch (r) {
        .lt_s, .lt_u => if (y < u) true else if (x >= v) false else null,
        .le_s, .le_u => if (y <= u) true else if (x > v) false else null,
        .gt_s, .gt_u => if (x > v) true else if (y <= u) false else null,
        .ge_s, .ge_u => if (x >= v) true else if (y < u) false else null,
        .eq, .ne => if (y < u or v < x) r == .ne else if (x == y and u == v and x == u) r == .eq else null,
    };
}

fn numeric(comptime name: []const u8, stack: *Stack) Value {
    @setEvalBranchQuota(10000);
    const ty = comptime std.meta.stringToEnum(Ty, name[0..3]).?;
    const op = name[4..];
    const b = pop(stack);
    if (comptime std.meta.stringToEnum(Op, op)) |bin| {
        const a = pop(stack);
        var fact = binary(ty, bin, a.fact, b.fact);
        if (ty == .i32 and bin == .add) {
            if (a.fact.strict and b.fact.const_val == 1) fact.upper_local = a.fact.upper_local;
            if (b.fact.strict and a.fact.const_val == 1) fact.upper_local = b.fact.upper_local;
        }
        if (ty == .i32 and (bin == .add or bin == .sub)) {
            if (b.fact.const_val) |c| return .{ .fact = fact, .base = a.local orelse a.base, .offset = if (bin == .add) a.offset +% @as(u32, @truncate(c)) else a.offset -% @as(u32, @truncate(c)) };
            if (bin == .add) if (a.fact.const_val) |c| return .{ .fact = fact, .base = b.local orelse b.base, .offset = b.offset +% @as(u32, @truncate(c)) };
        }
        return .{ .fact = fact };
    }
    if (comptime std.mem.eql(u8, op, "eqz")) {
        var pred = b.pred;
        if (pred) |*q| q.rel = q.rel.inverse() else if (b.local) |l| {
            pred = .{ .local = l, .ty = ty, .rel = .eq, .c = 0 };
        }
        return .{ .fact = if (b.fact.const_val) |c| Fact.constant(.i32, @intFromBool(c == 0)) else Fact.bound(1), .pred = pred };
    }
    if (comptime std.meta.stringToEnum(Rel, op)) |r| {
        const a = pop(stack);
        if (ty == .f32 or ty == .f64) return .{ .fact = Fact.bound(1) };
        if (a.fact.const_val != null and b.fact.const_val != null) {
            const yes = relation(ty, r, a.fact.const_val.?, b.fact.const_val.?);
            return .{ .fact = Fact.constant(.i32, @intFromBool(yes)) };
        }
        var pred: ?Predicate = null;
        if (ty == .i32 and (r == .eq or r == .ne) and a.local != null and b.local != null) {
            pred = .{ .local = a.local.?, .ty = ty, .rel = r, .other = b.local };
        } else if (a.local != null and b.fact.const_val != null) {
            pred = .{ .local = a.local.?, .ty = ty, .rel = r, .c = b.fact.const_val.? };
        } else if (b.local != null and a.fact.const_val != null) {
            pred = .{ .local = b.local.?, .ty = ty, .rel = r.swap(), .c = a.fact.const_val.? };
        } else if (a.local != null and b.local != null) {
            pred = .{ .local = a.local.?, .ty = ty, .rel = r, .other = b.local };
        }
        const result = if (ty == .i32) intervalComparison(r, a, b) else null;
        return .{ .fact = if (result) |yes| Fact.constant(.i32, @intFromBool(yes)) else Fact.bound(1), .pred = pred };
    }
    if (comptime std.mem.eql(u8, op, "lt") or std.mem.eql(u8, op, "le") or std.mem.eql(u8, op, "gt") or std.mem.eql(u8, op, "ge")) {
        _ = pop(stack);
        return .{ .fact = Fact.bound(1) };
    }
    return .{ .fact = unary(ty, op, b.fact) };
}

fn unary(comptime ty: Ty, comptime op: []const u8, b: Fact) Fact {
    const eql = std.mem.eql;
    if (comptime std.mem.startsWith(u8, op, "reinterpret_")) return if (b.const_val) |v| Fact.constant(ty, v) else .{};
    if (comptime eql(u8, op, "extend_i32_s") or eql(u8, op, "extend_i32_u")) {
        const sign = comptime eql(u8, op, "extend_i32_s");
        if (b.const_val) |v| {
            const i: i32 = @bitCast(@as(u32, @truncate(v)));
            return Fact.constant(ty, if (sign) @bitCast(@as(i64, i)) else @as(u32, @bitCast(i)));
        }
        const clear_high = !sign or b.nonneg;
        return (Fact{
            .fits_i32 = sign or b.nonneg,
            .nonneg = clear_high,
            .known_zero = (b.known_zero & max32) | (if (clear_high) ~@as(u64, max32) else 0),
        }).normalize(ty);
    }
    if (comptime eql(u8, op, "wrap_i64")) {
        if (b.const_val) |v| return Fact.constant(.i32, v);
        return (Fact{ .known_zero = b.known_zero, .nonneg = b.fits_i32 and b.nonneg }).normalize(.i32);
    }
    if (comptime eql(u8, op, "extend8_s") or eql(u8, op, "extend16_s") or eql(u8, op, "extend32_s")) {
        const S = if (comptime eql(u8, op, "extend8_s")) i8 else if (comptime eql(u8, op, "extend16_s")) i16 else i32;
        if (b.const_val) |v| {
            const n: S = @truncate(@as(i64, @bitCast(v)));
            return Fact.constant(ty, @bitCast(@as(i64, n)));
        }
        return .{ .fits_i32 = true };
    }
    if (comptime eql(u8, op, "clz") or eql(u8, op, "ctz") or eql(u8, op, "popcnt")) {
        const U = if (ty == .i32) u32 else u64;
        if (b.const_val) |v| {
            const n: U = @truncate(v);
            return Fact.constant(ty, if (comptime eql(u8, op, "clz")) @clz(n) else if (comptime eql(u8, op, "ctz")) @ctz(n) else @popCount(n));
        }
        return (Fact{ .known_zero = ~@as(u64, if (ty == .i32) 63 else 127), .u32_max = @bitSizeOf(U), .fits_i32 = true }).normalize(ty);
    }
    // Floating arithmetic and target-specific float-to-int conversions keep
    // their runtime result; treating them as unknown also covers NaN.
    return .{};
}
