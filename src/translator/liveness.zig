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
const CallGraph = @import("callgraph.zig").Info;
const Bits = std.DynamicBitSetUnmanaged;

const ast = @import("wasm_pass.zig");

// A single Wasm local can carry an address on one path and loaded word
// data on another. Find disconnected live ranges of the loaded word so its
// unsigned arithmetic can use a different slot from the address.
const WordRanges = struct {
    const none = std.math.maxInt(u32);
    const Node = struct { parent: u32, sources: u2, unsigned_use: bool };
    a: std.mem.Allocator,
    local: u32,
    nodes: std.ArrayList(Node) = .empty,
    sites: std.AutoHashMapUnmanaged(*const Instruction, u32) = .empty,
    labels: std.ArrayList(u32) = .empty,
    headers: std.AutoHashMapUnmanaged(*const Instruction, u32) = .empty,

    fn root(p: *WordRanges, start: u32) u32 {
        var i = start;
        while (p.nodes.items[i].parent != i) {
            p.nodes.items[i].parent = p.nodes.items[p.nodes.items[i].parent].parent;
            i = p.nodes.items[i].parent;
        }
        return i;
    }
    fn merge(p: *WordRanges, x: u32, y: u32) u32 {
        if (x == none) return y;
        if (y == none) return x;
        const a = p.root(x);
        const b = p.root(y);
        if (a != b) {
            p.nodes.items[b].parent = a;
            p.nodes.items[a].sources |= p.nodes.items[b].sources;
            p.nodes.items[a].unsigned_use = p.nodes.items[a].unsigned_use or p.nodes.items[b].unsigned_use;
        }
        return a;
    }
    fn target(p: *WordRanges, depth: u32) u32 {
        return if (depth < p.labels.items.len) p.labels.items[p.labels.items.len - 1 - depth] else none;
    }
    fn loaded(body: []const Instruction, i: usize) bool {
        return i > 0 and switch (body[i - 1]) {
            .i32_load, .i64_load, .i32_load16_u, .i64_load16_u, .i64_load32_u => true,
            else => false,
        };
    }
    fn unsignedUse(body: []const Instruction, i: usize) bool {
        if (i + 1 >= body.len) return false;
        switch (body[i + 1]) {
            .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u, .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u => return true,
            else => {},
        }
        if (i + 2 >= body.len) return false;
        switch (body[i + 1]) {
            .i32_const, .i64_const, .local_get => {},
            else => return false,
        }
        return switch (body[i + 2]) {
            .i32_shr_u, .i64_shr_u, .i32_rotr, .i64_rotr, .i32_rotl, .i64_rotl, .i32_div_u, .i64_div_u, .i32_rem_u, .i64_rem_u, .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u, .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u => true,
            else => false,
        };
    }
    fn scan(p: *WordRanges, body: []const Instruction, out: u32) std.mem.Allocator.Error!u32 {
        var live = out;
        var i = body.len;
        while (i > 0) {
            i -= 1;
            const site = &body[i];
            switch (site.*) {
                .local_get, .local_set, .local_tee => |l| if (l == p.local) {
                    const id = try p.sites.getOrPut(p.a, site);
                    if (!id.found_existing) {
                        id.value_ptr.* = @intCast(p.nodes.items.len);
                        try p.nodes.append(p.a, .{ .parent = id.value_ptr.*, .sources = if (site.* == .local_get) 0 else if (loaded(body, i)) 1 else 2, .unsigned_use = unsignedUse(body, i) });
                    }
                    live = p.merge(id.value_ptr.*, live);
                    if (site.* != .local_get) live = none;
                },
                .br => |d| live = p.target(d),
                .br_if => |d| live = p.merge(live, p.target(d)),
                .br_table => |table| {
                    live = p.target(table.default);
                    for (table.labels) |d| live = p.merge(live, p.target(d));
                },
                .return_, .return_call, .return_call_indirect, .unreachable_ => live = none,
                .if_ => |b| {
                    try p.labels.append(p.a, live);
                    const yes = try p.scan(b.then_body, live);
                    const no = if (b.else_body) |e| try p.scan(e, live) else live;
                    live = p.merge(yes, no);
                    _ = p.labels.pop();
                },
                .block => |b| {
                    try p.labels.append(p.a, live);
                    live = try p.scan(b.body, live);
                    _ = p.labels.pop();
                },
                .loop => |b| {
                    const prev = p.headers.get(site) orelse none;
                    try p.labels.append(p.a, prev);
                    const entry = p.merge(prev, try p.scan(b.body, live));
                    if (prev == none and entry != none) {
                        try p.headers.put(p.a, site, entry);
                        p.labels.items[p.labels.items.len - 1] = entry;
                        _ = p.merge(entry, try p.scan(b.body, live));
                    }
                    _ = p.labels.pop();
                    live = entry;
                },
                else => {},
            }
        }
        return live;
    }
    fn candidates(body: []const Instruction, flags: []u3) void {
        for (body, 0..) |op, i| switch (op) {
            .local_get, .local_set, .local_tee => |l| if (l < flags.len) {
                if (op != .local_get) flags[l] |= if (loaded(body, i)) @as(u3, 1) else 2;
                if (unsignedUse(body, i)) flags[l] |= 4;
            },
            .block, .loop => |b| candidates(b.body, flags),
            .if_ => |b| {
                candidates(b.then_body, flags);
                if (b.else_body) |e| candidates(e, flags);
            },
            else => {},
        };
    }
};

pub fn splitWordRanges(a: std.mem.Allocator, scratch: std.mem.Allocator, code: ast.Code, params: usize, original: usize) !ast.Code {
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const tmp = arena.allocator();
    const flags = try tmp.alloc(u3, original);
    @memset(flags, 0);
    WordRanges.candidates(code.body, flags);
    const Rename = struct {
        sites: std.AutoHashMapUnmanaged(*const Instruction, u32) = .empty,
        pub fn visit(r: *@This(), alloc: std.mem.Allocator, site: ast.Site, op: Instruction, out: *ast.List) !bool {
            const l = r.sites.get(&site.body[site.index]) orelse return false;
            try out.append(alloc, switch (op) {
                .local_get => .{ .local_get = l },
                .local_set => .{ .local_set = l },
                .local_tee => .{ .local_tee = l },
                else => unreachable,
            });
            return true;
        }
    };
    var rename: Rename = .{};
    var locals: std.ArrayList(wasm.module.LocalGroup) = .empty;
    var next: u32 = @intCast(ast.localCount(code, params));
    var l: usize = params;
    for (code.locals) |g| {
        for (l..l + g.count) |k| {
            if (k >= flags.len or flags[k] != 7 or (g.ty != .i32 and g.ty != .i64)) continue;
            var p = WordRanges{ .a = tmp, .local = @intCast(k) };
            const entry = try p.scan(code.body, WordRanges.none);
            if (entry != WordRanges.none) p.nodes.items[p.root(entry)].sources |= 2;
            const separate = for (p.nodes.items, 0..) |node, id| {
                if (node.parent == id and (node.sources & 1 == 0 or !node.unsigned_use)) break true;
            } else false;
            if (!separate) continue;
            var used = false;
            var it = p.sites.iterator();
            while (it.next()) |item| {
                const node = p.nodes.items[p.root(item.value_ptr.*)];
                if (node.sources & 1 != 0 and node.unsigned_use) {
                    try rename.sites.put(tmp, item.key_ptr.*, next);
                    used = true;
                }
            }
            if (used) {
                if (locals.items.len == 0) try locals.appendSlice(a, code.locals);
                try locals.append(a, .{ .ty = g.ty, .count = 1 });
                next += 1;
            }
        }
        l += g.count;
    }
    return if (rename.sites.count() == 0) code else .{ .locals = locals.items, .body = try ast.rewrite(a, &rename, code.body, null) };
}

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
    graph: ?*const CallGraph,
    /// Union of live-in sets at enclosing handlers. Including unmatched
    /// outer handlers also covers delegated exceptions.
    handler: ?Bits = null,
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
                .call, .call_indirect => {
                    if (self.handler) |set| {
                        const may_throw = if (self.graph) |g| switch (ins.*) {
                            .call => |f| f < g.scc.len and g.can_throw[f],
                            .call_indirect => |t| g.indirectCanThrow(t.type_index),
                            else => unreachable,
                        } else true;
                        if (may_throw) live.setUnion(set);
                    }
                    if (!self.record_loops) try self.putSnapshot(&self.out.after_call, ins, live);
                },
                .throw_, .rethrow, .throw_ref => {
                    live.unsetAll();
                    if (self.handler) |set| live.setUnion(set);
                },
                .try_, .try_table => |b| {
                    const outer = self.handler;
                    var handlers = try self.acquire();
                    if (outer) |set| handlers.setUnion(set);
                    // try_table label depths are relative to the enclosing scope.
                    for (b.catches) |c| if (c.target == .label) {
                        handlers.setUnion(self.labelAt(c.target.label));
                    };
                    const end = try self.acquireCopy(live);
                    try self.labels.append(self.arena, end);
                    for (b.catches) |c| if (c.target == .body) {
                        const entry = try self.scan(c.target.body, try self.acquireCopy(live));
                        handlers.setUnion(entry);
                        self.release(entry);
                    };
                    self.handler = handlers;
                    live = try self.scan(b.body, live);
                    self.handler = outer;
                    _ = self.labels.pop();
                    self.release(end);
                    self.release(handlers);
                },
                .br => |d| copyBits(&live, self.labelAt(d)),
                .br_if => |d| live.setUnion(self.labelAt(d)),
                .br_table => |bt| {
                    copyBits(&live, self.labelAt(bt.default));
                    for (bt.labels) |d| live.setUnion(self.labelAt(d));
                },
                .return_, .return_call, .return_call_indirect, .unreachable_ => live.unsetAll(),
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
    return analyzeAt(arena, n_locals, body, false, null);
}

pub fn analyzeAt(arena: std.mem.Allocator, n_locals: usize, body: []const Instruction, loops: bool, graph: ?*const CallGraph) !Liveness {
    var out: Liveness = .{};
    var pass: Pass = .{ .arena = arena, .n = n_locals, .out = &out, .record_loops = loops, .graph = graph };
    // The function's own frame: a branch to it returns.
    try pass.labels.append(arena, try pass.acquire());
    out.entry = try pass.scan(body, try pass.acquire());
    return out;
}

/// Conditions, copies, bitwise combinations and selects of conditions may
/// remain Boolean across stores and branches. Parameters have a fixed ABI.
pub fn boolLocals(arena: std.mem.Allocator, n_params: usize, local_types: []const wasm.types.ValType, body: []const Instruction) ![]bool {
    return narrowLocals(arena, n_params, local_types, body, .boolean, &.{}, null);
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
    return narrowLocals(arena, n_params, types, body, .byte, &.{}, null);
}

pub const Short = enum {
    signed,
    unsigned,

    pub fn repr(short: Short) []const u8 {
        return if (short == .signed) "SystemInt16" else "SystemUInt16";
    }
};

pub fn shortLocals(a: std.mem.Allocator, params: usize, types: []const wasm.types.ValType, body: []const Instruction, bools: []const bool, bytes: []const bool, enabled: bool, stores: *[2]usize) ![]?Short {
    const result = try a.alloc(?Short, types.len);
    @memset(result, null);
    if (!enabled) return result;
    const excluded = try a.alloc(bool, types.len);
    for (excluded, bools, bytes) |*flag, b, byte| flag.* = b or byte;
    for ([_]Short{ .signed, .unsigned }) |short| {
        const selected = try narrowLocals(a, params, types, body, if (short == .signed) .int16 else .uint16, excluded, &stores[@intFromEnum(short)]);
        for (selected, result, excluded) |flag, *dst, *skip| if (flag) {
            dst.* = short;
            skip.* = true;
        };
    }
    return result;
}

// The candidates start at the widest fixed point. Every rejected store
// invalidates dependent copies on the next scan, including cycles.
const NarrowKind = enum { boolean, byte, int16, uint16 };

fn narrowLocals(a: std.mem.Allocator, params: usize, types: []const wasm.types.ValType, body: []const Instruction, kind: NarrowKind, excluded: []const bool, stores: ?*usize) ![]bool {
    const ok = try a.alloc(bool, types.len);
    const written = try a.alloc(bool, types.len);
    @memset(written, false);
    for (types, 0..) |ty, i| ok[i] = i >= params and ty == .i32 and (excluded.len == 0 or !excluded[i]);
    const short = kind == .int16 or kind == .uint16;
    var pass = Narrow{ .a = a, .ok = ok, .written = written, .kind = kind, .weight = if (short) 2 else 1 };
    while (pass.changed) {
        pass.changed = false;
        try pass.scan(body);
    }
    for (ok, written) |*o, w| o.* = o.* and w;
    if (kind != .boolean) {
        const scores = try a.alloc(i64, ok.len);
        @memset(scores, 0);
        pass.scores = scores;
        if (short) {
            pass.uses = try a.alloc(Narrow.Uses, ok.len);
            @memset(pass.uses, .{});
        }
        try pass.scan(body);
        for (ok, scores, 0..) |*flag, score, i| {
            if (!short) {
                flag.* = flag.* and score >= 0;
                continue;
            }
            const uses = pass.uses[i];
            // If a local only feeds stores and wide consumers, the latter
            // can already share their wide value with the stores.
            const shares_widening = uses.stores != 0 and uses.wide and !uses.native;
            flag.* = flag.* and score > 0 and !shares_widening;
            if (flag.*) stores.?.* +|= uses.stores;
        }
    }
    return ok;
}

const Narrow = struct {
    a: std.mem.Allocator,
    ok: []bool,
    written: []bool,
    kind: NarrowKind,
    changed: bool = true,
    scores: ?[]i64 = null,
    weight: i64 = 1,
    uses: []Uses = &.{},

    const Uses = struct { native: bool = false, wide: bool = false, stores: usize = 0 };
    const Value = struct { fits: bool = false, local: ?u32 = null, raw: bool = false, literal: bool = false, u16_max: u16 = 65535 };

    fn isShort(p: *const Narrow) bool {
        return p.kind == .int16 or p.kind == .uint16;
    }

    fn fitsLiteral(p: *const Narrow, n: i32) bool {
        return switch (p.kind) {
            .boolean => n == 0 or n == 1,
            .byte => std.math.cast(u8, n) != null,
            .int16 => std.math.cast(i16, n) != null,
            .uint16 => std.math.cast(u16, n) != null,
        };
    }
    fn cost(p: *Narrow, v: Value, n: i64) void {
        if (p.scores) |scores| if (v.local) |i| {
            if (i < scores.len) scores[i] += n * p.weight;
            if (n < 0 and i < p.uses.len) p.uses[i].wide = true;
        };
    }
    fn native(p: *Narrow, v: Value) void {
        const i = v.local orelse return;
        if (i < p.uses.len) p.uses[i].native = true;
    }

    fn byteInputs(p: *Narrow, a: Value, b: Value) void {
        if (a.fits and b.fits) {
            p.native(a);
            p.native(b);
        }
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
    fn forgetStack(p: *Narrow, s: *Stack) void {
        for (s.items) |v| {
            if (p.kind == .boolean) {
                if (v.local) |i| p.reject(i);
            } else p.cost(v, -1);
        }
        s.clearRetainingCapacity();
    }

    fn scan(p: *Narrow, body: []const Instruction) std.mem.Allocator.Error!void {
        var s: Stack = .empty;
        defer s.deinit(p.a);
        for (body) |op| {
            const value: Value = switch (op) {
                .i32_const => |n| .{ .literal = true, .fits = p.fitsLiteral(n), .u16_max = std.math.cast(u16, n) orelse 65535 },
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
                    if (p.isShort() and (i >= p.ok.len or !p.ok[i])) p.cost(v, -1);
                    if (op == .local_set) continue;
                    break :blk .{ .local = i, .fits = v.fits };
                },
                .i32_and, .i32_or, .i32_xor => blk: {
                    const b = pop(&s);
                    const a = pop(&s);
                    p.byteInputs(a, b);
                    break :blk .{ .fits = !p.isShort() and (if (op == .i32_and) a.fits or b.fits else a.fits and b.fits) };
                },
                .i32_add, .i32_sub, .i32_mul, .i32_shl, .i32_shr_s, .i32_shr_u => blk: {
                    const b = pop(&s);
                    const a = pop(&s);
                    const widens = p.isShort() and switch (op) {
                        .i32_shl, .i32_shr_s, .i32_shr_u => true,
                        .i32_mul => p.kind == .uint16 and @as(u32, a.u16_max) * b.u16_max > std.math.maxInt(i32),
                        else => false,
                    };
                    if (widens) {
                        p.cost(a, -1);
                        p.cost(b, -1);
                    } else p.byteInputs(a, b);
                    if (p.kind == .boolean) {
                        if (a.local) |i| p.reject(i);
                        if (b.local) |i| p.reject(i);
                    }
                    break :blk .{};
                },
                .i32_store8 => {
                    p.cost(pop(&s), if (p.isShort()) -1 else 1);
                    p.cost(pop(&s), -1);
                    continue;
                },
                .i32_store16 => {
                    if (!p.isShort()) {
                        p.forgetStack(&s);
                        continue;
                    }
                    const value = pop(&s);
                    p.cost(value, 1);
                    if (value.local) |i| if (i < p.uses.len) {
                        p.uses[i].stores += 1;
                    };
                    p.cost(pop(&s), -1);
                    continue;
                },
                .select, .select_t => blk: {
                    _ = pop(&s);
                    const b = pop(&s);
                    const a = pop(&s);
                    if (p.isShort()) {
                        p.cost(a, -1);
                        p.cost(b, -1);
                    }
                    break :blk .{ .fits = !p.isShort() and a.fits and b.fits };
                },
                .if_ => |b| blk: {
                    p.native(pop(&s));
                    const weight = p.weight;
                    if (p.isShort()) p.weight = @max(1, @divTrunc(weight, 2));
                    try p.scan(b.then_body);
                    if (b.else_body) |other| try p.scan(other);
                    p.weight = weight;
                    // A type index can consume or produce an arbitrary tuple.
                    // Without its signature the enclosing stack is unknown.
                    if (b.bt == .type_index) s.clearRetainingCapacity();
                    if (b.bt != .value) continue;
                    break :blk .{};
                },
                .try_, .try_table => |b| {
                    try p.scan(b.body);
                    for (b.catches) |c| if (c.target == .body) try p.scan(c.target.body);
                    s.clearRetainingCapacity();
                    continue;
                },
                .block, .loop => |b| blk: {
                    const old = p.weight;
                    if (op == .loop) p.weight = @min(4096, old * 8);
                    try p.scan(b.body);
                    p.weight = old;
                    // A type index can consume or produce an arbitrary tuple.
                    // Without its signature the enclosing stack is unknown.
                    if (b.bt == .type_index) s.clearRetainingCapacity();
                    if (b.bt != .value) continue;
                    break :blk .{};
                },
                .br_if => {
                    p.native(pop(&s));
                    continue;
                },
                .drop => {
                    _ = pop(&s);
                    continue;
                },
                .i32_load8_u, .i32_load16_s, .i32_load16_u => blk: {
                    if (!p.isShort() and op != .i32_load8_u) {
                        p.forgetStack(&s);
                        continue;
                    }
                    const base = pop(&s);
                    if (p.isShort()) p.cost(base, -1);
                    const raw = switch (p.kind) {
                        .boolean => false,
                        .byte => op == .i32_load8_u,
                        .int16 => op == .i32_load16_s,
                        .uint16 => op == .i32_load16_u,
                    };
                    break :blk .{ .fits = raw, .raw = raw };
                },
                .i32_eqz, .i64_eqz, .ref_is_null => blk: {
                    p.native(pop(&s));
                    break :blk .{ .fits = true };
                },
                .i64_const, .f32_const, .f64_const, .global_get, .memory_size => .{},
                .nop => continue,
                else => blk: {
                    if (isCondition(op)) {
                        const b = pop(&s);
                        const a = pop(&s);
                        const signed_short_unsigned_order = p.kind == .int16 and switch (op) {
                            .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u => true,
                            else => false,
                        };
                        if (signed_short_unsigned_order) {
                            p.cost(a, -1);
                            p.cost(b, -1);
                        } else p.byteInputs(a, b);
                        break :blk .{ .fits = true };
                    }
                    // Unknown stack effects erase provenance. Numeric uses
                    // make a Boolean representation less attractive.
                    p.forgetStack(&s);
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
