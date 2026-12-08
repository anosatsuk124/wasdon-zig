//! Emits the cooperative scheduler. A suspended native operation has no
//! live Wasm operands of its own: its caller has already saved its frame.
//! Its continuation is exactly its caller's return address.
const std = @import("std");
const udon = @import("udon");
const wasm = @import("wasm");
const tr = @import("translate.zig");
const Builtin = @import("threads.zig").Builtin;
const Sym = udon.asm_.Sym;
const Label = udon.asm_.Label;
const Error = tr.Error;

const I32 = "SystemInt32";
const I64 = "SystemInt64";
const U32 = "SystemUInt32";
const Obj = "SystemObject";
const Bool = "SystemBoolean";
const State = enum(i32) { free, runnable, waiting32, waiting64, done };
const Column = enum {
    state,
    resume_pc,
    frame_depth,
    wait_addr,
    wait_result,
    wait_deadline,
    arg,

    fn scalar(comptime col: Column) []const u8 {
        return switch (col) {
            .resume_pc => U32,
            .wait_deadline => I64,
            else => I32,
        };
    }
};

const Bank = struct { slot: Sym, initial: Sym, array: Sym };
const Segment = struct { bytes: Sym, offset: Sym, length: Sym };

pub const Scheduler = struct {
    t: *tr.Translator,
    first: u32,
    worker: ?u32 = null,
    count: u32,
    stride: u32,
    quantum: i32,
    tid: Sym,
    budget: Sym,
    limit: Sym,
    active: Sym,
    condition: Sym,
    now: Sym,
    columns: std.EnumArray(Column, Sym),
    banks: std.ArrayList(Bank) = .empty,
    table_init: ?struct { entry: Label, ra: Sym } = null,
    active_data: []?Segment = &.{},
    dispatch: Label,
    done: Label,
    abort: Label,
    start: Label,

    pub fn create(t: *tr.Translator, first: u32) Error!Scheduler {
        const opts: wasm.udon_meta.Options = if (t.meta) |m| m.options else .{};
        const stride = opts.call_stack_size orelse 1024;
        if (opts.max_threads < 1 or opts.max_threads > 64 or opts.thread_quantum == 0 or opts.thread_quantum > std.math.maxInt(i32))
            return t.fail(error.Invalid, "maxThreads must be 1..64 and threadQuantum must be a positive Int32", .{});
        if (stride == 0 or stride > @as(u32, std.math.maxInt(i32)) / opts.max_threads)
            return t.fail(error.Invalid, "callStackSize must give each thread a nonempty slice of an Int32-indexed array", .{});
        var cols = std.EnumArray(Column, Sym).initUndefined();
        inline for (std.enums.values(Column)) |col| cols.set(col, try t.a.declare(.{ .name = "__thr_" ++ @tagName(col), .type_name = comptime col.scalar() ++ "Array" }));
        return .{
            .t = t,
            .first = first,
            .count = opts.max_threads,
            .stride = stride,
            .quantum = @intCast(opts.thread_quantum),
            .tid = try t.a.declare(.{ .name = "__tid", .type_name = I32, .init = .{ .int32 = 0 } }),
            .budget = try t.a.declare(.{ .name = "__thr_quantum", .type_name = I32 }),
            .limit = try t.a.declare(.{ .name = "__thr_frame_limit", .type_name = I32 }),
            .active = try t.a.declare(.{ .name = "__thr_active", .type_name = Bool }),
            .condition = try t.rtVar(Bool),
            .now = try t.rtVar(I64),
            .columns = cols,
            .dispatch = try t.a.newLabel(),
            .done = try t.a.newLabel(),
            .abort = try t.a.newLabel(),
            .start = try t.a.newLabel(),
        };
    }

    pub fn index(s: *const Scheduler, b: Builtin) u32 {
        return s.first + @intFromEnum(b);
    }

    pub fn isBuiltin(s: *const Scheduler, i: usize) bool {
        return i >= s.first and i <= s.index(.notify);
    }

    pub fn activeSegment(s: *const Scheduler, i: usize) ?Segment {
        return if (s.active_data.len != 0) s.active_data[i] else null;
    }

    fn c(s: *Scheduler, x: i32) Error!Sym {
        return s.t.constI32(x);
    }

    fn long(s: *Scheduler, x: i64) Error!Sym {
        return s.t.constSym(.i64, @bitCast(x));
    }

    fn get(s: *Scheduler, comptime col: Column, id: Sym, dst: Sym) Error!void {
        try s.t.a.call(comptime col.scalar() ++ "Array.__Get__SystemInt32__" ++ col.scalar(), &.{ s.columns.get(col), id, dst });
    }

    fn set(s: *Scheduler, comptime col: Column, id: Sym, src: Sym) Error!void {
        try s.t.a.call(comptime col.scalar() ++ "Array.__Set__SystemInt32_" ++ col.scalar() ++ "__SystemVoid", &.{ s.columns.get(col), id, src });
    }

    fn state(s: *Scheduler, id: Sym, val: State) Error!void {
        try s.set(.state, id, try s.c(@intFromEnum(val)));
    }

    fn op(s: *Scheduler, comptime ty: []const u8, comptime name: []const u8, x: Sym, y: Sym, dst: Sym) Error!void {
        try s.t.a.call(ty ++ ".__op_" ++ name ++ "__" ++ ty ++ "_" ++ ty ++ "__" ++ ty, &.{ x, y, dst });
    }

    fn unless(s: *Scheduler, comptime ty: []const u8, comptime relation: []const u8, x: Sym, y: Sym, target: Label) Error!void {
        try s.t.a.call(ty ++ ".__op_" ++ relation ++ "__" ++ ty ++ "_" ++ ty ++ "__SystemBoolean", &.{ x, y, s.condition });
        try s.t.a.jumpIfFalse(s.condition, target);
    }

    fn bank(s: *Scheduler, slot: Sym, name: []const u8) Error!void {
        // i32 slots can hold SDK handles. An object bank round-trips the
        // exact boxed value, including the reference of a passive segment.
        try s.banks.append(s.t.arena(), .{
            .slot = slot,
            .initial = try s.t.rtVar(Obj),
            .array = try s.t.a.declare(.{ .name = name, .type_name = Obj ++ "Array" }),
        });
    }

    fn bankGlobal(s: *Scheduler, global_index: usize, ty: wasm.types.GlobalType) Error!void {
        if (ty.mut != .mutable) return;
        const slot = s.t.globals[global_index].sym;
        try s.bank(slot, try s.t.name("__thr_g{d}", .{global_index}));
        if (ty.valtype == .v128) try s.bank(slot + 1, try s.t.name("__thr_g{d}_hi", .{global_index}));
    }

    pub fn planGlobals(s: *Scheduler) Error!void {
        var i: usize = 0;
        for (s.t.mod.imports) |imp| if (imp.desc == .global) {
            try s.bankGlobal(i, imp.desc.global);
            i += 1;
        };
        for (s.t.mod.globals, i..) |g, k| try s.bankGlobal(k, g.ty);
        for (s.t.segments.keys(), s.t.segments.values()) |k, slot| try s.bank(slot, try s.t.name("__thr_seg{d}", .{k}));
        if (s.worker != null) {
            if (s.t.tables_.len != 0 or s.t.mod.elements.len != 0) {
                s.table_init = .{ .entry = try s.t.a.newLabel(), .ra = try s.t.rtVar(U32) };
                for (s.t.tables_, 0..) |table, k| if (!table.imported) {
                    try s.bank(table.array, try s.t.name("__thr_table{d}", .{k}));
                    try s.bank(table.size, try s.t.name("__thr_table_size{d}", .{k}));
                };
                for (s.t.elem_arrays, 0..) |elem, k| if (elem) |slot| try s.bank(slot, try s.t.name("__thr_elem{d}", .{k}));
            }
            s.active_data = try s.t.arena().alloc(?Segment, s.t.mod.datas.len);
            for (s.active_data, s.t.mod.datas, 0..) |*entry, d, k| {
                if (!d.passive and s.t.mem == null) return s.t.fail(error.Invalid, "active data segment requires a memory", .{});
                entry.* = if (d.passive or d.init.len == 0) null else .{
                    .bytes = try s.t.a.declare(.{ .name = try s.t.name("__thr_data{d}", .{k}), .type_name = "SystemByteArray" }),
                    .offset = try s.c(@intCast(wasm.const_eval.evalOffset(s.t.mod, d.offset, s.t.memory64) catch return error.Invalid)),
                    .length = try s.c(@intCast(d.init.len)),
                };
            }
        }
    }

    pub fn initializeTables(s: *Scheduler) Error!void {
        const init = s.table_init orelse return @import("tables.zig").initialize(s.t);
        const back = try s.t.a.newLabel();
        try s.t.a.copy(try s.t.newRac(back), init.ra);
        try s.t.a.jump(init.entry);
        s.t.a.bind(back);
    }

    fn saveGlobals(s: *Scheduler, id: Sym, fresh: bool) Error!void {
        for (s.banks.items) |b| try s.t.a.call("SystemObjectArray.__Set__SystemInt32_SystemObject__SystemVoid", &.{ b.array, id, if (fresh) b.initial else b.slot });
    }

    fn restoreGlobals(s: *Scheduler, id: Sym) Error!void {
        for (s.banks.items) |b| try s.t.a.call("SystemObjectArray.__Get__SystemInt32__SystemObject", &.{ b.array, id, b.slot });
    }

    pub fn initialize(s: *Scheduler) Error!void {
        const n = try s.c(@intCast(s.count));
        inline for (std.enums.values(Column)) |col| try s.t.a.call(comptime col.scalar() ++ "Array.__ctor__SystemInt32__" ++ col.scalar() ++ "Array", &.{ n, s.columns.get(col) });
        for (s.banks.items) |b| {
            try s.t.a.call("SystemObjectArray.__ctor__SystemInt32__SystemObjectArray", &.{ n, b.array });
            try s.t.a.copy(b.slot, b.initial);
        }
        try s.beginMain();
    }

    pub fn enterEvent(s: *Scheduler) Error!void {
        // A synchronous host callback cannot start a second scheduler on
        // top of the current event's active Wasm invocation.
        const enter = try s.t.a.newLabel();
        try s.t.a.jumpIfFalse(s.active, enter);
        try s.t.a.jump(udon.asm_.halt);
        s.t.a.bind(enter);
        const zero = try s.c(0);
        try s.t.a.call("SystemInt32.__op_Equality__SystemInt32_SystemInt32__SystemBoolean", &.{ zero, zero, s.active });
    }

    pub fn beginMain(s: *Scheduler) Error!void {
        const zero = try s.c(0);
        try s.t.a.copy(zero, s.tid);
        try s.t.a.copy(zero, try s.t.frameDepth());
        try s.t.a.copy(try s.c(@intCast(s.stride)), s.limit);
        try s.t.a.copy(try s.c(s.quantum), s.budget);
        try s.state(zero, .runnable);
    }

    pub fn checkDepth(s: *Scheduler, depth: Sym) Error!void {
        try s.unless(I32, "LessThan", depth, s.limit, try s.t.trapLabel());
    }

    pub fn tick(s: *Scheduler, ready: Label) Error!void {
        try s.op(I32, "Subtraction", s.budget, try s.c(1), s.budget);
        try s.unless(I32, "Equality", s.budget, try s.c(0), ready);
    }

    fn readClock(s: *Scheduler, dispatching: bool) Error!void {
        const seconds = try s.t.rtVar("SystemDouble");
        const nanos = try s.t.rtVar(I64);
        try s.t.a.call("UnityEngineTime.__get_realtimeSinceStartupAsDouble__SystemDouble", &.{seconds});
        try s.op("SystemDouble", "Multiplication", seconds, try s.t.constSym(.f64, @bitCast(@as(f64, 1e9))), seconds);
        try s.t.a.call("SystemConvert.__ToInt64__SystemDouble__SystemInt64", &.{ seconds, nanos });
        // One nanosecond per dispatch is a lower bound on elapsed time even
        // on hosts whose clock stays fixed for a whole event (the emulator).
        if (dispatching) try s.op(I64, "Addition", s.now, try s.long(1), s.now);
        try s.t.a.call("SystemMath.__Max__SystemInt64_SystemInt64__SystemInt64", &.{ s.now, nanos, s.now });
    }

    pub fn emitBuiltin(s: *Scheduler, b: Builtin, f: *const tr.Func) Error!void {
        s.t.a.bind(f.entry);
        switch (b) {
            .spawn => try s.spawn(f),
            .wait32, .wait64 => try s.wait(f, b == .wait64),
            .notify => try s.notify(f),
            .tick, .yield => {
                try s.set(.wait_result, s.tid, try s.c(0));
                try s.suspendAt(f.ra);
            },
        }
    }

    fn checkUncaught(s: *Scheduler) Error!void {
        const ok = try s.t.a.newLabel();
        try s.t.a.jumpIfFalse((try s.t.exceptionState()).active, ok);
        try s.t.a.jump(try s.t.uncaughtLabel());
        s.t.a.bind(ok);
    }

    fn suspendAt(s: *Scheduler, pc: Sym) Error!void {
        try s.set(.resume_pc, s.tid, pc);
        try s.t.a.jump(s.dispatch);
    }

    fn spawn(s: *Scheduler, f: *const tr.Func) Error!void {
        const a = &s.t.a;
        const id = try s.t.rtVar(I32);
        const val = try s.t.rtVar(I32);
        const ret = try s.t.retSym(0, .i32);
        const scan = try a.newLabel();
        const found = try a.newLabel();
        const full = try a.newLabel();
        const one = try s.c(1);
        try a.copy(one, id);
        a.bind(scan);
        try s.unless(I32, "LessThan", id, try s.c(@intCast(s.count)), full);
        try s.get(.state, id, val);
        try s.unless(I32, "Inequality", val, try s.c(0), found);
        try s.unless(I32, "Inequality", val, try s.c(@intFromEnum(State.done)), found);
        try s.op(I32, "Addition", id, one, id);
        try a.jump(scan);
        a.bind(found);
        try s.saveGlobals(id, true);
        if (s.table_init != null) {
            try s.saveGlobals(s.tid, false);
            try s.restoreGlobals(id);
            try s.initializeTables();
            try s.saveGlobals(id, false);
            try s.restoreGlobals(s.tid);
        }
        for (s.active_data) |entry| if (entry) |d| {
            try a.call(tr.block_copy, &.{ d.bytes, try s.c(0), s.t.mem.?, d.offset, d.length });
        };
        try s.op(I32, "Multiplication", id, try s.c(@intCast(s.stride)), val);
        try s.set(.frame_depth, id, val);
        try s.set(.arg, id, f.locals[0]);
        try s.set(.resume_pc, id, try s.t.newRac(s.start));
        try s.state(id, .runnable);
        try a.copy(id, ret);
        try a.jumpIndirect(f.ra);
        a.bind(full);
        try a.copy(try s.c(-1), ret);
        try a.jumpIndirect(f.ra);
    }

    fn wait(s: *Scheduler, f: *const tr.Func, wide: bool) Error!void {
        const a = &s.t.a;
        const mem = s.t.mem orelse return s.t.fail(error.Invalid, "atomic wait requires a memory", .{});
        const limits = s.t.mod.memoryLimits().?;
        if (!limits.shared) return a.jump(try s.t.trapLabel());
        const loaded = try s.t.rtVar(if (wide) I64 else I32);
        const mismatch = try a.newLabel();
        const immediate = try a.newLabel();
        const block = try a.newLabel();
        const deadline = try s.t.rtVar(I64);
        const timeout = f.locals[2];
        const ret = try s.t.retSym(0, .i32);
        try a.call(if (wide) "SystemBitConverter.__ToInt64__SystemByteArray_SystemInt32__SystemInt64" else "SystemBitConverter.__ToInt32__SystemByteArray_SystemInt32__SystemInt32", &.{ mem, f.locals[0], loaded });
        if (wide) try s.unless(I64, "Equality", loaded, f.locals[1], mismatch) else try s.unless(I32, "Equality", loaded, f.locals[1], mismatch);
        try s.unless(I64, "Inequality", timeout, try s.long(0), immediate);
        try a.copy(try s.long(-1), deadline);
        try s.unless(I64, "GreaterThan", timeout, try s.long(0), block);
        try s.readClock(false);
        try s.op(I64, "Subtraction", try s.long(std.math.maxInt(i64)), s.now, deadline);
        try a.call("SystemMath.__Min__SystemInt64_SystemInt64__SystemInt64", &.{ timeout, deadline, deadline });
        try s.op(I64, "Addition", s.now, deadline, deadline);
        a.bind(block);
        try s.set(.wait_deadline, s.tid, deadline);
        try s.set(.wait_addr, s.tid, f.locals[0]);
        try s.state(s.tid, if (wide) .waiting64 else .waiting32);
        try s.suspendAt(f.ra);
        a.bind(immediate);
        try a.copy(try s.c(2), ret);
        try a.jumpIndirect(f.ra);
        a.bind(mismatch);
        try a.copy(try s.c(1), ret);
        try a.jumpIndirect(f.ra);
    }

    fn wake(s: *Scheduler, id: Sym, result: i32) Error!void {
        try s.set(.wait_result, id, try s.c(result));
        try s.state(id, .runnable);
    }

    /// Advance a scan by one slot, wrapping at maxThreads.
    fn advance(s: *Scheduler, id: Sym) Error!void {
        try s.op(I32, "Addition", id, try s.c(1), id);
        const next = try s.t.a.newLabel();
        try s.unless(I32, "Equality", id, try s.c(@intCast(s.count)), next);
        try s.t.a.copy(try s.c(0), id);
        s.t.a.bind(next);
    }

    fn unlessWaiting(s: *Scheduler, st: Sym, skip: Label) Error!void {
        try s.unless(I32, "GreaterThanOrEqual", st, try s.c(@intFromEnum(State.waiting32)), skip);
        try s.unless(I32, "LessThanOrEqual", st, try s.c(@intFromEnum(State.waiting64)), skip);
    }

    fn notify(s: *Scheduler, f: *const tr.Func) Error!void {
        const a = &s.t.a;
        const mem = s.t.mem orelse return s.t.fail(error.Invalid, "atomic notify requires a memory", .{});
        const cursor = try a.declare(.{ .name = "__thr_notify_cursor", .type_name = I32, .init = .{ .int32 = 0 } });
        const id = try s.t.rtVar(I32);
        const first = try s.t.rtVar(I32);
        const tmp = try s.t.rtVar(I32);
        const deadline = try s.t.rtVar(I64);
        const woken = try s.t.retSym(0, .i32);
        const scan = try a.newLabel();
        const next = try a.newLabel();
        const matched = try a.newLabel();
        const end = try a.newLabel();
        // Bounds are checked even for count zero or an empty wait set.
        try a.call("SystemBitConverter.__ToInt32__SystemByteArray_SystemInt32__SystemInt32", &.{ mem, f.locals[0], tmp });
        try s.readClock(false);
        try a.copy(try s.c(0), woken);
        try a.copy(cursor, first);
        try a.copy(first, id);
        a.bind(scan);
        // Equality is sufficient for the unsigned count: the scan wakes at
        // most 64 threads, so a count with the sign bit set never limits it.
        try s.unless(I32, "Inequality", woken, f.locals[1], end);
        try s.advance(id);
        try s.get(.state, id, tmp);
        try s.unlessWaiting(tmp, next);
        try s.get(.wait_addr, id, tmp);
        try s.unless(I32, "Equality", tmp, f.locals[0], next);
        try s.get(.wait_deadline, id, deadline);
        try s.unless(I64, "GreaterThanOrEqual", deadline, try s.long(0), matched);
        try s.unless(I64, "LessThanOrEqual", deadline, s.now, matched);
        try s.wake(id, 2);
        try a.jump(next);
        a.bind(matched);
        try s.wake(id, 0);
        try a.copy(id, cursor);
        try s.op(I32, "Addition", woken, try s.c(1), woken);
        a.bind(next);
        try s.unless(I32, "Equality", id, first, scan);
        a.bind(end);
        try a.jumpIndirect(f.ra);
    }

    pub fn emitDispatcher(s: *Scheduler) Error!void {
        const a = &s.t.a;
        const id = try s.t.rtVar(I32);
        const st = try s.t.rtVar(I32);
        const earliest_id = try s.t.rtVar(I32);
        const earliest = try s.t.rtVar(I64);
        const deadline = try s.t.rtVar(I64);
        const waiting = try s.t.rtVar(Bool);
        const pc = try s.t.rtVar(U32);
        const scan = try a.newLabel();
        const next = try a.newLabel();
        const ready = try a.newLabel();
        const future = try a.newLabel();
        const idle = try a.newLabel();
        const finished = try a.newLabel();
        const zero = try s.c(0);

        if (s.table_init) |init| {
            a.bind(init.entry);
            try @import("tables.zig").initialize(s.t);
            try a.jumpIndirect(init.ra);
        }

        a.bind(s.start);
        if (s.worker) |idx| {
            if (s.t.mod.start) |start| {
                try s.t.emitCall(&s.t.funcs[start]);
                if (s.t.cg.can_throw[start]) try s.checkUncaught();
            }
            const f = &s.t.funcs[idx];
            try a.copy(s.tid, f.locals[0]);
            try s.get(.arg, s.tid, f.locals[1]);
            try a.copy(try s.t.newRac(s.done), f.ra);
            try a.jump(f.entry);
        } else try a.jump(try s.t.trapLabel());

        a.bind(s.done);
        if (s.t.exn != null) try s.checkUncaught();
        try s.state(s.tid, .done);
        a.bind(s.dispatch);
        try s.saveGlobals(s.tid, false);
        try s.set(.frame_depth, s.tid, try s.t.frameDepth());
        try s.readClock(true);
        try a.copy(try s.t.constBool(false), waiting);
        try a.copy(try s.c(-1), earliest_id);
        try a.copy(try s.long(std.math.maxInt(i64)), earliest);
        try a.copy(s.tid, id);
        a.bind(scan);
        try s.advance(id);
        try s.get(.state, id, st);
        try s.unless(I32, "Inequality", st, try s.c(@intFromEnum(State.runnable)), ready);
        try s.unlessWaiting(st, next);
        try a.copy(try s.t.constBool(true), waiting);
        try s.get(.wait_deadline, id, deadline);
        try s.unless(I64, "GreaterThanOrEqual", deadline, try s.long(0), next);
        try s.unless(I64, "LessThanOrEqual", deadline, s.now, future);
        try s.wake(id, 2);
        try a.jump(ready);
        a.bind(future);
        try s.unless(I64, "LessThanOrEqual", deadline, earliest, next);
        try a.copy(deadline, earliest);
        try a.copy(id, earliest_id);
        a.bind(next);
        try s.unless(I32, "Equality", id, s.tid, scan);
        try s.unless(I32, "GreaterThanOrEqual", earliest_id, zero, idle);
        // No agent can act before the first deadline. Remove that idle
        // interval from every finite wait. Keeping the clock in host time
        // also lets a new short wait progress after a simulated i64.MAX wait.
        const gap = try s.t.rtVar(I64);
        const adjust = try a.newLabel();
        const skip = try a.newLabel();
        try s.op(I64, "Subtraction", earliest, s.now, gap);
        try a.copy(zero, id);
        a.bind(adjust);
        try s.get(.state, id, st);
        try s.unlessWaiting(st, skip);
        try s.get(.wait_deadline, id, deadline);
        try s.unless(I64, "GreaterThanOrEqual", deadline, try s.long(0), skip);
        try s.op(I64, "Subtraction", deadline, gap, deadline);
        try s.set(.wait_deadline, id, deadline);
        a.bind(skip);
        try s.op(I32, "Addition", id, try s.c(1), id);
        try s.unless(I32, "Equality", id, try s.c(@intCast(s.count)), adjust);
        try a.copy(earliest_id, id);
        try s.wake(id, 2);
        a.bind(ready);
        try a.copy(id, s.tid);
        try s.restoreGlobals(id);
        try s.get(.frame_depth, id, try s.t.frameDepth());
        try s.op(I32, "Addition", id, try s.c(1), s.limit);
        try s.op(I32, "Multiplication", s.limit, try s.c(@intCast(s.stride)), s.limit);
        try a.copy(try s.c(s.quantum), s.budget);
        try s.get(.wait_result, id, try s.t.retSym(0, .i32));
        try s.get(.resume_pc, id, pc);
        try a.jumpIndirect(pc);
        a.bind(idle);
        try a.jumpIfFalse(waiting, finished);
        try a.jump(try s.t.trapLabel());
        a.bind(finished);
        try s.restoreGlobals(zero);
        const end = try a.newLabel();
        try a.jump(end);
        a.bind(s.abort);
        const clear = try a.newLabel();
        try s.unless(I32, "Inequality", s.tid, zero, clear);
        try s.restoreGlobals(zero);
        a.bind(clear);
        try a.call("SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid", &.{ s.columns.get(.state), zero, try s.c(@intCast(s.count)) });
        a.bind(end);
        try a.copy(zero, s.tid);
        try a.copy(try s.t.constBool(false), s.active);
        try a.jump(udon.asm_.halt);
    }
};
