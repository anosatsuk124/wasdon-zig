//! Counted loops with a single backedge. All duplicated work retains the
//! original instruction order, including stores and potentially trapping loads.
const std = @import("std");
const wasm = @import("wasm");
const ast = @import("wasm_pass.zig");
const I = ast.I;
const A = ast.A;
const List = ast.List;

pub const Test = enum { ne, lt_s, lt_u };
pub const Counted = struct {
    work: []const I, // excludes the test; includes the induction update
    header: []const I, // constant local assignments performed before a top test
    stacked_bound: bool, // bottom comparison pushes its bound before the step
    start: usize,
    update: usize,
    step: ast.Step,
    limit: I,
    test_: Test,
    tee_test: bool,
    exit: ?u32, // top-tested branch depth, or null for a bottom test

    pub fn parse(body: []const I) ?Counted {
        if (body.len < 5) return null;
        const last = body[body.len - 1];
        const top = last == .br and last.br == 0;
        if (!top and !(last == .br_if and last.br_if == 0)) return null;
        var start: usize = 0;
        var end = body.len - 1;
        var limit: I = ast.literal(0);
        var test_: Test = .ne;
        var exit: ?u32 = null;
        var local: u32 = undefined;
        var header: []const I = &.{};
        var stacked_bound = false;
        if (top) {
            while (start + 5 <= body.len and body[start] == .i32_const and body[start + 1] == .local_set) start += 2;
            header = body[0..start];
            const test_body = body[start..];
            if (test_body.len < 5) return null;
            if (test_body[0] == .local_get and test_body[1] == .i32_eqz) {
                local = test_body[0].local_get;
                start += 2;
            } else {
                const swapped = test_body[1] == .local_get and ast.written(body, test_body[1].local_get);
                const cursor = if (swapped) test_body[1] else test_body[0];
                if (cursor != .local_get) return null;
                local = cursor.local_get;
                limit = if (swapped) test_body[0] else test_body[1];
                test_ = switch (test_body[2]) {
                    .i32_eq => .ne,
                    .i32_ge_u => if (!swapped) .lt_u else return null,
                    .i32_ge_s => if (!swapped) .lt_s else return null,
                    .i32_le_u => if (swapped) .lt_u else return null,
                    .i32_le_s => if (swapped) .lt_s else return null,
                    else => return null,
                };
                start += 3;
            }
            if (body[start] != .br_if or body[start].br_if == 0) return null;
            exit = body[start].br_if;
            start += 1;
        } else {
            stacked_bound = end >= 6 and body[end - 2] == .local_tee and ast.stepAt(body[end - 5 ..]) != null and
                (body[end - 1] == .i32_ne or body[end - 1] == .i32_gt_s or body[end - 1] == .i32_gt_u);
            if (stacked_bound) {
                test_ = switch (body[end - 1]) {
                    .i32_gt_s => .lt_s,
                    .i32_gt_u => .lt_u,
                    else => .ne,
                };
                limit = body[end - 6];
                end -= 1;
            } else switch (body[end - 1]) {
                .i32_ne, .i32_lt_s, .i32_lt_u => {
                    test_ = switch (body[end - 1]) {
                        .i32_lt_s => .lt_s,
                        .i32_lt_u => .lt_u,
                        else => .ne,
                    };
                    limit = body[end - 2];
                    end -= 2;
                },
                else => {},
            }
            local = switch (body[end - 1]) {
                .local_get => |l| blk: {
                    end -= 1;
                    break :blk l;
                },
                .local_tee => |l| l,
                else => return null,
            };
        }
        if (limit != .i32_const and limit != .local_get and limit != .global_get) return null;
        if (limit == .global_get and wasm.instruction.any(body, limit.global_get, struct {
            fn written(g: u32, op: I) bool {
                return op == .global_set and op.global_set == g;
            }
        }.written)) return null;
        if (limit == .local_get and (limit.local_get == local or ast.written(body, limit.local_get))) return null;
        if (ast.written(header, local)) return null;
        if (end < start + 4) return null;
        const work = body[start..end];
        if (!ast.copyable(work, 0, .outward)) return null;
        for (0..work.len - 3) |i| {
            const step = ast.stepAt(work[i..]) orelse continue;
            if (step.local != local or ast.written(work[0..i], local) or ast.written(work[i + 4 ..], local)) continue;
            const tee_test = !top and body[end - 1] == .local_tee and body[end] != .local_get;
            if (tee_test and i + 4 != work.len) return null;
            return .{ .work = work, .header = header, .stacked_bound = stacked_bound, .start = start, .update = i, .step = step, .test_ = test_, .limit = limit, .tee_test = tee_test, .exit = exit };
        }
        return null;
    }
};

// A single unknown definition plus an i32 offset. Matching definitions let
// a rebased cursor and limit cancel their shared run-time base.
const Value = struct { local: ?u32 = null, definition: ?*const I = null, offset: i32 = 0 };

fn valueAt(site: ast.Site, limit: I, fuel: *usize) ?Value {
    if (limit == .i32_const) return .{ .offset = limit.i32_const };
    if (limit != .local_get or fuel.* == 0) return null;
    fuel.* -= 1;
    const l = limit.local_get;
    var p = site;
    while (true) {
        var j = p.index;
        while (j > 0) {
            j -= 1;
            const op = &p.body[j];
            if (ast.writes(op.*, l)) {
                const unknown = Value{ .local = l, .definition = op };
                if (j == 0) return unknown;
                p.index = j - 1;
                if (valueAt(p, p.body[j - 1], fuel)) |v| return v;
                if (j >= 3 and p.body[j - 1] == .i32_add) {
                    p.index = j - 3;
                    var x = valueAt(p, p.body[j - 3], fuel) orelse return unknown;
                    const y = valueAt(p, p.body[j - 2], fuel) orelse return unknown;
                    if (x.local != null and y.local != null) return unknown;
                    if (y.local != null) {
                        x.local = y.local;
                        x.definition = y.definition;
                    }
                    x.offset +%= y.offset;
                    return x;
                }
                return unknown;
            }
            if (ast.written(p.body[j..][0..1], l)) return .{ .local = l, .definition = op };
        }
        const parent = p.parent orelse return .{ .local = l };
        const control = &parent.body[parent.index];
        if (control.* == .loop and ast.written(control.loop.body, l))
            return .{ .local = l, .definition = control };
        p = parent.*;
    }
}

pub fn exactTrips(c: Counted, site: ast.Site) ?u64 {
    var fuel: usize = 40;
    const init = valueAt(site, ast.get(c.step.local), &fuel) orelse return null;
    const bound = valueAt(site, c.limit, &fuel) orelse return null;
    if (init.local != bound.local or init.definition != bound.definition) return null;
    if (c.test_ == .ne) {
        const stride: u32 = @bitCast(c.step.delta);
        const distance: u32 = @bitCast(bound.offset -% init.offset);
        const shift: u5 = @intCast(@ctz(stride));
        const period = @as(u64, 1) << (@as(u6, 32) - shift);
        if (@ctz(distance) < shift) return null;
        const odd = stride >> shift;
        // Newton iteration doubles the number of correct inverse bits.
        var inv: u32 = 1;
        for (0..5) |_| inv *%= 2 -% odd *% inv;
        const trips = ((distance >> shift) *% inv) & (period - 1);
        return if (trips == 0 and c.exit == null) period else trips;
    }
    if (init.local != null or c.step.delta <= 0) return null;
    const signed = c.test_ == .lt_s;
    const x: i64 = if (signed) init.offset else @as(u32, @bitCast(init.offset));
    const y: i64 = if (signed) bound.offset else @as(u32, @bitCast(bound.offset));
    const n = @max(@as(i64, @intFromBool(c.exit == null)), @divFloor(y - x + c.step.delta - 1, c.step.delta));
    const max: i64 = if (signed) std.math.maxInt(i32) else std.math.maxInt(u32);
    return if (x + n * c.step.delta <= max) @intCast(n) else null;
}

fn fullWithinBudget(n: ?u64, size: usize) bool {
    return n != null and n.? <= 8 and n.? * size <= (if (n.? <= 6) @as(usize, 384) else 160);
}

fn initialConstant(c: Counted, site: ast.Site) ?i32 {
    var fuel: usize = 40;
    const v = valueAt(site, ast.get(c.step.local), &fuel) orelse return null;
    return if (v.local == null) v.offset else null;
}

/// A small fully unrolled loop has a literal IV at each use. Maintaining
/// an extra address recurrence there would still cost an add per copy.
pub fn specializesCounter(site: ast.Site, body: []const I) bool {
    const c = Counted.parse(body) orelse return false;
    return initialConstant(c, site) != null and fullWithinBudget(exactTrips(c, site), ast.count(c.work) + c.header.len);
}

const Copy = struct {
    iv: u32,
    // Relative to the group entry, before or after the original update.
    delta: i32 = 0,
    initial: ?i32 = null,
    folded: bool = true,
    // Change in the number of labels between this copy and the outer block.
    labels: i32,
    site: ast.Site,

    fn counter(c: Copy, a: A, out: *List, extra: i32) !void {
        const offset = c.delta +% extra;
        if (c.initial) |v| {
            try out.append(a, ast.literal(v +% offset));
        } else {
            try out.append(a, ast.get(c.iv));
            if (offset != 0) try out.appendSlice(a, &.{ ast.literal(offset), .i32_add });
        }
    }

    fn displacement(ops: []const I) ?i32 {
        if (ops.len < 2 or ops[0] != .i32_const) return null;
        return switch (ops[1]) {
            .i32_add => ops[0].i32_const,
            .i32_sub => -%ops[0].i32_const,
            else => null,
        };
    }

    // Keep (base + IV) as a shared expression across the four copies.
    // Only explicit i32 arithmetic wraps. A load's memarg stays untouched.
    fn copyIV(c: Copy, a: A, out: *List, rest: []const I) !usize {
        if (displacement(rest)) |n| {
            try c.counter(a, out, n);
            return 2;
        }
        const base_first = rest.len != 0 and rest[0] == .i32_add;
        const base_second = rest.len >= 2 and rest[1] == .i32_add and
            (rest[0] == .global_get or (rest[0] == .local_get and rest[0].local_get != c.iv));
        if (!base_first and !base_second) {
            try c.counter(a, out, 0);
            return 0;
        }
        const n: usize = if (base_first) 1 else 2;
        if (base_second) try out.append(a, rest[0]);
        const extra = displacement(rest[n..]);
        if (c.initial != null) {
            try c.counter(a, out, extra orelse 0);
            try out.append(a, .i32_add);
        } else {
            try out.appendSlice(a, &.{ ast.get(c.iv), .i32_add });
            const offset = c.delta +% (extra orelse 0);
            if (offset != 0) try out.appendSlice(a, &.{ ast.literal(offset), .i32_add });
        }
        return n + if (extra != null) @as(usize, 2) else 0;
    }

    fn emptyTarget(c: Copy, distance: u32) bool {
        var parent = c.site.parent;
        for (1..distance) |_| parent = if (parent) |p| p.parent else return false;
        const p = parent orelse return false; // implicit function label
        return switch (p.body[p.index]) {
            .block, .loop => |b| b.bt == .empty,
            .if_ => |b| b.bt == .empty,
            else => false,
        };
    }

    fn body(c: Copy, a: A, input: []const I, depth: u32) A.Error![]const I {
        var out: List = .empty;
        var j: usize = 0;
        while (j < input.len) : (j += 1) {
            const op = input[j];
            switch (op) {
                .block => |b| try out.append(a, .{ .block = .{ .bt = b.bt, .body = try c.body(a, b.body, depth + 1) } }),
                .if_ => |b| try out.append(a, .{ .if_ = .{
                    .bt = b.bt,
                    .then_body = try c.body(a, b.then_body, depth + 1),
                    .else_body = if (b.else_body) |e| try c.body(a, e, depth + 1) else null,
                } }),
                .br => |d| {
                    if (d <= depth) {
                        try out.append(a, op);
                    } else {
                        if (c.folded and c.delta != 0) {
                            try c.counter(a, &out, 0);
                            try out.append(a, ast.set(c.iv));
                        }
                        try out.append(a, .{ .br = @intCast(@as(i64, d) + c.labels) });
                    }
                },
                .br_if => |d| {
                    if (d <= depth) {
                        try out.append(a, op);
                        continue;
                    }
                    const target: u32 = @intCast(@as(i64, d) + c.labels);
                    if (c.folded and c.delta != 0) {
                        // For a value-carrying target the arguments are below
                        // the condition. Its copies keep the real IV instead.
                        std.debug.assert(c.emptyTarget(d - depth));
                        var taken: List = .empty;
                        try c.counter(a, &taken, 0);
                        try taken.appendSlice(a, &.{ ast.set(c.iv), .{ .br = target + 1 } });
                        try out.append(a, .{ .if_ = .{ .bt = .empty, .then_body = taken.items, .else_body = null } });
                    } else try out.append(a, .{ .br_if = target });
                },
                .local_get => |l| {
                    if (!c.folded or l != c.iv) {
                        try out.append(a, op);
                        continue;
                    }
                    j += try c.copyIV(a, &out, input[j + 1 ..]);
                },
                else => try out.append(a, op),
            }
        }
        return out.items;
    }

    fn canDefer(c: Copy, input: []const I, depth: u32) bool {
        for (input) |op| switch (op) {
            .br_if => |d| if (d > depth and !c.emptyTarget(d - depth)) return false,
            .block => |b| if (!c.canDefer(b.body, depth + 1)) return false,
            .if_ => |b| {
                if (!c.canDefer(b.then_body, depth + 1)) return false;
                if (b.else_body) |e| if (!c.canDefer(e, depth + 1)) return false;
            },
            else => {},
        };
        return true;
    }
};

fn testOps(a: A, out: *List, c: Counted, continue_: bool, depth: u32) !void {
    try out.appendSlice(a, &.{ ast.get(c.step.local), c.limit, switch (c.test_) {
        .ne => if (continue_) .i32_ne else .i32_eq,
        .lt_s => if (continue_) .i32_lt_s else .i32_ge_s,
        .lt_u => if (continue_) .i32_lt_u else .i32_ge_u,
    }, .{ .br_if = depth } });
}

fn loop(a: A, out: *List, body: []const I) !void {
    try out.append(a, .{ .loop = .{ .bt = .empty, .body = body } });
}

const Unroll = struct {
    growth_left: usize = 4096,

    pub fn visit(p: *Unroll, a: A, site: ast.Site, op: I, out: *List) !bool {
        if (op != .loop or op.loop.bt != .empty) return false;
        if (op.loop.body.len > 245) return false;
        // Inspect original children. Expanding an inner loop must not make
        // its former parent eligible for repeated expansion in this pass.
        const c = Counted.parse(site.body[site.index].loop.body) orelse return false;
        const size = ast.count(c.work) + c.header.len;
        const n = exactTrips(c, site);
        const full = fullWithinBudget(n, size);
        const partial = n != null and n.? > 8 and n.? % 4 == 0 and 4 * size <= 240;
        const stride = c.step.delta;
        const dynamic = !full and !partial and size <= 45 and stride > 0 and stride <= std.math.maxInt(i32) / 4 and
            std.math.isPowerOfTwo(@as(u32, @intCast(stride)));
        if (!full and !partial and !dynamic) return false;
        const growth = if (full) size * @as(usize, @intCast(n.?)) else size * 5 + 20;
        if (growth > p.growth_left) return false;

        var work = try a.dupe(I, c.work);
        var update = c.update;
        if (c.stacked_bound) {
            // The compare consumes this invariant and the bottom-test tee.
            update -= 1;
            std.mem.copyForwards(I, work[update .. work.len - 1], work[update + 1 ..]);
            work = work[0 .. work.len - 1];
        }
        // A bottom-test tee feeds the removed condition. Other tees keep
        // their value on the original operand stack.
        if (c.tee_test) work[work.len - 1] = ast.set(c.step.local);
        var group: List = .empty;
        const reps: usize = if (full) @intCast(n.?) else 4;
        // The per-copy discard block of a top test replaces one original
        // label. Dynamic groups also have a block around their main loop.
        var copy: Copy = .{
            .iv = c.step.local,
            .initial = if (full) initialConstant(c, site) else null,
            .labels = @as(i32, @intFromBool(c.exit != null)) - @as(i32, @intFromBool(full)) + @as(i32, @intFromBool(dynamic)),
            .site = site,
        };
        copy.folded = copy.canDefer(work, 0);
        for (0..reps) |_| {
            var part: List = .empty;
            const dest = if (c.exit != null) &part else &group;
            try dest.appendSlice(a, c.header);
            if (copy.folded) {
                try dest.appendSlice(a, try copy.body(a, work[0..update], 0));
                copy.delta +%= stride;
                if (work[update + 3] == .local_tee) try copy.counter(a, dest, 0);
                try dest.appendSlice(a, try copy.body(a, work[update + 4 ..], 0));
            } else try dest.appendSlice(a, try copy.body(a, work, 0));
            if (c.exit != null) {
                try part.append(a, .{ .br = 0 });
                try group.append(a, .{ .block = .{ .bt = .empty, .body = part.items } });
            }
        }
        if (copy.folded and reps != 0) {
            try copy.counter(a, &group, 0);
            try group.append(a, ast.set(c.step.local));
        }
        if (full) {
            try out.appendSlice(a, group.items);
            try out.appendSlice(a, c.header);
            if (c.exit) |d| try out.append(a, .{ .br = d - 1 });
        } else if (partial) {
            var main: List = .empty;
            try main.appendSlice(a, c.header);
            if (c.exit) |d| try testOps(a, &main, c, false, d);
            try main.appendSlice(a, group.items);
            if (c.exit == null) try testOps(a, &main, c, true, 0) else try main.append(a, .{ .br = 0 });
            try loop(a, out, main.items);
        } else {
            // Normalize a do/while by peeling its mandatory first iteration.
            copy.folded = false;
            copy.labels = -1;
            if (c.exit == null) try out.appendSlice(a, try copy.body(a, work, 0));
            var main: List = .empty;
            if (c.test_ != .ne) try testOps(a, &main, c, false, 1);
            // Unsigned modular distance >= 4*step implies no intervening
            // equality. A zero distance always goes through the scalar test.
            try main.appendSlice(a, &.{ c.limit, ast.get(c.step.local), .i32_sub, ast.literal(4 * stride), .i32_lt_u, .{ .br_if = 1 } });
            try main.appendSlice(a, group.items);
            try main.append(a, .{ .br = 0 });
            var main_block: List = .empty;
            try loop(a, &main_block, main.items);
            try out.append(a, .{ .block = .{ .bt = .empty, .body = main_block.items } });
            if (c.exit != null) try out.append(a, op) else {
                var scalar: List = .empty;
                try testOps(a, &scalar, c, false, 1);
                copy.labels = 1;
                try scalar.appendSlice(a, try copy.body(a, work, 0));
                try scalar.append(a, .{ .br = 0 });
                var scalar_block: List = .empty;
                try loop(a, &scalar_block, scalar.items);
                try out.append(a, .{ .block = .{ .bt = .empty, .body = scalar_block.items } });
            }
        }
        const added = ast.count(out.items) -| (1 + ast.count(op.loop.body));
        if (added > p.growth_left) return false;
        p.growth_left -= added;
        return true;
    }
};

pub fn optimize(a: A, code: ast.Code) !ast.Code {
    var pass: Unroll = .{};
    return .{ .locals = code.locals, .body = try ast.rewrite(a, &pass, code.body, null) };
}
