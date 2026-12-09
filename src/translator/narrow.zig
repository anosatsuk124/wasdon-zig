//! Plan low-word operations on a single-use Wasm operand tree. A bitwise
//! operation, sum, difference or product commutes with reduction modulo
//! 2^32. Preserve evaluation order and keep expensive wide producers when
//! distributing a wrap would introduce two independent wide conversions.
const std = @import("std");
const wasm = @import("wasm");
const I = wasm.Instruction;
const Allocator = std.mem.Allocator;
const Code = wasm.module.Code;

const Plan = struct {
    // Bound work on adversarially deep trees. Failing to form a plan keeps
    // the original instructions, including any trapping loads.
    remaining: usize = 48,
    actions: [48]Action = undefined,
    len: usize = 0,
    wraps: usize = 0,
    const Action = struct { index: usize, op: I, wrap: bool = false };

    fn replace(p: *Plan, index: usize, op: I, wrap: bool) void {
        p.actions[p.len] = .{ .index = index, .op = op, .wrap = wrap };
        p.len += 1;
        p.wraps += @intFromBool(wrap);
    }

    fn take(p: *Plan, input: []const I, end: *usize) ?I {
        if (end.* == 0 or p.remaining == 0) return null;
        p.remaining -= 1;
        end.* -= 1;
        return input[end.*];
    }

    /// Skip a load address (i32 or i64) or the i32 input of an extension.
    /// Its evaluation, including an unaligned or trapping read, stays put.
    fn skip(p: *Plan, input: []const I, end: *usize) bool {
        const ins = p.take(input, end) orelse return false;
        return switch (ins) {
            .local_get, .global_get, .i32_const, .i64_const => true,
            .i32_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i32_wrap_i64, .i64_load, .i64_load32_s, .i64_load32_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u => p.skip(input, end),
            .i32_add, .i32_sub, .i32_mul, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_u, .i32_shr_s => p.skip(input, end) and p.skip(input, end),
            else => false,
        };
    }

    fn narrow(p: *Plan, input: []const I, end: *usize) bool {
        const ins = p.take(input, end) orelse return false;
        const i = end.*;
        switch (ins) {
            .local_get, .global_get => p.replace(i, ins, true),
            .i64_const => |v| p.replace(i, .{ .i32_const = @truncate(v) }, false),
            .i64_extend_i32_s, .i64_extend_i32_u => {
                p.replace(i, .nop, false);
                return p.skip(input, end);
            },
            .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .i64_load => |m| {
                const op: I = switch (ins) {
                    .i64_load8_s => .{ .i32_load8_s = m },
                    .i64_load8_u => .{ .i32_load8_u = m },
                    .i64_load16_s => .{ .i32_load16_s = m },
                    .i64_load16_u => .{ .i32_load16_u = m },
                    .i64_load32_s, .i64_load32_u => .{ .i32_load = m },
                    else => ins,
                };
                p.replace(i, op, ins == .i64_load);
                return p.skip(input, end);
            },
            .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl => {
                const op: I = switch (ins) {
                    .i64_add => .i32_add,
                    .i64_sub => .i32_sub,
                    .i64_mul => .i32_mul,
                    .i64_and => .i32_and,
                    .i64_or => .i32_or,
                    .i64_xor => .i32_xor,
                    else => .i32_shl,
                };
                p.replace(i, op, false);
                if (ins == .i64_shl) {
                    // A 32-bit shift masks by 31; a wide shift masks by 63.
                    const n = p.take(input, end) orelse return false;
                    if (n != .i64_const or n.i64_const & 63 >= 32) return false;
                    p.replace(end.*, .{ .i32_const = @intCast(n.i64_const & 63) }, false);
                } else if (!p.narrow(input, end)) return false;
                return p.narrow(input, end);
            },
            else => return false,
        }
        return p.wraps <= 1;
    }
};

const Pass = struct {
    a: Allocator,
    first: u32,
    narrow_values: bool,
    reuse: bool,
    reuse_adds: bool,
    shadows: std.AutoHashMapUnmanaged(Expression, u32) = .empty,

    const Expression = struct { local: u32, addend: ?i32 };
    const Observed = struct { expression: Expression, generation: u32 };

    fn expression(p: *const Pass, body_: []const I, i: usize) ?Expression {
        if (p.reuse and body_[i] == .i32_wrap_i64 and i > 0 and body_[i - 1] == .local_get)
            return .{ .local = body_[i - 1].local_get, .addend = null };
        if (!p.reuse_adds or body_[i] != .i32_add or i < 2) return null;
        const lhs = body_[i - 2];
        const rhs = body_[i - 1];
        if (lhs == .local_get and rhs == .i32_const and rhs.i32_const != 0)
            return .{ .local = lhs.local_get, .addend = rhs.i32_const };
        if (rhs == .local_get and lhs == .i32_const and lhs.i32_const != 0)
            return .{ .local = rhs.local_get, .addend = lhs.i32_const };
        return null;
    }

    fn body(p: *Pass, input: []const I) Allocator.Error![]const I {
        var out: std.ArrayList(I) = .empty;
        for (input) |ins| {
            var op = ins;
            switch (op) {
                .block => |*b| b.body = try p.body(b.body),
                .loop => |*b| b.body = try p.body(b.body),
                .if_ => |*b| {
                    b.then_body = try p.body(b.then_body);
                    if (b.else_body) |e| b.else_body = try p.body(e);
                },
                .i32_wrap_i64 => if (p.narrow_values and out.items.len > 0) {
                    const last = out.items[out.items.len - 1];
                    // Extension cancellation does not require looking through
                    // the i32 operand (which can even be a call).
                    if (last == .i64_extend_i32_s or last == .i64_extend_i32_u) {
                        _ = out.pop();
                        continue;
                    }
                    if (last != .local_get and last != .global_get and last != .i64_load) {
                        var plan: Plan = .{};
                        var start = out.items.len;
                        if (plan.narrow(out.items, &start) and plan.wraps <= 1) {
                            for (plan.actions[0..plan.len]) |action| {
                                out.items[action.index] = action.op;
                                if (action.wrap) try out.insert(p.a, action.index + 1, .i32_wrap_i64);
                            }
                            continue;
                        }
                    }
                },
                else => {},
            }
            try out.append(p.a, op);
        }
        if (!p.reuse and !p.reuse_adds) return out.items;
        return p.cache(out.items);
    }

    /// Within a straight-line region a second projection observes the same
    /// low word until the local is assigned again. Insert a real Wasm
    /// local only when a reuse actually exists, so ordinary branch and
    /// recursive-call liveness also protect its lifetime.
    fn cache(p: *Pass, body_: []I) ![]const I {
        var first_read: std.AutoHashMapUnmanaged(Observed, usize) = .empty;
        defer first_read.deinit(p.a);
        var versions: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer versions.deinit(p.a);
        var tees: std.AutoHashMapUnmanaged(usize, u32) = .empty;
        defer tees.deinit(p.a);
        for (body_, 0..) |ins, i| {
            switch (ins) {
                .local_set, .local_tee => |l| {
                    const v = try versions.getOrPut(p.a, l);
                    v.value_ptr.* = if (v.found_existing) v.value_ptr.* + 1 else 1;
                },
                .block, .loop, .if_, .try_, .try_table, .throw_, .throw_ref, .rethrow, .br, .br_table, .return_, .return_call, .return_call_indirect, .unreachable_ => {
                    first_read.clearRetainingCapacity();
                    versions.clearRetainingCapacity();
                },
                else => {},
            }
            const expr = p.expression(body_, i) orelse continue;
            // Writes to a synthesized shadow are inserted after this scan.
            if (expr.local >= p.first) continue;
            const seen = try first_read.getOrPut(p.a, .{ .expression = expr, .generation = versions.get(expr.local) orelse 0 });
            if (!seen.found_existing) {
                seen.value_ptr.* = i;
                continue;
            }
            const shadow = try p.shadows.getOrPut(p.a, expr);
            if (!shadow.found_existing) shadow.value_ptr.* = p.first + p.shadows.count() - 1;
            try tees.put(p.a, seen.value_ptr.*, shadow.value_ptr.*);
            if (expr.addend != null) body_[i - 2] = .nop;
            body_[i - 1] = .nop;
            body_[i] = .{ .local_get = shadow.value_ptr.* };
        }
        if (tees.count() == 0) return body_;
        var out: std.ArrayList(I) = .empty;
        for (body_, 0..) |ins, i| {
            if (ins != .nop) try out.append(p.a, ins);
            if (tees.get(i)) |l| try out.append(p.a, .{ .local_tee = l });
        }
        return out.items;
    }
};

pub fn optimize(a: Allocator, code: Code, params: usize, narrow_values: bool, reuse: bool, reuse_adds: bool) !Code {
    var first = params;
    for (code.locals) |g| first += g.count;
    if (first >= std.math.maxInt(u32) / 2) return code;
    var pass: Pass = .{ .a = a, .first = @intCast(first), .narrow_values = narrow_values, .reuse = reuse, .reuse_adds = reuse_adds };
    const body = try pass.body(code.body);
    if (pass.shadows.count() == 0) return .{ .body = body, .locals = code.locals };
    const locals = try a.alloc(wasm.module.LocalGroup, code.locals.len + 1);
    @memcpy(locals[0..code.locals.len], code.locals);
    locals[code.locals.len] = .{ .ty = .i32, .count = pass.shadows.count() };
    return .{ .body = body, .locals = locals };
}
