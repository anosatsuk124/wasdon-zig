//! Shared traversal for the Wasm pre-passes. Preserve instruction identity in
//! unchanged subtrees. Clones get distinct instruction addresses for CFG facts.
const std = @import("std");
const wasm = @import("wasm");
pub const I = wasm.Instruction;
pub const A = std.mem.Allocator;
pub const List = std.ArrayList(I);
pub const Code = wasm.module.Code;

pub fn count(body: []const I) usize {
    var n = body.len;
    for (body) |ins| switch (ins) {
        .block, .loop => |b| n += count(b.body),
        .if_ => |b| n += count(b.then_body) + if (b.else_body) |e| count(e) else 0,
        else => {},
    };
    return n;
}

pub fn localCount(code: Code, params: usize) usize {
    var n = params;
    for (code.locals) |g| n += g.count;
    return n;
}

pub const Site = struct {
    body: []const I,
    index: usize,
    parent: ?*const Site,
    depth: u32,
    in_loop: bool,
    tail: bool,
};

/// Visit children first. A visitor can expand one instruction, keeping the
/// surrounding lexical path available for branch targets and preheaders.
pub fn rewrite(a: A, ctx: anytype, body: []const I, parent: ?*const Site) A.Error![]const I {
    var out: List = .empty;
    var changed = false;
    for (body, 0..) |original, i| {
        const site: Site = .{
            .body = body,
            .index = i,
            .parent = parent,
            .depth = if (parent) |p| p.depth + 1 else 0,
            .in_loop = if (parent) |p| p.in_loop or p.body[p.index] == .loop else false,
            .tail = if (i + 1 == body.len) parent == null or parent.?.tail else body[i + 1] == .return_,
        };
        var op = original;
        var child_changed = false;
        switch (op) {
            .loop, .block => |*b| {
                const child = try rewrite(a, ctx, b.body, &site);
                child_changed = child.ptr != b.body.ptr;
                b.body = child;
            },
            .if_ => |*b| {
                const t = try rewrite(a, ctx, b.then_body, &site);
                child_changed = t.ptr != b.then_body.ptr;
                b.then_body = t;
                if (b.else_body) |e| {
                    b.else_body = try rewrite(a, ctx, e, &site);
                    child_changed = child_changed or b.else_body.?.ptr != e.ptr;
                }
            },
            else => {},
        }
        var replacement: List = .empty;
        const replaced = try ctx.visit(a, site, op, &replacement);
        if (!changed) {
            if (!child_changed and !replaced) continue;
            try out.appendSlice(a, body[0..i]);
            changed = true;
        }
        if (replaced) try out.appendSlice(a, replacement.items) else try out.append(a, op);
    }
    return if (changed) out.items else body;
}

pub fn get(l: u32) I {
    return .{ .local_get = l };
}
pub fn set(l: u32) I {
    return .{ .local_set = l };
}
pub fn literal(v: i32) I {
    return .{ .i32_const = v };
}

pub fn writes(ins: I, l: u32) bool {
    return switch (ins) {
        .local_set, .local_tee => |v| v == l,
        else => false,
    };
}

pub fn written(body: []const I, local: u32) bool {
    return wasm.instruction.any(body, local, struct {
        fn visit(l: u32, op: I) bool {
            return writes(op, l);
        }
    }.visit);
}

pub const Step = struct { local: u32, delta: i32 };

pub fn stepAt(s: []const I) ?Step {
    if (s.len < 4) return null;
    const l = switch (s[3]) {
        .local_set, .local_tee => |l| l,
        else => return null,
    };
    const delta = if (s[0] == .local_get and s[0].local_get == l and s[1] == .i32_const) switch (s[2]) {
        .i32_add => s[1].i32_const,
        .i32_sub => -%s[1].i32_const,
        else => return null,
    } else if (s[1] == .local_get and s[1].local_get == l and s[0] == .i32_const and s[2] == .i32_add)
        s[0].i32_const
    else
        return null;
    return if (delta != 0) .{ .local = l, .delta = delta } else null;
}

// Internal joins stay in their copy. An exit/continue that crosses a copy
// would need a different target after peeling, so leave that loop scalar.
pub fn localControl(body: []const I, depth: u32, allow_loops: bool) bool {
    for (body) |op| switch (op) {
        .call, .call_indirect => return false,
        .loop => |b| if (!allow_loops or !localControl(b.body, depth + 1, allow_loops)) return false,
        .br, .br_if => |d| if (d >= depth) return false,
        .br_table => |b| {
            if (b.default >= depth) return false;
            for (b.labels) |d| if (d >= depth) return false;
        },
        .block => |b| if (!localControl(b.body, depth + 1, allow_loops)) return false,
        .if_ => |b| {
            if (!localControl(b.then_body, depth + 1, allow_loops)) return false;
            if (b.else_body) |e| if (!localControl(e, depth + 1, allow_loops)) return false;
        },
        else => {},
    };
    return true;
}
