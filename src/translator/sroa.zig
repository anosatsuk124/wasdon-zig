//! Scalar replacement of consistently typed shadow-stack slots.
//! Linear memory remains observable after a return, a trap, or a host call.
const std = @import("std");
const wasm = @import("wasm");
const ast = @import("wasm_pass.zig");
const A = ast.A;
const I = ast.I;
const List = ast.List;
const Ty = wasm.types.ValType;

const Mem = ast.Mem;

const Slot = struct {
    ty: Ty,
    add: i32, // explicit modular i32.add, distinct from the memory immediate
    offset: u32,
    width: u32,
    repeated: bool,
    eligible: bool,
    local: u32 = 0,

    fn start(s: Slot) u32 {
        return @intCast(@as(i64, s.add) + s.offset);
    }

    fn address(s: Slot, a: A, out: *List, frame: u32) !void {
        try out.append(a, ast.get(frame));
        if (s.add != 0) try out.appendSlice(a, &.{ ast.literal(s.add), .i32_add });
    }

    fn memOp(s: Slot, store: bool) I {
        const m = wasm.instruction.MemArg{ .@"align" = 0, .offset = s.offset };
        return switch (s.ty) {
            .v128, .funcref, .externref, .exnref, .exnref_nonnull => unreachable, // Linear memory slots only hold numbers.
            .i32 => if (store) .{ .i32_store = m } else .{ .i32_load = m },
            .i64 => if (store) .{ .i64_store = m } else .{ .i64_load = m },
            .f32 => if (store) .{ .f32_store = m } else .{ .f32_load = m },
            .f64 => if (store) .{ .f64_store = m } else .{ .f64_load = m },
        };
    }
};

const pureInputs = ast.pureInputs;
const operandStart = ast.operandStart;

const Address = struct { start: usize, add: i32 };

fn frameAddress(body: []const I, end: usize, frame: u32) ?Address {
    if (end == 0) return null;
    if (body[end - 1] == .local_get and body[end - 1].local_get == frame) return .{ .start = end - 1, .add = 0 };
    if (end < 3 or body[end - 1] != .i32_add) return null;
    const x = body[end - 3];
    const y = body[end - 2];
    if (x == .local_get and x.local_get == frame and y == .i32_const) return .{ .start = end - 3, .add = y.i32_const };
    if (y == .local_get and y.local_get == frame and x == .i32_const) return .{ .start = end - 3, .add = x.i32_const };
    return null;
}

const Range = struct {
    start: u32,
    end: u32,
    fn overlaps(x: Range, y: Range) bool {
        return x.start < y.end and y.start < x.end;
    }
};
// Bounds relative to the frame, or absolute bounds on an unsigned index.
// Limit the expression depth and require nonwrapping index arithmetic.
const Bounds = struct { frame: bool, lo: u32, hi: u32 };

fn boundedAddress(expr: []const I, frame: u32, fuel: u8) ?Bounds {
    if (expr.len == 0 or fuel == 0) return null;
    const last = expr[expr.len - 1];
    if (expr.len == 1) {
        if (last == .local_get and last.local_get == frame) return .{ .frame = true, .lo = 0, .hi = 0 };
        if (last == .i32_const and last.i32_const >= 0) {
            const k: u32 = @intCast(last.i32_const);
            return .{ .frame = false, .lo = k, .hi = k };
        }
        return null;
    }
    if (last == .i32_load8_u or last == .i32_load16_u)
        return .{ .frame = false, .lo = 0, .hi = if (last == .i32_load8_u) 255 else 65535 };
    if (last != .i32_add and last != .i32_and and last != .i32_shl) return null;
    const split = operandStart(expr, expr.len - 1) orelse return null;
    const x = expr[0..split];
    const y = expr[split .. expr.len - 1];
    if (last == .i32_and) {
        for ([2][]const I{ x, y }) |term| {
            if (term.len == 1 and term[0] == .i32_const and term[0].i32_const >= 0)
                return .{ .frame = false, .lo = 0, .hi = @intCast(term[0].i32_const) };
        }
        return null;
    }
    const left = boundedAddress(x, frame, fuel - 1) orelse return null;
    if (last == .i32_shl) {
        if (left.frame or y.len != 1 or y[0] != .i32_const) return null;
        const shift: u5 = @truncate(@as(u32, @bitCast(y[0].i32_const)));
        if (left.hi > @as(u32, std.math.maxInt(u32)) >> shift) return null;
        return .{ .frame = false, .lo = left.lo << shift, .hi = left.hi << shift };
    }
    const right = boundedAddress(y, frame, fuel - 1) orelse return null;
    if (left.frame and right.frame) return null;
    return .{ .frame = left.frame or right.frame, .lo = std.math.add(u32, left.lo, right.lo) catch return null, .hi = std.math.add(u32, left.hi, right.hi) catch return null };
}

const State = struct { valid: bool = false, dirty: bool = false };
const SlotsByOp = std.AutoHashMapUnmanaged(*const I, usize);

const Pass = struct {
    a: A,
    sp: u32,
    frame: u32,
    size: u32,
    slots: std.ArrayList(Slot) = .empty,
    ranges: std.AutoArrayHashMapUnmanaged(*const I, Range) = .empty,
    accesses: SlotsByOp = .empty,
    address_ops: SlotsByOp = .empty,
    frame_uses: usize = 0,
    classified: usize = 0,
    restored: bool = false,
    escaped: bool = false,
    eliminated: usize = 0,

    fn analyze(p: *Pass, body: []const I, in_loop: bool) A.Error!bool {
        for (body, 0..) |*op, j| switch (op.*) {
            .block, .loop => |b| {
                if (!try p.analyze(b.body, in_loop or op.* == .loop)) return false;
            },
            .if_ => |b| {
                if (!try p.analyze(b.then_body, in_loop)) return false;
                if (b.else_body) |e| if (!try p.analyze(e, in_loop)) return false;
            },
            .local_set, .local_tee => |l| if (l == p.frame) return false,
            .local_get => |l| {
                if (l == p.frame) p.frame_uses += 1;
            },
            .global_set => |g| if (g == p.sp) {
                const addr = frameAddress(body, j, p.frame) orelse return false;
                if (addr.add != p.size) return false;
                p.classified += 1;
                p.restored = true;
            },
            .memory_fill => {
                if (j < 3 or body[j - 1] != .i32_const or body[j - 1].i32_const < 0) continue;
                const end = operandStart(body, j - 1) orelse continue;
                const addr = frameAddress(body, end, p.frame) orelse continue;
                const limit = @as(i64, addr.add) + body[j - 1].i32_const;
                if (addr.add < 0 or limit > p.size) continue;
                try p.ranges.put(p.a, op, .{ .start = @intCast(addr.add), .end = @intCast(limit) });
                p.classified += 1;
            },
            else => {
                const m = Mem.of(op.*) orelse continue;
                const end = if (m.store) operandStart(body, j) orelse continue else j;
                const addr = frameAddress(body, end, p.frame) orelse {
                    const start = operandStart(body, end) orelse continue;
                    const r = boundedAddress(body[start..end], p.frame, 12) orelse continue;
                    const high = @as(u64, r.hi) + m.offset + m.width;
                    if (!r.frame or high > p.size) continue;
                    try p.ranges.put(p.a, op, .{ .start = r.lo + m.offset, .end = @intCast(high) });
                    p.classified += 1;
                    continue;
                };
                const offset = @as(i64, addr.add) + m.offset;
                if (offset < 0 or offset + m.width > p.size) continue;
                p.classified += 1;
                const id = for (p.slots.items, 0..) |*s, k| {
                    if (s.add == addr.add and s.offset == m.offset and s.width == m.width and s.ty == m.ty) {
                        s.repeated = true;
                        s.eligible = s.eligible and m.full;
                        break k;
                    }
                } else blk: {
                    if (p.slots.items.len == 128) return false;
                    try p.slots.append(p.a, .{ .ty = m.ty, .width = m.width, .add = addr.add, .offset = m.offset, .repeated = in_loop, .eligible = m.full });
                    break :blk p.slots.items.len - 1;
                };
                try p.accesses.put(p.a, op, id);
                for (body[addr.start..end]) |*token| try p.address_ops.put(p.a, token, id);
            },
        };
        return true;
    }

    fn eligible(p: *Pass, map: SlotsByOp, op: *const I) ?usize {
        const k = map.get(op) orelse return null;
        return if (p.slots.items[k].eligible) k else null;
    }

    fn flush(p: *Pass, out: *List, states: []State) !void {
        for (states, p.slots.items) |*st, s| {
            if (!st.dirty) continue;
            try s.address(p.a, out, p.frame);
            try out.appendSlice(p.a, &.{ ast.get(s.local), s.memOp(true) });
            st.dirty = false;
        }
    }

    // A region can keep dirty slots across internal branches and backedges
    // when no path can observe memory, trap, or escape that region.
    fn transparent(p: *Pass, body: []const I, states: []const State, depth: u32) bool {
        for (body) |*op| switch (op.*) {
            .block, .loop => |b| if (!p.transparent(b.body, states, depth + 1)) return false,
            .if_ => |b| {
                if (!p.transparent(b.then_body, states, depth + 1)) return false;
                if (b.else_body) |e| if (!p.transparent(e, states, depth + 1)) return false;
            },
            .br, .br_if => |d| if (d >= depth) return false,
            .br_table => |b| {
                if (b.default >= depth) return false;
                for (b.labels) |d| if (d >= depth) return false;
            },
            else => {
                if (p.eligible(p.accesses, op)) |k| {
                    if (!states[k].valid) return false;
                } else if (!harmless(op.*)) return false;
            },
        };
        return true;
    }

    fn unknownWrite(p: *Pass, body: []const I) bool {
        for (body) |*op| switch (op.*) {
            .block, .loop => |b| if (p.unknownWrite(b.body)) return true,
            .if_ => |b| {
                if (p.unknownWrite(b.then_body)) return true;
                if (b.else_body) |e| if (p.unknownWrite(e)) return true;
            },
            .call, .call_indirect, .return_call, .return_call_indirect, .atomic, .memory_init, .memory_copy => return true,
            .memory_fill => if (!p.ranges.contains(op)) return true,
            else => if (Mem.of(op.*)) |m| {
                if (m.store and !p.accesses.contains(op) and !p.ranges.contains(op)) return true;
            },
        };
        return false;
    }

    // A Wasm loop executes its body at least once. A first access preceded
    // only by straight-line, non-trapping local computations can establish
    // its slot at loop entry. No conditional or observable action moves.
    fn primeLoop(p: *Pass, body: []const I, states: []State, out: *List) !void {
        for (body) |*op| {
            if (p.eligible(p.accesses, op)) |k| {
                if (!states[k].valid and !p.unknownWrite(body)) {
                    const s = p.slots.items[k];
                    try p.flush(out, states);
                    try s.address(p.a, out, p.frame);
                    try out.appendSlice(p.a, &.{ s.memOp(false), ast.set(s.local) });
                    states[k].valid = true;
                }
                return;
            }
            if (op.* == .global_set or !harmless(op.*)) return;
        }
    }

    fn child(p: *Pass, input: []const I, states: []State, fast: bool) A.Error![]const I {
        var out: List = .empty;
        const child_states = if (fast) states else try p.a.dupe(State, states);
        try p.rewrite(input, &out, child_states, fast);
        if (!fast) try p.flush(&out, child_states);
        return out.items;
    }

    fn rewrite(p: *Pass, input: []const I, out: *List, states: []State, fast: bool) A.Error!void {
        const a = p.a;
        for (input, 0..) |*op, j| {
            if (p.eligible(p.address_ops, op) != null) continue;
            if (p.eligible(p.accesses, op)) |k| {
                const st = &states[k];
                const s = p.slots.items[k];
                const store = Mem.of(op.*).?.store;
                if (!st.valid) {
                    // The original operation establishes bounds and reads any
                    // bytes left by earlier calls. Keep it at this exact site.
                    try p.flush(out, states);
                    if (store) try out.append(a, ast.set(s.local));
                    try s.address(a, out, p.frame);
                    if (store) try out.append(a, ast.get(s.local));
                    try out.append(a, op.*);
                    if (!store) try out.append(a, .{ .local_tee = s.local });
                    st.valid = true;
                } else {
                    if (!store or !p.escaped) p.eliminated += 1;
                    try out.append(a, if (store) ast.set(s.local) else ast.get(s.local));
                    if (store and p.escaped) {
                        // Unknown aliases may name any byte. Keep memory current
                        // and forward reads only until the next possible writer.
                        try s.address(a, out, p.frame);
                        try out.appendSlice(a, &.{ ast.get(s.local), op.* });
                    } else if (store) st.dirty = true;
                }
                continue;
            }
            switch (op.*) {
                .block, .loop, .if_ => {
                    if (!fast and op.* == .loop) try p.primeLoop(op.loop.body, states, out);
                    const region = input[j..][0..1];
                    const safe = fast or p.transparent(region, states, 0);
                    if (!safe) try p.flush(out, states);
                    const clobbers = !safe and p.unknownWrite(region);
                    if (clobbers and op.* == .loop) @memset(states, .{});
                    var nested = op.*;
                    switch (nested) {
                        .block, .loop => |*b| b.body = try p.child(b.body, states, safe),
                        .if_ => |*b| {
                            b.then_body = try p.child(b.then_body, states, safe);
                            if (b.else_body) |e| b.else_body = try p.child(e, states, safe);
                        },
                        else => unreachable,
                    }
                    try out.append(a, nested);
                    if (clobbers) @memset(states, .{});
                },
                else => {
                    if (!fast and !harmless(op.*)) {
                        try p.flush(out, states);
                        if (p.unknownWrite(input[j..][0..1])) @memset(states, .{});
                    }
                    try out.append(a, op.*);
                },
            }
        }
    }
};

fn harmless(op: I) bool {
    return switch (op) {
        .nop, .local_set, .global_set, .drop => true,
        else => pureInputs(op) != null,
    };
}

pub fn optimize(a: A, code: ast.Code, params: usize) !ast.Code {
    const b = code.body;
    if (b.len < 6 or b[0] != .global_get or b[1] != .i32_const or b[1].i32_const <= 0 or b[1].i32_const > 65536 or b[2] != .i32_sub) return code;
    const frame = switch (b[3]) {
        .local_set, .local_tee => |l| l,
        else => return code,
    };
    const sp = b[0].global_get;
    const end: usize = if (b[3] == .local_tee) 5 else 6;
    if (end == 6 and (b[4] != .local_get or b[4].local_get != frame)) return code;
    if (b[end - 1] != .global_set or b[end - 1].global_set != sp) return code;
    var p = Pass{ .a = a, .sp = sp, .frame = frame, .size = @intCast(b[1].i32_const) };
    if (!try p.analyze(b[end..], false) or !p.restored) return code;
    p.escaped = p.classified != p.frame_uses;
    const first = ast.localCount(code, params);
    if (first > std.math.maxInt(u32) - p.slots.items.len) return code;
    var locals: std.ArrayList(wasm.module.LocalGroup) = .empty;
    try locals.appendSlice(a, code.locals);
    var next: u32 = @intCast(first);
    for (p.slots.items, 0..) |*s, i| {
        const r = Range{ .start = s.start(), .end = s.start() + s.width };
        for (p.slots.items, 0..) |other, k| {
            if (i != k and r.overlaps(.{ .start = other.start(), .end = other.start() + other.width })) s.eligible = false;
        }
        for (p.ranges.values()) |f| if (r.overlaps(f)) {
            s.eligible = false;
        };
        s.eligible = s.eligible and s.repeated;
        if (!s.eligible) continue;
        s.local = next;
        next += 1;
        try locals.append(a, .{ .ty = s.ty, .count = 1 });
    }
    if (next == first) return code;
    const states = try a.alloc(State, p.slots.items.len);
    @memset(states, .{});
    var out: List = .empty;
    try out.appendSlice(a, b[0..end]);
    try p.rewrite(b[end..], &out, states, false);
    if (p.eliminated == 0) return code;
    try p.flush(&out, states);
    return .{ .body = out.items, .locals = locals.items };
}
