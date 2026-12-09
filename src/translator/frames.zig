//! Choose the representation of each saved value after slot retargeting,
//! loop rewriting and indirect-call trampolines are visible. An i32 slot
//! can carry an opaque SDK handle. A typed array is safe only when every
//! value reaching its Set is known to have the declared CLR type.
const std = @import("std");
const udon = @import("udon");
const tr = @import("translate.zig");
const Sym = udon.asm_.Sym;
const Kind = enum { object, int32, int64, single, double, uint32, uint64, boolean, byte, int16, uint16 };
const kinds = std.enums.values(Kind);
const Signature = struct { scalar: []const u8, array: []const u8, get: []const u8, set: []const u8, ctor: []const u8 };
const signatures = table: {
    var table: [kinds.len]Signature = undefined;
    for ([_][]const u8{ "SystemObject", "SystemInt32", "SystemInt64", "SystemSingle", "SystemDouble", "SystemUInt32", "SystemUInt64", "SystemBoolean", "SystemByte", "SystemInt16", "SystemUInt16" }, &table) |t, *sig| {
        const a = t ++ "Array";
        sig.* = .{ .scalar = t, .array = a, .get = a ++ ".__Get__SystemInt32__" ++ t, .set = a ++ ".__Set__SystemInt32_" ++ t ++ "__SystemVoid", .ctor = a ++ ".__ctor__SystemInt32__" ++ a };
    }
    break :table table;
};
const nil = std.math.maxInt(u32);
const Ext = struct { ret: ?Kind = null, by_ref: bool = false, get: bool = false, set: bool = false };

fn kind(name: []const u8) Kind {
    for (signatures, kinds) |s, k| if (std.mem.eql(u8, name, s.scalar)) return k;
    return .object;
}

fn describe(name: []const u8) Ext {
    const s = udon.nodes.parseSignature(name) orelse return .{ .by_ref = true };
    var ext: Ext = .{
        .ret = if (s.returnsValue()) kind(s.ret) else null,
        .get = std.mem.eql(u8, name, signatures[0].get),
        .set = std.mem.eql(u8, name, signatures[0].set),
    };
    for (s.args()) |arg| if (arg.is_ref) {
        ext.by_ref = true;
    };
    return ext;
}

pub fn initialize(t: *tr.Translator, depth: Sym) tr.Error!void {
    if (t.options.disable.typed_frames) {
        for (t.frame_columns.items) |s| try t.a.call(signatures[0].ctor, &.{ depth, s });
        return;
    }
    const a = t.arena();
    const code = t.a.code.items;
    const vars = t.a.vars.items;
    const scoped = !t.options.disable.scoped_frame_types;
    const types = try a.alloc(Kind, vars.len);
    var first: std.ArrayList(u32) = .empty;
    try first.appendNTimes(a, nil, vars.len);
    const Edge = struct { dst: u32, next: u32 };
    var edges: std.ArrayList(Edge) = .empty;
    var mixed: std.ArrayList(bool) = .empty;
    try mixed.ensureTotalCapacity(a, vars.len);
    for (vars, types) |v, *k| {
        k.* = kind(v.type_name);
        mixed.appendAssumeCapacity(k.* == .object);
    }
    const boundary = try a.alloc(bool, code.len);
    @memset(boundary, false);
    if (scoped and code.len != 0) {
        const labels = t.a.labels.items;
        for (t.funcs) |f| {
            if (f.import != null or !f.reachable) continue;
            if (f.entry < labels.len and labels[f.entry].pos < code.len) boundary[labels[f.entry].pos] = true;
            if (f.trampoline < labels.len and labels[f.trampoline].pos < code.len) boundary[labels[f.trampoline].pos] = true;
        }
        for (labels) |l| if (l.export_name.len != 0 and l.pos < code.len) {
            boundary[l.pos] = true;
        };
        if (t.trap_label) |l| if (l < labels.len and labels[l].pos < code.len) {
            boundary[labels[l].pos] = true;
        };
    }
    const scratch_node = try a.alloc(u32, vars.len);
    const scratch_gen = try a.alloc(u32, vars.len);
    @memset(scratch_node, nil);
    @memset(scratch_gen, 0);
    var region: u32 = 1;
    const NodeMap = struct {
        a: std.mem.Allocator,
        vars: []const udon.asm_.Var,
        types: []const Kind,
        scoped: bool,
        first: *std.ArrayList(u32),
        mixed: *std.ArrayList(bool),
        scratch_node: []u32,
        scratch_gen: []u32,
        region: *u32,

        fn get(m: @This(), s: Sym) !u32 {
            if (!m.scoped or !m.vars[s].call_scratch) return s;
            if (m.scratch_gen[s] != m.region.*) {
                const id: u32 = @intCast(m.mixed.items.len);
                try m.mixed.append(m.a, m.types[s] == .object);
                try m.first.append(m.a, nil);
                m.scratch_node[s] = id;
                m.scratch_gen[s] = m.region.*;
            }
            return m.scratch_node[s];
        }
    };
    const nodes_map: NodeMap = .{
        .a = a,
        .vars = vars,
        .types = types,
        .scoped = scoped,
        .first = &first,
        .mixed = &mixed,
        .scratch_node = scratch_node,
        .scratch_gen = scratch_gen,
        .region = &region,
    };
    const column = try a.alloc(u32, vars.len);
    @memset(column, nil);
    for (t.frame_columns.items, 0..) |s, i| column[s] = @intCast(i);
    const ext = try a.alloc(Ext, t.a.externs.items.len);
    for (t.a.externs.items, ext) |name, *e| e.* = describe(name);
    const Site = struct { pc: usize, index: u32, value: Sym, node: u32, get: bool };
    var sites: std.ArrayList(Site) = .empty;

    for (code, 0..) |ins, i| {
        if (scoped and boundary[i]) region += 1;
        switch (ins.op) {
            .copy => {
                const dst = code[i - 1].arg;
                if (types[dst] == .object) continue;
                const dst_node = try nodes_map.get(dst);
                // The only non-adjacent COPY source is a parked return address.
                if (i < 2 or code[i - 2].op != .push) {
                    mixed.items[dst_node] = true;
                    continue;
                }
                const src = code[i - 2].arg;
                if (types[src] != types[dst]) {
                    mixed.items[dst_node] = true;
                    continue;
                }
                if (src == dst) continue;
                const src_node = try nodes_map.get(src);
                try edges.append(a, .{ .dst = dst_node, .next = first.items[src_node] });
                first.items[src_node] = @intCast(edges.items.len - 1);
            },
            .extern_ => {
                const e = ext[ins.arg];
                if ((e.get or e.set) and i >= 3 and code[i - 3].op == .push and column[code[i - 3].arg] != nil) {
                    const val = code[i - 1].arg;
                    try sites.append(a, .{ .pc = i, .index = column[code[i - 3].arg], .value = val, .node = try nodes_map.get(val), .get = e.get });
                    continue;
                }
                if (e.ret) |ret| {
                    const dst = code[i - 1].arg;
                    if (types[dst] != ret) mixed.items[try nodes_map.get(dst)] = true;
                }
                // Generic ref/out calls can write a dynamically typed value
                // back into an argument. A conservative superset is sufficient.
                if (e.by_ref) {
                    var j = i;
                    while (j > 0 and code[j - 1].op == .push) j -= 1;
                    const sig = udon.nodes.parseSignature(t.a.externs.items[ins.arg]);
                    if (sig) |signature| {
                        const args = signature.args();
                        const results: usize = @intFromBool(signature.returnsValue());
                        if (!signature.isGeneric() and i - j == args.len + results + @intFromBool(signature.receiver != null)) {
                            const start = i - results - args.len;
                            for (args, code[start..][0..args.len]) |arg, push| {
                                if (arg.is_ref and kind(arg.type_name) != types[push.arg]) mixed.items[try nodes_map.get(push.arg)] = true;
                            }
                            continue;
                        }
                    }
                    for (code[j..i]) |push| mixed.items[try nodes_map.get(push.arg)] = true;
                }
            },
            else => {},
        }
    }
    var work: std.ArrayList(u32) = .empty;
    for (mixed.items, 0..) |o, i| if (o and first.items[i] != nil) {
        try work.append(a, @intCast(i));
    };
    while (work.pop()) |src| {
        var k = first.items[src];
        while (k != nil) : (k = edges.items[k].next) {
            const dst = edges.items[k].dst;
            if (mixed.items[dst]) continue;
            mixed.items[dst] = true;
            try work.append(a, dst);
        }
    }
    // A column's first representation can reuse its original heap slot.
    // Mixed columns acquire an additional array for each other used type.
    const Slot = struct { by_type: [kinds.len]?Sym = @splat(null), used: bool = false };
    const slots = try a.alloc(Slot, t.frame_columns.items.len);
    @memset(slots, .{});
    var available: [kinds.len]bool = undefined;
    for (&available, signatures) |*ok, s| ok.* = udon.nodes.isType(s.array) and udon.nodes.exists(s.get) and udon.nodes.exists(s.set) and udon.nodes.exists(s.ctor);
    for (sites.items) |site| {
        const k: usize = @intFromEnum(types[site.value]);
        const repr = if (mixed.items[site.node] or !available[k]) 0 else k;
        const sig = signatures[repr];
        const slot = &slots[site.index];
        if (slot.by_type[repr] == null) {
            if (!slot.used) {
                const old = t.frame_columns.items[site.index];
                t.a.vars.items[old].type_name = sig.array;
                slot.by_type[repr] = old;
                slot.used = true;
            } else slot.by_type[repr] = try t.a.declare(.{ .name = try t.name("__frame{d}_{s}", .{ site.index, sig.scalar }), .type_name = sig.array });
        }
        code[site.pc - 3].arg = slot.by_type[repr].?;
        code[site.pc].arg = try t.a.internExtern(if (site.get) sig.get else sig.set);
    }
    for (slots) |slot| {
        for (slot.by_type, signatures) |s, sig| if (s) |sym| try t.a.call(sig.ctor, &.{ depth, sym });
    }
}
