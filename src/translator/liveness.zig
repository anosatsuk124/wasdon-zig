//! Which locals are live after each call.
//!
//! A function on a call-graph cycle saves its frame around a call that may
//! re-enter it (`docs/spec_call_return_conversion.md` §6), and every slot
//! saved costs two externs. A local whose value is not read again before
//! it is overwritten does not need saving; this pass finds, for every call
//! instruction, the locals that do.
//!
//! It also finds the locals that only ever hold a condition
//! (`boolLocals`), which the lowering keeps as a `SystemBoolean`.

const std = @import("std");
const wasm = @import("wasm");

const Instruction = wasm.Instruction;
const Bits = std.DynamicBitSetUnmanaged;

pub const Liveness = struct {
    /// Locals whose incoming value can be observed before their first write.
    entry: Bits = .{},
    /// Locals live after a call, keyed by the call instruction's address.
    after_call: std.AutoHashMapUnmanaged(*const Instruction, Bits) = .empty,
    after_loop: std.AutoHashMapUnmanaged(*const Instruction, Bits) = .empty,

    pub fn liveAfter(self: *const Liveness, call: *const Instruction, local: usize) bool {
        // A call this pass did not see (one the lowering synthesized):
        // assume everything is live.
        const set = self.after_call.get(call) orelse return true;
        return local < set.capacity() and set.isSet(local);
    }
};

const Pass = struct {
    arena: std.mem.Allocator,
    n: usize,
    out: *Liveness,
    record_loops: bool,
    /// Live set at each enclosing label, innermost last.
    labels: std.ArrayList(Bits) = .empty,
    /// Reusable scratch bitsets to avoid unbounded arena growth in large CFGs.
    pool: std.ArrayList(Bits) = .empty,
    /// Monotone lower bound of each loop header's live-in set across outer
    /// loop iterations so nested loops converge in O(n_locals) total updates.
    loop_entries: std.AutoHashMapUnmanaged(*const Instruction, Bits) = .empty,

    fn copyBits(dst: *Bits, src: Bits) void {
        dst.unsetAll();
        dst.setUnion(src);
    }

    fn acquire(self: *Pass) !Bits {
        if (self.pool.pop()) |b| {
            var out = b;
            out.unsetAll();
            return out;
        }
        return Bits.initEmpty(self.arena, self.n);
    }

    fn acquireCopy(self: *Pass, src: Bits) !Bits {
        var b = try self.acquire();
        b.setUnion(src);
        return b;
    }

    fn release(self: *Pass, b: Bits) void {
        self.pool.append(self.arena, b) catch {};
    }

    fn putSnapshot(self: *Pass, map: *std.AutoHashMapUnmanaged(*const Instruction, Bits), ins: *const Instruction, live: Bits) !void {
        const gop = try map.getOrPut(self.arena, ins);
        if (!gop.found_existing) {
            gop.value_ptr.* = try live.clone(self.arena);
        } else {
            copyBits(gop.value_ptr, live);
        }
    }

    fn labelAt(self: *Pass, depth: u32) Bits {
        // A depth past the outermost frame is a malformed module; treat it
        // as a return.
        const items = self.labels.items;
        return if (depth < items.len) items[items.len - 1 - depth] else items[0];
    }

    /// Live set before `body`, given the live set after it. `live_out` is
    /// consumed; the caller owns the returned `Bits`.
    fn scan(self: *Pass, body: []const Instruction, live_out: Bits) error{OutOfMemory}!Bits {
        var live = live_out;
        var i = body.len;
        while (i > 0) {
            i -= 1;
            const ins = &body[i];
            switch (ins.*) {
                .local_get => |l| if (l < self.n) live.set(l),
                .local_set, .local_tee => |l| if (l < self.n) live.unset(l),
                .call, .call_indirect => if (!self.record_loops) try self.putSnapshot(&self.out.after_call, ins, live),
                .br => |d| copyBits(&live, self.labelAt(d)),
                .br_if => |d| live.setUnion(self.labelAt(d)),
                .br_table => |bt| {
                    copyBits(&live, self.labelAt(bt.default));
                    for (bt.labels) |d| live.setUnion(self.labelAt(d));
                },
                .return_, .unreachable_ => live.unsetAll(),
                .block => |b| {
                    const saved = try self.acquireCopy(live);
                    try self.labels.append(self.arena, saved);
                    live = try self.scan(b.body, live);
                    _ = self.labels.pop();
                    self.release(saved);
                },
                .if_ => |b| {
                    const saved = try self.acquireCopy(live);
                    try self.labels.append(self.arena, saved);
                    var then_in = try self.scan(b.then_body, try self.acquireCopy(live));
                    const else_in = if (b.else_body) |e| try self.scan(e, live) else live;
                    then_in.setUnion(else_in);
                    self.release(else_in);
                    live = then_in;
                    _ = self.labels.pop();
                    self.release(saved);
                },
                .loop => |b| {
                    if (self.record_loops) try self.putSnapshot(&self.out.after_loop, ins, live);
                    // A branch to the loop's label re-enters the body, so
                    // the label's live set is the body's own entry set:
                    // iterate until it stops growing. Start from the last
                    // monotone lower bound for this loop so nested loops do
                    // not restart from empty on outer fixed-point steps.
                    const gop = try self.loop_entries.getOrPut(self.arena, ins);
                    if (!gop.found_existing) gop.value_ptr.* = try Bits.initEmpty(self.arena, self.n);
                    var at_label = gop.value_ptr.*;
                    var entry = try self.acquire();
                    while (true) {
                        try self.labels.append(self.arena, at_label);
                        const next_entry = try self.scan(b.body, try self.acquireCopy(live));
                        _ = self.labels.pop();
                        self.release(entry);
                        entry = next_entry;
                        const prev = try self.acquireCopy(at_label);
                        at_label.setUnion(entry);
                        const changed = !at_label.eql(prev);
                        self.release(prev);
                        if (!changed) break;
                    }
                    self.release(live);
                    live = entry;
                },
                else => {},
            }
        }
        return live;
    }
};

/// Analyze a function body with `n_locals` locals (parameters included).
pub fn analyze(arena: std.mem.Allocator, n_locals: usize, body: []const Instruction) !Liveness {
    return analyzeAt(arena, n_locals, body, false);
}

pub fn analyzeAt(arena: std.mem.Allocator, n_locals: usize, body: []const Instruction, loops: bool) !Liveness {
    var out: Liveness = .{};
    var pass: Pass = .{ .arena = arena, .n = n_locals, .out = &out, .record_loops = loops };
    // The function's own frame: a branch to it returns.
    try pass.labels.append(arena, try pass.acquire());
    out.entry = try pass.scan(body, try pass.acquire());
    return out;
}

/// Conditions, copies, bitwise combinations and selects of conditions may
/// remain Boolean across stores and branches. Parameters have a fixed ABI.
pub fn boolLocals(arena: std.mem.Allocator, n_params: usize, local_types: []const wasm.types.ValType, body: []const Instruction) ![]bool {
    return narrowLocals(arena, n_params, local_types, body, true);
}

fn isCondition(ins: Instruction) bool {
    return switch (ins) {
        .i32_const => |x| x == 0 or x == 1,
        .i32_eqz, .i64_eqz => true,
        .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u => true,
        .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => true,
        .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge => true,
        .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => true,
        else => false,
    };
}

/// A byte local needs a range proof on every assignment and a nonnegative
/// loop-weighted saving across its loads, stores and widening uses.
pub fn byteLocals(arena: std.mem.Allocator, n_params: usize, types: []const wasm.types.ValType, body: []const Instruction) ![]bool {
    return narrowLocals(arena, n_params, types, body, false);
}

// The candidates start at the widest fixed point. Every rejected store
// invalidates dependent copies on the next scan, including cycles.
fn narrowLocals(a: std.mem.Allocator, params: usize, types: []const wasm.types.ValType, body: []const Instruction, boolean: bool) ![]bool {
    const ok = try a.alloc(bool, types.len);
    const written = try a.alloc(bool, types.len);
    @memset(written, false);
    for (types, 0..) |ty, i| ok[i] = i >= params and ty == .i32;
    var pass = Narrow{ .a = a, .ok = ok, .written = written, .boolean = boolean };
    while (pass.changed) {
        pass.changed = false;
        try pass.scan(body);
    }
    for (ok, written) |*o, w| o.* = o.* and w;
    if (!boolean) {
        const scores = try a.alloc(i64, ok.len);
        @memset(scores, 0);
        pass.scores = scores;
        try pass.scan(body);
        for (ok, scores) |*flag, score| flag.* = flag.* and score >= 0;
    }
    return ok;
}

const Narrow = struct {
    a: std.mem.Allocator,
    ok: []bool,
    written: []bool,
    boolean: bool,
    changed: bool = true,
    scores: ?[]i64 = null,
    weight: i64 = 1,

    const Value = struct { fits: bool = false, local: ?u32 = null, raw: bool = false, literal: bool = false };
    fn cost(p: *Narrow, v: Value, n: i64) void {
        if (p.scores) |scores| if (v.local) |i| {
            if (i < scores.len) scores[i] += n * p.weight;
        };
    }
    fn byteInputs(p: *Narrow, a: Value, b: Value) void {
        if (!b.fits) p.cost(a, -1);
        if (!a.fits) p.cost(b, -1);
    }
    const Stack = std.ArrayList(Value);
    fn pop(s: *Stack) Value {
        return s.pop() orelse .{};
    }
    fn reject(p: *Narrow, i: u32) void {
        if (i < p.ok.len and p.ok[i]) {
            p.ok[i] = false;
            p.changed = true;
        }
    }
    fn scan(p: *Narrow, body: []const Instruction) std.mem.Allocator.Error!void {
        var s: Stack = .empty;
        defer s.deinit(p.a);
        for (body) |op| {
            const value: Value = switch (op) {
                .i32_const => |n| .{ .literal = true, .fits = n >= 0 and n <= @as(i32, if (p.boolean) 1 else 255) },
                .local_get => |i| .{ .local = i, .fits = i < p.ok.len and p.ok[i] },
                .local_set, .local_tee => |i| blk: {
                    const v = pop(&s);
                    if (i < p.ok.len) {
                        p.written[i] = true;
                        if (!v.fits) p.reject(i);
                        if (p.scores != null and p.ok[i]) {
                            if (v.raw) p.cost(.{ .local = i }, 1) else if (!v.literal and v.local == null) p.cost(.{ .local = i }, -1);
                        }
                    }
                    if (op == .local_set) continue;
                    break :blk .{ .local = i, .fits = v.fits };
                },
                .i32_and, .i32_or, .i32_xor => blk: {
                    const b = pop(&s);
                    const a = pop(&s);
                    p.byteInputs(a, b);
                    break :blk .{ .fits = if (op == .i32_and) a.fits or b.fits else a.fits and b.fits };
                },
                .i32_add, .i32_sub, .i32_mul, .i32_shl, .i32_shr_s, .i32_shr_u => blk: {
                    const b = pop(&s);
                    const a = pop(&s);
                    p.byteInputs(a, b);
                    if (p.boolean) {
                        if (a.local) |i| p.reject(i);
                        if (b.local) |i| p.reject(i);
                    }
                    break :blk .{};
                },
                .i32_store8 => {
                    p.cost(pop(&s), 1);
                    p.cost(pop(&s), -1);
                    continue;
                },
                .select => blk: {
                    _ = pop(&s);
                    const b = pop(&s);
                    const a = pop(&s);
                    break :blk .{ .fits = a.fits and b.fits };
                },
                .if_ => |b| blk: {
                    _ = pop(&s);
                    try p.scan(b.then_body);
                    if (b.else_body) |other| try p.scan(other);
                    if (b.bt == .empty) continue;
                    break :blk .{};
                },
                .block, .loop => |b| blk: {
                    const old = p.weight;
                    if (op == .loop) p.weight = @min(4096, old * 8);
                    try p.scan(b.body);
                    p.weight = old;
                    if (b.bt == .empty) continue;
                    break :blk .{};
                },
                .br_if, .drop => {
                    _ = pop(&s);
                    continue;
                },
                .i32_load8_u => blk: {
                    _ = pop(&s);
                    break :blk .{ .fits = !p.boolean, .raw = true };
                },
                .i32_eqz, .i64_eqz => blk: {
                    _ = pop(&s);
                    break :blk .{ .fits = true };
                },
                .i64_const, .f32_const, .f64_const, .global_get, .memory_size => .{},
                .nop => continue,
                else => blk: {
                    if (isCondition(op)) {
                        const b = pop(&s);
                        p.byteInputs(pop(&s), b);
                        break :blk .{ .fits = true };
                    }
                    // Unknown stack effects erase provenance. Numeric uses
                    // make a Boolean representation less attractive.
                    for (s.items) |v| {
                        if (p.boolean) {
                            if (v.local) |i| p.reject(i);
                        } else p.cost(v, -1);
                    }
                    s.clearRetainingCapacity();
                    continue;
                },
            };
            try s.append(p.a, value);
        }
    }
};

// ------------------------------- tests -------------------------------

const testing = std.testing;

test "a local written before it is read again is dead across the call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // local 0 is read after the call; local 1 is overwritten first;
    // local 2 is read only before it.
    const body = [_]Instruction{
        .{ .local_get = 2 }, .drop,
        .{ .call = 0 },      .{ .i32_const = 5 },
        .{ .local_set = 1 }, .{ .local_get = 0 },
        .{ .local_get = 1 }, .i32_add,
        .drop,
    };
    const live = try analyze(arena.allocator(), 3, &body);
    const call = &body[2];
    try testing.expect(live.liveAfter(call, 0));
    try testing.expect(!live.liveAfter(call, 1));
    try testing.expect(!live.liveAfter(call, 2));
}

test "a loop keeps alive what its next iteration reads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // loop { call; local 0 = local 0 - 1; br_if 0 (local 0) }  — and
    // local 1 is read at the top of the body, before the call.
    const loop_body = [_]Instruction{
        .{ .local_get = 1 }, .drop,
        .{ .call = 0 },      .{ .local_get = 0 },
        .{ .i32_const = 1 }, .i32_sub,
        .{ .local_tee = 0 }, .{ .br_if = 0 },
    };
    const body = [_]Instruction{.{ .loop = .{ .bt = .empty, .body = &loop_body } }};
    const live = try analyze(arena.allocator(), 2, &body);
    const call = &loop_body[2];
    try testing.expect(live.liveAfter(call, 0));
    // Only through the back edge.
    try testing.expect(live.liveAfter(call, 1));
}

test "branches out of a block carry the liveness of its end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const inner = [_]Instruction{ .{ .call = 0 }, .{ .i32_const = 1 }, .{ .br_if = 0 }, .{ .i32_const = 0 }, .{ .local_set = 0 } };
    const body = [_]Instruction{ .{ .block = .{ .bt = .empty, .body = &inner } }, .{ .local_get = 0 }, .drop };
    const live = try analyze(arena.allocator(), 1, &body);
    // Live on the path that leaves through the br_if.
    try testing.expect(live.liveAfter(&inner[0], 0));
}

test "boolLocals: stored from comparisons and read by tests only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const types = [_]wasm.types.ValType{ .i32, .i32, .i32, .i32, .i64 };
    const body = [_]Instruction{
        // local 1: a flag.
        .{ .local_get = 0 }, .{ .i32_const = 4 }, .i32_lt_u,           .{ .local_set = 1 },
        .{ .local_get = 1 }, .{ .br_if = 0 },
        // local 2: stored from a comparison but read as a number.
            .{ .local_get = 0 }, .i32_eqz,
        .{ .local_set = 2 }, .{ .local_get = 2 }, .{ .local_get = 0 }, .i32_add,
        .drop,
        // local 3: never written.
                      .{ .local_get = 3 }, .{ .br_if = 0 },
    };
    const flags = try boolLocals(arena.allocator(), 1, &types, &body);
    try testing.expectEqualSlices(bool, &.{ false, true, false, false, false }, flags);
}

test "nested loops converge quickly and preserve outer liveness across calls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const inner_body = [_]Instruction{
        .{ .local_get = 2 }, .drop,
        .{ .call = 0 },      .{ .local_get = 1 },
        .{ .local_set = 2 }, .{ .i32_const = 1 },
        .{ .br_if = 0 },
    };
    const outer_body = [_]Instruction{
        .{ .loop = .{ .bt = .empty, .body = &inner_body } },
        .{ .local_get = 0 },
        .{ .local_set = 1 },
        .{ .i32_const = 1 },
        .{ .br_if = 0 },
    };
    const body = [_]Instruction{.{ .loop = .{ .bt = .empty, .body = &outer_body } }};
    const live = try analyze(arena.allocator(), 4, &body);
    const call = &inner_body[2];
    try testing.expect(live.liveAfter(call, 0));
    try testing.expect(live.liveAfter(call, 1));
    try testing.expect(!live.liveAfter(call, 2));
    try testing.expect(!live.liveAfter(call, 3));
}
