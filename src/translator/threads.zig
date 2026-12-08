//! Atomic lowering for the single-thread and cooperative execution modes.
//!
//! `singleThread` rewrites the 0xFE prefix into ordinary Wasm operations
//! without scheduling overhead. `cooperative` reuses the same RMW
//! expansions, checks alignment, and represents blocking operations and
//! preemption checkpoints as calls into the emitted scheduler.

const std = @import("std");
const wasm = @import("wasm");

const I = wasm.Instruction;
const MemArg = wasm.instruction.MemArg;
const Module = wasm.Module;
const wasi = @import("wasi.zig");

/// Real call sites make suspension visible to operand flushing, liveness,
/// indirect dispatch and the frame planner. Their bodies are emitted by
/// scheduler.zig. The linker appends them after the original functions.
pub const Builtin = enum(u32) {
    tick,
    yield,
    spawn,
    wait32,
    wait64,
    notify,

    fn signature(b: Builtin) wasm.types.FuncType {
        return .{
            .params = switch (b) {
                .tick, .yield => &.{},
                .spawn => &.{.i32},
                .notify => &.{ .i32, .i32 },
                .wait32 => &.{ .i32, .i32, .i64 },
                .wait64 => &.{ .i32, .i64, .i64 },
            },
            .results = if (b == .tick) &.{} else &.{.i32},
        };
    }
};

pub const Linked = struct { mod: Module, first: u32 };

pub fn cooperative(arena: std.mem.Allocator, mod: Module) !Linked {
    var imports: u32 = 0;
    for (mod.imports) |imp| imports += @intFromBool(imp.desc == .func);
    const first: u32 = imports + @as(u32, @intCast(mod.codes.len));
    const remap = try arena.alloc(u32, imports);
    var index: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc != .func) continue;
        const builtin: ?Builtin = if (wasi.isSpawn(imp)) .spawn else if (wasi.matches("wasi_snapshot_preview1.sched_yield", imp)) .yield else null;
        remap[index] = if (builtin) |b| first + @intFromEnum(b) else index;
        index += 1;
    }
    const builtins = std.enums.values(Builtin);
    const types = try arena.alloc(wasm.types.FuncType, mod.types_.len + builtins.len);
    const funcs = try arena.alloc(u32, mod.funcs.len + builtins.len);
    const codes = try arena.alloc(wasm.module.Code, mod.codes.len + builtins.len);
    @memcpy(types[0..mod.types_.len], mod.types_);
    @memcpy(funcs[0..mod.funcs.len], mod.funcs);
    for (builtins, 0..) |b, i| {
        types[mod.types_.len + i] = b.signature();
        funcs[mod.funcs.len + i] = @intCast(mod.types_.len + i);
        codes[mod.codes.len + i] = .{ .locals = &.{}, .body = &.{} };
    }
    const groups = scratchGroups(mod.usesMemory64());
    for (mod.codes, mod.funcs, codes[0..mod.codes.len]) |code, f, *dst| {
        var n: u32 = @intCast(types[f].params.len);
        for (code.locals) |g| n += g.count;
        dst.locals = if (has(code.body)) try std.mem.concat(arena, wasm.module.LocalGroup, &.{ code.locals, &groups }) else code.locals;
        const ctx: Rewrite = .{ .arena = arena, .first = first, .memory64 = mod.usesMemory64(), .remap = remap, .s = Scratch.at(n) };
        dst.body = try wasm.instruction.rewriteWithLoopPrefix(arena, code.body, &ctx, Rewrite.instruction, ctx.call(.tick));
    }
    var out = mod;
    out.types_ = types;
    out.codes = codes;
    out.funcs = funcs;
    const exports = try arena.dupe(wasm.module.Export, mod.exports);
    for (exports) |*e| if (e.desc == .func and e.desc.func < imports) {
        e.desc.func = remap[e.desc.func];
    };
    out.exports = exports;
    const elements = try arena.dupe(wasm.module.Element, mod.elements);
    for (elements) |*e| e.init = try wasm.instruction.mapFunctionIndices(arena, e.init, @as([]const u32, remap), true, mapped);
    const globals = try arena.dupe(wasm.module.Global, mod.globals);
    for (globals) |*g| g.init = try wasm.instruction.mapFunctionIndices(arena, g.init, @as([]const u32, remap), true, mapped);
    out.globals = globals;
    out.elements = elements;
    return .{ .mod = out, .first = first };
}

fn mapped(remap: []const u32, f: u32) u32 {
    return if (f < remap.len) remap[f] else f;
}

const Rewrite = struct {
    memory64: bool,
    arena: std.mem.Allocator,
    first: u32,
    remap: []const u32,
    s: Scratch,

    fn call(r: *const Rewrite, b: Builtin) I {
        return .{ .call = r.first + @intFromEnum(b) };
    }

    fn instruction(r: *const Rewrite, ins: I, out: *std.ArrayList(I), arena: std.mem.Allocator) error{OutOfMemory}!void {
        switch (ins) {
            .atomic => |a| try r.atomic(a, out),
            inline .call, .return_call, .ref_func => |f, tag| try out.append(arena, @unionInit(I, @tagName(tag), mapped(r.remap, f))),
            else => try out.append(arena, ins),
        }
    }

    fn atomic(r: *const Rewrite, a: wasm.instruction.Atomic, out: *std.ArrayList(I)) !void {
        if (a.op == 3) return; // fence
        if (a.op >= 0x10) {
            try out.append(r.arena, r.call(.tick));
            return expand(r.arena, out, a, r.s);
        }
        const size: i32 = if (a.op == 2) 8 else 4;
        const w = @intFromBool(a.op == 2);
        const args: []const u32 = if (a.op == 0) &.{r.s.value[0]} else &.{ r.s.expected[w], r.s.old[1] };
        var i = args.len;
        while (i > 0) {
            i -= 1;
            try out.append(r.arena, .{ .local_set = args[i] });
        }
        const trap: I = .{ .if_ = .{ .bt = .empty, .then_body = &.{.unreachable_}, .else_body = null } };
        // A futex key is a byte-array index. Prove that the entire sum
        // fits before narrowing a memory64 base or adding the offset.
        if (a.memarg.offset > std.math.maxInt(i32)) {
            try out.append(r.arena, .unreachable_);
            return;
        }
        const offset: i32 = @intCast(a.memarg.offset);
        if (r.memory64 or offset != 0) {
            const limit = std.math.maxInt(i32) - offset;
            try out.appendSlice(r.arena, &.{ .{ .local_tee = r.s.addr }, if (r.memory64) .{ .i64_const = limit } else .{ .i32_const = limit }, if (r.memory64) .i64_gt_u else .i32_gt_u, trap, .{ .local_get = r.s.addr } });
        }
        if (r.memory64) try out.append(r.arena, .i32_wrap_i64);
        if (offset != 0) try out.appendSlice(r.arena, &.{ .{ .i32_const = offset }, .i32_add });
        try out.appendSlice(r.arena, &.{ .{ .local_tee = r.s.old[0] }, .{ .i32_const = size - 1 }, .i32_and, trap, .{ .local_get = r.s.old[0] } });
        for (args) |arg| try out.append(r.arena, .{ .local_get = arg });
        try out.append(r.arena, r.call(switch (a.op) {
            0 => .notify,
            1 => .wait32,
            else => .wait64,
        }));
    }
};

fn scratchGroups(memory64: bool) [3]wasm.module.LocalGroup {
    return .{ .{ .count = 1, .ty = if (memory64) .i64 else .i32 }, .{ .count = 3, .ty = .i32 }, .{ .count = 3, .ty = .i64 } };
}

/// Scratch locals appended to a function that uses atomics.
const Scratch = struct {
    addr: u32,
    /// By type (`i32`, `i64`): the operand, the expected value, the value
    /// that was in memory.
    value: [2]u32,
    expected: [2]u32,
    old: [2]u32,

    fn at(first: u32) Scratch {
        return .{ .addr = first, .value = .{ first + 1, first + 4 }, .expected = .{ first + 2, first + 5 }, .old = .{ first + 3, first + 6 } };
    }
};

/// The access an atomic instruction makes: operand type and width in
/// bytes. The seven variants come in the same order in every group of
/// opcodes.
const Access = struct {
    wide: bool,
    size: u8,

    const order = [_]Access{
        .{ .wide = false, .size = 4 }, .{ .wide = true, .size = 8 },
        .{ .wide = false, .size = 1 }, .{ .wide = false, .size = 2 },
        .{ .wide = true, .size = 1 },  .{ .wide = true, .size = 2 },
        .{ .wide = true, .size = 4 },
    };

    fn load(a: Access, m: MemArg) I {
        return switch (a.size) {
            1 => if (a.wide) .{ .i64_load8_u = m } else .{ .i32_load8_u = m },
            2 => if (a.wide) .{ .i64_load16_u = m } else .{ .i32_load16_u = m },
            4 => if (a.wide) .{ .i64_load32_u = m } else .{ .i32_load = m },
            else => .{ .i64_load = m },
        };
    }

    fn store(a: Access, m: MemArg) I {
        return switch (a.size) {
            1 => if (a.wide) .{ .i64_store8 = m } else .{ .i32_store8 = m },
            2 => if (a.wide) .{ .i64_store16 = m } else .{ .i32_store16 = m },
            4 => if (a.wide) .{ .i64_store32 = m } else .{ .i32_store = m },
            else => .{ .i64_store = m },
        };
    }

    /// Bits of the operand type the access does not cover, or null.
    fn mask(a: Access) ?I {
        const full: u8 = if (a.wide) 8 else 4;
        if (a.size == full) return null;
        const bits = (@as(u64, 1) << @intCast(@as(u32, a.size) * 8)) - 1;
        return if (a.wide) .{ .i64_const = @intCast(bits) } else .{ .i32_const = @intCast(bits) };
    }
};

const Rmw = enum { add, sub, and_, or_, xor, xchg };

fn operator(op: Rmw, wide: bool) ?I {
    return switch (op) {
        .add => if (wide) .i64_add else .i32_add,
        .sub => if (wide) .i64_sub else .i32_sub,
        .and_ => if (wide) .i64_and else .i32_and,
        .or_ => if (wide) .i64_or else .i32_or,
        .xor => if (wide) .i64_xor else .i32_xor,
        .xchg => null,
    };
}

fn has(body: []const I) bool {
    return wasm.instruction.any(body, {}, struct {
        fn found(_: void, ins: I) bool {
            return ins == .atomic;
        }
    }.found);
}

/// True if any function of the module uses the threads proposal.
pub fn used(mod: Module) bool {
    for (mod.codes) |code| if (has(code.body)) return true;
    return false;
}

/// The module with every atomic instruction replaced by what it does on
/// one thread.
pub fn singleThread(arena: std.mem.Allocator, mod: Module) error{OutOfMemory}!Module {
    const codes = try arena.dupe(wasm.module.Code, mod.codes);
    const groups = scratchGroups(mod.usesMemory64());
    for (codes, mod.funcs) |*code, type_index| {
        if (!has(code.body)) continue;
        var first: u32 = @intCast(mod.types_[type_index].params.len);
        for (code.locals) |g| first += g.count;
        const locals = try arena.alloc(wasm.module.LocalGroup, code.locals.len + groups.len);
        @memcpy(locals[0..code.locals.len], code.locals);
        @memcpy(locals[code.locals.len..], &groups);
        code.* = .{ .locals = locals, .body = try wasm.instruction.rewrite(arena, code.body, Scratch.at(first), replace) };
    }
    var out = mod;
    out.codes = codes;
    return out;
}

fn replace(s: Scratch, ins: I, out: *std.ArrayList(I), arena: std.mem.Allocator) error{OutOfMemory}!void {
    if (ins == .atomic) try expand(arena, out, ins.atomic, s) else try out.append(arena, ins);
}

fn expand(arena: std.mem.Allocator, out: *std.ArrayList(I), a: wasm.instruction.Atomic, s: Scratch) error{OutOfMemory}!void {
    var m = a.memarg;
    m.atomic = true;
    switch (a.op) {
        // notify(address, count) → number of threads woken
        0x00 => try out.appendSlice(arena, &.{ .drop, .{ .i32_load = m }, .drop, .{ .i32_const = 0 } }),
        // wait(address, expected, timeout) → 1 not equal, 2 timed out
        0x01, 0x02 => {
            const wide = a.op == 0x02;
            const w = @intFromBool(wide);
            const forever = try arena.dupe(I, &.{.unreachable_});
            const timed_out = try arena.dupe(I, &.{
                .{ .local_get = s.value[1] },                                           .{ .i64_const = 0 }, .i64_lt_s,
                .{ .if_ = .{ .bt = .empty, .then_body = forever, .else_body = null } }, .{ .i32_const = 2 },
            });
            const not_equal = try arena.dupe(I, &.{.{ .i32_const = 1 }});
            try out.appendSlice(arena, &.{
                .{ .local_set = s.value[1] },
                .{ .local_set = s.expected[w] },
                if (wide) .{ .i64_load = m } else .{ .i32_load = m },
                .{ .local_get = s.expected[w] },
                if (wide) .i64_ne else .i32_ne,
                .{ .if_ = .{ .bt = .{ .value = .i32 }, .then_body = not_equal, .else_body = timed_out } },
            });
        },
        // fence
        0x03 => {},
        0x10...0x16 => try out.append(arena, Access.order[a.op - 0x10].load(m)),
        0x17...0x1D => try out.append(arena, Access.order[a.op - 0x17].store(m)),
        // rmw(address, operand) → the value that was there
        0x1E...0x47 => {
            const acc = Access.order[(a.op - 0x1E) % 7];
            const op: Rmw = @enumFromInt((a.op - 0x1E) / 7);
            const w = @intFromBool(acc.wide);
            try out.appendSlice(arena, &.{
                .{ .local_set = s.value[w] }, .{ .local_tee = s.addr }, acc.load(m),
                .{ .local_set = s.old[w] },   .{ .local_get = s.addr },
            });
            if (operator(op, acc.wide)) |f| {
                try out.appendSlice(arena, &.{ .{ .local_get = s.old[w] }, .{ .local_get = s.value[w] }, f });
            } else {
                try out.append(arena, .{ .local_get = s.value[w] });
            }
            try out.appendSlice(arena, &.{ acc.store(a.memarg), .{ .local_get = s.old[w] } });
        },
        // cmpxchg(address, expected, replacement) → the value that was there
        0x48...0x4E => {
            const acc = Access.order[a.op - 0x48];
            const w = @intFromBool(acc.wide);
            try out.appendSlice(arena, &.{
                .{ .local_set = s.value[w] },    .{ .local_set = s.expected[w] }, .{ .local_tee = s.addr },
                acc.load(m),                     .{ .local_set = s.old[w] },
                // memory = old == expected ? replacement : old
                     .{ .local_get = s.addr },
                .{ .local_get = s.value[w] },    .{ .local_get = s.old[w] },      .{ .local_get = s.old[w] },
                .{ .local_get = s.expected[w] },
            });
            // Only the bytes the access covers take part in the comparison.
            if (acc.mask()) |bits| try out.appendSlice(arena, &.{ bits, if (acc.wide) .i64_and else .i32_and });
            try out.appendSlice(arena, &.{ if (acc.wide) .i64_eq else .i32_eq, .select, acc.store(a.memarg), .{ .local_get = s.old[w] } });
        },
        else => unreachable, // the parser rejects other sub-opcodes
    }
}
