//! Keep a low-word shadow for i64 locals whose low word is read repeatedly
//! across basic blocks. Place the projection at the reaching definition.
//! All paths, including loop backedges and recursive calls, then observe
//! the matching value. Full-width readers still see the original local.
const std = @import("std");
const wasm = @import("wasm");
const I = wasm.Instruction;
const A = std.mem.Allocator;

const Local = struct {
    wide: bool = false,
    other_reads: bool = false,
    reads: u64 = 0,
    writes: u64 = 0,
    shadow: ?u32 = null,
};

fn count(body: []const I, ls: []Local, weight: u64) void {
    for (body, 0..) |ins, i| switch (ins) {
        .try_, .try_table => |b| {
            count(b.body, ls, weight);
            for (b.catches) |c| if (c.target == .body) count(c.target.body, ls, weight);
        },
        .block => |b| count(b.body, ls, weight),
        .loop => |b| count(b.body, ls, @min(256, weight * 4)),
        .if_ => |b| {
            count(b.then_body, ls, weight);
            if (b.else_body) |e| count(e, ls, weight);
        },
        .local_get, .local_set, .local_tee => |l| {
            if (l >= ls.len or !ls[l].wide) continue;
            if (ins != .local_get) ls[l].writes += weight;
            if (ins != .local_set) {
                if (i + 1 < body.len and body[i + 1] == .i32_wrap_i64) ls[l].reads += weight else ls[l].other_reads = true;
            }
        },
        .return_, .return_call, .return_call_indirect, .unreachable_ => return,
        else => {},
    };
}

fn rewrite(a: A, body: []const I, ls: []const Local) A.Error![]const I {
    var out: std.ArrayList(I) = .empty;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        var op = body[i];
        switch (op) {
            .try_, .try_table => |*b| {
                b.body = try rewrite(a, b.body, ls);
                const catches = try a.dupe(wasm.instruction.Catch, b.catches);
                for (catches) |*c| if (c.target == .body) {
                    c.target.body = try rewrite(a, c.target.body, ls);
                };
                b.catches = catches;
            },
            .block, .loop => |*b| b.body = try rewrite(a, b.body, ls),
            .if_ => |*b| {
                b.then_body = try rewrite(a, b.then_body, ls);
                if (b.else_body) |e| b.else_body = try rewrite(a, e, ls);
            },
            .local_get, .local_set, .local_tee => |l| if (l < ls.len and ls[l].shadow != null) {
                const shadow = ls[l].shadow.?;
                const wraps = op != .local_set and i + 1 < body.len and body[i + 1] == .i32_wrap_i64;
                if (op == .local_get and wraps) {
                    op = .{ .local_get = shadow };
                    i += 1;
                } else if (op != .local_get) {
                    if (ls[l].other_reads) try out.append(a, .{ .local_tee = l });
                    try out.append(a, .i32_wrap_i64);
                    if (wraps) {
                        op = .{ .local_tee = shadow };
                        i += 1;
                    } else if (op == .local_set) {
                        op = .{ .local_set = shadow };
                    } else {
                        try out.append(a, .{ .local_set = shadow });
                        op = .{ .local_get = l };
                    }
                }
            },
            else => {},
        }
        try out.append(a, op);
    }
    return out.items;
}

pub fn optimize(a: A, code: wasm.module.Code, params: []const wasm.types.ValType) A.Error!wasm.module.Code {
    var n = params.len;
    for (code.locals) |g| n += g.count;
    if (n >= std.math.maxInt(u32) / 2) return code;
    const ls = try a.alloc(Local, n);
    @memset(ls, .{});
    for (params, 0..) |ty, i| ls[i] = .{ .wide = ty == .i64, .writes = 1 };
    var at = params.len;
    for (code.locals) |g| {
        for (ls[at..][0..g.count]) |*l| l.wide = g.ty == .i64;
        at += g.count;
    }
    count(code.body, ls, 1);
    var extra: u32 = 0;
    for (ls) |*l| {
        // Each definition needs a projection. A loop-invariant definition
        // can pay for itself in one loop even with a single static read.
        if (l.reads < 2 or l.reads <= l.writes) continue;
        l.shadow = @as(u32, @intCast(n)) + extra;
        extra += 1;
    }
    if (extra == 0) return code;
    var out: std.ArrayList(I) = .empty;
    for (ls[0..params.len], 0..) |l, i| if (l.shadow) |s| {
        try out.appendSlice(a, &.{ .{ .local_get = @intCast(i) }, .i32_wrap_i64, .{ .local_set = s } });
    };
    try out.appendSlice(a, try rewrite(a, code.body, ls));
    const locals = try a.alloc(wasm.module.LocalGroup, code.locals.len + 1);
    @memcpy(locals[0..code.locals.len], code.locals);
    locals[code.locals.len] = .{ .ty = .i32, .count = extra };
    return .{ .body = out.items, .locals = locals };
}
