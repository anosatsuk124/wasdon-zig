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
    groups: std.ArrayList(Group) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    label_block: []u32,
    infos: []Info,
    visible: []bool,
    unstable: []bool,
    reflects_heap: bool = false,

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
        if (info.effect == .get or info.effect == .set) {
            const receiver = p.operands(g)[0].arg;
            if (p.unstable[receiver] or !same(p.a.vars.items[receiver].type_name, info.types[0])) return .unknown;
        }
        if (info.effect == .pure) {
            for (p.operands(g), 0..) |arg, i| {
                if (p.unstable[arg.arg] or !same(p.a.vars.items[arg.arg].type_name, info.types[i])) return .unknown;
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

const Value = struct { sym: Sym = 0, at: u32 = 0 };
const Key = struct { id: u32, a: Sym, b: Sym };
const Forward = struct {
    p: *Pass,
    writes: []u32,
    aliases: []Value,
    values: std.AutoHashMapUnmanaged(Key, Value) = .empty,
    epoch: u32 = 0,
    memory: std.EnumArray(effects.Family, u32) = .initFill(0),

    fn read(f: *Forward, s: Sym) Sym {
        const v = f.aliases[s];
        return if (v.at > f.epoch and f.writes[v.sym] < v.at and f.writes[s] == v.at) v.sym else s;
    }

    fn copy(f: *Forward, g: *Group, src: Sym, dst: Sym, at: u32) void {
        if (src == dst) {
            g.deleted = true;
            return;
        }
        g.count = 2;
        g.ins = .{ .op = .copy };
        const args = f.p.operands(g.*);
        args[0].arg = src;
        args[1].arg = dst;
        f.writes[dst] = at;
        if (f.p.typeEqual(src, dst)) f.aliases[dst] = .{ .sym = src, .at = at };
    }

    fn invalidateArray(f: *Forward, family: effects.Family, at: u32) void {
        if (family == .unknown) f.memory = .initFill(at) else f.memory.set(family, at);
    }

    fn run(p: *Pass) !void {
        var f: Forward = .{ .p = p, .writes = try filled(p.mem, u32, p.visible.len, 0), .aliases = try filled(p.mem, Value, p.visible.len, .{}) };
        defer f.values.deinit(p.a.gpa);
        for (p.blocks.items) |block| {
            if (!block.reachable) continue;
            f.epoch = block.lo;
            // Bound the clearing cost by the block that populated the table.
            if (f.values.capacity() > 512) {
                f.values.deinit(p.a.gpa);
                f.values = .empty;
            } else f.values.clearRetainingCapacity();
            for (block.lo..block.hi) |i| {
                const g = &p.groups.items[i];
                if (g.deleted) continue;
                const at: u32 = @intCast(i + 1);
                if (g.ins.op != .extern_ and p.barrier(g.*)) {
                    f.epoch = at;
                    continue;
                }
                const args = p.operands(g.*);
                const masks = p.masks(g.*);
                for (args, 0..) |*arg, j| if ((masks.read & ~masks.write) & effects.bit(j) != 0) {
                    arg.arg = f.read(arg.arg);
                };
                if (g.ins.op == .extern_ and p.effect(g.*) == .unknown) {
                    f.epoch = at;
                    continue;
                }
                if (g.ins.op == .jump_indirect) g.ins.arg = f.read(g.ins.arg);
                if (g.ins.op == .copy) {
                    f.copy(g, args[0].arg, args[1].arg, at);
                    continue;
                }
                if (g.ins.op != .extern_) continue;
                const info = &p.infos[g.ins.arg];
                const e = info.effect;
                if (e == .div_rem) {
                    // The quotient and the ref remainder are independent
                    // writes. Preserve the call even when both results die.
                    var mask = masks.write;
                    while (mask != 0) f.writes[args[take(&mask)].arg] = at;
                    continue;
                }
                if (e == .write_array or e == .block_copy) {
                    const dst = args[if (e == .write_array) @as(usize, 0) else 2].arg;
                    f.invalidateArray(if (p.unstable[dst]) .unknown else effects.Family.of(p.a.vars.items[dst].type_name), at);
                    continue;
                }
                const array = e == .read or e == .get or e == .set;
                const id: u32 = if (e == .get or e == .set) @as(u32, @intCast(p.infos.len)) + @intFromEnum(info.family) else g.ins.arg;
                const result = args[args.len - 1].arg;
                var key: Key = .{ .id = id, .a = args[0].arg, .b = if (args.len == 3) args[1].arg else none };
                if (info.commutes and key.b < key.a) std.mem.swap(Sym, &key.a, &key.b);
                const entry = try f.values.getOrPut(p.a.gpa, key);
                const cached: Value = if (entry.found_existing) entry.value_ptr.* else .{};
                if (entry.found_existing and cached.at > f.epoch and
                    f.writes[key.a] < cached.at and (key.b == none or f.writes[key.b] < cached.at) and
                    f.writes[cached.sym] <= cached.at and (!array or f.memory.get(info.family) <= cached.at))
                {
                    if (e == .set) {
                        if (cached.sym == result and std.mem.startsWith(u8, p.a.vars.items[key.a].name, "__st_")) {
                            g.deleted = true;
                            continue;
                        }
                    } else if (p.typeEqual(cached.sym, result)) {
                        f.copy(g, cached.sym, result, at);
                        continue;
                    }
                }
                entry.value_ptr.* = .{ .sym = result, .at = at };
                if (e == .set) f.invalidateArray(info.family, at) else f.writes[result] = at;
            }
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

    var infos: std.ArrayList(Info) = .empty;
    var i: usize = 0;
    while (i < a.externs.items.len) : (i += 1) {
        const info = Info.init(a.externs.items[i]);
        try infos.append(mem, info);
        if (info.inverse) |inv| _ = try a.internExtern(inv);
    }
    const visible = try mem.alloc(bool, a.vars.items.len);
    for (a.vars.items, visible) |v, *flag| flag.* = !private(v);
    var p: Pass = .{ .a = a, .mem = mem, .visible = visible, .label_block = try mem.alloc(u32, a.labels.items.len), .unstable = try filled(mem, bool, visible.len, false), .infos = infos.items };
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
    try p.thread(true);
    try p.reach();
    for (0..2) |iteration| {
        // Reclaim dataflow tables between rounds, including on large programs.
        var round = std.heap.ArenaAllocator.init(a.gpa);
        defer round.deinit();
        p.mem = round.allocator();
        // Fuse producers with their original destinations before forwarding
        // reads of a local to the temporary from which it was initialized.
        if (iteration == 0) try Backwards.run(&p);
        try Forward.run(&p);
        try Backwards.run(&p);
        // The last layout pass may bypass a transfer once no later
        // liveness analysis needs its shared-pool lifetime boundary.
        try p.thread(iteration == 0);
        try p.reach();
        p.mem = mem;
    }
    const written = try filled(mem, bool, visible.len, false);
    for (p.groups.items) |g| {
        if (g.deleted) continue;
        var mask = p.masks(g).write;
        const args = p.operands(g);
        while (mask != 0) written[args[take(&mask)].arg] = true;
    }
    try emit(&p);
    try compactVars(&p, written);
    try a.owned_tables.appendSlice(a.gpa, staged.owned_tables.items);
    staged.owned_tables.clearRetainingCapacity();
    a.code.shrinkRetainingCapacity(staged.code.items.len);
    a.vars.shrinkRetainingCapacity(staged.vars.items.len);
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
    try testing.expect(try vm.runEvent("Go"));
    try testing.expectEqual(want, vm.getVar(field).?.int32);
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
    // Allocation is an opaque barrier. The alias still points at the same array.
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
