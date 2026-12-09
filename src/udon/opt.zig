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

pub const Options = struct {
    offset_comparisons: bool = true,
    merge_copies: bool = true,
    merge_wrap_masks: bool = true,
    masked_negation: bool = true,
    scalable_liveness: bool = true,
    guard_elimination: bool = true,
    load_skipping_store_packing: bool = true,
    relative_aligned_swaps: bool = true,
    value_folding: bool = true,
};

const Group = struct {
    first: u32,
    ins: Instr,
    count: u8,
    deleted: bool = false,
    safe_guard: bool = false,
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
    options: Options,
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
    and64: u32 = none,
    mul32: [2]u32 = @splat(none),
    wide: u32 = none,
    load_word: u32 = none,
    set_word: u32 = none,
    memory: Sym = none,
    memory_min: u32 = 0,
    init_block: u32 = none,
    stages: []u32 = &.{},
    stage_exposed: []bool = &.{},
    exposed: []bool = &.{},
    advanced_memory: bool = false,
    slot_zeros: []const u6 = &.{},
    swap_word: Sym = none,
    saved_address: Sym = none,
    mask_slots: std.AutoHashMapUnmanaged(Sym, void) = .empty,
    masks64: std.AutoArrayHashMapUnmanaged(Sym, Sym) = .empty,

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

    fn constI32(p: *const Pass, s: Sym) ?i32 {
        if (!p.stable(s) or (s < p.immutable.len and !p.immutable[s])) return null;
        const v = p.a.vars.items[s];
        return if (v.init == .int32 and same(v.type_name, i32_type)) v.init.int32 else null;
    }

    fn growFlags(p: *Pass) !void {
        if (p.visible.len == p.a.vars.items.len) return;
        const flags = try filled(p.program_mem, bool, p.a.vars.items.len, true);
        @memcpy(flags[0..p.visible.len], p.visible);
        p.visible = flags;
    }

    fn mask64(p: *Pass, value: Sym) !Sym {
        const entry = try p.masks64.getOrPut(p.program_mem, value);
        if (!entry.found_existing) {
            const s: Sym = @intCast(p.a.vars.items.len);
            try p.a.vars.append(p.program_mem, .{ .name = "", .type_name = "SystemInt64" });
            entry.value_ptr.* = s;
            try p.mask_slots.put(p.program_mem, s, {});
        }
        return entry.value_ptr.*;
    }

    fn deadAfter(p: *const Pass, s: Sym, start: u32, end: u32) bool {
        if (p.visible[s]) return false;
        const exposed = s >= p.exposed.len or p.exposed[s];
        for (p.groups.items[start..@min(end, start +| 96)]) |g| {
            if (g.deleted) continue;
            const args = p.operands(g);
            var rw = p.masks(g);
            while (rw.read != 0) if (args[take(&rw.read)].arg == s) return false;
            if (g.ins.op == .jump_indirect and g.ins.arg == s) return false;
            if (exposed and p.barrier(g)) return false;
            while (rw.write != 0) if (args[take(&rw.write)].arg == s) return true;
        }
        return end - start <= 96 and !exposed;
    }

    // All exported entries in lowered code test the same initially false
    // flag. Each slow path sets a return address and jumps to the same
    // initialization block, which owns the flag's only assignment.
    fn commonInit(p: *const Pass) ?u32 {
        const flag = p.a.find("__inited") orelse return null;
        const ra = p.a.find("__init_RA") orelse return null;
        const v = p.a.vars.items[flag];
        if (v.is_export or v.sync != null or v.init != .null_ or !same(v.type_name, "SystemBoolean")) return null;
        var init: ?u32 = null;
        for (p.a.labels.items, p.label_block) |l, entry| {
            if (l.export_name.len == 0) continue;
            if (entry >= p.blocks.items.len) return null;
            const branch = p.groups.items[p.blocks.items[entry].lo];
            if (branch.ins.op != .jump_if_false or p.operands(branch)[0].arg != flag or branch.ins.arg == none) return null;
            const target = p.label_block[branch.ins.arg];
            if (target >= p.blocks.items.len) return null;
            const stub = p.blocks.items[target];
            if (stub.hi - stub.lo != 2) return null;
            const save = p.groups.items[stub.lo];
            const jump = p.groups.items[stub.lo + 1];
            if (save.ins.op != .copy or save.count != 2 or p.operands(save)[1].arg != ra or
                jump.ins.op != .jump or jump.count != 0 or jump.ins.arg == none) return null;
            const dest = p.label_block[jump.ins.arg];
            if (dest >= p.blocks.items.len or (init != null and init.? != dest)) return null;
            init = dest;
        }
        const b = p.blocks.items[init orelse return null];
        var found = false;
        for (p.groups.items, 0..) |g, i| {
            var w = p.masks(g).write;
            while (w != 0) {
                if (p.operands(g)[take(&w)].arg != flag) continue;
                if (found or i < b.lo or i >= b.hi) return null;
                found = true;
            }
        }
        return if (found) init else null;
    }

    // A pooled Int64 has two possible values: its zero default and the
    // eight bytes read by its sole writer. Both can prove a mask small.
    fn pooledMasks(p: *Pass) !void {
        if (p.reflects_heap) return;
        const pool = p.a.find("__kpool") orelse return;
        const pv = p.a.vars.items[pool];
        if (pv.is_export or pv.sync != null or !p.stable(pool) or !same(pv.type_name, "SystemByteArray")) return;
        var encoded: ?[]const u8 = null;
        const writes = try filled(p.mem, u8, p.visible.len, 0);
        var loads: std.ArrayList(Group) = .empty;
        for (p.groups.items) |g| {
            var w = p.masks(g).write;
            const args = p.operands(g);
            while (w != 0) writes[args[take(&w)].arg] +|= 1;
            for (args, 0..) |arg, j| if (arg.arg == pool) {
                if (g.ins.op != .extern_) return;
                const info = p.operationInfo(g.ins);
                if (j == 1 and info.from_base64 and encoded == null) {
                    const src = args[0].arg;
                    const init = p.a.vars.items[src].init;
                    if (!p.immutable[src] or init != .string) return;
                    encoded = init.string;
                } else if (j == 0 and info.effect == .read) {
                    if (same(info.types[2], "SystemInt64")) try loads.append(p.mem, g);
                } else if (j != 0 or (info.effect != .get and info.effect != .block_copy)) return;
            };
        }
        const data = encoded orelse return;
        const n = std.base64.standard.Decoder.calcSizeForSlice(data) catch return;
        const bytes = try p.mem.alloc(u8, n);
        std.base64.standard.Decoder.decode(bytes, data) catch return;
        for (loads.items) |g| {
            const args = p.operands(g);
            const dst = args[2].arg;
            const v = p.a.vars.items[dst];
            const off = p.constI32(args[1].arg) orelse continue;
            if (writes[dst] != 1 or v.init != .null_ or v.is_export or v.sync != null or !p.stable(dst) or
                !std.mem.startsWith(u8, v.name, "__c_") or off < 0 or @as(u64, @intCast(off)) + 8 > bytes.len) continue;
            if (std.mem.readInt(u64, bytes[@intCast(off)..][0..8], .little) <= std.math.maxInt(i32))
                try p.mask_slots.put(p.program_mem, dst, {});
        }
    }

    fn prepareMemory(p: *Pass) !void {
        if (p.reflects_heap) return;
        p.init_block = p.commonInit() orelse none;
        p.memory = p.a.find("__G__memory") orelse return;
        if (!p.stable(p.memory) or !same(p.a.vars.items[p.memory].type_name, "SystemByteArray")) return;
        // Prove that only the first element of each private array is
        // observable. Bit reinterpretations also write and read that element.
        p.stages = try filled(p.mem, u32, p.visible.len, none);
        const names = [_][]const u8{ "__st_i32", "__st_u32", "__st_i64", "__st_u64", "__st_f32", "__st_f64" };
        var allowed = try filled(p.mem, bool, p.visible.len, false);
        p.stage_exposed = try filled(p.mem, bool, p.visible.len, false);
        var pending = try filled(p.mem, u32, p.visible.len, none);
        for (names) |name| {
            const s = p.a.find(name) orelse continue;
            const v = p.a.vars.items[s];
            allowed[s] = !v.is_export and v.sync == null and p.stable(s);
        }
        const unknown: Info = .{};
        var memory_writes: usize = 0;
        for (p.blocks.items, 0..) |b, bi| {
            for (p.groups.items[b.lo..b.hi], b.lo..) |g, i| {
                const args = p.operands(g);
                const info = if (g.ins.op == .extern_) p.operationInfo(g.ins) else &unknown;
                var writes = p.masks(g).write;
                while (writes != 0) if (args[take(&writes)].arg == p.memory) {
                    memory_writes += 1;
                    if (bi == p.init_block and info.allocates and args.len == 2) {
                        if (p.constI32(args[0].arg)) |n| p.memory_min = @intCast(@max(0, n));
                    }
                };
                for (args, 0..) |arg, j| {
                    const s = arg.arg;
                    if (!allowed[s]) continue;
                    if (info.allocates and j == 1 and p.constI32(args[0].arg) == 1 and p.stages[s] == none and
                        same(info.types[1], p.a.vars.items[s].type_name))
                    {
                        p.stages[s] = @intCast(i);
                    } else if (info.effect == .set and j == 0 and p.constI32(args[1].arg) == 0 and p.effect(g) == .set) {
                        pending[s] = @intCast(bi);
                    } else if (info.effect == .get and j == 0 and p.constI32(args[1].arg) == 0) {
                        if (pending[s] != bi) p.stage_exposed[s] = true;
                    } else if (info.effect == .block_copy and (j == 0 or j == 2) and p.constI32(args[j + 1].arg) == 0) {
                        const count = p.constI32(args[4].arg) orelse -1;
                        const size = stageSize(p.a.vars.items[s].type_name);
                        if (count < 0 or count > size) allowed[s] = false else if (j == 2 and count == size) {
                            pending[s] = @intCast(bi);
                        } else if (pending[s] != bi) p.stage_exposed[s] = true;
                    } else allowed[s] = false;
                }
            }
        }
        const memory = p.a.vars.items[p.memory];
        if (memory_writes != 1 or memory.is_export or memory.sync != null) p.memory_min = 0;
        for (allowed, p.stages) |ok, *ctor| if (!ok) {
            ctor.* = none;
        };
        for (p.stages) |ctor| if (ctor != none) {
            p.saved_address = try p.scratchI32();
            break;
        };
        if (p.a.find("__st_i32")) |s| {
            if (p.stages[s] != none and p.load_word != none and p.set_word != none and same(p.a.vars.items[s].type_name, "SystemInt32Array"))
                p.swap_word = try p.scratchI32();
        }
    }

    fn scratchI32(p: *Pass) !Sym {
        const s: Sym = @intCast(p.a.vars.items.len);
        try p.a.vars.append(p.program_mem, .{ .name = "", .type_name = i32_type, .call_scratch = true });
        try p.growFlags();
        p.visible[s] = false;
        return s;
    }

    fn stageSize(t: []const u8) u8 {
        return switch (effects.Family.of(t)) {
            .i32_, .u32_, .f32_ => 4,
            .i64_, .u64_, .f64_ => 8,
            else => 0,
        };
    }

    fn stageDeadAfter(p: *const Pass, s: Sym, start: u32, end: u32) bool {
        // Every permitted read addresses element zero. A full overwrite
        // makes changes to the previous contents unobservable.
        for (p.groups.items[start..@min(end, start +| 96)]) |g| {
            if (g.deleted or g.ins.op != .extern_) continue;
            const args = p.operands(g);
            const e = p.operationInfo(g.ins).effect;
            if (e == .set and args[0].arg == s and p.constI32(args[1].arg) == 0) return true;
            if ((e == .get or e == .block_copy) and args[0].arg == s) return false;
            if (e == .block_copy and args[2].arg == s and p.constI32(args[4].arg) == stageSize(p.a.vars.items[s].type_name)) return true;
            if (p.barrier(g) and p.stage_exposed[s]) return false;
        }
        return end - start <= 96 and !p.stage_exposed[s];
    }

    fn stable(p: *const Pass, s: Sym) bool {
        return s >= p.unstable.len or !p.unstable[s];
    }

    fn operands(p: *const Pass, g: Group) []Instr {
        return p.a.code.items[g.first..][0..g.count];
    }

    fn replaceCall(p: *Pass, i: u32, id: u32, args: []const Sym) !void {
        const g = &p.groups.items[i];
        if (args.len > g.count) {
            g.first = @intCast(p.a.code.items.len);
            _ = try p.a.code.addManyAsSlice(p.program_mem, args.len);
        }
        g.count = @intCast(args.len);
        g.ins = .{ .op = .extern_, .arg = id };
        g.deleted = false;
        for (p.operands(g.*), args) |*ins, s| ins.* = .{ .op = .push, .arg = s };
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

    /// Imported calls retain their catalogued operand types and directions,
    /// but even a primitive signature denotes an observable host operation.
    fn operationInfo(p: *const Pass, ins: Instr) *const Info {
        return if (ins.call_origin == .host_import) &.{} else &p.infos[ins.arg];
    }

    fn effect(p: *const Pass, g: Group) effects.Effect {
        const info = p.operationInfo(g.ins);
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
            redirect[l] = if (p.a.labels.items[l].preserve_address) @intCast(l) else target;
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
        if (p.a.zero_entry) |l| try p.markLabel(&queue, l);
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

const Residue = struct { base: u64, offset: u2 = 0 };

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
    zeros: u6 = 0,
    nonnegative: bool = false,
    checked_nonnegative: u32 = 0,
    residue: ?Residue = null,
    fits_i32: bool = false,
    one_bit: bool = false,
    conversion: ?effects.Conversion = null,
    source: Sym = none,
    source_at: u32 = 0,
    // For a saved copy of the previous version of an incremented slot.
    previous: ?u64 = null,
    increment: i32 = 0,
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
    block_id: u32 = none,
    epoch: u32 = 0,
    wheel: u32 = 0,
    bounds: Scoped(MemValue),
    bound_count: u32 = 0,
    store_bound_count: u32 = 0,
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
        if (v.at > f.epoch and v.alias != none) {
            const base = f.fact(v.alias);
            if (base.at > v.at and base.previous == v.number)
                return .{ .base = v.alias, .off = 0 -% base.increment };
        }
        return .{ .base = s };
    }
    fn zeros(f: *const Forward, s: Sym) u6 {
        if (f.bits(s)) |x| return @ctz(x);
        const v = f.fact(s);
        const global = if (s < f.p.slot_zeros.len) f.p.slot_zeros[s] else 0;
        return @max(global, if (v.at > f.epoch) v.zeros else 0);
    }
    fn residue(f: *const Forward, s: Sym) Residue {
        const v = f.fact(s);
        if (v.at > f.epoch) if (v.residue) |rel| return rel;
        return .{ .base = f.number(s) };
    }

    fn checkedIndex(f: *Forward, index: Sym) !void {
        if (index >= f.slots.items.len or !f.p.stable(index) or
            !same(f.p.a.vars.items[index].type_name, i32_type) or f.nonnegative(index)) return;
        var fact_ = f.fact(index);
        fact_.checked_nonnegative = f.clock;
        try f.write(index, fact_);
    }

    fn nonnegative(f: *const Forward, s: Sym) bool {
        if (f.bits(s)) |x| return x <= std.math.maxInt(i32);
        const v = f.fact(s);
        return v.checked_nonnegative > f.epoch or (v.at > f.epoch and v.nonnegative);
    }
    fn copyFact(f: *Forward, src: Sym, dst: Sym) Fact {
        const address = f.addr(src);
        const typed = f.p.typeEqual(src, dst);
        const orig = f.fact(src);
        var v: Fact = if (typed and orig.at > f.epoch) orig else .{};
        v.at = f.clock;
        v.alias = if (typed) src else none;
        v.number = f.number(src);
        v.address = address;
        v.derived = typed and address.base != none and address.base != dst;
        // A copied reference does not establish a fresh allocation.
        v.allocated = false;
        v.previous = null;
        v.zeros = if (typed) f.zeros(src) else 0;
        if (f.p.slot_zeros.len != 0 and typed and same(f.p.a.vars.items[src].type_name, i32_type))
            v.residue = f.residue(src);
        v.nonnegative = typed and f.nonnegative(src);
        return v;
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
        try f.write(dst, f.copyFact(src, dst));
    }

    fn fold(f: *Forward, g: *Group, info: *const Info, at: u32, end: u32) !bool {
        if (f.p.reflects_heap) return false;
        const args = f.p.operands(g.*);
        const a = args[0].arg;
        if (info.conversion) |conv| {
            const input = f.fact(a);
            if (input.at > f.epoch and input.conversion != null and conv.reverses(input.conversion.?) and
                input.source_at > f.epoch and f.fact(input.source).at < input.source_at)
            {
                try f.copy(g, input.source, args[1].arg);
                return true;
            }
        }
        if (info.bool_to_int) {
            const b = f.boolean(a) orelse return false;
            try f.copy(g, try f.p.literal(@intFromBool(b), .signed), args[1].arg);
            return true;
        }
        if (info.converts_u32) {
            if (f.p.options.guard_elimination and !f.p.visible[args[1].arg] and f.nonnegative(a)) {
                g.safe_guard = true;
                if (f.p.deadAfter(args[1].arg, at + 1, end)) {
                    g.deleted = true;
                    return true;
                }
            }
            const x = f.bits(a) orelse return false;
            if (x > std.math.maxInt(i32)) return false;
            try f.copy(g, try f.p.literal(x, .unsigned), args[1].arg);
            return true;
        }
        if (f.p.options.value_folding and info.reflexive != .none and args.len == 3 and f.number(a) == f.number(args[1].arg)) {
            const dst = args[2].arg;
            switch (info.reflexive) {
                .none => unreachable,
                .true_ => {
                    if (f.p.to_bool == none) return false;
                    g.count = 2;
                    g.ins.arg = f.p.to_bool;
                    args[0].arg = try f.p.literal(1, .signed);
                    args[1].arg = dst;
                    return false;
                },
                .false_ => {
                    try f.copy(g, try f.p.literal(0, .boolean), dst);
                    return true;
                },
                .identity => {
                    try f.copy(g, a, dst);
                    return true;
                },
                .zero => {
                    const kind: @FieldType(Pass.Literal, "kind") = if (same(info.types[2], "SystemUInt32")) .unsigned else .signed;
                    try f.copy(g, try f.p.literal(0, kind), dst);
                    return true;
                },
            }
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
        if (f.p.options.offset_comparisons and (op == .eq_ or op == .ne) and k != null) {
            // Equality is invariant under translation modulo 2^32. The
            // affine fact is usable only while its original base is valid.
            const shifted = f.addr(base);
            if (shifted.base != none and shifted.base != base and shifted.off != 0 and
                f.p.stable(shifted.base) and f.p.typeEqual(shifted.base, base))
            {
                const target = k.? -% @as(u32, @bitCast(shifted.off));
                if (f.p.literals.contains(.{ .bits = target, .kind = kind }) or
                    f.p.a.vars.items[base].call_scratch or f.p.deadAfter(base, at + 1, end))
                {
                    args[0].arg = shifted.base;
                    args[1].arg = try f.p.literal(target, kind);
                }
            }
        }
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

    fn scalarFact(f: *const Forward, id: u32, a: Sym, b: Sym, dst: Sym) Fact {
        var v: Fact = .{ .at = f.clock };
        const info = &f.p.infos[id];
        if (id == f.p.to_bool) {
            if (f.bits(a)) |n| v.boolean = n != 0;
        }
        if (info.conversion) |conv| {
            v.conversion = conv;
            v.source = a;
            v.source_at = f.clock;
            v.fits_i32 = conv == .widen;
            v.nonnegative = conv == .from_byte or conv == .signed;
            if (conv == .widen) v.nonnegative = f.nonnegative(a);
        }
        if (id == f.p.and64 and (f.smallMask64(a) or f.smallMask64(b))) {
            v.fits_i32 = true;
            v.nonnegative = true;
        }
        const op = info.int_op orelse return v;
        if (op.comparison()) return v;
        const x = f.bits(a);
        const y = f.bits(b);
        const za = f.zeros(a);
        const zb = f.zeros(b);
        v.zeros = scalarZeros(op, za, zb, y);
        if (f.p.slot_zeros.len != 0 and (op == .add or op == .sub)) {
            if (zb >= 2 or y != null) {
                v.residue = f.residue(a);
                const off: u2 = @truncate(y orelse 0);
                if (op == .add) v.residue.?.offset +%= off else v.residue.?.offset -%= off;
            } else if (op == .add and (za >= 2 or x != null)) {
                v.residue = f.residue(b);
                v.residue.?.offset +%= @truncate(x orelse 0);
            }
        }
        if (op == .and_) {
            v.nonnegative = f.nonnegative(a) or f.nonnegative(b);
            v.one_bit = x == 1 or y == 1;
        }
        if (op == .add or (op == .sub and y != null)) {
            if (y orelse x) |k| {
                const offset: i32 = @bitCast(if (op == .sub) 0 -% k else k);
                const src = if (y != null) a else b;
                const base = f.addr(src);
                v.address = .{ .base = base.base, .off = base.off +% offset };
                v.derived = base.base != none and base.base != dst;
                if (src == dst) {
                    v.previous = f.number(src);
                    v.increment = offset;
                }
            }
        }
        return v;
    }

    fn smallMask64(f: *const Forward, s: Sym) bool {
        const v = f.fact(s);
        if (v.at > f.epoch and v.fits_i32 and v.nonnegative) return true;
        return f.p.mask_slots.contains(s);
    }

    fn range(f: *const Forward, arr: Sym, index: Sym, width: u32) Range {
        return .{ .arr = arr, .addr = f.addr(index), .width = width, .family = if (f.p.stable(arr)) effects.Family.of(f.p.a.vars.items[arr].type_name) else .unknown };
    }

    fn current(f: *const Forward, r: Range, stamp: u32) bool {
        return stamp > f.epoch and f.fact(r.arr).at < stamp and (r.addr.base == none or f.fact(r.addr.base).at < stamp);
    }

    fn knownBounds(f: *const Forward, r: Range, prior_bulk: ?Access) bool {
        return f.checkBounds(r, prior_bulk, false);
    }

    fn insideInitialMemory(f: *const Forward, r: Range) bool {
        return f.block_id != f.p.init_block and r.arr == f.p.memory and r.addr.base == none and r.addr.off >= 0 and
            @as(i64, r.addr.off) + r.width <= f.p.memory_min;
    }

    fn checkBounds(f: *const Forward, r: Range, prior_bulk: ?Access, include_stores: bool) bool {
        if (r.width == 0 or r.family == .unknown) return false;
        const alloc = f.fact(r.arr);
        if (alloc.allocated and alloc.at > f.epoch and r.addr.base == none and r.addr.off >= 0 and
            @as(i64, r.addr.off) + r.width <= alloc.length) return true;
        var low = r.addr.base == none and r.addr.off >= 0;
        var high = false;
        const n_read = @min(f.bound_count, 16);
        const n = n_read + if (include_stores) @min(f.store_bound_count, 16) else @as(u32, 0);
        for (0..n + @as(usize, if (prior_bulk != null) 2 else 0)) |i| {
            const entry: MemValue = if (i < n_read) f.bounds.items[i] else if (i < n) f.bounds.items[16 + i - n_read] else .{
                .loc = if (i == n) prior_bulk.?.loc else prior_bulk.?.src orelse continue,
                .at = prior_bulk.?.at,
            };
            if (entry.result != none and (!include_stores or f.p.groups.items[entry.result].deleted)) continue;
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
    // A deletable store cannot prove its own replacement safe for DSE.
    fn witness(f: *Forward, r: Range, store_group: u32) !void {
        if (r.width == 0 or (store_group != none and !f.p.advanced_memory)) return;
        const counter = if (store_group == none) &f.bound_count else &f.store_bound_count;
        const i = counter.* % 16 + @as(u32, if (store_group == none) 0 else 16);
        try f.bounds.put(f.p.mem, i, .{ .loc = r, .at = f.clock, .result = store_group });
        counter.* += 1;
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
                try f.witness(loc, none);
                if (f.p.options.guard_elimination and arr == f.p.memory and args[1].arg != result)
                    try f.checkedIndex(args[1].arg);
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
                try f.witness(loc, i);
                if (f.p.options.guard_elimination and arr == f.p.memory)
                    try f.checkedIndex(args[1].arg);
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
                        .i16_, .u16_ => 2,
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
        if (well_typed) {
            if (f.p.options.guard_elimination and is_bulk) {
                if (loc.arr == f.p.memory) try f.checkedIndex(args[di + 1].arg);
                if (e == .block_copy and arr == f.p.memory) try f.checkedIndex(args[1].arg);
            }
            try f.witness(loc, i);
            if (store.src) |src| try f.witness(src, i);
        }
        if (well_typed) if (staged) |v| try f.remember(loc, v);
    }

    fn nextLive(p: *const Pass, start: u32, end: u32) ?u32 {
        for (start..end) |i| if (!p.groups.items[i].deleted) return @intCast(i);
        return null;
    }

    // For a single low bit b, wrapping 0 - b is either zero or all
    // ones. Multiplication selects the same mask in one operation.
    fn simplifyMaskedNegation(f: *Forward, at: u32, end: u32) void {
        const p = f.p;
        const sub = &p.groups.items[at];
        const args = p.operands(sub.*);
        if (p.effect(sub.*) != .pure or f.bits(f.read(args[0].arg)) != 0) return;
        const bit = f.read(args[1].arg);
        const v = f.fact(bit);
        if (v.at <= f.epoch or !v.one_bit) return;
        const dst = args[2].arg;
        if (p.visible[dst]) return;
        const j = nextLive(p, at + 1, end) orelse return;
        const mask = &p.groups.items[j];
        if (mask.ins.op != .extern_ or p.infos[mask.ins.arg].int_op != .and_ or p.effect(mask.*) != .pure) return;
        const operands = p.operands(mask.*);
        const input: usize = if (operands[0].arg == dst) 0 else if (operands[1].arg == dst) 1 else return;
        if (operands[1 - input].arg == dst or
            (!p.typeEqual(bit, operands[input].arg)) or
            (operands[2].arg != dst and !p.deadAfter(dst, j + 1, end))) return;
        const mul = p.mul32[@intFromBool(same(p.a.vars.items[dst].type_name, "SystemUInt32"))];
        if (mul == none) return;
        operands[input].arg = bit;
        mask.ins.arg = mul;
        sub.deleted = true;
    }

    // Match the lowered wrap before copy propagation loses the identity
    // of an in-place shift. All intermediate destinations must be dead.
    fn simplifyWrap(f: *Forward, at: u32, end: u32) !void {
        const p = f.p;
        const left = &p.groups.items[at];
        if (p.reflects_heap or !same(p.a.externs.items[left.ins.arg], shl_i64) or p.effect(left.*) != .pure) return;
        const l = p.operands(left.*);
        const x = f.read(l[0].arg);
        if (f.bits(f.read(l[1].arg)) != 32) return;
        const j = nextLive(p, at + 1, end) orelse return;
        const right = &p.groups.items[j];
        if (right.ins.op != .extern_ or !same(p.a.externs.items[right.ins.arg], shr_i64) or p.effect(right.*) != .pure) return;
        const r = p.operands(right.*);
        if (r[0].arg != l[2].arg or f.bits(f.read(r[1].arg)) != 32) return;
        const k = nextLive(p, j + 1, end) orelse return;
        const narrow = &p.groups.items[k];
        if (narrow.ins.op != .extern_ or p.infos[narrow.ins.arg].conversion != .narrow or p.effect(narrow.*) != .guard) return;
        const n = p.operands(narrow.*);
        if (n[0].arg != r[2].arg or (l[2].arg != r[2].arg and !p.deadAfter(l[2].arg, j + 1, end))) return;
        const v = f.fact(x);
        if ((v.at > f.epoch and v.fits_i32) or p.mask_slots.contains(x)) {
            if (!p.deadAfter(r[2].arg, k + 1, end)) return;
            n[0].arg = x;
            left.deleted = true;
            right.deleted = true;
            return;
        }
        const m = nextLive(p, k + 1, end) orelse return;
        const mask = &p.groups.items[m];
        if (p.and64 == none or p.wide == none or mask.ins.op != .extern_ or p.infos[mask.ins.arg].int_op != .and_ or
            p.effect(mask.*) != .pure or !same(p.infos[mask.ins.arg].types[0], i32_type)) return;
        const args = p.operands(mask.*);
        const other = if (args[0].arg == n[1].arg) args[1].arg else if (args[1].arg == n[1].arg) args[0].arg else return;
        if (other == n[1].arg) return;
        const small = f.read(other);
        const mask_value = p.constI32(small) orelse return;
        if (mask_value < 0 or !p.deadAfter(r[2].arg, k + 1, end) or
            (args[2].arg != n[1].arg and !p.deadAfter(n[1].arg, m + 1, end))) return;
        // A propagated constant slot must still hold the literal at the AND.
        const wide_mask = try p.mask64(small);
        left.ins.arg = p.and64;
        l[0].arg = x;
        l[1].arg = wide_mask;
        l[2].arg = r[2].arg;
        right.deleted = true;
        n[1].arg = args[2].arg;
        mask.deleted = true;
    }

    // Interpret only the scalar instructions between memory operations.
    // Reuse the normal affine facts and roll these speculative writes back
    // before processing the resulting groups in execution order.
    const Lookahead = struct {
        f: *Forward,
        pos: u32,
        end: u32,
        undo: usize,
        clock: u32,
        exposed_write: bool = false,

        fn init(f: *Forward, start: u32, end: u32, window: u32) Lookahead {
            return .{ .f = f, .pos = start, .end = @min(end, start +| window), .undo = f.slots.undo.items.len, .clock = f.clock };
        }
        fn restore(w: *Lookahead) void {
            w.f.slots.restore(w.undo);
            w.f.clock = w.clock;
        }
        fn next(w: *Lookahead, swapping: bool) !?u32 {
            const f = w.f;
            const p = f.p;
            while (w.pos < w.end) {
                const i = w.pos;
                w.pos += 1;
                const g = p.groups.items[i];
                if (g.deleted) continue;
                f.clock += 1;
                const args = p.operands(g);
                const is_copy = g.ins.op == .copy and g.count == 2;
                if (!is_copy and (g.ins.op != .extern_ or p.effect(g) != .pure)) return i;
                const dst = args[args.len - 1].arg;
                if (p.visible[dst] or !p.stable(dst)) return null;
                if (dst < p.exposed.len and p.exposed[dst]) w.exposed_write = true;
                if (swapping) for (args) |arg| {
                    if (same(p.a.vars.items[arg.arg].type_name, "SystemByte")) return null;
                };
                const a = f.read(args[0].arg);
                try f.write(dst, if (is_copy) f.copyFact(a, dst) else f.scalarFact(g.ins.arg, a, if (args.len == 3) f.read(args[1].arg) else none, dst));
            }
            return null;
        }
    };

    fn stageCtor(p: *const Pass, s: Sym) ?u32 {
        return if (s < p.stages.len and p.stages[s] != none) p.stages[s] else null;
    }
    const Lane = struct {
        set: u32,
        copy: u32,
        loc: Range,
        base_number: u64,
        index: Sym,
        index_number: u64,
        bounded: bool,
        lower_valid: bool,
    };

    fn nextPackedStore(f: *Forward, w: *Lookahead, prior: []const Lane) !?u32 {
        const p = f.p;
        while (try w.next(false)) |i| {
            const g = p.groups.items[i];
            if (!p.options.load_skipping_store_packing or prior.len == 0 or g.ins.op != .extern_) return i;
            const e = p.effect(g);
            if (e != .get and e != .read) return i;
            const args = p.operands(g);
            const dst = args[2].arg;
            if (f.read(args[0].arg) != p.memory or p.visible[dst] or !p.stable(dst)) return i;
            const loc = f.range(p.memory, f.read(args[1].arg), if (e == .get) 1 else p.infos[g.ins.arg].width);
            if (loc.width == 0 or (!f.insideInitialMemory(loc) and !f.checkBounds(loc, null, true))) return i;
            for (prior) |lane| {
                const base = lane.loc.addr.base;
                if ((base != none and f.number(base) != lane.base_number) or loc.overlaps(lane.loc)) return i;
            }
            if (p.exposed[dst]) w.exposed_write = true;
            try f.write(dst, .{ .at = f.clock });
        }
        return null;
    }

    fn packStores(f: *Forward, at: u32, end: u32) !void {
        const p = f.p;
        const first = p.groups.items[at];
        const buf = p.operands(first)[0].arg;
        const ctor = stageCtor(p, buf) orelse return;
        const info = &p.infos[first.ins.arg];
        const width = info.width;
        if (width != 4 and width != 8) return;
        var w = Lookahead.init(f, at, end, if (p.options.load_skipping_store_packing) 128 else 96);
        defer w.restore();
        var lanes: [8]Lane = undefined;
        var best: usize = 0;
        var low_index: Sym = none;
        var low_off: i32 = 0;
        for (&lanes, 0..) |*lane, i| {
            const si = (try f.nextPackedStore(&w, lanes[0..i])) orelse break;
            const set = p.groups.items[si];
            if (set.ins.op != .extern_ or set.ins.arg != first.ins.arg or p.effect(set) != .set) break;
            const s = p.operands(set);
            if (s[0].arg != buf or f.bits(f.read(s[1].arg)) != 0) break;
            const ci = (try w.next(false)) orelse break;
            const transfer = p.groups.items[ci];
            if (transfer.ins.op != .extern_ or p.operationInfo(transfer.ins).effect != .block_copy) break;
            const c = p.operands(transfer);
            if (c[0].arg != buf or c[2].arg != p.memory or p.constI32(f.read(c[1].arg)) != 0 or p.constI32(f.read(c[4].arg)) != width) break;
            const index = f.read(c[3].arg);
            if (!p.stable(index) or !same(p.a.vars.items[index].type_name, i32_type)) break;
            const loc = f.range(p.memory, index, width);
            const a = loc.addr;
            const root = if (a.base == none) 0 else f.number(a.base);
            if (i != 0 and (lanes[0].loc.addr.base != a.base or root != lanes[0].base_number)) break;
            lane.* = .{ .set = si, .copy = ci, .loc = loc, .base_number = root, .index = index, .index_number = f.number(index), .bounded = f.checkBounds(loc, null, true), .lower_valid = f.nonnegative(index) or
                (a.base != none and a.off >= 0 and f.nonnegative(a.base)) };
            var lo = lane;
            var hi = lane;
            var bounded = true;
            var duplicate = false;
            for (lanes[0 .. i + 1], 0..) |*x, j| {
                if (j < i and x.loc.addr.off == a.off) duplicate = true;
                if (@mod(@as(i64, x.loc.addr.off) - a.off, width) != 0) duplicate = true;
                if (x.loc.addr.off < lo.loc.addr.off) lo = x;
                if (x.loc.addr.off > hi.loc.addr.off) hi = x;
                bounded = bounded and x.bounded;
            }
            if (duplicate) break;
            if (i == 0 or @as(i64, hi.loc.addr.off) - lo.loc.addr.off != i * width) continue;
            // If the highest access succeeds, all lower indices are valid
            // when the low end is nonnegative. A nonnegative base plus
            // nonnegative offsets cannot wrap through unsigned zero.
            // Aligned bases put both offsets in the same signed half when
            // they lie in the same alignment unit.
            const alignment: i64 = if (a.base != none) @as(i64, 1) << f.zeros(a.base) else 1;
            const same_unit = @divFloor(@as(i64, hi.loc.addr.off), alignment) == @divFloor(@as(i64, lo.loc.addr.off), alignment);
            if (!bounded) {
                // A fault may end this event and leave element zero or an
                // intervening scalar write visible to the next event.
                if (w.exposed_write or p.stage_exposed[buf]) continue;
                const whole: Range = .{ .arr = p.memory, .addr = lo.loc.addr, .width = @intCast((i + 1) * width), .family = .byte };
                if (!f.insideInitialMemory(whole) and (hi.copy != lanes[0].copy or (!lo.lower_valid and !same_unit))) continue;
            }
            if (lane.copy != lo.copy and !p.stageDeadAfter(buf, ci + 1, end)) continue;
            const base = lo.loc.addr.base;
            const start = if (f.number(lo.index) == lo.index_number) lo.index else if (base != none and lo.loc.addr.off == 0 and f.number(base) == root) base else p.saved_address;
            best = i + 1;
            low_index = start;
            low_off = lo.loc.addr.off;
        }
        if (best < 2) return;
        for (lanes[0..best], 0..) |lane, i| {
            p.operands(p.groups.items[lane.set])[1].arg = try p.literal(@intCast(@divExact(@as(i64, lane.loc.addr.off) - low_off, width)), .signed);
            const transfer = &p.groups.items[lane.copy];
            if (low_index == p.saved_address and lane.loc.addr.off == low_off) {
                transfer.ins = .{ .op = .copy };
                transfer.count = 2;
                const args = p.operands(transfer.*);
                args[0].arg = lane.index;
                args[1].arg = low_index;
            } else if (i + 1 < best) {
                transfer.deleted = true;
            } else {
                const args = p.operands(transfer.*);
                args[3].arg = low_index;
                args[4].arg = try p.literal(@intCast(width * best), .signed);
            }
        }
        const len = &p.operands(p.groups.items[ctor])[0].arg;
        if (p.constI32(len.*).? < best) len.* = try p.literal(@intCast(best), .signed);
    }

    // Each lane has a Get, a byte BlockCopy and a Set. Scalar address
    // arithmetic may reuse its destinations between lanes.
    fn swapBytes(f: *Forward, at: u32, end: u32) !void {
        const p = f.p;
        const buf = p.a.find("__st_i32").?;
        const zero = p.literals.get(.{ .bits = 0, .kind = .signed }) orelse return;
        const initialized = p.options.relative_aligned_swaps and p.init_block != none and f.block_id != p.init_block and
            p.stages[buf] >= p.blocks.items[p.init_block].lo and p.stages[buf] < p.blocks.items[p.init_block].hi;
        if (!initialized and !f.checkBounds(f.range(buf, zero, 1), null, true)) return;
        var w = Lookahead.init(f, at, end, 96);
        defer w.restore();
        var groups: [4][3]u32 = undefined;
        var temps: [4]Sym = undefined;
        var starts: [2]Addr = undefined;
        var roots: [2]u64 = undefined;
        var indices: [2]Sym = undefined;
        var b_number: u64 = undefined;
        var aligned: [2]bool = undefined;
        var residues: [2]Residue = undefined;
        for (&groups, 0..) |*lane, k| {
            for (lane, 0..) |*pos, j| {
                pos.* = (try w.next(true)) orelse return;
                const g = p.groups.items[pos.*];
                if (g.ins.op != .extern_) return;
                const args = p.operands(g);
                const e = p.effect(g);
                if (args.len == 0 or args[0].arg != p.memory) return;
                if (j == 0) {
                    if (e != .get) return;
                    temps[k] = args[2].arg;
                    if (p.visible[temps[k]]) return;
                    if (k == 1 and f.number(indices[1]) != b_number) return;
                } else if (j == 1) {
                    if (e != .block_copy or args[2].arg != p.memory or p.constI32(f.read(args[4].arg)) != 1) return;
                } else if (e != .set or args[2].arg != temps[k]) return;
                const ports = switch (j) {
                    0 => &[_]usize{0},
                    1 => &[_]usize{ 0, 1 },
                    else => &[_]usize{1},
                };
                for (ports) |side| {
                    const index = f.read(args[if (j == 1 and side == 0) @as(usize, 3) else 1].arg);
                    if (!p.stable(index) or !same(p.a.vars.items[index].type_name, i32_type)) return;
                    const a = f.addr(index);
                    const root = if (a.base == none) 0 else f.number(a.base);
                    if (k == 0 and j == side) {
                        const loc = f.range(p.memory, index, 4);
                        if (!f.insideInitialMemory(loc) and !f.checkBounds(loc, null, true)) return;
                        aligned[side] = f.zeros(index) >= 2;
                        residues[side] = f.residue(index);
                        starts[side] = a;
                        roots[side] = root;
                        indices[side] = index;
                        if (side == 1) b_number = f.number(index);
                    } else if (starts[side].base != a.base or roots[side] != root or
                        @as(i64, starts[side].off) + @as(i64, @intCast(k)) != a.off) return;
                }
                if (j == 0) try f.write(temps[k], .{ .at = f.clock });
            }
        }
        if (!(aligned[0] and aligned[1]) and
            !(p.options.relative_aligned_swaps and std.meta.eql(residues[0], residues[1]))) return;
        for (temps) |s| if (!p.deadAfter(s, w.pos, end)) return;
        if (!p.stageDeadAfter(buf, w.pos, end)) return;
        for (groups) |lane| for (lane) |pos| {
            p.groups.items[pos].deleted = true;
        };
        const four = try p.literal(4, .signed);
        const copy_id = p.groups.items[groups[0][1]].ins.arg;
        // The second Get provides a group for the copy back to B. Keep
        // both original address computations and the original word's bits.
        try p.replaceCall(groups[0][0], p.load_word, &.{ p.memory, indices[0], p.swap_word });
        const transfer = &p.groups.items[groups[0][1]];
        transfer.deleted = false;
        p.operands(transfer.*)[4].arg = four;
        try p.replaceCall(groups[0][2], p.set_word, &.{ buf, zero, p.swap_word });
        try p.replaceCall(groups[1][0], copy_id, &.{ buf, zero, p.memory, indices[1], four });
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
            if (g.ins.op == .extern_) {
                const raw = f.p.operationInfo(g.ins);
                if (raw.shift64_left) {
                    try f.simplifyWrap(@intCast(i), b.hi);
                    if (g.deleted) continue;
                }
                if (f.p.options.masked_negation and !f.p.reflects_heap and raw.int_op == .sub) {
                    f.simplifyMaskedNegation(@intCast(i), b.hi);
                    if (g.deleted) continue;
                }
                if (f.p.advanced_memory and raw.effect == .set and raw.width >= 4)
                    try f.packStores(@intCast(i), b.hi);
                if (f.p.advanced_memory and raw.effect == .get and raw.family == .byte and f.p.swap_word != none)
                    try f.swapBytes(@intCast(i), b.hi);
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
            var info = f.p.operationInfo(g.ins);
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
            if (try f.fold(g, info, @intCast(i), b.hi)) continue;
            args = f.p.operands(g.*);
            info = f.p.operationInfo(g.ins);
            const a = args[0].arg;
            const c = if (args.len == 3) args[1].arg else none;
            const value = f.scalarFact(g.ins.arg, a, c, result);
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
                if (info.conversion == .unsigned and a < f.slots.items.len and !f.nonnegative(a)) {
                    var checked = f.fact(a);
                    checked.checked_nonnegative = f.clock;
                    try f.write(a, checked);
                }
            }
        }
    }

    const Mark = struct { slots: usize, exprs: usize, loads: usize, epoch: u32, wheel: u32, bounds: usize, bound_count: u32, store_bound_count: u32 };
    fn mark(f: *const Forward) Mark {
        return .{ .slots = f.slots.undo.items.len, .exprs = f.exprs.undo.items.len, .loads = f.loads.undo.items.len, .epoch = f.epoch, .wheel = f.wheel, .bounds = f.bounds.undo.items.len, .bound_count = f.bound_count, .store_bound_count = f.store_bound_count };
    }
    fn restore(f: *Forward, m: Mark) void {
        f.slots.restore(m.slots);
        f.exprs.restore(m.exprs);
        f.loads.restore(m.loads);
        f.epoch = m.epoch;
        f.wheel = m.wheel;
        f.bounds.restore(m.bounds);
        f.bound_count = m.bound_count;
        f.store_bound_count = m.store_bound_count;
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
                    const e = f.p.operationInfo(g.ins).effect;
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
            const info = f.p.operationInfo(g.ins);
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

    fn refineBranch(f: *Forward, graph: Graph, b: u32, parent: u32) !void {
        const preds = graph.pred.of(b);
        if (preds.len != 1 or preds[0] != parent) return;
        const p = f.p;
        const block_ = p.blocks.items[parent];
        var i = block_.hi;
        while (i > block_.lo and p.groups.items[i - 1].deleted) i -= 1;
        if (i < block_.lo + 2) return;
        const branch = p.groups.items[i - 1];
        if (branch.ins.op != .jump_if_false) return;
        const taken = branch.ins.arg == none or p.label_block[branch.ins.arg] != b;
        i -= 1;
        while (i > block_.lo and p.groups.items[i - 1].deleted) i -= 1;
        if (i == block_.lo) return;
        const cmp = p.groups.items[i - 1];
        if (cmp.ins.op != .extern_ or p.effect(cmp) != .pure) return;
        const info = p.operationInfo(cmp.ins);
        const args = p.operands(cmp);
        if (args.len != 3 or args[2].arg != p.operands(branch)[0].arg) return;
        if (args[2].arg == args[0].arg or args[2].arg == args[1].arg) return;
        if (p.options.value_folding and info.eq_kind != .none and ((info.eq_kind == .eq) == taken)) {
            const lhs = args[0].arg;
            const rhs = args[1].arg;
            if (lhs != rhs and lhs < f.slots.items.len and rhs < f.slots.items.len and
                p.stable(lhs) and p.stable(rhs) and p.typeEqual(lhs, rhs))
            {
                const lb = f.bits(lhs);
                const rb = f.bits(rhs);
                if (lb == null and rb != null) {
                    try f.write(lhs, f.copyFact(rhs, lhs));
                    return;
                } else if (rb == null and lb != null) {
                    try f.write(rhs, f.copyFact(lhs, rhs));
                    return;
                } else if (lb == null and rb == null) {
                    const ls = p.a.vars.items[lhs].call_scratch;
                    const rs = p.a.vars.items[rhs].call_scratch;
                    const src = if (ls != rs) (if (ls) rhs else lhs) else if (f.fact(lhs).at <= f.fact(rhs).at) lhs else rhs;
                    const dst = if (src == lhs) rhs else lhs;
                    if (f.nonnegative(dst) and !f.nonnegative(src)) try f.checkedIndex(src);
                    try f.write(dst, f.copyFact(src, dst));
                    return;
                }
            }
        }
        if (!p.options.guard_elimination) return;
        const op = info.int_op orelse return;
        if (!op.comparison() or !same(info.types[0], i32_type)) return;
        const swapped = f.bits(args[1].arg) == null;
        const k: i32 = @bitCast(f.bits(args[@intFromBool(!swapped)].arg) orelse return);
        const greater = switch (op) {
            .gt, .ge => !swapped,
            .lt, .le => swapped,
            else => return,
        };
        const strict = (op == .gt or op == .lt) == taken;
        if (greater == taken and k >= @as(i32, if (strict) -1 else 0))
            try f.checkedIndex(args[@intFromBool(swapped)].arg);
    }

    fn run(p: *Pass) !void {
        if (p.advanced_memory and p.swap_word != none and p.options.relative_aligned_swaps)
            p.slot_zeros = try slotZeros(p);
        defer p.slot_zeros = &.{};
        var f: Forward = .{
            .p = p,
            .slots = .{ .items = try filled(p.mem, Fact, p.visible.len, .{}) },
            .bounds = .{ .items = try filled(p.mem, MemValue, 32, .{}) },
            .exprs = .{ .items = try filled(p.mem, Expr, 1024, .{}) },
            .loads = .{ .items = try filled(p.mem, MemValue, 16, .{}) },
        };
        const graph = try Graph.init(p, p.mem);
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
            if (b >= root or dom.parent[b] >= root) {
                f.epoch = f.clock;
            } else {
                try f.join(graph, b, dom.parent[b], seen);
                if ((p.options.guard_elimination or p.options.value_folding) and !p.reflects_heap) try f.refineBranch(graph, b, dom.parent[b]);
            }
            if (b < root and p.blocks.items[b].reachable) {
                f.block_id = b;
                try f.block(p.blocks.items[b]);
            }
            try stack.append(p.mem, .{ .b = b, .mark = saved_mark });
        }
    }
};

fn scalarZeros(op: effects.IntOp, a: u6, b: u6, shift: ?u32) u6 {
    return switch (op) {
        .add, .sub => @min(a, b),
        .mul => @min(32, a +| b),
        .and_ => @max(a, b),
        .shl => if (shift) |k| @min(32, a +| @as(u5, @truncate(k))) else a,
        else => 0,
    };
}

// Meet the initial value and each reachable write to a private slot. The
// monotone iteration preserves alignment on self-updates across back edges.
fn slotZeros(p: *Pass) ![]const u6 {
    const zeros = try filled(p.mem, u6, p.visible.len, 0);
    for (p.a.vars.items, zeros, 0..) |v, *z, i| {
        if (!p.stable(@intCast(i)) or !same(v.type_name, i32_type)) continue;
        if (((i < p.immutable.len and p.immutable[i]) or !p.visible[i]) and v.init == .int32)
            z.* = @ctz(@as(u32, @bitCast(v.init.int32)));
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (p.blocks.items) |b| {
            if (!b.reachable) continue;
            for (p.groups.items[b.lo..b.hi]) |g| {
                if (g.deleted) continue;
                const args = p.operands(g);
                var writes = p.masks(g).write;
                while (writes != 0) {
                    const dst = args[take(&writes)].arg;
                    if (zeros[dst] == 0) continue;
                    const n: u6 = if (g.ins.op == .copy and g.count == 2)
                        zeros[args[0].arg]
                    else if (g.ins.op == .extern_ and p.effect(g) == .pure)
                        if (p.infos[g.ins.arg].int_op) |op|
                            if (!op.comparison()) scalarZeros(op, zeros[args[0].arg], zeros[args[1].arg], if (p.constI32(args[1].arg)) |k| @bitCast(k) else null) else 0
                        else
                            0
                    else
                        0;
                    if (n >= zeros[dst]) continue;
                    zeros[dst] = n;
                    changed = true;
                }
            }
        }
    }
    return zeros;
}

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

    fn init(p: *Pass, mem: Allocator) !Graph {
        const nb: u32 = @intCast(p.blocks.items.len);
        const indirect = nb;
        const events = nb + 1;
        var edges: std.ArrayList(Edge) = .empty;
        // Shared fan-out nodes avoid a product of indirect sites and targets.
        try edges.append(mem, .{ .from = indirect, .to = events });
        for (p.a.labels.items, p.label_block) |l, b| if (l.export_name.len != 0 and b < nb) {
            try edges.append(mem, .{ .from = events, .to = b });
        };
        if (edges.items.len == 1 and nb != 0) try edges.append(mem, .{ .from = events, .to = 0 });
        const target = try filled(mem, bool, nb, false);
        for (p.a.vars.items) |v| switch (v.init) {
            .address => |l| if (l != none and p.label_block[l] < nb) {
                target[p.label_block[l]] = true;
            },
            .address_table => |ls| for (ls) |l| {
                if (l != none and p.label_block[l] < nb) target[p.label_block[l]] = true;
            },
            else => {},
        };
        if (p.a.zero_entry) |l| target[p.label_block[l]] = true;
        for (target, 0..) |t, b| if (t) {
            try edges.append(mem, .{ .from = indirect, .to = @intCast(b) });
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
                    try edges.append(mem, .{ .from = b, .to = if (dest < nb) dest else events });
                    fall = g.ins.op == .jump_if_false;
                } else if (g.ins.op == .jump_indirect) {
                    try edges.append(mem, .{ .from = b, .to = indirect });
                    fall = false;
                }
                break;
            }
            if (fall) try edges.append(mem, .{ .from = b, .to = if (b + 1 < nb) b + 1 else events });
        }
        return .{ .succ = try .init(mem, nb + 2, edges.items, false), .pred = try .init(mem, nb + 2, edges.items, true) };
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

const SparseLiveness = struct {
    const VariableAccess = struct { sym: u32, reads: bool, kills: bool, kills_before_observer: bool };
    const Visit = struct { block: u32, parent: u32 };
    offsets: []u32,
    accesses: []const VariableAccess,
    observes: []bool,
    seen: []u32,
    queue: []Visit,
    cache: []u64,
    stamp: u32 = 0,

    fn init(p: *Pass, mem: Allocator) !SparseLiveness {
        const n = p.blocks.items.len + 2;
        const offsets = try mem.alloc(u32, n + 1);
        const observes = try filled(mem, bool, n, false);
        const index = try filled(mem, u32, p.visible.len, none);
        var accesses: std.ArrayList(VariableAccess) = .empty;
        for (0..n) |b| {
            offsets[b] = @intCast(accesses.items.len);
            if (b >= p.blocks.items.len or !p.blocks.items[b].reachable) continue;
            const block = p.blocks.items[b];
            for (p.groups.items[block.lo..block.hi]) |g| {
                if (g.deleted) continue;
                const args = p.operands(g);
                var masks = p.masks(g);
                observes[b] = observes[b] or (g.ins.op == .extern_ and p.effect(g) == .unknown);
                while (masks.read != 0) try note(p, mem, &accesses, index, args[take(&masks.read)].arg, true, observes[b]);
                if (g.ins.op == .jump_indirect) try note(p, mem, &accesses, index, g.ins.arg, true, observes[b]);
                while (masks.write != 0) try note(p, mem, &accesses, index, args[take(&masks.write)].arg, false, observes[b]);
            }
            const row = accesses.items[offsets[b]..];
            for (row) |access| index[access.sym] = none;
            std.mem.sort(VariableAccess, row, {}, struct {
                fn less(_: void, a: VariableAccess, b_: VariableAccess) bool {
                    return a.sym < b_.sym;
                }
            }.less);
        }
        offsets[n] = @intCast(accesses.items.len);
        return .{
            .offsets = offsets,
            .accesses = accesses.items,
            .observes = observes,
            .seen = try filled(mem, u32, n, 0),
            .queue = try mem.alloc(Visit, n),
            .cache = try filled(mem, u64, 1 << 18, 0),
        };
    }

    fn note(p: *Pass, mem: Allocator, accesses: *std.ArrayList(VariableAccess), index: []u32, sym: Sym, read: bool, observed: bool) !void {
        if (p.visible[sym]) return;
        if (index[sym] == none) {
            index[sym] = @intCast(accesses.items.len);
            try accesses.append(mem, .{ .sym = sym, .reads = read, .kills = !read, .kills_before_observer = !read and !observed });
        } else {
            const entry = &accesses.items[index[sym]];
            if (read) {
                entry.reads = entry.reads or !entry.kills;
            } else {
                entry.kills = true;
                entry.kills_before_observer = entry.kills_before_observer or !observed;
            }
        }
    }

    fn transfer(s: *const SparseLiveness, b: u32, sym: Sym) VariableAccess {
        const row = s.accesses[s.offsets[b]..s.offsets[b + 1]];
        var lo: usize = 0;
        var hi = row.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = row[mid];
            if (v.sym == sym) return v;
            if (v.sym < sym) lo = mid + 1 else hi = mid;
        }
        return .{ .sym = sym, .reads = false, .kills = false, .kills_before_observer = false };
    }

    fn key(b: u32, sym: Sym) u64 {
        return ((@as(u64, b) << 32) | sym) * 2 + 2;
    }

    fn cacheSlot(s: *SparseLiveness, k: u64) *u64 {
        return &s.cache[std.hash.int(k) & (s.cache.len - 1)];
    }

    fn add(s: *SparseLiveness, len: *usize, b: u32, parent: u32) void {
        if (s.seen[b] == s.stamp) return;
        s.seen[b] = s.stamp;
        s.queue[len.*] = .{ .block = b, .parent = parent };
        len.* += 1;
    }

    // Search for an upward-exposed read without crossing a definition.
    // A successful search can cache its witness path. Only an exhausted
    // search can cache all visited blocks as dead, because the CFG has cycles.
    fn liveOut(s: *SparseLiveness, l: *const Liveness, b: u32, sym: Sym) bool {
        const graph = l.graph.?;
        const scratch = l.p.a.vars.items[sym].call_scratch;
        if (!l.exposed[sym] or (scratch and b < l.p.blocks.items.len and l.clobbersScratch(b))) return false;
        s.stamp +%= 1;
        if (s.stamp == 0) {
            @memset(s.seen, 0);
            s.stamp = 1;
        }
        var len: usize = 0;
        for (graph.succ.of(b)) |next| s.add(&len, next, none);
        var head: usize = 0;
        while (head < len) : (head += 1) {
            const u = s.queue[head].block;
            const k = key(u, sym);
            const cached = s.cacheSlot(k).*;
            if (cached == k) continue;
            if (cached != k + 1) {
                const access = s.transfer(u, sym);
                if (!access.reads and (scratch or !s.observes[u] or access.kills_before_observer)) {
                    if (!access.kills and !(scratch and u < l.p.blocks.items.len and l.clobbersScratch(u)))
                        for (graph.succ.of(u)) |next| s.add(&len, next, @intCast(head));
                    continue;
                }
            }
            var path: u32 = @intCast(head);
            while (path != none) {
                const entry = s.queue[path];
                const pk = key(entry.block, sym);
                s.cacheSlot(pk).* = pk + 1;
                path = entry.parent;
            }
            return true;
        }
        for (s.queue[0..len]) |visit| {
            const k = key(visit.block, sym);
            s.cacheSlot(k).* = k;
        }
        return false;
    }
};

const Liveness = struct {
    p: *Pass,
    id: []u32,
    exposed: []bool,
    graph: ?Graph = null,
    words: usize,
    sparse: ?SparseLiveness = null,
    block: u32 = undefined,
    entry: []u64 = &.{},
    scratch: []u64,
    call_scratch: []u64,

    fn init(p: *Pass, mem: Allocator) !Liveness {
        return initWithLimit(p, mem, 1 << 20);
    }

    fn initWithLimit(p: *Pass, mem: Allocator, dense_words: usize) !Liveness {
        const id = try mem.alloc(u32, p.visible.len);
        var count: usize = 0;
        for (p.visible, id) |visible, *d| {
            d.* = if (visible) none else @intCast(count);
            if (!visible) count += 1;
        }
        const words = (count + 63) / 64;
        var l: Liveness = .{ .p = p, .id = id, .words = words, .scratch = try mem.alloc(u64, words), .exposed = try filled(mem, bool, id.len, false), .call_scratch = try filled(mem, u64, words, 0) };
        for (p.a.vars.items, id) |v, d| if (v.call_scratch and d != none) {
            set(l.call_scratch, d);
        };
        const defined = try filled(mem, u32, id.len, none);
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
        if (words == 0) return l;
        if (n > dense_words / words) {
            if (p.options.scalable_liveness) {
                l.graph = try Graph.init(p, mem);
                l.sparse = try SparseLiveness.init(p, mem);
            }
            return l;
        }
        l.graph = try Graph.init(p, mem);
        l.entry = try filled(mem, u64, n * words, 0);
        const gen = try filled(mem, u64, n * words, 0);
        const kill = try filled(mem, u64, n * words, 0);
        const reenter = try filled(mem, u64, words, 0);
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
        const queued = try filled(mem, bool, n, true);
        var work: std.ArrayList(u32) = .empty;
        for (0..n) |i| try work.append(mem, @intCast(i));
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
                    try work.append(mem, pred);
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

    fn selectBlock(l: *Liveness, b: u32) void {
        l.block = b;
        if (l.graph != null and l.sparse == null) l.liveOut(b);
    }

    fn isLive(l: *Liveness, v: Sym) bool {
        if (l.sparse) |*sparse| return sparse.liveOut(l, l.block, v);
        return if (l.graph != null) has(l.scratch, l.id[v]) else l.exposed[v];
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
        return s.l.isLive(v);
    }

    fn touch(s: *Backwards, v: Sym, at: u32, read: bool) void {
        s.touched[v] = at;
        s.pending[v] = none;
        s.live[v] = read;
    }

    fn run(p: *Pass) !void {
        var arena = std.heap.ArenaAllocator.init(p.a.gpa);
        defer arena.deinit();
        const mem = arena.allocator();
        var s: Backwards = .{ .l = try Liveness.init(p, mem), .touched = try filled(mem, u32, p.visible.len, none), .live = try mem.alloc(bool, p.visible.len), .pending = try filled(mem, u32, p.visible.len, none), .end = 0, .observer = none, .barrier_at = none };
        if (p.exposed.len == 0) p.exposed = try p.program_mem.dupe(bool, s.l.exposed) else @memcpy(p.exposed, s.l.exposed[0..p.exposed.len]);
        // Descending block order makes a stale timestamp exceed the block end.
        var k = p.blocks.items.len;
        while (k != 0) {
            k -= 1;
            const b = p.blocks.items[k];
            if (!b.reachable) continue;
            s.l.selectBlock(@intCast(k));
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
                if (copy or effect == .pure or g.safe_guard) {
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

fn optimizeMergeBlocks(p: *Pass) !void {
    if (p.reflects_heap) return;
    var arena = std.heap.ArenaAllocator.init(p.a.gpa);
    defer arena.deinit();
    const mem = arena.allocator();
    var live = try Liveness.init(p, mem);
    const graph = live.graph orelse return;
    var writes: std.ArrayList(MergeWrite) = .empty;
    for (p.blocks.items, 0..) |block, index| {
        if (!block.reachable) continue;
        const first = p.firstLive(block) orelse continue;
        const b: u32 = @intCast(index);
        const predecessors = graph.pred.of(b);
        if (predecessors.len < 2) continue;
        if (p.options.merge_wrap_masks and p.and64 != none and p.wide != none)
            try maskIncomingWraps(p, &live, graph, b, first);
        if (!p.options.merge_copies) continue;
        const copy = &p.groups.items[first];
        if (copy.ins.op != .copy or copy.count != 2) continue;
        const args = p.operands(copy.*);
        const src = args[0].arg;
        const dst = args[1].arg;
        if (p.visible[src] or !p.stable(src) or !p.stable(dst) or !p.typeEqual(src, dst)) continue;
        // The old temporary may still be used after the entry copy, locally
        // or through any successor. A new local definition ends that lifetime.
        live.selectBlock(b);
        if (!deadMergeSource(p, block, first + 1, src, live.isLive(src))) continue;
        writes.clearRetainingCapacity();
        for (predecessors) |pred| {
            if (pred == b or pred >= p.blocks.items.len or graph.succ.of(pred).len != 1) break;
            const output = mergeProducer(p, p.blocks.items[pred], src, dst) orelse break;
            try writes.append(mem, output);
        } else {
            for (writes.items) |w| {
                w.output.arg = dst;
                const g = &p.groups.items[w.group];
                if (g.ins.op == .copy and g.count == 2 and p.operands(g.*)[0].arg == dst) g.deleted = true;
            }
            copy.deleted = true;
        }
    }
}

// The merge can also receive values from other producers. Keep its AND
// and make only the incoming wraps cheaper by masking before conversion.
fn maskIncomingWraps(p: *Pass, live: *Liveness, graph: Graph, b: u32, first: u32) !void {
    const block = p.blocks.items[b];
    var at = first;
    var aliases: [4]struct { source: Sym, at: u32 } = undefined;
    var count: usize = 0;
    var value: ?Sym = null;
    live.selectBlock(b);
    while (count < aliases.len) {
        const g = p.groups.items[at];
        if (g.ins.op != .copy or g.count != 2) break;
        const args = p.operands(g);
        if (value != null and value.? != args[0].arg) return;
        aliases[count] = .{ .source = args[0].arg, .at = at };
        count += 1;
        value = args[1].arg;
        at = Forward.nextLive(p, at + 1, block.hi) orelse return;
    }
    const g = p.groups.items[at];
    if (g.ins.op != .extern_ or p.infos[g.ins.arg].int_op != .and_ or
        !same(p.infos[g.ins.arg].types[0], i32_type) or p.effect(g) != .pure) return;
    const args = p.operands(g);
    const mask_left = p.constI32(args[0].arg);
    const from: usize = if (mask_left != null) 1 else 0;
    const mask = p.constI32(args[1 - from].arg) orelse return;
    if (mask < 0 or (value != null and value.? != args[from].arg)) return;
    if (args[from].arg != args[2].arg and !deadOnExit(live, block, at + 1, args[from].arg)) return;
    for (aliases[0..count]) |alias| {
        if (!deadOnExit(live, block, alias.at + 1, alias.source)) return;
    }
    const input = if (count == 0) args[from].arg else aliases[0].source;
    if (p.visible[input]) return;
    for (graph.pred.of(b)) |pred| {
        if (pred == b or pred >= p.blocks.items.len or graph.succ.of(pred).len != 1) continue;
        const incoming = p.blocks.items[pred];
        var cursor = incoming.hi;
        const last = previousLive(p, incoming.lo, &cursor) orelse continue;
        if (last.ins.clobbers_call_scratch) continue;
        const narrow = if (last.ins.op == .jump and last.count == 0)
            previousLive(p, incoming.lo, &cursor) orelse continue
        else
            last;
        if (narrow.ins.op != .extern_ or p.infos[narrow.ins.arg].conversion != .narrow or p.effect(narrow.*) != .guard) continue;
        const n = p.operands(narrow.*);
        if (n[1].arg != input) continue;
        const right = previousLive(p, incoming.lo, &cursor) orelse continue;
        if (right.ins.op != .extern_ or !same(p.a.externs.items[right.ins.arg], shr_i64) or p.effect(right.*) != .pure) continue;
        const r = p.operands(right.*);
        if (r[2].arg != n[0].arg or p.constI32(r[1].arg) != 32) continue;
        const left = previousLive(p, incoming.lo, &cursor) orelse continue;
        if (left.ins.op != .extern_ or !p.infos[left.ins.arg].shift64_left or p.effect(left.*) != .pure) continue;
        const l = p.operands(left.*);
        if (l[2].arg != r[0].arg or p.constI32(l[1].arg) != 32) continue;
        live.selectBlock(pred);
        if (p.visible[r[2].arg] or live.isLive(r[2].arg)) continue;
        if (l[2].arg != r[2].arg and (p.visible[l[2].arg] or live.isLive(l[2].arg))) continue;
        l[1].arg = try p.mask64(args[1 - from].arg);
        left.ins.arg = p.and64;
        right.deleted = true;
        n[0].arg = l[2].arg;
    }
}

fn previousLive(p: *const Pass, lo: u32, cursor: *u32) ?*Group {
    while (cursor.* > lo) {
        cursor.* -= 1;
        const g = &p.groups.items[cursor.*];
        if (!g.deleted) return g;
    }
    return null;
}

fn deadOnExit(live: *Liveness, block: Block, start: u32, s: Sym) bool {
    return !live.p.visible[s] and deadMergeSource(live.p, block, start, s, live.isLive(s));
}

fn deadMergeSource(p: *const Pass, block: Block, start: u32, src: Sym, live_out: bool) bool {
    for (p.groups.items[start..block.hi]) |g| {
        if (g.deleted) continue;
        if (p.barrier(g) or g.ins.op == .jump_indirect) return false;
        var masks = p.masks(g);
        const args = p.operands(g);
        while (masks.read != 0) if (args[take(&masks.read)].arg == src) return false;
        while (masks.write != 0) if (args[take(&masks.write)].arg == src) return true;
    }
    return !live_out;
}

const MergeWrite = struct { group: u32, output: *Instr };

fn mergeProducer(p: *const Pass, block: Block, src: Sym, dst: Sym) ?MergeWrite {
    var i = block.hi;
    while (i > block.lo) {
        i -= 1;
        const g = p.groups.items[i];
        if (g.deleted) continue;
        if (g.ins.clobbers_call_scratch) return null;
        const is_load = p.options.value_folding and g.ins.op == .extern_ and (p.effect(g) == .read or p.effect(g) == .get);
        switch (g.ins.op) {
            .jump => if (g.count == 0) continue else return null,
            .copy => if (g.count != 2) return null,
            .extern_ => if (p.effect(g) != .pure and !is_load) return null,
            else => return null,
        }
        const args = p.operands(g);
        var masks = p.masks(g);
        if (p.options.value_folding and (masks.read & masks.write) == 0) {
            var w = masks.write;
            var hit: ?*Instr = null;
            var writes_dst = false;
            while (w != 0) {
                const output = &args[take(&w)];
                if (output.arg == dst) writes_dst = true;
                if (output.arg == src) hit = output;
            }
            if (writes_dst) return null;
            if (hit) |output| return .{ .group = i, .output = output };
            if (is_load) return null;
        } else if (is_load) {
            return null;
        }
        while (masks.read != 0) {
            const s = args[take(&masks.read)].arg;
            if (s == src or s == dst) return null;
        }
        while (masks.write != 0) {
            const output = &args[take(&masks.write)];
            if (output.arg == dst) return null;
            if (output.arg == src) return .{ .group = i, .output = output };
        }
    }
    return null;
}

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

// A contiguous loop with a fall-through preheader needs no instruction
// motion. Moving the header label past its invariant prefix executes the
// prefix on entry and skips it on every back edge.
fn hoistLoopPrefixes(p: *Pass) !void {
    if (p.reflects_heap) return;
    const graph = try Graph.init(p, p.mem);
    const writes = try filled(p.mem, u16, p.visible.len, 0);
    for (p.blocks.items, 0..) |*header, h| {
        if (h == 0 or !header.reachable) continue;
        var last = h;
        var entry = false;
        for (graph.pred.of(@intCast(h))) |pred| {
            if (pred == h - 1) entry = true else if (pred >= h and pred < p.blocks.items.len) last = @max(last, pred) else break;
        } else {
            const pre = &p.blocks.items[h - 1];
            const successors = graph.succ.of(@intCast(h - 1));
            if (!entry or successors.len != 1 or successors[0] != h or last - h > 16 or
                p.blocks.items[last].hi - header.lo > 256) continue;
            // A single-block loop must have an actual back edge too.
            if (last == h and std.mem.indexOfScalar(u32, graph.pred.of(@intCast(h)), @intCast(h)) == null) continue;
            var tail = pre.hi;
            while (tail > pre.lo and p.groups.items[tail - 1].deleted) tail -= 1;
            if (tail == pre.lo) continue;
            const edge = p.groups.items[tail - 1];
            if (edge.ins.clobbers_call_scratch or (isTerminator(edge.ins.op) and (edge.ins.op != .jump or edge.count != 0))) continue;
            var closed = true;
            for (h + 1..last + 1) |b| {
                for (graph.pred.of(@intCast(b))) |pred| if (pred < h or pred > last) {
                    closed = false;
                    break;
                };
            }
            if (!closed) continue;
            const region = p.groups.items[header.lo..p.blocks.items[last].hi];
            var changed: [256]Sym = undefined;
            var n: usize = 0;
            for (region) |g| {
                if (g.deleted) continue;
                if (p.barrier(g) or g.ins.clobbers_call_scratch) {
                    closed = false;
                    break;
                }
                var mask = p.masks(g).write;
                while (mask != 0) {
                    const dst = p.operands(g)[take(&mask)].arg;
                    if (writes[dst] == 0) {
                        if (n == changed.len) {
                            closed = false;
                            break;
                        }
                        changed[n] = dst;
                        n += 1;
                    }
                    writes[dst] += 1;
                }
                if (!closed) break;
            }
            defer for (changed[0..n]) |s| {
                writes[s] = 0;
            };
            if (!closed) continue;
            // Arithmetic-only LICM belongs to the lowering's independently
            // configurable invariant_arith pass. Move the UASM load and
            // the invariant prefix that computes its operands.
            var after_load = header.lo;
            var split = header.lo;
            while (split + 1 < header.hi) : (split += 1) {
                const g = p.groups.items[split];
                if (g.deleted) continue;
                if (g.ins.op != .extern_) break;
                const e = p.effect(g);
                if (e != .pure and e != .read and e != .get) break;
                const args = p.operands(g);
                const dst = args[args.len - 1].arg;
                if (p.visible[dst] or writes[dst] != 1) break;
                var invariant = true;
                for (args[0 .. args.len - 1]) |arg| if (writes[arg.arg] != 0) {
                    invariant = false;
                    break;
                };
                if (!invariant or (e != .pure and !loopPreservesLoad(p, g, region))) break;
                writes[dst] = 0;
                if (e != .pure) after_load = split + 1;
            }
            if (after_load == header.lo) continue;
            if (edge.ins.op == .jump) p.groups.items[tail - 1].deleted = true;
            pre.hi = after_load;
            header.lo = after_load;
        }
    }
}

fn loopPreservesLoad(p: *const Pass, load: Group, region: []const Group) bool {
    const args = p.operands(load);
    if (!same(p.a.vars.items[args[0].arg].type_name, "SystemByteArray")) return false;
    const address = p.constI32(args[1].arg);
    const width = p.infos[load.ins.arg].width;
    for (region) |g| {
        if (g.deleted or g.ins.op != .extern_) continue;
        const info = p.operationInfo(g.ins);
        const e = info.effect;
        if (e != .set and e != .write_array and e != .block_copy) continue;
        const a = p.operands(g);
        const j: usize = if (e == .block_copy) 2 else 0;
        const family = effects.Family.of(p.a.vars.items[a[j].arg].type_name);
        if (!p.stable(a[j].arg) or family == .unknown) return false;
        if (family != .byte) continue;
        const offset = p.constI32(a[j + 1].arg) orelse return false;
        const size: i32 = if (e == .set) 1 else if (e == .block_copy or info.clear) p.constI32(a[j + 2].arg) orelse return false else return false;
        if (address == null or size < 0 or width == 0 or !Addr.disjoint(.{ .off = address.? }, width, .{ .off = offset }, @intCast(size))) return false;
    }
    return true;
}

fn emit(p: *Pass) !void {
    const distinct = try filled(p.mem, bool, p.blocks.items.len + 1, false);
    for (p.a.labels.items, p.label_block) |l, b| if (l.preserve_address and b < distinct.len) {
        distinct[b] = true;
    };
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
                    if (!distinct[b] and dst > b and first[dst] == next and next != none) {
                        g.deleted = true;
                        continue;
                    }
                }
                next = i;
            }
        }
        first[b] = next;
    }
    var code: std.ArrayList(Instr) = .empty;
    try code.ensureTotalCapacity(p.program_mem, p.a.code.items.len);
    const events = try filled(p.mem, bool, p.blocks.items.len + 1, false);
    if (p.init_block != none) events[p.init_block] = true else {
        var any = false;
        for (p.a.labels.items, p.label_block) |l, b_| if (l.export_name.len != 0 and b_ < events.len) {
            events[b_] = true;
            any = true;
        };
        if (!any) events[0] = true;
    }
    const positions = first;
    for (p.blocks.items, 0..) |block, i| {
        positions[i] = @intCast(code.items.len);
        if (!block.reachable) continue;
        if (events[i]) for (p.masks64.keys(), p.masks64.values()) |small, wide_| {
            try code.appendSlice(p.program_mem, &.{ .{ .op = .push, .arg = small }, .{ .op = .push, .arg = wide_ }, .{ .op = .extern_, .arg = p.wide } });
        };
        for (p.groups.items[block.lo..block.hi]) |g| {
            if (g.deleted) continue;
            try code.appendSlice(p.program_mem, p.operands(g));
            try code.append(p.program_mem, g.ins);
        }
    }
    positions[p.blocks.items.len] = @intCast(code.items.len);
    p.a.code = code;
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
    return optimizeWithOptions(a, .{});
}

pub fn optimizeWithOptions(a: *Asm, options: Options) Allocator.Error!void {
    if (a.code.items.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(a.gpa);
    defer arena.deinit();
    const mem = arena.allocator();

    const nodes = @import("nodes.zig");
    const and64 = if (nodes.exists(and_i64)) try a.internExtern(and_i64) else none;
    const wide = if (nodes.exists(widen_i32)) try a.internExtern(widen_i32) else none;
    var mul32: [2]u32 = @splat(none);
    if (options.masked_negation) inline for (.{ "SystemInt32", "SystemUInt32" }, 0..) |t, k| {
        const sig = t ++ ".__op_Multiplication__" ++ t ++ "_" ++ t ++ "__" ++ t;
        if (nodes.exists(sig)) mul32[k] = try a.internExtern(sig);
    };
    const load_word = if (nodes.exists(load32)) try a.internExtern(load32) else none;
    const set_word = if (nodes.exists(set_i32)) try a.internExtern(set_i32) else none;
    const bool_sig = "SystemConvert.__ToBoolean__SystemInt32__SystemBoolean";
    const to_bool = if (nodes.exists(bool_sig)) try a.internExtern(bool_sig) else none;
    var infos: std.ArrayList(Info) = .empty;
    var i: usize = 0;
    while (i < a.externs.items.len) : (i += 1) {
        const info = Info.init(a.externs.items[i]);
        try infos.append(mem, info);
        if (info.inverse) |inv| _ = try a.internExtern(inv);
    }
    const visible = try mem.alloc(bool, a.vars.items.len);
    for (a.vars.items, visible) |v, *flag| flag.* = !private(v);
    var p: Pass = .{ .a = a, .options = options, .mem = mem, .program_mem = mem, .to_bool = to_bool, .and64 = and64, .wide = wide, .mul32 = mul32, .load_word = load_word, .set_word = set_word, .visible = visible, .label_block = try mem.alloc(u32, a.labels.items.len), .unstable = try filled(mem, bool, visible.len, false), .infos = infos.items };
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
    try p.pooledMasks();
    try p.prepareMemory();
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
        p.advanced_memory = iteration == 0 and p.stages.len > 0;
        try Forward.run(&p);
        try p.growFlags();
        if (p.options.merge_copies or p.options.merge_wrap_masks) try optimizeMergeBlocks(&p);
        try p.growFlags();
        try Backwards.run(&p);
        // The last layout pass may bypass a transfer once no later
        // liveness analysis needs its shared-pool lifetime boundary.
        try p.thread(iteration + 1 < rounds);
        try p.reach();
        p.mem = mem;
    }
    try hoistLoopPrefixes(&p);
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
            .null_ => if (v.call_scratch) std.fmt.bufPrint(&buf, "__tmp_opt_i32_{d}", .{s}) else if (same(v.type_name, "SystemInt64"))
                std.fmt.bufPrint(&buf, "__c_opt_i64_{d}", .{s})
            else
                @as([]const u8, "__false"),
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
    try a.code.ensureTotalCapacity(a.gpa, staged.code.items.len);
    a.code.items.len = staged.code.items.len;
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
const widen_i32 = "SystemConvert.__ToInt64__SystemInt32__SystemInt64";
const narrow_i64 = "SystemConvert.__ToInt32__SystemInt64__SystemInt32";
const and_i64 = "SystemInt64.__op_LogicalAnd__SystemInt64_SystemInt64__SystemInt64";
const shl_i64 = "SystemInt64.__op_LeftShift__SystemInt64_SystemInt32__SystemInt64";
const shr_i64 = "SystemInt64.__op_RightShift__SystemInt64_SystemInt32__SystemInt64";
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
        .int64 => |x| @intCast(x),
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

test "offset equality and inequality fold across signed and unsigned wraparound" {
    inline for (.{ "SystemInt32", "SystemUInt32" }) |t| {
        inline for (.{ "Addition", "Subtraction" }) |op| {
            for ([_]bool{ false, true }) |overwrite| {
                var a: Asm = .init(testing.allocator);
                defer a.deinit();
                const signed = same(t, i32_type);
                const add = t ++ ".__op_" ++ op ++ "__" ++ t ++ "_" ++ t ++ "__" ++ t;
                const comparison = t ++ ".__op_" ++ (if (comptime same(op, "Addition")) "Equality" else "Inequality") ++ "__" ++ t ++ "_" ++ t ++ "__SystemBoolean";
                const x = try a.declare(.{ .name = "x", .type_name = t, .init = if (signed) .{ .int32 = std.math.maxInt(i32) } else .{ .uint32 = std.math.maxInt(u32) } });
                const delta = try a.declare(.{ .name = "__c_delta", .type_name = t, .init = if (signed) .{ .int32 = 1 } else .{ .uint32 = 1 } });
                const target = try a.declare(.{ .name = "__c_target", .type_name = t, .init = if (signed) .{ .int32 = std.math.minInt(i32) } else .{ .uint32 = 0 } });
                const temp = try slot(&a, "__f_T0__", t);
                const out = try slot(&a, "out", "SystemBoolean");
                try a.exportHere("Go");
                try a.call(add, &.{ x, delta, temp });
                if (overwrite) try a.copy(target, x);
                try a.call(comparison, &.{ target, temp, out });
                try a.jump(none);
                try a.optimize();
                try testing.expectEqual(@as(u32, @intFromBool(overwrite)), calls(&a, add));
                try execute(&a, "out", 1);
            }
        }
    }
}

test "masked negation uses multiplication only for a proven single bit" {
    const and32 = "SystemInt32.__op_LogicalAnd__SystemInt32_SystemInt32__SystemInt32";
    const sub32 = "SystemInt32.__op_Subtraction__SystemInt32_SystemInt32__SystemInt32";
    for ([_]i32{ 0, 3 }) |input| {
        for ([_]i32{ 1, 3 }) |mask| {
            var a: Asm = .init(testing.allocator);
            defer a.deinit();
            const x = try integer(&a, "x", input);
            const one = try integer(&a, "__c_mask", mask);
            const zero = try integer(&a, "__c_zero", 0);
            const pattern: i32 = @bitCast(@as(u32, 0x80000106));
            const k = try integer(&a, "__c_pattern", pattern);
            const work = try slot(&a, "__f_T0__", i32_type);
            const out = try slot(&a, "out", i32_type);
            try a.exportHere("Go");
            try a.call(and32, &.{ x, one, work });
            try a.call(sub32, &.{ zero, work, work });
            try a.call(and32, &.{ work, k, out });
            try a.jump(none);
            try a.optimize();
            try testing.expectEqual(@as(u32, @intFromBool(mask != 1)), calls(&a, sub32));
            try execute(&a, "out", (0 -% (input & mask)) & pattern);
        }
    }
}

test "merge copies retarget both arms unless a predecessor reads the destination or the source stays live" {
    for (0..3) |case| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const x = try integer(&a, "x", 12);
        const y = try integer(&a, "y", 30);
        const cond = try slot(&a, "cond", "SystemBoolean");
        const temp = try slot(&a, "__f_T0__", i32_type);
        const out = try integer(&a, "out", 6);
        const probe = try slot(&a, "probe", i32_type);
        const other = try a.newLabel();
        const join = try a.newLabel();
        try a.exportHere("Go");
        try a.jumpIfFalse(cond, other);
        try a.call(add_i32, &.{ x, y, temp });
        try a.jump(join);
        a.bind(other);
        try a.copy(y, temp);
        if (case == 1) try a.copy(out, probe);
        a.bind(join);
        try a.copy(temp, out);
        if (case == 2) try a.copy(temp, probe);
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(case == 0, a.find("__f_T0__") == null);
        try execute(&a, "out", 30);
        if (case != 0) try execute(&a, "probe", if (case == 1) 6 else 30);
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
    const checked = try slot(&a, "checked", "SystemSByte");
    try a.call("SystemConvert.__ToSByte__SystemInt32__SystemSByte", &.{ zero, checked });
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

test "pack three typed stores in every address order and resize the matching constructor" {
    inline for (.{ "Int32", "UInt32", "Int64", "UInt64", "Single", "Double" }, .{ "i32", "u32", "i64", "u64", "f32", "f64" }, .{ 4, 4, 8, 8, 4, 8 }) |ty, suffix, width| {
        const t = "System" ++ ty;
        const ctor = t ++ "Array.__ctor__SystemInt32__" ++ t ++ "Array";
        for ([_][3]usize{ .{ 0, 1, 2 }, .{ 2, 1, 0 }, .{ 1, 2, 0 }, .{ 0, 2, 1 } }) |order| {
            var a: Asm = .init(testing.allocator);
            defer a.deinit();
            const mem = try slot(&a, "__G__memory", "SystemByteArray");
            const st = try slot(&a, "__st_" ++ suffix, t ++ "Array");
            const zero = try integer(&a, "__c_zero", 0);
            const one = try integer(&a, "__c_one", 1);
            const w = try integer(&a, "__c_w", width);
            const twice = try integer(&a, "__c_2w", 2 * width);
            const len = try integer(&a, "__c_len", 3 * width);
            const addr = [_]Sym{ zero, w, twice };
            const result = try slot(&a, "result", i32_type);
            var vals: [3]Sym = undefined;
            try a.exportHere("Go");
            inline for (0..3, .{ "a", "b", "c" }) |i, name| {
                const value = try integer(&a, "__c_" ++ name, @intCast(i + 1));
                vals[i] = if (comptime same(ty, "Int32")) value else blk: {
                    const dst = try slot(&a, name, t);
                    try a.call("SystemConvert.__To" ++ ty ++ "__SystemInt32__" ++ t, &.{ value, dst });
                    break :blk dst;
                };
            }
            try a.call(byte_ctor, &.{ len, mem });
            try a.call(ctor, &.{ one, st });
            for (order) |i| {
                try a.call(t ++ "Array.__Set__SystemInt32_" ++ t ++ "__SystemVoid", &.{ st, zero, vals[i] });
                try a.call(copy_bytes, &.{ st, zero, mem, addr[i], w });
            }
            const out = try slot(&a, "last", t);
            try a.call("SystemBitConverter.__To" ++ ty ++ "__SystemByteArray_SystemInt32__" ++ t, &.{ mem, twice, out });
            if (comptime same(ty, "Int32")) try a.copy(out, result) else try a.call("SystemConvert.__ToInt32__" ++ t ++ "__SystemInt32", &.{ out, result });
            try a.jump(none);
            try a.optimize();
            try testing.expectEqual(1, calls(&a, copy_bytes));
            for (a.code.items, 0..) |ins, i| if (ins.op == .extern_ and ins.arg == a.extern_ids.get(ctor).?) {
                try testing.expectEqual(3, a.vars.items[a.code.items[i - 2].arg].init.int32);
            };
            try execute(&a, "result", 3);
        }
    }
}

test "packed stores preserve OOB prefixes, wraparound and live staging contents" {
    const Case = enum { ascending_fault, highest_first, negative_low, live_stage, changed_value };
    for (std.enums.values(Case)) |case| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const st = try slot(&a, "__st_i32", "SystemInt32Array");
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const four = try integer(&a, "__c_four", 4);
        const len = try integer(&a, "__c_len", if (case == .ascending_fault or case == .highest_first) 4 else 8);
        const base = try integer(&a, "base", if (case == .negative_low) -4 else 0);
        const hi = try slot(&a, "__f_L1__", i32_type);
        const value = try integer(&a, "__f_L2__", 1);
        const out = try integer(&a, "out", 0);
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ len, mem });
        try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, st });
        try a.call(add_i32, &.{ base, four, hi });
        const high_first = case == .highest_first or case == .negative_low;
        const lo_addr = if (case == .negative_low) base else zero;
        const hi_addr = if (case == .negative_low) hi else four;
        try a.call(set_i32, &.{ st, zero, value });
        try a.call(copy_bytes, &.{ st, zero, mem, if (high_first) hi_addr else lo_addr, four });
        if (case == .changed_value) try a.call(add_i32, &.{ value, one, value });
        try a.call(set_i32, &.{ st, zero, if (case == .changed_value) value else four });
        try a.call(copy_bytes, &.{ st, zero, mem, if (high_first) lo_addr else hi_addr, four });
        if (case == .live_stage) try a.call(get_i32, &.{ st, zero, out });
        try a.jump(none);
        try a.optimize();
        const combined = case == .highest_first or case == .changed_value;
        try testing.expectEqual(@as(u32, if (combined) 1 else 2), calls(&a, copy_bytes));
        switch (case) {
            .ascending_fault, .negative_low => try executeProbe(&a, "__G__memory", 0, 1, true),
            .highest_first => try executeProbe(&a, "__G__memory", 0, 0, true),
            .live_stage => try execute(&a, "out", 4),
            .changed_value => try executeProbe(&a, "__G__memory", 4, 2, false),
        }
    }
}

test "checked inverse conversions keep the first guard and its overflow" {
    inline for (.{ .{ "Int32", "Int64" }, .{ "UInt32", "Int32" }, .{ "Int64", "Int32" }, .{ "Int32", "Byte" } }) |pair| {
        for ([_]bool{ false, true }) |overflow| {
            const src = "System" ++ pair[0];
            const mid = "System" ++ pair[1];
            const first = "SystemConvert.__To" ++ pair[1] ++ "__" ++ src ++ "__" ++ mid;
            const second = "SystemConvert.__To" ++ pair[0] ++ "__" ++ mid ++ "__" ++ src;
            var a: Asm = .init(testing.allocator);
            defer a.deinit();
            const n = try integer(&a, "input", if (overflow) 256 else 17);
            const x = if (comptime same(src, i32_type)) n else if (comptime same(src, "SystemUInt32"))
                try a.declare(.{ .name = "u", .type_name = src, .init = .{ .uint32 = if (overflow) 0xffff_ffff else 17 } })
            else
                try slot(&a, "x", src);
            const temp = try slot(&a, "__f_T0__", mid);
            const result = try slot(&a, "result", src);
            const marker = try integer(&a, "marker", 0);
            try a.exportHere("Go");
            if (comptime same(src, "SystemInt64")) {
                try a.call(widen_i32, &.{ n, x });
                if (overflow) try a.call(shl_i64, &.{ x, try integer(&a, "__c_32", 32), x });
            }
            try a.call(first, &.{ x, temp });
            try a.call(second, &.{ temp, result });
            try a.copy(n, marker);
            try a.jump(none);
            try a.optimize();
            const trap = overflow and !same(mid, "SystemInt64");
            // The i64 source in this fixture is itself initialized by widening.
            try testing.expect(calls(&a, second) <= @as(u32, @intFromBool(same(src, "SystemInt64"))));
            try executeProbe(&a, "marker", null, if (trap) 0 else if (overflow) 256 else 17, trap);
            try executeProbe(&a, "result", null, if (trap) 0 else if (overflow) 256 else 17, trap);
        }
    }
}

test "masked i64 wrap with shared shift destination handles positive, sign and overflowing inputs" {
    for ([_]i32{ 255, 0x7fff_ffff, -2 }) |mask| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const input = try integer(&a, "input", -1);
        const x = try slot(&a, "wide", "SystemInt64");
        const work = try slot(&a, "__f_T0__", "SystemInt64");
        const wrapped = try slot(&a, "__f_T1__", i32_type);
        const dst = try slot(&a, "result", i32_type);
        const count = try integer(&a, "__c_32", 32);
        const amount = try integer(&a, "__c_m", mask);
        try a.exportHere("Go");
        try a.call(widen_i32, &.{ input, x });
        try a.call(shl_i64, &.{ x, count, x });
        const low = try slot(&a, "low", "SystemInt64");
        try a.call(widen_i32, &.{ try integer(&a, "input2", 0x2345), low });
        try a.call("SystemInt64.__op_LogicalOr__SystemInt64_SystemInt64__SystemInt64", &.{ x, low, x });
        try a.call(shl_i64, &.{ x, count, work });
        try a.call(shr_i64, &.{ work, count, work });
        try a.call(narrow_i64, &.{ work, wrapped });
        try a.call("SystemInt32.__op_LogicalAnd__SystemInt32_SystemInt32__SystemInt32", &.{ amount, wrapped, dst });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, @intFromBool(mask >= 0)), calls(&a, and_i64));
        try testing.expectEqual(@as(u32, @intFromBool(mask < 0)), calls(&a, shr_i64));
        try execute(&a, "result", 0x2345 & mask);
    }
}

test "already sign-extended i64 wraps directly through an unchanged widening or positive wide mask" {
    for ([_]bool{ false, true }) |masked| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const input = try integer(&a, "input", -17);
        const x = try slot(&a, "__f_L0__", "SystemInt64");
        const rhs = try slot(&a, "__f_L1__", "SystemInt64");
        const result = try slot(&a, "result", i32_type);
        const n = try integer(&a, "__c_32", 32);
        try a.exportHere("Go");
        try a.call(widen_i32, &.{ input, x });
        if (masked) {
            try a.call(widen_i32, &.{ try integer(&a, "__c_mask", 255), rhs });
            try a.call(and_i64, &.{ x, rhs, x });
        }
        try a.call(shl_i64, &.{ x, n, x });
        try a.call(shr_i64, &.{ x, n, x });
        try a.call(narrow_i64, &.{ x, result });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(0, calls(&a, shl_i64));
        try testing.expectEqual(0, calls(&a, shr_i64));
        try execute(&a, "result", if (masked) 239 else -17);
    }
}

test "a mask at a join narrows incoming wraps only when the original values are dead" {
    for (0..3) |case| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const x = try slot(&a, "wide", "SystemInt64");
        const bits = try slot(&a, "bits", "SystemInt64");
        const work = try slot(&a, "__f_T0__", "SystemInt64");
        const wrapped = try slot(&a, "__f_T1__", i32_type);
        const dst = try slot(&a, "result", i32_type);
        const probe = try slot(&a, "probe", i32_type);
        const count = try integer(&a, "__c_32", 32);
        const mask = try integer(&a, "__c_mask", if (case == 2) -2 else 255);
        const low = try integer(&a, "low", 0xabcd);
        const flag = try slot(&a, "flag", "SystemBoolean");
        const wrapping = try a.newLabel();
        const join = try a.newLabel();
        try a.exportHere("Go");
        try a.jumpIfFalse(flag, wrapping);
        try a.copy(low, wrapped);
        try a.jump(join);
        a.bind(wrapping);
        try a.call(widen_i32, &.{ low, bits });
        try a.call(widen_i32, &.{ low, x });
        try a.call(shl_i64, &.{ x, count, x });
        try a.call("SystemInt64.__op_LogicalOr__SystemInt64_SystemInt64__SystemInt64", &.{ x, bits, x });
        try a.call(shl_i64, &.{ x, count, work });
        try a.call(shr_i64, &.{ work, count, work });
        try a.call(narrow_i64, &.{ work, wrapped });
        a.bind(join);
        try a.call("SystemInt32.__op_LogicalAnd__SystemInt32_SystemInt32__SystemInt32", &.{ wrapped, mask, dst });
        if (case == 1) try a.copy(wrapped, probe);
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, @intFromBool(case == 0)), calls(&a, and_i64));
        try testing.expectEqual(@as(u32, @intFromBool(case != 0)), calls(&a, shr_i64));
        try execute(&a, "result", if (case == 2) 0xabcc else 0xcd);
        if (case == 1) try execute(&a, "probe", 0xabcd);
    }
}

test "word swaps require dominated bounds, four-byte alignment and dead byte results" {
    const Case = enum { disjoint, equal, partial, unaligned, later_fault, live_byte, changed_address };
    for (std.enums.values(Case)) |case| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const st = try slot(&a, "__st_i32", "SystemInt32Array");
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const two = try integer(&a, "__c_two", 2);
        const four = try integer(&a, "__c_four", 4);
        const len = try integer(&a, "__c_len", if (case == .later_fault) 6 else 16);
        const input = try integer(&a, "input", if (case == .equal) 0 else 1);
        const base = try slot(&a, "__f_L0__", i32_type);
        const addr = try slot(&a, "__f_L1__", i32_type);
        const byte = try slot(&a, "__f_L2__", "SystemByte");
        const live = try slot(&a, "live", i32_type);
        const probe = try slot(&a, "probe", i32_type);
        const cond = try slot(&a, "cond", "SystemBoolean");
        const body = try a.newLabel();
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ len, mem });
        try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, st });
        try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ try integer(&a, "__c_ten", 10), byte });
        try a.call(byte_set, &.{ mem, zero, byte });
        if (case == .partial) {
            try a.copy(one, base);
        } else if (case == .unaligned) {
            try a.call(add_i32, &.{ input, four, base });
        } else {
            try a.call("SystemInt32.__op_LeftShift__SystemInt32_SystemInt32__SystemInt32", &.{ input, two, base });
        }
        if (case != .later_fault) try a.call(load32, &.{ mem, base, probe });
        try a.jumpIfFalse(cond, body);
        try a.jump(none);
        a.bind(body);
        if (case == .changed_address) try a.copy(input, base);
        const offsets = [_]Sym{ zero, one, two, try integer(&a, "__c_three", 3) };
        for (offsets, 0..) |off, i| {
            try a.call(byte_get, &.{ mem, off, byte });
            const b = if (i == 0) base else addr;
            if (i != 0) try a.call(add_i32, &.{ base, off, addr });
            try a.call(copy_bytes, &.{ mem, b, mem, off, one });
            try a.call(byte_set, &.{ mem, b, byte });
        }
        if (case == .live_byte) try a.call("SystemConvert.__ToInt32__SystemByte__SystemInt32", &.{ byte, live });
        try a.jump(none);
        try a.optimize();
        const merged = case == .disjoint or case == .equal;
        try testing.expectEqual(@as(u32, if (merged) 2 else 4), calls(&a, copy_bytes));
        const pos: usize = switch (case) {
            .equal => 0,
            .unaligned => 5,
            else => 4,
        };
        try executeProbe(&a, "__G__memory", pos, 10, case == .later_fault);
        if (case == .live_byte) try execute(&a, "live", 0);
    }
}

test "successful memory accesses and branch edges discharge only dead address guards" {
    const Case = enum { prior_guard, prior_load, prior_store, true_edge, false_edge, false_edge_negative, live, negative };
    for (std.enums.values(Case)) |case| for ([_]bool{ false, true }) |off| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const negative = case == .negative or case == .false_edge_negative;
        const x = try integer(&a, "input", if (negative) -1 else 4);
        const out = try integer(&a, "result", 0);
        const zero = try integer(&a, "__c_zero", 0);
        const len = try integer(&a, "__c_len", 16);
        const guard = try a.declare(.{ .name = "guard", .type_name = "SystemUInt32", .call_scratch = true });
        const first = try slot(&a, "first", "SystemUInt32");
        const live = try slot(&a, "live", "SystemUInt32");
        const memory = try slot(&a, "__G__memory", "SystemByteArray");
        const byte = try slot(&a, "byte", "SystemByte");
        const cond = try slot(&a, "cond", "SystemBoolean");
        const dest = try a.newLabel();
        const exit = try a.newLabel();
        try a.exportHere("Go");
        switch (case) {
            .prior_guard => {
                try a.call(guard_u32, &.{ x, first });
                const replacement = try a.declare(.{ .name = "__c_replacement", .type_name = "SystemUInt32", .init = .{ .uint32 = 0 } });
                try a.copy(replacement, first);
            },
            .prior_load, .prior_store, .live => {
                try a.call(byte_ctor, &.{ len, memory });
                if (case == .prior_store) try a.call(byte_set, &.{ memory, x, byte }) else try a.call(byte_get, &.{ memory, x, byte });
            },
            .true_edge, .false_edge, .false_edge_negative => {
                const false_edge = case != .true_edge;
                const name = if (false_edge)
                    "SystemInt32.__op_LessThan__SystemInt32_SystemInt32__SystemBoolean"
                else
                    "SystemInt32.__op_GreaterThanOrEqual__SystemInt32_SystemInt32__SystemBoolean";
                const threshold = if (case == .false_edge_negative) try integer(&a, "__c_neg", -2) else zero;
                try a.call(name, &.{ x, threshold, cond });
                try a.jumpIfFalse(cond, if (false_edge) dest else exit);
                if (false_edge) try a.jump(exit);
                a.bind(dest);
            },
            else => {},
        }
        try a.call(guard_u32, &.{ x, guard });
        if (case == .live) try a.copy(guard, live);
        try a.copy(len, out);
        a.bind(exit);
        try a.jump(none);
        try optimizeWithOptions(&a, .{ .guard_elimination = !off });
        const prior_access = case == .prior_load or case == .prior_store or case == .true_edge or case == .false_edge;
        const count: u32 = if (case == .prior_guard and off) 2 else @intFromBool(off or !prior_access);
        try testing.expectEqual(count, calls(&a, guard_u32));
        try executeProbe(&a, "result", null, if (negative) 0 else 16, negative);
        if (case == .live) try execute(&a, "live", 4);
    };
}

test "store packing crosses bounded disjoint loads and preserves aliasing and fault order" {
    const read = "SystemBitConverter.__ToDouble__SystemByteArray_SystemInt32__SystemDouble";
    const add = "SystemDouble.__op_Addition__SystemDouble_SystemDouble__SystemDouble";
    const set = "SystemDoubleArray.__Set__SystemInt32_SystemDouble__SystemVoid";
    const ctor = "SystemDoubleArray.__ctor__SystemInt32__SystemDoubleArray";
    const Case = enum { disjoint, aliasing, fault };
    for (std.enums.values(Case)) |case| for ([_]bool{ false, true }) |off| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const stage = try slot(&a, "__st_f64", "SystemDoubleArray");
        const v = try slot(&a, "__f_T0__", "SystemDouble");
        const increment = try slot(&a, "increment", "SystemDouble");
        const out = try slot(&a, "result", i32_type);
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const eight = try integer(&a, "__c_eight", 8);
        const sixteen = try integer(&a, "__c_sixteen", 16);
        const input = try integer(&a, "__c_input", 24);
        const size = try integer(&a, "__c_size", 32);
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ size, mem });
        try a.call(ctor, &.{ one, stage });
        try a.call("SystemConvert.__ToDouble__SystemInt32__SystemDouble", &.{ one, increment });
        for ([_]Sym{ zero, eight, sixteen }, 0..) |idx, i| {
            const src = if (i == 1) switch (case) {
                .aliasing => zero,
                .fault => size,
                .disjoint => input,
            } else input;
            try a.call(read, &.{ mem, src, v });
            try a.call(add, &.{ v, increment, v });
            try a.call(set, &.{ stage, zero, v });
            try a.call(copy_bytes, &.{ stage, zero, mem, idx, eight });
        }
        try a.call(read, &.{ mem, eight, v });
        try a.call("SystemConvert.__ToInt32__SystemDouble__SystemInt32", &.{ v, out });
        try a.jump(none);
        try optimizeWithOptions(&a, .{ .load_skipping_store_packing = !off });
        if (case == .disjoint) {
            try testing.expectEqual(@as(u32, if (off) 3 else 1), calls(&a, copy_bytes));
            if (!off) for (a.code.items, 0..) |ins, i| {
                if (ins.op == .extern_ and ins.arg == a.extern_ids.get(copy_bytes).?)
                    try testing.expectEqual(@as(i32, 24), a.vars.items[a.code.items[i - 1].arg].init.int32);
            };
        }
        if (case == .fault) {
            try executeProbe(&a, "__G__memory", 7, 63, true);
        } else try execute(&a, "result", if (case == .aliasing) 2 else 1);
    };
}

test "word swaps use a shared low-bit residue and loop-carried alignment" {
    const shift = "SystemInt32.__op_LeftShift__SystemInt32_SystemInt32__SystemInt32";
    const gt = "SystemInt32.__op_GreaterThan__SystemInt32_SystemInt32__SystemBoolean";
    const Case = enum { relative, loop_iv, partial };
    for (std.enums.values(Case)) |case| for ([_]bool{ false, true }) |off| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const stage = try slot(&a, "__st_i32", "SystemInt32Array");
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const two = try integer(&a, "__c_two", 2);
        const three = try integer(&a, "__c_three", 3);
        const minus4 = try integer(&a, "__c_minus", -4);
        const len = try integer(&a, "__c_len", 24);
        const base = try integer(&a, "base", 1);
        const i = try integer(&a, "i", 1);
        const j = try integer(&a, "j", 2);
        const x = try integer(&a, "__f_L0__", 0);
        const y = try integer(&a, "__f_L1__", 8);
        const xa = try slot(&a, "__f_T0__", i32_type);
        const ya = try slot(&a, "__f_T1__", i32_type);
        const byte = try slot(&a, "__f_T2__", "SystemByte");
        const probe = try slot(&a, "probe", i32_type);
        const cond = try slot(&a, "cond", "SystemBoolean");
        const head = try a.newLabel();
        const exit = try a.newLabel();
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ len, mem });
        try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, stage });
        if (case != .loop_iv) {
            try a.call(shift, &.{ i, two, xa });
            try a.call(add_i32, &.{ base, xa, x });
            if (case == .relative) {
                try a.call(shift, &.{ j, two, ya });
                try a.call(add_i32, &.{ base, ya, y });
            } else try a.call(add_i32, &.{ x, one, y });
        }
        try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ len, byte });
        const first = if (case == .loop_iv) zero else x;
        try a.call(byte_set, &.{ mem, first, byte });
        a.bind(head);
        try a.call(load32, &.{ mem, first, probe });
        try a.call(load32, &.{ mem, y, probe });
        for ([_]Sym{ zero, one, two, three }, 0..) |offset, lane| {
            if (lane != 0) {
                if (case != .loop_iv) try a.call(add_i32, &.{ x, offset, xa });
                try a.call(add_i32, &.{ y, offset, ya });
            }
            const lhs = if (case == .loop_iv) offset else if (lane == 0) x else xa;
            const rhs = if (lane == 0) y else ya;
            try a.call(byte_get, &.{ mem, lhs, byte });
            try a.call(copy_bytes, &.{ mem, rhs, mem, lhs, one });
            try a.call(byte_set, &.{ mem, rhs, byte });
        }
        if (case == .loop_iv) {
            try a.call(add_i32, &.{ y, minus4, y });
            try a.call(gt, &.{ y, zero, cond });
            try a.jumpIfFalse(cond, exit);
            try a.jump(head);
        }
        a.bind(exit);
        try a.jump(none);
        try optimizeWithOptions(&a, .{ .relative_aligned_swaps = !off });
        errdefer std.debug.print("swap case {t}, disabled {}\n", .{ case, off });
        try testing.expectEqual(@as(u32, if (off or case == .partial) 4 else 2), calls(&a, copy_bytes));
        try executeProbe(&a, "__G__memory", if (case == .relative) 9 else if (case == .partial) 9 else 8, 24, false);
    };
}

test "post-increment addresses use the current base and the wrapping difference" {
    for ([_]i32{ 9, -7, std.math.minInt(i32) }) |d| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const v = try integer(&a, "base", 12);
        const c = try integer(&a, "__c_inc", 9);
        const off = try integer(&a, "__c_off", d);
        const saved = try slot(&a, "__f_L0__", i32_type);
        const out = try slot(&a, "out", i32_type);
        try a.exportHere("Go");
        try a.copy(v, saved);
        try a.call(add_i32, &.{ v, c, v });
        try a.call(add_i32, &.{ saved, off, out });
        try a.jump(none);
        try a.optimize();
        try testing.expect(a.find("__f_L0__") == null);
        try testing.expectEqual(@as(u32, if (d == 9) 1 else 2), calls(&a, add_i32));
        try execute(&a, "out", 12 +% d);
    }
}

test "loop preheader executes an invariant load once and retains aliasing loop loads" {
    for ([_]bool{ false, true }) |alias| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const size = try integer(&a, "__c_size", 8);
        const zero = try integer(&a, "__c_zero", 0);
        const four = try integer(&a, "__c_four", 4);
        const one = try integer(&a, "__c_one", 1);
        const byte = try slot(&a, "value", "SystemByte");
        const counter = try integer(&a, "counter", 0);
        const loaded = try slot(&a, "__f_L0__", i32_type);
        const cond = try slot(&a, "__f_L1__", "SystemBoolean");
        const out = try slot(&a, "out", i32_type);
        const head = try a.newLabel();
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ size, mem });
        try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ one, byte });
        a.bind(head);
        try a.call(load32, &.{ mem, zero, loaded });
        try a.call(add_i32, &.{ out, loaded, out });
        try a.call(byte_set, &.{ mem, if (alias) zero else four, byte });
        try a.call(add_i32, &.{ counter, one, counter });
        try a.call("SystemInt32.__op_Equality__SystemInt32_SystemInt32__SystemBoolean", &.{ counter, four, cond });
        try a.jumpIfFalse(cond, head);
        try a.jump(none);
        try a.optimize();
        const load_id = a.extern_ids.get(load32).?;
        for (a.code.items, 0..) |g, i| if (g.op == .extern_ and g.arg == load_id) {
            try testing.expectEqual(!alias, i < a.labels.items[head].pos);
        };
        try execute(&a, "out", if (alias) 3 else 0);
    }
}

test "a checked dynamic base permits a highest-first eight-element store but a later guard preserves the first write" {
    for ([_]bool{ false, true }) |interrupted| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const mem = try slot(&a, "__G__memory", "SystemByteArray");
        const st = try slot(&a, "__st_i32", "SystemInt32Array");
        const base = try integer(&a, "base", 0);
        const zero = try integer(&a, "__c_zero", 0);
        const one = try integer(&a, "__c_one", 1);
        const four = try integer(&a, "__c_four", 4);
        const size = try integer(&a, "__c_len", 32);
        const checked = try slot(&a, "__f_T0__", "SystemUInt32");
        const addr = try slot(&a, "__f_T1__", i32_type);
        try a.exportHere("Go");
        try a.call(byte_ctor, &.{ size, mem });
        try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, st });
        try a.call(guard_u32, &.{ base, checked });
        inline for (.{ 7, 2, 5, 4, 3, 6, 1, 0 }) |k| {
            if (interrupted and k == 2) try a.call(guard_u32, &.{ try integer(&a, "neg", -1), checked });
            const offset = try integer(&a, "__c_off_" ++ std.fmt.comptimePrint("{d}", .{k}), k * 4);
            try a.call(add_i32, &.{ base, offset, addr });
            try a.call(set_i32, &.{ st, zero, offset });
            try a.call(copy_bytes, &.{ st, zero, mem, addr, four });
        }
        try a.jump(none);
        try a.optimize();
        if (!interrupted) try testing.expectEqual(1, calls(&a, copy_bytes));
        try executeProbe(&a, "__G__memory", 28, 28, interrupted);
        try executeProbe(&a, "__G__memory", 8, if (interrupted) 0 else 8, interrupted);
    }
}

test "a later base or saved-slot assignment invalidates post-increment rewriting" {
    for ([_]bool{ false, true }) |overwrite_save| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const v = try integer(&a, "base", 12);
        const inc = try integer(&a, "__c_inc", 9);
        const replacement = try integer(&a, "replacement", 41);
        const saved = try slot(&a, "__f_L0__", i32_type);
        const out = try slot(&a, "out", i32_type);
        try a.exportHere("Go");
        try a.copy(v, saved);
        try a.call(add_i32, &.{ v, inc, v });
        try a.copy(replacement, if (overwrite_save) saved else v);
        try a.call(add_i32, &.{ saved, inc, out });
        try a.jump(none);
        try a.optimize();
        try execute(&a, "out", if (overwrite_save) 50 else 21);
    }
}

test "pure loop prefixes require loop-invariant operands" {
    for ([_]bool{ false, true }) |mutating| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const x = try integer(&a, "input", 2);
        const count = try integer(&a, "count", 0);
        const one = try integer(&a, "__c_one", 1);
        const three = try integer(&a, "__c_three", 3);
        const t = try slot(&a, "__f_L0__", i32_type);
        const out = try slot(&a, "out", i32_type);
        const cond = try slot(&a, "__f_T0__", "SystemBoolean");
        const head = try a.newLabel();
        const mul = "SystemInt32.__op_Multiplication__SystemInt32_SystemInt32__SystemInt32";
        try a.exportHere("Go");
        try a.copy(one, count);
        const mem = try slot(&a, "memory", "SystemByteArray");
        const val = try slot(&a, "__f_L1__", i32_type);
        try a.call(byte_ctor, &.{ try integer(&a, "__c_len", 16), mem });
        a.bind(head);
        try a.call(mul, &.{ x, x, t });
        try a.call(load32, &.{ mem, t, val });
        try a.call(add_i32, &.{ out, t, out });
        if (mutating) try a.call(add_i32, &.{ x, one, x });
        try a.call(add_i32, &.{ count, one, count });
        try a.call("SystemInt32.__op_Equality__SystemInt32_SystemInt32__SystemBoolean", &.{ count, three, cond });
        try a.jumpIfFalse(cond, head);
        try a.jump(none);
        try a.optimize();
        for (a.code.items, 0..) |ins, i| if (ins.op == .extern_ and ins.arg == a.extern_ids.get(mul).?) {
            try testing.expectEqual(!mutating, i < a.labels.items[head].pos);
        };
        try execute(&a, "out", if (mutating) 13 else 8);
    }
}

test "only unmodified constant pool bytes establish a positive i64 mask" {
    for ([_]bool{ false, true }) |mutate| {
        var a: Asm = .init(testing.allocator);
        defer a.deinit();
        const data = try a.declare(.{ .name = "__kpool_b64", .type_name = "SystemString", .init = .{ .string = "/wAAAAAAAAA=" } });
        const pool = try slot(&a, "__kpool", "SystemByteArray");
        const mask = try slot(&a, "__c_i64_ff", "SystemInt64");
        const work = try slot(&a, "__f_T0__", "SystemInt64");
        const out = try slot(&a, "result", i32_type);
        const n = try integer(&a, "__c_32", 32);
        const zero = try integer(&a, "__c_zero", 0);
        try a.exportHere("Go");
        try a.call("SystemConvert.__FromBase64String__SystemString__SystemByteArray", &.{ data, pool });
        if (mutate) {
            const byte = try slot(&a, "byte", "SystemByte");
            try a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ try integer(&a, "__c_high", 127), byte });
            try a.call(byte_set, &.{ pool, try integer(&a, "__c_last", 7), byte });
        }
        try a.call("SystemBitConverter.__ToInt64__SystemByteArray_SystemInt32__SystemInt64", &.{ pool, zero, mask });
        try a.call(widen_i32, &.{ try integer(&a, "input", -1), work });
        try a.call(and_i64, &.{ work, mask, work });
        try a.call(shl_i64, &.{ work, n, work });
        try a.call(shr_i64, &.{ work, n, work });
        try a.call(narrow_i64, &.{ work, out });
        try a.jump(none);
        try a.optimize();
        try testing.expectEqual(@as(u32, @intFromBool(mutate)), calls(&a, shr_i64));
        try execute(&a, "result", 255);
    }
}

test "guarded shared initialization supplies memory size and one mask initializer for two events" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const flag = try slot(&a, "__inited", "SystemBoolean");
    const ra = try slot(&a, "__init_RA", "SystemUInt32");
    const mem = try slot(&a, "__G__memory", "SystemByteArray");
    const st = try slot(&a, "__st_i32", "SystemInt32Array");
    const zero = try integer(&a, "__c_zero", 0);
    const one = try integer(&a, "__c_one", 1);
    const four = try integer(&a, "__c_four", 4);
    const len = try integer(&a, "__c_len", 8);
    const n = try integer(&a, "__c_32", 32);
    const big = try slot(&a, "input", "SystemInt64");
    const tmp = try slot(&a, "__f_T0__", "SystemInt64");
    const low = try slot(&a, "__f_T1__", i32_type);
    const result = try slot(&a, "result", i32_type);
    const stub = try a.newLabel();
    const body = try a.newLabel();
    const init = try a.newLabel();
    try a.exportHere("Go");
    try a.jumpIfFalse(flag, stub);
    a.bind(body);
    try a.call(shl_i64, &.{ big, n, tmp });
    try a.call(shr_i64, &.{ tmp, n, tmp });
    try a.call(narrow_i64, &.{ tmp, low });
    try a.call("SystemInt32.__op_LogicalAnd__SystemInt32_SystemInt32__SystemInt32", &.{ low, one, result });
    for ([_]Sym{ zero, four }) |address| {
        try a.call(set_i32, &.{ st, zero, one });
        try a.call(copy_bytes, &.{ st, zero, mem, address, four });
    }
    try a.jump(none);
    try a.exportHere("Again");
    try a.jumpIfFalse(flag, stub);
    try a.jump(body);
    a.bind(stub);
    try a.copy(try a.declare(.{ .name = "__ra", .type_name = "SystemUInt32", .init = .{ .address = body } }), ra);
    try a.jump(init);
    a.bind(init);
    try a.call("SystemInt32.__op_Equality__SystemInt32_SystemInt32__SystemBoolean", &.{ zero, zero, flag });
    try a.call(byte_ctor, &.{ len, mem });
    try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, st });
    try a.jumpIndirect(ra);
    try a.optimize();
    try testing.expectEqual(1, calls(&a, widen_i32));
    try testing.expectEqual(1, calls(&a, and_i64));
    try testing.expectEqual(1, calls(&a, copy_bytes));
    try executeProbe(&a, "__G__memory", 4, 1, false);
}

test "a packed store keeps the low address before the index temporary is overwritten" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const mem = try slot(&a, "__G__memory", "SystemByteArray");
    const st = try slot(&a, "__st_i32", "SystemInt32Array");
    const base = try integer(&a, "base", 1);
    const zero = try integer(&a, "__c_zero", 0);
    const one = try integer(&a, "__c_one", 1);
    const four = try integer(&a, "__c_four", 4);
    const eight = try integer(&a, "__c_eight", 8);
    const addr = try slot(&a, "__f_T0__", i32_type);
    const probe = try slot(&a, "probe", i32_type);
    try a.exportHere("Go");
    try a.call(byte_ctor, &.{ try integer(&a, "__c_len", 16), mem });
    try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, st });
    try a.call(load32, &.{ mem, base, probe });
    try a.call(add_i32, &.{ base, eight, addr });
    try a.call(load32, &.{ mem, addr, probe });
    for ([_]Sym{ four, eight }) |offset| {
        try a.call(add_i32, &.{ base, offset, addr });
        try a.call(set_i32, &.{ st, zero, offset });
        try a.call(copy_bytes, &.{ st, zero, mem, addr, four });
    }
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(1, calls(&a, copy_bytes));
    try executeProbe(&a, "__G__memory", 5, 4, false);
    try executeProbe(&a, "__G__memory", 9, 8, false);
}

test "faulting stores retain element zero when a later event can read the staging buffer" {
    var a: Asm = .init(testing.allocator);
    defer a.deinit();
    const mem = try slot(&a, "__G__memory", "SystemByteArray");
    const st = try slot(&a, "__st_i32", "SystemInt32Array");
    const zero = try integer(&a, "__c_zero", 0);
    const one = try integer(&a, "__c_one", 1);
    const four = try integer(&a, "__c_four", 4);
    try a.exportHere("Go");
    try a.call(byte_ctor, &.{ four, mem });
    try a.call("SystemInt32Array.__ctor__SystemInt32__SystemInt32Array", &.{ one, st });
    for ([_]Sym{ four, zero }) |off| {
        try a.call(set_i32, &.{ st, zero, off });
        try a.call(copy_bytes, &.{ st, zero, mem, off, four });
    }
    try a.jump(none);
    try a.exportHere("Read");
    try a.call(get_i32, &.{ st, zero, try slot(&a, "result", i32_type) });
    try a.jump(none);
    try a.optimize();
    try testing.expectEqual(2, calls(&a, copy_bytes));
    try executeProbe(&a, "__st_i32", 0, 4, true);
}

fn testPass(a: *Asm, mem: Allocator) !Pass {
    const visible = try mem.alloc(bool, a.vars.items.len);
    for (a.vars.items, visible) |v, *flag| flag.* = !private(v);
    const infos = try mem.alloc(Info, a.externs.items.len);
    for (a.externs.items, infos) |sig, *info| info.* = Info.init(sig);
    var p: Pass = .{
        .a = a,
        .options = .{},
        .mem = mem,
        .program_mem = mem,
        .label_block = try mem.alloc(u32, a.labels.items.len),
        .infos = infos,
        .visible = visible,
        .unstable = try filled(mem, bool, visible.len, false),
    };
    try testing.expect(try p.parse());
    try p.reach();
    return p;
}

test "sparse and dense liveness agree across loops, calls and host re-entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var a: Asm = .init(mem);
    const cond = try slot(&a, "cond", "SystemBoolean");
    const x = try slot(&a, "__f_L0__", i32_type);
    const y = try slot(&a, "__f_L1__", i32_type);
    const scratch = try a.declare(.{ .name = "__tmp", .type_name = i32_type, .call_scratch = true });
    const one = try integer(&a, "one", 1);
    const result = try slot(&a, "result", i32_type);
    const other = try a.newLabel();
    const join = try a.newLabel();
    const loop = try a.newLabel();
    const callee = try a.newLabel();
    const resume_label = try a.newLabel();
    const ra = try a.declare(.{ .name = "ra", .type_name = "SystemUInt32", .init = .{ .address = resume_label } });
    try a.exportHere("Go");
    try a.jumpIfFalse(cond, other);
    try a.copy(one, x);
    try a.jump(join);
    a.bind(other);
    try a.copy(one, y);
    a.bind(join);
    try a.jumpIfFalse(cond, loop);
    try a.copy(one, scratch);
    try a.functionJump(.jump, callee);
    a.bind(resume_label);
    try a.copy(scratch, result);
    try a.jump(none);
    a.bind(callee);
    try a.call(add_i32, &.{ x, y, result });
    try a.functionJump(.jump_indirect, ra);
    a.bind(loop);
    try a.copy(one, y);
    const msg = try a.declare(.{ .name = "msg", .type_name = "SystemString", .init = .{ .string = "observe" } });
    try a.call("UnityEngineDebug.__Log__SystemObject__SystemVoid", &.{msg});
    try a.copy(one, x);
    try a.jumpIfFalse(cond, loop);
    try a.copy(y, result);
    try a.jump(none);

    var p = try testPass(&a, mem);
    var dense = try Liveness.initWithLimit(&p, mem, 1 << 20);
    var sparse = try Liveness.initWithLimit(&p, mem, 0);
    try testing.expect(sparse.sparse != null);
    for (0..p.blocks.items.len + 2) |b| {
        dense.selectBlock(@intCast(b));
        sparse.selectBlock(@intCast(b));
        for (p.visible, 0..) |visible, v| {
            if (!visible) try testing.expectEqual(dense.isLive(@intCast(v)), sparse.isLive(@intCast(v)));
        }
    }
}

test "sparse liveness keeps dead-write removal and merge copies above the dense limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    var a: Asm = .init(mem);
    const cond = try slot(&a, "cond", "SystemBoolean");
    const src = try integer(&a, "src", 42);
    const dst = try slot(&a, "dst", i32_type);
    const unused = try slot(&a, "__f_L0__", i32_type);
    const tmp = try slot(&a, "__f_T0__", i32_type);
    for (0..1024) |i| _ = try slot(&a, try std.fmt.allocPrint(mem, "__g_T{d}__", .{i}), i32_type);
    const alternative = try a.newLabel();
    const join = try a.newLabel();
    try a.exportHere("Go");
    try a.jumpIfFalse(cond, alternative);
    try a.copy(src, unused);
    try a.copy(src, tmp);
    try a.jump(join);
    a.bind(alternative);
    try a.copy(src, tmp);
    a.bind(join);
    try a.copy(tmp, dst);
    try a.copy(src, unused);
    for (0..100_000) |_| {
        const next = try a.newLabel();
        try a.jumpIfFalse(cond, next);
        a.bind(next);
    }
    try a.jump(none);
    // The second definition reaches this event. The first is overwritten
    // on every path before the event can read it.
    try a.exportHere("Observe");
    try a.copy(unused, dst);
    try a.jump(none);
    var p = try testPass(&a, mem);
    const budget = try testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer testing.allocator.free(budget);
    var fixed = std.heap.FixedBufferAllocator.init(budget);
    const live = try Liveness.init(&p, fixed.allocator());
    try testing.expect(live.sparse != null);
    try optimizeMergeBlocks(&p);
    var merge_removed = false;
    for (p.groups.items) |g| {
        if (g.ins.op == .copy and p.operands(g)[0].arg == tmp) merge_removed = g.deleted;
    }
    try testing.expect(merge_removed);
    try Backwards.run(&p);
    var writes: usize = 0;
    for (p.groups.items) |g| {
        if (g.ins.op == .copy and p.operands(g)[1].arg == unused) {
            try testing.expectEqual(writes == 0, g.deleted);
            writes += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), writes);
    try emit(&p);
    try execute(&a, "dst", 42);
}

test "value_folding folds reflexive comparisons, propagates branch equalities and removes self-copy merges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    for ([_]bool{ false, true }) |enabled| {
        var a: Asm = .init(mem);
        const flag = try a.declare(.{ .name = "flag", .type_name = "SystemBoolean", .is_export = true });
        const input = try a.declare(.{ .name = "input", .type_name = i32_type, .is_export = true, .init = .{ .int32 = 7 } });
        const byte_val = try a.declare(.{ .name = "byte_val", .type_name = "SystemByte", .is_export = true });
        const other = try integer(&a, "other", 11);
        const seven = try integer(&a, "__c_i32_7", 7);
        const three = try integer(&a, "__c_i32_3", 3);
        const dst = try a.declare(.{ .name = "dst", .type_name = i32_type, .is_export = true, .init = .{ .int32 = 5 } });
        const out_eq = try a.declare(.{ .name = "out_eq", .type_name = i32_type, .is_export = true });
        const out_sum = try a.declare(.{ .name = "out_sum", .type_name = i32_type, .is_export = true });
        const tmp = try a.declare(.{ .name = "__f_T0__", .type_name = i32_type, .call_scratch = true });
        const bcopy = try a.declare(.{ .name = "__f_L0__", .type_name = "SystemByte" });
        const cmp = try a.declare(.{ .name = "__f_B0__", .type_name = "SystemBoolean", .call_scratch = true });
        const alt = try a.newLabel();
        const join = try a.newLabel();
        const skip_eq = try a.newLabel();

        try a.exportHere("Go");
        // Reflexive byte equality followed by ToInt32(Boolean).
        try a.copy(byte_val, bcopy);
        try a.call("SystemByte.__op_Equality__SystemByte_SystemByte__SystemBoolean", &.{ byte_val, bcopy, cmp });
        try a.call("SystemConvert.__ToInt32__SystemBoolean__SystemInt32", &.{ cmp, out_eq });
        // Branch equality propagation: input == 7 => input + 3 folds to 10.
        try a.call("SystemInt32.__op_Equality__SystemInt32_SystemInt32__SystemBoolean", &.{ input, seven, cmp });
        try a.jumpIfFalse(cmp, skip_eq);
        try a.call("SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32", &.{ input, three, out_sum });
        a.bind(skip_eq);
        // Self-copy merge: dst = flag ? other : dst.
        try a.jumpIfFalse(flag, alt);
        try a.copy(other, tmp);
        try a.jump(join);
        a.bind(alt);
        try a.copy(dst, tmp);
        a.bind(join);
        try a.copy(tmp, dst);
        try a.jump(none);

        try optimizeWithOptions(&a, .{ .value_folding = enabled });
        var byte_eq_count: usize = 0;
        var add_count: usize = 0;
        var copy_count: usize = 0;
        for (a.code.items) |ins| {
            if (ins.op == .copy) copy_count += 1;
            if (ins.op == .extern_) {
                const name = a.externs.items[ins.arg];
                if (same(name, "SystemByte.__op_Equality__SystemByte_SystemByte__SystemBoolean")) byte_eq_count += 1;
                if (same(name, "SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32")) add_count += 1;
            }
        }
        if (enabled) {
            try testing.expectEqual(@as(usize, 0), byte_eq_count);
            try testing.expectEqual(@as(usize, 0), add_count);
            try testing.expect(copy_count <= 3);
        } else {
            try testing.expectEqual(@as(usize, 1), byte_eq_count);
            try testing.expectEqual(@as(usize, 1), add_count);
        }
        try execute(&a, "out_eq", 1);
        try execute(&a, "out_sum", 10);
        try execute(&a, "dst", 5);
    }
}
