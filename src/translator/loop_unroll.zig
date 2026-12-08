//! Counted loops with a single backedge. Runtime range checks permit load
//! reuse across stores only when both spans are disjoint and in bounds.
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

const Pointer = struct {
    step: ast.Step,
    offset: i32 = 0,

    fn address(p: Pointer, a: A, out: *List, extra: i32) !void {
        try out.append(a, ast.get(p.step.local));
        const n = p.offset +% extra;
        if (n != 0) try out.appendSlice(a, &.{ ast.literal(n), .i32_add });
    }
};

// An outward edge could observe a partially advanced pointer. Keep all
// such updates in place unless the copy reaches its end unconditionally.
fn secondaryPointers(a: A, work: []const I, primary: u32) ![]Pointer {
    for (work) |op| switch (op) {
        .br, .br_if, .br_table, .block, .loop, .if_, .return_, .return_call, .return_call_indirect, .unreachable_ => return &.{},
        else => {},
    };
    var ptrs: std.ArrayList(Pointer) = .empty;
    for (work, 0..) |_, i| {
        const step = ast.stepAt(work[i..]) orelse continue;
        if (step.local == primary or ast.written(work[0..i], step.local) or ast.written(work[i + 4 ..], step.local)) continue;
        try ptrs.append(a, .{ .step = step });
    }
    return ptrs.items;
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
    pointers: []Pointer = &.{},

    fn pointer(c: Copy, local: u32) ?*Pointer {
        for (c.pointers) |*p| if (p.step.local == local) return p;
        return null;
    }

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
        if (base_second) {
            const ptr = if (rest[0] == .local_get) c.pointer(rest[0].local_get) else null;
            if (ptr) |p| try p.address(a, out, 0) else try out.append(a, rest[0]);
        }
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
            if (c.folded and c.pointers.len != 0) {
                if (ast.stepAt(input[j..])) |step| {
                    if (c.pointer(step.local)) |ptr| {
                        ptr.offset +%= step.delta;
                        if (input[j + 3] == .local_tee) try ptr.address(a, &out, 0);
                        j += 3;
                        continue;
                    }
                }
                if (op == .local_get) {
                    if (c.pointer(op.local_get)) |ptr| {
                        const extra = displacement(input[j + 1 ..]);
                        try ptr.address(a, &out, extra orelse 0);
                        if (extra != null) j += 2;
                        continue;
                    }
                }
            }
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

// A straight-line sequence of complete statements leaves no operands
// for a backedge to discard. Keeping such copies in one block also lets
// ordinary address CSE reuse p + offset across copy boundaries.
fn completeStatements(body: []const I) bool {
    var end = body.len;
    while (end != 0) {
        end -= 1;
        const op = body[end];
        const inputs: usize = switch (op) {
            .nop => 0,
            .local_set, .global_set, .drop => 1,
            else => if (ast.Mem.of(op)) |m| (if (m.store) 2 else return false) else return false,
        };
        for (0..inputs) |_| end = ast.operandStart(body, end) orelse return false;
    }
    return true;
}

fn hasReadsAndWrites(work: []const I) bool {
    var reads: usize = 0;
    var writes = false;
    for (work) |op| if (ast.Mem.of(op)) |m| {
        if (m.store) writes = true else reads += 1;
    };
    return writes and reads >= 2;
}

fn serialLoadChain(work: []const I) bool {
    var chain = false;
    for (work, 0..) |op, j| {
        if (ast.Mem.of(op)) |m| {
            if (m.store or j == 0 or work[j - 1] != .local_get) return false;
            const cursor = work[j - 1].local_get;
            var k = j + 1;
            if (k < work.len and work[k] == .local_tee and work[k].local_tee != cursor) k += 1;
            if (Copy.displacement(work[k..]) != null) k += 2;
            if (k == work.len or !ast.writes(work[k], cursor)) return false;
            chain = true;
        }
    }
    return chain;
}

const Affine = struct { step: ?ast.Step = null, offset: i32 = 0 };

const Span = struct {
    base: ast.Step,
    lo: i64,
    hi: i64,
    // A Wasm memarg adds in widened arithmetic *after* the modular address.
    // Disjoint effective addresses alone do not prove this addition can move.
    min_address: i64,
};

const Read = struct {
    op: I,
    offset: i64,
    first_use: usize,
    last_use: usize,
    slot: u32 = undefined,
};

const Window = struct {
    read: ?Span = null,
    write: ?Span = null,
    loads: std.ArrayList(Read) = .empty,
    sites: std.AutoHashMapUnmanaged(*const I, usize) = .empty,

    fn analyze(a: A, group: []const I, primary: ast.Step, pointers: []const Pointer) !?Window {
        var w: Window = .{};
        var locals: std.AutoHashMapUnmanaged(u32, ?Affine) = .empty;
        try locals.put(a, primary.local, .{ .step = primary });
        for (pointers) |ptr| try locals.put(a, ptr.step.local, .{ .step = ptr.step });
        if (!try w.scan(a, &locals, group) or w.read == null or w.write == null or w.read.?.base.local == w.write.?.base.local or
            w.sites.count() < w.loads.items.len + 2 or w.loads.items.len > 32) return null;
        const per_copy = @divExact(w.sites.count(), 4);
        for (w.loads.items) |r| {
            if (r.first_use / per_copy != r.last_use / per_copy) return w;
        }
        return null;
    }

    fn scan(w: *Window, a: A, locals: *std.AutoHashMapUnmanaged(u32, ?Affine), body: []const I) A.Error!bool {
        var stack: std.ArrayList(?Affine) = .empty;
        for (body) |*op| switch (op.*) {
            .block => |b| {
                // The top-tested unroller encloses each copy in a discard block.
                if (b.bt != .empty or b.body.len == 0 or b.body[b.body.len - 1] != .br or b.body[b.body.len - 1].br != 0) return false;
                if (!try w.scan(a, locals, b.body[0 .. b.body.len - 1])) return false;
            },
            .i32_const => |n| try stack.append(a, .{ .offset = n }),
            .local_get => |l| try stack.append(a, locals.get(l) orelse null),
            .local_set, .local_tee => |l| {
                if (stack.items.len == 0) return false;
                const v = stack.items[stack.items.len - 1];
                try locals.put(a, l, v);
                if (op.* == .local_set) _ = stack.pop();
            },
            .i32_add, .i32_sub => {
                if (stack.items.len < 2) return false;
                const y = stack.pop().?;
                const x = stack.pop().?;
                const value: ?Affine = if (x != null and y != null and !(x.?.step != null and y.?.step != null) and
                    !(op.* == .i32_sub and y.?.step != null)) .{
                    .step = x.?.step orelse y.?.step,
                    .offset = if (op.* == .i32_add) x.?.offset +% y.?.offset else x.?.offset -% y.?.offset,
                } else null;
                try stack.append(a, value);
            },
            .drop, .global_set => {
                if (stack.items.len == 0) return false;
                _ = stack.pop();
            },
            else => {
                if (ast.Mem.of(op.*)) |m| {
                    if (stack.items.len < 1 + @as(usize, @intFromBool(m.store))) return false;
                    if (m.store) _ = stack.pop();
                    const addr = stack.pop().? orelse return false;
                    const step = addr.step orelse return false;
                    if (step.delta <= 0 or step.delta > std.math.maxInt(i32) / 4) return false;
                    const offset = @as(i64, addr.offset) + m.offset;
                    const side = if (m.store) &w.write else &w.read;
                    if (side.*) |*span| {
                        if (span.base.local != step.local) return false;
                        span.lo = @min(span.lo, offset);
                        span.hi = @max(span.hi, offset + m.width);
                        span.min_address = @min(span.min_address, addr.offset);
                    } else side.* = .{ .base = step, .lo = offset, .hi = offset + m.width, .min_address = addr.offset };
                    if (!m.store) {
                        const index = for (w.loads.items, 0..) |r, i| {
                            if (std.meta.activeTag(r.op) == std.meta.activeTag(op.*) and r.offset == offset) break i;
                        } else blk: {
                            try w.loads.append(a, .{ .op = op.*, .offset = offset, .first_use = w.sites.count(), .last_use = w.sites.count() });
                            break :blk w.loads.items.len - 1;
                        };
                        w.loads.items[index].last_use = w.sites.count();
                        try w.sites.put(a, op, index);
                        try stack.append(a, null);
                    }
                } else {
                    const n = ast.operandInputs(op.*) orelse return false;
                    if (n > stack.items.len) return false;
                    stack.shrinkRetainingCapacity(stack.items.len - n);
                    try stack.append(a, null);
                }
            },
        };
        return true;
    }

    fn cachedGroup(w: Window, a: A, t: *Temps, body: []const I, latch: []const I) ![]const I {
        var main: List = .empty;
        for (w.loads.items) |*r| {
            r.slot = try t.fresh(ast.Mem.of(r.op).?.ty);
            try main.append(a, ast.get(w.read.?.base.local));
            // The guard proves nonwrapping effective addresses. Positive
            // displacements can be encoded directly in the load immediate.
            const immediate = std.math.cast(u32, r.offset) orelse 0;
            if (immediate == 0 and r.offset != 0)
                try main.appendSlice(a, &.{ ast.literal(@truncate(r.offset)), .i32_add });
            const load: I = switch (r.op) {
                inline else => |arg, tag| if (comptime @TypeOf(arg) == wasm.instruction.MemArg)
                    @unionInit(I, @tagName(tag), .{ .@"align" = arg.@"align", .offset = immediate })
                else
                    unreachable,
            };
            try main.appendSlice(a, &.{ load, ast.set(r.slot) });
        }
        try w.replaceLoads(a, body, &main);
        try main.appendSlice(a, latch);
        var result: List = .empty;
        try loop(a, &result, main.items);
        return result.items;
    }

    fn replaceLoads(w: Window, a: A, body: []const I, out: *List) A.Error!void {
        for (body) |*op| {
            if (w.sites.get(op)) |index| {
                // Remove a pure address, retaining assignments in local.tee.
                const end = out.items.len;
                const start = ast.operandStart(out.items, end) orelse end;
                const pure = start < end and for (out.items[start..]) |term| {
                    switch (term) {
                        .local_get, .i32_const, .i32_add, .i32_sub => {},
                        else => break false,
                    }
                } else true;
                if (pure) out.shrinkRetainingCapacity(start) else try out.append(a, .drop);
                try out.append(a, ast.get(w.loads.items[index].slot));
            } else if (op.* == .block) {
                var child: List = .empty;
                try w.replaceLoads(a, op.block.body, &child);
                try out.append(a, block(child.items));
            } else try out.append(a, op.*);
        }
    }

    fn edge(a: A, out: *List, span: Span, offset: i64, last: ?u32) !void {
        try out.appendSlice(a, &.{ ast.get(span.base.local), .i64_extend_i32_u });
        if (last) |count| {
            try out.append(a, ast.get(count));
            if (span.base.delta != 1) try out.appendSlice(a, &.{ .{ .i64_const = span.base.delta }, .i64_mul });
            try out.append(a, .i64_add);
        }
        if (offset != 0) try out.appendSlice(a, &.{ .{ .i64_const = offset }, .i64_add });
    }

    fn guard(w: Window, a: A, t: *Temps, out: *List, counter: ast.Step, trips: ?u64, endpoint: u32) !void {
        // This point is reached only for a nonempty group. Include every
        // four-copy iteration before the scalar tail; calculate in 64 bits
        // so that a memory of exactly 65536 pages is represented faithfully.
        const last: ?u32 = if (trips == null) blk: {
            const tmp = try t.fresh(.i64);
            try out.appendSlice(a, &.{ ast.get(endpoint), ast.get(counter.local), .i32_sub });
            const shift = @ctz(@as(u32, @intCast(counter.delta)));
            if (shift != 0) try out.appendSlice(a, &.{ ast.literal(shift), .i32_shr_u });
            try out.appendSlice(a, &.{ ast.literal(4), .i32_sub, .i64_extend_i32_u, ast.set(tmp) });
            break :blk tmp;
        } else null;
        const bytes = try t.fresh(.i64);
        try out.appendSlice(a, &.{ .memory_size, .i64_extend_i32_u, .{ .i64_const = 16 }, .i64_shl, ast.set(bytes) });
        var highs: [2]u32 = undefined;
        for ([2]Span{ w.read.?, w.write.? }, 0..) |span, i| {
            const delta = if (trips) |n| @as(i64, @intCast((n & ~@as(u64, 3)) - 4)) * span.base.delta else 0;
            try edge(a, out, span, span.hi + delta, last);
            highs[i] = try t.fresh(.i64);
            try out.appendSlice(a, &.{ .{ .local_tee = highs[i] }, ast.get(bytes), .i64_le_s });
            if (span.min_address < 0) {
                try edge(a, out, span, span.min_address, null);
                try out.appendSlice(a, &.{ .{ .i64_const = 0 }, .i64_ge_s, .i32_and });
            }
            if (i != 0) try out.append(a, .i32_and);
        }
        for ([2]Span{ w.write.?, w.read.? }, highs) |other, hi| {
            try out.append(a, ast.get(hi));
            try edge(a, out, other, other.lo, null);
            try out.append(a, .i64_le_s);
        }
        try out.appendSlice(a, &.{ .i32_or, .i32_and });
    }
};

const Unroll = struct {
    growth_left: usize = 4096,
    // The combined IV/unroll pass has the signature needed to allocate locals.
    temps: ?*Temps = null,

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
        // Traversing an unknown-length pointer chain has no independent
        // addresses to fold. Its first loads feed all the later copies.
        if (dynamic and n == null and serialLoadChain(c.work)) return false;
        const grouped = p.temps != null;
        const may_version = grouped and partial and p.temps.?.private_memory and hasReadsAndWrites(c.work);
        if (grouped and !dynamic and !may_version) return false;
        if (grouped and p.temps.?.next > std.math.maxInt(u32) - 256) return false;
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
        const discard = c.exit != null and !completeStatements(work);
        var copy: Copy = .{
            .iv = c.step.local,
            .initial = if (full) initialConstant(c, site) else null,
            .labels = @as(i32, @intFromBool(discard)) - @as(i32, @intFromBool(full)) + @as(i32, @intFromBool(dynamic or grouped)),
            .site = site,
        };
        copy.folded = copy.canDefer(work, 0);
        if (!full and c.header.len == 0 and copy.folded) copy.pointers = try secondaryPointers(a, work, c.step.local);
        for (0..reps) |_| {
            var part: List = .empty;
            const dest = if (discard) &part else &group;
            try dest.appendSlice(a, c.header);
            if (copy.folded) {
                try dest.appendSlice(a, try copy.body(a, work[0..update], 0));
                copy.delta +%= stride;
                if (work[update + 3] == .local_tee) try copy.counter(a, dest, 0);
                try dest.appendSlice(a, try copy.body(a, work[update + 4 ..], 0));
            } else try dest.appendSlice(a, try copy.body(a, work, 0));
            if (discard) {
                try part.append(a, .{ .br = 0 });
                try group.append(a, .{ .block = .{ .bt = .empty, .body = part.items } });
            }
        }
        for (copy.pointers) |ptr| {
            try ptr.address(a, &group, 0);
            try group.append(a, ast.set(ptr.step.local));
        }
        if (copy.folded and reps != 0) {
            try copy.counter(a, &group, 0);
            try group.append(a, ast.set(c.step.local));
        }
        if (full) {
            try out.appendSlice(a, group.items);
            try out.appendSlice(a, c.header);
            if (c.exit) |d| try out.append(a, .{ .br = d - 1 });
        } else if (grouped) {
            const t = p.temps.?;
            const saved_count = t.locals.items.len;
            const saved_next = t.next;
            const window = if (t.private_memory and copy.pointers.len != 0) try Window.analyze(a, group.items, c.step, copy.pointers) else null;
            if (may_version and window == null) return false;
            try p.countedGroups(a, out, c, n, work, copy, &group, window);
            if (ast.count(out.items) -| (1 + ast.count(op.loop.body)) > p.growth_left) {
                t.locals.shrinkRetainingCapacity(saved_count);
                t.next = saved_next;
                return false;
            }
        } else if (partial) {
            // The exact positive trip count is a multiple of four. Enter
            // the first group directly and compare against the reached IV,
            // even if an ordered scalar loop would overshoot its bound.
            const end = if (c.test_ == .ne) c.limit else ast.literal(initialConstant(c, site).? +%
                stride *% @as(i32, @bitCast(@as(u32, @truncate(n.?)))));
            try group.appendSlice(a, &.{ end, ast.get(c.step.local), .i32_ne, .{ .br_if = 0 } });
            try loop(a, out, group.items);
            try out.appendSlice(a, c.header);
            if (c.exit) |d| try out.append(a, .{ .br = d - 1 });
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
    fn countedGroups(p: *Unroll, a: A, out: *List, c: Counted, trips: ?u64, work: []const I, template: Copy, group: *List, window: ?Window) !void {
        var scalar = template;
        scalar.folded = false;
        scalar.labels = -1;
        const iv = ast.get(c.step.local);
        const stride = c.step.delta;
        const span = if (trips) |n| @as(i32, @bitCast(@as(u32, @truncate(n & ~@as(u64, 3))) *% @as(u32, @bitCast(stride)))) else null;
        if (trips == null and c.exit == null) try out.appendSlice(a, try scalar.body(a, work, 0));

        var entry: List = .empty;
        if (trips == null and c.test_ != .ne) try testOps(a, &entry, c, false, 0);
        const endpoint = try p.temps.?.fresh(.i32);
        if (span) |distance| {
            try entry.appendSlice(a, &.{ iv, ast.literal(distance), .i32_add });
        } else {
            // Round the unsigned modular distance down to whole groups. For
            // ordered tests the entry comparison establishes the ordering first.
            try entry.appendSlice(a, &.{ c.limit, c.limit, iv, .i32_sub, ast.literal(4 * stride - 1), .i32_and, .i32_sub });
        }
        try entry.append(a, ast.set(endpoint));
        if (trips == null or trips.? < 4) try entry.appendSlice(a, &.{ ast.get(endpoint), iv, .i32_eq, .{ .br_if = 0 } });
        const latch = [_]I{ ast.get(endpoint), iv, .i32_ne, .{ .br_if = 0 } };
        if (window) |w| {
            const fast = try w.cachedGroup(a, p.temps.?, group.items, &latch);
            try w.guard(a, p.temps.?, &entry, c.step, trips, endpoint);
            try group.appendSlice(a, &latch);
            var slow: List = .empty;
            try loop(a, &slow, group.items);
            try entry.append(a, .{ .if_ = .{ .bt = .empty, .then_body = fast, .else_body = slow.items } });
        } else {
            try group.appendSlice(a, &latch);
            try loop(a, &entry, group.items);
        }
        try out.append(a, block(entry.items));

        try out.appendSlice(a, c.header);
        if (trips == null or trips.? % 4 != 0) {
            var tail: List = .empty;
            scalar.labels = 1 + @as(i32, @intFromBool(c.exit != null));
            const body = try scalar.body(a, work, 0);
            if (c.exit != null) {
                var discard: List = .empty;
                try discard.appendSlice(a, body);
                try discard.append(a, .{ .br = 0 });
                try tail.append(a, block(discard.items));
            } else try tail.appendSlice(a, body);
            try tail.appendSlice(a, c.header);
            try tail.appendSlice(a, &.{ c.limit, iv, switch (c.test_) {
                .ne => I.i32_ne,
                .lt_s => I.i32_gt_s,
                .lt_u => I.i32_gt_u,
            }, .{ .br_if = 0 } });
            var cleanup: List = .empty;
            if (trips == null) try testOps(a, &cleanup, c, false, 0);
            try loop(a, &cleanup, tail.items);
            try out.append(a, block(cleanup.items));
        }
        if (c.exit) |d| try out.append(a, .{ .br = d - 1 });
    }
};

pub fn optimize(a: A, code: ast.Code) !ast.Code {
    var pass: Unroll = .{};
    return .{ .locals = code.locals, .body = try ast.rewrite(a, &pass, code.body, null) };
}

fn block(body: []const I) I {
    return .{ .block = .{ .bt = .empty, .body = body } };
}

const Temps = struct {
    a: A,
    next: u32,
    private_memory: bool,
    locals: std.ArrayList(wasm.module.LocalGroup),

    fn fresh(t: *Temps, ty: wasm.types.ValType) !u32 {
        const slot = t.next;
        t.next += 1;
        try t.locals.append(t.a, .{ .ty = ty, .count = 1 });
        return slot;
    }
};

pub fn optimizeGroups(a: A, code: ast.Code, params: usize, mod: wasm.Module) !ast.Code {
    const first = ast.localCount(code, params);
    if (first > std.math.maxInt(u32) - 4096) return code;
    // The versioned load window computes ranges from memory32 pointers.
    var private_memory = !mod.usesMemory64();
    for (mod.memories) |m| if (m.shared) {
        private_memory = false;
    };
    for (mod.imports) |imp| if (imp.desc == .memory and imp.desc.memory.shared) {
        private_memory = false;
    };
    var t: Temps = .{ .a = a, .next = @intCast(first), .private_memory = private_memory, .locals = .empty };
    var p: Unroll = .{ .temps = &t };
    try t.locals.appendSlice(a, code.locals);
    const body = try ast.rewrite(a, &p, code.body, null);
    return .{ .body = body, .locals = if (body.ptr == code.body.ptr) code.locals else t.locals.items };
}
