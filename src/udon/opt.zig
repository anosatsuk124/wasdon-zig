//! Optimize complete Udon programs before the assembler fixes byte addresses.
const std = @import("std");
const asm_ = @import("asm.zig");
const effects = @import("opt_effects.zig");
const Asm = asm_.Asm;
const Instr = asm_.Instr;
const Sym = asm_.Sym;
const Label = asm_.Label;
const Info = effects.Info;
const none = asm_.halt;
const Allocator = std.mem.Allocator;

const Group = struct {
    first: u32,
    ins: Instr,
    count: u8,
    deleted: bool = false,
};

const Block = struct {
    lo: u32,
    hi: u32,
    reachable: bool = false,
    target: bool = false,
};

fn filled(a: Allocator, comptime T: type, n: usize, value: T) ![]T {
    const result = try a.alloc(T, n);
    @memset(result, value);
    return result;
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isTerminator(op: asm_.Opcode) bool {
    return op == .jump or op == .jump_indirect or op == .jump_if_false;
}

/// Function slots and the translator's shared scratch pool are disposable
/// at event exit. Host fields and module state can be observed later.
fn private(v: asm_.Var) bool {
    if (persistent(v)) return false;
    if (v.call_scratch) return true;
    const n = v.name;
    if (n.len < 8 or !std.mem.startsWith(u8, n, "__") or !std.mem.endsWith(u8, n, "__")) return false;
    var i = n.len - 2;
    while (i > 0 and std.ascii.isDigit(n[i - 1])) i -= 1;
    return i < n.len - 2 and i >= 4 and n[i - 2] == '_' and (n[i - 1] == 'T' or n[i - 1] == 'L' or n[i - 1] == 'P');
}

/// Heap slots read by the host, or maintained as module state across events.
fn persistent(v: asm_.Var) bool {
    if (v.is_export or v.sync != null or v.init == .this or same(v.name, "__utf8") or same(v.name, "__inited")) return true;
    for ([_][]const u8{ "__G__", "__table", "__jump", "__kpool", "__seg_", "__st_", "__frame", "__data_", "__derived", "__ret", "__ia", "__ind_" }) |prefix|
        if (std.mem.startsWith(u8, v.name, prefix)) return true;
    return false;
}

const Pass = struct {
    a: *Asm,
    mem: Allocator,
    program_mem: Allocator,
    groups: std.ArrayList(Group) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    label_block: []u32,
    infos: []Info,
    visible: []bool,
    unstable: []bool,
    reflects_heap: bool = false,
    literals: std.AutoHashMapUnmanaged(Literal, Sym) = .empty,
    immutable: []bool = &.{},
    to_bool: u32 = none,

    const Literal = struct { bits: u32, kind: enum { signed, unsigned, boolean } };

    fn initLiterals(p: *Pass) !void {
        p.immutable = try filled(p.mem, bool, p.a.vars.items.len, false);
        for (p.a.vars.items, p.immutable) |v, *flag| {
            // Host fields may receive values between events. Only the lowering's
            // literal slots and private locals have a closed set of writers.
            flag.* = !p.reflects_heap and !v.is_export and v.sync == null and
                (private(v) or std.mem.startsWith(u8, v.name, "__c_") or same(v.name, "__false") or same(v.name, "__kpool_b64"));
        }
        for (p.groups.items) |g| {
            var mask = p.masks(g).write;
            while (mask != 0) p.immutable[p.operands(g)[take(&mask)].arg] = false;
        }
        for (p.a.vars.items, 0..) |v, i| {
            if (!p.immutable[i]) continue;
            const lit: Literal = switch (v.init) {
                .int32 => |n| if (same(v.type_name, "SystemInt32")) .{ .bits = @bitCast(n), .kind = .signed } else continue,
                .uint32 => |n| if (same(v.type_name, "SystemUInt32")) .{ .bits = n, .kind = .unsigned } else continue,
                .null_ => if (same(v.type_name, "SystemBoolean")) .{ .bits = 0, .kind = .boolean } else continue,
                else => continue,
            };
            try p.literals.put(p.program_mem, lit, @intCast(i));
        }
    }

    fn literal(p: *Pass, n: u32, kind: @FieldType(Literal, "kind")) !Sym {
        const entry = try p.literals.getOrPut(p.program_mem, .{ .bits = n, .kind = kind });
        if (!entry.found_existing) {
            std.debug.assert(kind != .boolean or n == 0);
            entry.value_ptr.* = @intCast(p.a.vars.items.len);
            try p.a.vars.append(p.program_mem, .{
                .name = "", // Name surviving literals after compaction.
                .type_name = switch (kind) {
                    .unsigned => "SystemUInt32",
                    .signed => "SystemInt32",
                    .boolean => "SystemBoolean",
                },
                .init = switch (kind) {
                    .unsigned => .{ .uint32 = n },
                    .signed => .{ .int32 = @bitCast(n) },
                    .boolean => .null_,
                },
            });
        }
        return entry.value_ptr.*;
    }

    fn stable(p: *const Pass, s: Sym) bool {
        return s >= p.unstable.len or !p.unstable[s];
    }

    fn operands(p: *const Pass, g: Group) []Instr {
        return p.a.code.items[g.first..][0..g.count];
    }

    fn masks(p: *const Pass, g: Group) struct { read: u32, write: u32 } {
        switch (g.ins.op) {
            .extern_ => {
                const e = p.infos[g.ins.arg];
                return .{ .read = e.reads, .write = e.writes };
            },
            .copy => return if (g.count == 2) .{ .read = 1, .write = 2 } else .{ .read = 0, .write = 1 },
            .jump, .jump_if_false => return .{ .read = g.count, .write = 0 },
            else => return .{ .read = 0, .write = 0 },
        }
    }

    fn effect(p: *const Pass, g: Group) effects.Effect {
        const info = &p.infos[g.ins.arg];
        // Dynamic object slots can carry incompatible boxed primitives.
        // Even a scalar addition can fault on its typed read in that case.
        if (info.effect == .pure or info.effect == .guard or info.effect == .read or info.effect == .get or info.effect == .set) {
            for (p.operands(g), 0..) |arg, i| {
                // Object[] accepts a boxed value of any type on Set.
                if (info.effect == .set and info.family == .object and i == 2) continue;
                if (!p.stable(arg.arg) or !same(p.a.vars.items[arg.arg].type_name, info.types[i])) return .checked;
            }
        }
        return info.effect;
    }

    fn barrier(p: *const Pass, g: Group) bool {
        return switch (g.ins.op) {
            .extern_ => p.effect(g) == .unknown,
            .copy => g.count != 2,
            .jump => g.count != 0,
            .pop => true,
            else => false,
        };
    }

    /// Reject unusual stack arrangements as a whole before changing code.
    /// Group boundaries can then never split an operand from its consumer.
    fn parse(p: *Pass) !bool {
        const a = p.a;
        const boundary = try filled(p.mem, bool, a.code.items.len + 1, false);
        boundary[0] = true;
        for (a.labels.items) |l| if (l.pos != none) {
            boundary[l.pos] = true;
        };
        const block_at = try p.mem.alloc(u32, boundary.len);
        var i: u32 = 0;
        while (i < a.code.items.len) {
            const lo: u32 = @intCast(p.groups.items.len);
            block_at[i] = @intCast(p.blocks.items.len);
            while (i < a.code.items.len) {
                const first = i;
                while (a.code.items[i].op == .push) {
                    i += 1;
                    if (i == a.code.items.len or boundary[i]) return false;
                }
                const ins = a.code.items[i];
                const n = i - first;
                switch (ins.op) {
                    .push => unreachable,
                    .jump, .pop => if (n > 1) return false,
                    .copy => if (n != 1 and n != 2) return false,
                    .extern_ => if (p.infos[ins.arg].argc == 255 or n != p.infos[ins.arg].argc) return false,
                    .jump_if_false => if (n != 1) return false,
                    else => if (n != 0) return false,
                }
                if (ins.op == .jump and n != 0) p.visible[a.code.items[first].arg] = true;
                try p.groups.append(p.mem, .{ .first = first, .ins = ins, .count = @intCast(n) });
                i += 1;
                if (isTerminator(ins.op) or boundary[i]) break;
            }
            try p.blocks.append(p.mem, .{ .lo = lo, .hi = @intCast(p.groups.items.len) });
        }
        block_at[i] = @intCast(p.blocks.items.len);
        for (a.labels.items, p.label_block) |l, *b| b.* = if (l.pos == none) none else block_at[l.pos];
        return true;
    }

    fn checkTypes(p: *Pass) !void {
        const Edge = struct { dst: Sym, next: u32 };
        const head = try filled(p.mem, u32, p.visible.len, none);
        var edges: std.ArrayList(Edge) = .empty;
        for (p.groups.items) |g| {
            const args = p.operands(g);
            if (g.ins.op == .copy and g.count == 2) {
                const src = args[0].arg;
                const dst = args[1].arg;
                if (!p.typeEqual(src, dst)) p.unstable[dst] = true;
                try edges.append(p.mem, .{ .dst = dst, .next = head[src] });
                head[src] = @intCast(edges.items.len - 1);
            } else if (g.ins.op == .copy) {
                p.unstable[args[0].arg] = true;
            } else if (g.ins.op == .extern_) {
                const info = &p.infos[g.ins.arg];
                for (args, 0..) |arg, i| {
                    if (info.writes & effects.bit(i) != 0 and !same(p.a.vars.items[arg.arg].type_name, info.types[i]))
                        p.unstable[arg.arg] = true;
                }
            }
        }
        var queue: std.ArrayList(Sym) = .empty;
        for (p.unstable, 0..) |bad, i| if (bad) {
            try queue.append(p.mem, @intCast(i));
        };
        while (queue.pop()) |s| {
            var e = head[s];
            while (e != none) {
                const edge = edges.items[e];
                if (!p.unstable[edge.dst]) {
                    p.unstable[edge.dst] = true;
                    try queue.append(p.mem, edge.dst);
                }
                e = edge.next;
            }
        }
    }

    fn typeEqual(p: *const Pass, a: Sym, b: Sym) bool {
        return same(p.a.vars.items[a].type_name, p.a.vars.items[b].type_name);
    }

    fn firstLive(p: *const Pass, b: Block) ?u32 {
        for (b.lo..b.hi) |i| if (!p.groups.items[i].deleted) return @intCast(i);
        return null;
    }

    fn thread(p: *Pass, preserve_call_edges: bool) !void {
        const n = p.blocks.items.len;
        const state = try filled(p.mem, u8, n, 0);
        const dest = try filled(p.mem, Label, n, none);
        const first = try p.mem.alloc(u32, n + 1);
        first[n] = none;
        var i = n;
        while (i > 0) {
            i -= 1;
            first[i] = p.firstLive(p.blocks.items[i]) orelse first[i + 1];
        }
        var path: std.ArrayList(u32) = .empty;
        const redirect = try p.mem.alloc(Label, p.label_block.len);
        for (p.label_block, 0..) |start, l| {
            var target: Label = @intCast(l);
            if (start < n) {
                var b = start;
                while (b < n) {
                    if (state[b] == 2) {
                        target = dest[b];
                        break;
                    }
                    if (state[b] == 1) break; // a cycle keeps one real back edge
                    if (first[b] == none) break;
                    const g = p.groups.items[first[b]];
                    if (g.ins.op != .jump or g.count != 0) break;
                    if (preserve_call_edges and g.ins.clobbers_call_scratch) break;
                    try path.append(p.mem, b);
                    state[b] = 1;
                    target = g.ins.arg;
                    if (target == none) break;
                    b = p.label_block[target];
                }
                for (path.items) |visited| {
                    state[visited] = 2;
                    dest[visited] = target;
                }
                path.clearRetainingCapacity();
            }
            redirect[l] = target;
        }
        for (p.groups.items) |*g| if ((g.ins.op == .jump or g.ins.op == .jump_if_false) and g.ins.arg != none) {
            g.ins.arg = redirect[g.ins.arg];
        };
        for (p.a.vars.items) |*v| switch (v.init) {
            .address => |l| if (l != none) {
                v.init.address = redirect[l];
            },
            .address_table => |ls| {
                for (ls) |l| if (l != none and redirect[l] != l) {
                    try p.a.owned_tables.ensureUnusedCapacity(p.a.gpa, 1);
                    const copy = try p.a.gpa.alloc(Label, ls.len);
                    for (ls, copy) |old, *new| new.* = if (old == none) none else redirect[old];
                    p.a.owned_tables.appendAssumeCapacity(copy);
                    v.init.address_table = copy;
                    break;
                };
            },
            else => {},
        };
    }

    fn mark(p: *Pass, queue: *std.ArrayList(u32), b: u32) !void {
        if (b >= p.blocks.items.len or p.blocks.items[b].reachable) return;
        p.blocks.items[b].reachable = true;
        try queue.append(p.mem, b);
    }

    fn markLabel(p: *Pass, queue: *std.ArrayList(u32), l: Label) !void {
        if (l == none) return;
        const b = p.label_block[l];
        if (b < p.blocks.items.len) p.blocks.items[b].target = true;
        try p.mark(queue, b);
    }

    fn markVar(p: *Pass, queue: *std.ArrayList(u32), s: Sym, seen: []bool) !void {
        if (seen[s]) return;
        seen[s] = true;
        switch (p.a.vars.items[s].init) {
            .address => |l| try p.markLabel(queue, l),
            .address_table => |ls| for (ls) |l| try p.markLabel(queue, l),
            else => {},
        }
    }

    fn reach(p: *Pass) !void {
        var queue: std.ArrayList(u32) = .empty;
        const seen = try filled(p.mem, bool, p.visible.len, false);
        for (p.blocks.items) |*b| {
            b.reachable = false;
            b.target = false;
        }
        for (p.a.labels.items, 0..) |l, i| if (l.export_name.len != 0) {
            try p.markLabel(&queue, @intCast(i));
        };
        if (queue.items.len == 0) try p.mark(&queue, 0);
        for (p.a.vars.items, 0..) |v, s| if (p.reflects_heap or persistent(v)) {
            try p.markVar(&queue, @intCast(s), seen);
        };
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const b = queue.items[cursor];
            const block = p.blocks.items[b];
            var fall = true;
            for (p.groups.items[block.lo..block.hi]) |g| {
                if (g.deleted) continue;
                for (p.operands(g)) |arg| try p.markVar(&queue, arg.arg, seen);
                if (g.ins.op == .annotation or g.ins.op == .jump_indirect) try p.markVar(&queue, g.ins.arg, seen);
                if (g.ins.op == .jump or g.ins.op == .jump_if_false) try p.markLabel(&queue, g.ins.arg);
                if (g.ins.op == .jump or g.ins.op == .jump_indirect) fall = false;
            }
            if (fall) try p.mark(&queue, b + 1);
        }
    }
};

const Addr = struct {
    // An unmodified base with a wrapping 32-bit displacement. none denotes
    // an absolute address. Unknown addresses use their own versioned slot.
    base: Sym = none,
    off: i32 = 0,

    fn small(a: Addr) bool {
        return a.off > -1_000_000 and a.off < 1_000_000;
    }

    fn comparable(a: Addr, b: Addr) bool {
        if (a.base != b.base) return false;
        if (a.base == none) return a.off >= 0 and b.off >= 0;
        return a.small() and b.small();
    }

    fn disjoint(a: Addr, w: u32, b: Addr, v: u32) bool {
        if (w == 0 or v == 0 or w > 1024 or v > 1024 or !a.comparable(b)) return false;
        // Valid Int32 array indices differ by strictly less than 2^31.
        // For these offsets their modular difference is thus the exact
        // signed difference, including when the original addition wrapped.
        return @as(i64, a.off) + w <= b.off or @as(i64, b.off) + v <= a.off;
    }
};

/// Only mutations on the current dominator path need saving. Table sizes
/// depend on heap slots and a bounded expression cache, never blocks * slots.
fn Scoped(comptime T: type) type {
    return struct {
        items: []T,
        undo: std.ArrayList(struct { i: u32, old: T }) = .empty,
        fn put(s: *@This(), alloc: Allocator, i: u32, value: T) !void {
            try s.undo.append(alloc, .{ .i = i, .old = s.items[i] });
            s.items[i] = value;
        }
        fn restore(s: *@This(), length: usize) void {
            while (s.undo.items.len > length) {
                const u = s.undo.pop().?;
                s.items[u.i] = u.old;
            }
        }
    };
}

const Range = struct {
    arr: Sym,
    addr: Addr,
    width: u32,
    family: effects.Family,

    fn matches(a: Range, b: Range) bool {
        return a.arr == b.arr and a.width == b.width and std.meta.eql(a.addr, b.addr);
    }
    fn overlaps(a: Range, b: Range) bool {
        if (a.family != b.family) return a.family == .unknown or b.family == .unknown;
        // Different slots of one type may point into the very same array.
        return !a.addr.disjoint(a.width, b.addr, b.width);
    }
};

const Fact = struct {
    at: u32 = 0,
    alias: Sym = none,
    number: u64 = 0,
    address: Addr = .{},
    derived: bool = false,
    // A successful fresh allocation establishes both identity and size.
    allocated: bool = false,
    length: u32 = 0,
    boolean: ?bool = null,
};
const Expr = struct { id: u32 = none, a: u64 = 0, b: u64 = 0, result: Sym = none, at: u32 = 0 };
const MemValue = struct { loc: Range = undefined, result: Sym = none, at: u32 = 0 };
const Access = struct { loc: Range, at: u32, group: u32, src: ?Range = null, safe: bool, observable: bool = false };

const Forward = struct {
    p: *Pass,
    slots: Scoped(Fact),
    exprs: Scoped(Expr),
    loads: Scoped(MemValue),
    clock: u32 = 0,
    epoch: u32 = 0,
    wheel: u32 = 0,
    // Bounds witnesses outlive stores. These and pending store candidates
    // are strictly local to one block and do not participate in rollback.
    bounds: [16]MemValue = undefined,
    bound_count: u32 = 0,
    stores: [8]Access = undefined,
    store_count: usize = 0,
    bulk: ?Access = null,
    join_work: std.ArrayList(u32) = .empty,
    join_stores: std.ArrayList(u32) = .empty,

    fn fact(f: *const Forward, s: Sym) Fact {
        return if (s < f.slots.items.len) f.slots.items[s] else .{};
    }
    fn read(f: *const Forward, s: Sym) Sym {
        const v = f.fact(s);
        return if (v.at > f.epoch and v.alias != none and f.fact(v.alias).at < v.at) v.alias else s;
    }
    // Two locals copied from a temporary remain equal after that temporary
    // is reused. Their number identifies the original value independently
    // of which of its copies still has a readable heap slot.
    fn number(f: *const Forward, s: Sym) u64 {
        const v = f.fact(s);
        if (v.at > f.epoch and v.alias != none) return v.number;
        return (@as(u64, s) << 32) | @max(f.epoch, v.at);
    }
    fn bits(f: *const Forward, s: Sym) ?u32 {
        if (s < f.p.immutable.len and !f.p.immutable[s]) return null;
        return switch (f.p.a.vars.items[s].init) {
            .int32 => |x| @bitCast(x),
            .uint32 => |x| x,
            else => null,
        };
    }
    fn boolean(f: *const Forward, s: Sym) ?bool {
        const v = f.fact(s);
        if (v.at > f.epoch) return v.boolean;
        if ((s >= f.p.immutable.len or f.p.immutable[s]) and
            same(f.p.a.vars.items[s].type_name, "SystemBoolean") and f.p.a.vars.items[s].init == .null_) return false;
        return null;
    }
    fn addr(f: *const Forward, s: Sym) Addr {
        if (f.bits(s)) |v| return .{ .off = @bitCast(v) };
        const v = f.fact(s);
        if (v.at > f.epoch and v.derived and f.fact(v.address.base).at < v.at) return v.address;
        return .{ .base = s };
    }
    fn write(f: *Forward, s: Sym, v: Fact) !void {
        try f.slots.put(f.p.mem, s, v);
    }
    fn copy(f: *Forward, g: *Group, src: Sym, dst: Sym) !void {
        if (src == dst) {
            g.deleted = true;
            return;
        }
        g.count = 2;
        g.ins = .{ .op = .copy };
        const args = f.p.operands(g.*);
        args[0].arg = src;
        args[1].arg = dst;
        const address = f.addr(src);
        const typed = f.p.typeEqual(src, dst);
        try f.write(dst, .{ .at = f.clock, .alias = if (typed) src else none, .number = f.number(src), .address = address, .derived = typed and address.base != none and address.base != dst });
    }

    fn fold(f: *Forward, g: *Group, info: *const Info) !bool {
        if (f.p.reflects_heap) return false;
        const args = f.p.operands(g.*);
        const a = args[0].arg;
        if (info.bool_to_int) {
            const b = f.boolean(a) orelse return false;
            try f.copy(g, try f.p.literal(@intFromBool(b), .signed), args[1].arg);
            return true;
        }
        if (info.converts_u32) {
            const x = f.bits(a) orelse return false;
            if (x > std.math.maxInt(i32)) return false;
            try f.copy(g, try f.p.literal(x, .unsigned), args[1].arg);
            return true;
        }
        const op = info.int_op orelse return false;
        const b = args[1].arg;
        const dst = args[2].arg;
        const x = f.bits(a);
        const y = f.bits(b);
        const signed = same(info.types[0], "SystemInt32");
        const kind: @FieldType(Pass.Literal, "kind") = if (signed) .signed else .unsigned;
        if (x != null and y != null) {
            const n = op.eval(x.?, y.?, signed);
            if (op.comparison() and n == 1) {
                // Udon cannot encode a true Boolean initializer. Materialize
                // it using the catalog conversion; value numbering shares it.
                if (f.p.to_bool == none) return false;
                g.count = 2;
                g.ins.arg = f.p.to_bool;
                args[0].arg = try f.p.literal(1, .signed);
                args[1].arg = dst;
                return false;
            }
            try f.copy(g, try f.p.literal(n, if (op.comparison()) .boolean else kind), dst);
            return true;
        }
        const k = y orelse x;
        const base = if (y != null) a else b;
        const all = std.math.maxInt(u32);
        const identity = switch (op) {
            .add, .or_, .xor => k == 0,
            .sub, .shl, .shr => y == 0,
            .mul => k == 1,
            .and_ => k == all,
            else => false,
        };
        if (identity) {
            try f.copy(g, base, dst);
            return true;
        }
        const zero = ((op == .mul or op == .and_) and k == 0) or ((op == .sub or op == .xor) and f.number(a) == f.number(b));
        if (zero or (op == .or_ and k == all)) {
            try f.copy(g, try f.p.literal(if (zero) 0 else all, kind), dst);
            return true;
        }
        if (op == .add and k != null) {
            const prev = f.addr(base);
            if (prev.base != none and prev.base != base) {
                const sum = @as(u32, @bitCast(prev.off)) +% k.?;
                if (sum == 0) {
                    try f.copy(g, prev.base, dst);
                    return true;
                }
                args[0].arg = prev.base;
                args[1].arg = try f.p.literal(sum, kind);
            }
        }
        return false;
    }

    fn range(f: *const Forward, arr: Sym, index: Sym, width: u32) Range {
        return .{ .arr = arr, .addr = f.addr(index), .width = width, .family = if (f.p.stable(arr)) effects.Family.of(f.p.a.vars.items[arr].type_name) else .unknown };
    }

    fn current(f: *const Forward, r: Range, stamp: u32) bool {
        return stamp > f.epoch and f.fact(r.arr).at < stamp and (r.addr.base == none or f.fact(r.addr.base).at < stamp);
    }

    fn knownBounds(f: *const Forward, r: Range, prior_bulk: ?Access) bool {
        if (r.width == 0 or r.family == .unknown) return false;
        const alloc = f.fact(r.arr);
        if (alloc.allocated and alloc.at > f.epoch and r.addr.base == none and r.addr.off >= 0 and
            @as(i64, r.addr.off) + r.width <= alloc.length) return true;
        var low = r.addr.base == none and r.addr.off >= 0;
        var high = false;
        const n = @min(f.bound_count, f.bounds.len);
        for (0..n + @as(usize, if (prior_bulk != null) 2 else 0)) |i| {
            const entry: MemValue = if (i < n) f.bounds[i] else .{
                .loc = if (i == n) prior_bulk.?.loc else prior_bulk.?.src orelse continue,
                .at = prior_bulk.?.at,
            };
            const a = entry.loc;
            if (a.arr != r.arr or !f.current(a, entry.at) or a.width == 0) continue;
            if (std.meta.eql(a.addr, r.addr) and r.width <= a.width) return true;
            if (a.addr.comparable(r.addr)) {
                low = low or a.addr.off <= r.addr.off;
                high = high or @as(i64, r.addr.off) + r.width <= @as(i64, a.addr.off) + a.width;
                if (low and high) return true;
            }
        }
        return false;
    }
    fn witness(f: *Forward, r: Range) void {
        if (r.width == 0) return;
        f.bounds[f.bound_count % f.bounds.len] = .{ .loc = r, .at = f.clock };
        f.bound_count += 1;
    }
    fn saved(f: *const Forward, r: Range, dst: Sym) ?Sym {
        for (f.loads.items) |entry| {
            if (entry.at <= f.epoch or !entry.loc.matches(r) or !f.current(r, entry.at)) continue;
            if (f.fact(entry.result).at <= entry.at and f.p.typeEqual(entry.result, dst)) return entry.result;
        }
        return null;
    }
    fn remember(f: *Forward, r: Range, result: Sym) !void {
        if (r.width == 0 or !f.p.stable(result)) return;
        try f.loads.put(f.p.mem, f.wheel % @as(u32, @intCast(f.loads.items.len)), .{ .loc = r, .result = result, .at = f.clock });
        f.wheel += 1;
    }
    fn invalidate(f: *Forward, r: Range) !void {
        for (f.loads.items, 0..) |entry, i| {
            if (entry.at > f.epoch and entry.loc.overlaps(r)) try f.loads.put(f.p.mem, @intCast(i), .{});
        }
    }

    fn resetLocal(f: *Forward) void {
        f.store_count = 0;
        f.bulk = null;
        f.bound_count = 0;
    }
    fn observe(f: *Forward, r: Range) void {
        var n: usize = 0;
        for (f.stores[0..f.store_count]) |s| {
            if (!s.loc.overlaps(r)) {
                f.stores[n] = s;
                n += 1;
            }
        }
        f.store_count = n;
    }
    fn pendingStore(f: *Forward, store: Access, source_safe: bool) void {
        // The replacement must reproduce the earlier bounds check, and may
        // not introduce a different source fault after the old write.
        var n: usize = 0;
        for (f.stores[0..f.store_count]) |old| {
            if (old.loc.matches(store.loc) and f.current(old.loc, old.at) and (!old.observable or old.safe)) {
                const same_source = if (old.src) |s| if (store.src) |t| s.matches(t) and f.current(s, old.at) else false else false;
                if ((old.safe or same_source or old.src == null) and (source_safe or same_source) and
                    (old.safe or f.p.groups.items[old.group].ins.arg == f.p.groups.items[store.group].ins.arg))
                    f.p.groups.items[old.group].deleted = true;
            } else if (store.safe and !old.loc.overlaps(store.loc)) {
                f.stores[n] = old;
                // On a fault in the old instruction, even an in-bounds
                // intervening store must not gain an observable write.
                f.stores[n].observable = true;
                n += 1;
            }
        }
        if (n == f.stores.len) n -= 1;
        f.stores[n] = store;
        f.store_count = n + 1;
    }

    fn adjacent(a: Range, b: Range) i2 {
        if (a.arr != b.arr or a.width == 0 or b.width == 0 or !a.addr.comparable(b.addr)) return 0;
        if (@as(i64, a.addr.off) + a.width == b.addr.off) return 1;
        if (@as(i64, b.addr.off) + b.width == a.addr.off) return -1;
        return 0;
    }

    fn mergeBulk(f: *Forward, g: *Group, store: Access) !Access {
        const old = f.bulk orelse return store;
        const previous = &f.p.groups.items[old.group];
        if (previous.deleted or previous.ins.arg != g.ins.arg or !f.current(old.loc, old.at) or
            store.loc.family != .byte or old.loc.width +| store.loc.width > 1024) return store;
        const dir = adjacent(old.loc, store.loc);
        if (dir == 0) return store;
        if (!f.knownBounds(store.loc, old) or (store.src != null and !f.knownBounds(store.src.?, old))) return store;
        var merged = store;
        merged.safe = old.safe and store.safe;
        const args = f.p.operands(g.*);
        const prev_args = f.p.operands(previous.*);
        const width = old.loc.width + store.loc.width;
        const di: usize = if (store.src != null) 3 else 1;
        if (dir == 1 and f.fact(prev_args[di].arg).at >= old.at) return store;
        merged.loc.addr = if (dir == 1) old.loc.addr else store.loc.addr;
        merged.loc.width = width;
        if (store.src) |src| {
            const orig = old.src orelse return store;
            if (src.family != .byte or !f.current(orig, old.at) or adjacent(orig, src) != dir) return store;
            const start = if (dir == 1) orig.addr else src.addr;
            // A fresh allocation cannot alias a reference which already
            // existed at its creation. A name alone cannot establish this.
            const a = f.fact(src.arr);
            const b = f.fact(merged.loc.arr);
            const distinct = src.arr != merged.loc.arr and ((a.allocated and a.at > f.epoch and a.at > b.at) or (b.allocated and b.at > f.epoch and b.at > a.at));
            if (!distinct and !start.disjoint(width, merged.loc.addr, width)) return store;
            if (dir == 1 and f.fact(prev_args[1].arg).at >= old.at) return store;
            merged.src = .{ .arr = src.arr, .addr = start, .width = width, .family = .byte };
            if (dir == 1) args[1].arg = prev_args[1].arg;
        }
        if (dir == 1) args[di].arg = prev_args[di].arg;
        args[di + 1].arg = try f.p.literal(width, .signed);
        previous.deleted = true;
        // This group now covers both ranges. Part-width store candidates
        // from before this change cannot subsequently delete it.
        f.store_count = 0;
        return merged;
    }

    fn visibleWrite(f: *Forward, sym: Sym) void {
        if (!f.p.visible[sym]) return;
        for (f.stores[0..f.store_count]) |*s| s.observable = true;
        if (f.bulk) |*b| b.observable = true;
    }

    fn memoryOp(f: *Forward, g: *Group, i: u32, info: *const Info) !void {
        const args = f.p.operands(g.*);
        const arr = args[0].arg;
        const result = args[args.len - 1].arg;
        const e = info.effect;
        const is_bulk = e == .block_copy or info.clear;
        if (!is_bulk) f.bulk = null;
        if (e == .get or e == .read or e == .set) {
            const loc = f.range(arr, args[1].arg, if (e == .read) info.width else 1);
            if (e != .set) {
                if (f.saved(loc, result)) |v| {
                    try f.copy(g, v, result);
                    f.visibleWrite(result);
                    return;
                }
                if (!f.knownBounds(loc, null)) f.store_count = 0;
                f.observe(loc);
                f.visibleWrite(result);
                try f.write(result, .{ .at = f.clock });
                try f.remember(loc, result);
                f.witness(loc);
            } else {
                if (f.saved(loc, result) == result and std.mem.startsWith(u8, f.p.a.vars.items[arr].name, "__st_")) {
                    g.deleted = true;
                    return;
                }
                if (loc.family == .byte or (loc.family != .object and std.mem.startsWith(u8, f.p.a.vars.items[arr].name, "__st_"))) {
                    f.pendingStore(.{ .loc = loc, .group = i, .at = f.clock, .safe = f.knownBounds(loc, null) }, true);
                } else f.store_count = 0;
                try f.invalidate(loc);
                try f.remember(loc, result);
            }
            return;
        }
        const di: usize = if (e == .block_copy) 2 else 0;
        const width = if (is_bulk) f.bits(result) orelse 0 else 0;
        var loc = f.range(args[di].arg, args[di + 1].arg, width);
        // Array.Clear counts elements. BlockCopy counts bytes, even when
        // its source or destination is a multi-byte primitive array.
        if (loc.family != .byte or width > 1024 or !is_bulk) loc.width = 0;
        var store: Access = .{ .loc = loc, .group = i, .at = f.clock, .safe = f.knownBounds(loc, null) };
        var source_safe = true;
        var staged: ?Sym = null;
        if (e == .block_copy) {
            var src = f.range(arr, args[1].arg, width);
            if (src.family != .byte) {
                src.width = 0;
                if (f.bits(args[1].arg) == 0 and width > 0 and width <= 8) {
                    const elem = f.range(arr, args[1].arg, 1);
                    // A successful element-zero access proves the bounds of
                    // its representation, including a partial-width copy.
                    const t = f.p.a.vars.items[arr].type_name;
                    const size: u32 = switch (src.family) {
                        .i32_, .u32_, .f32_ => 4,
                        .i64_, .u64_, .f64_ => 8,
                        else => 0,
                    };
                    if (width <= size) {
                        src = elem;
                        if (width == size) for (f.loads.items) |entry| {
                            if (entry.at > f.epoch and entry.loc.matches(elem) and f.current(elem, entry.at) and
                                f.fact(entry.result).at <= entry.at and same(f.p.a.vars.items[entry.result].type_name, t[0 .. t.len - 5]))
                            {
                                staged = entry.result;
                                break;
                            }
                        };
                    }
                }
            }
            f.observe(src);
            source_safe = f.knownBounds(src, null);
            store.safe = store.safe and source_safe;
            store.src = src;
        }
        const well_typed = f.p.stable(args[di + 1].arg) and same(f.p.a.vars.items[args[di + 1].arg].type_name, i32_type) and
            f.p.stable(result) and same(f.p.a.vars.items[result].type_name, i32_type) and
            (e != .block_copy or (f.p.stable(args[1].arg) and same(f.p.a.vars.items[args[1].arg].type_name, i32_type)));
        if (!well_typed or loc.width == 0 or (e == .block_copy and store.src.?.width == 0)) {
            f.bulk = null;
            f.store_count = 0;
        } else {
            f.pendingStore(store, source_safe);
            if (!f.p.reflects_heap) {
                if (f.bulk) |prev| if (!prev.safe and prev.observable) {
                    f.bulk = null;
                };
                f.bulk = try f.mergeBulk(g, store);
            }
        }
        try f.invalidate(loc);
        if (well_typed) if (staged) |v| try f.remember(loc, v);
    }

    fn block(f: *Forward, b: Block) !void {
        f.resetLocal();
        for (b.lo..b.hi) |i| {
            const g = &f.p.groups.items[i];
            if (g.deleted) continue;
            f.clock += 1;
            if (g.ins.op != .extern_ and (f.p.barrier(g.*) or g.ins.clobbers_call_scratch)) {
                f.epoch = f.clock;
                f.resetLocal();
                continue;
            }
            var args = f.p.operands(g.*);
            const masks = f.p.masks(g.*);
            var reads = masks.read & ~masks.write;
            while (reads != 0) {
                const j = take(&reads);
                args[j].arg = f.read(args[j].arg);
            }
            if (g.ins.op == .jump_indirect) g.ins.arg = f.read(g.ins.arg);
            if (g.ins.op == .jump_if_false) {
                if (f.boolean(args[0].arg)) |condition| {
                    if (condition) g.deleted = true else {
                        g.ins.op = .jump;
                        g.count = 0;
                    }
                }
                continue;
            }
            if (g.ins.op == .copy) {
                f.visibleWrite(args[1].arg);
                try f.copy(g, args[0].arg, args[1].arg);
                continue;
            }
            if (g.ins.op != .extern_) continue;
            var info = &f.p.infos[g.ins.arg];
            const e = f.p.effect(g.*);
            if (e == .unknown) {
                // These constructors create fresh arrays and do not invoke
                // guest code. Unknown externs can mutate any heap slot.
                if ((info.allocates or info.from_base64) and f.p.stable(args[0].arg) and f.p.stable(args[1].arg) and
                    same(f.p.a.vars.items[args[0].arg].type_name, info.types[0]) and
                    same(f.p.a.vars.items[args[1].arg].type_name, info.types[1]))
                {
                    const src = args[0].arg;
                    const length = if (info.from_base64) blk: {
                        if (!f.p.immutable[src]) break :blk 0;
                        const init = f.p.a.vars.items[src].init;
                        if (init != .string or std.mem.indexOfAny(u8, init.string, " \n\t\r") != null) break :blk 0;
                        break :blk std.math.cast(u32, std.base64.standard.Decoder.calcSizeForSlice(init.string) catch 0) orelse 0;
                    } else f.bits(src) orelse 0;
                    try f.write(args[1].arg, .{ .at = f.clock, .allocated = true, .length = length });
                } else f.epoch = f.clock;
                f.resetLocal();
                continue;
            }
            if (e == .set or e == .get or e == .read or e == .write_array or e == .block_copy) {
                try f.memoryOp(g, @intCast(i), info);
                continue;
            }
            if (e == .checked or e == .div_rem) {
                // A typed read from a box can fault. The extern still has
                // its catalogued writes and cannot call back into the guest.
                if (info.effect == .set) try f.invalidate(.{ .arr = args[0].arg, .addr = .{}, .width = 0, .family = .unknown });
                f.bulk = null;
                f.store_count = 0;
                var writes = masks.write;
                while (writes != 0) try f.write(args[take(&writes)].arg, .{ .at = f.clock });
                continue;
            }
            const result = args[args.len - 1].arg;
            f.visibleWrite(result);
            if (try f.fold(g, info)) continue;
            args = f.p.operands(g.*);
            info = &f.p.infos[g.ins.arg];
            const a = args[0].arg;
            const c = if (args.len == 3) args[1].arg else none;
            var value = Fact{ .at = f.clock };
            if (g.ins.arg == f.p.to_bool) {
                if (f.bits(a)) |n| value.boolean = n != 0;
            }
            if (info.int_op == .add) {
                const k = f.bits(c) orelse f.bits(a);
                if (k) |offset| {
                    const src = if (f.bits(c) != null) a else c;
                    const base = f.addr(src);
                    value.address = .{ .base = base.base, .off = base.off +% @as(i32, @bitCast(offset)) };
                    value.derived = base.base != none and base.base != result;
                }
            }
            var x = f.number(a);
            var y = if (c == none) std.math.maxInt(u64) else f.number(c);
            if (info.commutes and y < x) std.mem.swap(u64, &x, &y);
            const hash = (x *% 0x9e3779b97f4a7c15) ^ (y *% 0xc2b2ae3d27d4eb4f) ^ (@as(u64, g.ins.arg) *% 0x94d049bb133111eb);
            const index: u32 = @intCast((hash ^ (hash >> 32) ^ (hash >> 17)) % f.exprs.items.len);
            const old = f.exprs.items[index];
            if (old.at > f.epoch and old.id == g.ins.arg and old.a == x and old.b == y and
                f.fact(old.result).at <= old.at and f.p.typeEqual(old.result, result))
            {
                try f.copy(g, old.result, result);
            } else {
                if (e != .pure) {
                    f.store_count = 0;
                    f.bulk = null;
                }
                try f.exprs.put(f.p.mem, index, .{ .id = g.ins.arg, .a = x, .b = y, .result = result, .at = f.clock });
                try f.write(result, value);
            }
        }
    }

    const Mark = struct { slots: usize, exprs: usize, loads: usize, epoch: u32, wheel: u32 };
    fn mark(f: *const Forward) Mark {
        return .{ .slots = f.slots.undo.items.len, .exprs = f.exprs.undo.items.len, .loads = f.loads.undo.items.len, .epoch = f.epoch, .wheel = f.wheel };
    }
    fn restore(f: *Forward, m: Mark) void {
        f.slots.restore(m.slots);
        f.exprs.restore(m.exprs);
        f.loads.restore(m.loads);
        f.epoch = m.epoch;
        f.wheel = m.wheel;
    }

    /// Collect *all* paths back to the immediate dominator, including the
    /// header itself when reached over a back edge. Stop at the first opaque
    /// barrier since it already invalidates every incoming fact.
    fn join(f: *Forward, graph: Graph, b: u32, dom: u32, seen: []u32) !void {
        const preds = graph.pred.of(b);
        if (preds.len == 1 and preds[0] == dom) return;
        f.join_work.clearRetainingCapacity();
        f.join_stores.clearRetainingCapacity();
        try f.join_work.appendSlice(f.p.mem, preds);
        while (f.join_work.pop()) |v| {
            if (v == dom or seen[v] == b) continue;
            seen[v] = b;
            if (v >= f.p.blocks.items.len) {
                f.epoch = f.clock;
                return;
            }
            const region = f.p.blocks.items[v];
            for (f.p.groups.items[region.lo..region.hi], region.lo..) |g, i| {
                if (g.deleted) continue;
                if (f.p.barrier(g) or g.ins.clobbers_call_scratch) {
                    f.epoch = f.clock;
                    return;
                }
                const args = f.p.operands(g);
                if (g.ins.op == .extern_) {
                    const e = f.p.infos[g.ins.arg].effect;
                    if (e == .set or e == .block_copy or e == .write_array)
                        try f.join_stores.append(f.p.mem, @intCast(i));
                }
                var writes = f.p.masks(g).write;
                while (writes != 0) {
                    const s = args[take(&writes)].arg;
                    if (f.fact(s).at != f.clock) try f.write(s, .{ .at = f.clock });
                }
            }
            try f.join_work.appendSlice(f.p.mem, graph.pred.of(v));
        }
        // Only after removing *all* path-dependent scalar facts can we use
        // the dominator's surviving bases and widths to describe these writes.
        for (f.join_stores.items) |i| {
            const g = f.p.groups.items[i];
            const args = f.p.operands(g);
            const info = &f.p.infos[g.ins.arg];
            const di: usize = if (info.effect == .block_copy) 2 else 0;
            var loc = f.range(args[di].arg, f.read(args[di + 1].arg), 0);
            if (f.p.effect(g) == .checked) {
                loc.family = .unknown;
            } else if (info.effect == .set) {
                loc.width = 1;
            } else if (loc.family == .byte and (info.clear or info.effect == .block_copy)) {
                loc.width = f.bits(f.read(args[di + 2].arg)) orelse 0;
            }
            try f.invalidate(loc);
        }
    }

    fn run(p: *Pass) !void {
        var f: Forward = .{
            .p = p,
            .slots = .{ .items = try filled(p.mem, Fact, p.visible.len, .{}) },
            .exprs = .{ .items = try filled(p.mem, Expr, 1024, .{}) },
            .loads = .{ .items = try filled(p.mem, MemValue, 16, .{}) },
        };
        const graph = try Graph.init(p);
        const dom = try dominators(p, graph);
        const seen = try filled(p.mem, u32, dom.parent.len, none);
        const root: u32 = @intCast(p.blocks.items.len);
        const Frame = struct { b: u32, child: usize = 0, mark: Mark };
        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(p.mem, .{ .b = root, .mark = f.mark() });
        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            const children = dom.children.of(top.b);
            if (top.child == children.len) {
                f.restore(top.mark);
                _ = stack.pop();
                continue;
            }
            const b = children[top.child];
            top.child += 1;
            const saved_mark = f.mark();
            f.clock += 1;
            if (b >= root or dom.parent[b] >= root) f.epoch = f.clock else try f.join(graph, b, dom.parent[b], seen);
            if (b < root and p.blocks.items[b].reachable) try f.block(p.blocks.items[b]);
            try stack.append(p.mem, .{ .b = b, .mark = saved_mark });
        }
    }
};

const Graph = struct {
    const Edge = struct { from: u32, to: u32 };
    const Adj = struct {
        offsets: []u32,
        items: []u32,
        fn of(s: Adj, i: u32) []u32 {
            return s.items[s.offsets[i]..s.offsets[i + 1]];
        }
        fn init(a: Allocator, n: u32, edges: []const Edge, reverse: bool) !Adj {
            const offsets = try filled(a, u32, n + 1, 0);
            for (edges) |e| offsets[if (reverse) e.to + 1 else e.from + 1] += 1;
            for (0..n) |i| offsets[i + 1] += offsets[i];
            const cursor = try a.dupe(u32, offsets);
            const items = try a.alloc(u32, edges.len);
            for (edges) |e| {
                const v = if (reverse) e.to else e.from;
                items[cursor[v]] = if (reverse) e.from else e.to;
                cursor[v] += 1;
            }
            return .{ .offsets = offsets, .items = items };
        }
    };
    succ: Adj,
    pred: Adj,

    fn init(p: *Pass) !Graph {
        const nb: u32 = @intCast(p.blocks.items.len);
        const indirect = nb;
        const events = nb + 1;
        var edges: std.ArrayList(Edge) = .empty;
        // Shared fan-out nodes avoid a product of indirect sites and targets.
        try edges.append(p.mem, .{ .from = indirect, .to = events });
        for (p.a.labels.items, p.label_block) |l, b| if (l.export_name.len != 0 and b < nb) {
            try edges.append(p.mem, .{ .from = events, .to = b });
        };
        if (edges.items.len == 1 and nb != 0) try edges.append(p.mem, .{ .from = events, .to = 0 });
        const target = try filled(p.mem, bool, nb, false);
        for (p.a.vars.items) |v| switch (v.init) {
            .address => |l| if (l != none and p.label_block[l] < nb) {
                target[p.label_block[l]] = true;
            },
            .address_table => |ls| for (ls) |l| {
                if (l != none and p.label_block[l] < nb) target[p.label_block[l]] = true;
            },
            else => {},
        };
        for (target, 0..) |t, b| if (t) {
            try edges.append(p.mem, .{ .from = indirect, .to = @intCast(b) });
        };
        for (p.blocks.items, 0..) |block, idx| {
            if (!block.reachable) continue;
            const b: u32 = @intCast(idx);
            var fall = true;
            var i = block.hi;
            while (i > block.lo) {
                i -= 1;
                const g = p.groups.items[i];
                if (g.deleted) continue;
                if (g.ins.op == .jump or g.ins.op == .jump_if_false) {
                    const dest = if (g.ins.arg == none) events else p.label_block[g.ins.arg];
                    try edges.append(p.mem, .{ .from = b, .to = if (dest < nb) dest else events });
                    fall = g.ins.op == .jump_if_false;
                } else if (g.ins.op == .jump_indirect) {
                    try edges.append(p.mem, .{ .from = b, .to = indirect });
                    fall = false;
                }
                break;
            }
            if (fall) try edges.append(p.mem, .{ .from = b, .to = if (b + 1 < nb) b + 1 else events });
        }
        return .{ .succ = try .init(p.mem, nb + 2, edges.items, false), .pred = try .init(p.mem, nb + 2, edges.items, true) };
    }
};

/// Reverse postorder makes the Cooper-Harvey-Kennedy intersections walks
/// towards increasing finish numbers. The indirect fan-out is a virtual
/// root, so event entries and address-taken destinations have external paths.
fn dominators(p: *Pass, graph: Graph) !struct { parent: []u32, children: Graph.Adj } {
    const n: u32 = @intCast(graph.succ.offsets.len - 1);
    const root = n - 2;
    const rank = try filled(p.mem, u32, n, none);
    const parent = try filled(p.mem, u32, n, none);
    const cursor = try p.mem.dupe(u32, graph.succ.offsets[0..n]);
    var stack: std.ArrayList(u32) = .empty;
    var post: std.ArrayList(u32) = .empty;
    try stack.append(p.mem, root);
    rank[root] = 0;
    while (stack.getLastOrNull()) |b| {
        if (cursor[b] < graph.succ.offsets[b + 1]) {
            const next = graph.succ.items[cursor[b]];
            cursor[b] += 1;
            if (rank[next] == none) {
                rank[next] = 0;
                try stack.append(p.mem, next);
            }
        } else {
            _ = stack.pop();
            rank[b] = @intCast(post.items.len);
            try post.append(p.mem, b);
        }
    }
    parent[root] = root;
    var changed = true;
    while (changed) {
        changed = false;
        var it = std.mem.reverseIterator(post.items[0 .. post.items.len - 1]);
        while (it.next()) |b| {
            var dom: u32 = none;
            for (graph.pred.of(b)) |pred| {
                if (parent[pred] == none) continue;
                var other = pred;
                if (dom == none) dom = other;
                while (dom != other) {
                    if (rank[dom] < rank[other]) dom = parent[dom] else other = parent[other];
                }
            }
            if (parent[b] != dom) {
                parent[b] = dom;
                changed = true;
            }
        }
    }
    var edges: std.ArrayList(Graph.Edge) = .empty;
    for (post.items[0 .. post.items.len - 1]) |b| try edges.append(p.mem, .{ .from = parent[b], .to = b });
    return .{ .parent = parent, .children = try .init(p.mem, n, edges.items, false) };
}

fn take(mask: *u32) usize {
    const i = @ctz(mask.*);
    mask.* &= mask.* - 1;
    return i;
}

const Liveness = struct {
    p: *Pass,
    id: []u32,
    exposed: []bool,
    graph: ?Graph = null,
    words: usize,
    entry: []u64 = &.{},
    scratch: []u64,
    call_scratch: []u64,

    fn init(p: *Pass) !Liveness {
        const id = try p.mem.alloc(u32, p.visible.len);
        var count: usize = 0;
        for (p.visible, id) |visible, *d| {
            d.* = if (visible) none else @intCast(count);
            if (!visible) count += 1;
        }
        const words = (count + 63) / 64;
        var l: Liveness = .{ .p = p, .id = id, .words = words, .scratch = try p.mem.alloc(u64, words), .exposed = try filled(p.mem, bool, id.len, false), .call_scratch = try filled(p.mem, u64, words, 0) };
        for (p.a.vars.items, id) |v, d| if (v.call_scratch and d != none) {
            set(l.call_scratch, d);
        };
        const defined = try filled(p.mem, u32, id.len, none);
        for (p.blocks.items, 0..) |b, k| {
            if (!b.reachable) continue;
            for (p.groups.items[b.lo..b.hi]) |g| {
                if (g.deleted) continue;
                const args = p.operands(g);
                var masks = p.masks(g);
                while (masks.read != 0) {
                    const s = args[take(&masks.read)].arg;
                    if (defined[s] != k) l.exposed[s] = true;
                }
                if (g.ins.op == .jump_indirect and defined[g.ins.arg] != k) l.exposed[g.ins.arg] = true;
                while (masks.write != 0) defined[args[take(&masks.write)].arg] = @intCast(k);
            }
        }

        const n = p.blocks.items.len + 2;
        // Three bit matrices, up to 24 MiB. Above the limit the union of
        // all upward-exposed reads is a safe live-out set for every block.
        if (words == 0 or n > (1 << 20) / words) return l;
        l.graph = try Graph.init(p);
        l.entry = try filled(p.mem, u64, n * words, 0);
        const gen = try filled(p.mem, u64, n * words, 0);
        const kill = try filled(p.mem, u64, n * words, 0);
        const reenter = try filled(p.mem, u64, words, 0);
        for (p.a.vars.items, id, l.exposed) |v, d, used| if (used and d != none and !v.call_scratch) {
            set(reenter, d);
        };
        for (p.blocks.items, 0..) |b, k| {
            if (!b.reachable) continue;
            const use = gen[k * words ..][0..words];
            const def = kill[k * words ..][0..words];
            for (p.groups.items[b.lo..b.hi]) |g| {
                if (g.deleted) continue;
                var masks = p.masks(g);
                const args = p.operands(g);
                if (g.ins.op == .extern_ and p.effect(g) == .unknown) {
                    for (use, def, reenter) |*u, d, r| u.* |= r & ~d;
                }
                while (masks.read != 0) noteRead(use, def, id[args[take(&masks.read)].arg]);
                if (g.ins.op == .jump_indirect) noteRead(use, def, id[g.ins.arg]);
                while (masks.write != 0) {
                    const d = id[args[take(&masks.write)].arg];
                    if (d != none) set(def, d);
                }
            }
        }
        const queued = try filled(p.mem, bool, n, true);
        var work: std.ArrayList(u32) = .empty;
        for (0..n) |i| try work.append(p.mem, @intCast(i));
        while (work.pop()) |b| {
            queued[b] = false;
            l.liveOut(b);
            const at = b * words;
            var change = false;
            for (l.scratch, gen[at..][0..words], kill[at..][0..words], l.entry[at..][0..words]) |out, u, d, *in| {
                const next = u | (out & ~d);
                change = change or next != in.*;
                in.* = next;
            }
            if (change) for (l.graph.?.pred.of(b)) |pred| {
                if (!queued[pred]) {
                    queued[pred] = true;
                    try work.append(p.mem, pred);
                }
            };
        }
        return l;
    }

    fn set(row: []u64, d: u32) void {
        row[d / 64] |= @as(u64, 1) << @truncate(d);
    }
    fn has(row: []const u64, d: u32) bool {
        return row[d / 64] & (@as(u64, 1) << @truncate(d)) != 0;
    }
    fn noteRead(use: []u64, def: []const u64, d: u32) void {
        if (d != none and !has(def, d)) set(use, d);
    }

    fn liveOut(l: *Liveness, b: u32) void {
        @memset(l.scratch, 0);
        for (l.graph.?.succ.of(b)) |s| {
            const row = l.entry[s * l.words ..][0..l.words];
            for (l.scratch, row) |*out, in| out.* |= in;
        }
        if (b < l.p.blocks.items.len and l.clobbersScratch(b)) {
            for (l.scratch, l.call_scratch) |*out, killed| out.* &= ~killed;
        }
    }

    fn clobbersScratch(l: *const Liveness, b: usize) bool {
        const last = l.p.groups.items[l.p.blocks.items[b].hi - 1];
        return !last.deleted and last.ins.clobbers_call_scratch;
    }
};

const Backwards = struct {
    l: Liveness,
    touched: []u32,
    live: []bool,
    pending: []u32,
    // Reverse scan: only instructions below this index belong to this block.
    end: u32,
    observer: u32,
    barrier_at: u32,
    clobbers_scratch: bool = false,

    fn needed(s: *Backwards, v: Sym) bool {
        if (s.l.p.visible[v]) return true;
        const call_scratch = s.l.p.a.vars.items[v].call_scratch;
        if (!call_scratch and s.l.exposed[v] and s.observer != none and s.observer <= s.touched[v]) return true;
        if (s.touched[v] < s.end) return s.live[v];
        if (call_scratch and s.clobbers_scratch) return false;
        return if (s.l.graph != null) Liveness.has(s.l.scratch, s.l.id[v]) else s.l.exposed[v];
    }

    fn touch(s: *Backwards, v: Sym, at: u32, read: bool) void {
        s.touched[v] = at;
        s.pending[v] = none;
        s.live[v] = read;
    }

    fn run(p: *Pass) !void {
        var s: Backwards = .{ .l = try Liveness.init(p), .touched = try filled(p.mem, u32, p.visible.len, none), .live = try p.mem.alloc(bool, p.visible.len), .pending = try filled(p.mem, u32, p.visible.len, none), .end = 0, .observer = none, .barrier_at = none };
        // Descending block order makes a stale timestamp exceed the block end.
        var k = p.blocks.items.len;
        while (k != 0) {
            k -= 1;
            const b = p.blocks.items[k];
            if (!b.reachable) continue;
            if (s.l.graph != null) s.l.liveOut(@intCast(k));
            s.end = b.hi;
            s.clobbers_scratch = s.l.clobbersScratch(k);
            s.barrier_at = b.hi;
            s.observer = none;
            var at = b.hi;
            while (at > b.lo) {
                at -= 1;
                const g = &p.groups.items[at];
                if (g.deleted) continue;
                var masks = p.masks(g.*);
                const args = p.operands(g.*);
                const effect = if (g.ins.op == .extern_) p.effect(g.*) else .unknown;
                const copy = g.ins.op == .copy and g.count == 2;
                if (copy or effect == .pure) {
                    if (!s.needed(args[args.len - 1].arg)) {
                        g.deleted = true;
                        continue;
                    }
                }
                if (g.ins.op == .jump_if_false and !s.needed(args[0].arg))
                    try invertBranch(p, @intCast(k), at, args[0].arg);
                var candidate: ?Sym = null;
                if (copy and !s.needed(args[0].arg) and p.typeEqual(args[0].arg, args[1].arg))
                    candidate = args[0].arg;
                if (g.ins.op == .extern_ and masks.write != 0 and @popCount(masks.write) == 1 and masks.read & masks.write == 0 and effect != .unknown) {
                    const dst = &args[@ctz(masks.write)].arg;
                    const next = s.pending[dst.*];
                    if (next < s.barrier_at and !p.visible[dst.*]) {
                        const later = &p.groups.items[next];
                        const out = p.operands(later.*)[1].arg;
                        if (s.touched[out] == next) {
                            later.deleted = true;
                            s.touch(dst.*, at, false);
                            dst.* = out;
                        }
                    }
                }
                if (p.barrier(g.*) or (g.ins.op == .extern_ and effect != .pure)) s.barrier_at = at;
                if (g.ins.op == .extern_ and effect == .unknown) s.observer = at;
                while (masks.write != 0) s.touch(args[take(&masks.write)].arg, at, false);
                while (masks.read != 0) s.touch(args[take(&masks.read)].arg, at, true);
                if (g.ins.op == .jump_indirect) s.touch(g.ins.arg, at, true);
                if (candidate) |v| s.pending[v] = at;
            }
        }
    }
};

fn invertBranch(p: *Pass, b: u32, at: u32, cond: Sym) !void {
    const branch = &p.groups.items[at];
    if (branch.ins.arg == none or b + 2 >= p.blocks.items.len or p.label_block[branch.ins.arg] != b + 2) return;
    const skip = p.blocks.items[b + 1];
    if (skip.target) return;
    const j = p.firstLive(skip) orelse return;
    const jump = &p.groups.items[j];
    if (jump.ins.op != .jump or jump.count != 0 or jump.ins.clobbers_call_scratch) return;
    var i = at;
    while (i > p.blocks.items[b].lo) {
        i -= 1;
        const cmp = &p.groups.items[i];
        if (cmp.deleted) continue;
        if (cmp.ins.op != .extern_ or p.effect(cmp.*) != .pure) return;
        const inverse = p.infos[cmp.ins.arg].inverse orelse return;
        const args = p.operands(cmp.*);
        if (args[args.len - 1].arg != cond) return;
        cmp.ins.arg = p.a.extern_ids.get(inverse).?;
        branch.ins.arg = jump.ins.arg;
        jump.deleted = true;
        return;
    }
}

fn emit(p: *Pass) !void {
    var next: u32 = none;
    const first = try p.mem.alloc(u32, p.blocks.items.len + 1);
    first[p.blocks.items.len] = none;
    var b = p.blocks.items.len;
    while (b > 0) {
        b -= 1;
        const block = p.blocks.items[b];
        if (block.reachable) {
            var i = block.hi;
            while (i > block.lo) {
                i -= 1;
                const g = &p.groups.items[i];
                if (g.deleted) continue;
                // A parked PUSH needs a real JUMP even for fall-through.
                if (g.ins.op == .jump and g.count == 0 and g.ins.arg != none) {
                    const dst = p.label_block[g.ins.arg];
                    if (dst > b and first[dst] == next and next != none) {
                        g.deleted = true;
                        continue;
                    }
                }
                next = i;
            }
        }
        first[b] = next;
    }
    var out: u32 = 0;
    const positions = first;
    for (p.blocks.items, 0..) |block, i| {
        positions[i] = out;
        if (!block.reachable) continue;
        for (p.groups.items[block.lo..block.hi]) |g| {
            if (g.deleted) continue;
            for (p.operands(g)) |arg| {
                p.a.code.items[out] = arg;
                out += 1;
            }
            p.a.code.items[out] = g.ins;
            out += 1;
        }
    }
    positions[p.blocks.items.len] = out;
    p.a.code.shrinkRetainingCapacity(out);
    for (p.a.labels.items, p.label_block) |*l, block| if (block != none) {
        l.pos = positions[block];
    };
}

fn compactVars(p: *Pass, written: []bool) !void {
    const a = p.a;
    const canon = try p.mem.alloc(Sym, a.vars.items.len);
    const used = try filled(p.mem, bool, a.vars.items.len, false);
    var addr: std.AutoHashMapUnmanaged(u32, Sym) = .empty;
    for (a.vars.items, 0..) |v, i| {
        used[i] = p.reflects_heap or persistent(v);
        canon[i] = @intCast(i);
        if (!used[i] and !written[i] and v.init == .address and same(v.type_name, "SystemUInt32")) {
            const label = v.init.address;
            const position = if (label == none) none else a.labels.items[label].pos;
            const entry = try addr.getOrPut(p.mem, position);
            if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
            canon[i] = entry.value_ptr.*;
        }
    }
    for (a.code.items) |*ins| switch (ins.op) {
        .push, .jump_indirect, .annotation => {
            ins.arg = canon[ins.arg];
            used[ins.arg] = true;
        },
        else => {},
    };
    var out: u32 = 0;
    for (a.vars.items, 0..) |v, i| {
        if (!used[i]) continue;
        a.vars.items[out] = v;
        canon[i] = out;
        out += 1;
    }
    a.vars.shrinkRetainingCapacity(out);
    for (a.code.items) |*ins| switch (ins.op) {
        .push, .jump_indirect, .annotation => ins.arg = canon[ins.arg],
        else => {},
    };
}

pub fn optimize(a: *Asm) Allocator.Error!void {
    if (a.code.items.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(a.gpa);
    defer arena.deinit();
    const mem = arena.allocator();

    const bool_sig = "SystemConvert.__ToBoolean__SystemInt32__SystemBoolean";
    const to_bool = if (@import("nodes.zig").exists(bool_sig)) try a.internExtern(bool_sig) else none;
    var infos: std.ArrayList(Info) = .empty;
    var i: usize = 0;
    while (i < a.externs.items.len) : (i += 1) {
        const info = Info.init(a.externs.items[i]);
        try infos.append(mem, info);
        if (info.inverse) |inv| _ = try a.internExtern(inv);
    }
    const visible = try mem.alloc(bool, a.vars.items.len);
    for (a.vars.items, visible) |v, *flag| flag.* = !private(v);
    var p: Pass = .{ .a = a, .mem = mem, .program_mem = mem, .to_bool = to_bool, .visible = visible, .label_block = try mem.alloc(u32, a.labels.items.len), .unstable = try filled(mem, bool, visible.len, false), .infos = infos.items };
    if (!try p.parse()) return;
    for (p.groups.items) |g| {
        if (g.ins.op == .extern_ and p.infos[g.ins.arg].reflects_heap) {
            // Reflection can compute a name at run time, including a name
            // that never appears as an instruction operand.
            @memset(visible, true);
            p.reflects_heap = true;
            break;
        }
    }

    // Code, labels and address initializers must change together. Keep the
    // original layout executable if a later optimization runs out of memory.
    var staged = a.*;
    staged.code = .fromOwnedSlice(try mem.dupe(Instr, a.code.items));
    staged.vars = .fromOwnedSlice(try mem.dupe(asm_.Var, a.vars.items));
    staged.labels = .fromOwnedSlice(try mem.dupe(@TypeOf(a.labels.items[0]), a.labels.items));
    staged.owned_tables = .empty;
    defer {
        for (staged.owned_tables.items) |table| a.gpa.free(table);
        staged.owned_tables.deinit(a.gpa);
    }
    p.a = &staged;
    try p.checkTypes();
    try p.initLiterals();
    try p.thread(true);
    try p.reach();
    const rounds = 3;
    for (0..rounds) |iteration| {
        // Reclaim dataflow tables between rounds, including on large programs.
        var round = std.heap.ArenaAllocator.init(a.gpa);
        defer round.deinit();
        p.mem = round.allocator();
        // Fuse producers with their original destinations before forwarding
        // reads of a local to the temporary from which it was initialized.
        if (iteration == 0) try Backwards.run(&p);
        try Forward.run(&p);
        if (p.visible.len != staged.vars.items.len) {
            const flags = try filled(mem, bool, staged.vars.items.len, true);
            @memcpy(flags[0..p.visible.len], p.visible);
            p.visible = flags;
        }
        try Backwards.run(&p);
        // The last layout pass may bypass a transfer once no later
        // liveness analysis needs its shared-pool lifetime boundary.
        try p.thread(iteration + 1 < rounds);
        try p.reach();
        p.mem = mem;
    }
    const written = try filled(mem, bool, p.visible.len, false);
    for (p.groups.items) |g| {
        if (g.deleted) continue;
        var mask = p.masks(g).write;
        const args = p.operands(g);
        while (mask != 0) written[args[take(&mask)].arg] = true;
    }
    try emit(&p);
    try compactVars(&p, written);
    const heap_limit = @import("check.zig").max_heap_size;
    if (staged.vars.items.len + staged.externs.items.len > heap_limit) {
        // Each distinct emitted signature also occupies one heap slot.
        // A new literal must not make an otherwise executable program too large.
        var used = try std.DynamicBitSetUnmanaged.initEmpty(mem, staged.externs.items.len);
        for (staged.code.items) |ins| if (ins.op == .extern_) {
            used.set(ins.arg);
        };
        if (staged.vars.items.len + used.count() > heap_limit) return;
    }
    for (staged.vars.items, 0..) |*v, s| {
        if (v.name.len != 0) continue;
        var buf: [64]u8 = undefined;
        const preferred = switch (v.init) {
            .int32 => |n| if (n < 0) std.fmt.bufPrint(&buf, "__c_i32_n{d}", .{-@as(i64, n)}) else std.fmt.bufPrint(&buf, "__c_i32_{d}", .{n}),
            .uint32 => |n| std.fmt.bufPrint(&buf, "__c_u32_{d}", .{n}),
            .null_ => @as([]const u8, "__false"),
            else => unreachable,
        } catch unreachable;
        var name: []const u8 = preferred;
        var counter: usize = 0;
        while (a.find(name) != null) : (counter += 1)
            name = std.fmt.bufPrint(&buf, "__c_fold_{d}_{d}", .{ s, counter }) catch unreachable;
        try a.owned_names.ensureUnusedCapacity(a.gpa, 1);
        v.name = try a.gpa.dupe(u8, name);
        a.owned_names.appendAssumeCapacity(v.name);
    }
    try a.vars.ensureTotalCapacity(a.gpa, staged.vars.items.len);
    try a.var_names.ensureTotalCapacity(a.gpa, @intCast(staged.vars.items.len));
    try a.owned_tables.appendSlice(a.gpa, staged.owned_tables.items);
    staged.owned_tables.clearRetainingCapacity();
    a.code.shrinkRetainingCapacity(staged.code.items.len);
    a.vars.items.len = staged.vars.items.len;
    @memcpy(a.code.items, staged.code.items);
    @memcpy(a.vars.items, staged.vars.items);
    @memcpy(a.labels.items, staged.labels.items);
    a.var_names.clearRetainingCapacity();
    for (a.vars.items, 0..) |v, s| a.var_names.putAssumeCapacity(v.name, @intCast(s));
}

const testing = std.testing;
const i32_type = "SystemInt32";
const add_i32 = "SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32";
const get_i32 = "SystemInt32Array.__Get__SystemInt32__SystemInt32";
const set_i32 = "SystemInt32Array.__Set__SystemInt32_SystemInt32__SystemVoid";
const guard_u32 = "SystemConvert.__ToUInt32__SystemInt32__SystemUInt32";

fn slot(a: *Asm, name: []const u8, t: []const u8) !Sym {
    return a.declare(.{ .name = name, .type_name = t });
}
fn integer(a: *Asm, name: []const u8, n: i32) !Sym {
    return a.declare(.{ .name = name, .type_name = i32_type, .init = .{ .int32 = n } });
}
fn calls(a: *const Asm, sig: []const u8) u32 {
    const id = a.extern_ids.get(sig) orelse return 0;
    var n: u32 = 0;
    for (a.code.items) |ins| if (ins.op == .extern_ and ins.arg == id) {
        n += 1;
    };
    return n;
}
fn execute(a: *Asm, field: []const u8, want: i32) !void {
    return executeProbe(a, field, null, want, false);
}
fn executeProbe(a: *Asm, field: []const u8, byte_index: ?usize, want: i32, fault: bool) !void {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try a.render(&text.writer);
    var program = try @import("program.zig").parse(testing.allocator, text.written(), null);
    defer program.deinit();
    var report = try @import("check.zig").check(testing.allocator, &program);
    defer report.deinit();
    for (report.errors) |err| std.debug.print("{s}\n", .{err.message});
    try testing.expect(report.ok());
    const vm = try @import("vm.zig").Vm.init(testing.allocator, &program, .{ .strict_stack = true });
    defer vm.deinit();
    if (fault) try testing.expectError(error.UdonFault, vm.runEvent("Go")) else try testing.expect(try vm.runEvent("Go"));
    const v = vm.getVar(field).?;
    const got: i32 = if (byte_index) |i| v.array.bytes[i] else switch (v) {
        .uint32 => |x| @bitCast(x),
        .boolean => |b| @intFromBool(b),
        else => v.int32,
    };
    try testing.expectEqual(want, got);
}

test "copy propagation, commutative value numbering and destination retargeting" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const x = try integer(&a, "x", 12);
    const y = try integer(&a, "y", 30);
    const alias = try slot(&a, "__f_L0__", i32_type);
    const t = try slot(&a, "__f_T0__", i32_type);
    const other = try slot(&a, "__f_T1__", i32_type);
    const out = try slot(&a, "out", i32_type);
    const result = try slot(&a, "result", i32_type);
    try a.exportHere("Go");
    try a.copy(x, alias);
    try a.call(add_i32, &.{ alias, y, t });
    try a.call(add_i32, &.{ y, x, other });
    try a.copy(t, out);
    try a.copy(other, result);
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(1, calls(&a, add_i32));
    try testing.expect(a.find("__f_L0__") == null and a.find("__f_T1__") == null);
    try execute(&a, "result", 42);

    // One private result, one later copy, with a disjoint operation between.
    var b: Asm = .init(testing.allocator);
    defer b.deinit();
    const one = try integer(&b, "one", 1);
    const temp = try slot(&b, "__f_T2__", i32_type);
    const spare = try slot(&b, "spare", i32_type);
    const d = try slot(&b, "dest", i32_type);
    try b.exportHere("Go");
    try b.call(add_i32, &.{ one, one, temp });
    try b.copy(one, spare);
    try b.copy(temp, d);
    try b.jump(none);
    try b.optimize();
    try testing.expectEqual(null, b.find("__f_T2__"));
    try testing.expectEqual(b.find("dest").?, b.code.items[2].arg);
    try execute(&b, "dest", 2);
}

test "a boxed copy keeps both declared slot types" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const x = try integer(&a, "x", 7);
    const temp = try slot(&a, "__f_T0__", i32_type);
    const boxed = try slot(&a, "__f_T1__", "SystemObject");
    const out = try slot(&a, "out", "SystemObject");
    try a.exportHere("Go");
    try a.call(add_i32, &.{ x, x, temp });
    try a.copy(temp, boxed);
    try a.copy(boxed, out);
    try a.jump(none);
    try a.optimize();
    try testing.expectEqualStrings(i32_type, a.vars.items[a.code.items[2].arg].type_name);
    try testing.expectEqualStrings("SystemObject", a.vars.items[a.code.items[a.code.items.len - 3].arg].type_name);
    try execute(&a, "out", 14);
}

test "parked return addresses retain their jump even when the callee is adjacent" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const callee = try a.newLabel();
    const back = try a.newLabel();
    const addr = try a.declare(.{ .name = "__ra_1", .type_name = "SystemUInt32", .init = .{ .address = back } });
    const ret = try slot(&a, "__return_to", "SystemUInt32");
    const n = try integer(&a, "n", 9);
    const result = try slot(&a, "result", i32_type);
    try a.exportHere("Go");
    try a.push(addr);
    try a.jump(callee);
    a.bind(callee);
    try a.popInto(ret);
    try a.jumpIndirect(ret);
    a.bind(back);
    try a.copy(n, result);
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(asm_.Opcode.jump, a.code.items[1].op);
    try testing.expectEqual(asm_.Opcode.copy, a.code.items[3].op);
    try execute(&a, "result", 9);
}

test "shared scratch dies at calls and remains live across computed branches" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const callee = try a.newLabel();
    const back = try a.newLabel();
    const join = try a.newLabel();
    const addr = try a.declare(.{ .name = "__ra_1", .type_name = "SystemUInt32", .init = .{ .address = back } });
    const target = try a.declare(.{ .name = "target", .type_name = "SystemUInt32", .init = .{ .address = join } });
    const ret = try slot(&a, "__return_to", "SystemUInt32");
    const tmp = try a.declare(.{ .name = "__tmp_SystemInt32_0", .type_name = i32_type, .call_scratch = true });
    const n = try integer(&a, "n", 9);
    const result = try slot(&a, "result", i32_type);
    try a.exportHere("Go");
    try a.call(add_i32, &.{ n, n, tmp });
    try a.push(addr);
    try a.functionJump(.jump, callee);
    a.bind(callee);
    try a.popInto(ret);
    try a.jumpIndirect(ret);
    a.bind(back);
    try a.copy(n, tmp);
    try a.jumpIndirect(target);
    a.bind(join);
    try a.copy(tmp, result);
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(0, calls(&a, add_i32));
    try execute(&a, "result", 9);
}

test "array value numbering invalidates aliases, forwards successful stores and retains trapping reads" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const arr = try slot(&a, "__st_i32", "SystemInt32Array");
    const alias = try slot(&a, "otherArray", "SystemInt32Array");
    const one = try integer(&a, "one", 1);
    const zero = try integer(&a, "zero", 0);
    const nine = try integer(&a, "nine", 9);
    const tmp = try slot(&a, "__f_T0__", i32_type);
    const out = try slot(&a, "out", i32_type);
    try a.exportHere("Go");
    try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, arr });
    try a.copy(arr, alias);
    try a.call(get_i32, &.{ arr, zero, tmp });
    try a.call(get_i32, &.{ arr, zero, out });
    try a.call(set_i32, &.{ alias, zero, nine });
    try a.call(set_i32, &.{ arr, zero, nine });
    try a.call(get_i32, &.{ arr, zero, out });
    try a.call("SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid", &.{ alias, zero, one });
    try a.call(get_i32, &.{ arr, zero, out });
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(2, calls(&a, get_i32));
    try testing.expectEqual(1, calls(&a, set_i32));
    try execute(&a, "out", 0);
}

test "guards and traps remain observable even with dead outputs" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const n = try integer(&a, "n", -1);
    const u = try slot(&a, "__f_T0__", "SystemUInt32");
    const x = try slot(&a, "__f_T1__", i32_type);
    const arr = try slot(&a, "a", "SystemInt32Array");
    const abs = "SystemMath.__Abs__SystemInt32__SystemInt32";
    const div = "SystemInt32.__op_Division__SystemInt32_SystemInt32__SystemInt32";
    try a.exportHere("Go");
    try a.call(guard_u32, &.{ n, u });
    try a.call(guard_u32, &.{ n, u });
    try a.call(abs, &.{ n, x });
    try a.call(div, &.{ n, n, x });
    try a.call(get_i32, &.{ arr, n, x });
    try a.jump(none);
    try a.optimize();
    for ([_][]const u8{ guard_u32, abs, div, get_i32 }) |sig| try testing.expectEqual(1, calls(&a, sig));
}

test "ref and out operands keep their distinct destinations across opaque calls" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const x = try integer(&a, "x", 17);
    const y = try integer(&a, "y", 5);
    const rem = try integer(&a, "rem", 0);
    const quotient = try integer(&a, "quotient", 0);
    const out = try integer(&a, "out", 0);
    try a.exportHere("Go");
    try a.copy(x, rem);
    try a.copy(x, quotient);
    try a.call("SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32", &.{ x, y, rem, quotient });
    try a.call(add_i32, &.{ rem, quotient, out });
    try a.jump(none);
    try a.optimize();
    try execute(&a, "out", 5);
}

test "address edges, deduplication, dead loops and remapped annotation operands" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const stub = try a.newLabel();
    const end = try a.newLabel();
    const dead = try a.newLabel();
    _ = try slot(&a, "__f_T0__", i32_type);
    const src = try integer(&a, "src", 8);
    const dst = try slot(&a, "dst", i32_type);
    const addr = try a.declare(.{ .name = "addr", .type_name = "SystemUInt32", .init = .{ .address = stub } });
    const addr2 = try a.declare(.{ .name = "addr2", .type_name = "SystemUInt32", .init = .{ .address = end } });
    const labels = [_]Label{ stub, none };
    _ = try a.declare(.{ .name = "table", .type_name = "SystemString", .init = .{ .address_table = &labels }, .is_export = true });
    _ = try a.declare(.{ .name = "synced", .type_name = i32_type, .sync = .none });
    try a.exportHere("Go");
    try a.code.append(a.gpa, .{ .op = .annotation, .arg = addr2 });
    try a.jumpIndirect(addr);
    a.bind(dead);
    try a.jump(dead);
    a.bind(stub);
    try a.jump(end);
    a.bind(end);
    try a.copy(src, dst);
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(null, a.find("addr2"));
    try testing.expectEqual(null, a.find("__f_T0__"));
    try testing.expect(a.find("synced") != null);
    try testing.expectEqual(a.find("addr").?, a.code.items[0].arg);
    try testing.expectEqual(end, a.vars.items[a.find("table").?].init.address_table[0]);
    try testing.expectEqual(stub, labels[0]);
    try testing.expectEqual(6, a.code.items.len);
    try execute(&a, "dst", 8);
}

test "opaque re-entry and indirect successors keep upward-exposed reads live" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const self = try a.declare(.{ .name = "self", .type_name = "VRCUdonUdonBehaviour", .init = .this });
    const name = try a.declare(.{ .name = "event", .type_name = "SystemString", .init = .{ .string = "Inner" } });
    const v = try integer(&a, "value", 24);
    const local = try integer(&a, "__f_L0__", 0);
    const dead = try integer(&a, "__f_T1__", 0);
    const zero = try integer(&a, "zero", 0);
    const out = try integer(&a, "out", 0);
    const label = try a.newLabel();
    const addr = try a.declare(.{ .name = "__ra_0", .type_name = "SystemUInt32", .init = .{ .address = label } });
    try a.exportHere("Go");
    try a.copy(v, local);
    try a.call("VRCUdonCommonInterfacesIUdonEventReceiver.__SendCustomEvent__SystemString__SystemVoid", &.{ self, name });
    try a.copy(zero, local);
    try a.copy(v, dead);
    try a.jump(none);
    try a.exportHere("Inner");
    try a.jumpIndirect(addr);
    a.bind(label);
    try a.copy(local, out);
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(null, a.find("__f_T1__"));
    try execute(&a, "out", 24);
}

test "branch inversion observes integer complements and IEEE unordered comparisons" {
    for ([_][]const u8{ "SystemInt32", "SystemSingle" }) |t| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const integral = same(t, "SystemInt32");
        const less = if (integral) "SystemInt32.__op_LessThan__SystemInt32_SystemInt32__SystemBoolean" else "SystemSingle.__op_LessThan__SystemSingle_SystemSingle__SystemBoolean";
        const x = try a.declare(.{ .name = "x", .type_name = t, .init = if (integral) .{ .int32 = 0 } else .{ .single = 0 } });
        const y = try a.declare(.{ .name = "y", .type_name = t, .init = if (integral) .{ .int32 = 1 } else .{ .single = 1 } });
        const c = try slot(&a, "__f_T0__", "SystemBoolean");
        const negative = try integer(&a, "negative", -1);
        const positive = try integer(&a, "positive", 1);
        const out = try slot(&a, "out", i32_type);
        const no = try a.newLabel();
        const yes = try a.newLabel();
        try a.exportHere("Go");
        try a.call(less, &.{ x, y, c });
        try a.jumpIfFalse(c, no);
        try a.jump(yes);
        a.bind(no);
        try a.copy(negative, out);
        try a.jump(none);
        a.bind(yes);
        try a.copy(positive, out);
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, @intFromBool(!integral)), calls(&a, less));
        try execute(&a, "out", 1);
    }
}

test "interleaved stack operations fall back without splitting a group" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const v = try integer(&a, "x", 12);
    const out = try slot(&a, "out", i32_type);
    try a.exportHere("Go");
    try a.push(v);
    try a.code.append(a.gpa, .{ .op = .annotation, .arg = v });
    try a.push(out);
    try a.code.append(a.gpa, .{ .op = .copy });
    try a.jump(none);
    const original = try testing.allocator.dupe(Instr, a.code.items);
    defer testing.allocator.free(original);
    try a.optimize();
    try testing.expectEqualSlices(Instr, original, a.code.items);
    try execute(&a, "out", 12);
}

test "value numbering rejects overwritten inputs and cached outputs" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const x = try integer(&a, "x", 1);
    const y = try integer(&a, "y", 2);
    const prev = try integer(&a, "prev", 0);
    const current = try integer(&a, "current", 0);
    const out = try integer(&a, "out", 0);
    try a.exportHere("Go");
    try a.call(add_i32, &.{ x, y, prev });
    try a.copy(y, prev);
    try a.call(add_i32, &.{ x, y, current });
    try a.copy(y, x);
    try a.call(add_i32, &.{ x, y, out });
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(3, calls(&a, add_i32));
    try execute(&a, "out", 4);
}

test "typed scratch store survives a BlockCopy to bytes and is invalidated by a write through an alias" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const one = try integer(&a, "one", 1);
    const zero = try integer(&a, "zero", 0);
    const four = try integer(&a, "four", 4);
    const nine = try integer(&a, "nine", 9);
    const scratch = try slot(&a, "__st_i32", "SystemInt32Array");
    const alias = try slot(&a, "alias", "SystemInt32Array");
    const bytes = try slot(&a, "memory", "SystemByteArray");
    const out = try integer(&a, "out", 0);
    try a.exportHere("Go");
    try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, scratch });
    try a.copy(scratch, alias);
    // An opaque call clears the equality between the two receiver slots.
    const checked = try slot(&a, "checked", "SystemByte");
    try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ zero, checked });
    try a.call("SystemByteArray.__ctor__SystemInt32__SystemByteArray", &.{ four, bytes });
    try a.call(set_i32, &.{ scratch, zero, nine });
    try a.call("SystemBuffer.__BlockCopy__SystemArray_SystemInt32_SystemArray_SystemInt32_SystemInt32__SystemVoid", &.{ scratch, zero, bytes, zero, four });
    try a.call(set_i32, &.{ scratch, zero, nine });
    try a.call(set_i32, &.{ alias, zero, one });
    try a.call(get_i32, &.{ scratch, zero, out });
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(2, calls(&a, set_i32));
    try testing.expectEqual(1, calls(&a, get_i32));
    try execute(&a, "out", 1);
}

test "equal initial addresses of mutable slots are independent" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const back = try a.newLabel();
    const first = try a.declare(.{ .name = "first", .type_name = "SystemUInt32", .init = .{ .address = back } });
    const second = try a.declare(.{ .name = "second", .type_name = "SystemUInt32", .init = .{ .address = back } });
    const halt = try a.declare(.{ .name = "halt", .type_name = "SystemUInt32", .init = .{ .address = none } });
    const one = try integer(&a, "one", 1);
    const out = try integer(&a, "out", 0);
    try a.exportHere("Go");
    try a.copy(halt, first);
    try a.jumpIndirect(second);
    a.bind(back);
    try a.copy(one, out);
    try a.jumpIndirect(first);
    try a.optimize();
    try testing.expect(a.find("first").? != a.find("second").?);
    try execute(&a, "out", 1);
}

const byte_ctor = "SystemByteArray.__ctor__SystemInt32__SystemByteArray";
const byte_get = "SystemByteArray.__Get__SystemInt32__SystemByte";
const byte_set = "SystemByteArray.__Set__SystemInt32_SystemByte__SystemVoid";
const load32 = "SystemBitConverter.__ToInt32__SystemByteArray_SystemInt32__SystemInt32";
const clear_bytes = "SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid";
const copy_bytes = "SystemBuffer.__BlockCopy__SystemArray_SystemInt32_SystemArray_SystemInt32_SystemInt32__SystemVoid";

test "constant integer operators keep their width, signed comparison and masked shifts" {
    const Case = struct { m: []const u8, signed: u32, unsigned: u32, cmp: bool = false, shift: bool = false };
    const cases = [_]Case{
        .{ .m = "Addition", .signed = 0x80000024, .unsigned = 0x80000024 },
        .{ .m = "Subtraction", .signed = 0x7fffffe2, .unsigned = 0x7fffffe2 },
        .{ .m = "Multiplication", .signed = 0x80000063, .unsigned = 0x80000063 },
        .{ .m = "LogicalAnd", .signed = 1, .unsigned = 1 },
        .{ .m = "LogicalOr", .signed = 0x80000023, .unsigned = 0x80000023 },
        .{ .m = "LogicalXor", .signed = 0x80000022, .unsigned = 0x80000022 },
        .{ .m = "LeftShift", .signed = 6, .unsigned = 6, .shift = true },
        .{ .m = "RightShift", .signed = 0xc0000001, .unsigned = 0x40000001, .shift = true },
        .{ .m = "Equality", .signed = 0, .unsigned = 0, .cmp = true },
        .{ .m = "Inequality", .signed = 1, .unsigned = 1, .cmp = true },
        .{ .m = "LessThan", .signed = 1, .unsigned = 0, .cmp = true },
        .{ .m = "LessThanOrEqual", .signed = 1, .unsigned = 0, .cmp = true },
        .{ .m = "GreaterThan", .signed = 0, .unsigned = 1, .cmp = true },
        .{ .m = "GreaterThanOrEqual", .signed = 0, .unsigned = 1, .cmp = true },
    };
    for (cases) |case| for ([_]bool{ true, false }) |signed| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const t = if (signed) "SystemInt32" else "SystemUInt32";
        const rhs = if (case.shift) i32_type else t;
        const ret = if (case.cmp) "SystemBoolean" else t;
        var buf: [128]u8 = undefined;
        const sig = try std.fmt.bufPrint(&buf, "{s}.__op_{s}__{s}_{s}__{s}", .{ t, case.m, t, rhs, ret });
        const x = try a.declare(.{ .name = "__c_x", .type_name = t, .init = if (signed) .{ .int32 = @bitCast(@as(u32, 0x80000003)) } else .{ .uint32 = 0x80000003 } });
        const y = try a.declare(.{ .name = "__c_y", .type_name = rhs, .init = if (signed or case.shift) .{ .int32 = 33 } else .{ .uint32 = 33 } });
        const tmp = try slot(&a, "__f_T0__", t);
        // The preferred generated name may already belong to a host field.
        _ = try a.declare(.{ .name = "__c_i32_6", .is_export = true, .type_name = i32_type, .init = .{ .int32 = 90 } });
        const result = try slot(&a, "result", ret);
        try a.exportHere("Go");
        try a.copy(x, tmp);
        try a.call(sig, &.{ tmp, y, result });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(0, calls(&a, sig));
        try execute(&a, "result", @bitCast(if (signed) case.signed else case.unsigned));
    };
}

test "address reassociation wraps and rejects a modified base" {
    for ([_]bool{ false, true }) |mutate| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const x = try integer(&a, "input", 19);
        const hi = try integer(&a, "__c_hi", std.math.maxInt(i32));
        const neg = try integer(&a, "__c_neg", -std.math.maxInt(i32));
        const t = try slot(&a, "__f_T0__", i32_type);
        const result = try slot(&a, "result", i32_type);
        try a.exportHere("Go");
        try a.call(add_i32, &.{ x, hi, t });
        if (mutate) try a.copy(hi, x);
        try a.call(add_i32, &.{ t, neg, result });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, if (mutate) 2 else 0), calls(&a, add_i32));
        try execute(&a, "result", 19);
    }
}

test "a constant checked conversion folds only when its signed source fits" {
    for ([_]i32{ 17, -1 }) |n| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const x = try integer(&a, "__c_x", n);
        const u = try slot(&a, "result", "SystemUInt32");
        try a.exportHere("Go");
        try a.call(guard_u32, &.{ x, u });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, @intFromBool(n < 0)), calls(&a, guard_u32));
        try executeProbe(&a, "result", null, @max(n, 0), n < 0);
    }
}

test "a byte store invalidates exactly the loads it may touch" {
    for ([_]i32{ 3, 4 }) |offset| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const len = try integer(&a, "__c_len", 16);
        const off = try integer(&a, "__c_off", offset);
        const base = try integer(&a, "base", 2);
        const addr = try slot(&a, "__f_T0__", i32_type);
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const val = try slot(&a, "byte", "SystemByte");
        const before = try slot(&a, "before", i32_type);
        const after = try slot(&a, "after", i32_type);
        try a.exportHere("Go");
        try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ len, val });
        try a.call(byte_ctor, &.{ len, mem });
        try a.call(load32, &.{ mem, base, before });
        try a.call(add_i32, &.{ base, off, addr });
        try a.call(byte_set, &.{ mem, addr, val });
        try a.call(load32, &.{ mem, base, after });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, if (offset == 3) 2 else 1), calls(&a, load32));
        try execute(&a, "after", if (offset == 3) 0x10000000 else 0);
    }
    const edge = Addr{ .off = std.math.maxInt(i32) };
    try testing.expect(edge.disjoint(8, .{ .off = 1 }, 4));
    try testing.expect(!edge.disjoint(8, .{ .off = -1 }, 4));
    try testing.expect(!Addr.disjoint(.{ .base = 1, .off = -1_000_000 }, 4, .{ .base = 1 }, 4));
}

test "a full-width staged store forwards only an unchanged value of the same type" {
    for ([_]u32{ 2, 4 }) |width| for ([_]bool{ false, true }) |overwrite| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const w = try integer(&a, "__c_width", @intCast(width));
        const four = try integer(&a, "__c_four", 4);
        const one = try integer(&a, "__c_one", 1);
        const zero = try integer(&a, "__c_zero", 0);
        const v = try integer(&a, "input", 0x12345678);
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const scratch = try slot(&a, "__st_i32", "SystemInt32Array");
        const result = try slot(&a, "result", i32_type);
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ four, mem });
        try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, scratch });
        try a.call(set_i32, &.{ scratch, zero, v });
        try a.call(copy_bytes, &.{ scratch, zero, mem, zero, w });
        if (overwrite) try a.copy(one, v);
        try a.call(load32, &.{ mem, zero, result });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, @intFromBool(width != 4 or overwrite)), calls(&a, load32));
        try execute(&a, "result", if (width == 4) 0x12345678 else 0x5678);
    };
}

test "overwritten staged stores preserve the first write on an intervening fault" {
    for ([_]bool{ false, true }) |trap| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const scratch = try slot(&a, "__st_i32", "SystemInt32Array");
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const len = try integer(&a, "__c_four", 4);
        const bad = try integer(&a, "__c_bad", -1);
        const guard = try slot(&a, "__f_T0__", "SystemUInt32");
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ len, mem });
        try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, scratch });
        try a.call(set_i32, &.{ scratch, zero, one });
        try a.call(copy_bytes, &.{ scratch, zero, mem, zero, len });
        if (trap) try a.call(guard_u32, &.{ bad, guard });
        try a.call(set_i32, &.{ scratch, zero, len });
        try a.call(copy_bytes, &.{ scratch, zero, mem, zero, len });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, if (trap) 2 else 1), calls(&a, copy_bytes));
        try testing.expectEqual(@as(u32, if (trap) 2 else 1), calls(&a, set_i32));
        try executeProbe(&a, "__G__memory", 0, if (trap) 1 else 4, trap);
    }
}

test "ascending and descending clears, pool copies and disjoint memory copies coalesce" {
    const Operation = enum { clear, pool, mem };
    for ([_]Operation{ .clear, .pool, .mem }) |op| for ([_]bool{ false, true }) |descending| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const zero = try integer(&a, "__c_zero", 0);
        const four = try integer(&a, "__c_four", 4);
        const eight = try integer(&a, "__c_eight", 8);
        const twelve = try integer(&a, "__c_twelve", 12);
        const len = try integer(&a, "__c_len", 16);
        const base = try integer(&a, "base", 0);
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const pool = try slot(&a, "__kpool", "SystemByteArray");
        const b64 = try a.declare(.{ .name = "__kpool_b64", .type_name = "SystemString", .init = .{ .string = "AAAAAAAAAAADAAAABAAAAA==" } });
        const s1 = try slot(&a, "__f_T0__", i32_type);
        const d0 = try slot(&a, "__f_T1__", i32_type);
        const d1 = try slot(&a, "__f_T2__", i32_type);
        const probe = try slot(&a, "probe", i32_type);
        const byte = try slot(&a, "val", "SystemByte");
        try a.exportHere("Go");
        try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ four, byte });
        try a.call(byte_ctor, &.{ len, mem });
        if (op == .pool) try a.call("SystemConvert.__FromBase64String__SystemString__SystemByteArray", &.{ b64, pool });
        try a.call(byte_set, &.{ mem, if (op == .clear) eight else zero, byte });
        try a.call(byte_set, &.{ mem, if (op == .clear) twelve else four, byte });
        try a.call(add_i32, &.{ base, four, s1 });
        try a.call(add_i32, &.{ base, eight, d0 });
        try a.call(add_i32, &.{ base, twelve, d1 });
        // Successful reads establish bounds even for a dynamic base.
        try a.call(load32, &.{ mem, base, probe });
        try a.call(load32, &.{ mem, d1, probe });
        for (0..2) |i| {
            const high = (i != 0) != descending;
            const dst = if (high) d1 else d0;
            switch (op) {
                .clear => try a.call(clear_bytes, &.{ mem, dst, four }),
                .pool => try a.call(copy_bytes, &.{ pool, if (high) twelve else eight, mem, dst, four }),
                .mem => try a.call(copy_bytes, &.{ mem, if (high) s1 else base, mem, dst, four }),
            }
        }
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(1, calls(&a, if (op == .clear) clear_bytes else copy_bytes));
        try executeProbe(&a, "__G__memory", 8, switch (op) {
            .clear => 0,
            .pool => 3,
            .mem => 4,
        }, false);
        try executeProbe(&a, "__G__memory", 12, if (op == .clear) 0 else 4, false);
    };
}

test "overlap keeps sequential propagation and a later range fault keeps earlier writes" {
    for ([_]bool{ false, true }) |trap| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const two = try integer(&a, "__c_two", 2);
        const len = try integer(&a, "__c_len", if (trap) 2 else 3);
        const byte = try slot(&a, "value", "SystemByte");
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        try a.exportHere("Go");
        try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ one, byte });
        try a.call(byte_ctor, &.{ len, mem });
        try a.call(byte_set, &.{ mem, zero, byte });
        try a.call(copy_bytes, &.{ mem, zero, mem, one, one });
        try a.call(copy_bytes, &.{ mem, one, mem, two, one });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(2, calls(&a, copy_bytes));
        try executeProbe(&a, "__G__memory", if (trap) 1 else 2, 1, trap);
    }
}

test "array clear retains a successful prefix before a later out-of-bounds clear" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const zero = try integer(&a, "__c_zero", 0);
    const one = try integer(&a, "__c_one", 1);
    const len = try integer(&a, "dynamicLength", 1);
    const byte = try slot(&a, "value", "SystemByte");
    const mem = try slot(&a, "__G__memory", "SystemByteArray");
    try a.exportHere("Go");
    try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ one, byte });
    try a.call(byte_ctor, &.{ len, mem });
    try a.call(byte_set, &.{ mem, zero, byte });
    try a.call(clear_bytes, &.{ mem, zero, one });
    try a.call(clear_bytes, &.{ mem, one, one });
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(2, calls(&a, clear_bytes));
    try executeProbe(&a, "__G__memory", 0, 0, true);
}

test "dominated GVN, guards and loads meet at diamonds and reject a sibling write" {
    for ([_]i32{ -1, 0, 4 }) |offset| {
        const mutate = offset >= 0;
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const x = try integer(&a, "input", 3);
        const one = try integer(&a, "__c_one", 1);
        const four = try integer(&a, "__c_four", 4);
        const eight = try integer(&a, "__c_eight", 8);
        const zero = try integer(&a, "__c_zero", 0);
        const cond = try slot(&a, "condition", "SystemBoolean"); // false at event entry
        const u = try slot(&a, "guard", "SystemUInt32");
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const first = try slot(&a, "first", i32_type);
        const result = try slot(&a, "result", i32_type);
        const loaded = try slot(&a, "loaded", i32_type);
        const alt = try a.newLabel();
        const join = try a.newLabel();
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ eight, mem });
        try a.call(load32, &.{ mem, zero, loaded });
        try a.call(guard_u32, &.{ x, u });
        try a.call(add_i32, &.{ x, four, first });
        try a.jumpIfFalse(cond, alt);
        try a.call(add_i32, &.{ four, x, result });
        try a.jump(join);
        a.bind(alt);
        try a.call(guard_u32, &.{ x, u });
        if (mutate) {
            try a.copy(one, x);
            try a.call(clear_bytes, &.{ mem, if (offset == 0) zero else four, one });
        } else try a.copy(x, result);
        a.bind(join);
        try a.call(guard_u32, &.{ x, u });
        try a.call(add_i32, &.{ x, four, result });
        try a.call(load32, &.{ mem, zero, loaded });
        try a.jump(none);
        try a.optimize();
        const expected: u32 = if (mutate) 2 else 1;
        try testing.expectEqual(expected, calls(&a, guard_u32));
        try testing.expectEqual(expected, calls(&a, add_i32));
        try testing.expectEqual(@as(u32, if (offset == 0) 2 else 1), calls(&a, load32));
        try execute(&a, "result", if (mutate) 5 else 7);
    }
}

test "an operand written on the back edge invalidates header values" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const x = try integer(&a, "counter", 0);
    const one = try integer(&a, "__c_one", 1);
    const two = try integer(&a, "__c_two", 2);
    const prev = try slot(&a, "previous", i32_type);
    const result = try slot(&a, "result", i32_type);
    const cond = try slot(&a, "condition", "SystemBoolean");
    const head = try a.newLabel();
    const end = try a.newLabel();
    try a.exportHere("Go");
    try a.call(add_i32, &.{ x, one, prev });
    a.bind(head);
    try a.call(add_i32, &.{ x, one, result });
    try a.copy(result, x);
    try a.call("SystemInt32.__op_LessThan__SystemInt32_SystemInt32__SystemBoolean", &.{ x, two, cond });
    try a.jumpIfFalse(cond, end);
    try a.jump(head);
    a.bind(end);
    try a.jump(none);
    try a.optimize();
    try execute(&a, "result", 2);
}

test "identities and absorbing integer operands preserve a mutable host input" {
    const cases = [_]struct { m: []const u8, k: i32, result: i32, same_input: bool = false }{
        .{ .m = "Addition", .k = 0, .result = 17 },                       .{ .m = "Subtraction", .k = 0, .result = 17 },
        .{ .m = "Multiplication", .k = 1, .result = 17 },                 .{ .m = "LogicalOr", .k = 0, .result = 17 },
        .{ .m = "LogicalXor", .k = 0, .result = 17 },                     .{ .m = "LogicalAnd", .k = -1, .result = 17 },
        .{ .m = "LeftShift", .k = 0, .result = 17 },                      .{ .m = "RightShift", .k = 0, .result = 17 },
        .{ .m = "Multiplication", .k = 0, .result = 0 },                  .{ .m = "LogicalAnd", .k = 0, .result = 0 },
        .{ .m = "Subtraction", .k = 0, .result = 0, .same_input = true }, .{ .m = "LogicalXor", .k = 0, .result = 0, .same_input = true },
        .{ .m = "LogicalOr", .k = -1, .result = -1 },
    };
    for (cases) |case| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        var buf: [100]u8 = undefined;
        const sig = try std.fmt.bufPrint(&buf, "SystemInt32.__op_{s}__SystemInt32_SystemInt32__SystemInt32", .{case.m});
        const x = try integer(&a, "x", 17);
        const k = try integer(&a, "__c_operand", case.k);
        const result = try slot(&a, "result", i32_type);
        try a.exportHere("Go");
        try a.call(sig, &.{ x, if (case.same_input) x else k, result });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(0, calls(&a, sig));
        try execute(&a, "result", case.result);
    }
}

test "store forwarding respects the slot type for every full-width staging buffer" {
    for ([_][]const u8{ "Int32", "UInt32", "Single", "Int64", "UInt64", "Double" }, 0..) |name, i| {
        var names = std.heap.ArenaAllocator.init(testing.allocator);
        defer names.deinit();
        const strings = names.allocator();
        const t = try std.fmt.allocPrint(strings, "System{s}", .{name});
        const array_t = try std.fmt.allocPrint(strings, "{s}Array", .{t});
        const set = try std.fmt.allocPrint(strings, "{s}.__Set__SystemInt32_{s}__SystemVoid", .{ array_t, t });
        const ctor = try std.fmt.allocPrint(strings, "{s}.__ctor__SystemInt32__{s}", .{ array_t, array_t });
        const load = try std.fmt.allocPrint(strings, "SystemBitConverter.__To{s}__SystemByteArray_SystemInt32__{s}", .{ name, t });
        const equal = try std.fmt.allocPrint(strings, "{s}.__op_Equality__{s}_{s}__SystemBoolean", .{ t, t, t });
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const tmp = try slot(&a, "__st_buffer", array_t);
        const byte = try slot(&a, "b", "SystemByte");
        const value = try slot(&a, "stored", t);
        const out = try slot(&a, "loaded", t);
        const ok = try slot(&a, "result", "SystemBoolean");
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const w = try integer(&a, "__c_width", if (i < 3) 4 else 8);
        const len = try integer(&a, "__c_len", 16);
        try a.exportHere("Go");
        try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ one, byte });
        try a.call(byte_ctor, &.{ len, mem });
        try a.call(ctor, &.{ one, tmp });
        try a.call(byte_set, &.{ mem, zero, byte });
        try a.call(load, &.{ mem, zero, value });
        try a.call(set, &.{ tmp, zero, value });
        try a.call(copy_bytes, &.{ tmp, zero, mem, w, w });
        try a.call(load, &.{ mem, w, out });
        try a.call(equal, &.{ value, out, ok });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(1, calls(&a, load));
        try execute(&a, "result", 1);
    }
}

test "a later overwrite cannot defer the first fault past an observable heap write" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const mem = try slot(&a, "__G__memory", "SystemByteArray");
    const byte = try slot(&a, "b", "SystemByte");
    const zero = try integer(&a, "__c_zero", 0);
    const one = try integer(&a, "__c_one", 1);
    const flag = try integer(&a, "flag", 0);
    try a.exportHere("Go");
    try a.call(byte_ctor, &.{ zero, mem });
    try a.call(byte_set, &.{ mem, zero, byte });
    try a.call(byte_set, &.{ mem, zero, byte });
    try a.copy(one, flag);
    try a.call(byte_set, &.{ mem, zero, byte });
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(2, calls(&a, byte_set));
    try executeProbe(&a, "flag", null, 0, true);
}

test "byte reads forward, while equal-width loads of another primitive execute" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const mem = try slot(&a, "__G__memory", "SystemByteArray");
    const scratch = try slot(&a, "__st_i32", "SystemInt32Array");
    const byte = try slot(&a, "byte", "SystemByte");
    const loaded = try slot(&a, "loaded", "SystemByte");
    const floating = try slot(&a, "float", "SystemSingle");
    const result = try slot(&a, "result", i32_type);
    const zero = try integer(&a, "__c_zero", 0);
    const one = try integer(&a, "__c_one", 1);
    const four = try integer(&a, "__c_four", 4);
    const six = try integer(&a, "__c_six", 6);
    const word = try integer(&a, "__c_word", 0x3f800000);
    const load_float = "SystemBitConverter.__ToSingle__SystemByteArray_SystemInt32__SystemSingle";
    try a.exportHere("Go");
    try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ six, byte });
    try a.call(byte_ctor, &.{ four, mem });
    try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, scratch });
    try a.call(byte_set, &.{ mem, zero, byte });
    try a.call(byte_get, &.{ mem, zero, loaded });
    try a.call("SystemConvert.__ToInt32__SystemByte__SystemInt32", &.{ loaded, result });
    try a.call(set_i32, &.{ scratch, zero, word });
    try a.call(copy_bytes, &.{ scratch, zero, mem, zero, four });
    try a.call(load_float, &.{ mem, zero, floating });
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(0, calls(&a, byte_get));
    try testing.expectEqual(1, calls(&a, load_float));
    try execute(&a, "result", 6);
}

test "adding zero still checks a dynamically typed operand before an observable write" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const str = try a.declare(.{ .name = "text", .type_name = "SystemString", .init = .{ .string = "hello" } });
    const box = try slot(&a, "boxed", "SystemObject");
    const zero = try integer(&a, "__c_zero", 0);
    const tmp = try slot(&a, "__f_T0__", i32_type);
    const flag = try integer(&a, "flag", 7);
    try a.exportHere("Go");
    try a.copy(str, box);
    try a.call(add_i32, &.{ box, zero, tmp });
    try a.copy(zero, flag);
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(1, calls(&a, add_i32));
    try executeProbe(&a, "flag", null, 7, true);
}
