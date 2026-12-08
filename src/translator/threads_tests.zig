const std = @import("std");
const wasm = @import("wasm");
const udon = @import("udon");
const h = @import("tests.zig");
const threads = @import("threads.zig");
const expectEqual = std.testing.expectEqual;
const I = wasm.Instruction;
const Code = wasm.module.Code;
const load32: I = .{ .i32_load = .{ .@"align" = 2, .offset = 0 } };
const store32: I = .{ .i32_store = .{ .@"align" = 2, .offset = 0 } };
const spawn: I = .{ .call = 0 };
const yield: I = .{ .call = 1 };
const globals = [_]wasm.module.Global{.{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{c32(17)} }};

fn c32(x: i32) I {
    return .{ .i32_const = x };
}
fn c64(x: i64) I {
    return .{ .i64_const = x };
}
fn local(i: u32) I {
    return .{ .local_get = i };
}
fn atom(op: u32) I {
    return .{ .atomic = .{ .op = op, .memarg = .{ .@"align" = if (op == 2) 3 else 2, .offset = 0 } } };
}
const notify = atom(0);
const wait32 = atom(1);
const wait64 = atom(2);
const atomic_store = atom(0x17);
const atomic_load = atom(0x10);
const atomic_add = atom(0x1e);
const cmpxchg = atom(0x48);

fn code(body: []const I) Code {
    return .{ .locals = &.{}, .body = body };
}

const types = [_]wasm.types.FuncType{
    .{ .params = &.{.i32}, .results = &.{.i32} },
    .{ .params = &.{}, .results = &.{.i32} },
    .{ .params = &.{}, .results = &.{} },
    .{ .params = &.{ .i32, .i32 }, .results = &.{} },
    .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} },
};

// 0 spawn, 1 yield, 2 main, 3 worker, optional 4 helper (i32, i32) -> i32.
fn module(codes: []const Code) wasm.Module {
    return .{
        .types_ = &types,
        .funcs = (&[_]u32{ 2, 3, 4 })[0..codes.len],
        .codes = codes,
        .imports = &.{ .{ .module = "wasi", .name = "thread-spawn", .desc = .{ .func = 0 } }, .{ .module = "wasi_snapshot_preview1", .name = "sched_yield", .desc = .{ .func = 1 } } },
        .exports = &.{ .{ .name = "run", .desc = .{ .func = 2 } }, .{ .name = "wasi_thread_start", .desc = .{ .func = 3 } }, .{ .name = "sp", .desc = .{ .global = 0 } } },
        .globals = &globals,
        .memories = &.{.{ .min = 1, .max = 2, .shared = true }},
    };
}

fn run(mod: wasm.Module, meta: ?wasm.UdonMeta) !h.Program {
    var p = try h.load(mod, meta);
    errdefer p.deinit();
    try std.testing.expect(try p.vm.runEvent("run"));
    try expectEqual(0, p.vm.sp);
    try expectEqual(0, p.vm.logs.items.len);
    return p;
}

test "cooperative spawn and futex join restore main globals and share worker output" {
    const mod = comptime module(&.{
        code(&.{ c32(90), .{ .global_set = 0 }, c32(12), c32(21), spawn, store32, c32(16), c32(0), c32(0), c64(-1), wait32, store32, c32(20), c32(4), load32, store32 }),
        code(&.{ c32(24), .{ .global_get = 0 }, store32, c32(33), .{ .global_set = 0 }, c32(4), local(1), c32(2), .i32_mul, store32, c32(0), c32(1), atomic_store, c32(8), c32(0), c32(1), notify, store32 }),
    });
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(1, h.word(&p, 12)); // tid
    try expectEqual(1, h.word(&p, 8)); // woken
    try expectEqual(0, h.word(&p, 16)); // wait result
    try expectEqual(42, h.word(&p, 20)); // main observed worker output
    try expectEqual(17, h.word(&p, 24)); // fresh worker global
    try expectEqual(udon.vm.Value{ .int32 = 90 }, p.global("__G__sp"));
}

test "cooperative ping-pong preserves recursive indirect frames in the same helper" {
    const other_turn = [_]I{ c32(2), local(0), .i32_sub };
    const retry = [_]I{c32(0)} ++ other_turn ++ [_]I{ c64(-1), wait32, .drop, .{ .br = 1 } };
    // Turn 0 belongs to tid 1, turn 1 to tid 2. Both workers recurse
    // through the same table entry with operands live under each call.
    const turn_loop: I = .{ .loop = .{ .bt = .empty, .body = &.{
        c32(0),                                                                atomic_load, local(0), c32(1), .i32_sub, .i32_ne,
        .{ .if_ = .{ .bt = .empty, .then_body = &retry, .else_body = null } },
    } } };
    const helper = [_]I{
        local(1),  .i32_eqz,   .{ .if_ = .{ .bt = .empty, .then_body = &.{ c32(0), .return_ }, .else_body = null } },
        turn_loop, c32(4),     local(0),
        c32(10),   .i32_mul,   local(1),
        .i32_add,  atomic_add, .drop,
        c32(0),
    } ++ other_turn ++ [_]I{
        atomic_store,                               c32(0),   c32(-1),  notify,   .drop,
        local(1),                                   local(0), .i32_add, local(0), local(1),
        c32(1),                                     .i32_sub, local(0), local(0), .i32_sub,
        .{ .call_indirect = .{ .type_index = 4 } }, .i32_add,
    };
    var mod = module(&.{
        code(&.{ c32(3), spawn, .drop, c32(3), spawn, .drop }),
        code(&.{ c32(32), local(0), c32(4), .i32_mul, .i32_add, local(0), local(1), .{ .call = 4 }, store32 }),
        code(&helper),
    });
    mod.tables = &.{.{ .elem = .funcref, .limits = .{ .min = 1, .max = 1 } }};
    mod.elements = &.{.{ .table_index = 0, .offset = &.{c32(0)}, .init = &.{.{ .ref_func = 4 }} }};
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(102, h.word(&p, 4));
    try expectEqual(9, h.word(&p, 36));
    try expectEqual(12, h.word(&p, 40));
}

test "cooperative wait64 and bounded notify distinguish three waiting workers" {
    const mod = comptime module(&.{
        code(&.{ c32(0), spawn, .drop, c32(0), spawn, .drop, c32(0), spawn, .drop, yield, .drop, c32(24), c32(8), c32(2), notify, store32, yield, .drop, c32(28), c32(0), load32, store32, c32(32), c32(8), c32(1), notify, store32 }),
        code(&.{ c32(64), local(0), c32(4), .i32_mul, .i32_add, c32(8), c64(0), c64(-1), wait64, c32(11), .i32_add, store32, c32(0), c32(1), atomic_add, .drop }),
    });
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(2, h.word(&p, 24));
    try expectEqual(2, h.word(&p, 28));
    try expectEqual(1, h.word(&p, 32));
    try expectEqual(3, h.word(&p, 0));
    for (1..4) |tid| try expectEqual(11, h.word(&p, 64 + tid * 4));
}

test "cooperative quantum preempts contended cmpxchg spinlocks inside a critical section" {
    const retry: I = .{ .if_ = .{ .bt = .empty, .then_body = &.{ c32(12), c32(1), atomic_add, .drop, .{ .br = 1 } }, .else_body = null } };
    const acquire: I = .{ .loop = .{ .bt = .empty, .body = &.{ c32(0), c32(0), c32(1), cmpxchg, retry } } };
    const assert_owner: I = .{ .if_ = .{ .bt = .empty, .then_body = &.{.unreachable_}, .else_body = null } };
    // Hold a pending counter value while the owner check yields inside
    // the critical section. The competing worker must fail to acquire.
    // zig fmt: off
    const critical_section = [_]I{
        acquire,
        c32(4), local(0), store32,
        c32(8), c32(8), load32,
        c32(4), atomic_load, local(0), .i32_ne, assert_owner,
        c32(1), .i32_add, store32,
        c32(0), c32(0), atomic_store,
        local(2), c32(1), .i32_sub, .{ .local_tee = 2 }, .{ .br_if = 0 },
    };
    // zig fmt: on
    const worker = [_]I{ local(1), .{ .local_set = 2 }, .{ .loop = .{ .bt = .empty, .body = &critical_section } } };
    const mod = module(&.{ code(&.{ c32(8), spawn, .drop, c32(8), spawn, .drop }), .{ .locals = &.{.{ .count = 1, .ty = .i32 }}, .body = &worker } });
    var p = try run(mod, .{ .version = 1, .options = .{ .thread_quantum = 1 } });
    defer p.deinit();
    try expectEqual(0, h.word(&p, 0));
    try expectEqual(16, h.word(&p, 8));
    try std.testing.expect(h.word(&p, 12) > 0);
}

test "cooperative finite waits expire in deadline order and zero or mismatched waits return immediately" {
    const mod = comptime module(&.{
        code(&.{ c32(16), c32(0), c32(1), c64(-1), wait32, store32, c32(20), c32(0), c64(0), c64(0), wait64, store32, c32(24), c32(0), c64(1 << 37), c64(0), wait64, store32, c32(10), spawn, .drop, c32(3), spawn, .drop }),
        code(&.{ c32(32), local(0), c32(4), .i32_mul, .i32_add, c32(0), c32(0), local(1), .i64_extend_i32_s, wait32, store32, c32(28), c32(28), load32, c32(10), .i32_mul, local(0), .i32_add, store32 }),
    });
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(1, h.word(&p, 16));
    try expectEqual(2, h.word(&p, 20));
    try expectEqual(1, h.word(&p, 24));
    try expectEqual(21, h.word(&p, 28));
    try expectEqual(2, h.word(&p, 36));
    try expectEqual(2, h.word(&p, 40));
}

test "cooperative infinite wait by every thread traps and the next event can run" {
    const mod = comptime module(&.{
        code(&.{ c32(0), spawn, .drop, c32(0), c32(0), c64(-1), wait32, .drop, c32(0), c32(99), store32 }),
        code(&.{ c32(8), c64(0), c64(-1), wait64, .drop }),
    });
    var p = try h.load(mod, null);
    defer p.deinit();
    for (1..3) |n| {
        try std.testing.expect(try p.vm.runEvent("run"));
        try expectEqual(n, p.vm.logs.items.len);
        try expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[n - 1].level);
        try expectEqual(0, h.word(&p, 0));
    }
}

test "cooperative pool capacity, completed slot reuse and fresh globals" {
    var mod = comptime module(&.{
        code(&.{ c32(4), c32(8), spawn, store32, c32(12), c32(0), spawn, store32, yield, .drop, c32(16), c32(20), spawn, store32, yield, .drop }),
        code(&.{ local(1), .{ .global_get = 0 }, store32, c32(98), .{ .global_set = 0 } }),
    });
    mod.imports = &.{ .{ .module = "wasdon", .name = "thread_spawn", .desc = .{ .func = 0 } }, mod.imports[1] };
    var p = try run(mod, .{ .version = 1, .options = .{ .max_threads = 2 } });
    defer p.deinit();
    try expectEqual(1, h.word(&p, 4));
    try expectEqual(17, h.word(&p, 8));
    try expectEqual(@as(u32, 0xffffffff), h.word(&p, 12));
    try expectEqual(1, h.word(&p, 16));
    try expectEqual(17, h.word(&p, 20));
}

test "cooperative opt-in and byte-identical default single-thread rewrite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mod: wasm.Module = .{
        .types_ = &.{.{ .params = &.{}, .results = &.{} }},
        .funcs = &.{0},
        .exports = &.{.{ .name = "run", .desc = .{ .func = 0 } }},
        .codes = &.{code(&.{ c32(0), c32(7), atomic_store, c32(4), c32(0), atomic_load, store32 })},
        .memories = &.{.{ .min = 1, .max = 1, .shared = true }},
    };
    var legacy = try run(try threads.singleThread(arena.allocator(), mod), null);
    defer legacy.deinit();
    var default = try run(mod, null);
    defer default.deinit();
    try std.testing.expectEqualStrings(legacy.text, default.text);
    try expectEqual(7, h.word(&legacy, 4));
    try expectEqual(7, h.word(&default, 4));
    try std.testing.expect(default.vm.getVar("__thr_state") == null);
    const meta = try wasm.udon_meta.parse(arena.allocator(), "{\"version\":1,\"options\":{\"threads\":\"cooperative\",\"maxThreads\":1,\"threadQuantum\":1}}");
    var explicit = try run(mod, meta);
    defer explicit.deinit();
    try expectEqual(7, h.word(&explicit, 4));
    try std.testing.expect(explicit.vm.getVar("__thr_state") != null);
}

test "cooperative workers retain different globals and pure loops admit another worker" {
    // Worker 1 cannot leave its ordinary load loop until worker 2 has
    // run. Each then observes its own mutable global across sched_yield.
    const spin: I = .{ .loop = .{ .bt = .empty, .body = &.{ c32(0), load32, .i32_eqz, .{ .br_if = 0 } } } };
    const mod = module(&.{
        code(&.{ c32(41), spawn, .drop, c32(89), spawn, .drop }),
        code(&.{ local(1), .{ .global_set = 0 }, local(0), c32(1), .i32_eq, .{ .if_ = .{ .bt = .empty, .then_body = &.{spin}, .else_body = &.{ c32(0), c32(1), store32 } } }, yield, .drop, local(0), c32(4), .i32_mul, .{ .global_get = 0 }, store32 }),
    });
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(41, h.word(&p, 4));
    try expectEqual(89, h.word(&p, 8));
    try expectEqual(udon.vm.Value{ .int32 = 17 }, p.global("__G__sp"));
}

test "cooperative deadlines progress while another runnable thread is spinning" {
    const mod = comptime module(&.{
        code(&.{ c32(0), spawn, .drop, c32(4), c32(0), c32(0), c64(10), wait32, store32 }),
        code(&.{.{ .loop = .{ .bt = .empty, .body = &.{ c32(4), load32, .i32_eqz, .{ .br_if = 0 } } } }}),
    });
    var p = try run(mod, .{ .version = 1, .options = .{ .thread_quantum = 2 } });
    defer p.deinit();
    try expectEqual(2, h.word(&p, 4));
}

test "cooperative worker initialization runs module start with fresh passive segments" {
    var mod = comptime module(&.{
        code(&.{ c32(0), spawn, .drop, c32(0), spawn, .drop }),
        code(&.{ local(0), c32(4), .i32_mul, .{ .global_get = 0 }, store32 }),
    });
    const start = code(&.{ c32(24), c32(0), c32(4), .{ .memory_init = 0 }, .{ .data_drop = 0 }, c32(24), load32, .{ .global_get = 0 }, .i32_add, .{ .global_set = 0 } });
    mod.funcs = &.{ 2, 3, 2 };
    mod.codes = &.{ mod.codes[0], mod.codes[1], start };
    mod.datas = &.{.{ .memory_index = 0, .offset = &.{}, .init = &.{ 5, 0, 0, 0 }, .passive = true }};
    mod.start = 4;
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(22, h.word(&p, 4));
    try expectEqual(22, h.word(&p, 8));
}

test "cooperative frame overflow traps before entering a neighbour's stack slice" {
    const mod = comptime module(&.{
        code(&.{ c32(0), spawn, .drop, c32(4), c32(0), c32(1), .{ .call = 4 }, store32 }),
        code(&.{}),
        code(&.{ local(1), .{ .if_ = .{ .bt = .empty, .then_body = &.{ c32(0), c32(0), .{ .call = 4 }, .return_ }, .else_body = null } }, yield, .drop, c32(1) }),
    });
    var p = try h.load(mod, .{ .version = 1, .options = .{ .call_stack_size = 1 } });
    defer p.deinit();
    try std.testing.expect(try p.vm.runEvent("run"));
    try expectEqual(1, p.vm.logs.items.len);
    try expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
    try expectEqual(0, h.word(&p, 4));
}

test "cooperative spawn instantiates active segments over existing shared memory" {
    var mod = comptime module(&.{
        code(&.{ c32(32), c32(-1), store32, c32(0), spawn, .drop, yield, .drop }),
        code(&.{ c32(16), c32(32), load32, store32, c32(0), c32(0), c32(0), .{ .memory_init = 0 } }),
    });
    mod.datas = &.{.{ .memory_index = 0, .offset = &.{c32(32)}, .init = &.{ 0, 7, 0, 0 } }};
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(7 << 8, h.word(&p, 16));
}

test "cooperative notify checks bounds with an unsigned count of zero" {
    const mod = comptime module(&.{ code(&.{ c32(65536), c32(0), notify, .drop }), code(&.{}) });
    var p = try h.load(mod, null);
    defer p.deinit();
    try std.testing.expectError(error.UdonFault, p.vm.runEvent("run"));
}

test "cooperative effective futex addresses include offsets, trap on misalignment and reject wraparound" {
    const wait_offset: I = .{ .atomic = .{ .op = 1, .memarg = .{ .@"align" = 2, .offset = 4 } } };
    const mod = comptime module(&.{
        code(&.{ c32(0), spawn, .drop, c32(20), c32(4), c32(0), c64(-1), wait_offset, store32, c32(24), c32(1), store32 }),
        code(&.{ c32(16), c32(4), c32(-1), notify, store32, c32(12), c32(8), c32(-1), notify, store32 }),
    });
    var good = try run(mod, null);
    defer good.deinit();
    try expectEqual(0, h.word(&good, 16));
    try expectEqual(1, h.word(&good, 12));
    try expectEqual(0, h.word(&good, 20));
    try expectEqual(1, h.word(&good, 24));
    inline for (.{ c32(1), c32(-4) }) |address| {
        var bad = mod;
        bad.codes = &.{ code(&.{ address, c32(1), c64(0), wait_offset, .drop, c32(0), c32(9), store32 }), code(&.{}) };
        var p = try h.load(bad, null);
        defer p.deinit();
        try std.testing.expect(try p.vm.runEvent("run"));
        try expectEqual(1, p.vm.logs.items.len);
        try expectEqual(udon.vm.LogLevel.err, p.vm.logs.items[0].level);
        try expectEqual(0, h.word(&p, 0));
    }
}

test "cooperative ABI classification, explicit single override and thread option bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mod = comptime module(&.{ code(&.{ c32(4), c32(0), spawn, store32 }), code(&.{}) });
    const census = try @import("inspect.zig").census(arena.allocator(), mod, null);
    try expectEqual(2, census.wasi_implemented);
    const meta = try wasm.udon_meta.parse(arena.allocator(), "{\"version\":1,\"options\":{\"threads\":\"single\"}}");
    var p = try run(mod, meta);
    defer p.deinit();
    try expectEqual(@as(u32, 0xffffffff), h.word(&p, 4));
    try std.testing.expect(p.vm.getVar("__thr_state") == null);
    for ([_][]const u8{ "\"maxThreads\":0", "\"maxThreads\":65", "\"threadQuantum\":0", "\"threads\":\"native\"" }) |option| {
        const json = try std.fmt.allocPrint(arena.allocator(), "{{\"version\":1,\"options\":{{{s}}}}}", .{option});
        try std.testing.expectError(error.MalformedMeta, wasm.udon_meta.parse(arena.allocator(), json));
    }
}

test "memory64 cooperative atomics check effective futex keys before narrowing" {
    const futex: I = .{ .atomic = .{ .op = 2, .memarg = .{ .@"align" = 3, .offset = 8 } } };
    var mod = comptime module(&.{
        code(&.{ c32(0), spawn, .drop, c64(16), c64(0), c64(0), c64(-1), futex, store32 }),
        code(&.{ c64(20), c64(8), c32(1), notify, store32 }),
    });
    mod.memories = &.{.{ .min = 1, .max = 1, .memory64 = true, .shared = true }};
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(0, h.word(&p, 16));
    try expectEqual(1, h.word(&p, 20));
    inline for (.{ c64(1), c64(1 << 32), c64(-8) }) |address| {
        mod.codes = &.{ code(&.{ address, c64(0), c64(0), futex, .drop, c64(0), c32(99), store32 }), code(&.{}) };
        var bad = try h.load(mod, null);
        defer bad.deinit();
        try std.testing.expect(try bad.vm.runEvent("run"));
        try expectEqual(1, bad.vm.logs.items.len);
        try expectEqual(0, h.word(&bad, 0));
    }
}

test "workers retain both SIMD words in frames and globals across a yield inside a catch" {
    const zero: I = .{ .simd = .{ .op = .v128_const, .bytes = @splat(0) } };
    const a: I = .{ .simd = .{ .op = .v128_const, .bytes = @bitCast([2]u64{ 17, 29 }) } };
    const b: I = .{ .simd = .{ .op = .v128_const, .bytes = @bitCast([2]u64{ 31, 43 }) } };
    const save: I = .{ .simd = .{ .op = .v128_store, .memarg = .{ .@"align" = 4, .offset = 0 } } };
    const handle: I = .{ .try_ = .{ .bt = .empty, .body = &.{ local(1), .{ .throw_ = 0 } }, .catches = &.{.{ .tag = 0, .target = .{ .body = &.{ .drop, yield, .drop } } }} } };
    var mod = module(&.{
        code(&.{ c32(64), spawn, .drop, c32(96), spawn, .drop }),
        .{ .locals = &.{.{ .count = 1, .ty = .v128 }}, .body = &.{
            local(0),            c32(1),               .i32_eq,  .{ .if_ = .{ .bt = .{ .value = .v128 }, .then_body = &.{a}, .else_body = &.{b} } },
            .{ .local_tee = 2 }, .{ .global_set = 0 }, handle,   local(1),
            local(2),            save,                 local(1), c32(16),
            .i32_add,            .{ .global_get = 0 }, save,
        } },
    });
    mod.globals = &.{.{ .ty = .{ .valtype = .v128, .mut = .mutable }, .init = &.{zero} }};
    mod.types_ = &.{ types[0], types[1], types[2], types[3], types[4], .{ .params = &.{.i32}, .results = &.{} } };
    mod.tags = &.{5};
    var p = try run(mod, null);
    defer p.deinit();
    for ([_]usize{ 64, 80, 96, 112 }, [_]u32{ 17, 17, 31, 31 }, [_]u32{ 29, 29, 43, 43 }) |address, lo, hi| {
        try expectEqual(lo, h.word(&p, address));
        try expectEqual(hi, h.word(&p, address + 8));
    }
}

test "worker table64 starts fresh and an indirect tail call can suspend and return multiple values" {
    const grow: I = .{ .table_grow = 0 };
    var mod = comptime module(&.{
        code(&.{ .{ .ref_null = .funcref }, c64(1), grow, .drop, c32(0), spawn, .drop, yield, .drop, c32(0), .{ .table_size = 0 }, .i32_wrap_i64, store32 }),
        code(&.{ c32(4), .{ .table_size = 0 }, .i32_wrap_i64, store32, c32(8), .{ .call = 4 }, .i32_wrap_i64, .i32_add, store32 }),
        code(&.{ c64(0), .{ .return_call_indirect = .{ .type_index = 4 } } }),
    });
    mod.types_ = &.{ types[0], types[1], types[2], types[3], .{ .params = &.{}, .results = &.{ .i32, .i64 } } };
    mod.funcs = &.{ 2, 3, 4, 4 };
    mod.codes = &.{ mod.codes[0], mod.codes[1], mod.codes[2], code(&.{ yield, .drop, c32(7), c64(10) }) };
    mod.tables = &.{.{ .elem = .funcref, .limits = .{ .min = 1, .max = 2, .memory64 = true } }};
    mod.elements = &.{.{ .offset = &.{c64(0)}, .init = &.{.{ .ref_func = 5 }} }};
    var p = try run(mod, null);
    defer p.deinit();
    try expectEqual(2, h.word(&p, 0));
    try expectEqual(1, h.word(&p, 4));
    try expectEqual(17, h.word(&p, 8));
}
