//! Affine induction variables in the i32 residue ring. All arithmetic stays
//! in explicit Wasm operations; memory offsets retain their wider addition.
const std = @import("std");
const wasm = @import("wasm");
const ast = @import("wasm_pass.zig");
const loops = @import("loop_unroll.zig");
const A = ast.A;
const I = ast.I;
const List = ast.List;
const get = ast.get;
const set = ast.set;
const lit = ast.literal;

const Family = struct {
    base: ?I = null,
    base2: ?I = null,
    scale: i32 = 1,
    fn same(x: Family, y: Family) bool {
        return x.scale == y.scale and std.meta.eql(x.base, y.base) and std.meta.eql(x.base2, y.base2);
    }
};
const Use = struct {
    at: usize,
    end: usize,
    family: Family,
    offset: i32,
    ops: u32,
    capture: ?u32 = null,
    snapshot: ?u32 = null,
};
const Comparison = struct {
    at: usize,
    end: usize,
    limit: I,
    op: I,
    bound: u32 = 0,
};
const Group = struct {
    family: Family,
    bias: i32,
    saved: u32,
    slot: ?u32 = null,
};

const Scaled = struct { n: usize, factor: i32, offset: i32 = 0 };

fn scaled(s: []const I, iv: u32) ?Scaled {
    if (s.len == 0) return null;
    if (s[0] == .local_get and s[0].local_get == iv) {
        const shifted = s.len >= 5 and s[1] == .i32_const and s[2] == .i32_add;
        const n: usize = if (shifted) 3 else 1;
        if (s.len >= n + 2 and s[n] == .i32_const) {
            const factor: i32 = switch (s[n + 1]) {
                .i32_mul => s[n].i32_const,
                .i32_shl => @bitCast(@as(u32, 1) << @as(u5, @truncate(@as(u32, @bitCast(s[n].i32_const))))),
                else => return .{ .n = 1, .factor = 1 },
            };
            return .{ .n = n + 2, .factor = factor, .offset = if (shifted) s[1].i32_const *% factor else 0 };
        }
        return .{ .n = 1, .factor = 1 };
    }
    if (s.len >= 3 and s[0] == .i32_const and s[1] == .local_get and s[1].local_get == iv and s[2] == .i32_mul)
        return .{ .n = 3, .factor = s[0].i32_const };
    return null;
}

const Pass = struct {
    mod: wasm.Module,
    loop_unroll: bool,
    first: u32,
    next: u32,
    reads: []usize,

    fn invariant(p: *Pass, body: []const I, op: I) bool {
        if (op == .local_get) return !ast.written(body, op.local_get);
        if (op != .global_get) return false;
        var g = op.global_get;
        for (p.mod.imports) |imp| if (imp.desc == .global) {
            if (g == 0) return imp.desc.global.mut == .immutable;
            g -= 1;
        };
        return g < p.mod.globals.len and p.mod.globals[g].ty.mut == .immutable;
    }

    fn use(p: *Pass, scope: []const I, body: []const I, i: usize, iv: u32, capture_allowed: bool) ?Use {
        const s = body[i..];
        var f: Family = .{};
        var n: usize = 0;
        var ops: u32 = 0;
        var offset: i32 = 0;
        if (scaled(s, iv)) |x| {
            n = x.n;
            offset = x.offset;
            ops += @intFromBool(x.n == 5);
            f.scale = x.factor;
            if (s.len >= n + 4 and p.invariant(scope, s[n]) and p.invariant(scope, s[n + 1]) and s[n + 2] == .i32_add and s[n + 3] == .i32_add) {
                f.base = s[n];
                f.base2 = s[n + 1];
                n += 4;
                ops += 2;
            } else if (s.len >= n + 2 and s[n + 1] == .i32_add and p.invariant(scope, s[n])) {
                f.base = s[n];
                n += 2;
                ops += 1;
            }
        } else if (p.invariant(scope, s[0])) {
            n = if (s.len >= 3 and p.invariant(scope, s[1]) and s[2] == .i32_add) 3 else 1;
            const x = scaled(s[n..], iv) orelse return null;
            if (s.len <= n + x.n or s[n + x.n] != .i32_add) return null;
            offset = x.offset;
            ops += @intFromBool(x.n == 5);
            f = .{ .base = s[0], .base2 = if (n == 3) s[1] else null, .scale = x.factor };
            ops += if (n == 3) @as(u32, 2) else 1;
            n += x.n + 1;
        } else if (s.len >= 3 and s[0] == .i32_const and s[1] == .local_get and s[1].local_get == iv and s[2] == .i32_add) {
            return .{ .at = i, .end = i + 3, .family = f, .offset = s[0].i32_const, .ops = 1 };
        } else return null;
        ops += @intFromBool(f.scale != 1);
        // A compiler may save the address before applying displacement(s).
        // Keep the saved value in the same biased representation only if
        // this capture dominates every read throughout the entire function.
        var capture: ?u32 = null;
        if (capture_allowed and offset == 0 and ops != 0 and n < s.len and s[n] == .local_tee) {
            const l = s[n].local_tee;
            if (l < p.reads.len and l != iv and !ast.written(body[0 .. i + n], l) and !ast.written(s[n + 1 ..], l)) {
                var dominated: usize = 0;
                for (s[n + 1 ..]) |op| if (op == .local_get and op.local_get == l) {
                    dominated += 1;
                };
                if (dominated == p.reads[l]) {
                    capture = l;
                    n += 1;
                }
            }
        }
        if (n + 2 <= s.len and s[n] == .i32_const and s[n + 1] == .i32_add) {
            offset +%= s[n].i32_const;
            n += 2;
            ops += 1;
        }
        return if (ops == 0) null else .{ .at = i, .end = i + n, .family = f, .offset = offset, .ops = ops, .capture = capture };
    }

    fn comparison(p: *Pass, body: []const I, i: usize, iv: u32) ?Comparison {
        const s = body[i..];
        if (s.len >= 2 and s[0] == .local_get and s[0].local_get == iv and s[1] == .i32_eqz)
            return .{ .at = i, .end = i + 2, .limit = lit(0), .op = .i32_eq };
        if (s.len < 3 or (s[2] != .i32_eq and s[2] != .i32_ne)) return null;
        const limit = if (s[0] == .local_get and s[0].local_get == iv) s[1] else if (s[1] == .local_get and s[1].local_get == iv) s[0] else return null;
        if (limit != .i32_const and !p.invariant(body, limit)) return null;
        return .{ .at = i, .end = i + 3, .limit = limit, .op = s[2] };
    }

    fn baseOperand(p: *Pass, a: A, out: *List, family: Family) !?I {
        if (family.base2) |b| {
            const temp = p.fresh();
            try out.appendSlice(a, &.{ family.base.?, b, .i32_add, set(temp) });
            return get(temp);
        }
        return family.base;
    }

    fn fresh(p: *Pass) u32 {
        const l = p.next;
        p.next += 1;
        return l;
    }

    pub fn visit(p: *Pass, a: A, site: ast.Site, ins: I, out: *List) !bool {
        if (ins != .loop or ins.loop.bt != .empty or ast.count(ins.loop.body) > 512) return false;
        if (p.loop_unroll and loops.specializesCounter(site, ins.loop.body)) return false;
        var body = ins.loop.body;
        // Consider each original unconditional update. Already synthesized
        // pointers cannot become candidates for another round.
        var prefix: List = .empty;
        for (ins.loop.body, 0..) |_, i| {
            const step = ast.stepAt(ins.loop.body[i..]) orelse continue;
            if (step.local >= p.first or p.next > std.math.maxInt(u32) - 1024) continue;
            if (try p.reduce(a, body, site, step, &prefix)) |updated| body = updated;
        }
        if (body.ptr == ins.loop.body.ptr) return false;
        try out.appendSlice(a, prefix.items);
        try out.append(a, .{ .loop = .{ .bt = .empty, .body = body } });
        return true;
    }

    fn reduce(p: *Pass, a: A, body: []const I, site: ast.Site, step: ast.Step, prefix: *List) !?[]const I {
        const iv = step.local;
        const counted = loops.Counted.parse(body) orelse return null;
        if (counted.step.local != iv or counted.test_ != .ne or counted.stacked_bound or counted.header.len != 0 or
            !ast.copyable(counted.work, 0, .closed)) return null;
        const region = counted.work;
        const at = counted.update;
        const offset = counted.start;

        var uses: std.ArrayList(Use) = .empty;
        var comparisons: std.ArrayList(Comparison) = .empty;
        var all_affine = true;
        var j: usize = 0;
        while (j < region.len) {
            if (j == at) {
                j += 4;
                continue;
            }
            var match: ?Use = null;
            if (region[j] == .local_get) {
                for (uses.items) |u| if (u.capture == region[j].local_get) {
                    const displaced = j + 2 < region.len and region[j + 1] == .i32_const and region[j + 2] == .i32_add;
                    match = .{ .at = j, .end = j + 1 + 2 * @as(usize, @intFromBool(displaced)), .family = u.family, .offset = if (displaced) region[j + 1].i32_const else 0, .ops = @intFromBool(displaced), .snapshot = u.capture };
                    break;
                };
            }
            if (match == null) match = p.use(body, region, j, iv, body.ptr == site.body[site.index].loop.body.ptr);
            if (match) |m| {
                // No use may consume the beginning of the increment.
                if (!(j < at and m.end > at)) {
                    try uses.append(a, m);
                    j = m.end;
                    continue;
                }
            }
            if (p.comparison(region, j, iv)) |c| {
                try comparisons.append(a, c);
                j = c.end;
                continue;
            }
            if (readsLocal(region[j..][0..1], iv)) all_affine = false;
            j += 1;
        }
        if (uses.items.len == 0) return null;
        const groups = try planFamilies(a, uses.items);

        var primary: ?usize = null;
        if (all_affine) {
            const c = counted;
            // A tee feeding something other than the bottom comparison exposes
            // the old representation to arbitrary Wasm computations.
            if (region[at + 3] == .local_set or c.tee_test) {
                for (groups.items, 0..) |g, k| {
                    if (g.saved == 0 or g.family.scale == 0) continue;
                    if (!preservesEquality(c, site, g.family.scale, comparisons.items)) continue;
                    if (primary == null or g.saved > groups.items[primary.?].saved) primary = k;
                }
            }
        }
        // Every non-primary recurrence introduces one extra update. If a
        // different family is left scalar, its uses still need the old IV.
        if (primary != null) for (groups.items, 0..) |g, k| {
            if (primary.? != k and g.saved == 0) {
                primary = null;
                break;
            }
        };
        var bound: u32 = 0;
        for (groups.items, 0..) |*g, k| {
            if (g.saved <= @intFromBool(primary == null)) continue;
            g.slot = p.fresh();
            var bias = try p.baseOperand(a, prefix, g.family);
            if (g.bias != 0) {
                if (bias) |base| {
                    const slot = p.fresh();
                    try prefix.appendSlice(a, &.{ base, lit(g.bias), .i32_add, set(slot) });
                    bias = get(slot);
                } else bias = lit(g.bias);
            }
            try affine(a, prefix, get(iv), g.family.scale, bias, g.slot.?);
            if (primary == k) {
                bound = p.fresh();
                try affine(a, prefix, counted.limit, g.family.scale, bias, bound);
                for (comparisons.items, 0..) |*cmp, i| {
                    if (std.meta.eql(cmp.limit, counted.limit)) {
                        cmp.bound = bound;
                        continue;
                    }
                    for (comparisons.items[0..i]) |earlier| {
                        if (std.meta.eql(cmp.limit, earlier.limit)) {
                            cmp.bound = earlier.bound;
                            break;
                        }
                    } else {
                        cmp.bound = p.fresh();
                        try affine(a, prefix, cmp.limit, g.family.scale, bias, cmp.bound);
                    }
                }
            }
        }
        for (groups.items) |g| {
            if (g.slot != null) break;
        } else return null;
        if (primary != null) {
            // A normal exit has iv == limit. Only the new pointer is read in
            // the loop; materialize the observable exit value before entering.
            try prefix.appendSlice(a, &.{ counted.limit, set(iv) });
        }
        var new: List = .empty;
        if (primary != null and counted.exit != null) {
            try new.appendSlice(a, &.{ get(groups.items[primary.?].slot.?), get(bound), .i32_eq, .{ .br_if = counted.exit.? } });
        } else try new.appendSlice(a, body[0..offset]);
        j = 0;
        var use_index: usize = 0;
        var compare_index: usize = 0;
        while (j < region.len) {
            if (j == at) {
                if (primary == null) try new.appendSlice(a, region[j..][0..4]);
                for (groups.items) |g| if (g.slot) |slot| {
                    try new.appendSlice(a, &.{ get(slot), lit(g.family.scale *% step.delta), .i32_add, set(slot) });
                };
                j += 4;
            } else if (compare_index < comparisons.items.len and comparisons.items[compare_index].at == j) {
                const cmp = comparisons.items[compare_index];
                compare_index += 1;
                if (primary) |k| {
                    try new.appendSlice(a, &.{ get(groups.items[k].slot.?), get(cmp.bound), cmp.op });
                } else try new.appendSlice(a, region[j..cmp.end]);
                j = cmp.end;
            } else if (use_index < uses.items.len and uses.items[use_index].at == j) {
                const u = uses.items[use_index];
                use_index += 1;
                for (groups.items) |g| {
                    if (!g.family.same(u.family)) continue;
                    if (g.slot) |slot| {
                        try new.append(a, get(u.snapshot orelse slot));
                        if (u.capture) |l| try new.append(a, .{ .local_tee = l });
                        if (u.offset != g.bias) try new.appendSlice(a, &.{ lit(u.offset -% g.bias), .i32_add });
                    } else try new.appendSlice(a, region[j..u.end]);
                    break;
                }
                j = u.end;
            } else {
                try new.append(a, region[j]);
                j += 1;
            }
        }
        if (primary != null and counted.exit == null) {
            try new.appendSlice(a, &.{ get(groups.items[primary.?].slot.?), get(bound), .i32_ne, .{ .br_if = 0 } });
        } else try new.appendSlice(a, body[offset + region.len ..]);
        return new.items;
    }
};

// A derived pointer has exactly the same lifetime as its IV. Pair the two
// writes at the actual update, so joins, early exits and nested loops need
// no assumptions about which comparison controls an iteration.
const Derived = struct {
    pass: *Pass,
    scope: []const I,
    step: ast.Step,
    update: *const I,
    uses: std.ArrayList(Use) = .empty,
    groups: []Group = &.{},

    fn walk(d: *Derived, a: A, input: []const I, out: ?*List) A.Error!void {
        var j: usize = 0;
        while (j < input.len) : (j += 1) {
            const op = &input[j];
            if (op == d.update) {
                if (out) |o| {
                    try o.appendSlice(a, input[j..][0..4]);
                    for (d.groups) |g| if (g.slot) |slot| {
                        try o.appendSlice(a, &.{ get(slot), lit(d.step.delta *% g.family.scale), .i32_add, set(slot) });
                    };
                }
                j += 3;
                continue;
            }
            switch (op.*) {
                .block, .loop => |b| {
                    var child: List = .empty;
                    try d.walk(a, b.body, if (out != null) &child else null);
                    if (out) |o| {
                        const next = wasm.instruction.Block{ .bt = b.bt, .body = child.items };
                        try o.append(a, if (op.* == .loop) .{ .loop = next } else .{ .block = next });
                    }
                },
                .if_ => |b| {
                    var t: List = .empty;
                    var e: List = .empty;
                    try d.walk(a, b.then_body, if (out != null) &t else null);
                    if (b.else_body) |els| try d.walk(a, els, if (out != null) &e else null);
                    if (out) |o| try o.append(a, .{ .if_ = .{ .bt = b.bt, .then_body = t.items, .else_body = if (b.else_body != null) e.items else null } });
                },
                else => {
                    if (d.pass.use(d.scope, input, j, d.step.local, false)) |u| {
                        // Never consume an operand of the update itself.
                        const overlaps = for (input[j..u.end]) |*item| {
                            if (item == d.update) break true;
                        } else false;
                        if (!overlaps) {
                            if (out) |o| {
                                for (d.groups) |g| {
                                    if (g.slot == null or !g.family.same(u.family)) continue;
                                    try o.append(a, get(g.slot.?));
                                    if (u.offset != g.bias) try o.appendSlice(a, &.{ lit(u.offset -% g.bias), .i32_add });
                                    break;
                                } else try o.appendSlice(a, input[j..u.end]);
                            } else try d.uses.append(a, u);
                            j = u.end - 1;
                            continue;
                        }
                    }
                    if (out) |o| try o.append(a, op.*);
                },
            }
        }
    }
};

fn findSteps(a: A, body: []const I, steps: *std.ArrayList(ast.Step)) A.Error!void {
    for (body, 0..) |op, j| switch (op) {
        .block => |b| try findSteps(a, b.body, steps),
        .if_ => |b| {
            try findSteps(a, b.then_body, steps);
            if (b.else_body) |e| try findSteps(a, e, steps);
        },
        else => if (ast.stepAt(body[j..])) |step| try steps.append(a, step),
    };
}

const Definition = struct {
    step: ast.Step,
    count: usize = 0,
    at: ?*const I = null,

    fn scan(d: *Definition, body: []const I, depth: u32) void {
        for (body, 0..) |op, j| switch (op) {
            .block, .loop => |b| d.scan(b.body, depth + 1),
            .if_ => |b| {
                d.scan(b.then_body, depth + 1);
                if (b.else_body) |e| d.scan(e, depth + 1);
            },
            else => {
                if (!ast.writes(op, d.step.local)) continue;
                // A write immediately before leaving this loop can change
                // the exit IV, but no pointer use or backedge sees the write.
                if (j + 1 < body.len and (body[j + 1] == .return_ or
                    (body[j + 1] == .br and body[j + 1].br > depth))) continue;
                d.count += 1;
                if (j >= 3) if (ast.stepAt(body[j - 3 ..])) |s| {
                    if (std.meta.eql(d.step, s)) d.at = &body[j - 3];
                };
            },
        };
    }
};

const DerivedLoops = struct {
    pass: *Pass,
    pub fn visit(ctx: DerivedLoops, a: A, _: ast.Site, op: I, out: *List) !bool {
        if (op != .loop or ast.count(op.loop.body) > 512) return false;
        const p = ctx.pass;
        var body = op.loop.body;
        var steps: std.ArrayList(ast.Step) = .empty;
        try findSteps(a, body, &steps);
        for (steps.items) |step| {
            if (step.local >= p.first or p.next > std.math.maxInt(u32) - 1024) continue;
            var def = Definition{ .step = step };
            def.scan(body, 0);
            if (def.count != 1 or def.at == null) continue;
            var d = Derived{ .pass = p, .scope = body, .step = step, .update = def.at.? };
            try d.walk(a, body, null);
            if (d.uses.items.len == 0) continue;
            d.groups = (try planFamilies(a, d.uses.items)).items;
            const profitable_family = for (d.groups) |g| {
                if (g.saved >= 2) break true;
            } else false;
            var changed = false;
            for (d.groups) |*g| {
                // Do not introduce a set of extra recurrences whose updates
                // consume every saved operation. A cheaper family can share
                // a profitable group's IV walk through a multi-exit loop.
                if (g.saved < 2 and !(g.saved == 1 and profitable_family and g.family.base != null)) continue;
                g.slot = p.fresh();
                var bias = try p.baseOperand(a, out, g.family);
                if (g.bias != 0) {
                    if (bias) |base| {
                        const l = p.fresh();
                        try out.appendSlice(a, &.{ base, lit(g.bias), .i32_add, set(l) });
                        bias = get(l);
                    } else bias = lit(g.bias);
                }
                try affine(a, out, get(step.local), g.family.scale, bias, g.slot.?);
                changed = true;
            }
            if (!changed) continue;
            var rewritten: List = .empty;
            try d.walk(a, body, &rewritten);
            body = rewritten.items;
        }
        if (body.ptr == op.loop.body.ptr) return false;
        try out.append(a, .{ .loop = .{ .bt = op.loop.bt, .body = body } });
        return true;
    }
};

fn affine(a: A, out: *List, iv: I, scale: i32, bias: ?I, slot: u32) !void {
    try out.append(a, iv);
    if (scale != 1) try out.appendSlice(a, &.{ lit(scale), .i32_mul });
    if (bias) |b| try out.appendSlice(a, &.{ b, .i32_add });
    try out.append(a, set(slot));
}

fn readsLocal(body: []const I, l: u32) bool {
    return wasm.instruction.any(body, l, struct {
        fn visit(local: u32, op: I) bool {
            return op == .local_get and op.local_get == local;
        }
    }.visit);
}

fn preservesEquality(c: loops.Counted, site: ast.Site, scale: i32, comparisons: []const Comparison) bool {
    if (scale & 1 == 1) return true;
    // An even scale can identify distinct residues. Exact trip count proves
    // when the scaled sequence first reaches this particular bound.
    for (comparisons) |cmp| if (!std.meta.eql(cmp.limit, c.limit)) return false;
    const n = loops.exactTrips(c, site) orelse return false;
    const stride: u32 = @bitCast(c.step.delta *% scale);
    const period = @as(u64, 1) << @intCast(32 - @as(u6, @ctz(stride)));
    // At exactly one period the initial scaled value already equals the
    // endpoint. Only the mandatory first iteration may skip that test.
    return n < period or (n == period and c.exit == null and comparisons.len == 0);
}

fn planFamilies(a: A, uses: []const Use) !std.ArrayList(Group) {
    var groups: std.ArrayList(Group) = .empty;
    for (uses) |u| {
        for (groups.items) |g| {
            if (g.family.same(u.family)) break;
        } else {
            var ops: u32 = 0;
            var count: u32 = 0;
            var most: u32 = 0;
            var bias: i32 = 0;
            for (uses) |v| {
                if (!v.family.same(u.family)) continue;
                ops += v.ops;
                count += 1;
                var hits: u32 = 0;
                for (uses) |w| if (v.offset == w.offset and w.family.same(u.family)) {
                    hits += 1;
                };
                if (hits > most) {
                    most = hits;
                    bias = v.offset;
                }
            }
            // The modal displacement removes its addition at every matching
            // use. Every other displacement still costs one addition.
            try groups.append(a, .{ .family = u.family, .bias = bias, .saved = ops -| (count - most) });
        }
    }
    return groups;
}

pub fn optimize(a: A, code: ast.Code, params: []const wasm.types.ValType, mod: wasm.Module, loop_unroll: bool) !ast.Code {
    const n = ast.localCount(code, params.len);
    if (n >= std.math.maxInt(u32)) return code;
    const reads = try a.alloc(usize, n);
    @memset(reads, 0);
    wasm.instruction.forEach(code.body, reads, struct {
        fn visit(r: []usize, i: I) void {
            if (i == .local_get and i.local_get < r.len) r[i.local_get] += 1;
        }
    }.visit);
    var pass: Pass = .{ .mod = mod, .loop_unroll = loop_unroll, .first = @intCast(n), .next = @intCast(n), .reads = reads };
    var body = try ast.rewrite(a, &pass, code.body, null);
    if (!loop_unroll) body = try ast.rewrite(a, DerivedLoops{ .pass = &pass }, body, null);
    const reduced = try finish(a, code, body, pass);
    return if (loop_unroll) loops.optimizeGroups(a, reduced, params.len, mod) else reduced;
}

pub fn afterUnroll(a: A, code: ast.Code, params: usize, mod: wasm.Module) !ast.Code {
    const n = ast.localCount(code, params);
    if (n >= std.math.maxInt(u32)) return code;
    var pass = Pass{ .mod = mod, .loop_unroll = false, .first = @intCast(n), .next = @intCast(n), .reads = &.{} };
    const body = try ast.rewrite(a, DerivedLoops{ .pass = &pass }, code.body, null);
    return finish(a, code, body, pass);
}

fn finish(a: A, code: ast.Code, body: []const I, pass: Pass) !ast.Code {
    if (pass.next == pass.first) return code;
    const locals = try a.alloc(wasm.module.LocalGroup, code.locals.len + 1);
    @memcpy(locals[0..code.locals.len], code.locals);
    locals[code.locals.len] = .{ .ty = .i32, .count = pass.next - pass.first };
    return .{ .body = body, .locals = locals };
}
