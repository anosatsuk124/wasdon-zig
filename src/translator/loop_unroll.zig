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
        if (top) {
            if (body[0] == .local_get and body[1] == .i32_eqz) {
                local = body[0].local_get;
                start = 2;
            } else {
                const swapped = body[1] == .local_get and ast.written(body, body[1].local_get);
                const cursor = if (swapped) body[1] else body[0];
                if (cursor != .local_get) return null;
                local = cursor.local_get;
                limit = if (swapped) body[0] else body[1];
                test_ = switch (body[2]) {
                    .i32_eq => .ne,
                    .i32_ge_u => if (!swapped) .lt_u else return null,
                    .i32_ge_s => if (!swapped) .lt_s else return null,
                    .i32_le_u => if (swapped) .lt_u else return null,
                    .i32_le_s => if (swapped) .lt_s else return null,
                    else => return null,
                };
                start = 3;
            }
            if (body[start] != .br_if or body[start].br_if == 0) return null;
            exit = body[start].br_if;
            start += 1;
        } else {
            switch (body[end - 1]) {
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
        if (end < start + 4) return null;
        const work = body[start..end];
        if (!ast.localControl(work, 0, false)) return null;
        for (0..work.len - 3) |i| {
            const step = ast.stepAt(work[i..]) orelse continue;
            if (step.local != local or ast.written(work[0..i], local) or ast.written(work[i + 4 ..], local)) continue;
            const tee_test = !top and body[end - 1] == .local_tee and body[end] != .local_get;
            if (tee_test and i + 4 != work.len) return null;
            return .{ .work = work, .start = start, .update = i, .step = step, .test_ = test_, .limit = limit, .tee_test = tee_test, .exit = exit };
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
    return n != null and n.? <= 8 and n.? * size <= 160;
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
    return initialConstant(c, site) != null and fullWithinBudget(exactTrips(c, site), ast.count(c.work));
}

const Constant = struct { local: u32, value: i32 };

fn clone(a: A, work: []const I, constant: ?Constant) ![]const I {
    return wasm.instruction.rewrite(a, work, constant, struct {
        fn copy(known: ?Constant, op: I, out: *List, alloc: A) A.Error!void {
            if (known) |k| if (op == .local_get and op.local_get == k.local) {
                try out.append(alloc, ast.literal(k.value));
                return;
            };
            try out.append(alloc, op);
        }
    }.copy);
}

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
        const size = ast.count(c.work);
        const n = exactTrips(c, site);
        const full = fullWithinBudget(n, size);
        const partial = n != null and n.? > 8 and n.? % 4 == 0 and 4 * size <= 240;
        const stride = c.step.delta;
        const dynamic = !full and !partial and size <= 45 and stride > 0 and stride <= std.math.maxInt(i32) / 4 and
            std.math.isPowerOfTwo(@as(u32, @intCast(stride)));
        if (!full and !partial and !dynamic) return false;
        const growth = if (full) size * @as(usize, @intCast(n.?)) else size * 5 + 20;
        if (growth > p.growth_left) return false;
        p.growth_left -= growth;

        const work = try a.dupe(I, c.work);
        // A bottom-test tee feeds the removed condition. Other tees keep
        // their value on the original operand stack.
        if (c.tee_test) work[work.len - 1] = ast.set(c.step.local);
        const private_counter = work[c.update + 3] == .local_set and !reads(work[0..c.update], c.step.local) and
            !reads(work[c.update + 4 ..], c.step.local);
        var group: List = .empty;
        var value = if (full) initialConstant(c, site) else null;
        const reps: usize = if (full) @intCast(n.?) else 4;
        for (0..reps) |_| {
            var copy: List = .empty;
            const dest = if (c.exit != null) &copy else &group;
            if (value) |v| {
                try dest.appendSlice(a, try clone(a, work[0..c.update], .{ .local = c.step.local, .value = v }));
                value = v +% stride;
                if (work[c.update + 3] == .local_tee) try dest.append(a, ast.literal(value.?));
                try dest.appendSlice(a, try clone(a, work[c.update + 4 ..], .{ .local = c.step.local, .value = value.? }));
            } else if (private_counter) {
                try dest.appendSlice(a, try clone(a, work[0..c.update], null));
                try dest.appendSlice(a, try clone(a, work[c.update + 4 ..], null));
            } else try dest.appendSlice(a, try clone(a, work, null));
            // The original unconditional backedge discarded any excess
            // operands. Keep a lexical label for that discard in each copy.
            if (c.exit != null) {
                try copy.append(a, .{ .br = 0 });
                try group.append(a, .{ .block = .{ .bt = .empty, .body = copy.items } });
            }
        }
        if (value) |v| {
            if (reps != 0) try group.appendSlice(a, &.{ ast.literal(v), ast.set(c.step.local) });
        } else if (private_counter and reps != 0)
            try group.appendSlice(a, &.{ ast.get(c.step.local), ast.literal(stride *% @as(i32, @intCast(reps))), .i32_add, ast.set(c.step.local) });
        if (full) {
            try out.appendSlice(a, group.items);
            if (c.exit) |d| try out.append(a, .{ .br = d - 1 });
        } else if (partial) {
            var main: List = .empty;
            if (c.exit) |d| try testOps(a, &main, c, false, d);
            try main.appendSlice(a, group.items);
            if (c.exit == null) try testOps(a, &main, c, true, 0) else try main.append(a, .{ .br = 0 });
            try loop(a, out, main.items);
        } else {
            // Normalize a do/while by peeling its mandatory first iteration.
            if (c.exit == null) try out.appendSlice(a, try clone(a, work, null));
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
                try scalar.appendSlice(a, try clone(a, work, null));
                try scalar.append(a, .{ .br = 0 });
                var scalar_block: List = .empty;
                try loop(a, &scalar_block, scalar.items);
                try out.append(a, .{ .block = .{ .bt = .empty, .body = scalar_block.items } });
            }
        }
        return true;
    }
};

fn reads(body: []const I, l: u32) bool {
    return wasm.instruction.any(body, l, struct {
        fn read(local: u32, op: I) bool {
            return op == .local_get and op.local_get == local;
        }
    }.read);
}

pub fn optimize(a: A, code: ast.Code) !ast.Code {
    var pass: Unroll = .{};
    return .{ .locals = code.locals, .body = try ast.rewrite(a, &pass, code.body, null) };
}
