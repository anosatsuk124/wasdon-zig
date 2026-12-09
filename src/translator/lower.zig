//! Function-body lowering: WASM instructions → Udon instructions.
//!
//! WASM is a stack machine; Udon has no value stack, only heap slots and
//! `EXTERN`. The lowerer therefore tracks the WASM operand stack at
//! translation time. Each stack entry says *where its value can be read* —
//! a constant, a local's slot, a shared slot, or a temporary — and code is
//! emitted only when a value has to be computed:
//!
//!     local.get a ; local.get b ; i32.add ; local.set c
//!
//! becomes a single extern call, `PUSH a; PUSH b; PUSH c; EXTERN add`:
//! the two `local.get`s only push entries, `i32.add` reads the slots
//! directly, and `local.set` retargets the add's result slot instead of
//! copying a temporary.
//!
//! Invariants that keep this sound:
//!   * An entry that aliases a slot something is about to overwrite is
//!     copied to a temporary first (`flushLocal`, `flushShared`).
//!   * At control-flow joins values live in temporaries the joining paths
//!     agree on (`Ctrl.results`); lazy entries never cross a block entry.
//!   * A result slot is retargeted only while the instruction that writes
//!     it is still the last one emitted (`Entry.def_end == here`).
//!
//! Comparison results stay `SystemBoolean` (`Entry.kind == .cond`) until a
//! consumer needs an `i32`, so compare-and-branch costs one extern.

const std = @import("std");
const wasm = @import("wasm");
const udon = @import("udon");
const tr = @import("translate.zig");
const dataflow = @import("dataflow.zig");

const Asm = udon.asm_.Asm;
const Sym = udon.asm_.Sym;
const Label = udon.asm_.Label;
const nodes = udon.nodes;
const ValType = wasm.types.ValType;
const FuncType = wasm.types.FuncType;
const Instruction = wasm.Instruction;
const Translator = tr.Translator;
const Error = tr.Error;

const no_def = std.math.maxInt(u32);

/// Local indices at and above this value name per-function scratch locals
/// used by the instruction-sequence expansions in `snippets`.
const scratch_base: u32 = 0xFFFF_FF00;
const scratch_types = [_]ValType{ .i32, .i32, .i64, .i64, .i64, .f64 };
const tmp_i0 = scratch_base + 0;
const tmp_i1 = scratch_base + 1;
const tmp_l0 = scratch_base + 2;
const tmp_l1 = scratch_base + 3;
const tmp_l2 = scratch_base + 4;
const tmp_d0 = scratch_base + 5;

const Entry = struct {
    ty: ValType,
    kind: Kind,
    uint: bool = false,
    unsigned_load: bool = false,
    /// `.konst`: the value's bit pattern.
    bits: u64 = 0,
    /// Every other kind: the slot the value is read from.
    sym: Sym = 0,
    /// `.local`: the WASM local index.
    local: u32 = 0,
    /// The entry owns `sym` (a temporary from pool `pool`).
    owned: bool = false,
    pool: u8 = 0,
    /// `.cond`: the slot holds the *negation* of the WASM condition.
    negated: bool = false,
    /// `.cond`: signature of the opposite comparison, if the extern that
    /// produced this entry can be swapped for it.
    flip: ?[]const u8 = null,
    /// The value is known to be ≥ 0 as a signed number.
    nonneg: bool = false,
    /// The signed i64 value is a sign-extension of its low 32 bits.
    fits_i32: bool = false,
    /// Bit and range facts for the Wasm operand.
    known_zero: u64 = 0,
    u32_max: u32 = std.math.maxInt(u32),
    /// Literal in the most recent modular addition or subtraction.
    addend: ?u64 = null,
    additive_op: enum { add, sub_rhs, sub_lhs } = .add,
    hoist_depth: ?usize = null,
    /// Loop-invariant operand in the most recent i32.add (`1` = rhs, `2` = lhs).
    inv_add_slot: u2 = 0,
    inv_add_sym: Sym = 0,
    inv_add_local: ?u32 = null,
    inv_add_depth: ?usize = null,
    /// Index of the `PUSH` that names `sym` as an extern's result slot.
    def: u32 = no_def,
    /// `Asm.here()` right after that extern.
    def_end: u32 = 0,
    /// The value was computed by the last instruction as `x & mask` with
    /// the constant operand pushed just before the result slot, so a
    /// further constant `&` only has to narrow that constant.
    mask: ?u64 = null,
    /// `.mem`: the load, the kind of its address operand (described by
    /// `bits` / `sym` / `local` / `owned` / `pool` as for an entry of that
    /// kind) and the offset still to be added to it.
    load: ?*const Load = null,
    short: ?tr.Short = null,
    base: Kind = .konst,
    base_nonneg: bool = false,
    base_max: u32 = std.math.maxInt(u32),
    offset: u32 = 0,

    const Kind = enum {
        konst,
        /// A WASM local's own slot.
        local,
        /// A local lowered to SystemByte. Widen only for i32 consumers.
        byte_local,
        short_local,
        /// A slot other code may overwrite: globals, return registers,
        /// fields. Copied out before anything that can write it.
        shared,
        /// A temporary; stable until the entry is consumed.
        temp,
        /// A borrowed slot the borrower keeps alive.
        alias,
        /// A `SystemBoolean` standing for an i32 that is 0 or 1.
        cond,
        /// A load that has not been emitted yet. Whoever consumes it can
        /// then do better than "read, then use": a store copies memory to
        /// memory, a test reads a Boolean, a byte feeds a byte operator.
        /// Emitted before anything that can write memory.
        mem,
    };

    /// The address operand of a `.mem` entry, without `offset`.
    fn address(e: Entry) Entry {
        return switch (e.base) {
            .konst => .{ .ty = .i32, .kind = .konst, .bits = e.bits },
            .local => .{ .ty = .i32, .kind = .local, .sym = e.sym, .local = e.local, .nonneg = e.base_nonneg, .u32_max = e.base_max },
            else => .{
                .ty = .i32,
                .kind = e.base,
                .sym = e.sym,
                .owned = e.owned,
                .pool = e.pool,
                .nonneg = e.base_nonneg,
                .u32_max = e.base_max,
                .hoist_depth = e.hoist_depth,
                .def = e.def,
                .def_end = e.def_end,
                .inv_add_slot = e.inv_add_slot,
                .inv_add_sym = e.inv_add_sym,
                .inv_add_local = e.inv_add_local,
                .inv_add_depth = e.inv_add_depth,
            },
        };
    }

    /// An unsigned byte that is still in memory.
    fn isByte(e: Entry, disable: tr.Disable) bool {
        return e.kind == .byte_local or (e.kind == .mem and e.load.?.byte and e.ty == .i32 and !disable.byte_operators);
    }

    /// A constant a `SystemByte` can hold.
    fn isByteConst(e: Entry) bool {
        return e.kind == .konst and e.ty == .i32 and e.bits <= 0xFF;
    }

    fn isZero(e: Entry) bool {
        return e.kind == .konst and e.bits == 0;
    }
};

/// What a load instruction reads and how that becomes its WASM type.
const Load = struct {
    ty: ValType,
    /// Bytes read.
    size: u8,
    /// Extern reading the value at an address.
    read: []const u8,
    /// When `read` returns a narrower .NET type: that type, and the extern
    /// widening it to `ty`.
    raw: ?[]const u8 = null,
    widen: ?[]const u8 = null,
    nonneg: bool = false,
    /// `read` returns a `SystemByte`.
    byte: bool = false,
};

const loads = struct {
    const byte_get = "SystemByteArray.__Get__SystemInt32__SystemByte";
    const u16_get = "SystemBitConverter.__ToUInt16__SystemByteArray_SystemInt32__SystemUInt16";
    const i16_get = "SystemBitConverter.__ToInt16__SystemByteArray_SystemInt32__SystemInt16";
    const i32_get = "SystemBitConverter.__ToInt32__SystemByteArray_SystemInt32__SystemInt32";

    const i32_load: Load = .{ .ty = .i32, .size = 4, .read = i32_get };
    const i64_load: Load = .{ .ty = .i64, .size = 8, .read = "SystemBitConverter.__ToInt64__SystemByteArray_SystemInt32__SystemInt64" };
    const f32_load: Load = .{ .ty = .f32, .size = 4, .read = "SystemBitConverter.__ToSingle__SystemByteArray_SystemInt32__SystemSingle" };
    const f64_load: Load = .{ .ty = .f64, .size = 8, .read = "SystemBitConverter.__ToDouble__SystemByteArray_SystemInt32__SystemDouble" };
    const i32_load8_u: Load = .{ .ty = .i32, .size = 1, .read = byte_get, .raw = "SystemByte", .widen = "SystemConvert.__ToInt32__SystemByte__SystemInt32", .nonneg = true, .byte = true };
    const i32_load16_u: Load = .{ .ty = .i32, .size = 2, .read = u16_get, .raw = "SystemUInt16", .widen = "SystemConvert.__ToInt32__SystemUInt16__SystemInt32", .nonneg = true };
    const i32_load16_s: Load = .{ .ty = .i32, .size = 2, .read = i16_get, .raw = "SystemInt16", .widen = "SystemConvert.__ToInt32__SystemInt16__SystemInt32" };
    const i64_load8_u: Load = .{ .ty = .i64, .size = 1, .read = byte_get, .raw = "SystemByte", .widen = "SystemConvert.__ToInt64__SystemByte__SystemInt64", .nonneg = true };
    const i64_load16_u: Load = .{ .ty = .i64, .size = 2, .read = u16_get, .raw = "SystemUInt16", .widen = "SystemConvert.__ToInt64__SystemUInt16__SystemInt64", .nonneg = true };
    const i64_load16_s: Load = .{ .ty = .i64, .size = 2, .read = i16_get, .raw = "SystemInt16", .widen = "SystemConvert.__ToInt64__SystemInt16__SystemInt64" };
    const i64_load32_u: Load = .{ .ty = .i64, .size = 4, .read = "SystemBitConverter.__ToUInt32__SystemByteArray_SystemInt32__SystemUInt32", .raw = "SystemUInt32", .widen = "SystemConvert.__ToInt64__SystemUInt32__SystemInt64", .nonneg = true };
    const i64_load32_s: Load = .{ .ty = .i64, .size = 4, .read = i32_get, .raw = "SystemInt32", .widen = "SystemConvert.__ToInt64__SystemInt32__SystemInt64" };
};

const Ctrl = struct {
    kind: enum { func, block, loop, if_ },
    handler: ?Label = null,
    handler_used: bool = false,
    caught: ?Sym = null,
    /// Branch target: the end of a block/if, the head of a loop.
    label: Label,
    /// Value types a branch to this frame carries.
    types: []const ValType,
    /// Loop entry slots or end-of-block join slots.
    slots: []Sym = &.{},
    /// Something branches to `label`.
    targeted: bool = false,
    /// Operand stack height below this frame.
    height: usize,
};

const Pool = struct { vector: bool = false, type_name: []const u8, free: std.ArrayList(Sym) = .empty, count: usize = 0 };

/// A value the translator itself derives from an i32 local and a constant:
/// the address `local + offset` of a memory access, or the sign-flipped
/// `local ^ 0x80000000` of an unsigned comparison. Remembered while the
/// local is unchanged so that, for instance, a load and a store of the same
/// field compute its address once.
const Derived = struct {
    op: enum { none, add, xor } = .none,
    local: u32 = 0,
    bits: u32 = 0,
};

/// A pure expression whose operands are unchanged on every path
/// around the loop. Keep its result in a slot private to this function.
pub const LoopInvariants = struct {
    writes: std.DynamicBitSetUnmanaged,
    calls: bool = false,
    expressions: std.ArrayList(Expression) = .empty,

    const Expression = struct { ext: u32, lhs: Sym, rhs: ?Sym, dst: Sym };

    pub fn inspect(self: *@This(), ins: Instruction) void {
        switch (ins) {
            .local_set, .local_tee => |i| if (i < self.writes.capacity()) self.writes.set(i),
            .call, .call_indirect, .return_call, .return_call_indirect => self.calls = true,
            else => {},
        }
    }

    fn immutable(self: *const @This(), e: Entry, depth: usize) bool {
        if (e.uint) return false;
        if (e.hoist_depth) |d| return e.kind == .alias and d <= depth;
        return e.kind == .konst or (e.kind == .local and e.local < self.writes.capacity() and !self.writes.isSet(e.local));
    }
};

pub fn lowerFunction(t: *Translator, func_index: u32) Error!void {
    var l: Lowerer = .{ .t = t, .a = &t.a, .f = &t.funcs[func_index], .f_idx = func_index };
    defer l.deinit();
    var analysis_arena = std.heap.ArenaAllocator.init(t.gpa);
    defer analysis_arena.deinit();
    const code = t.mod.codes[func_index - t.num_imported_funcs];
    if (!t.options.disable.dataflow) l.flow = try dataflow.analyze(analysis_arena.allocator(), t, l.f, code.body, false);
    try l.run(code);
}

const table_ops = @import("tables.zig");

const Lowerer = struct {
    t: *Translator,
    a: *Asm,
    f: *tr.Func,
    f_idx: u32,
    stack: std.ArrayList(Entry) = .empty,
    ctrl: std.ArrayList(Ctrl) = .empty,
    pools: std.ArrayList(Pool) = .empty,
    temp_count: u32 = 0,
    call_site: ?FrameSite = null,
    coalesced: bool = false,
    scalar_stores: bool = false,
    // One entry per provisional shared pool slot. A live range crossing a
    // call reserves a private replacement for this function.
    shared_temps: std.AutoHashMapUnmanaged(Sym, ?Sym) = .empty,
    invariant_shadows: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    loops: std.ArrayList(LoopInvariants) = .empty,
    // Sibling loops reuse slots. Nested loops have overlapping lifetimes.
    invariant_slots: std.AutoHashMapUnmanaged(struct { depth: usize, index: usize, pool: u8 }, Sym) = .empty,
    scratch: [scratch_types.len]?Sym = @splat(null),
    flow: dataflow.Analysis = .{},
    /// Which locals are live after each call (`liveness.zig`).
    live: @import("liveness.zig").Liveness = .{},
    loop_live: ?@import("liveness.zig").Liveness = null,
    /// The instruction being lowered.
    current: ?*const Instruction = null,
    next_short_local: ?tr.Short = null,
    unwind: ?Label = null,
    /// Per local: its current value is known to be ≥ 0. Tracked along
    /// straight-line code and restored at analyzed control-flow joins.
    local_nonneg: []bool = &.{},
    local_fits_i32: []bool = &.{},
    local_constants: []?u64 = &.{},
    derived: [Translator.derived_slots]Derived = @splat(.{}),
    /// The slot handed out last; its value may still be waiting to be
    /// used, so it is not the next one replaced.
    derived_last: usize = 0,

    fn deinit(self: *Lowerer) void {
        const gpa = self.t.gpa;
        self.stack.deinit(gpa);
        self.ctrl.deinit(gpa);
        self.loops.deinit(gpa);
        self.invariant_slots.deinit(gpa);
        self.shared_temps.deinit(gpa);
        self.invariant_shadows.deinit(gpa);
        for (self.pools.items) |*p| p.free.deinit(gpa);
        self.pools.deinit(gpa);
    }

    fn run(self: *Lowerer, code: wasm.module.Code) Error!void {
        const n_params = self.f.ty.params.len;
        try self.stack.ensureTotalCapacityPrecise(self.t.gpa, max_stack);
        const start = self.a.here();
        self.a.bind(self.f.entry);

        // WASM zero-initializes declared locals on every call. Slots keep
        // their value from the previous call, so locals that may be read
        // before they are written are reset here.
        const needs_init = try self.t.arena().alloc(bool, self.f.locals.len);
        @memset(needs_init, false);
        const assigned = try self.t.arena().alloc(bool, self.f.locals.len);
        @memset(assigned, false);
        @memset(assigned[0..n_params], true);
        scanInit(code.body, assigned, needs_init);
        for (needs_init, 0..) |need, i| {
            if (!need) continue;
            const zero = if (self.f.bool_locals[i]) try self.t.constBool(false) else if (self.f.byte_locals[i]) try self.t.constByte(0) else if (self.f.short_locals[i]) |short| try self.t.constShort(0, short == .unsigned) else if (self.f.unsigned[i]) try self.t.unsignedConst(self.f.local_types[i], 0) else try self.t.constSym(self.f.local_types[i], 0);
            try self.t.copyValue(self.f.local_types[i], zero, self.f.locals[i]);
        }
        // Suspension and recursive re-entry both require live caller slots.
        const recursion_enabled = self.t.meta == null or self.t.meta.?.options.recursion != .disabled;
        if ((self.t.scheduler != null or (recursion_enabled and self.t.cg.recursive[self.f_idx])) and !self.t.options.disable.liveness) {
            self.live = try @import("liveness.zig").analyzeAt(self.t.arena(), self.f.locals.len, code.body, false, &self.t.cg);
        }

        // Declared locals start at zero; parameters can be anything.
        self.local_nonneg = try self.t.arena().alloc(bool, self.f.locals.len);
        for (self.local_nonneg, 0..) |*known, i| known.* = i >= n_params;
        self.local_fits_i32 = try self.t.arena().dupe(bool, self.local_nonneg);
        self.local_constants = try self.t.arena().alloc(?u64, self.f.locals.len);
        for (self.local_constants, 0..) |*value, i| value.* = if (i >= n_params and !self.f.bool_locals[i] and !self.f.byte_locals[i] and self.f.short_locals[i] == null) 0 else null;

        try self.ctrl.append(self.t.gpa, .{ .kind = .func, .label = 0, .types = self.f.ty.results, .height = 0 });
        if (try self.lowerBody(code.body)) try self.emitReturn();
        if (self.unwind) |label| {
            self.a.bind(label);
            if (self.f.ret == .halt) try self.a.jump(try self.t.uncaughtLabel()) else try self.jumpBack();
        }
        if (self.coalesced) try self.compactFrames(start);
        for (self.a.code.items[start..]) |*ins| {
            if (ins.op == .push or ins.op == .jump_indirect) {
                if (self.shared_temps.get(ins.arg)) |replacement| {
                    if (replacement) |dst| ins.arg = dst;
                }
            }
        }
    }

    /// Mark locals that can be read before any assignment on some path.
    /// Assignments inside a nested block do not count for code after it
    /// (a branch may have skipped them), which keeps this a single pass.
    fn scanInit(body: []const Instruction, assigned: []bool, needs: []bool) void {
        for (body) |ins| switch (ins) {
            .local_get => |i| if (i < assigned.len and !assigned[i]) {
                needs[i] = true;
            },
            .local_set, .local_tee => |i| if (i < assigned.len) {
                assigned[i] = true;
            },
            .try_, .try_table => |b| {
                scanNested(b.body, assigned, needs);
                for (b.catches) |c| if (c.target == .body) scanNested(c.target.body, assigned, needs);
            },
            .block, .loop => |b| scanNested(b.body, assigned, needs),
            .if_ => |b| {
                scanNested(b.then_body, assigned, needs);
                if (b.else_body) |e| scanNested(e, assigned, needs);
            },
            .throw_, .rethrow, .throw_ref, .br, .br_table, .return_, .return_call, .return_call_indirect, .unreachable_ => return,
            else => {},
        };
    }

    fn scanNested(body: []const Instruction, assigned: []bool, needs: []bool) void {
        var copy: [256]bool = undefined;
        if (assigned.len > copy.len) {
            // Too many locals to snapshot cheaply: treat the block as
            // reading everything not yet assigned.
            markAllReads(body, assigned, needs);
            return;
        }
        @memcpy(copy[0..assigned.len], assigned);
        scanInit(body, copy[0..assigned.len], needs);
    }

    fn markAllReads(body: []const Instruction, assigned: []const bool, needs: []bool) void {
        const Sets = struct { assigned: []const bool, needs: []bool };
        wasm.instruction.forEach(body, Sets{ .assigned = assigned, .needs = needs }, struct {
            fn visit(s: Sets, ins: Instruction) void {
                if (ins == .local_get and ins.local_get < s.assigned.len and !s.assigned[ins.local_get]) s.needs[ins.local_get] = true;
            }
        }.visit);
    }

    // ------------------------------------------------------------------
    //  Slots and temporaries
    // ------------------------------------------------------------------

    fn poolFor(self: *Lowerer, type_name: []const u8) Error!u8 {
        for (self.pools.items, 0..) |p, i| if (!p.vector and std.mem.eql(u8, p.type_name, type_name)) return @intCast(i);
        try self.pools.append(self.t.gpa, .{ .type_name = type_name });
        return @intCast(self.pools.items.len - 1);
    }

    fn valPool(self: *Lowerer, ty: ValType) Error!u8 {
        if (ty != .v128) return self.poolFor(tr.udonType(ty));
        for (self.pools.items, 0..) |p, i| if (p.vector) return @intCast(i);
        try self.pools.append(self.t.gpa, .{ .type_name = "SystemInt64", .vector = true });
        return @intCast(self.pools.items.len - 1);
    }

    fn newTemp(self: *Lowerer, pool: u8) Error!Sym {
        const p = &self.pools.items[pool];
        if (p.free.pop()) |s| return s;
        if (p.vector) {
            self.temp_count += 1;
            return self.t.declareValue(.v128, .{ .name = try self.t.name("__{s}_T{d}__", .{ self.f.name, self.temp_count }), .type_name = p.type_name });
        }
        if (self.t.options.disable.shared_temps) return self.freshTemp(p.type_name);
        const sym = try self.t.sharedTemp(p.type_name, p.count);
        p.count += 1;
        try self.shared_temps.put(self.t.gpa, sym, null);
        return sym;
    }

    // Values used by the newly emitted loop control must survive the
    // copied body, including its already released temporary slots.
    pub fn loopTemp(self: *Lowerer, ty: []const u8, body: []const udon.asm_.Instr) Error!Entry {
        const pool = try self.poolFor(ty);
        const free = &self.pools.items[pool].free;
        const sym = for (free.items, 0..) |candidate, i| {
            for (body) |ins| {
                if (ins.op == .push and ins.arg == candidate) break;
            } else break free.swapRemove(i);
        } else try self.freshTemp(ty);
        return .{ .ty = .i32, .kind = .temp, .pool = pool, .owned = true, .sym = sym };
    }

    pub fn freshTemp(self: *Lowerer, type_name: []const u8) Error!Sym {
        self.temp_count += 1;
        return self.a.declare(.{
            .name = try self.t.name("__{s}_T{d}__", .{ self.f.name, self.temp_count }),
            .type_name = type_name,
            .init = tr.zeroOf(type_name),
        });
    }

    fn crossesCall(self: *Lowerer, sym: Sym) Error!void {
        const replacement = self.shared_temps.getPtr(sym) orelse return;
        if (replacement.* == null) replacement.* = try self.freshTemp(self.a.vars.items[sym].type_name);
    }

    fn protectBelow(self: *Lowerer, below: usize) Error!void {
        for (self.stack.items[0..below]) |e| {
            if (e.owned) try self.crossesCall(e.sym);
        }
    }

    fn freeTemp(self: *Lowerer, pool: u8, sym: Sym) Error!void {
        try self.pools.items[pool].free.append(self.t.gpa, sym);
    }

    fn tempOf(self: *Lowerer, ty: ValType) Error!Sym {
        return self.newTemp(try self.valPool(ty));
    }

    pub fn release(self: *Lowerer, e: Entry) Error!void {
        if (e.owned) try self.freeTemp(e.pool, e.sym);
    }

    fn localType(self: *Lowerer, i: u32) Error!ValType {
        if (i >= scratch_base) return scratch_types[i - scratch_base];
        if (i >= self.f.locals.len) return self.t.fail(error.Invalid, "function {s} uses local {d}, which it does not declare", .{ self.f.name, i });
        return self.f.local_types[i];
    }

    fn localSym(self: *Lowerer, i: u32) Error!Sym {
        if (i < scratch_base) return self.f.locals[i];
        const k = i - scratch_base;
        if (self.scratch[k] == null) self.scratch[k] = try self.freshTemp(tr.udonType(scratch_types[k]));
        return self.scratch[k].?;
    }

    // ------------------------------------------------------------------
    //  Operand stack
    // ------------------------------------------------------------------

    /// Entries are updated in place through pointers while code that
    /// pushes and pops runs, so the stack must never move: its storage is
    /// allocated once.
    const max_stack = 4096;

    fn push(self: *Lowerer, e: Entry) Error!void {
        if (self.stack.items.len == self.stack.capacity)
            return self.t.fail(error.Unsupported, "function {s} needs an operand stack deeper than {d}", .{ self.f.name, max_stack });
        self.stack.appendAssumeCapacity(e);
    }

    fn pop(self: *Lowerer) Error!Entry {
        return self.stack.pop() orelse self.t.fail(error.Invalid, "operand stack underflow in function {s}", .{self.f.name});
    }

    fn pushConst(self: *Lowerer, ty: ValType, bits: u64) Error!void {
        const nonneg = switch (ty) {
            .i32 => @as(i32, @bitCast(@as(u32, @truncate(bits)))) >= 0,
            .i64 => @as(i64, @bitCast(bits)) >= 0,
            else => false,
        };
        try self.push(.{ .ty = ty, .kind = .konst, .bits = bits, .nonneg = nonneg, .fits_i32 = ty == .i64 and std.math.cast(i32, @as(i64, @bitCast(bits))) != null });
    }

    fn pushI32(self: *Lowerer, x: i32) Error!void {
        try self.pushConst(.i32, @as(u32, @bitCast(x)));
    }

    /// A second, non-owning reference to `e`'s value. `e` must stay alive
    /// (and unconsumed) for as long as the alias is used.
    fn alias(self: *Lowerer, e: *Entry) Error!Entry {
        if (e.kind == .konst) return e.*;
        return .{ .ty = e.ty, .kind = .alias, .sym = try self.operand(e), .hoist_depth = if (e.kind == .alias) e.hoist_depth else null, .nonneg = e.nonneg, .fits_i32 = e.fits_i32 };
    }

    const UOp = enum { Addition, Subtraction, Multiplication, Division, LogicalAnd, LogicalOr, LogicalXor, LeftShift, RightShift, Equality, Inequality, LessThan, LessThanOrEqual, GreaterThan, GreaterThanOrEqual };
    fn uintSig(ty: ValType, op: UOp) []const u8 {
        const signatures = comptime blk: {
            var table: [2][std.meta.fields(UOp).len][]const u8 = undefined;
            for ([_]ValType{ .i32, .i64 }, &table) |t, *row| {
                const u = tr.uintType(t);
                for (std.enums.values(UOp), row) |o, *sig| {
                    const rhs = if (o == .LeftShift or o == .RightShift) "SystemInt32" else u;
                    const ret = if (@intFromEnum(o) >= @intFromEnum(UOp.Equality)) "SystemBoolean" else u;
                    sig.* = u ++ ".__op_" ++ @tagName(o) ++ "__" ++ u ++ "_" ++ rhs ++ "__" ++ ret;
                }
            }
            break :blk table;
        };
        return signatures[tr.typeIndex(ty)][@intFromEnum(op)];
    }

    fn unsignedSite(self: *Lowerer) bool {
        if (self.t.options.disable.unsigned_locals) return false;
        return if (self.current) |site| self.f.unsigned_ops.get(site) orelse true else true;
    }

    fn uintLoad(e: Entry) bool {
        if (e.kind != .mem) return false;
        const op = e.load.?;
        return op == &loads.i32_load or op == &loads.i64_load or op == &loads.i32_load8_u or op == &loads.i64_load8_u or op == &loads.i32_load16_u or op == &loads.i64_load16_u or op == &loads.i64_load32_u;
    }

    fn uintOperand(self: *Lowerer, e: *Entry) Error!Sym {
        if (e.kind == .konst) return self.t.unsignedConst(e.ty, e.bits);
        if (e.uint) return e.sym;
        if (e.kind == .byte_local) {
            e.* = try self.compute(.i32, try self.poolFor("SystemUInt32"), "SystemConvert.__ToUInt32__SystemByte__SystemUInt32", &.{e.sym});
            e.nonneg = true;
            e.uint = true;
        } else if (e.kind == .short_local and e.short == .unsigned) {
            const raw = e.*;
            e.* = try self.compute(.i32, try self.poolFor("SystemUInt32"), "SystemConvert.__ToUInt32__SystemUInt16__SystemUInt32", &.{raw.sym});
            try self.release(raw);
            e.nonneg = true;
            e.uint = true;
        } else if (uintLoad(e.*)) {
            const ty = e.ty;
            const op = e.load.?;
            const pool = try self.poolFor(tr.uintType(ty));
            const mem = (try self.memory()).sym;
            const addr = try self.loadAddress(e);
            if (op == &loads.i32_load or op == &loads.i64_load) {
                const sig = if (ty == .i32) "SystemBitConverter.__ToUInt32__SystemByteArray_SystemInt32__SystemUInt32" else "SystemBitConverter.__ToUInt64__SystemByteArray_SystemInt32__SystemUInt64";
                e.* = try self.compute(ty, pool, sig, &.{ mem, addr });
            } else {
                const sig = if (op == &loads.i64_load32_u) "SystemConvert.__ToUInt64__SystemUInt32__SystemUInt64" else if (op.size == 2) (if (ty == .i32) "SystemConvert.__ToUInt32__SystemUInt16__SystemUInt32" else "SystemConvert.__ToUInt64__SystemUInt16__SystemUInt64") else if (ty == .i32) "SystemConvert.__ToUInt32__SystemByte__SystemUInt32" else "SystemConvert.__ToUInt64__SystemByte__SystemUInt64";
                e.* = try self.compute(ty, pool, sig, &.{try self.readRaw(op, mem, addr)});
                e.nonneg = true;
                e.fits_i32 = op.size < 4;
            }
            e.uint = true;
        } else {
            if (e.kind == .local and e.ty == .i32 and self.current != null) switch (self.current.?.*) {
                .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u => {
                    if (try self.invariant(.i64, "SystemInt64", "SystemConvert.__ToInt64__SystemInt32__SystemInt64", e.*, null)) |wide| {
                        const mask = Entry{ .ty = .i64, .kind = .konst, .bits = 0xffffffff };
                        const low = (try self.invariantBinary(.i64, .and_, wide, mask)).?;
                        e.* = (try self.invariant(.i32, "SystemUInt32", "SystemConvert.__ToUInt32__SystemInt64__SystemUInt32", low, null)).?;
                        e.uint = true;
                        return e.sym;
                    }
                },
                else => {},
            };
            _ = try self.operand(e);
            try self.changeDomain(e, true);
        }
        return e.sym;
    }

    fn changeDomain(self: *Lowerer, e: *Entry, want_uint: bool) Error!void {
        const ty = e.ty;
        const nonneg = e.nonneg;
        const fits = e.fits_i32;
        const wide = ty == .i64;
        const pool = try self.poolFor(if (want_uint) tr.uintType(ty) else tr.udonType(ty));
        const src = e.sym;
        try self.release(e.*);
        if (nonneg) {
            const sig = if (want_uint) (if (wide) "SystemConvert.__ToUInt64__SystemInt64__SystemUInt64" else "SystemConvert.__ToUInt32__SystemInt32__SystemUInt32") else (if (wide) "SystemConvert.__ToInt64__SystemUInt64__SystemInt64" else "SystemConvert.__ToInt32__SystemUInt32__SystemInt32");
            e.* = try self.compute(ty, pool, sig, &.{src});
        } else {
            // Both representations have identical low bits. Widening i32 to
            // i64 supplies an unchecked low word without any array traffic.
            if (want_uint and !wide) {
                const temp = try self.compute(.i64, try self.valPool(.i64), "SystemConvert.__ToInt64__SystemInt32__SystemInt64", &.{src});
                try self.a.call(binSig(.i64, .and_), &.{ temp.sym, try self.t.constSym(.i64, 0xffffffff), temp.sym });
                e.* = try self.compute(.i32, pool, "SystemConvert.__ToUInt32__SystemInt64__SystemUInt32", &.{temp.sym});
                try self.release(temp);
            } else {
                const sign: u64 = if (wide) 1 << 63 else 1 << 31;
                const sig = if (want_uint) "SystemConvert.__ToUInt64__SystemInt64__SystemUInt64" else if (wide) "SystemConvert.__ToInt64__SystemUInt64__SystemInt64" else "SystemConvert.__ToInt32__SystemUInt32__SystemInt32";
                const bpool = try self.poolFor("SystemBoolean");
                const ok = try self.newTemp(bpool);
                if (want_uint) {
                    try self.a.call(cmpSig(ty, .ge), &.{ src, try self.t.constSym(ty, 0), ok });
                } else {
                    try self.a.call(uintSig(ty, .LessThan), &.{ src, try self.t.unsignedConst(ty, sign), ok });
                }
                const high = try self.a.newLabel();
                const end = try self.a.newLabel();
                try self.a.jumpIfFalse(ok, high);
                try self.freeTemp(bpool, ok);
                const dst = try self.newTemp(pool);
                try self.a.call(sig, &.{ src, dst });
                try self.a.jump(end);
                self.a.bind(high);
                // Clear the set sign bit before the checked conversion and
                // restore it in the destination's physical representation.
                const sp = try self.poolFor(if (want_uint) tr.udonType(ty) else tr.uintType(ty));
                const low = try self.newTemp(sp);
                const sm = try self.t.constSym(ty, sign);
                const um = try self.t.unsignedConst(ty, sign);
                try self.a.call(if (want_uint) binSig(ty, .xor) else uintSig(ty, .LogicalXor), &.{ src, if (want_uint) sm else um, low });
                try self.a.call(sig, &.{ low, dst });
                try self.a.call(if (want_uint) uintSig(ty, .LogicalXor) else binSig(ty, .xor), &.{ dst, if (want_uint) um else sm, dst });
                try self.freeTemp(sp, low);
                self.a.bind(end);
                e.* = .{ .ty = ty, .kind = .temp, .sym = dst, .owned = true, .pool = pool };
            }
        }
        e.uint = want_uint;
        e.nonneg = nonneg;
        e.fits_i32 = fits;
    }

    fn unsignedBinary(self: *Lowerer, ty: ValType, op: UOp, a: *Entry, b: *Entry) Error!void {
        const lhs = try self.uintOperand(a);
        const shift = op == .LeftShift or op == .RightShift;
        if (shift and b.ty == .i64) try self.shiftCount(b);
        const rhs = if (shift) try self.operand(b) else try self.uintOperand(b);
        try self.release(a.*);
        try self.release(b.*);
        var result_ = try self.compute(ty, try self.poolFor(tr.uintType(ty)), uintSig(ty, op), &.{ lhs, rhs });
        result_.uint = true;
        try self.push(result_);
    }

    /// Slot the entry's value can be read from, as its WASM type.
    fn operand(self: *Lowerer, e: *Entry) Error!Sym {
        if (e.uint) try self.changeDomain(e, false);
        switch (e.kind) {
            .konst => return self.t.constSym(e.ty, e.bits),
            .local, .shared, .temp, .alias => return e.sym,
            .byte_local, .short_local => {
                const load_ = if (e.short) |short| shortLoad(short) else &loads.i32_load8_u;
                const raw = e.*;
                e.* = try self.compute(.i32, try self.valPool(.i32), load_.widen.?, &.{raw.sym});
                try self.release(raw);
                e.nonneg = load_.nonneg or raw.nonneg;
                return e.sym;
            },
            .mem => {
                try self.loadNow(e);
                return e.sym;
            },
            .cond => {
                const b = try self.condBool(e, true);
                var number = try self.compute(.i32, try self.valPool(.i32), "SystemConvert.__ToInt32__SystemBoolean__SystemInt32", &.{b});
                number.nonneg = true;
                try self.release(e.*);
                e.* = number;
                return number.sym;
            },
        }
    }

    /// A `SystemBoolean` slot for the entry's i32 value with whichever
    /// sense costs nothing: true when the value is non-zero if
    /// `!e.negated` afterwards, true when it is zero otherwise. `want` is
    /// the sense preferred when there is a free choice. `e` still has to be
    /// released by the caller.
    fn condAny(self: *Lowerer, e: *Entry, want: bool) Error!Sym {
        // A byte in memory tests in one extern, but only for "non-zero".
        if (e.isByte(self.t.options.disable) or (!self.t.options.disable.boolean_ops and e.kind == .mem and e.load.? == &loads.i32_load16_u)) return self.condBool(e, true);
        if (e.kind != .cond) return self.condBool(e, want);
        // The slot holds the opposite sense: swap the comparison that
        // produced it if that is still the last instruction.
        if (e.negated == want and e.flip != null and e.owned and e.def_end == self.a.here()) {
            const code = self.a.code.items;
            code[code.len - 1].arg = try self.a.internExtern(e.flip.?);
            e.flip = null;
            e.negated = !e.negated;
        }
        return e.sym;
    }

    /// A `SystemBoolean` slot that is true exactly when the entry's i32
    /// value is non-zero (`want`) or zero (`!want`). `e` still has to be
    /// released by the caller.
    fn condBool(self: *Lowerer, e: *Entry, want: bool) Error!Sym {
        if (e.kind == .cond) {
            const s = try self.condAny(e, want);
            if (e.negated != want) return s;
            const pool = try self.poolFor("SystemBoolean");
            const d = if (e.owned) e.sym else try self.newTemp(pool);
            try self.a.call("SystemBoolean.__op_UnaryNegation__SystemBoolean__SystemBoolean", &.{ e.sym, d });
            e.* = .{ .ty = .i32, .kind = .cond, .sym = d, .owned = true, .pool = pool, .negated = !e.negated };
            return d;
        }
        if (e.uint) {
            const op: UOp = if (want) .Inequality else .Equality;
            const ty = e.ty;
            const x = e.sym;
            try self.release(e.*);
            e.* = try self.compute(.i32, try self.poolFor("SystemBoolean"), uintSig(ty, op), &.{ x, try self.t.unsignedConst(ty, 0) });
            e.kind = .cond;
            e.negated = !want;
            return e.sym;
        }
        if (e.kind == .mem and e.isByte(self.t.options.disable)) {
            // "Is this byte non-zero" is a single read.
            const mem = try self.memory();
            const sa = try self.loadAddress(e);
            const pool = try self.poolFor("SystemBoolean");
            const d = try self.newTemp(pool);
            try self.a.call("SystemBitConverter.__ToBoolean__SystemByteArray_SystemInt32__SystemBoolean", &.{ mem.sym, sa, d });
            e.* = .{ .ty = .i32, .kind = .cond, .sym = d, .owned = true, .pool = pool };
            return self.condBool(e, want);
        }
        if (!self.t.options.disable.boolean_ops and e.kind == .short_local) {
            const raw = e.*;
            const short = raw.short.?;
            if (!want) {
                const sig = if (short == .signed) narrowCmpSig("SystemInt16", .eq) else narrowCmpSig("SystemUInt16", .eq);
                e.* = try self.compute(.i32, try self.poolFor("SystemBoolean"), sig, &.{ e.sym, try self.t.constShort(0, short == .unsigned) });
            } else {
                const sig = if (short == .signed) "SystemConvert.__ToBoolean__SystemInt16__SystemBoolean" else "SystemConvert.__ToBoolean__SystemUInt16__SystemBoolean";
                e.* = try self.compute(.i32, try self.poolFor("SystemBoolean"), sig, &.{e.sym});
            }
            try self.release(raw);
            e.kind = .cond;
            e.negated = !want;
            return e.sym;
        }
        if (!self.t.options.disable.boolean_ops and (e.kind == .byte_local or (e.kind == .mem and e.load.? == &loads.i32_load16_u))) {
            const raw = if (e.kind == .byte_local) e.sym else try self.readRaw(e.load.?, (try self.memory()).sym, try self.loadAddress(e));
            const conv = if (e.kind == .byte_local) "SystemConvert.__ToBoolean__SystemByte__SystemBoolean" else "SystemConvert.__ToBoolean__SystemUInt16__SystemBoolean";
            e.* = try self.compute(.i32, try self.poolFor("SystemBoolean"), conv, &.{raw});
            e.kind = .cond;
            return self.condBool(e, want);
        }
        const x = try self.operand(e);
        const pool = try self.poolFor("SystemBoolean");
        try self.release(e.*);
        const d = try self.newTemp(pool);
        if (want) {
            try self.a.call("SystemConvert.__ToBoolean__SystemInt32__SystemBoolean", &.{ x, d });
        } else {
            try self.a.call(cmpSig(.i32, .eq), &.{ x, try self.t.constI32(0), d });
        }
        e.* = .{ .ty = .i32, .kind = .cond, .sym = d, .owned = true, .pool = pool, .negated = !want };
        return d;
    }

    /// Jump to `label` when the i32 condition `e` is non-zero (`when`) or
    /// zero (`!when`). `e` still has to be released by the caller.
    ///
    /// `JUMP_IF_FALSE` jumps on false, so a slot with the wrong sense would
    /// need inverting. That is an extern; jumping over an unconditional
    /// jump is not.
    fn branchIf(self: *Lowerer, e: *Entry, when: bool, label: Label) Error!void {
        const b = try self.condAny(e, !when);
        if (e.negated == when) return self.a.jumpIfFalse(b, label);
        const skip = try self.a.newLabel();
        try self.a.jumpIfFalse(b, skip);
        try self.a.jump(label);
        self.a.bind(skip);
    }

    /// Emit `sig(ins…) → new temporary` and push the result.
    fn result(self: *Lowerer, ty: ValType, sig: []const u8, ins: []const Sym) Error!void {
        try self.resultIn(ty, try self.valPool(ty), sig, ins);
    }

    fn resultIn(self: *Lowerer, ty: ValType, pool: u8, sig: []const u8, ins: []const Sym) Error!void {
        try self.push(try self.compute(ty, pool, sig, ins));
    }

    /// Emit `sig(ins…) → new temporary` and return the entry for it.
    fn compute(self: *Lowerer, ty: ValType, pool: u8, sig: []const u8, ins: []const Sym) Error!Entry {
        return self.computeWithOrigin(ty, pool, sig, ins, .synthesized);
    }

    fn computeWithOrigin(self: *Lowerer, ty: ValType, pool: u8, sig: []const u8, ins: []const Sym, origin: udon.asm_.CallOrigin) Error!Entry {
        const d = try self.newTemp(pool);
        for (ins) |s| try self.a.push(s);
        const def = self.a.here();
        try self.a.push(d);
        try self.a.callWithOrigin(sig, &.{}, origin);
        return .{ .ty = ty, .kind = .temp, .sym = d, .owned = true, .pool = pool, .def = def, .def_end = self.a.here() };
    }

    fn resultCond(self: *Lowerer, sig: []const u8, flip: ?[]const u8, ins: []const Sym) Error!void {
        var e = try self.compute(.i32, try self.poolFor("SystemBoolean"), sig, ins);
        e.kind = .cond;
        e.flip = flip;
        e.nonneg = true;
        try self.push(e);
    }

    /// Put the entry's value in `dst` and release the entry. When the value
    /// was just computed into a temporary, the computation is retargeted to
    /// write `dst` directly.
    fn store(self: *Lowerer, entry: Entry, dst: Sym) Error!void {
        var e = entry;
        if (e.uint) try self.changeDomain(&e, false);
        if (e.kind == .mem) try self.loadNow(&e);
        switch (e.kind) {
            .temp => if (e.def != no_def and e.def_end == self.a.here()) {
                self.a.code.items[e.def].arg = dst;
            } else try self.t.copyValue(e.ty, e.sym, dst),
            .cond => {
                const b = try self.condBool(&e, true);
                try self.a.call("SystemConvert.__ToInt32__SystemBoolean__SystemInt32", &.{ b, dst });
            },
            else => {
                const s = try self.operand(&e);
                try self.t.copyValue(e.ty, s, dst);
            },
        }
        try self.release(e);
    }

    fn materialize(self: *Lowerer, e: *Entry) Error!void {
        if (e.uint) {
            if (e.owned) return;
            const pool = try self.poolFor(tr.uintType(e.ty));
            const dst = try self.newTemp(pool);
            try self.a.copy(e.sym, dst);
            e.kind = .temp;
            e.owned = true;
            e.sym = dst;
            e.pool = pool;
            e.def = no_def;
            e.hoist_depth = null;
            return;
        }
        if (e.kind == .byte_local or e.kind == .short_local) {
            _ = try self.operand(e);
            return;
        }
        if (e.kind == .cond) {
            const pool = try self.poolFor("SystemBoolean");
            const d = try self.newTemp(pool);
            try self.a.copy(e.sym, d);
            e.sym = d;
            e.owned = true;
            e.pool = pool;
            e.flip = null;
            e.hoist_depth = null;
            e.def = no_def;
            return;
        }
        const pool = try self.valPool(e.ty);
        const d = try self.newTemp(pool);
        try self.t.copyValue(e.ty, e.sym, d);
        e.* = .{ .ty = e.ty, .kind = .temp, .sym = d, .owned = true, .pool = pool, .nonneg = e.nonneg, .fits_i32 = e.fits_i32 };
    }

    /// Detach every pending reference to local `i` before it is overwritten.
    fn flushLocal(self: *Lowerer, i: u32) Error!void {
        const slot = if (self.isBoolLocal(i)) try self.localSym(i) else null;
        for (self.stack.items) |*e| {
            if ((e.kind == .local or e.kind == .byte_local or e.kind == .short_local) and e.local == i) try self.materialize(e);
            if (e.kind == .mem and e.base == .local and e.local == i) try self.materializeLoad(e);
            if (e.kind == .cond and !e.owned and e.sym == slot) try self.materialize(e);
        }
        self.forgetDerivedFrom(i);
    }

    /// Local `i` has a new value: what was derived from the old one is
    /// stale.
    fn forgetDerivedFrom(self: *Lowerer, i: u32) void {
        for (&self.derived) |*d| if (d.local == i) {
            d.op = .none;
        };
    }

    /// Slot holding `local <op> bits`, computed now unless it was computed
    /// since the local last changed. Valid until the next call to this
    /// function but one, so use it at once.
    fn derive(self: *Lowerer, op: @FieldType(Derived, "op"), local: u32, local_sym: Sym, bits: u32) Error!Sym {
        const operation: Bin = if (op == .add) .add else .xor;
        if (try self.invariantBinary(.i32, operation, .{ .ty = .i32, .kind = .local, .local = local, .sym = local_sym }, .{ .ty = .i32, .kind = .konst, .bits = bits })) |entry| return entry.sym;
        var free: ?usize = null;
        for (self.derived, 0..) |d, k| {
            if (d.op == op and d.local == local and d.bits == bits and !self.t.options.disable.derived) {
                self.derived_last = k;
                return self.t.derivedSym(k);
            }
            if (d.op == .none and free == null) free = k;
        }
        const k = free orelse (self.derived_last + 1) % self.derived.len;
        const slot = try self.t.derivedSym(k);
        try self.a.call(binSig(.i32, if (op == .add) .add else .xor), &.{ local_sym, try self.t.constI32(@bitCast(bits)), slot });
        self.derived[k] = .{ .op = op, .local = local, .bits = bits };
        self.derived_last = k;
        return slot;
    }

    /// Control can arrive here from somewhere else, or other code has run:
    /// nothing derived earlier can be relied on.
    fn forgetDerived(self: *Lowerer) void {
        self.derived = @splat(.{});
    }

    /// A label other code jumps to: what was known along the way here need
    /// not hold on the other ways in.
    fn bindJoin(self: *Lowerer, label: Label, snapshot: ?[]dataflow.Fact) void {
        self.a.bind(label);
        self.forgetDerived();
        if (snapshot != null) return self.restore(snapshot);
        @memset(self.local_nonneg, false);
        @memset(self.local_fits_i32, false);
        @memset(self.local_constants, null);
    }

    fn restore(self: *Lowerer, snapshot: ?[]dataflow.Fact) void {
        for (snapshot orelse return, 0..) |f, i| {
            self.local_nonneg[i] = f.nonneg;
            self.local_fits_i32[i] = f.fits_i32;
            self.local_constants[i] = if (self.f.byte_locals[i] or self.f.short_locals[i] != null or self.f.bool_locals[i]) null else f.const_val;
        }
    }

    fn isBoolLocal(self: *const Lowerer, i: u32) bool {
        return i < self.f.bool_locals.len and self.f.bool_locals[i];
    }

    /// `local.set` of a local kept as a `SystemBoolean`.
    fn setBoolLocal(self: *Lowerer, i: u32) Error!bool {
        var v = try self.pop();
        const dst = try self.localSym(i);
        try self.flushLocal(i);
        if (v.kind == .konst) {
            try self.a.copy(try self.t.constBool(v.bits != 0), dst);
            return true;
        }
        const b = try self.condBool(&v, true);
        // A comparison that has just been emitted writes the local itself.
        if (v.owned and v.def != no_def and v.def_end == self.a.here()) {
            self.a.code.items[v.def].arg = dst;
        } else if (b != dst) try self.a.copy(b, dst);
        try self.release(v);
        return true;
    }

    fn localNonneg(self: *const Lowerer, i: u32) bool {
        if (self.t.options.disable.masks) return false;
        return i < self.local_nonneg.len and self.local_nonneg[i];
    }

    /// Detach pending references to shared slot `sym` (or to all shared
    /// slots) among the first `count` stack entries.
    fn flushShared(self: *Lowerer, sym: ?Sym, count: usize) Error!void {
        for (self.stack.items[0..count]) |*e| {
            const is_shared = e.kind == .shared or (e.kind == .cond and !e.owned);
            if (is_shared and (sym == null or sym.? == e.sym)) try self.materialize(e);
        }
    }

    /// Before entering a block: nothing below may depend on slots the block
    /// can write, because a write inside one arm cannot be compensated on
    /// the other.
    fn flushForBlock(self: *Lowerer) Error!void {
        for (self.stack.items) |*e| switch (e.kind) {
            .local, .byte_local, .short_local, .shared => try self.materialize(e),
            .cond => if (!e.owned) try self.materialize(e),
            .mem => try self.loadNow(e),
            .konst, .temp, .alias => {},
        };
    }

    fn truncate(self: *Lowerer, height: usize) Error!void {
        while (self.stack.items.len > height) try self.release(self.stack.pop().?);
    }

    // ------------------------------------------------------------------
    //  Control flow
    // ------------------------------------------------------------------

    fn blockType(self: *Lowerer, bt: wasm.types.BlockType) Error!FuncType {
        const one = struct {
            const i32_ = [_]ValType{.i32};
            const i64_ = [_]ValType{.i64};
            const f32_ = [_]ValType{.f32};
            const f64_ = [_]ValType{.f64};
        };
        return switch (bt) {
            .empty => .{ .params = &.{}, .results = &.{} },
            .value => |v| .{ .params = &.{}, .results = switch (v) {
                .i32 => &one.i32_,
                .i64 => &one.i64_,
                .f32 => &one.f32_,
                .f64 => &one.f64_,
                .v128 => &.{.v128},
                .exnref => &.{.exnref},
                .exnref_nonnull => &.{.exnref_nonnull},
                .funcref => &.{.funcref},
                .externref => &.{.externref},
            } },
            .type_index => |i| blk: {
                if (i >= self.t.mod.types_.len) return self.t.fail(error.Invalid, "block type index {d} out of range", .{i});
                break :blk self.t.mod.types_[i];
            },
        };
    }

    fn operandBase(self: *Lowerer, types: []const ValType) Error!usize {
        const height = std.math.sub(usize, self.stack.items.len, types.len) catch return self.t.fail(error.Invalid, "missing operands in function {s}", .{self.f.name});
        for (self.stack.items[height..], types) |e, ty| if (!ty.accepts(e.ty))
            return self.t.fail(error.Invalid, "operand type mismatch in function {s}", .{self.f.name});
        return height;
    }

    fn slotsFor(self: *Lowerer, types: []const ValType) Error![]Sym {
        const slots = try self.t.arena().alloc(Sym, types.len);
        for (slots, types) |*s, ty| s.* = try self.tempOf(ty);
        return slots;
    }

    fn ensureLabelSlots(self: *Lowerer, c: *Ctrl) Error!void {
        c.targeted = true;
        if (c.slots.len == c.types.len) return;
        c.slots = try self.slotsFor(c.types);
    }

    /// Copy the top `types.len` values into the frame's join slots without
    /// disturbing the stack (the fall-through path still needs them).
    fn copyToLabel(self: *Lowerer, c: *Ctrl) Error!void {
        try self.ensureLabelSlots(c);
        const base = try self.operandBase(c.types);
        for (c.slots, 0..) |dst, k| {
            const s = try self.operand(&self.stack.items[base + k]);
            try self.t.copyValue(c.types[k], s, dst);
        }
    }

    /// Move the top values into the join slots, consuming them.
    fn moveToLabel(self: *Lowerer, c: *Ctrl) Error!void {
        try self.ensureLabelSlots(c);
        try self.passArguments(c.slots, &.{}, true);
    }

    fn pushSlots(self: *Lowerer, slots: []const Sym, types: []const ValType) Error!void {
        for (slots, types) |s, ty| try self.push(.{ .ty = ty, .kind = .temp, .sym = s, .owned = true, .pool = try self.valPool(ty) });
    }

    /// The body owns its operand temporaries. Reserved input slots stay
    /// disjoint from branch arguments, selectors and all enclosing labels.
    fn pushSlotCopies(self: *Lowerer, slots: []const Sym, types: []const ValType) Error!void {
        for (slots, types) |src, ty| {
            var e = Entry{ .ty = ty, .kind = .alias, .sym = src };
            try self.materialize(&e);
            try self.push(e);
        }
    }

    const StoreRun = struct {
        base: ?u32,
        offset: u64,
        size: u8,
        bits: u64 = 0,
        source: ?u64 = null,
        length: usize,
    };

    fn storePiece(body: []const Instruction) ?StoreRun {
        if (body.len < 3) return null;
        const base: ?u32 = switch (body[0]) {
            .local_get => |i| i,
            .i32_const => null,
            else => return null,
        };
        var v: StoreRun = .{ .base = base, .offset = if (base == null) @as(u32, @bitCast(body[0].i32_const)) else 0, .size = 0, .length = 3 };
        const copy_size: u8 = if (body.len >= 4 and body[1] == .i32_const) switch (body[2]) {
            .i32_load, .f32_load => 4,
            .i64_load, .f64_load => 8,
            .i32_load8_u, .i32_load8_s, .i64_load8_u, .i64_load8_s => 1,
            .i32_load16_u, .i32_load16_s, .i64_load16_u, .i64_load16_s => 2,
            .i64_load32_s, .i64_load32_u => 4,
            else => 0,
        } else 0;
        if (copy_size != 0) {
            if (base != null) return null;
            const m = switch (body[2]) {
                inline else => |arg| if (@TypeOf(arg) == wasm.instruction.MemArg) arg else return null,
            };
            if (m.atomic) return null;
            v.source = @as(u64, @as(u32, @bitCast(body[1].i32_const))) + m.offset;
            v.length = 4;
        } else v.bits = switch (body[1]) {
            .i32_const => |n| @as(u32, @bitCast(n)),
            .i64_const => |n| @bitCast(n),
            .f32_const => |n| @as(u32, @bitCast(n)),
            .f64_const => |n| @bitCast(n),
            else => return null,
        };
        const store_op = body[v.length - 1];
        v.size = switch (store_op) {
            .i32_store8, .i64_store8 => 1,
            .i32_store16, .i64_store16 => 2,
            .i32_store, .f32_store, .i64_store32 => 4,
            .i64_store, .f64_store => 8,
            else => return null,
        };
        if (copy_size != 0 and copy_size != v.size) return null;
        const m = switch (store_op) {
            inline else => |arg| if (@TypeOf(arg) == wasm.instruction.MemArg) arg else return null,
        };
        if (m.atomic) return null;
        v.offset += m.offset;
        return v;
    }

    fn coalesce(self: *Lowerer, body: []const Instruction) Error!usize {
        const first = storePiece(body) orelse return 0;
        const bound: u64 = if (first.base != null) (if (self.flow.values.get(&body[0])) |f| f.u32_max else std.math.maxInt(u32)) else 0;
        const memory_bytes = @as(u64, self.t.initial_pages) << 16;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.t.gpa);
        var used: usize = 0;
        var count: usize = 0;
        // Cap speculative scanning when overlapping copy runs cannot merge.
        while (storePiece(body[used..])) |piece| {
            if (count == 128) break;
            if (piece.base != first.base or piece.offset != first.offset + bytes.items.len or
                (first.source == null) != (piece.source == null)) break;
            if (piece.source) |addr| {
                if (addr != first.source.? + bytes.items.len or addr + piece.size > memory_bytes) break;
            }
            // Both BlockCopy and Clear validate their whole range before
            // writing. Preserve the Wasm prefix on a later store's trap.
            if (piece.offset + piece.size > memory_bytes) break;
            var raw: [8]u8 = undefined;
            std.mem.writeInt(u64, &raw, piece.bits, .little);
            try bytes.appendSlice(self.t.gpa, raw[0..piece.size]);
            used += piece.length;
            count += 1;
        }
        if (count < 2) return 0;
        if (first.source) |src| {
            if (src < first.offset + bytes.items.len and first.offset < src + bytes.items.len) return 0;
        }
        const limit = memory_bytes - (first.offset + bytes.items.len);
        const guarded = bound > limit;
        if (guarded and count < 3) return 0;
        try self.flushLoads();
        const slow = if (guarded) try self.a.newLabel() else null;
        if (slow) |label| {
            try self.flushForBlock();
            _ = try self.lowerInstr(.{ .local_get = first.base.? });
            try self.pushI32(@intCast(limit));
            try self.compare(.i32, .le, true);
            var cond = try self.pop();
            try self.branchIf(&cond, false, label);
            try self.release(cond);
        }
        var base: Entry = .{ .ty = .i32, .kind = .konst };
        if (first.base) |i| {
            // The address may have a narrowed physical representation.
            _ = try self.lowerInstr(.{ .local_get = i });
            base = try self.pop();
            base.nonneg = true;
        }
        const dst = try self.effectiveAddress(&base, @intCast(first.offset));
        const mem = (try self.memory()).sym;
        const n = try self.t.constI32(@intCast(bytes.items.len));
        if (first.source) |src| {
            try self.a.call(block_copy, &.{ mem, try self.t.constI32(@intCast(src)), mem, dst, n });
        } else if (std.mem.allEqual(u8, bytes.items, 0)) {
            try self.a.call("SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid", &.{ mem, dst, n });
        } else {
            const start = self.t.pool_bytes.items.len;
            try self.t.pool_bytes.appendSlice(self.t.arena(), bytes.items);
            try self.a.call(block_copy, &.{ try self.t.poolSym(), try self.t.constI32(@intCast(start)), mem, dst, n });
        }
        try self.release(base);
        if (slow) |scalar| {
            const end = try self.a.newLabel();
            try self.a.jump(end);
            self.bindJoin(scalar, null);
            self.scalar_stores = true;
            defer self.scalar_stores = false;
            _ = try self.lowerBody(body[0..used]);
            self.bindJoin(end, null);
        }
        return used;
    }

    fn sameValue(a: Entry, b: Entry) bool {
        if (a.kind != b.kind or a.ty != b.ty or a.uint != b.uint) return false;
        return switch (a.kind) {
            .konst => a.bits == b.bits,
            .local, .byte_local, .short_local, .shared, .alias => a.sym == b.sym,
            else => false,
        };
    }

    fn minMax(self: *Lowerer, ins: Instruction) Error!bool {
        const greater = switch (ins) {
            .i32_lt_s, .i32_le_s, .i64_lt_s, .i64_le_s, .i32_lt_u, .i32_le_u, .i64_lt_u, .i64_le_u => false,
            .i32_gt_s, .i32_ge_s, .i64_gt_s, .i64_ge_s, .i32_gt_u, .i32_ge_u, .i64_gt_u, .i64_ge_u => true,
            else => return false,
        };
        const stack = self.stack.items;
        if (stack.len < 4) return false;
        const ops = stack[stack.len - 4 ..][0..4];
        const swapped = if (sameValue(ops[0], ops[2]) and sameValue(ops[1], ops[3])) false else if (sameValue(ops[0], ops[3]) and sameValue(ops[1], ops[2])) true else return false;
        const unsigned = switch (ins) {
            .i32_lt_u, .i32_le_u, .i64_lt_u, .i64_le_u, .i32_gt_u, .i32_ge_u, .i64_gt_u, .i64_ge_u => !(ops[0].nonneg and ops[1].nonneg),
            else => false,
        };
        const ty = ops[0].ty;
        if (unsigned and !(ops[0].uint or ops[1].uint)) {
            if (!(ops[0].nonneg or ops[1].nonneg)) return false;
            // A high-bit word exceeds every nonnegative signed word. On
            // the other path the native signed Min/Max gives unsigned order.
            const x: usize = @intFromBool(ops[0].nonneg);
            const wide = try self.operand(&ops[x]);
            const bounded = try self.operand(&ops[1 - x]);
            const maximum = swapped != greater;
            const dst = try self.newTemp(try self.valPool(ty));
            try self.a.copy(if (maximum) wide else bounded, dst);
            const positive = try self.compute(.i32, try self.poolFor("SystemBoolean"), cmpSig(ty, .ge), &.{ wide, try self.t.constSym(ty, 0) });
            const done = try self.a.newLabel();
            try self.a.jumpIfFalse(positive.sym, done);
            try self.release(positive);
            const repr = tr.udonType(ty);
            const sig = try self.t.name("SystemMath.__{s}__{s}_{s}__{s}", .{ if (maximum) "Max" else "Min", repr, repr, repr });
            try self.a.call(sig, &.{ wide, bounded, dst });
            self.a.bind(done);
            for (ops) |v| try self.release(v);
            self.stack.items.len -= 4;
            try self.push(.{ .ty = ty, .kind = .temp, .pool = try self.valPool(ty), .sym = dst, .owned = true, .nonneg = !maximum });
            return true;
        }
        const repr = if (unsigned) tr.uintType(ty) else tr.udonType(ty);
        const name = try self.t.name("SystemMath.__{s}__{s}_{s}__{s}", .{ if (swapped != greater) "Max" else "Min", repr, repr, repr });
        const a = if (unsigned) try self.uintOperand(&ops[0]) else try self.operand(&ops[0]);
        const b = if (unsigned) try self.uintOperand(&ops[1]) else try self.operand(&ops[1]);
        for (ops) |v| try self.release(v);
        self.stack.items.len -= 4;
        var result_ = try self.compute(ty, try self.poolFor(repr), name, &.{ a, b });
        result_.uint = unsigned;
        try self.push(result_);
        return true;
    }

    fn bigMulEnd(body: []const Instruction) ?usize {
        var depth: usize = 0;
        for (body, 0..) |op, i| switch (op) {
            .i32_const, .local_get, .global_get => depth += 1,
            .i32_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i32_eqz, .i32_clz, .i32_ctz, .i32_popcnt => if (depth == 0) return null,
            .i32_add, .i32_mul, .i32_sub, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_u, .i32_shr_s => {
                if (depth < 2) return null;
                depth -= 1;
            },
            .i64_extend_i32_s => return if (depth == 1 and i + 1 < body.len and body[i + 1] == .i64_mul) i else null,
            else => return null,
        };
        return null;
    }

    const DivPair = struct { next: usize, value: Entry };

    fn stableRead(ins: Instruction) bool {
        return switch (ins) {
            .i32_const, .i64_const, .local_get, .global_get => true,
            else => false,
        };
    }

    fn pairedDivision(self: *Lowerer, body: []const Instruction, pc: usize) Error!?DivPair {
        const op = body[pc];
        const other: std.meta.Tag(Instruction) = switch (op) {
            .i32_div_s => .i32_rem_s,
            .i64_div_s => .i64_rem_s,
            .i32_rem_s => .i32_div_s,
            .i64_rem_s => .i64_div_s,
            else => return null,
        };
        if (pc < 2 or !stableRead(body[pc - 2]) or !stableRead(body[pc - 1]) or self.stack.items.len < 2) return null;
        const operands = body[pc - 2 ..][0..2];
        const rem_first = op == .i32_rem_s or op == .i64_rem_s;
        const values = self.stack.items[self.stack.items.len - 2 ..][0..2];
        // Wasm remainder succeeds for MIN % -1. Speculating the quotient
        // there would move a trap before intervening side effects.
        if (rem_first and !(values[0].nonneg or values[1].nonneg or
            (values[1].kind == .konst and signed(values[1].ty, values[1].bits) != -1))) return null;
        const limit = @min(body.len, pc + 129);
        var end = pc + 1;
        while (end < limit) : (end += 1) {
            const current = body[end];
            if (end >= pc + 3 and current == other and
                std.meta.eql(operands[0], body[end - 2]) and std.meta.eql(operands[1], body[end - 1])) break;
            switch (current) {
                .try_, .try_table, .throw_, .throw_ref, .rethrow, .block, .loop, .if_, .br, .br_if, .br_table, .call, .call_indirect, .return_call, .return_call_indirect, .return_, .unreachable_ => return null,
                .local_set, .local_tee => |i| for (operands) |v| {
                    if (v == .local_get and v.local_get == i) return null;
                },
                .global_set => |i| for (operands) |v| {
                    if (v == .global_get and v.global_get == i) return null;
                },
                else => {},
            }
        }
        if (end == limit) return null;
        var b = try self.pop();
        var a = try self.pop();
        const ty = a.ty;
        const x = try self.operand(&a);
        const y = try self.operand(&b);
        try self.release(a);
        try self.release(b);
        const pool = try self.valPool(ty);
        const rem = try self.newTemp(pool);
        const quot = try self.newTemp(pool);
        const sig = if (ty == .i32) "SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32" else "SystemMath.__DivRem__SystemInt64_SystemInt64_SystemInt64Ref__SystemInt64";
        try self.a.call(sig, &.{ x, y, rem, quot });
        try self.push(.{ .ty = ty, .kind = .temp, .pool = pool, .owned = true, .sym = if (rem_first) rem else quot });
        return .{ .next = end, .value = .{ .ty = ty, .kind = .temp, .pool = pool, .owned = true, .sym = if (rem_first) quot else rem } };
    }

    /// Lower a block body. Returns whether control can reach its end.
    fn lowerBody(self: *Lowerer, body: []const Instruction) Error!bool {
        var pc: usize = 0;
        var div_pair: ?DivPair = null;
        var previous_call: ?FrameSite = null;
        while (pc < body.len) : (pc += 1) {
            const ins = &body[pc];
            self.current = ins;
            self.next_short_local = if (pc + 1 < body.len) switch (body[pc + 1]) {
                .local_set, .local_tee => |i| if (i < self.f.short_locals.len) self.f.short_locals[i] else null,
                else => null,
            } else null;
            switch (ins.*) {
                .try_, .try_table, .throw_, .throw_ref, .rethrow, .block, .loop, .if_, .br, .br_if, .br_table, .return_, .return_call, .return_call_indirect, .unreachable_, .memory_grow => previous_call = null,
                else => {},
            }
            if (ins.* == .local_tee and ins.local_tee >= self.f.shadow_start and ins.local_tee < self.f.shadow_end and
                pc != 0 and body[pc - 1] == .i32_add and self.stack.items.len != 0)
            {
                const v = self.stack.items[self.stack.items.len - 1];
                if (v.kind == .alias and v.hoist_depth != null) {
                    // narrow's shadow reads are dominated by this tee
                    // within the same straight-line region.
                    try self.invariant_shadows.put(self.t.gpa, ins.local_tee, v);
                    continue;
                }
            }
            if (!self.t.memory64 and !self.scalar_stores and !self.t.options.disable.store_coalescing) {
                const consumed = try self.coalesce(body[pc..]);
                if (consumed != 0) {
                    pc += consumed - 1;
                    continue;
                }
            }
            if (!self.t.options.disable.extern_fusions) {
                if (div_pair) |pair| {
                    if (pc == pair.next) {
                        try self.release(try self.pop());
                        try self.release(try self.pop());
                        try self.push(pair.value);
                        div_pair = null;
                        continue;
                    }
                } else {
                    div_pair = try self.pairedDivision(body, pc);
                    if (div_pair != null) continue;
                }
                if (pc + 1 < body.len and body[pc + 1] == .select and try self.minMax(ins.*)) {
                    pc += 1;
                    continue;
                }
                if (ins.* == .i64_extend_i32_s) {
                    if (bigMulEnd(body[pc + 1 ..])) |n| {
                        if (self.stack.items.len == 0) return error.Invalid;
                        _ = try self.operand(&self.stack.items[self.stack.items.len - 1]);
                        _ = try self.lowerBody(body[pc + 1 ..][0..n]);
                        try self.simple(.i64, 2, "SystemMath.__BigMul__SystemInt32_SystemInt32__SystemInt64");
                        pc += n + 2;
                        continue;
                    }
                }
                if (ins.* == .i32_sub and pc + 2 < body.len and body[pc + 1] == .i32_const and body[pc + 2] == .i32_and and
                    self.stack.items.len >= 2 and self.stack.items[self.stack.items.len - 2].isZero() and self.stack.items[self.stack.items.len - 1].kind == .cond)
                {
                    const condition = try self.pop();
                    _ = try self.pop();
                    try self.pushI32(body[pc + 1].i32_const);
                    try self.pushI32(0);
                    try self.push(condition);
                    try self.lowerSelect(null);
                    pc += 2;
                    continue;
                }
            }
            const fact = self.flow.values.get(ins);
            if (fact) |f| if (f.const_val) |bits| switch (ins.*) {
                .i32_eq, .i32_ne, .i32_lt_s, .i32_le_s, .i32_gt_s, .i32_ge_s, .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u => {
                    var rhs = try self.pop();
                    var lhs = try self.pop();
                    if (lhs.kind == .mem) try self.loadNow(&lhs);
                    if (rhs.kind == .mem) try self.loadNow(&rhs);
                    try self.release(lhs);
                    try self.release(rhs);
                    try self.pushConst(.i32, bits);
                    continue;
                },
                else => {},
            };
            const planned = self.f.unsigned_ops.get(ins);
            if (planned) |want| {
                const binary_site = switch (ins.*) {
                    .select,
                    .i32_wrap_i64,
                    .i64_extend_i32_u,
                    .i32_load,
                    .i64_load,
                    .i32_load8_u,
                    .i64_load8_u,
                    .i32_load16_u,
                    .i64_load16_u,
                    .i64_load32_u,
                    => false,
                    else => true,
                };
                if (binary_site and self.stack.items.len >= 2) {
                    const pair = self.stack.items[self.stack.items.len - 2 ..][0..2];
                    const shift = switch (ins.*) {
                        .i32_shl, .i64_shl, .i32_shr_u, .i64_shr_u, .i32_rotl, .i64_rotl, .i32_rotr, .i64_rotr => true,
                        else => false,
                    };
                    if (want) {
                        if (pair[0].kind != .konst) _ = try self.uintOperand(&pair[0]) else if (!shift and pair[1].kind != .konst) _ = try self.uintOperand(&pair[1]);
                    } else {
                        if (pair[0].uint) _ = try self.operand(&pair[0]);
                        if (!shift and pair[1].uint) _ = try self.operand(&pair[1]);
                    }
                }
            }
            if (!self.t.options.disable.extern_fusions and (ins.* == .i32_shr_u or ins.* == .i64_shr_u) and pc + 1 < body.len and self.stack.items.len >= 2) {
                const ty: ValType = if (ins.* == .i32_shr_u) .i32 else .i64;
                const only_zero = switch (body[pc + 1]) {
                    .br_if, .if_, .select, .i32_eqz => ty == .i32,
                    .i64_eqz => ty == .i64,
                    else => false,
                };
                const x = self.stack.items[self.stack.items.len - 2];
                if (only_zero and !x.uint and !x.nonneg and !(planned orelse false)) {
                    // (x >>> n) is nonzero iff a bit survives (-1 << n).
                    // A loop-invariant count can share the mask.
                    const n = try self.pop();
                    try self.pushConst(ty, unsignedBits(ty, -1));
                    try self.push(n);
                    try self.binary(ty, .shl);
                    try self.binary(ty, .and_);
                    continue;
                }
            }
            const to_uint64 = ins.* == .i64_extend_i32_u and (planned orelse false);
            if (to_uint64 and self.stack.items.len > 0 and self.stack.items[self.stack.items.len - 1].kind == .konst) {
                const v = try self.pop();
                try self.pushConst(.i64, @as(u32, @truncate(v.bits)));
            } else if (to_uint64) {
                var v = try self.pop();
                const sym = try self.uintOperand(&v);
                try self.release(v);
                var wide = try self.compute(.i64, try self.poolFor("SystemUInt64"), "SystemConvert.__ToUInt64__SystemUInt32__SystemUInt64", &.{sym});
                wide.uint = true;
                wide.nonneg = true;
                try self.push(wide);
            } else if (ins.* == .i32_wrap_i64 and !self.t.options.disable.unsigned_locals and self.stack.items.len != 0 and self.stack.items[self.stack.items.len - 1].kind != .konst and (planned orelse false)) {
                var v = try self.pop();
                const unsigned = v.uint;
                var src = if (unsigned) v.sym else try self.operand(&v);
                if (v.known_zero >> 32 != 0xffffffff and !(v.nonneg and v.fits_i32)) {
                    const mask = if (unsigned) try self.t.unsignedConst(.i64, 0xffffffff) else try self.t.constSym(.i64, 0xffffffff);
                    try self.release(v);
                    v = try self.compute(.i64, try self.poolFor(if (unsigned) "SystemUInt64" else "SystemInt64"), if (unsigned) uintSig(.i64, .LogicalAnd) else binSig(.i64, .and_), &.{ src, mask });
                    src = v.sym;
                }
                try self.release(v);
                var word = try self.compute(.i32, try self.poolFor("SystemUInt32"), if (unsigned) "SystemConvert.__ToUInt32__SystemUInt64__SystemUInt32" else "SystemConvert.__ToUInt32__SystemInt64__SystemUInt32", &.{src});
                word.uint = true;
                try self.push(word);
            } else if (ins.* == .local_get and fact != null and fact.?.const_val != null) {
                try self.pushConst(try self.localType(ins.local_get), fact.?.const_val.?);
            } else {
                const elided = fact != null and (ins.* == .i32_and or ins.* == .i64_and) and self.redundantMask();
                const call = ins.* == .call or ins.* == .call_indirect;
                if (call) self.call_site = null;
                if (!elided and !try self.lowerInstr(ins.*)) return false;
                if (call) {
                    if (previous_call) |prev| if (self.call_site) |next| self.coalesceFrames(prev, next);
                    previous_call = self.call_site;
                }
            }
            if (fact) |f| {
                const v = &self.stack.items[self.stack.items.len - 1];
                v.known_zero = f.known_zero;
                v.u32_max = f.u32_max;
                v.nonneg = v.nonneg or f.nonneg;
                v.fits_i32 = v.fits_i32 or f.fits_i32;
            }
            switch (ins.*) {
                .loop, .br_if => self.restore(self.flow.exits.get(ins)),
                else => {},
            }
        }
        return true;
    }

    fn redundantMask(self: *Lowerer) bool {
        if (self.stack.items.len < 2) return false;
        const ops = self.stack.items[self.stack.items.len - 2 ..][0..2];
        const mask: usize = if (ops[1].kind == .konst) 1 else if (ops[0].kind == .konst) 0 else return false;
        const value = ops[1 - mask];
        const width: u64 = if (value.ty == .i32) std.math.maxInt(u32) else std.math.maxInt(u64);
        if (width & ~value.known_zero & ~ops[mask].bits != 0) return false;
        ops[0] = value;
        self.stack.items.len -= 1;
        return true;
    }

    const record_get = "SystemObjectArray.__Get__SystemInt32__SystemObject";
    const record_set = "SystemObjectArray.__Set__SystemInt32_SystemObject__SystemVoid";

    /// Search lexical scopes starting at the prefix ending at 'count'.
    /// At function scope the exceptional return consumes the ordinary RA.
    fn exceptionTarget(self: *Lowerer, count: usize) Error!Label {
        var i = count;
        while (i > 0) {
            i -= 1;
            const c = &self.ctrl.items[i];
            if (c.handler) |label| {
                c.handler_used = true;
                return label;
            }
        }
        if (self.unwind == null) self.unwind = try self.a.newLabel();
        return self.unwind.?;
    }

    fn checkException(self: *Lowerer) Error!void {
        const ok = try self.a.newLabel();
        try self.a.jumpIfFalse((try self.t.exceptionState()).active, ok);
        try self.a.jump(try self.exceptionTarget(self.ctrl.items.len));
        self.a.bind(ok);
    }

    fn raiseException(self: *Lowerer, state: Translator.ExceptionState) Error!void {
        try self.a.copy(try self.t.constBool(true), state.active);
        try self.a.jump(try self.exceptionTarget(self.ctrl.items.len));
    }

    fn throwTag(self: *Lowerer, tag: u32) Error!void {
        const params = try self.t.tagParams(tag);
        if (params.len > self.stack.items.len) return self.t.fail(error.Invalid, "missing payload for throw {d}", .{tag});
        try self.flushLoads();
        const state = try self.t.exceptionState();
        var end: usize = 2;
        for (params) |ty| end += if (ty == .v128) @as(usize, 2) else 1;
        try self.a.call("SystemObjectArray.__ctor__SystemInt32__SystemObjectArray", &.{ try self.t.constI32(@intCast(end)), state.record });
        try self.a.copy(try self.t.constI32(@intCast(tag)), state.tag);
        try self.a.call(binSig(.i32, .add), &.{ state.next, try self.t.constI32(1), state.next });
        try self.a.copy(state.next, state.id);
        try self.a.call(record_set, &.{ state.record, try self.t.constI32(0), state.tag });
        try self.a.call(record_set, &.{ state.record, try self.t.constI32(1), state.id });
        var k = params.len;
        while (k > 0) {
            k -= 1;
            var e = try self.pop();
            if (!params[k].accepts(e.ty)) return self.t.fail(error.Invalid, "wrong payload type for tag {d} at position {d}", .{ tag, k });
            const src = try self.operand(&e);
            const width: usize = if (e.ty == .v128) 2 else 1;
            end -= width;
            for (0..width) |j| try self.a.call(record_set, &.{ state.record, try self.t.constI32(@intCast(end + j)), src + @as(Sym, @intCast(j)) });
            try self.release(e);
        }
        try self.raiseException(state);
    }

    fn throwRecord(self: *Lowerer, ref: Sym) Error!void {
        const state = try self.t.exceptionState();
        try self.a.copy(ref, state.record);
        try self.a.call(record_get, &.{ ref, try self.t.constI32(0), state.tag });
        try self.a.call(record_get, &.{ ref, try self.t.constI32(1), state.id });
        try self.raiseException(state);
    }

    fn isRethrow(_: void, ins: Instruction) bool {
        return ins == .rethrow;
    }

    fn enterCatch(self: *Lowerer, c: wasm.instruction.Catch, frame: usize, state: Translator.ExceptionState, next: Label) Error!void {
        if (c.tag) |tag| {
            const payload = try self.t.tagParams(tag);
            const pool = try self.poolFor("SystemBoolean");
            const matches = try self.newTemp(pool);
            try self.a.call(cmpSig(.i32, .eq), &.{ state.tag, try self.t.constI32(@intCast(tag)), matches });
            try self.a.jumpIfFalse(matches, next);
            try self.freeTemp(pool, matches);
            var index: usize = 2;
            for (payload) |ty| {
                const pool_id = try self.valPool(ty);
                const dst = try self.newTemp(pool_id);
                const width: usize = if (ty == .v128) 2 else 1;
                for (0..width) |j| try self.a.call(record_get, &.{ state.record, try self.t.constI32(@intCast(index + j)), dst + @as(Sym, @intCast(j)) });
                index += width;
                try self.push(.{ .kind = .temp, .owned = true, .pool = pool_id, .sym = dst, .ty = ty });
            }
        } else {
            // A null throw_ref propagates with tag -1. A catch_all in
            // a caller must still let that trap reach the event boundary.
            const pool = try self.poolFor("SystemBoolean");
            const catchable = try self.newTemp(pool);
            try self.a.call(cmpSig(.i32, .ne), &.{ state.tag, try self.t.constI32(-1), catchable });
            try self.a.jumpIfFalse(catchable, try self.exceptionTarget(0));
            try self.freeTemp(pool, catchable);
        }
        // A catch's reference lives independently of later throws. Frame
        // saves include this temporary while its handler is executing.
        if (c.with_ref or (c.target == .body and wasm.instruction.any(c.target.body, {}, isRethrow))) {
            const ref = try self.tempOf(.exnref);
            try self.a.copy(state.record, ref);
            if (c.target == .body) {
                self.ctrl.items[frame].caught = ref;
            } else {
                try self.push(.{
                    .kind = .temp,
                    .ty = .exnref_nonnull,
                    .sym = ref,
                    .pool = try self.valPool(.exnref),
                    .owned = true,
                });
            }
        }
        try self.a.copy(try self.t.constBool(false), state.active);
        try self.a.copy(try self.t.constI32(-1), state.tag);
        try self.a.copy(try self.t.constI32(0), state.id);
        try self.a.copy(try self.t.constSym(.exnref, 0), state.record);
    }

    fn lowerTry(self: *Lowerer, b: wasm.instruction.Try) Error!bool {
        try self.flushForBlock();
        const frame = self.ctrl.items.len;
        const end = try self.a.newLabel();
        const dispatch = try self.a.newLabel();
        const ty = try self.blockType(b.bt);
        const height = try self.operandBase(ty.params);
        if (b.delegate) |d| if (d >= frame) return self.t.fail(error.Invalid, "invalid delegate depth {d}", .{d});
        try self.ctrl.append(self.t.gpa, .{ .kind = .block, .label = end, .types = ty.results, .height = height, .handler = dispatch });
        const falls = try self.lowerBody(b.body);
        if (!self.ctrl.items[frame].handler_used) return self.endFrame(falls, null);
        self.ctrl.items[frame].handler = null;
        if (falls) {
            try self.moveToLabel(&self.ctrl.items[frame]);
            try self.a.jump(end);
        }
        try self.truncate(height);
        self.bindJoin(dispatch, null);

        const state = try self.t.exceptionState();
        var unmatched = true;
        for (b.catches) |c| {
            const next = try self.a.newLabel();
            try self.enterCatch(c, frame, state, next);
            switch (c.target) {
                .body => |body| {
                    if (try self.lowerBody(body)) {
                        try self.moveToLabel(&self.ctrl.items[frame]);
                        try self.a.jump(end);
                    }
                    if (self.ctrl.items[frame].caught) |ref| try self.freeTemp(try self.valPool(.exnref), ref);
                    self.ctrl.items[frame].caught = null;
                },
                .label => |d| {
                    if (d >= frame) return self.t.fail(error.Invalid, "invalid catch label {d}", .{d});
                    const target = try self.frameAt(d + 1);
                    const carried = self.stack.items[height..];
                    if (carried.len != target.types.len) return self.t.fail(error.Invalid, "catch payload does not match label {d}", .{d});
                    for (carried, target.types) |e, expected| if (!expected.accepts(e.ty)) return self.t.fail(error.Invalid, "catch label {d} has incompatible type", .{d});
                    try self.lowerBr(d + 1);
                },
            }
            try self.truncate(height);
            if (c.tag == null) {
                unmatched = false;
                break;
            }
            self.bindJoin(next, null);
        }
        if (unmatched) try self.a.jump(try self.exceptionTarget(frame - (b.delegate orelse 0)));
        return self.endFrame(false, null);
    }

    fn lowerBlock(self: *Lowerer, b: wasm.instruction.Block) Error!bool {
        const site = self.current;
        try self.flushForBlock();
        const ty = try self.blockType(b.bt);
        try self.ctrl.append(self.t.gpa, .{ .kind = .block, .label = try self.a.newLabel(), .types = ty.results, .height = try self.operandBase(ty.params) });
        const falls = try self.lowerBody(b.body);
        return self.endFrame(falls, site);
    }

    /// Close the innermost block/if frame. `falls`: its end is reachable by
    /// falling through.
    fn endFrame(self: *Lowerer, falls: bool, site: ?*const Instruction) Error!bool {
        const snapshot = if (site) |key| self.flow.exits.get(key) else null;
        var c = self.ctrl.pop().?;
        if (!c.targeted) {
            // Nothing branches here: the fall-through values stay as they
            // are, or the end is dead.
            if (!falls) try self.truncate(c.height) else self.restore(snapshot);
            return falls;
        }
        if (falls) try self.moveToLabel(&c);
        try self.truncate(c.height);
        self.bindJoin(c.label, snapshot);
        try self.pushSlots(c.slots, c.types);
        return true;
    }

    fn invariantBinary(self: *Lowerer, ty: ValType, op: Bin, a: Entry, b: Entry) Error!?Entry {
        if ((isInt(ty) and op == .div_s) or op == .rem_s or (ty == .i64 and (op == .shl or op == .shr_s))) return null;
        return self.invariant(ty, tr.udonType(ty), binSig(ty, op), a, b);
    }

    fn invariant(self: *Lowerer, ty: ValType, repr: []const u8, sig: []const u8, a: Entry, b: ?Entry) Error!?Entry {
        for (self.loops.items, 0..) |*region, depth| {
            if (region.calls or !region.immutable(a, depth) or (b != null and !region.immutable(b.?, depth))) continue;
            const lhs = if (a.kind == .konst) try self.t.constSym(a.ty, a.bits) else a.sym;
            const rhs = if (b) |v| (if (v.kind == .konst) try self.t.constSym(v.ty, v.bits) else v.sym) else null;
            const ext = try self.a.internExtern(sig);
            const dst = for (region.expressions.items) |expr| {
                if (expr.ext == ext and expr.lhs == lhs and expr.rhs == rhs) break expr.dst;
            } else blk: {
                const slot = try self.invariant_slots.getOrPut(self.t.gpa, .{ .depth = depth, .index = region.expressions.items.len, .pool = try self.poolFor(repr) });
                if (!slot.found_existing) slot.value_ptr.* = try self.freshTemp(repr);
                try region.expressions.append(self.t.arena(), .{ .ext = ext, .lhs = lhs, .rhs = rhs, .dst = slot.value_ptr.* });
                break :blk slot.value_ptr.*;
            };
            return .{ .ty = ty, .sym = dst, .kind = .alias, .hoist_depth = depth };
        }
        return null;
    }

    fn emitInvariants(self: *Lowerer, head: Label, region: LoopInvariants) Error!void {
        if (region.expressions.items.len == 0) return;
        const start = self.a.labels.items[head].pos;
        var n: u32 = 0;
        for (region.expressions.items) |expr| n += 3 + @as(u32, @intFromBool(expr.rhs != null));
        const preheader = try self.a.code.addManyAt(self.t.gpa, start, n);
        var pos: usize = 0;
        for (region.expressions.items) |expr| {
            preheader[pos] = .{ .op = .push, .arg = expr.lhs };
            pos += 1;
            if (expr.rhs) |rhs| {
                preheader[pos] = .{ .op = .push, .arg = rhs };
                pos += 1;
            }
            preheader[pos] = .{ .op = .push, .arg = expr.dst };
            preheader[pos + 1] = .{ .op = .extern_, .arg = expr.ext };
            pos += 2;
        }
        // Enclosing labels at the old loop entry enter the preheader.
        // Labels bound inside the loop body (including pre-allocated direct
        // call return labels) and the header itself shift past the preheader.
        for (self.a.labels.items, 0..) |*label, idx| {
            if (label.pos == std.math.maxInt(u32)) continue;
            if (label.pos > start or (idx >= head and label.pos == start)) label.pos += n;
        }
    }

    pub fn liveAfterLoop(self: *Lowerer, site: ?*const Instruction) Error!?std.DynamicBitSetUnmanaged {
        const loop = site orelse return null;
        if (self.loop_live == null) {
            const code = self.t.mod.codes[self.f_idx - self.t.num_imported_funcs];
            self.loop_live = try @import("liveness.zig").analyzeAt(self.t.arena(), self.f.locals.len, code.body, true, &self.t.cg);
        }
        return self.loop_live.?.after_loop.get(loop);
    }

    fn lowerLoop(self: *Lowerer, b: wasm.instruction.Block) Error!bool {
        const loop_site = self.current;
        try self.flushForBlock();
        const ty = try self.blockType(b.bt);
        const height = try self.operandBase(ty.params);
        const params = try self.slotsFor(ty.params);
        try self.passArguments(params, &.{}, true);
        const head = try self.a.newLabel();
        try self.ctrl.append(self.t.gpa, .{ .kind = .loop, .label = head, .types = ty.params, .slots = params, .height = height });
        const hoist = !@import("wasm_pass.zig").hasExceptions(b.body) and ty.params.len == 0 and !self.t.options.disable.loop_invariants and
            !wasm.instruction.any(b.body, {}, struct {
                fn hasCall(_: void, ins: Instruction) bool {
                    return ins == .call or ins == .call_indirect or ins == .return_call or ins == .return_call_indirect;
                }
            }.hasCall);
        var guarded_base: ?u32 = null;
        if (hoist) {
            var region = LoopInvariants{ .writes = try std.DynamicBitSetUnmanaged.initEmpty(self.t.arena(), self.f.locals.len) };
            wasm.instruction.forEach(b.body, &region, LoopInvariants.inspect);
            if (loop_site) |site| if (self.flow.guards.get(site)) |base| {
                if (!region.writes.isSet(base) and !self.f.byte_locals[base] and self.f.short_locals[base] == null and !self.f.bool_locals[base] and !self.f.unsigned[base]) {
                    guarded_base = base;
                    const header = self.flow.headers.get(site).?;
                    if (!self.localNonneg(base) and !header[base].nonneg) try self.checkBase(self.f.locals[base]);
                }
            };
            try self.loops.append(self.t.gpa, region);
        } else if (!self.t.options.disable.loop_reassoc and !@import("wasm_pass.zig").hasExceptions(b.body) and ty.params.len == 0 and !self.t.options.disable.loop_invariants) {
            // Even when a loop contains calls, an unconditional entry-path
            // offset access on a loop-unwritten base can hoist its single
            // non-negativity guard to the preheader without speculation or
            // extra heap slots.
            if (loop_site) |site| if (self.flow.guards.get(site)) |base| {
                if (!@import("wasm_pass.zig").written(b.body, base) and !self.f.byte_locals[base] and self.f.short_locals[base] == null and !self.f.bool_locals[base] and !self.f.unsigned[base]) {
                    guarded_base = base;
                    const header = self.flow.headers.get(site).?;
                    if (!self.localNonneg(base) and !header[base].nonneg) try self.checkBase(self.f.locals[base]);
                }
            };
        }
        self.bindJoin(head, if (loop_site) |site| self.flow.headers.get(site) else null);
        try self.pushSlotCopies(params, ty.params);
        if (guarded_base) |base| self.local_nonneg[base] = true;
        const falls = try self.lowerBody(b.body);
        _ = self.ctrl.pop();
        for (params, ty.params) |s, p| try self.freeTemp(try self.valPool(p), s);
        if (!falls) try self.truncate(height);
        if (b.bt == .empty and falls and !self.t.options.disable.loop_paths) {
            const DeadBools = struct {
                pools: []const Pool,
                pub fn contains(d: @This(), sym: Sym) bool {
                    for (d.pools) |p| if (std.mem.eql(u8, p.type_name, "SystemBoolean"))
                        return std.mem.indexOfScalar(Sym, p.free.items, sym) != null;
                    return false;
                }
            };
            if (try @import("loop_paths.zig").optimize(self.a, head, DeadBools{ .pools = self.pools.items }, self, loop_site)) self.forgetDerived();
        }
        if (hoist) {
            const depth = self.loops.items.len - 1;
            // A result can outlive the slot that sibling preheaders reuse.
            for (self.stack.items[height..]) |*e| if (e.hoist_depth == depth) {
                if (e.kind == .mem) try self.loadNow(e) else try self.materialize(e);
                e.hoist_depth = null;
            };
            self.invariant_shadows.clearRetainingCapacity();
            try self.emitInvariants(head, self.loops.pop().?);
        }
        return falls;
    }

    fn lowerIf(self: *Lowerer, b: wasm.instruction.If) Error!bool {
        const site = self.current;
        var c = try self.pop();
        try self.flushForBlock();
        const ty = try self.blockType(b.bt);
        const height = try self.operandBase(ty.params);
        if (b.else_body == null and !std.mem.eql(ValType, ty.params, ty.results))
            return self.t.fail(error.Invalid, "if without else must forward its parameter types", .{});
        if (c.kind == .konst) {
            // Constant condition: only one arm exists.
            const taken: ?[]const Instruction = if (c.bits != 0) b.then_body else b.else_body;
            try self.ctrl.append(self.t.gpa, .{ .kind = .block, .label = try self.a.newLabel(), .types = ty.results, .height = height });
            return self.endFrame(try self.lowerBody(taken orelse &.{}), site);
        }
        const end = try self.a.newLabel();
        const params = try self.slotsFor(ty.params);
        try self.passArguments(params, &.{}, true);
        // An implicit else with parameters is the identity function.
        const has_else_path = b.else_body != null or params.len != 0;
        const else_label = if (has_else_path) try self.a.newLabel() else end;
        const swap = !self.t.options.disable.extern_fusions and b.else_body != null and c.kind == .cond and
            c.negated and (c.flip == null or !c.owned or c.def_end != self.a.here());
        try self.branchIf(&c, swap, else_label);
        try self.release(c);
        try self.ctrl.append(self.t.gpa, .{ .kind = .if_, .label = end, .types = ty.results, .height = height, .targeted = !has_else_path });
        const frame = self.ctrl.items.len - 1;

        if (site) |key| self.restore(if (swap) self.flow.else_entries.get(key) else self.flow.then_entries.get(key));
        try self.pushSlotCopies(params, ty.params);
        var falls = try self.lowerBody(if (swap) b.else_body.? else b.then_body);
        if (has_else_path) {
            if (falls) {
                try self.moveToLabel(&self.ctrl.items[frame]);
                try self.a.jump(end);
            }
            try self.truncate(self.ctrl.items[frame].height);
            self.bindJoin(else_label, if (site) |key| (if (swap) self.flow.then_entries.get(key) else self.flow.else_entries.get(key)) else null);
            try self.pushSlots(params, ty.params);
            falls = try self.lowerBody(if (swap) b.then_body else b.else_body orelse &.{});
        }
        return self.endFrame(falls, site);
    }

    fn frameAt(self: *Lowerer, depth: u32) Error!*Ctrl {
        if (depth >= self.ctrl.items.len) return self.t.fail(error.Invalid, "branch depth {d} out of range in function {s}", .{ depth, self.f.name });
        return &self.ctrl.items[self.ctrl.items.len - 1 - depth];
    }

    fn flushDiscardedLoads(self: *Lowerer, keep: usize) Error!void {
        const limit = self.stack.items.len - @min(keep, self.stack.items.len);
        for (self.stack.items[0..limit]) |*e| if (e.kind == .mem) try self.loadNow(e);
    }

    fn lowerBr(self: *Lowerer, depth: u32) Error!void {
        const c = try self.frameAt(depth);
        if (c.kind == .func) return self.emitReturn();
        try self.flushDiscardedLoads(c.types.len);
        try self.moveToLabel(c);
        try self.a.jump(c.label);
    }

    fn lowerBrIf(self: *Lowerer, depth: u32) Error!void {
        var cond = try self.pop();
        try self.flushLoads();
        const c = try self.frameAt(depth);
        if (cond.kind == .konst and cond.bits == 0) return;
        try self.flushDiscardedLoads(c.types.len);
        const carries = c.kind == .func or c.types.len != 0;
        if (!carries and cond.kind != .konst) {
            c.targeted = true;
            try self.branchIf(&cond, true, c.label);
            return self.release(cond);
        }
        const skip = try self.a.newLabel();
        // The code between the test and `skip` runs only when the branch
        // is taken, but what it does to the operands — emitting a pending
        // load, turning a condition into a number — is remembered for both
        // paths. Whatever the carried values need is therefore done first,
        // where both paths execute it.
        const base = try self.operandBase(c.types);
        for (self.stack.items[base..]) |*e| {
            _ = if (c.kind == .func and self.f.unsigned_return != null) try self.uintOperand(e) else try self.operand(e);
        }
        if (cond.kind != .konst) {
            try self.branchIf(&cond, false, skip);
            try self.release(cond);
        }
        if (c.kind == .func) {
            try self.copyReturn();
        } else {
            try self.copyToLabel(c);
            try self.a.jump(c.label);
        }
        self.a.bind(skip);
    }

    /// A `br_table` with fewer cases than this is a chain of comparisons:
    /// case `i` costs `i + 1` externs that way, an indexed jump two or
    /// three whichever case it is.
    const jump_table_min = 5;

    fn lowerBrTable(self: *Lowerer, bt: wasm.instruction.BrTable) Error!void {
        var index = try self.pop();
        if (index.kind == .konst) {
            const i: u32 = @truncate(index.bits);
            return self.lowerBr(if (i < bt.labels.len) bt.labels[i] else bt.default);
        }
        const default = try self.frameAt(bt.default);
        var cases: usize = 0;
        for (bt.labels) |d| {
            if (d == bt.default) continue;
            cases += 1;
            if (!std.mem.eql(ValType, default.types, (try self.frameAt(d)).types))
                return self.t.fail(error.Invalid, "br_table label type mismatch", .{});
        }
        const arity = default.types.len;
        const domain_max = index.u32_max;
        const bounded = !self.t.options.disable.dataflow and index.nonneg and domain_max < bt.labels.len;
        const small_domain = !self.t.options.disable.dataflow and index.nonneg and domain_max <= 255;
        const x = try self.operand(&index);
        // Each case below is code only its own path runs; the values the
        // branches carry are made ready before the paths part (see
        // `lowerBrIf`).
        try self.flushDiscardedLoads(arity);
        const base = try self.operandBase(default.types);
        for (self.stack.items[base..]) |*e| _ = try self.operand(e);

        // Values a taken branch carries go to every distinct target's join
        // slots up front; the dispatch below then only jumps.
        if (arity != 0) {
            const copied = try self.t.arena().alloc(bool, self.ctrl.items.len);
            @memset(copied, false);
            if (default.kind != .func) try self.copyToLabel(default);
            copied[bt.default] = true;
            for (bt.labels) |d| {
                const c = try self.frameAt(d);
                if (copied[d]) continue;
                if (c.kind != .func) try self.copyToLabel(c);
                copied[d] = true;
            }
        }
        const direct = !self.t.options.disable.direct_jump_tables and small_domain and bt.labels.len >= 3 and cases >= 2;
        if ((cases >= jump_table_min or direct) and !self.t.options.disable.jump_tables) {
            const length = if (direct) @as(usize, domain_max) + 1 else bt.labels.len;
            try self.jumpThroughTable(bt, &index, x, bounded or direct, length);
            return self.release(index);
        }
        const b = try self.newTemp(try self.poolFor("SystemBoolean"));
        for (bt.labels, 0..) |d, i| {
            // Cases that go where the default goes need no test of their own.
            if (d == bt.default) continue;
            const next = try self.a.newLabel();
            try self.a.call(cmpSig(.i32, .eq), &.{ x, try self.t.constI32(@intCast(i)), b });
            try self.a.jumpIfFalse(b, next);
            try self.jumpToFrame(try self.frameAt(d));
            self.a.bind(next);
        }
        try self.jumpToFrame(default);
        try self.freeTemp(try self.poolFor("SystemBoolean"), b);
        try self.release(index);
    }

    /// `br_table` as `if (index <u n) goto table[index]; else default`.
    /// The carried values are already where every target expects them.
    fn jumpThroughTable(self: *Lowerer, bt: wasm.instruction.BrTable, index: *Entry, x: Sym, bounded: bool, length: usize) Error!void {
        const default = try self.frameAt(bt.default);
        const labels = try self.t.arena().alloc(Label, length);
        // A case that leaves the function jumps to a return sequence
        // emitted below.
        var ret: ?Label = null;
        for (labels, 0..) |*l, i| {
            const d = if (i < bt.labels.len) bt.labels[i] else bt.default;
            const c = try self.frameAt(d);
            if (c.kind == .func) {
                if (ret == null) ret = try self.a.newLabel();
                l.* = ret.?;
            } else {
                c.targeted = true;
                l.* = c.label;
            }
        }
        const out = if (bounded) null else try self.a.newLabel();
        if (out) |label| {
            try self.push(if (index.kind == .local) index.* else try self.alias(index));
            try self.pushI32(@intCast(bt.labels.len));
            try self.compare(.i32, .lt, true);
            var in_range = try self.pop();
            try self.branchIf(&in_range, false, label);
            try self.release(in_range);
        }

        // A dispatch address has a separate lifetime and provenance from
        // ordinary UInt32 arithmetic, even when both slots would be free.
        const target = try self.t.returnSlot();
        try self.a.call("SystemUInt32Array.__Get__SystemInt32__SystemUInt32", &.{ try self.t.jumpTable(labels), x, target });
        try self.a.jumpIndirect(target);

        if (ret) |l| {
            self.a.bind(l);
            if (default.kind == .func) if (out) |label| self.a.bind(label);
            try self.copyReturn();
            if (default.kind == .func) return;
        }
        if (out) |label| {
            self.a.bind(label);
            try self.jumpToFrame(default);
        }
    }

    fn jumpToFrame(self: *Lowerer, c: *Ctrl) Error!void {
        if (c.kind == .func) return self.copyReturn();
        c.targeted = true;
        try self.a.jump(c.label);
    }

    fn jumpBack(self: *Lowerer) Error!void {
        switch (self.f.ret) {
            .indirect => try self.a.functionJump(.jump_indirect, self.f.ra),
            .direct => try self.a.functionJump(.jump, self.f.ret_label),
            .halt => try self.a.functionJump(.jump, udon.asm_.halt),
            .stack => {
                const to = try self.t.returnSlot();
                try self.a.popInto(to);
                try self.a.functionJump(.jump_indirect, to);
            },
        }
    }

    /// Return, leaving the operand stack intact (conditional returns).
    fn copyReturn(self: *Lowerer) Error!void {
        const types = self.f.ty.results;
        const base = try self.operandBase(types);
        const Move = struct { src: Sym, dst: Sym, staged: bool };
        const moves = try self.t.arena().alloc(Move, types.len);
        for (moves, self.stack.items[base..], types, 0..) |*move, *entry, ty, k| {
            move.* = .{ .src = if (self.f.unsigned_return != null) try self.uintOperand(entry) else try self.operand(entry), .dst = self.f.unsigned_return orelse try self.t.retSym(@intCast(k), ty), .staged = false };
            // An earlier result may overwrite this return register. Keep
            // the fall-through stack intact when this is a conditional return.
            if (entry.kind == .shared and move.src != move.dst) {
                for (moves[0..k]) |earlier| if (earlier.dst == move.src) {
                    move.src = try self.tempOf(ty);
                    try self.t.copyValue(ty, entry.sym, move.src);
                    move.staged = true;
                    break;
                };
            }
        }
        for (moves, types) |move, ty| {
            try self.t.copyValue(ty, move.src, move.dst);
            if (move.staged) try self.freeTemp(try self.valPool(ty), move.src);
        }
        try self.jumpBack();
    }

    /// Return, consuming the results.
    fn emitReturn(self: *Lowerer) Error!void {
        const types = self.f.ty.results;
        try self.flushDiscardedLoads(types.len);
        if (types.len > 1) return self.copyReturn();
        if (types.len == 1) {
            if (self.f.unsigned_return) |dst| {
                var v = try self.pop();
                const src = try self.uintOperand(&v);
                if (src != dst) try self.a.copy(src, dst);
                try self.release(v);
            } else try self.store(try self.pop(), try self.t.retSym(0, types[0]));
        }
        try self.jumpBack();
    }

    // ------------------------------------------------------------------
    //  Instructions
    // ------------------------------------------------------------------

    /// Lower one instruction. Returns false when control cannot continue to
    /// the next instruction of the enclosing body.
    fn lowerInstr(self: *Lowerer, ins: Instruction) Error!bool {
        if (!self.t.options.disable.extern_fusions and self.stack.items.len != 0) {
            const e = self.stack.items[self.stack.items.len - 1];
            if (e.kind == .konst and (e.ty == .f32 or e.ty == .f64)) {
                const bits = if (e.ty == .f32) floatUnary(f32, ins, e.bits) else floatUnary(f64, ins, e.bits);
                if (bits) |v| {
                    _ = try self.pop();
                    try self.pushConst(e.ty, v);
                    return true;
                }
            }
            if (e.kind == .konst and e.bits != 0 and std.math.isPowerOfTwo(e.bits)) {
                switch (ins) {
                    .i32_div_u, .i64_div_u, .i32_rem_u, .i64_rem_u => {
                        _ = try self.pop();
                        if (ins == .i32_div_u or ins == .i64_div_u) {
                            try self.pushConst(e.ty, @ctz(e.bits));
                            try self.shrU(e.ty);
                        } else {
                            try self.pushConst(e.ty, e.bits - 1);
                            try self.binary(e.ty, .and_);
                        }
                        return true;
                    },
                    else => {},
                }
            }
        }
        switch (ins) {
            .nop => {},
            .unreachable_ => {
                try self.flushLoads();
                try self.a.jump(try self.t.trapLabel());
                return false;
            },
            .try_, .try_table => |b| return self.lowerTry(b),
            .throw_ => |tag| {
                try self.throwTag(tag);
                return false;
            },
            .throw_ref => {
                try self.flushLoads();
                var ref = try self.pop();
                if (!ValType.exnref.accepts(ref.ty)) return self.t.fail(error.Invalid, "throw_ref requires exnref", .{});
                const value = try self.operand(&ref);
                const pool = try self.poolFor("SystemBoolean");
                const valid = try self.newTemp(pool);
                try self.a.call("SystemObject.__op_Inequality__SystemObject_SystemObject__SystemBoolean", &.{ value, try self.t.constSym(.exnref, 0), valid });
                // Null is an uncatchable trap. Propagate it through normal
                // call returns so even recursive frames are fully restored.
                const state = try self.t.exceptionState();
                const is_null = try self.a.newLabel();
                try self.a.jumpIfFalse(valid, is_null);
                try self.freeTemp(pool, valid);
                try self.throwRecord(value);
                self.a.bind(is_null);
                // A handled exception was cleared before user code resumed:
                // inactive state already has tag -1 and a null record.
                try self.a.copy(try self.t.constBool(true), state.active);
                try self.a.jump(try self.exceptionTarget(0));
                try self.release(ref);
                return false;
            },
            .rethrow => |depth| {
                try self.flushLoads();
                const ref = (try self.frameAt(depth)).caught orelse return self.t.fail(error.Invalid, "rethrow {d} must target a catch", .{depth});
                try self.throwRecord(ref);
                return false;
            },
            .block => |b| return self.lowerBlock(b),
            .loop => |b| return self.lowerLoop(b),
            .if_ => |b| return self.lowerIf(b),
            .br => |d| {
                try self.lowerBr(d);
                return false;
            },
            .br_if => |d| try self.lowerBrIf(d),
            .br_table => |bt| {
                try self.lowerBrTable(bt);
                return false;
            },
            .return_ => {
                try self.emitReturn();
                return false;
            },
            // The callee uses the same derived-value slots, and an extern
            // can run another event of this behaviour.
            .call, .return_call => |f| {
                try self.flushLoads();
                try self.lowerCall(f, ins == .return_call);
                if (ins == .return_call) return false;
                self.forgetDerived();
            },
            .call_indirect, .return_call_indirect => |ty| {
                try self.flushLoads();
                try self.lowerCallIndirect(ty.type_index, ty.table, ins == .return_call_indirect);
                if (ins == .return_call_indirect) return false;
                self.forgetDerived();
            },

            .drop => {
                var e = try self.pop();
                if (e.kind == .mem) try self.loadNow(&e);
                try self.release(e);
            },
            .select => try self.lowerSelect(null),
            .select_t => |types_| {
                if (types_.len != 1) return self.t.fail(error.Invalid, "typed select requires one result type", .{});
                try self.lowerSelect(types_[0]);
            },
            .ref_func => |f| try self.push(.{ .ty = .funcref, .kind = .alias, .sym = try self.t.funcRef(f) }),
            .ref_null => |ty| try self.pushConst(ty.valType(), 0),
            .ref_is_null => {
                var v = try self.pop();
                if (!v.ty.isRef()) return self.t.fail(error.Invalid, "ref.is_null expects a reference", .{});
                const eq = if (v.ty == .funcref) "SystemUInt32.__op_Equality__SystemUInt32_SystemUInt32__SystemBoolean" else table_ops.object_eq;
                try self.resultCond(eq, null, &.{ try self.operand(&v), try self.t.constSym(v.ty, 0) });
                try self.release(v);
            },
            .table_get, .table_set, .table_fill, .table_size, .table_grow, .table_copy, .table_init, .elem_drop => try self.lowerTable(ins),

            .local_get => |i| if (self.invariant_shadows.get(i)) |v| {
                try self.push(v);
            } else if (self.isBoolLocal(i)) {
                // The slot is the condition itself; like a global, it is
                // copied out before anything overwrites it.
                try self.push(.{ .ty = .i32, .kind = .cond, .sym = try self.localSym(i), .nonneg = true });
            } else if (i < self.f.short_locals.len and self.f.short_locals[i] != null) {
                const short = self.f.short_locals[i].?;
                try self.push(.{ .ty = .i32, .kind = .short_local, .short = short, .sym = try self.localSym(i), .local = i, .nonneg = short == .unsigned });
            } else if (i < self.f.byte_locals.len and self.f.byte_locals[i]) {
                try self.push(.{ .ty = .i32, .kind = .byte_local, .sym = try self.localSym(i), .local = i, .nonneg = true });
            } else try self.push(.{ .ty = try self.localType(i), .kind = .local, .sym = try self.localSym(i), .local = i, .uint = i < self.f.unsigned.len and self.f.unsigned[i], .nonneg = self.localNonneg(i), .fits_i32 = i < self.local_fits_i32.len and self.local_fits_i32[i] }),
            .local_set, .local_tee => |i| {
                _ = self.invariant_shadows.remove(i);
                if (self.isBoolLocal(i)) {
                    _ = try self.setBoolLocal(i);
                    if (ins == .local_tee) try self.push(.{ .ty = .i32, .kind = .cond, .sym = try self.localSym(i), .nonneg = true });
                    return true;
                }
                if (i < self.f.short_locals.len) if (self.f.short_locals[i]) |short| {
                    var v = try self.pop();
                    try self.flushLocal(i);
                    const dst = try self.localSym(i);
                    if (v.kind == .mem and matchesShort(short, v)) {
                        try self.a.call(shortLoad(short).read, &.{ (try self.memory()).sym, try self.loadAddress(&v), dst });
                    } else if (acceptsShort(short, v)) {
                        const src = try self.shortOperand(short, &v);
                        if (src != dst) try self.a.copy(src, dst);
                        try self.release(v);
                    } else {
                        const src = try self.operand(&v);
                        const sig = if (short == .signed) "SystemConvert.__ToInt16__SystemInt32__SystemInt16" else "SystemConvert.__ToUInt16__SystemInt32__SystemUInt16";
                        try self.a.call(sig, &.{ src, dst });
                        try self.release(v);
                    }
                    if (ins == .local_tee) try self.push(.{ .ty = .i32, .kind = .short_local, .short = short, .sym = dst, .local = i, .nonneg = short == .unsigned });
                    return true;
                };
                if (i < self.f.byte_locals.len and self.f.byte_locals[i]) {
                    var v = try self.pop();
                    try self.flushLocal(i);
                    const dst = try self.localSym(i);
                    if (v.kind == .byte_local or v.isByteConst()) {
                        try self.a.copy(try self.byteOperand(&v), dst);
                    } else if (v.kind == .mem and v.load.? == &loads.i32_load8_u) {
                        try self.a.call(loads.byte_get, &.{ (try self.memory()).sym, try self.loadAddress(&v), dst });
                    } else {
                        // A load with a mutable address was materialized eagerly.
                        const value = try self.operand(&v);
                        try self.a.call("SystemConvert.__ToByte__SystemInt32__SystemByte", &.{ value, dst });
                        try self.release(v);
                    }
                    if (ins == .local_tee) try self.push(.{ .ty = .i32, .kind = .byte_local, .sym = dst, .local = i, .nonneg = true });
                    return true;
                }
                const v = try self.pop();
                const nonneg = v.nonneg;
                try self.flushLocal(i);
                const is_uint = i < self.f.unsigned.len and self.f.unsigned[i];
                if (is_uint) {
                    var val = v;
                    const src = try self.uintOperand(&val);
                    const dst = try self.localSym(i);
                    if (val.kind == .temp and val.def != no_def and val.def_end == self.a.here())
                        self.a.code.items[val.def].arg = dst
                    else if (src != dst) try self.a.copy(src, dst);
                    try self.release(val);
                } else try self.store(v, try self.localSym(i));
                // The value stored may itself have been a pending load
                // through this local — `p = p.next` — whose address was
                // derived from the old value just now.
                self.forgetDerivedFrom(i);
                if (i < self.local_nonneg.len) {
                    self.local_nonneg[i] = nonneg;
                    self.local_fits_i32[i] = v.fits_i32;
                    self.local_constants[i] = if (v.kind == .konst) v.bits else null;
                }
                if (ins == .local_tee) try self.push(.{ .ty = try self.localType(i), .kind = .local, .sym = try self.localSym(i), .local = i, .uint = is_uint, .nonneg = nonneg, .fits_i32 = v.fits_i32 });
            },
            .global_get => |i| {
                const g = try self.global(i);
                if (g.constant) |bits| try self.pushConst(g.ty, bits) else try self.push(.{ .ty = g.ty, .kind = .shared, .sym = g.sym });
            },
            .global_set => |i| {
                const g = try self.global(i);
                const v = try self.pop();
                try self.flushLoads();
                try self.flushShared(g.sym, self.stack.items.len);
                try self.store(v, g.sym);
            },

            .i32_const => |x| try self.pushI32(x),
            .i64_const => |x| try self.pushConst(.i64, @bitCast(x)),
            .f32_const => |x| try self.pushConst(.f32, @as(u32, @bitCast(x))),
            .f64_const => |x| try self.pushConst(.f64, @bitCast(x)),

            inline .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_u, .i32_load16_u, .i32_load16_s, .i64_load8_u, .i64_load16_u, .i64_load16_s, .i64_load32_u, .i64_load32_s => |m, tag| try self.load(m, &@field(loads, @tagName(tag))),
            .i32_load8_s, .i64_load8_s => |m| {
                if (self.t.options.disable.extern_fusions) {
                    try self.load(m, &loads.i32_load8_u);
                    _ = try self.lowerBody(&snippets.i32_extend8_s);
                } else {
                    var base = try self.pop();
                    const raw = try self.readRaw(&loads.i32_load8_u, (try self.memory()).sym, try self.effectiveAddress(&base, try self.prepareAddress(&base, m, 1)));
                    try self.release(base);
                    try self.result(.i32, narrowSig("SystemByte", "LeftShift", "SystemInt32"), &.{ raw, try self.t.constByte(24) });
                    try self.pushI32(24);
                    try self.binary(.i32, .shr_s);
                }
                if (ins == .i64_load8_s) try self.extend(true);
            },

            .i32_store => |m| try self.storeMem(m, .i32, 4),
            .i64_store => |m| try self.storeMem(m, .i64, 8),
            .f32_store => |m| try self.storeMem(m, .f32, 4),
            .f64_store => |m| try self.storeMem(m, .f64, 8),
            .i32_store8 => |m| try self.storeMem(m, .i32, 1),
            .i32_store16 => |m| try self.storeMem(m, .i32, 2),
            .i64_store8 => |m| try self.storeMem(m, .i64, 1),
            .i64_store16 => |m| try self.storeMem(m, .i64, 2),
            .i64_store32 => |m| try self.storeMem(m, .i64, 4),
            .memory_size => {
                try self.push(.{ .ty = .i32, .kind = .shared, .sym = (try self.memory()).pages, .nonneg = true });
                if (self.t.memory64) try self.extend(true);
            },
            .memory_grow, .memory_copy, .memory_fill => {
                try self.flushLoads();
                switch (ins) {
                    .memory_grow => try self.memoryGrow(),
                    .memory_copy => try self.memoryCopy(),
                    else => try self.memoryFill(),
                }
            },
            .memory_init => |segment| {
                try self.flushLoads();
                const mem = try self.memory();
                var n = try self.pop();
                var src = try self.pop();
                var dst = try self.pop();
                // Out-of-range offsets make BlockCopy throw, as the
                // instruction traps.
                try self.a.call(block_copy, &.{ try self.t.segmentSym(segment), try self.indexOperand(&src, false), mem.sym, try self.indexOperand(&dst, self.t.memory64), try self.indexOperand(&n, false) });
                try self.release(n);
                try self.release(src);
                try self.release(dst);
            },
            // A dropped segment behaves as an empty one from then on.
            .data_drop => |segment| {
                if (segment >= self.t.mod.datas.len) return self.t.fail(error.Invalid, "data.drop refers to missing segment {d}", .{segment});
                if (self.t.mod.datas[segment].passive) try self.a.copy(try self.t.emptySegment(), try self.t.segmentSym(segment));
            },
            .pack_words => {
                const high = try self.pop();
                const low = try self.pop();
                if (low.ty != .i64 or high.ty != .i64) return error.Invalid;
                const pool = try self.valPool(.v128);
                const dst = try self.newTemp(pool);
                try self.store(high, dst + 1);
                try self.store(low, dst);
                try self.push(.{ .ty = .v128, .kind = .temp, .owned = true, .pool = pool, .sym = dst });
            },
            .simd => |v| try self.lowerSimd(v),
            .atomic => return self.t.fail(error.Unsupported, "function {s} uses atomic instructions (threads proposal); the Udon VM runs one thread. `wasdon-zig inspect` lists everything a module needs", .{self.f.name}),

            .i32_eqz => try self.eqz(.i32),
            .i64_eqz => try self.eqz(.i64),
            inline .i32_eq, .i32_ne, .i32_lt_s, .i32_le_s, .i32_gt_s, .i32_ge_s => |_, tag| try self.compare(.i32, comptime cmpOf(tag), false),
            inline .i32_lt_u, .i32_le_u, .i32_gt_u, .i32_ge_u => |_, tag| try self.compare(.i32, comptime cmpOf(tag), true),
            inline .i64_eq, .i64_ne, .i64_lt_s, .i64_le_s, .i64_gt_s, .i64_ge_s => |_, tag| try self.compare(.i64, comptime cmpOf(tag), false),
            inline .i64_lt_u, .i64_le_u, .i64_gt_u, .i64_ge_u => |_, tag| try self.compare(.i64, comptime cmpOf(tag), true),
            inline .f32_eq, .f32_ne, .f32_lt, .f32_le, .f32_gt, .f32_ge => |_, tag| try self.compare(.f32, comptime cmpOf(tag), false),
            inline .f64_eq, .f64_ne, .f64_lt, .f64_le, .f64_gt, .f64_ge => |_, tag| try self.compare(.f64, comptime cmpOf(tag), false),

            inline .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s => |_, tag| try self.binary(.i32, comptime binOf(tag)),
            inline .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s => |_, tag| try self.binary(.i64, comptime binOf(tag)),
            inline .f32_add, .f32_sub, .f32_mul, .f32_div => |_, tag| try self.binary(.f32, comptime binOf(tag)),
            inline .f64_add, .f64_sub, .f64_mul, .f64_div => |_, tag| try self.binary(.f64, comptime binOf(tag)),
            .i32_shr_u => try self.shrU(.i32),
            .i64_shr_u => try self.shrU(.i64),
            .i32_rem_s => try self.remS(.i32),
            .i64_rem_s => try self.remS(.i64),
            .i32_div_u, .i64_div_u => {
                var b = try self.pop();
                var a = try self.pop();
                if (!self.t.options.disable.unsigned_locals and (ins == .i64_div_u or (self.unsignedSite() and (a.uint or b.uint or uintLoad(a) or uintLoad(b)))))
                    try self.unsignedBinary(a.ty, .Division, &a, &b)
                else {
                    try self.push(a);
                    try self.push(b);
                    if (ins == .i32_div_u) try self.divRemU32(.div_s) else return self.lowerBody(&snippets.i64_div_u);
                }
            },
            .i32_rem_u, .i64_rem_u => {
                var b = try self.pop();
                var a = try self.pop();
                if (!self.t.options.disable.unsigned_locals and (ins == .i64_rem_u or a.uint or b.uint)) {
                    const x = try self.uintOperand(&a);
                    const y = try self.uintOperand(&b);
                    const pool = try self.poolFor(tr.uintType(a.ty));
                    const q = try self.compute(a.ty, pool, uintSig(a.ty, .Division), &.{ x, y });
                    try self.a.call(uintSig(a.ty, .Multiplication), &.{ q.sym, y, q.sym });
                    try self.a.call(uintSig(a.ty, .Subtraction), &.{ x, q.sym, q.sym });
                    try self.release(a);
                    try self.release(b);
                    var r = q;
                    r.def = no_def;
                    r.uint = true;
                    try self.push(r);
                } else {
                    try self.push(a);
                    try self.push(b);
                    if (ins == .i32_rem_u) try self.divRemU32(.rem_s) else return self.lowerBody(&snippets.i64_rem_u);
                }
            },
            .i32_rotl => try self.rotate(.i32, true),
            .i32_rotr => try self.rotate(.i32, false),
            .i64_rotl => try self.rotate(.i64, true),
            .i64_rotr => try self.rotate(.i64, false),

            .f32_min => try self.simple(.f32, 2, "SystemMath.__Min__SystemSingle_SystemSingle__SystemSingle"),
            .f32_max => try self.simple(.f32, 2, "SystemMath.__Max__SystemSingle_SystemSingle__SystemSingle"),
            .f64_min => try self.simple(.f64, 2, "SystemMath.__Min__SystemDouble_SystemDouble__SystemDouble"),
            .f64_max => try self.simple(.f64, 2, "SystemMath.__Max__SystemDouble_SystemDouble__SystemDouble"),
            .f32_convert_i32_u, .f64_convert_i32_u, .f32_convert_i64_u, .f64_convert_i64_u => {
                const single = ins == .f32_convert_i32_u or ins == .f32_convert_i64_u;
                const dst: ValType = if (single) .f32 else .f64;
                var v = try self.pop();
                if (v.nonneg and !v.uint) {
                    const src = try self.operand(&v);
                    try self.release(v);
                    const sig = if (single) (if (v.ty == .i32) "SystemConvert.__ToSingle__SystemInt32__SystemSingle" else "SystemConvert.__ToSingle__SystemInt64__SystemSingle") else (if (v.ty == .i32) "SystemConvert.__ToDouble__SystemInt32__SystemDouble" else "SystemConvert.__ToDouble__SystemInt64__SystemDouble");
                    try self.result(dst, sig, &.{src});
                } else if (!self.t.options.disable.unsigned_locals and (v.uint or uintLoad(v) or v.kind == .konst or v.ty == .i64)) {
                    const src = try self.uintOperand(&v);
                    try self.release(v);
                    const sig = if (single) (if (v.ty == .i32) "SystemConvert.__ToSingle__SystemUInt32__SystemSingle" else "SystemConvert.__ToSingle__SystemUInt64__SystemSingle") else (if (v.ty == .i32) "SystemConvert.__ToDouble__SystemUInt32__SystemDouble" else "SystemConvert.__ToDouble__SystemUInt64__SystemDouble");
                    try self.result(dst, sig, &.{src});
                } else {
                    try self.push(v);
                    return self.lowerBody(switch (ins) {
                        .f32_convert_i32_u => &snippets.f32_convert_i32_u,
                        .f64_convert_i32_u => &snippets.f64_convert_i32_u,
                        .f32_convert_i64_u => &snippets.f32_convert_i64_u,
                        else => &snippets.f64_convert_i64_u,
                    });
                }
            },
            .f32_abs => try self.simple(.f32, 1, "SystemMath.__Abs__SystemSingle__SystemSingle"),
            .f32_neg => try self.simple(.f32, 1, "SystemSingle.__op_UnaryMinus__SystemSingle__SystemSingle"),
            .f32_sqrt => try self.simple(.f32, 1, "UnityEngineMathf.__Sqrt__SystemSingle__SystemSingle"),
            .f32_ceil => try self.simple(.f32, 1, "UnityEngineMathf.__Ceil__SystemSingle__SystemSingle"),
            .f32_floor => try self.simple(.f32, 1, "UnityEngineMathf.__Floor__SystemSingle__SystemSingle"),
            .f32_nearest => try self.simple(.f32, 1, "UnityEngineMathf.__Round__SystemSingle__SystemSingle"),
            .f64_abs => try self.simple(.f64, 1, "SystemMath.__Abs__SystemDouble__SystemDouble"),
            .f64_neg => try self.simple(.f64, 1, "SystemDouble.__op_UnaryMinus__SystemDouble__SystemDouble"),
            .f64_sqrt => try self.simple(.f64, 1, "SystemMath.__Sqrt__SystemDouble__SystemDouble"),
            .f64_ceil => try self.simple(.f64, 1, "SystemMath.__Ceiling__SystemDouble__SystemDouble"),
            .f64_floor => try self.simple(.f64, 1, "SystemMath.__Floor__SystemDouble__SystemDouble"),
            .f64_trunc => try self.simple(.f64, 1, "SystemMath.__Truncate__SystemDouble__SystemDouble"),
            .f64_nearest => try self.simple(.f64, 1, "SystemMath.__Round__SystemDouble__SystemDouble"),

            .i32_wrap_i64 => try self.wrap(),
            .i64_extend_i32_s => try self.extend(true),
            .i64_extend_i32_u => try self.extend(false),
            .i32_trunc_f64_s => {
                try self.simple(.f64, 1, "SystemMath.__Truncate__SystemDouble__SystemDouble");
                try self.simple(.i32, 1, "SystemConvert.__ToInt32__SystemDouble__SystemInt32");
            },
            .i64_trunc_f64_s => {
                try self.simple(.f64, 1, "SystemMath.__Truncate__SystemDouble__SystemDouble");
                try self.simple(.i64, 1, "SystemConvert.__ToInt64__SystemDouble__SystemInt64");
            },
            .f32_convert_i32_s => try self.simple(.f32, 1, "SystemConvert.__ToSingle__SystemInt32__SystemSingle"),
            .f32_convert_i64_s => try self.simple(.f32, 1, "SystemConvert.__ToSingle__SystemInt64__SystemSingle"),
            .f64_convert_i32_s => try self.simple(.f64, 1, "SystemConvert.__ToDouble__SystemInt32__SystemDouble"),
            .f64_convert_i64_s => try self.simple(.f64, 1, "SystemConvert.__ToDouble__SystemInt64__SystemDouble"),
            .f32_demote_f64 => try self.simple(.f32, 1, "SystemConvert.__ToSingle__SystemDouble__SystemSingle"),
            .f64_promote_f32 => try self.simple(.f64, 1, "SystemConvert.__ToDouble__SystemSingle__SystemDouble"),
            .i32_reinterpret_f32 => try self.simple(.i32, 1, "SystemBitConverter.__SingleToInt32Bits__SystemSingle__SystemInt32"),
            .i64_reinterpret_f64 => try self.simple(.i64, 1, "SystemBitConverter.__DoubleToInt64Bits__SystemDouble__SystemInt64"),
            .f32_reinterpret_i32 => try self.simple(.f32, 1, "SystemBitConverter.__Int32BitsToSingle__SystemInt32__SystemSingle"),
            .f64_reinterpret_i64 => try self.simple(.f64, 1, "SystemBitConverter.__Int64BitsToDouble__SystemInt64__SystemDouble"),

            // Everything else is expressed through the instructions above.
            inline else => |_, tag| return self.lowerBody(&@field(snippets, @tagName(tag))),
        }
        return true;
    }

    fn lowerSimd(self: *Lowerer, v: wasm.instruction.Simd) Error!void {
        switch (v.op) {
            .v128_const => try self.push(.{ .ty = .v128, .kind = .alias, .sym = try self.t.vectorConst(v.bytes) }),
            .i64x2_extract_lane => {
                var vec = try self.pop();
                if (vec.ty != .v128 or v.lane >= 2) return error.Invalid;
                const word = (try self.operand(&vec)) + v.lane;
                if (vec.kind == .local or vec.kind == .alias) {
                    vec.sym = word;
                    vec.ty = .i64;
                    vec.nonneg = false;
                    vec.fits_i32 = false;
                    try self.push(vec);
                } else {
                    const pool = try self.valPool(.i64);
                    const dst = try self.newTemp(pool);
                    try self.a.copy(word, dst);
                    try self.release(vec);
                    try self.push(.{ .ty = .i64, .kind = .temp, .owned = true, .pool = pool, .sym = dst });
                }
            },
            .v128_and, .v128_or, .v128_xor, .i64x2_add, .i64x2_sub => {
                var right = try self.pop();
                var left = try self.pop();
                if (left.ty != .v128 or right.ty != .v128) return error.Invalid;
                const lhs = try self.operand(&left);
                const rhs = try self.operand(&right);
                const pool = try self.valPool(.v128);
                const dst = try self.newTemp(pool);
                const op: Bin = switch (v.op) {
                    .v128_and => .and_,
                    .v128_or => .or_,
                    .v128_xor => .xor,
                    .i64x2_add => .add,
                    .i64x2_sub => .sub,
                    else => unreachable,
                };
                const sig = binSig(.i64, op);
                try self.a.call(sig, &.{ lhs, rhs, dst });
                try self.a.call(sig, &.{ lhs + 1, rhs + 1, dst + 1 });
                try self.release(left);
                try self.release(right);
                try self.push(.{ .ty = .v128, .kind = .temp, .owned = true, .pool = pool, .sym = dst });
            },
            else => return error.Invalid,
        }
    }

    fn global(self: *Lowerer, i: u32) Error!tr.Global {
        if (i >= self.t.globals.len) return self.t.fail(error.Invalid, "global {d} does not exist", .{i});
        return self.t.globals[i];
    }

    // ------------------------------------------------------------------
    //  Numeric
    // ------------------------------------------------------------------

    const Bin = enum { add, sub, mul, div_s, rem_s, and_, or_, xor, shl, shr_s };
    const Cmp = enum { eq, ne, lt, le, gt, ge };

    fn binOf(comptime tag: std.meta.Tag(Instruction)) Bin {
        @setEvalBranchQuota(10_000);
        const n = @tagName(tag)[4..];
        if (std.mem.eql(u8, n, "and")) return .and_;
        if (std.mem.eql(u8, n, "or")) return .or_;
        if (std.mem.eql(u8, n, "div")) return .div_s;
        return std.meta.stringToEnum(Bin, n).?;
    }

    fn cmpOf(comptime tag: std.meta.Tag(Instruction)) Cmp {
        @setEvalBranchQuota(10_000);
        return std.meta.stringToEnum(Cmp, @tagName(tag)[4..6]).?;
    }

    fn binSig(ty: ValType, op: Bin) []const u8 {
        const table = comptime blk: {
            var t: [4][10][]const u8 = undefined;
            const names = [_][]const u8{ "Addition", "Subtraction", "Multiplication", "Division", "Remainder", "LogicalAnd", "LogicalOr", "LogicalXor", "LeftShift", "RightShift" };
            for ([_]ValType{ .i32, .i64, .f32, .f64 }, 0..) |vt, ti| {
                const n = tr.udonType(vt);
                for (names, 0..) |op_name, oi| {
                    const rhs = if (oi >= 8) "SystemInt32" else n;
                    t[ti][oi] = n ++ ".__op_" ++ op_name ++ "__" ++ n ++ "_" ++ rhs ++ "__" ++ n;
                }
            }
            break :blk t;
        };
        return table[tr.typeIndex(ty)][@intFromEnum(op)];
    }

    fn cmpSig(ty: ValType, op: Cmp) []const u8 {
        const table = comptime blk: {
            var t: [4][6][]const u8 = undefined;
            const names = [_][]const u8{ "Equality", "Inequality", "LessThan", "LessThanOrEqual", "GreaterThan", "GreaterThanOrEqual" };
            for ([_]ValType{ .i32, .i64, .f32, .f64 }, 0..) |vt, ti| {
                const n = tr.udonType(vt);
                for (names, 0..) |op_name, oi| t[ti][oi] = n ++ ".__op_" ++ op_name ++ "__" ++ n ++ "_" ++ n ++ "__SystemBoolean";
            }
            break :blk t;
        };
        return table[tr.typeIndex(ty)][@intFromEnum(op)];
    }

    fn isInt(ty: ValType) bool {
        return ty == .i32 or ty == .i64;
    }

    fn signed(ty: ValType, bits: u64) i64 {
        return if (ty == .i32) @as(i32, @bitCast(@as(u32, @truncate(bits)))) else @bitCast(bits);
    }

    fn unsignedBits(ty: ValType, x: i64) u64 {
        return if (ty == .i32) @as(u32, @bitCast(@as(i32, @truncate(x)))) else @bitCast(x);
    }

    /// Constant-fold an integer operation; null when it would trap.
    fn fold(ty: ValType, op: Bin, a_bits: u64, b_bits: u64) ?u64 {
        const operation: dataflow.Op = switch (op) {
            .and_ => .@"and",
            .or_ => .@"or",
            inline else => |o| @field(dataflow.Op, @tagName(o)),
        };
        return dataflow.fold(ty, operation, a_bits, b_bits);
    }

    fn floatOp(comptime F: type, op: Bin, x: u64, y: u64) ?u64 {
        const U = std.meta.Int(.unsigned, @bitSizeOf(F));
        const a: F = @bitCast(@as(U, @truncate(x)));
        const b: F = @bitCast(@as(U, @truncate(y)));
        const r: F = switch (op) {
            .add => a + b,
            .sub => a - b,
            .mul => a * b,
            .div_s => a / b,
            else => return null,
        };
        // Preserve the runtime's choice of NaN payload.
        return if (std.math.isNan(r)) null else @as(U, @bitCast(r));
    }

    fn floatUnary(comptime F: type, op: Instruction, x: u64) ?u64 {
        const U = std.meta.Int(.unsigned, @bitSizeOf(F));
        const a: F = @bitCast(@as(U, @truncate(x)));
        const value: F = switch (op) {
            .f32_neg, .f64_neg => -a,
            .f32_abs, .f64_abs => @abs(a),
            .f32_sqrt, .f64_sqrt => @sqrt(a),
            else => return null,
        };
        return if (std.math.isNan(value)) null else @as(U, @bitCast(value));
    }

    fn binary(self: *Lowerer, ty: ValType, op: Bin) Error!void {
        var b = try self.pop();
        var a = try self.pop();
        if (!self.t.options.disable.boolean_ops and ty == .i32 and a.kind == .cond and b.kind == .cond) {
            const sig: ?[]const u8 = switch (op) {
                .and_ => "SystemBoolean.__op_LogicalAnd__SystemBoolean_SystemBoolean__SystemBoolean",
                .or_ => "SystemBoolean.__op_LogicalOr__SystemBoolean_SystemBoolean__SystemBoolean",
                .xor => "SystemBoolean.__op_LogicalXor__SystemBoolean_SystemBoolean__SystemBoolean",
                else => null,
            };
            if (sig) |name| {
                const lhs = try self.condBool(&a, true);
                const rhs = try self.condBool(&b, true);
                try self.release(a);
                try self.release(b);
                return self.resultCond(name, null, &.{ lhs, rhs });
            }
        }
        if (!self.t.options.disable.extern_fusions and !isInt(ty) and a.kind == .konst and b.kind == .konst) {
            const v = if (ty == .f32) floatOp(f32, op, a.bits, b.bits) else floatOp(f64, op, a.bits, b.bits);
            if (v) |bits| return self.pushConst(ty, bits);
        }
        const shift = op == .shl or op == .shr_s;
        if (isInt(ty)) {
            if (a.kind == .konst and b.kind == .konst) {
                if (fold(ty, op, a.bits, b.bits)) |r| return self.pushConst(ty, r);
            }
            // A constant goes second, where the patterns below look for it.
            const commutes = op == .add or op == .mul or op == .and_ or op == .or_ or op == .xor;
            if (commutes and a.kind == .konst) std.mem.swap(Entry, &a, &b);
            if (!self.t.options.disable.extern_fusions) {
                const annihilates = b.kind == .konst and switch (op) {
                    .and_, .mul => b.bits == 0,
                    .or_ => signed(ty, b.bits) == -1,
                    else => false,
                };
                if (annihilates) {
                    if (a.kind == .mem) try self.loadNow(&a);
                    try self.release(a);
                    return self.push(b);
                }
                if ((op == .sub or op == .xor) and a.kind == b.kind and
                    (a.kind == .local or a.kind == .byte_local or a.kind == .short_local or a.kind == .shared or a.kind == .alias) and a.sym == b.sym)
                    return self.pushConst(ty, 0);
            }
            // Both additions are modular Wasm arithmetic. A memory immediate
            // has different overflow rules and is never reassociated here.
            if (!self.t.options.disable.scalar_addressing and op == .add and b.kind == .konst and a.addend != null and a.additive_op == .add and a.kind == .temp and a.def != no_def and a.def_end == self.a.here()) {
                const sum = unsignedBits(ty, signed(ty, a.addend.?) +% signed(ty, b.bits));
                self.a.code.items[a.def - 1].arg = try self.t.constSym(ty, sum);
                a.addend = sum;
                return self.push(a);
            }
            if (ty == .i32 and (op == .add or op == .sub) and b.kind == .konst and b.bits != 0) {
                const delta: u32 = if (op == .add) @truncate(b.bits) else 0 -% @as(u32, @truncate(b.bits));
                if (try self.tryReassocInvariantAdd(&a, delta)) return self.push(a);
            }
            // (x & m) & c is x & (m & c): narrow the constant of the `&`
            // just emitted instead of emitting another.
            if (op == .and_ and b.kind == .konst and a.mask != null and a.kind == .temp and a.def_end == self.a.here() and !self.t.options.disable.masks) {
                const merged = a.mask.? & b.bits;
                self.a.code.items[a.def - 1].arg = try self.t.constSym(ty, merged);
                a.mask = merged;
                a.fits_i32 = (a.fits_i32 and b.fits_i32) or merged <= std.math.maxInt(i32);
                a.nonneg = a.nonneg or b.nonneg;
                return self.push(a);
            }
            // x op identity → x.
            const b_ident = b.kind == .konst and switch (op) {
                .add, .sub, .or_, .xor, .shl, .shr_s => b.bits == 0,
                .mul, .div_s => signed(ty, b.bits) == 1,
                .and_ => signed(ty, b.bits) == -1 or (a.isByte(self.t.options.disable) and b.bits & 255 == 255),
                .rem_s => false,
            };
            if (b_ident) return self.push(a);
            const a_ident = a.kind == .konst and switch (op) {
                .add, .or_, .xor => a.bits == 0,
                .mul => signed(ty, a.bits) == 1,
                .and_ => signed(ty, a.bits) == -1,
                else => false,
            };
            if (a_ident) return self.push(b);
        }
        if (a.uint or (b.uint and !shift)) {
            const native: ?UOp = switch (op) {
                .add => .Addition,
                .sub => .Subtraction,
                .mul => .Multiplication,
                .and_ => .LogicalAnd,
                .or_ => .LogicalOr,
                .xor => .LogicalXor,
                .shl => .LeftShift,
                else => null,
            };
            if (native) |o| return self.unsignedBinary(ty, o, &a, &b);
        }
        if (ty == .i32 and self.bothBytes(a, b)) {
            if (narrowBinSig("SystemByte", op)) |sig| return self.result(.i32, sig, &try self.byteOperands(&a, &b));
        }
        if (ty == .i32) if (self.shortPair(a, b)) |short| {
            const sig = if (short == .signed) narrowBinSig("SystemInt16", op) else narrowBinSig("SystemUInt16", op);
            // Use UInt16 multiplication only when the Int32 product fits.
            if (sig != null and (short == .signed or op != .mul or
                (if (a.kind == .konst) a.bits else 65535) * (if (b.kind == .konst) b.bits else 65535) <= std.math.maxInt(i32)))
                return self.result(.i32, sig.?, &try self.shortOperands(short, &a, &b));
        };
        // 64-bit shifts take an Int32 count.
        if (shift and ty == .i64) try self.shiftCount(&b);
        const nonneg = isInt(ty) and switch (op) {
            .and_ => a.nonneg or b.nonneg,
            .or_, .xor, .div_s, .rem_s => a.nonneg and b.nonneg,
            .shr_s => a.nonneg,
            else => false,
        };
        const fits_i32 = ty == .i64 and switch (op) {
            .and_ => (a.fits_i32 and b.fits_i32) or (b.kind == .konst and b.bits <= std.math.maxInt(i32)),
            .or_, .xor => a.fits_i32 and b.fits_i32,
            .shr_s => a.fits_i32 or (b.kind == .konst and b.bits >= 32),
            else => false,
        };
        if (try self.invariantBinary(ty, op, a, b)) |entry| {
            var v = entry;
            v.nonneg = nonneg;
            v.fits_i32 = fits_i32;
            return self.push(v);
        }
        const sa = try self.operand(&a);
        const sb = try self.operand(&b);
        try self.release(a);
        try self.release(b);
        try self.result(ty, binSig(ty, op), &.{ sa, sb });
        const top = &self.stack.items[self.stack.items.len - 1];
        top.nonneg = nonneg;
        top.fits_i32 = fits_i32;
        if ((op == .add or op == .sub) and b.kind == .konst) {
            top.addend = b.bits;
            top.additive_op = if (op == .add) .add else .sub_rhs;
        } else if (op == .sub and a.kind == .konst) {
            top.addend = a.bits;
            top.additive_op = .sub_lhs;
        } else if (ty == .i32 and op == .add and !self.t.options.disable.loop_reassoc and self.loops.items.len != 0) {
            if (self.isLoopInvariantOperand(a)) {
                top.inv_add_slot = 2;
                top.inv_add_sym = sa;
                top.inv_add_local = if (a.kind == .local) a.local else null;
                top.inv_add_depth = a.hoist_depth;
            } else if (self.isLoopInvariantOperand(b)) {
                top.inv_add_slot = 1;
                top.inv_add_sym = sb;
                top.inv_add_local = if (b.kind == .local) b.local else null;
                top.inv_add_depth = b.hoist_depth;
            }
        }
        if (op == .and_ and b.kind == .konst) top.mask = b.bits;
    }

    fn isLoopInvariantOperand(self: *const Lowerer, e: Entry) bool {
        if (e.uint or e.kind == .konst) return false;
        if (e.kind != .local and !(e.kind == .alias and e.hoist_depth != null)) return false;
        for (self.loops.items, 0..) |*region, depth| {
            if (!region.calls and region.immutable(e, depth)) return true;
        }
        return false;
    }

    /// Reassociate `(inv + var) + offset` into `(inv + offset) + var` when
    /// `inv` is loop-invariant and the prior addition's result temp has not
    /// been observed yet.
    fn tryReassocInvariantAdd(self: *Lowerer, e: *Entry, offset: u32) Error!bool {
        if (self.t.options.disable.loop_reassoc or self.loops.items.len == 0) return false;
        if (e.kind != .temp or !e.owned or e.uint or e.inv_add_slot == 0 or e.def == no_def) return false;
        const slot: u32 = e.inv_add_slot;
        const code = self.a.code.items;
        if (e.def < slot or e.def_end > code.len or e.def >= code.len) return false;
        if (code[e.def].op != .push or code[e.def].arg != e.sym) return false;
        if (code[e.def - slot].op != .push or code[e.def - slot].arg != e.inv_add_sym) return false;
        for (code[e.def_end..]) |ins| {
            if (ins.op == .jump or ins.op == .jump_if_false or ins.op == .jump_indirect) return false;
            if ((ins.op == .push or ins.op == .jump_indirect) and ins.arg == e.sym) return false;
        }
        const inv_entry: Entry = if (e.inv_add_local) |l|
            .{ .ty = .i32, .kind = .local, .local = l, .sym = e.inv_add_sym }
        else
            .{ .ty = .i32, .kind = .alias, .sym = e.inv_add_sym, .hoist_depth = e.inv_add_depth };
        const hoisted = (try self.invariantBinary(.i32, .add, inv_entry, .{ .ty = .i32, .kind = .konst, .bits = offset })) orelse return false;
        self.a.code.items[e.def - slot].arg = hoisted.sym;
        e.inv_add_sym = hoisted.sym;
        e.inv_add_local = null;
        e.inv_add_depth = hoisted.hoist_depth;
        e.addend = null;
        e.nonneg = false;
        return true;
    }

    /// `SystemByte` operator for an i32 operation on two unsigned bytes.
    /// C# computes these on `int`s, so the result is the i32 result; a shift
    /// count is masked to five bits as in WASM.
    fn narrowBinSig(comptime ty: []const u8, op: Bin) ?[]const u8 {
        return switch (op) {
            .add => narrowSig(ty, "Addition", "SystemInt32"),
            .sub => narrowSig(ty, "Subtraction", "SystemInt32"),
            .mul => narrowSig(ty, "Multiplication", "SystemInt32"),
            .and_ => narrowSig(ty, "LogicalAnd", "SystemInt32"),
            .or_ => narrowSig(ty, "LogicalOr", "SystemInt32"),
            .xor => narrowSig(ty, "LogicalXor", "SystemInt32"),
            .shl => if (comptime std.mem.eql(u8, ty, "SystemByte")) narrowSig(ty, "LeftShift", "SystemInt32") else null,
            .shr_s => if (comptime std.mem.eql(u8, ty, "SystemByte")) narrowSig(ty, "RightShift", "SystemInt32") else null,
            .div_s, .rem_s => null,
        };
    }

    fn narrowCmpSig(comptime ty: []const u8, op: Cmp) []const u8 {
        return switch (op) {
            .eq => narrowSig(ty, "Equality", "SystemBoolean"),
            .ne => narrowSig(ty, "Inequality", "SystemBoolean"),
            .lt => narrowSig(ty, "LessThan", "SystemBoolean"),
            .le => narrowSig(ty, "LessThanOrEqual", "SystemBoolean"),
            .gt => narrowSig(ty, "GreaterThan", "SystemBoolean"),
            .ge => narrowSig(ty, "GreaterThanOrEqual", "SystemBoolean"),
        };
    }

    fn narrowSig(comptime ty: []const u8, comptime name: []const u8, comptime ret: []const u8) []const u8 {
        return ty ++ ".__op_" ++ name ++ "__" ++ ty ++ "_" ++ ty ++ "__" ++ ret;
    }

    const Short = tr.Short;

    fn shortLoad(short: Short) *const Load {
        return if (short == .signed) &loads.i32_load16_s else &loads.i32_load16_u;
    }

    fn matchesShort(short: Short, e: Entry) bool {
        return (e.kind == .short_local and e.short == short) or (e.kind == .mem and e.load.? == shortLoad(short));
    }

    fn acceptsShort(short: Short, e: Entry) bool {
        if (matchesShort(short, e)) return true;
        if (e.kind != .konst) return false;
        return if (short == .signed) std.math.cast(i16, signed(.i32, e.bits)) != null else e.bits <= std.math.maxInt(u16);
    }

    fn shortPair(self: *Lowerer, a: Entry, b: Entry) ?Short {
        if (self.t.options.disable.short_operators) return null;
        for ([_]Short{ .signed, .unsigned }) |short| {
            if ((matchesShort(short, a) or matchesShort(short, b)) and acceptsShort(short, a) and acceptsShort(short, b)) return short;
        }
        return null;
    }

    fn shortOperand(self: *Lowerer, short: Short, e: *Entry) Error!Sym {
        if (e.kind == .short_local) return e.sym;
        if (e.kind == .konst) return self.t.constShort(@truncate(e.bits), short == .unsigned);
        return self.rawOperand(e);
    }

    fn shortOperands(self: *Lowerer, short: Short, a: *Entry, b: *Entry) Error![2]Sym {
        const lhs = try self.shortOperand(short, a);
        const rhs = try self.shortOperand(short, b);
        try self.release(a.*);
        try self.release(b.*);
        return .{ lhs, rhs };
    }

    /// Both operands are unsigned bytes still in memory, or constants a
    /// byte can hold, and at least one is in memory: a `SystemByte`
    /// operator can take them as they are, sparing each its conversion to
    /// Int32.
    fn bothBytes(self: *Lowerer, a: Entry, b: Entry) bool {
        return (a.isByte(self.t.options.disable) or b.isByte(self.t.options.disable)) and (a.isByte(self.t.options.disable) or a.isByteConst()) and (b.isByte(self.t.options.disable) or b.isByteConst());
    }

    /// The two `SystemByte` operands of a byte operator, entries released.
    fn byteOperands(self: *Lowerer, a: *Entry, b: *Entry) Error![2]Sym {
        const sa = try self.byteOperand(a);
        const sb = try self.byteOperand(b);
        try self.release(a.*);
        try self.release(b.*);
        return .{ sa, sb };
    }

    /// Turn an i64 shift count into the Int32 the .NET operators take. The
    /// operators mask the count themselves, as WASM requires.
    fn shiftCount(self: *Lowerer, b: *Entry) Error!void {
        if (b.kind == .konst) {
            b.* = .{ .ty = .i32, .kind = .konst, .bits = b.bits & 63, .nonneg = true };
            return;
        }
        try self.push(b.*);
        if (self.t.options.disable.extern_fusions or !b.fits_i32) {
            try self.pushConst(.i64, 63);
            try self.binary(.i64, .and_);
        }
        try self.simple(.i32, 1, "SystemConvert.__ToInt32__SystemInt64__SystemInt32");
        b.* = try self.pop();
    }

    /// One extern, `n` operands of whatever types are on the stack.
    fn simple(self: *Lowerer, ty: ValType, comptime n: usize, sig: []const u8) Error!void {
        var ins: [n]Sym = undefined;
        var entries: [n]Entry = undefined;
        var k: usize = n;
        while (k > 0) {
            k -= 1;
            entries[k] = try self.pop();
        }
        if (n == 1 and self.loops.items.len != 0) {
            for ([_][]const u8{
                "SystemMath.__Abs__SystemSingle__SystemSingle",             "SystemSingle.__op_UnaryMinus__SystemSingle__SystemSingle",
                "UnityEngineMathf.__Sqrt__SystemSingle__SystemSingle",      "SystemMath.__Abs__SystemDouble__SystemDouble",
                "SystemDouble.__op_UnaryMinus__SystemDouble__SystemDouble", "SystemMath.__Sqrt__SystemDouble__SystemDouble",
                "SystemConvert.__ToDouble__SystemSingle__SystemDouble",     "SystemConvert.__ToInt64__SystemInt32__SystemInt64",
                "SystemConvert.__ToDouble__SystemInt32__SystemDouble",      "SystemConvert.__ToSingle__SystemInt32__SystemSingle",
            }) |pure| {
                if (std.mem.eql(u8, sig, pure)) {
                    if (try self.invariant(ty, tr.udonType(ty), sig, entries[0], null)) |v| return self.push(v);
                    break;
                }
            }
        }
        for (&entries, &ins) |*e, *s| s.* = try self.operand(e);
        for (entries) |e| try self.release(e);
        try self.result(ty, sig, &ins);
    }

    fn eqz(self: *Lowerer, ty: ValType) Error!void {
        var a = try self.pop();
        if (a.kind == .konst) return self.pushI32(@intFromBool(a.bits == 0));
        if (a.kind == .short_local and !self.t.options.disable.boolean_ops) {
            const short = a.short.?;
            const sig = if (short == .signed) narrowCmpSig("SystemInt16", .eq) else narrowCmpSig("SystemUInt16", .eq);
            const inv = if (short == .signed) narrowCmpSig("SystemInt16", .ne) else narrowCmpSig("SystemUInt16", .ne);
            try self.release(a);
            return self.resultCond(sig, inv, &.{ a.sym, try self.t.constShort(0, short == .unsigned) });
        }
        if (a.uint or a.isByte(self.t.options.disable) or (!self.t.options.disable.boolean_ops and a.kind == .mem and a.load.? == &loads.i32_load16_u)) _ = try self.condBool(&a, true);
        if (a.kind == .cond) {
            a.negated = !a.negated;
            return self.push(a);
        }
        const s = try self.operand(&a);
        try self.release(a);
        try self.resultCond(cmpSig(ty, .eq), cmpSig(ty, .ne), &.{ s, try self.t.constSym(ty, 0) });
    }

    fn foldCmp(ty: ValType, op: Cmp, a_bits: u64, b_bits: u64, unsigned: bool) bool {
        const mask: u64 = if (ty == .i32) 0xFFFF_FFFF else std.math.maxInt(u64);
        return if (unsigned) holds(op, a_bits & mask, b_bits & mask) else holds(op, signed(ty, a_bits), signed(ty, b_bits));
    }

    fn holds(op: Cmp, a: anytype, b: @TypeOf(a)) bool {
        return switch (op) {
            .eq => a == b,
            .ne => a != b,
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
        };
    }

    fn inverse(op: Cmp) Cmp {
        return switch (op) {
            .eq => .ne,
            .ne => .eq,
            .lt => .ge,
            .ge => .lt,
            .le => .gt,
            .gt => .le,
        };
    }

    fn compare(self: *Lowerer, ty: ValType, op: Cmp, unsigned: bool) Error!void {
        var b = try self.pop();
        var a = try self.pop();
        if (!self.t.options.disable.boolean_ops and ty == .i32 and (op == .eq or op == .ne)) {
            if (a.kind == .konst and b.kind == .cond) std.mem.swap(Entry, &a, &b);
            if (a.kind == .cond and b.kind == .konst and b.bits <= 1) {
                a.negated = a.negated != ((op == .eq) == (b.bits == 0));
                return self.push(a);
            }
        }
        if (!self.t.options.disable.extern_fusions and !isInt(ty) and a.kind == .konst and b.kind == .konst) {
            const value = if (ty == .f32)
                holds(op, @as(f32, @bitCast(@as(u32, @truncate(a.bits)))), @as(f32, @bitCast(@as(u32, @truncate(b.bits)))))
            else
                holds(op, @as(f64, @bitCast(a.bits)), @as(f64, @bitCast(b.bits)));
            return self.pushI32(@intFromBool(value));
        }
        if (isInt(ty) and a.kind == .konst and b.kind == .konst)
            return self.pushI32(@intFromBool(foldCmp(ty, op, a.bits, b.bits, unsigned)));
        if (ty == .i32 and self.bothBytes(a, b)) {
            // Against zero, (in)equality is the one-extern byte test.
            const zero_test = (op == .eq or op == .ne) and (a.isZero() or b.isZero());
            if (zero_test) {
                var byte = if (a.isZero()) b else a;
                _ = try self.condBool(&byte, true);
                byte.negated = op == .eq;
                return self.push(byte);
            }
            // Bytes are 0..255: signed and unsigned order agree.
            return self.resultCond(narrowCmpSig("SystemByte", op), narrowCmpSig("SystemByte", inverse(op)), &try self.byteOperands(&a, &b));
        }
        if (ty == .i32) if (self.shortPair(a, b)) |short| {
            if (!unsigned or short == .unsigned or op == .eq or op == .ne) {
                const sig = if (short == .signed) narrowCmpSig("SystemInt16", op) else narrowCmpSig("SystemUInt16", op);
                const inv = if (short == .signed) narrowCmpSig("SystemInt16", inverse(op)) else narrowCmpSig("SystemUInt16", inverse(op));
                return self.resultCond(sig, inv, &try self.shortOperands(short, &a, &b));
            }
        };
        const native_signed_order = (a.uint or b.uint) and (a.uint or a.kind == .konst or uintLoad(a)) and (b.uint or b.kind == .konst or uintLoad(b));
        if (self.unsignedSite() and (unsigned or op == .eq or op == .ne or native_signed_order) and
            (a.uint or b.uint or ((uintLoad(a) or uintLoad(b)) and (uintLoad(a) or a.kind == .konst) and (uintLoad(b) or b.kind == .konst))))
        {
            if (!unsigned and op != .eq and op != .ne and !(a.nonneg and b.nonneg)) {
                try self.flipUnsignedSign(&a);
                try self.flipUnsignedSign(&b);
            }
            const ops = [_]UOp{ .Equality, .Inequality, .LessThan, .LessThanOrEqual, .GreaterThan, .GreaterThanOrEqual };
            const lhs = try self.uintOperand(&a);
            const rhs = try self.uintOperand(&b);
            try self.release(a);
            try self.release(b);
            return self.resultCond(uintSig(ty, ops[@intFromEnum(op)]), uintSig(ty, ops[@intFromEnum(inverse(op))]), &.{ lhs, rhs });
        }
        // Unsigned order equals signed order once both sign bits are
        // flipped; operands known to be non-negative need no flip.
        if (unsigned and !(a.nonneg and b.nonneg)) {
            try self.flipSign(&a);
            try self.flipSign(&b);
        }
        if (try self.invariant(.i32, "SystemBoolean", cmpSig(ty, op), a, b)) |inv| {
            var v = inv;
            v.kind = .cond;
            v.nonneg = true;
            return self.push(v);
        }
        const sa = try self.operand(&a);
        const sb = try self.operand(&b);
        try self.release(a);
        try self.release(b);
        // A float comparison is false for NaN whichever way it is written,
        // so only (in)equality may be replaced by its opposite.
        const flip: ?[]const u8 = if (isInt(ty) or op == .eq or op == .ne) cmpSig(ty, inverse(op)) else null;
        try self.resultCond(cmpSig(ty, op), flip, &.{ sa, sb });
    }

    fn flipUnsignedSign(self: *Lowerer, e: *Entry) Error!void {
        const sign: u64 = if (e.ty == .i32) 1 << 31 else 1 << 63;
        if (e.kind == .konst) {
            e.bits ^= sign;
            return;
        }
        const src = try self.uintOperand(e);
        const ty = e.ty;
        try self.release(e.*);
        e.* = try self.compute(ty, try self.poolFor(tr.uintType(ty)), uintSig(ty, .LogicalXor), &.{ src, try self.t.unsignedConst(ty, sign) });
        e.uint = true;
    }

    fn flipSign(self: *Lowerer, e: *Entry) Error!void {
        const min: u64 = if (e.ty == .i32) 0x8000_0000 else 0x8000_0000_0000_0000;
        if (e.kind == .konst) {
            e.bits ^= min;
            e.nonneg = false;
            return;
        }
        // Flipping the sign bit adds half the modulus. Adding it to
        // either operand of a modular sum or difference has this effect.
        if (e.kind == .temp and !e.uint and e.def != no_def and e.def_end == self.a.here()) {
            if (e.addend) |bits| {
                const k: u32 = if (e.additive_op == .sub_lhs) 2 else 1;
                self.a.code.items[e.def - k].arg = try self.t.constSym(e.ty, bits ^ min);
                e.addend = null;
                e.nonneg = false;
                return;
            }
        }
        if (e.kind == .local and e.ty == .i32) {
            e.* = .{ .ty = .i32, .kind = .alias, .sym = try self.derive(.xor, e.local, e.sym, 0x8000_0000) };
            return;
        }
        try self.push(e.*);
        try self.pushConst(e.ty, min);
        try self.binary(e.ty, .xor);
        e.* = try self.pop();
    }

    /// Logical shift right, built from the arithmetic one.
    fn shrU(self: *Lowerer, ty: ValType) Error!void {
        var n = try self.pop();
        var a = try self.pop();
        if (self.unsignedSite() and (a.uint or (uintLoad(a) and !a.nonneg) or (a.kind == .konst and !a.nonneg and n.kind != .konst)))
            return self.unsignedBinary(ty, .RightShift, &a, &n);
        const width: u64 = if (ty == .i32) 32 else 64;
        const all: u64 = if (ty == .i32) 0xFFFF_FFFF else 0xFFFF_FFFF_FFFF_FFFF;
        if (n.kind == .konst) {
            const c = n.bits & (width - 1);
            if (a.kind == .konst) return self.pushConst(ty, (a.bits & all) >> @intCast(c));
            if (c == 0) return self.push(a);
            const a_nonneg = a.nonneg;
            try self.push(a);
            try self.pushConst(ty, c);
            try self.binary(ty, .shr_s);
            if (!a_nonneg) {
                // Clear the sign bits the arithmetic shift copied in.
                try self.pushConst(ty, all >> @intCast(c));
                try self.binary(ty, .and_);
            }
            self.stack.items[self.stack.items.len - 1].nonneg = true;
            return;
        }
        if (a.nonneg) {
            try self.push(a);
            try self.push(n);
            return self.binary(ty, .shr_s);
        }
        // (a >> n) & ~((MIN >> n) << 1): the mask keeps the low width-n bits.
        const an = try self.alias(&n);
        try self.push(a);
        try self.push(an);
        try self.binary(ty, .shr_s);
        try self.pushConst(ty, (all >> 1) + 1);
        try self.push(an);
        try self.binary(ty, .shr_s);
        try self.pushConst(ty, 1);
        try self.binary(ty, .shl);
        try self.pushConst(ty, all);
        try self.binary(ty, .xor);
        try self.binary(ty, .and_);
        try self.release(n);
    }

    fn rotate(self: *Lowerer, ty: ValType, left: bool) Error!void {
        var n = try self.pop();
        var a = try self.pop();
        const width: u64 = if (ty == .i32) 32 else 64;
        const aa: Entry = if (self.unsignedSite() and (a.uint or uintLoad(a))) .{ .kind = .alias, .ty = ty, .sym = try self.uintOperand(&a), .uint = true } else try self.alias(&a);
        const an = try self.alias(&n);
        // rotl(a, n) = (a << n) | (a >>> (width - n)); rotr swaps the shifts.
        try self.push(aa);
        try self.push(an);
        if (left) try self.binary(ty, .shl) else try self.shrU(ty);
        try self.push(aa);
        try self.pushConst(ty, width);
        try self.push(an);
        try self.binary(ty, .sub);
        if (left) try self.shrU(ty) else try self.binary(ty, .shl);
        try self.binary(ty, .or_);
        try self.release(a);
        try self.release(n);
    }

    /// Signed remainder. .NET throws for `MIN % -1` where WASM yields 0, so
    /// a divisor that may be -1 is tested first.
    fn remS(self: *Lowerer, ty: ValType) Error!void {
        var b = try self.pop();
        var a = try self.pop();
        if (a.kind == .mem) try self.loadNow(&a);
        if (b.kind == .konst) {
            if (a.kind == .konst) if (fold(ty, .rem_s, a.bits, b.bits)) |r| return self.pushConst(ty, r);
            if (signed(ty, b.bits) == -1) {
                try self.release(a);
                return self.pushConst(ty, 0);
            }
            try self.push(a);
            try self.push(b);
            return self.remRaw(ty);
        }
        const sb = try self.operand(&b);
        const bool_pool = try self.poolFor("SystemBoolean");
        const is_m1 = try self.newTemp(bool_pool);
        const pool = try self.valPool(ty);
        const d = try self.newTemp(pool);
        const do_rem = try self.a.newLabel();
        const end = try self.a.newLabel();
        try self.a.call(cmpSig(ty, .eq), &.{ sb, try self.t.constSym(ty, unsignedBits(ty, -1)), is_m1 });
        try self.a.jumpIfFalse(is_m1, do_rem);
        try self.freeTemp(bool_pool, is_m1);
        try self.a.copy(try self.t.constSym(ty, 0), d);
        try self.a.jump(end);
        self.a.bind(do_rem);
        try self.push(try self.alias(&a));
        try self.push(try self.alias(&b));
        try self.remRaw(ty);
        try self.store(try self.pop(), d);
        self.bindJoin(end, null);
        try self.release(a);
        try self.release(b);
        try self.push(.{ .ty = ty, .kind = .temp, .sym = d, .owned = true, .pool = pool });
    }

    /// Remainder with no overflow guard. Int64 has no remainder operator in
    /// Udon; `Math.DivRem` provides it.
    fn remRaw(self: *Lowerer, ty: ValType) Error!void {
        if (ty == .i32) return self.binary(.i32, .rem_s);
        var b = try self.pop();
        var a = try self.pop();
        const sa = try self.operand(&a);
        const sb = try self.operand(&b);
        try self.release(a);
        try self.release(b);
        const pool = try self.valPool(.i64);
        const rem = try self.newTemp(pool);
        const quot = try self.newTemp(pool);
        try self.a.call("SystemMath.__DivRem__SystemInt64_SystemInt64_SystemInt64Ref__SystemInt64", &.{ sa, sb, rem, quot });
        try self.freeTemp(pool, quot);
        try self.push(.{ .ty = .i64, .kind = .temp, .sym = rem, .owned = true, .pool = pool });
    }

    /// Unsigned 32-bit division/remainder, done in 64 bits where both
    /// operands are non-negative.
    fn divRemU32(self: *Lowerer, op: Bin) Error!void {
        const b = try self.pop();
        const a = try self.pop();
        if (a.nonneg and b.nonneg) {
            try self.push(a);
            try self.push(b);
            return if (op == .div_s or !self.t.options.disable.dataflow) self.binary(.i32, op) else self.remS(.i32);
        }
        try self.push(a);
        try self.extend(false);
        try self.push(b);
        try self.extend(false);
        if (op == .div_s) try self.binary(.i64, .div_s) else try self.remRaw(.i64);
        try self.wrap();
    }

    fn extend(self: *Lowerer, is_signed: bool) Error!void {
        var a = try self.pop();
        if (a.kind == .konst) {
            const x: i64 = if (is_signed) signed(.i32, a.bits) else @intCast(a.bits & 0xFFFF_FFFF);
            return self.pushConst(.i64, @bitCast(x));
        }
        const nonneg = a.nonneg;
        if (!is_signed and !self.t.options.disable.unsigned_locals and (a.uint or uintLoad(a))) {
            const src = try self.uintOperand(&a);
            try self.release(a);
            // Every UInt32 fits in Int64; a later unsigned local assignment
            // can also convert this nonnegative result without a bit copy.
            try self.result(.i64, "SystemConvert.__ToInt64__SystemUInt32__SystemInt64", &.{src});
            self.stack.items[self.stack.items.len - 1].nonneg = true;
            return;
        }
        try self.push(a);
        try self.simple(.i64, 1, "SystemConvert.__ToInt64__SystemInt32__SystemInt64");
        if (!is_signed and !nonneg) {
            try self.pushConst(.i64, 0xFFFF_FFFF);
            try self.binary(.i64, .and_);
        }
        const top = &self.stack.items[self.stack.items.len - 1];
        top.nonneg = !is_signed or nonneg;
        top.fits_i32 = is_signed or nonneg;
    }

    /// `i32.wrap_i64`. `Convert.ToInt32(Int64)` is range-checked, so the low
    /// half is sign-extended in place first.
    fn wrap(self: *Lowerer) Error!void {
        var a = try self.pop();
        if (a.kind == .konst) return self.pushConst(.i32, a.bits & 0xFFFF_FFFF);
        if (!self.t.options.disable.narrowing and a.kind == .mem and a.load.? == &loads.i64_load) {
            // An i32 read alone would incorrectly succeed in the last four
            // bytes. Keep the wide read as the bounds check for dynamic
            // addresses. Both reads use the same address and byte array.
            const mem = (try self.memory()).sym;
            const inside = a.base == .konst and a.bits + 8 <= @as(u64, self.t.initial_pages) * 65536;
            const addr = try self.loadAddress(&a);
            if (!inside) {
                const pool = try self.valPool(.i64);
                const scratch = try self.newTemp(pool);
                try self.a.call(loads.i64_load.read, &.{ mem, addr, scratch });
                try self.freeTemp(pool, scratch);
            }
            return self.result(.i32, loads.i32_get, &.{ mem, addr });
        }
        if (a.uint) {
            const src = a.sym;
            const positive_word = a.nonneg and a.fits_i32;
            try self.release(a);
            if (positive_word) return self.result(.i32, "SystemConvert.__ToInt32__SystemUInt64__SystemInt32", &.{src});
            // Copy exactly the low word. This simultaneously reinterprets
            // its sign and truncates the wide value without a checked cast.
            const from = try self.t.unsignedArray(.i64);
            const to = try self.t.storeArray(.i32);
            const zero = try self.t.constI32(0);
            try self.a.call("SystemUInt64Array.__Set__SystemInt32_SystemUInt64__SystemVoid", &.{ from, zero, src });
            try self.a.call(block_copy, &.{ from, zero, to, zero, try self.t.constI32(4) });
            return self.result(.i32, "SystemInt32Array.__Get__SystemInt32__SystemInt32", &.{ to, zero });
        }
        const fits = a.fits_i32;
        try self.push(a);
        if (fits and !self.t.options.disable.narrowing) return self.simple(.i32, 1, "SystemConvert.__ToInt32__SystemInt64__SystemInt32");
        try self.pushI32(32);
        try self.binary(.i64, .shl);
        // In this target ABI hash(hi:lo) = hi XOR lo, so hash(x << 32)
        // returns the original low word for every possible Int64.
        const hash = "SystemInt64.__GetHashCode__SystemInt32";
        if (self.t.options.int64_xor_hash and udon.nodes.exists(hash)) return self.simple(.i32, 1, hash);
        try self.pushI32(32);
        try self.binary(.i64, .shr_s);
        try self.simple(.i32, 1, "SystemConvert.__ToInt32__SystemInt64__SystemInt32");
    }

    fn lowerSelect(self: *Lowerer, annotated: ?ValType) Error!void {
        var c = try self.pop();
        var v2 = try self.pop();
        var v1 = try self.pop();
        if (c.ty != .i32 or (if (annotated) |ty| !ty.accepts(v1.ty) or !ty.accepts(v2.ty) else v1.ty != v2.ty or v1.ty.isRef()))
            return self.t.fail(error.Invalid, "select operands do not match its type", .{});
        if (annotated) |ty| {
            v1.ty = ty;
            v2.ty = ty;
        }
        if (c.kind == .konst) {
            // Both operands of a select evaluate, including trapping loads.
            const discarded = if (c.bits != 0) &v2 else &v1;
            if (discarded.kind == .mem) try self.loadNow(discarded);
            try self.release(discarded.*);
            return self.push(if (c.bits != 0) v1 else v2);
        }
        if (!self.t.options.disable.boolean_ops and v1.ty == .i32 and v1.kind == .konst and v2.kind == .konst and v1.bits <= 1 and v2.bits == 1 - v1.bits) {
            _ = try self.condAny(&c, true);
            if (v1.bits == 0) c.negated = !c.negated;
            return self.push(c);
        }
        if (!self.t.options.disable.extern_fusions and c.kind == .cond and c.negated and
            (c.flip == null or !c.owned or c.def_end != self.a.here()))
        {
            c.negated = false;
            std.mem.swap(Entry, &v1, &v2);
        }
        const ty = v1.ty;
        const end = try self.a.newLabel();
        if (!self.t.options.disable.boolean_ops and v1.kind == .cond and v2.kind == .cond) {
            const first = try self.condBool(&v1, true);
            const second = try self.condBool(&v2, true);
            const pool = try self.poolFor("SystemBoolean");
            const dst = try self.newTemp(pool);
            try self.a.copy(second, dst);
            try self.branchIf(&c, false, end);
            try self.a.copy(first, dst);
            self.a.bind(end);
            try self.release(c);
            try self.release(v1);
            try self.release(v2);
            return self.push(.{ .ty = .i32, .kind = .cond, .sym = dst, .pool = pool, .owned = true, .nonneg = true });
        }
        // Materialize both arms before branching, including trapping loads.
        const prefer_unsigned = if (self.current) |site| (site.* == .select or site.* == .select_t) and (self.f.unsigned_ops.get(site) orelse false) else false;
        const unsigned = (v1.uint or v2.uint or prefer_unsigned) and (v1.uint or v1.kind == .konst or uintLoad(v1)) and (v2.uint or v2.kind == .konst or uintLoad(v2));
        const first = if (unsigned) try self.uintOperand(&v1) else try self.operand(&v1);
        const second_sym = if (unsigned) try self.uintOperand(&v2) else try self.operand(&v2);
        // When one operand already sits in its own temporary, that
        // temporary becomes the result and only the other case copies.
        if (v1.kind == .temp or v2.kind == .temp) {
            const keep_first = v1.kind == .temp;
            var kept = if (keep_first) v1 else v2;
            const other = if (keep_first) v2 else v1;
            const so = if (keep_first) second_sym else first;
            // Skip the copy when the kept operand is the selected one.
            try self.branchIf(&c, keep_first, end);
            try self.release(c);
            try self.t.copyValue(ty, so, kept.sym);
            self.a.bind(end);
            try self.release(other);
            kept.def = no_def;
            kept.addend = null;
            kept.mask = null;
            kept.fits_i32 = v1.fits_i32 and v2.fits_i32;
            kept.nonneg = v1.nonneg and v2.nonneg;
            return self.push(kept);
        }
        const pool = if (unsigned) try self.poolFor(tr.uintType(ty)) else try self.valPool(ty);
        const d = try self.newTemp(pool);
        const second = try self.a.newLabel();
        try self.branchIf(&c, false, second);
        try self.release(c);
        try self.t.copyValue(ty, first, d);
        try self.a.jump(end);
        self.a.bind(second);
        try self.t.copyValue(ty, second_sym, d);
        self.a.bind(end);
        try self.release(v1);
        try self.release(v2);
        try self.push(.{ .ty = ty, .kind = .temp, .sym = d, .owned = true, .pool = pool, .uint = unsigned, .nonneg = v1.nonneg and v2.nonneg, .fits_i32 = v1.fits_i32 and v2.fits_i32 });
    }

    // ------------------------------------------------------------------
    //  Linear memory
    // ------------------------------------------------------------------

    const block_copy = tr.block_copy;

    const Memory = struct { sym: Sym, pages: Sym };

    fn memory(self: *Lowerer) Error!Memory {
        const sym = self.t.mem orelse return self.t.fail(error.Invalid, "function {s} accesses linear memory, but the module has none", .{self.f.name});
        return .{ .sym = sym, .pages = self.t.mem_pages };
    }

    /// Narrow an operand to the signed CLR array-index type. Convert throws
    /// outside the signed Int32 range. Array operations reject negative indices.
    fn indexOperand(self: *Lowerer, e: *Entry, wide: bool) Error!Sym {
        const ty: ValType = if (wide) .i64 else .i32;
        if (e.ty != ty) return self.t.fail(error.Invalid, "expected {t} index in function {s}", .{ ty, self.f.name });
        if (wide) {
            if (e.kind == .konst) {
                const index = std.math.cast(u31, e.bits);
                e.* = .{ .ty = .i32, .kind = .konst, .bits = index orelse @as(u32, 0xffffffff), .nonneg = index != null };
            } else {
                const nonneg = e.nonneg;
                const narrowed = try self.compute(.i32, try self.valPool(.i32), "SystemConvert.__ToInt32__SystemInt64__SystemInt32", &.{try self.operand(e)});
                try self.release(e.*);
                e.* = narrowed;
                e.nonneg = nonneg;
            }
        }
        return self.operand(e);
    }

    /// Pending loads and the derived-address cache hold Int32 indices.
    /// Fold a wide immediate before narrowing, including the 65th sum bit.
    fn prepareAddress(self: *Lowerer, e: *Entry, m: wasm.instruction.MemArg, width: u8) Error!u32 {
        const ty: ValType = if (self.t.memory64) .i64 else .i32;
        if (e.ty != ty) return self.t.fail(error.Invalid, "expected {t} memory address in function {s}", .{ ty, self.f.name });
        if (!self.t.memory64 and !m.atomic and e.kind != .konst) return @intCast(m.offset);
        const mask: u8 = if (m.atomic) width - 1 else 0;
        if (e.kind == .konst or m.offset > std.math.maxInt(i32)) {
            const sum = @as(u128, e.bits) + m.offset;
            const valid = sum <= std.math.maxInt(i32) and sum & mask == 0;
            try self.release(e.*);
            e.* = .{ .ty = .i32, .kind = .konst, .bits = if (valid) @intCast(sum) else 0xffff_ffff };
            return 0;
        }
        if (self.t.memory64) {
            const local = if (e.kind == .local) e.local else null;
            _ = try self.indexOperand(e, true);
            if (m.offset != 0 and !e.nonneg) {
                try self.checkBase(try self.operand(e));
                e.nonneg = true;
                if (local) |i| if (i < self.local_nonneg.len) {
                    self.local_nonneg[i] = true;
                };
            }
        }
        if (mask != 0) {
            // (base + offset) is aligned iff the low bits of base equal
            // those of -offset. The full sum still gets its bounds check.
            const low = try self.compute(.i32, try self.valPool(.i32), binSig(.i32, .and_), &.{ try self.operand(e), try self.t.constI32(mask) });
            const aligned = try self.compute(.i32, try self.poolFor("SystemBoolean"), cmpSig(.i32, .eq), &.{ low.sym, try self.t.constI32(@intCast((0 -% m.offset) & mask)) });
            try self.a.jumpIfFalse(aligned.sym, try self.t.trapLabel());
            try self.release(aligned);
            try self.release(low);
        }
        return @intCast(m.offset);
    }

    // A byte[] index must fit Int32. The checked conversion both enforces
    // that requirement and provides the correctly typed index.
    fn addressDomain(self: *Lowerer, e: *Entry) Error!void {
        const src = e.sym;
        try self.release(e.*);
        e.* = try self.compute(.i32, try self.valPool(.i32), "SystemConvert.__ToInt32__SystemUInt32__SystemInt32", &.{src});
        e.nonneg = true;
    }

    fn checkBase(self: *Lowerer, base: Sym) Error!void {
        const pool = try self.poolFor("SystemUInt32");
        const checked = try self.newTemp(pool);
        try self.a.call("SystemConvert.__ToUInt32__SystemInt32__SystemUInt32", &.{ base, checked });
        try self.freeTemp(pool, checked);
    }

    /// Replace the address entry by one for `address + offset`.
    fn effectiveAddress(self: *Lowerer, e: *Entry, offset: u32) Error!Sym {
        if (e.uint) try self.addressDomain(e);
        if (offset == 0) {
            if (!self.t.options.disable.dataflow and e.kind == .local and e.local < self.local_nonneg.len) self.local_nonneg[e.local] = true;
            return self.operand(e);
        }
        // Wasm adds this immediate in 33 bits. A negative CLR index is
        // always out of bounds, since a single ByteArray has Int32 length.
        if (offset > std.math.maxInt(i32)) return self.t.constI32(-1);
        if (e.kind == .konst) return self.t.constI32(if (e.bits + offset <= std.math.maxInt(i32)) @intCast(e.bits + offset) else -1);
        // If the unsigned sum cannot wrap, a high-bit base yields a
        // negative CLR index and the array access supplies the trap.
        const guarded = !e.nonneg and e.u32_max > std.math.maxInt(u32) - offset and !(e.kind == .local and self.localNonneg(e.local));
        if (guarded) {
            try self.checkBase(try self.operand(e));
            if (e.kind == .local and e.local < self.local_nonneg.len) self.local_nonneg[e.local] = true;
        } else if (try self.tryReassocInvariantAdd(e, offset)) {
            return e.sym;
        }
        if (e.kind == .local) return self.derive(.add, e.local, e.sym, offset);
        e.addend = null;
        try self.push(e.*);
        try self.pushConst(.i32, offset);
        try self.binary(.i32, .add);
        e.* = try self.pop();
        return self.operand(e);
    }

    /// Push a load as a pending `.mem` entry. It stays pending only while
    /// its address cannot change under it: a constant, a local (flushed
    /// when the local is written) or a temporary the entry owns.
    fn load(self: *Lowerer, m: wasm.instruction.MemArg, op: *const Load) Error!void {
        _ = try self.memory();
        var addr = try self.pop();
        if (addr.uint and addr.ty == .i32) try self.addressDomain(&addr);
        if (addr.kind == .mem) try self.loadNow(&addr);
        const offset = try self.prepareAddress(&addr, m, op.size);
        var e: Entry = .{ .ty = op.ty, .kind = .mem, .load = op, .offset = offset, .nonneg = op.nonneg, .fits_i32 = op.ty == .i64 and (op.size < 4 or op == &loads.i64_load32_s), .base = addr.kind, .base_nonneg = addr.nonneg, .base_max = addr.u32_max };
        e.unsigned_load = uintLoad(e) and if (self.current) |site| self.f.unsigned_ops.get(site) orelse false else false;
        switch (addr.kind) {
            .konst => e.bits = addr.bits,
            .local => {
                e.sym = addr.sym;
                e.local = addr.local;
            },
            .temp => {
                e.sym = addr.sym;
                e.owned = addr.owned;
                e.pool = addr.pool;
                e.def = addr.def;
                e.def_end = addr.def_end;
                e.inv_add_slot = addr.inv_add_slot;
                e.inv_add_sym = addr.inv_add_sym;
                e.inv_add_local = addr.inv_add_local;
                e.inv_add_depth = addr.inv_add_depth;
            },
            .alias => {
                e.sym = addr.sym;
                e.hoist_depth = addr.hoist_depth;
                if (addr.hoist_depth == null) try self.eagerLoad(&e);
            },
            else => {
                e.base = .alias;
                e.sym = try self.operand(&addr);
                e.owned = addr.owned;
                e.pool = addr.pool;
                try self.eagerLoad(&e);
            },
        }
        if (self.t.options.disable.pending_loads and e.kind == .mem) try self.materializeLoad(&e);
        try self.push(e);
    }

    /// Address of a pending load, in a slot.
    fn loadAddress(self: *Lowerer, e: *Entry) Error!Sym {
        var base = e.address();
        const sa = try self.effectiveAddress(&base, e.offset);
        // The entry owned its address temporary; whatever `base` is now
        // takes its place. Freed slots stay readable until reallocated,
        // which the callers do only after using `sa`.
        try self.release(base);
        e.owned = false;
        return sa;
    }

    fn materializeLoad(self: *Lowerer, e: *Entry) Error!void {
        if (e.unsigned_load) {
            _ = try self.uintOperand(e);
        } else try self.loadNow(e);
    }

    /// An eager load feeding the very next local assignment can read
    /// directly in that local's representation, at the original site.
    fn eagerLoad(self: *Lowerer, e: *Entry) Error!void {
        if (self.next_short_local) |short| if (matchesShort(short, e.*)) {
            _ = try self.rawOperand(e);
            e.kind = .short_local;
            e.short = short;
            e.nonneg = short == .unsigned;
            return;
        };
        try self.materializeLoad(e);
    }

    /// Emit a pending load; the entry becomes an ordinary temporary.
    fn loadNow(self: *Lowerer, e: *Entry) Error!void {
        const op = e.load.?;
        const mem = try self.memory();
        const sa = try self.loadAddress(e);
        if (op.widen) |widen| {
            const raw = try self.readRaw(op, mem.sym, sa);
            e.* = try self.compute(op.ty, try self.valPool(op.ty), widen, &.{raw});
        } else e.* = try self.compute(op.ty, try self.valPool(op.ty), op.read, &.{ mem.sym, sa });
        e.nonneg = op.nonneg;
        e.fits_i32 = op.ty == .i64 and (op.size < 4 or op == &loads.i64_load32_s);
    }

    /// The narrow value of a load, in a scratch slot of its .NET type that
    /// is valid until the next temporary of that type is allocated.
    fn readRaw(self: *Lowerer, op: *const Load, mem: Sym, addr: Sym) Error!Sym {
        const pool = try self.poolFor(op.raw.?);
        const raw = try self.newTemp(pool);
        try self.a.call(op.read, &.{ mem, addr, raw });
        try self.freeTemp(pool, raw);
        return raw;
    }

    /// Emit every pending load: memory is about to change.
    fn flushLoads(self: *Lowerer) Error!void {
        for (self.stack.items) |*e| if (e.kind == .mem) try self.materializeLoad(e);
    }

    /// A pending unsigned-byte load as the `SystemByte` it reads, for a
    /// byte operator. Consumes the entry.
    fn byteOperand(self: *Lowerer, e: *Entry) Error!Sym {
        if (e.kind == .byte_local) return e.sym;
        if (e.kind == .konst) return self.t.constByte(@intCast(e.bits));
        return self.rawOperand(e);
    }

    fn rawOperand(self: *Lowerer, e: *Entry) Error!Sym {
        const mem = try self.memory();
        const sa = try self.loadAddress(e);
        const pool = try self.poolFor(e.load.?.raw.?);
        const raw = try self.newTemp(pool);
        try self.a.call(e.load.?.read, &.{ mem.sym, sa, raw });
        e.* = .{ .ty = .i32, .kind = .temp, .sym = raw, .owned = true, .pool = pool };
        return raw;
    }

    /// Store the low `size` bytes of a value. A constant is copied straight
    /// from the constant pool; anything else goes through a one-element
    /// array of its type, which `Buffer.BlockCopy` reads as bytes.
    fn storeMem(self: *Lowerer, m: wasm.instruction.MemArg, ty: ValType, size: u8) Error!void {
        const mem = try self.memory();
        var v = try self.pop();
        var addr = try self.pop();
        // Loads that came before this store must read what was there.
        try self.flushLoads();
        if (addr.kind == .mem) try self.loadNow(&addr);
        const offset = try self.prepareAddress(&addr, m, size);
        const n = try self.t.constI32(size);
        // Truncating a wider read must still check every source byte.
        if (v.kind == .mem and v.load.?.size > size) try self.loadNow(&v);
        if (v.kind == .mem and v.load.?.size == size and !self.t.options.disable.memory_copies) {
            // Loaded only to be stored: copy the bytes within memory. The
            // load's address is released after the copy, not by
            // `loadAddress`: adding the store's offset to an address the
            // store does not own (a global, a hoisted loop invariant)
            // takes a new temporary, which must not be the one that still
            // holds the source address.
            var base = v.address();
            const src = try self.effectiveAddress(&base, v.offset);
            const dst = try self.effectiveAddress(&addr, offset);
            try self.a.call(block_copy, &.{ mem.sym, src, mem.sym, dst, n });
            try self.release(base);
            return self.release(addr);
        }
        if (v.kind == .mem and v.unsigned_load) try self.materializeLoad(&v);
        const sa = try self.effectiveAddress(&addr, offset);
        const c0 = try self.t.constI32(0);
        if (v.kind == .konst and size == 1 and !self.t.options.disable.scalar_addressing) {
            try self.a.call("SystemByteArray.__Set__SystemInt32_SystemByte__SystemVoid", &.{ mem.sym, sa, try self.t.constByte(@truncate(v.bits)) });
        } else if (v.kind == .short_local and size == 2 and
            (self.t.short_store_sites[@intFromEnum(v.short.?)] >= 2 or self.loops.items.len != 0) and
            udon.nodes.exists(tr.shortArrayCtor(v.short.?)) and udon.nodes.exists(tr.shortArraySet(v.short.?)))
        {
            const arr = try self.t.shortArray(v.short.?);
            try self.a.call(tr.shortArraySet(v.short.?), &.{ arr, c0, v.sym });
            try self.a.call(block_copy, &.{ arr, c0, mem.sym, sa, n });
        } else if (v.kind == .byte_local and size == 1) {
            try self.a.call("SystemByteArray.__Set__SystemInt32_SystemByte__SystemVoid", &.{ mem.sym, sa, v.sym });
        } else if (!self.t.options.disable.dataflow and size == 1 and v.kind != .konst and
            ((ty == .i32 and v.u32_max <= 255) or (ty == .i64 and ~v.known_zero <= 255)))
        {
            const sig = if (v.uint) (if (ty == .i64) "SystemConvert.__ToByte__SystemUInt64__SystemByte" else "SystemConvert.__ToByte__SystemUInt32__SystemByte") else if (ty == .i64) "SystemConvert.__ToByte__SystemInt64__SystemByte" else "SystemConvert.__ToByte__SystemInt32__SystemByte";
            const src = if (v.uint) v.sym else try self.operand(&v);
            const byte = try self.compute(.i32, try self.poolFor("SystemByte"), sig, &.{src});
            try self.a.call("SystemByteArray.__Set__SystemInt32_SystemByte__SystemVoid", &.{ mem.sym, sa, byte.sym });
            try self.release(byte);
        } else if (v.kind == .konst) {
            const off = try self.t.poolOffset(size, if (size == 8) v.bits else v.bits & ((@as(u64, 1) << @intCast(@as(u32, size) * 8)) - 1));
            try self.a.call(block_copy, &.{ try self.t.poolSym(), try self.t.constI32(@intCast(off)), mem.sym, sa, n });
        } else if (v.uint) {
            const arr = try self.t.unsignedArray(ty);
            const sig = if (ty == .i32) "SystemUInt32Array.__Set__SystemInt32_SystemUInt32__SystemVoid" else "SystemUInt64Array.__Set__SystemInt32_SystemUInt64__SystemVoid";
            try self.a.call(sig, &.{ arr, c0, v.sym });
            try self.a.call(block_copy, &.{ arr, c0, mem.sym, sa, n });
        } else {
            const set = switch (ty) {
                .funcref, .externref => unreachable,
                .v128 => unreachable,
                .exnref, .exnref_nonnull => unreachable,
                .i32 => "SystemInt32Array.__Set__SystemInt32_SystemInt32__SystemVoid",
                .i64 => "SystemInt64Array.__Set__SystemInt32_SystemInt64__SystemVoid",
                .f32 => "SystemSingleArray.__Set__SystemInt32_SystemSingle__SystemVoid",
                .f64 => "SystemDoubleArray.__Set__SystemInt32_SystemDouble__SystemVoid",
            };
            const st = try self.t.storeArray(ty);
            try self.a.call(set, &.{ st, c0, try self.operand(&v) });
            try self.a.call(block_copy, &.{ st, c0, mem.sym, sa, n });
        }
        try self.release(v);
        try self.release(addr);
    }

    /// Call a runtime routine with up to three arguments.
    fn callRoutine(self: *Lowerer, r: Translator.Routine, n_args: usize) Error!void {
        var k = n_args;
        while (k > 0) {
            k -= 1;
            try self.store(try self.pop(), r.args[k]);
        }
        const back = try self.a.newLabel();
        try self.a.copy(try self.t.newRac(back), r.ra);
        try self.a.jump(r.label);
        self.a.bind(back);
    }

    fn memoryGrow(self: *Lowerer) Error!void {
        _ = try self.memory();
        // The routine replaces the memory array and its size.
        if (self.stack.items.len == 0) return self.t.fail(error.Invalid, "memory.grow requires a delta", .{});
        try self.flushShared(null, self.stack.items.len - 1);
        if (self.stack.items[self.stack.items.len - 1].ty != (if (self.t.memory64) ValType.i64 else ValType.i32))
            return self.t.fail(error.Invalid, "memory.grow delta has the wrong type", .{});
        try self.callRoutine(try self.t.growRoutine(), 1);
        try self.push(.{ .ty = .i32, .kind = .shared, .sym = try self.t.retSym(0, .i32) });
        if (self.t.memory64) try self.extend(true);
    }

    fn lowerTable(self: *Lowerer, ins: Instruction) Error!void {
        try self.flushLoads();
        if (ins == .elem_drop) {
            const dst = try table_ops.segment(self.t, ins.elem_drop);
            return self.a.copy(try table_ops.empty(self.t, self.t.mod.elements[ins.elem_drop].ty), dst);
        }
        const idx = switch (ins) {
            .table_get, .table_set, .table_fill, .table_size, .table_grow => |i| i,
            .table_copy => |op| op.dst,
            .table_init => |op| op.table,
            else => unreachable,
        };
        const tbl = try table_ops.get(self.t, idx);
        const ty = tbl.ty.elem.valType();
        const addr: ValType = if (tbl.ty.limits.memory64) .i64 else .i32;
        const src_addr: ValType = if (ins == .table_copy and (try table_ops.get(self.t, ins.table_copy.src)).ty.limits.memory64) .i64 else .i32;
        const count: ValType = if (addr == .i64 and src_addr == .i64) .i64 else .i32;
        const args: []const ValType = switch (ins) {
            .table_size => &.{},
            .table_get => &.{addr},
            .table_set => &.{ addr, ty },
            .table_grow => &.{ ty, addr },
            .table_fill => &.{ addr, ty, addr },
            .table_copy, .table_init => &.{ addr, src_addr, count },
            else => unreachable,
        };
        if (self.stack.items.len < args.len) return self.t.fail(error.Invalid, "table operand stack underflow", .{});
        const base = self.stack.items.len - args.len;
        for (self.stack.items[base..], args) |v, want| if (!want.accepts(v.ty))
            return self.t.fail(error.Invalid, "expected {t} for {t} operand", .{ want, std.meta.activeTag(ins) });
        for (self.stack.items[base..], args) |*v, want| {
            if (want == .i64 and ins != .table_grow) _ = try self.indexOperand(v, true);
        }
        switch (ins) {
            .table_size => {
                try self.push(.{ .ty = .i32, .kind = .shared, .sym = tbl.size });
                if (addr == .i64) try self.extend(true);
            },
            .table_get => {
                var i = try self.pop();
                try self.result(ty, table_ops.ops(tbl.ty.elem).get, &.{ tbl.array, try self.operand(&i) });
                try self.release(i);
            },
            .table_set => {
                var v = try self.pop();
                var i = try self.pop();
                try self.a.call(table_ops.ops(tbl.ty.elem).set, &.{ tbl.array, try self.operand(&i), try self.operand(&v) });
                try self.release(v);
                try self.release(i);
            },
            .table_fill, .table_grow => {
                const grow = ins == .table_grow;
                if (grow) try self.flushShared(null, base);
                try self.callRoutine(try table_ops.routine(self.t, tbl, grow), args.len);
                if (grow) {
                    try self.push(.{ .ty = .i32, .kind = .shared, .sym = try self.t.retSym(0, .i32) });
                    if (addr == .i64) try self.extend(true);
                }
            },
            .table_copy, .table_init => {
                const src = if (ins == .table_copy) blk: {
                    const other = try table_ops.get(self.t, ins.table_copy.src);
                    if (other.ty.elem != tbl.ty.elem) return self.t.fail(error.Invalid, "table.copy element type mismatch", .{});
                    break :blk other.array;
                } else blk: {
                    const elem = ins.table_init.elem;
                    const arr = try table_ops.segment(self.t, elem);
                    if (self.t.mod.elements[elem].ty != tbl.ty.elem) return self.t.fail(error.Invalid, "table.init element type mismatch", .{});
                    break :blk arr;
                };
                var n = try self.pop();
                var s = try self.pop();
                var d = try self.pop();
                try self.a.call(table_ops.copy, &.{ src, try self.operand(&s), tbl.array, try self.operand(&d), try self.operand(&n) });
                try self.release(n);
                try self.release(s);
                try self.release(d);
            },
            else => unreachable,
        }
    }

    fn memoryCopy(self: *Lowerer) Error!void {
        const mem = try self.memory();
        var n = try self.pop();
        var src = try self.pop();
        var dst = try self.pop();
        if (src.uint and src.ty == .i32) try self.addressDomain(&src);
        if (dst.uint and dst.ty == .i32) try self.addressDomain(&dst);
        if (n.uint and n.ty == .i32) try self.addressDomain(&n);
        // BlockCopy handles overlap like memmove, as memory.copy requires.
        try self.a.call(block_copy, &.{ mem.sym, try self.indexOperand(&src, self.t.memory64), mem.sym, try self.indexOperand(&dst, self.t.memory64), try self.indexOperand(&n, self.t.memory64) });
        try self.release(n);
        try self.release(src);
        try self.release(dst);
    }

    fn memoryFill(self: *Lowerer) Error!void {
        const mem = try self.memory();
        if (self.stack.items.len < 3) return self.t.fail(error.Invalid, "memory.fill requires three operands", .{});
        const args = self.stack.items[self.stack.items.len - 3 ..];
        if (self.t.memory64) {
            _ = try self.indexOperand(&args[0], true);
            _ = try self.indexOperand(&args[2], true);
        }
        const value = args[1];
        if (value.isZero()) {
            var n = try self.pop();
            _ = try self.pop();
            var dst = try self.pop();
            if (dst.uint and dst.ty == .i32) try self.addressDomain(&dst);
            if (n.uint and n.ty == .i32) try self.addressDomain(&n);
            try self.a.call("SystemArray.__Clear__SystemArray_SystemInt32_SystemInt32__SystemVoid", &.{ mem.sym, try self.operand(&dst), try self.operand(&n) });
            try self.release(n);
            return self.release(dst);
        }
        try self.callRoutine(try self.t.fillRoutine(), 3);
    }

    // ------------------------------------------------------------------
    //  Calls
    // ------------------------------------------------------------------

    const FrameSite = struct {
        slots: []const Sym,
        save: u32, // Set groups, then depth increment
        args: u32, // argument setup through the call
        restore_end: u32, // depth decrement and Get groups end here
        transfer: u32,
    };
    const removed = udon.asm_.Instr{ .op = .nop, .arg = std.math.maxInt(u32) };

    fn mentions(code: []const udon.asm_.Instr, sym: Sym) bool {
        for (code) |ins| if ((ins.op == .push or ins.op == .jump_indirect) and ins.arg == sym) return true;
        return false;
    }

    fn readsArgument(code: []const udon.asm_.Instr, sym: Sym) bool {
        for (code, 0..) |ins, i| {
            if (ins.op != .push or ins.arg != sym) continue;
            // COPY consumes the destination last. A parameter assignment
            // may overwrite the clobbered slot without reading its value.
            if (i + 1 < code.len and code[i + 1].op == .copy) continue;
            return true;
        }
        return false;
    }

    fn writesSlot(self: *Lowerer, code: []const udon.asm_.Instr, sym: Sym) bool {
        for (code, 0..) |ins, i| {
            if (ins.op != .push or ins.arg != sym) continue;
            var j = i + 1;
            while (j < code.len and code[j].op == .push) j += 1;
            if (j == code.len or j == i + 1) return true;
            switch (code[j].op) {
                .copy => {},
                .extern_ => {
                    const name = self.a.externs.items[code[j].arg];
                    if (std.mem.indexOf(u8, name, ".__op_") == null and !std.mem.startsWith(u8, name, "SystemConvert.") and !std.mem.startsWith(u8, name, "SystemBitConverter.")) return true;
                },
                else => return true,
            }
        }
        return false;
    }

    fn coalesceFrames(self: *Lowerer, prev: FrameSite, next: FrameSite) void {
        const code = self.a.code.items;
        const gap = code[prev.restore_end..next.save];
        for (gap) |ins| switch (ins.op) {
            .jump, .jump_if_false, .jump_indirect => return,
            else => {},
        };
        // These positions come directly from saveFrame / restoreFrame. Each
        // array access and depth adjustment consists of three pushes + EXTERN.
        const gets = prev.restore_end - 4 * prev.slots.len;
        var skipped_get: usize = 0;
        var skipped_set: usize = 0;
        const next_gets = next.restore_end - 4 * next.slots.len;
        for (next.slots, 0..) |s, k| {
            const j = std.mem.indexOfScalar(Sym, prev.slots, s) orelse continue;
            if (self.writesSlot(gap, s)) continue;
            // A frame can have a different live set at its next call.
            // Permute its columns so a surviving slot keeps its old column.
            const column = code[gets + 4 * j].arg;
            const dst = next.save + 4 * k;
            const old = code[dst].arg;
            if (column != old) {
                for (0..next.slots.len) |l| {
                    const other = next.save + 4 * l;
                    if (code[other].op == .push and code[other].arg == column) {
                        code[other].arg = old;
                        code[next_gets + 4 * l].arg = old;
                        break;
                    }
                }
                code[next_gets + 4 * k].arg = column;
            }
            @memset(code[dst..][0..4], removed);
            skipped_set += 1;
            if (mentions(gap, s) or readsArgument(code[next.args..next.transfer], s)) continue;
            @memset(code[gets + 4 * j ..][0..4], removed);
            skipped_get += 1;
        }
        if (skipped_set == 0) return;
        self.coalesced = true;
        if (skipped_set == next.slots.len and skipped_get == prev.slots.len) {
            // Across a potentially trapping operation the caller's depth
            // is observable when the event stops. Keep its normal value.
            for (gap) |ins| if (ins.op == .extern_) return;
            @memset(code[gets - 4 .. gets], removed);
            @memset(code[next.args - 4 .. next.args], removed);
        }
    }

    // Compact after loop rewriting and temporary retargeting have finished
    // using instruction positions. Branches and return addresses name labels.
    fn compactFrames(self: *Lowerer, start: u32) Error!void {
        const end = self.a.here();
        const positions = try self.t.gpa.alloc(u32, end - start + 1);
        defer self.t.gpa.free(positions);
        var dst = start;
        for (self.a.code.items[start..], positions[0 .. end - start]) |ins, *pos| {
            pos.* = dst;
            if (ins.op == removed.op and ins.arg == removed.arg) continue;
            self.a.code.items[dst] = ins;
            dst += 1;
        }
        positions[end - start] = dst;
        self.a.code.shrinkRetainingCapacity(dst);
        for (self.a.labels.items) |*l| if (l.pos >= start and l.pos <= end) {
            l.pos = positions[l.pos - start];
        };
    }

    fn recordFrame(self: *Lowerer, frame: Frame, save: u32, args: u32, transfer: u32) void {
        if (self.t.scheduler == null and !self.t.options.disable.frame_coalescing and frame.slots.len != 0)
            self.call_site = .{ .slots = frame.slots, .save = save, .args = args, .transfer = transfer, .restore_end = self.a.here() };
    }

    const Frame = struct {
        slots: []const Sym = &.{},
        constants: []const Reset = &.{},
        const Reset = struct { src: Sym, dst: Sym };
    };

    /// What a call that may re-enter this function has to preserve: the
    /// locals still read afterwards, the operands waiting below the call's
    /// arguments, and the return address. Block result slots and scratch
    /// slots are never live across a call.
    fn frameSlots(self: *Lowerer, below: usize) Error!Frame {
        var constants: std.ArrayList(Frame.Reset) = .empty;
        var list: std.ArrayList(Sym) = .empty;
        const a = self.t.arena();
        const call = self.current.?;
        for (self.f.locals, 0..) |sym, i| {
            // An operand below the arguments may be a local that has not
            // been read yet as far as the emitted code goes: the
            // instruction stream read it before the call, the code will
            // read its slot after.
            const pending = for (self.stack.items[0..below]) |e| {
                if ((e.kind == .local or e.kind == .byte_local or e.kind == .short_local) and e.local == i) break true;
            } else false;
            if (!pending and !self.t.options.disable.liveness and !self.live.liveAfter(call, i)) continue;
            if (self.f.local_types[i] != .v128 and !self.t.options.disable.frame_constants) {
                if (self.local_constants[i]) |bits| {
                    try constants.append(a, .{ .src = if (self.f.unsigned[i]) try self.t.unsignedConst(self.f.local_types[i], bits) else try self.t.constSym(self.f.local_types[i], bits), .dst = sym });
                    continue;
                }
            }
            try list.append(a, sym);
            if (self.f.local_types[i] == .v128) try list.append(a, sym + 1);
        }
        for (self.stack.items[0..below]) |e| if (e.owned) {
            try list.append(a, e.sym);
            if (e.ty == .v128) try list.append(a, e.sym + 1);
        };
        for (self.ctrl.items) |c| if (c.caught) |ref| try list.append(a, ref);
        if (self.f.ret == .indirect) try list.append(a, self.f.ra);
        return .{ .slots = list.items, .constants = constants.items };
    }

    /// Slot *k* goes to column *k* at the current depth: one extern per
    /// slot and one for the depth, whatever the frame's size.
    fn saveFrame(self: *Lowerer, slots: []const Sym) Error!void {
        if (slots.len == 0) return;
        const depth = try self.t.frameDepth();
        if (self.t.scheduler) |*s| try s.checkDepth(depth);
        for (slots, 0..) |s, k| {
            try self.a.call("SystemObjectArray.__Set__SystemInt32_SystemObject__SystemVoid", &.{ try self.t.frameColumn(k), depth, s });
        }
        try self.a.call(binSig(.i32, .add), &.{ depth, try self.t.constI32(1), depth });
    }

    fn restoreFrame(self: *Lowerer, frame: Frame) Error!void {
        for (frame.constants) |reset| try self.a.copy(reset.src, reset.dst);
        const slots = frame.slots;
        if (slots.len == 0) return;
        const depth = try self.t.frameDepth();
        try self.a.call(binSig(.i32, .sub), &.{ depth, try self.t.constI32(1), depth });
        for (slots, 0..) |s, k| {
            try self.a.call("SystemObjectArray.__Get__SystemInt32__SystemObject", &.{ try self.t.frameColumn(k), depth, s });
        }
    }

    /// Move the top `dsts.len` operands into `dsts`. The last operand is
    /// handled first so that, when it was just computed, its computation
    /// can still be retargeted at the destination.
    fn passArguments(self: *Lowerer, dsts: []const Sym, unsigned: []const bool, may_retarget: bool) Error!void {
        var k = dsts.len;
        while (k > 0) {
            k -= 1;
            var e = try self.pop();
            if (k < unsigned.len and unsigned[k]) {
                const src = try self.uintOperand(&e);
                if (src != dsts[k]) try self.a.copy(src, dsts[k]);
                try self.release(e);
            } else if (may_retarget) {
                try self.store(e, dsts[k]);
            } else {
                const s = try self.operand(&e);
                try self.t.copyValue(e.ty, s, dsts[k]);
                try self.release(e);
            }
        }
    }

    fn pushResultsOf(self: *Lowerer, ty: FuncType) Error!void {
        for (ty.results, 0..) |r, k| try self.push(.{ .ty = r, .kind = .shared, .sym = try self.t.retSym(@intCast(k), r) });
    }

    /// Cross-function tail transfers use a heap RA at the destination.
    /// Planning keeps a dynamic continuation in a slot whenever the
    /// caller forwards it. A self transfer leaves its continuation alone.
    fn forwardReturn(self: *Lowerer, dst: Sym) Error!void {
        const src = switch (self.f.ret) {
            .halt => try self.t.haltAddress(),
            .direct => try self.t.newRac(self.f.ret_label),
            .indirect => self.f.ra,
            .stack => unreachable,
        };
        try self.a.copy(src, dst);
    }

    fn checkTailResults(self: *Lowerer, ty: FuncType) Error!void {
        const expected = self.f.ty.results;
        if (expected.len == ty.results.len) {
            for (expected, ty.results) |want, actual| {
                if (!want.accepts(actual)) break;
            } else return;
        }

        return self.t.fail(error.Invalid, "tail call result types differ from function {s}", .{self.f.name});
    }

    fn lowerCall(self: *Lowerer, callee_idx: u32, tail: bool) Error!void {
        if (callee_idx >= self.t.funcs.len) return self.t.fail(error.Invalid, "call to function {d}, which does not exist", .{callee_idx});
        const callee = &self.t.funcs[callee_idx];
        if (tail) try self.checkTailResults(callee.ty);
        if (callee.import != null) {
            try self.lowerImportCall(callee_idx);
            if (tail) try self.emitReturn();
            return;
        }
        const n = callee.ty.params.len;
        const below = try self.operandBase(callee.ty.params);
        // The callee may write globals and return registers.
        if (!tail) {
            try self.flushShared(null, below);
            try self.protectBelow(below);
        }

        const skip_tick = if (self.t.scheduler) |*s| skip: {
            if (callee_idx != s.index(.tick)) break :skip null;
            const label = try self.a.newLabel();
            try s.tick(label);
            break :skip @as(?Label, label);
        } else null;
        if (callee_idx == self.f_idx) {
            // Arguments of a self call are written over our own parameters;
            // any argument that still reads one must be detached first.
            for (self.stack.items[below..]) |*e| if (e.kind == .local and e.local < n) try self.materialize(e);
        }
        if (tail) {
            try self.passArguments(callee.locals[0..n], callee.unsigned[0..n], true);
            if (callee != self.f) try self.forwardReturn(callee.ra);
            return self.a.functionJump(.jump, callee.entry);
        }
        const reenters = self.t.mayReenter(self.f_idx, callee_idx);
        const frame: Frame = if (reenters) try self.frameSlots(below) else .{};
        const save = self.a.here();
        try self.saveFrame(frame.slots);
        const args = self.a.here();
        try self.passArguments(callee.locals[0..n], callee.unsigned[0..n], !reenters);
        const transfer = self.a.here();
        try self.t.emitCall(callee);
        try self.restoreFrame(frame);
        if (skip_tick) |label| self.a.bind(label);
        if (self.t.cg.can_throw[callee_idx]) try self.checkException() else self.recordFrame(frame, save, args, transfer);
        if (callee.unsigned_return) |dst| {
            try self.push(.{ .ty = callee.ty.results[0], .kind = .shared, .sym = dst, .uint = true });
        } else try self.pushResultsOf(callee.ty);
    }

    fn lowerCallIndirect(self: *Lowerer, type_index: u32, table_index: u32, tail: bool) Error!void {
        const tbl = try table_ops.get(self.t, table_index);
        if (tbl.ty.elem != .funcref) return self.t.fail(error.Invalid, "call_indirect requires a funcref table", .{});
        if (type_index >= self.t.mod.types_.len) return self.t.fail(error.Invalid, "call_indirect type index {d} out of range", .{type_index});
        const ty = self.t.mod.types_[type_index];
        if (tail) try self.checkTailResults(ty);
        var index = try self.pop();
        const n = ty.params.len;
        const below = try self.operandBase(ty.params);
        if (!tail) {
            try self.flushShared(null, below);
            try self.protectBelow(below);
        }

        const reenters = !tail and self.t.mayReenterIndirect(self.f_idx, type_index);
        const frame: Frame = if (reenters) try self.frameSlots(below) else .{};
        const save = self.a.here();
        try self.saveFrame(frame.slots);
        const args = self.a.here();
        const dsts = try self.t.arena().alloc(Sym, n);
        for (dsts, ty.params, 0..) |*d, p, k| d.* = try self.t.indArg(@intCast(k), p);
        try self.passArguments(dsts, &.{}, !reenters);
        // Look the target up last, so the final argument's computation can
        // still be retargeted above.
        const target = try self.t.returnSlot();
        try self.a.call("SystemUInt32Array.__Get__SystemInt32__SystemUInt32", &.{ tbl.array, try self.indexOperand(&index, tbl.ty.limits.memory64), target });
        try self.release(index);
        if (self.t.dispatch_expected) |expected|
            try self.a.copy(try self.t.constI32(@intCast(self.t.cg.canonical_type[type_index])), expected);
        if (tail) {
            try self.forwardReturn(try self.t.indRa());
            return self.a.functionJump(.jump_indirect, target);
        }
        const back = try self.a.newLabel();
        try self.a.copy(try self.t.newRac(back), try self.t.indRa());
        const transfer = self.a.here();
        try self.a.functionJump(.jump_indirect, target);
        self.a.bind(back);
        try self.restoreFrame(frame);
        if (self.t.cg.indirectCanThrow(type_index)) try self.checkException() else self.recordFrame(frame, save, args, transfer);
        try self.pushResultsOf(ty);
    }

    // ------------------------------------------------------------------
    //  Host imports
    // ------------------------------------------------------------------

    fn lowerImportCall(self: *Lowerer, idx: u32) Error!void {
        const imp = self.t.funcs[idx].import.?;
        const ty = self.t.funcs[idx].ty;
        if (std.mem.indexOfScalar(ValType, ty.params, .v128) != null or std.mem.indexOfScalar(ValType, ty.results, .v128) != null)
            return self.t.fail(error.Unsupported, "Udon host import '{s}' requires scalar arguments and results", .{imp.name});
        if (self.t.field_access.get(idx)) |fa| return self.lowerFieldAccess(fa, imp, ty);
        const wasi = @import("wasi.zig");
        if (std.mem.eql(u8, imp.module, wasi.halt_module) and std.mem.eql(u8, imp.name, wasi.halt_name)) {
            // End the event. Used by the WASI `proc_exit` shim.
            if (self.t.scheduler) |s| return self.a.jump(s.abort);
            return self.a.jump(udon.asm_.halt);
        }
        const sig = nodes.parseSignature(imp.name) orelse
            return self.t.fail(error.Unsupported, "import '{s}.{s}' is neither an Udon extern signature nor bound by __udon_meta", .{ imp.module, imp.name });
        try self.lowerExtern(imp, ty, sig);
    }

    fn lowerFieldAccess(self: *Lowerer, fa: tr.FieldAccess, imp: *const wasm.module.Import, ty: FuncType) Error!void {
        const is_bool = std.mem.eql(u8, fa.type_name, "SystemBoolean");
        if (fa.is_setter) {
            if (ty.params.len != 1 or ty.results.len != 0)
                return self.t.fail(error.Invalid, "field setter import '{s}' must take one value and return nothing", .{imp.name});
            var v = try self.pop();
            try self.flushShared(fa.sym, self.stack.items.len);
            if (is_bool) {
                const b = try self.condBool(&v, true);
                if (b != fa.sym) try self.a.copy(b, fa.sym);
                return self.release(v);
            }
            return self.store(v, fa.sym);
        }
        if (ty.params.len != 0 or ty.results.len != 1)
            return self.t.fail(error.Invalid, "field getter import '{s}' must take nothing and return one value", .{imp.name});
        if (is_bool) return self.push(.{ .ty = .i32, .kind = .cond, .sym = fa.sym, .nonneg = true });
        try self.push(.{ .ty = ty.results[0], .kind = .shared, .sym = fa.sym });
    }

    fn scalarOf(type_name: []const u8) ?ValType {
        return switch (nodes.AbiType.of(type_name)) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            else => null,
        };
    }

    /// The name to put in the `EXTERN`. Udon sometimes exposes only the
    /// `SystemObject` overload of a method that takes a string
    /// (`Debug.Log`); a signature written with `SystemString` is accepted
    /// and redirected to it.
    fn externName(self: *Lowerer, raw: []const u8) Error![]const u8 {
        var buf: [512]u8 = undefined;
        if (nodes.resolveExtern(raw, &buf)) |name| return if (name.ptr == raw.ptr) raw else self.t.arena().dupe(u8, name);
        if (self.t.strict()) return self.t.fail(error.Unsupported, "import '{s}' is not in the Udon node list", .{raw});
        try self.t.warn("import '{s}' is not in the Udon node list; the program will not load in Udon", .{raw});
        return raw;
    }

    fn lowerExtern(self: *Lowerer, imp: *const wasm.module.Import, ty: FuncType, sig: nodes.Signature) Error!void {
        const args = sig.args();
        var n_str: usize = 0;
        for (args) |arg| {
            if (!arg.is_ref and std.mem.eql(u8, arg.type_name, "SystemString")) n_str += 1;
        }
        // Decide how the WASM parameters map onto the signature: whether a
        // leading receiver is present, and whether strings arrive as
        // (pointer, length) pairs or as handles.
        const w = ty.params.len;
        const sdk = std.mem.eql(u8, imp.module, "wasdon.v1");
        if (sdk and !sig.sdk_definition) return self.t.fail(error.Unsupported, "unknown SDK import '{s}'", .{imp.name});
        const force_instance = std.mem.eql(u8, imp.module, "udon.instance") or (sdk and sig.receiver != null);
        const force_static = std.mem.eql(u8, imp.module, "udon.static") or sig.isKnownStatic();
        const Shape = struct { inst: bool, marshal: bool };
        const shapes = [_]Shape{
            .{ .inst = false, .marshal = true },  .{ .inst = true, .marshal = true },
            .{ .inst = false, .marshal = false }, .{ .inst = true, .marshal = false },
        };
        const shape: Shape = for (shapes) |s| {
            if (s.inst and force_static) continue;
            if (!s.inst and force_instance) continue;
            if (s.marshal and n_str == 0) continue;
            if (sdk and s.marshal) continue;
            const expect = args.len + @intFromBool(s.inst) + (if (s.marshal) n_str else 0);
            if (w != expect and (sdk or !sig.isGeneric() or w < expect)) continue;
            if (s.marshal) {
                var pos: usize = @intFromBool(s.inst);
                for (args) |arg| {
                    if (!arg.is_ref and std.mem.eql(u8, arg.type_name, "SystemString")) {
                        const pointer: ValType = if (self.t.memory64) .i64 else .i32;
                        if (ty.params[pos] != pointer or (ty.params[pos + 1] != pointer and ty.params[pos + 1] != .i32)) break;
                        pos += 2;
                    } else pos += 1;
                } else break s;
            } else break s;
        } else return self.t.fail(error.Invalid, "import '{s}': {d} WASM parameters do not fit the signature's {d} arguments", .{ imp.name, w, args.len });
        if (self.stack.items.len < w) return self.t.fail(error.Invalid, "operand stack underflow in function {s}", .{self.f.name});

        const a = self.t.arena();
        const below = self.stack.items.len - w;
        try self.flushShared(null, below);
        try self.protectBelow(below);
        const in = try a.dupe(Entry, self.stack.items[below..]);
        self.stack.shrinkRetainingCapacity(below);
        var ops: std.ArrayList(Sym) = .empty;
        const Temp = struct { pool: u8, sym: Sym };
        var temps: std.ArrayList(Temp) = .empty;
        const WriteBack = struct { addr: Sym, tmp: Sym, ty: ValType };
        var write_backs: std.ArrayList(WriteBack) = .empty;
        // An SDK ref is a one-element managed array. Udon objects never
        // pass through byte-addressed WASM memory, including across calls.
        const Cell = struct { array: Sym, value: Sym };
        var cells: std.ArrayList(Cell) = .empty;

        var cur: usize = 0;
        if (shape.inst) {
            try ops.append(a, if (sdk) try self.argument(imp, sig.receiver.?, &in[0], &temps) else try self.operand(&in[0]));
            cur = 1;
        }
        for (args) |arg| {
            const e = &in[cur];
            if (sdk and arg.is_ref) {
                if (e.ty != .i32) return self.t.fail(error.Invalid, "SDK ref/out expects an array handle in '{s}'", .{imp.name});
                const array = try self.operand(e);
                const pool = try self.poolFor(handleType(arg.type_name));
                const value = try self.newTemp(pool);
                try temps.append(a, .{ .pool = pool, .sym = value });
                try self.a.call("SystemArray.__GetValue__SystemInt32__SystemObject", &.{ array, try self.t.constI32(0), value });
                try cells.append(a, .{ .array = array, .value = value });
                try ops.append(a, value);
                cur += 1;
            } else if (arg.is_ref) {
                // ref/out: the WASM argument is an address; the extern gets
                // a slot loaded from it and the slot is stored back after.
                const vt = scalarOf(arg.type_name) orelse
                    return self.t.fail(error.Unsupported, "import '{s}': ref/out argument of type {s} is not supported", .{ imp.name, arg.type_name });
                const tmp = try self.tempOf(vt);
                try temps.append(a, .{ .pool = try self.valPool(vt), .sym = tmp });
                const addr = try self.operand(e);
                try self.push(.{ .ty = e.ty, .kind = .alias, .sym = addr });
                _ = try self.lowerInstr(switch (vt) {
                    .v128 => unreachable,
                    .exnref, .exnref_nonnull => unreachable,
                    .i32 => .{ .i32_load = .{ .@"align" = 0, .offset = 0 } },
                    .i64 => .{ .i64_load = .{ .@"align" = 0, .offset = 0 } },
                    .f32 => .{ .f32_load = .{ .@"align" = 0, .offset = 0 } },
                    .f64 => .{ .f64_load = .{ .@"align" = 0, .offset = 0 } },
                    .funcref, .externref => unreachable,
                });
                try self.store(try self.pop(), tmp);
                try write_backs.append(a, .{ .addr = addr, .tmp = tmp, .ty = vt });
                try ops.append(a, tmp);
                cur += 1;
            } else if (shape.marshal and std.mem.eql(u8, arg.type_name, "SystemString")) {
                const mem = try self.memory();
                const pool = try self.poolFor("SystemString");
                const s = try self.newTemp(pool);
                try temps.append(a, .{ .pool = pool, .sym = s });
                try self.a.call("SystemTextEncoding.__GetString__SystemByteArray_SystemInt32_SystemInt32__SystemString", &.{
                    try self.t.utf8Sym(), mem.sym, try self.indexOperand(e, self.t.memory64), try self.indexOperand(&in[cur + 1], self.t.memory64 and in[cur + 1].ty == .i64), s,
                });
                try ops.append(a, s);
                cur += 2;
            } else {
                try ops.append(a, try self.argument(imp, arg.type_name, e, &temps));
                cur += 1;
            }
        }
        // Hidden type arguments of generic methods are passed through.
        while (cur < w) : (cur += 1) try ops.append(a, try self.operand(&in[cur]));

        const name = try self.externName(imp.name);
        // Operand temporaries can be reused for the result, unless an
        // address among them is still needed for a write-back.
        const keep_inputs = write_backs.items.len != 0 or cells.items.len != 0;
        if (keep_inputs) {
            for (in) |e| if (e.owned) try self.crossesCall(e.sym);
            for (temps.items) |tmp| try self.crossesCall(tmp.sym);
        }
        if (!keep_inputs) for (in) |e| try self.release(e);
        const ret = sig.ret;
        if (!sig.returnsValue()) {
            if (ty.results.len != 0) return self.t.fail(error.Invalid, "import '{s}' returns nothing in Udon but a value in WASM", .{imp.name});
            try self.a.callWithOrigin(name, ops.items, .host_import);
        } else if (ty.results.len == 0) {
            // Udon always wants the result slot, even if WASM discards it.
            const pool = try self.poolFor(handleType(ret));
            const d = try self.newTemp(pool);
            try ops.append(a, d);
            try self.a.callWithOrigin(name, ops.items, .host_import);
            try self.freeTemp(pool, d);
        } else {
            const want = ty.results[0];
            if (scalarOf(ret)) |vt| {
                if (vt != want) return self.t.fail(error.Invalid, "import '{s}' returns {s}, which is not WASM {t}", .{ imp.name, ret, want });
                try self.push(try self.computeWithOrigin(vt, try self.valPool(vt), name, ops.items, .host_import));
            } else if (std.mem.eql(u8, ret, "SystemBoolean")) {
                var e = try self.computeWithOrigin(.i32, try self.poolFor("SystemBoolean"), name, ops.items, .host_import);
                e.kind = .cond;
                e.nonneg = true;
                try self.push(e);
            } else if (nodes.AbiType.of(ret) == .narrow) {
                const pool = try self.poolFor(ret);
                const raw = try self.newTemp(pool);
                try ops.append(a, raw);
                try self.a.callWithOrigin(name, ops.items, .host_import);
                try self.freeTemp(pool, raw);
                try self.result(.i32, try self.t.name("SystemConvert.__ToInt32__{s}__SystemInt32", .{ret}), &.{raw});
            } else if (std.mem.eql(u8, ret, "SystemUInt32") or std.mem.eql(u8, ret, "SystemUInt64")) {
                // Reinterpret the unsigned result's bits as the signed type.
                const wide = std.mem.eql(u8, ret, "SystemUInt64");
                const pool = try self.poolFor(ret);
                const raw = try self.newTemp(pool);
                const bytes_pool = try self.poolFor("SystemByteArray");
                const bytes = try self.newTemp(bytes_pool);
                try ops.append(a, raw);
                try self.a.callWithOrigin(name, ops.items, .host_import);
                try self.a.call(if (wide) "SystemBitConverter.__GetBytes__SystemUInt64__SystemByteArray" else "SystemBitConverter.__GetBytes__SystemUInt32__SystemByteArray", &.{ raw, bytes });
                try self.freeTemp(pool, raw);
                try self.freeTemp(bytes_pool, bytes);
                try self.result(if (wide) .i64 else .i32, if (wide) "SystemBitConverter.__ToInt64__SystemByteArray_SystemInt32__SystemInt64" else "SystemBitConverter.__ToInt32__SystemByteArray_SystemInt32__SystemInt32", &.{ bytes, try self.t.constI32(0) });
            } else {
                // References use Object slots. Legacy i32 handles keep the
                // concrete host type of their result temporary.
                if (want != .i32 and want != .externref) return self.t.fail(error.Invalid, "import '{s}' returns {s}; expected externref or an i32 handle", .{ imp.name, ret });
                try self.push(try self.computeWithOrigin(want, try self.poolFor(if (want == .externref) "SystemObject" else handleType(ret)), name, ops.items, .host_import));
            }
        }
        for (cells.items) |cell| try self.a.call("SystemArray.__SetValue__SystemObject_SystemInt32__SystemVoid", &.{ cell.array, cell.value, try self.t.constI32(0) });
        for (write_backs.items) |wb| {
            try self.push(.{ .ty = if (self.t.memory64) .i64 else .i32, .kind = .alias, .sym = wb.addr });
            try self.push(.{ .ty = wb.ty, .kind = .alias, .sym = wb.tmp });
            try self.storeMem(.{ .@"align" = 0, .offset = 0 }, wb.ty, tr.Translator.byteSize(wb.ty));
        }
        for (temps.items) |tmp| try self.freeTemp(tmp.pool, tmp.sym);
        if (keep_inputs) for (in) |e| try self.release(e);
    }

    /// Declared type for a slot that receives a value of Udon type `t`.
    fn handleType(t: []const u8) []const u8 {
        return if (nodes.isType(t)) t else "SystemObject";
    }

    /// Slot holding WASM operand `e` as the Udon type `type_name`.
    fn argument(self: *Lowerer, imp: *const wasm.module.Import, type_name: []const u8, e: *Entry, temps: anytype) Error!Sym {
        const a = self.t.arena();
        if (scalarOf(type_name)) |vt| {
            if (e.ty != vt) return self.t.fail(error.Invalid, "import '{s}': a {s} argument must be WASM {t}", .{ imp.name, type_name, vt });
            return self.operand(e);
        }
        if (e.ty == .externref and nodes.AbiType.of(type_name) == .handle) return self.operand(e);
        const wide = std.mem.eql(u8, type_name, "SystemUInt64");
        if (e.ty != (if (wide) ValType.i64 else ValType.i32))
            return self.t.fail(error.Invalid, "import '{s}': a {s} argument must be WASM {s}", .{ imp.name, type_name, if (wide) "i64" else "i32 (an opaque handle for object types)" });
        if (std.mem.eql(u8, type_name, "SystemBoolean")) return self.condBool(e, true);
        if (nodes.AbiType.of(type_name) == .narrow) {
            const pool = try self.poolFor(type_name);
            const d = try self.newTemp(pool);
            try temps.append(a, .{ .pool = pool, .sym = d });
            try self.a.call(try self.t.name("SystemConvert.__To{s}__SystemInt32__{s}", .{ type_name["System".len..], type_name }), &.{ try self.operand(e), d });
            return d;
        }
        if (wide or std.mem.eql(u8, type_name, "SystemUInt32")) {
            const bytes_pool = try self.poolFor("SystemByteArray");
            const bytes = try self.newTemp(bytes_pool);
            const pool = try self.poolFor(type_name);
            const d = try self.newTemp(pool);
            try temps.append(a, .{ .pool = bytes_pool, .sym = bytes });
            try temps.append(a, .{ .pool = pool, .sym = d });
            try self.a.call(if (wide) "SystemBitConverter.__GetBytes__SystemInt64__SystemByteArray" else "SystemBitConverter.__GetBytes__SystemInt32__SystemByteArray", &.{ try self.operand(e), bytes });
            try self.a.call(if (wide) "SystemBitConverter.__ToUInt64__SystemByteArray_SystemInt32__SystemUInt64" else "SystemBitConverter.__ToUInt32__SystemByteArray_SystemInt32__SystemUInt32", &.{ bytes, try self.t.constI32(0), d });
            return d;
        }
        return self.operand(e);
    }
};

// ----------------------------------------------------------------------
//  Instruction-sequence expansions
// ----------------------------------------------------------------------

/// WASM instructions that have no single Udon counterpart, written in terms
/// of instructions that do. One declaration per instruction tag; the
/// `inline else` in `lowerInstr` picks them by name, so a tag that is
/// handled nowhere fails to compile.
const snippets = struct {
    const I = Instruction;

    fn ifElse(comptime result: ValType, comptime then_body: []const I, comptime else_body: []const I) I {
        return .{ .if_ = .{ .bt = .{ .value = result }, .then_body = then_body, .else_body = else_body } };
    }

    fn sext32(comptime bits: i32) [4]I {
        return .{ .{ .i32_const = 32 - bits }, .i32_shl, .{ .i32_const = 32 - bits }, .i32_shr_s };
    }

    fn sext64(comptime bits: i64) [4]I {
        return .{ .{ .i64_const = 64 - bits }, .i64_shl, .{ .i64_const = 64 - bits }, .i64_shr_s };
    }

    pub const i32_extend8_s = sext32(8);
    pub const i32_extend16_s = sext32(16);
    pub const i64_extend8_s = sext64(8);
    pub const i64_extend16_s = sext64(16);
    pub const i64_extend32_s = sext64(32);

    /// floor(log2(x)) + 1023 for x in tmp_i0, 0 < x < 2^32 as unsigned: the
    /// exponent field of x converted to double.
    const exponent_of_s0 = [_]I{ .{ .local_get = tmp_i0 }, .i64_extend_i32_u, .f64_convert_i64_s, .i64_reinterpret_f64, .{ .i64_const = 52 }, .i64_shr_u, .i32_wrap_i64 };

    pub const i32_clz = [_]I{
        .{ .local_tee = tmp_i0 },
        .i32_eqz,
        ifElse(.i32, &.{.{ .i32_const = 32 }}, &([_]I{.{ .i32_const = 1054 }} ++ exponent_of_s0 ++ [_]I{.i32_sub})),
    };

    pub const i32_ctz = [_]I{
        .{ .local_tee = tmp_i0 },
        .i32_eqz,
        ifElse(.i32, &.{.{ .i32_const = 32 }}, &([_]I{
            // Isolate the lowest set bit, then take its exponent.
            .{ .local_get = tmp_i0 }, .{ .i32_const = 0 }, .{ .local_get = tmp_i0 }, .i32_sub, .i32_and, .{ .local_set = tmp_i0 },
        } ++ exponent_of_s0 ++ [_]I{ .{ .i32_const = 1023 }, .i32_sub })),
    };

    pub const i32_popcnt = [_]I{
        .{ .local_set = tmp_i0 },
        .{ .local_get = tmp_i0 },
        .{ .local_get = tmp_i0 },
        .{ .i32_const = 1 },
        .i32_shr_u,
        .{ .i32_const = 0x55555555 },
        .i32_and,
        .i32_sub,
        .{ .local_set = tmp_i0 },
        .{ .local_get = tmp_i0 },
        .{ .i32_const = 0x33333333 },
        .i32_and,
        .{ .local_get = tmp_i0 },
        .{ .i32_const = 2 },
        .i32_shr_u,
        .{ .i32_const = 0x33333333 },
        .i32_and,
        .i32_add,
        .{ .local_set = tmp_i0 },
        .{ .local_get = tmp_i0 },
        .{ .local_get = tmp_i0 },
        .{ .i32_const = 4 },
        .i32_shr_u,
        .i32_add,
        .{ .i32_const = 0x0F0F0F0F },
        .i32_and,
        .{ .i32_const = 0x01010101 },
        .i32_mul,
        .{ .i32_const = 24 },
        .i32_shr_u,
    };

    const high_half = [_]I{ .{ .local_get = tmp_l0 }, .{ .i64_const = 32 }, .i64_shr_u, .i32_wrap_i64 };
    const low_half = [_]I{ .{ .local_get = tmp_l0 }, .i32_wrap_i64 };

    pub const i64_clz = [_]I{.{ .local_set = tmp_l0 }} ++ high_half ++ [_]I{
        .{ .local_tee = tmp_i1 },
        ifElse(.i32, &([_]I{.{ .local_get = tmp_i1 }} ++ i32_clz), &(low_half ++ i32_clz ++ [_]I{ .{ .i32_const = 32 }, .i32_add })),
        .i64_extend_i32_u,
    };

    pub const i64_ctz = [_]I{.{ .local_set = tmp_l0 }} ++ low_half ++ [_]I{
        .{ .local_tee = tmp_i1 },
        ifElse(.i32, &([_]I{.{ .local_get = tmp_i1 }} ++ i32_ctz), &(high_half ++ i32_ctz ++ [_]I{ .{ .i32_const = 32 }, .i32_add })),
        .i64_extend_i32_u,
    };

    pub const i64_popcnt = [_]I{.{ .local_set = tmp_l0 }} ++ low_half ++ i32_popcnt ++ high_half ++ i32_popcnt ++ [_]I{ .i32_add, .i64_extend_i32_u };

    /// Unsigned 64-bit quotient of tmp_l0 / tmp_l1 using signed operations.
    const udiv64 = [_]I{
        .{ .local_get = tmp_l1 },
        .{ .i64_const = 0 },
        .i64_lt_s,
        // Divisor ≥ 2^63: the quotient is 1 if a ≥ b (unsigned), else 0.
        ifElse(.i64, &.{ .{ .local_get = tmp_l0 }, .{ .local_get = tmp_l1 }, .i64_ge_u, .i64_extend_i32_u }, &.{
            .{ .local_get = tmp_l0 },
            .{ .i64_const = 0 },
            .i64_ge_s,
            ifElse(.i64, &.{ .{ .local_get = tmp_l0 }, .{ .local_get = tmp_l1 }, .i64_div_s }, &.{
                // Dividend ≥ 2^63: divide half of it, double, then correct
                // by at most one.
                .{ .local_get = tmp_l0 }, .{ .i64_const = 1 },      .i64_shr_u,               .{ .local_get = tmp_l1 }, .i64_div_s,
                .{ .i64_const = 1 },      .i64_shl,                 .{ .local_set = tmp_l2 }, .{ .local_get = tmp_l2 }, .{ .local_get = tmp_l0 },
                .{ .local_get = tmp_l2 }, .{ .local_get = tmp_l1 }, .i64_mul,                 .i64_sub,                 .{ .local_get = tmp_l1 },
                .i64_ge_u,                .i64_extend_i32_u,        .i64_add,
            }),
        }),
    };

    pub const i64_div_u = [_]I{ .{ .local_set = tmp_l1 }, .{ .local_set = tmp_l0 } } ++ udiv64;
    pub const i64_rem_u = i64_div_u ++ [_]I{ .{ .local_set = tmp_l2 }, .{ .local_get = tmp_l0 }, .{ .local_get = tmp_l2 }, .{ .local_get = tmp_l1 }, .i64_mul, .i64_sub };

    pub const f32_trunc = [_]I{ .f64_promote_f32, .f64_trunc, .f32_demote_f64 };

    pub const f32_copysign = [_]I{
        .i32_reinterpret_f32, .{ .i32_const = std.math.minInt(i32) }, .i32_and, .{ .local_set = tmp_i0 },
        .i32_reinterpret_f32, .{ .i32_const = std.math.maxInt(i32) }, .i32_and, .{ .local_get = tmp_i0 },
        .i32_or,              .f32_reinterpret_i32,
    };

    pub const f64_copysign = [_]I{
        .i64_reinterpret_f64, .{ .i64_const = std.math.minInt(i64) }, .i64_and, .{ .local_set = tmp_l0 },
        .i64_reinterpret_f64, .{ .i64_const = std.math.maxInt(i64) }, .i64_and, .{ .local_get = tmp_l0 },
        .i64_or,              .f64_reinterpret_i64,
    };

    // ---- float → integer ----

    pub const i32_trunc_f32_s = [_]I{ .f64_promote_f32, .i32_trunc_f64_s };
    pub const i64_trunc_f32_s = [_]I{ .f64_promote_f32, .i64_trunc_f64_s };
    /// In range, the unsigned result is the low half of the signed 64-bit one.
    pub const i32_trunc_f64_u = [_]I{ .i64_trunc_f64_s, .i32_wrap_i64 };
    pub const i32_trunc_f32_u = [_]I{ .f64_promote_f32, .i64_trunc_f64_s, .i32_wrap_i64 };
    const two63 = 9223372036854775808.0;
    pub const i64_trunc_f64_u = [_]I{
        .{ .local_tee = tmp_d0 },
        .{ .f64_const = two63 },
        .f64_lt,
        ifElse(.i64, &.{ .{ .local_get = tmp_d0 }, .i64_trunc_f64_s }, &.{
            .{ .local_get = tmp_d0 }, .{ .f64_const = two63 }, .f64_sub, .i64_trunc_f64_s, .{ .i64_const = std.math.minInt(i64) }, .i64_xor,
        }),
    };
    pub const i64_trunc_f32_u = [_]I{.f64_promote_f32} ++ i64_trunc_f64_u;

    /// Saturating truncation of the f64 in tmp_d0: NaN → 0, out of range →
    /// the nearest bound, otherwise `conv`.
    fn sat(comptime result: ValType, comptime lo: f64, comptime lo_val: I, comptime hi: f64, comptime hi_val: I, comptime n: usize, comptime conv: [n]I) [4]I {
        return .{
            .{ .local_tee = tmp_d0 },
            .{ .local_get = tmp_d0 },
            .f64_ne,
            ifElse(result, &.{if (result == .i32) I{ .i32_const = 0 } else I{ .i64_const = 0 }}, &.{
                .{ .local_get = tmp_d0 },
                .{ .f64_const = lo },
                .f64_le,
                ifElse(result, &.{lo_val}, &.{
                    .{ .local_get = tmp_d0 },
                    .{ .f64_const = hi },
                    .f64_ge,
                    ifElse(result, &.{hi_val}, &([_]I{.{ .local_get = tmp_d0 }} ++ conv)),
                }),
            }),
        };
    }

    pub const i32_trunc_sat_f64_s = sat(.i32, -2147483648.0, .{ .i32_const = std.math.minInt(i32) }, 2147483647.0, .{ .i32_const = std.math.maxInt(i32) }, 1, .{.i32_trunc_f64_s});
    pub const i32_trunc_sat_f64_u = sat(.i32, 0.0, .{ .i32_const = 0 }, 4294967295.0, .{ .i32_const = -1 }, i32_trunc_f64_u.len, i32_trunc_f64_u);
    pub const i64_trunc_sat_f64_s = sat(.i64, -two63, .{ .i64_const = std.math.minInt(i64) }, two63, .{ .i64_const = std.math.maxInt(i64) }, 1, .{.i64_trunc_f64_s});
    pub const i64_trunc_sat_f64_u = sat(.i64, 0.0, .{ .i64_const = 0 }, 2.0 * two63, .{ .i64_const = -1 }, i64_trunc_f64_u.len, i64_trunc_f64_u);
    pub const i32_trunc_sat_f32_s = [_]I{.f64_promote_f32} ++ i32_trunc_sat_f64_s;
    pub const i32_trunc_sat_f32_u = [_]I{.f64_promote_f32} ++ i32_trunc_sat_f64_u;
    pub const i64_trunc_sat_f32_s = [_]I{.f64_promote_f32} ++ i64_trunc_sat_f64_s;
    pub const i64_trunc_sat_f32_u = [_]I{.f64_promote_f32} ++ i64_trunc_sat_f64_u;

    // ---- unsigned integer → float ----

    pub const f32_convert_i32_u = [_]I{ .i64_extend_i32_u, .f32_convert_i64_s };
    pub const f64_convert_i32_u = [_]I{ .i64_extend_i32_u, .f64_convert_i64_s };

    /// Values ≥ 2^63 are halved (keeping the lost bit sticky so rounding is
    /// unchanged), converted, and doubled.
    fn convertU64(comptime result: ValType, comptime conv: I, comptime two: I, comptime mul: I) [4]I {
        return .{
            .{ .local_tee = tmp_l0 },
            .{ .i64_const = 0 },
            .i64_ge_s,
            ifElse(result, &.{ .{ .local_get = tmp_l0 }, conv }, &.{
                .{ .local_get = tmp_l0 }, .{ .i64_const = 1 }, .i64_shr_u, .{ .local_get = tmp_l0 }, .{ .i64_const = 1 }, .i64_and, .i64_or, conv, two, mul,
            }),
        };
    }

    pub const f32_convert_i64_u = convertU64(.f32, .f32_convert_i64_s, .{ .f32_const = 2 }, .f32_mul);
    pub const f64_convert_i64_u = convertU64(.f64, .f64_convert_i64_s, .{ .f64_const = 2 }, .f64_mul);
};
