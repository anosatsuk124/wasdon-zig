//! Choose the representation of connected integer expressions and locals.
//! A web pays for a conversion at each signed boundary and earns the
//! difference between the signed expansion and native unsigned operators.
const std = @import("std");
const wasm = @import("wasm");
const I = wasm.Instruction;
const Ty = wasm.types.ValType;
const A = std.mem.Allocator;

const Node = struct { parent: usize, score: i64 = 0 };
const Value = struct { node: ?usize = null, cheap: bool = false, literal: bool = false, numeric: bool = false };
const Stack = std.ArrayList(Value);

const Model = struct {
    a: A,
    nodes: std.ArrayList(Node) = .empty,
    types: []const Ty,
    params: usize,
    handles: []bool,
    fixed: ?[]const bool = null,
    copies: std.ArrayList(struct { src: usize, dst: usize }) = .empty,

    fn root(m: *Model, i: usize) usize {
        var n = i;
        while (m.nodes.items[n].parent != n) {
            m.nodes.items[n].parent = m.nodes.items[m.nodes.items[n].parent].parent;
            n = m.nodes.items[n].parent;
        }
        return n;
    }

    fn charge(m: *Model, v: Value, cost: i64) void {
        if (v.node) |i| m.nodes.items[m.root(i)].score += cost;
    }

    fn connect(m: *Model, node: usize, v: Value, weight: i64) void {
        const dst = m.root(node);
        if (v.node) |n| {
            const src = m.root(n);
            if (src != dst) {
                m.nodes.items[dst].score += m.nodes.items[src].score;
                m.nodes.items[src].parent = dst;
            }
        } else if (!v.cheap) m.nodes.items[dst].score -= 3 * weight;
    }

    fn local(m: *Model, i: u32) Value {
        if (m.fixed) |excluded| if (i < excluded.len and excluded[i]) return .{};
        return if (i >= m.params and i < m.types.len and (m.types[i] == .i32 or m.types[i] == .i64)) .{ .node = i } else .{};
    }

    fn pop(s: *Stack) Value {
        return s.pop() orelse .{};
    }

    fn boundary(m: *Model, s: *Stack, w: i64) void {
        for (s.items) |v| m.charge(v, -3 * w);
        s.clearRetainingCapacity();
    }

    fn scan(m: *Model, body: []const I, w: i64) A.Error!void {
        var s: Stack = .empty;
        defer s.deinit(m.a);
        for (body) |op| {
            const value: Value = switch (op) {
                .i32_const, .i64_const => .{ .cheap = true, .literal = true },
                .local_get => |i| m.local(i),
                .local_set, .local_tee => |i| blk: {
                    const v = pop(&s);
                    const dst = m.local(i);
                    if (dst.node) |n| {
                        m.connect(n, v, w);
                        if (m.fixed == null) {
                            if (v.node) |src| {
                                if (src < m.types.len) try m.copies.append(m.a, .{ .src = src, .dst = n });
                            } else if (!v.cheap and !v.numeric) m.handles[n] = true;
                        }
                    } else m.charge(v, -3 * w);
                    if (op == .local_set) continue;
                    break :blk dst;
                },
                .global_get, .f32_const, .f64_const, .memory_size => .{},
                .i32_eqz, .i64_eqz => blk: {
                    _ = pop(&s);
                    break :blk .{ .numeric = true };
                },
                .br_if, .drop => {
                    _ = pop(&s);
                    continue;
                },
                .global_set => {
                    m.charge(pop(&s), -3 * w);
                    continue;
                },
                .nop => continue,
                .i32_load, .i64_load, .i32_load8_u, .i64_load8_u, .i64_load32_u => blk: {
                    m.charge(pop(&s), -3 * w);
                    break :blk .{ .cheap = true };
                },
                .i32_store, .i32_store8, .i32_store16, .i64_store, .i64_store32, .i64_store16, .i64_store8 => {
                    _ = pop(&s);
                    m.charge(pop(&s), -3 * w);
                    continue;
                },
                .i64_extend_i32_u => blk: {
                    m.charge(pop(&s), w);
                    break :blk .{ .cheap = true };
                },
                .i32_add, .i64_add, .i32_sub, .i64_sub, .i32_mul, .i64_mul, .i32_and, .i64_and, .i32_or, .i64_or, .i32_xor, .i64_xor, .i32_shl, .i64_shl, .i32_shr_u, .i64_shr_u, .i32_rotr, .i64_rotr, .i32_rotl, .i64_rotl, .i32_div_u, .i64_div_u, .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u, .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u, .i32_eq, .i64_eq, .i32_ne, .i64_ne => blk: {
                    const b = pop(&s);
                    const a = pop(&s);
                    const n = m.nodes.items.len;
                    const shift = switch (op) {
                        .i32_shl, .i64_shl, .i32_shr_u, .i64_shr_u, .i32_rotr, .i64_rotr, .i32_rotl, .i64_rotl => true,
                        else => false,
                    };
                    const win: i64 = switch (op) {
                        .i32_shr_u, .i64_shr_u => if (b.literal) 1 else 4,
                        .i32_rotr, .i64_rotr, .i32_rotl, .i64_rotl => 1,
                        .i32_div_u => 4,
                        .i64_div_u => 12,
                        .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u, .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u => if (b.literal or a.literal) 1 else 2,
                        else => 0,
                    };
                    try m.nodes.append(m.a, .{ .parent = n, .score = w * win });
                    m.connect(n, a, w);
                    if (shift) m.charge(b, -3 * w) else m.connect(n, b, w);
                    break :blk switch (op) {
                        .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u, .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u, .i32_eq, .i64_eq, .i32_ne, .i64_ne => .{ .numeric = true },
                        else => .{ .node = n },
                    };
                },
                .block, .loop => |b| blk: {
                    try m.scan(b.body, if (op == .loop) @min(w * 8, 4096) else w);
                    if (b.bt == .empty) continue;
                    break :blk .{};
                },
                .if_ => |b| blk: {
                    m.charge(pop(&s), -3 * w);
                    try m.scan(b.then_body, w);
                    if (b.else_body) |other| try m.scan(other, w);
                    if (b.bt == .empty) continue;
                    break :blk .{};
                },
                else => {
                    m.boundary(&s, w);
                    continue;
                },
            };
            try s.append(m.a, value);
        }
        m.boundary(&s, w);
    }
};

pub fn select(a: A, params: usize, types: []const Ty, body: []const I, handles: bool, bools: []const bool, bytes: []const bool) ![]bool {
    const tainted = try a.alloc(bool, types.len);
    @memset(tainted, false);
    var m = Model{ .a = a, .params = params, .types = types, .handles = tainted };
    defer m.nodes.deinit(a);
    defer m.copies.deinit(a);
    for (0..types.len) |i| try m.nodes.append(a, .{ .parent = i });
    if (handles) {
        try m.scan(body, 1);
        var changed = true;
        while (changed) {
            changed = false;
            for (m.copies.items) |edge| {
                if (tainted[edge.src] and !tainted[edge.dst]) {
                    tainted[edge.dst] = true;
                    changed = true;
                }
            }
        }
        m.nodes.shrinkRetainingCapacity(types.len);
        for (m.nodes.items, 0..) |*node, i| node.* = .{ .parent = i };
    }
    // A fixed-representation neighbour incurs a boundary cost at every
    // use. Excluding it only after scoring would credit the rest of its
    // web with savings that the emitted code cannot realize.
    for (tainted, types, bools, bytes) |*excluded, ty, boolean, byte|
        excluded.* = (excluded.* and ty == .i32) or boolean or byte;
    m.fixed = tainted;
    try m.scan(body, 1);
    const result = try a.alloc(bool, types.len);
    for (result, 0..) |*v, i| v.* = !tainted[i] and m.nodes.items[m.root(i)].score > 0;
    return result;
}
