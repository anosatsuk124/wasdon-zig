//! Instruction union and decoder.
//!
//! The `Instruction` union below has one variant per entry in
//! `opcode.spec`. A `comptime` check at module load enforces that invariant,
//! so if the spec table grows or is renamed, this file fails to compile until
//! both halves are realigned.
//!
//! Decoder dispatch is driven directly off `opcode.spec` via `inline for`,
//! keeping the per-opcode logic centralised in the immediate-kind switch.

const std = @import("std");
const errors = @import("errors.zig");
const Reader = @import("reader.zig").Reader;
const leb128 = @import("leb128.zig");
const types = @import("types.zig");
const opcode = @import("opcode.zig");

pub const MemArg = struct {
    @"align": u32,
    offset: u64,
    /// A scalar access introduced by the single-thread atomic rewrite.
    /// Its effective address must be naturally aligned.
    atomic: bool = false,
};

pub const BrTable = struct {
    labels: []const u32,
    default: u32,
};

pub const Block = struct {
    bt: types.BlockType,
    body: []const Instruction,
};

pub const If = struct {
    bt: types.BlockType,
    then_body: []const Instruction,
    else_body: ?[]const Instruction,
};

pub const Catch = struct {
    /// null denotes catch_all.
    tag: ?u32 = null,
    with_ref: bool = false,
    target: union(enum) { body: []const Instruction, label: u32 },
};

pub const Try = struct {
    bt: types.BlockType,
    body: []const Instruction,
    catches: []const Catch = &.{},
    delegate: ?u32 = null,
};

/// One variant per entry of `opcode.spec`; keep the two in lockstep.
pub const IndirectCall = struct { type_index: u32, table: u32 = 0 };

pub const Instruction = union(enum) {
    // control
    unreachable_,
    nop,
    block: Block,
    loop: Block,
    if_: If,
    try_: Try,
    try_table: Try,
    throw_: u32,
    rethrow: u32,
    throw_ref,
    br: u32,
    br_if: u32,
    br_table: BrTable,
    return_,
    call: u32,
    return_call: u32,
    return_call_indirect: IndirectCall,
    call_indirect: IndirectCall,
    ref_null: types.RefType,
    ref_is_null,
    ref_func: u32,
    table_get: u32,
    table_set: u32,
    table_init: struct { elem: u32, table: u32 },
    elem_drop: u32,
    table_copy: struct { dst: u32, src: u32 },
    table_grow: u32,
    table_size: u32,
    table_fill: u32,
    select_t: []const types.ValType,

    // parametric
    drop,
    select,

    // variable
    local_get: u32,
    local_set: u32,
    local_tee: u32,
    global_get: u32,
    global_set: u32,

    // memory loads / stores
    i32_load: MemArg,
    i64_load: MemArg,
    f32_load: MemArg,
    f64_load: MemArg,
    i32_load8_s: MemArg,
    i32_load8_u: MemArg,
    i32_load16_s: MemArg,
    i32_load16_u: MemArg,
    i64_load8_s: MemArg,
    i64_load8_u: MemArg,
    i64_load16_s: MemArg,
    i64_load16_u: MemArg,
    i64_load32_s: MemArg,
    i64_load32_u: MemArg,
    i32_store: MemArg,
    i64_store: MemArg,
    f32_store: MemArg,
    f64_store: MemArg,
    i32_store8: MemArg,
    i32_store16: MemArg,
    i64_store8: MemArg,
    i64_store16: MemArg,
    i64_store32: MemArg,
    memory_size,
    memory_grow,

    // numeric constants
    i32_const: i32,
    i64_const: i64,
    f32_const: f32,
    f64_const: f64,

    // i32 tests / comparisons
    i32_eqz,
    i32_eq,
    i32_ne,
    i32_lt_s,
    i32_lt_u,
    i32_gt_s,
    i32_gt_u,
    i32_le_s,
    i32_le_u,
    i32_ge_s,
    i32_ge_u,

    // i64 tests / comparisons
    i64_eqz,
    i64_eq,
    i64_ne,
    i64_lt_s,
    i64_lt_u,
    i64_gt_s,
    i64_gt_u,
    i64_le_s,
    i64_le_u,
    i64_ge_s,
    i64_ge_u,

    // f32 comparisons
    f32_eq,
    f32_ne,
    f32_lt,
    f32_gt,
    f32_le,
    f32_ge,

    // f64 comparisons
    f64_eq,
    f64_ne,
    f64_lt,
    f64_gt,
    f64_le,
    f64_ge,

    // i32 unary / binary
    i32_clz,
    i32_ctz,
    i32_popcnt,
    i32_add,
    i32_sub,
    i32_mul,
    i32_div_s,
    i32_div_u,
    i32_rem_s,
    i32_rem_u,
    i32_and,
    i32_or,
    i32_xor,
    i32_shl,
    i32_shr_s,
    i32_shr_u,
    i32_rotl,
    i32_rotr,

    // i64 unary / binary
    i64_clz,
    i64_ctz,
    i64_popcnt,
    i64_add,
    i64_sub,
    i64_mul,
    i64_div_s,
    i64_div_u,
    i64_rem_s,
    i64_rem_u,
    i64_and,
    i64_or,
    i64_xor,
    i64_shl,
    i64_shr_s,
    i64_shr_u,
    i64_rotl,
    i64_rotr,

    // f32 unary / binary
    f32_abs,
    f32_neg,
    f32_ceil,
    f32_floor,
    f32_trunc,
    f32_nearest,
    f32_sqrt,
    f32_add,
    f32_sub,
    f32_mul,
    f32_div,
    f32_min,
    f32_max,
    f32_copysign,

    // f64 unary / binary
    f64_abs,
    f64_neg,
    f64_ceil,
    f64_floor,
    f64_trunc,
    f64_nearest,
    f64_sqrt,
    f64_add,
    f64_sub,
    f64_mul,
    f64_div,
    f64_min,
    f64_max,
    f64_copysign,

    // conversion / reinterpretation
    i32_wrap_i64,
    i32_trunc_f32_s,
    i32_trunc_f32_u,
    i32_trunc_f64_s,
    i32_trunc_f64_u,
    i64_extend_i32_s,
    i64_extend_i32_u,
    i64_trunc_f32_s,
    i64_trunc_f32_u,
    i64_trunc_f64_s,
    i64_trunc_f64_u,
    f32_convert_i32_s,
    f32_convert_i32_u,
    f32_convert_i64_s,
    f32_convert_i64_u,
    f32_demote_f64,
    f64_convert_i32_s,
    f64_convert_i32_u,
    f64_convert_i64_s,
    f64_convert_i64_u,
    f64_promote_f32,
    i32_reinterpret_f32,
    i64_reinterpret_f64,
    f32_reinterpret_i32,
    f64_reinterpret_i64,

    // sign-extension operators
    i32_extend8_s,
    i32_extend16_s,
    i64_extend8_s,
    i64_extend16_s,
    i64_extend32_s,

    // non-trapping float-to-int conversions
    i32_trunc_sat_f32_s,
    i32_trunc_sat_f32_u,
    i32_trunc_sat_f64_s,
    i32_trunc_sat_f64_u,
    i64_trunc_sat_f32_s,
    i64_trunc_sat_f32_u,
    i64_trunc_sat_f64_s,
    i64_trunc_sat_f64_u,

    // bulk memory
    /// Operand is the data segment index.
    memory_init: u32,
    data_drop: u32,
    memory_copy,
    memory_fill,

    /// Any instruction of the threads proposal (prefix 0xFE). The
    /// translator rewrites these before function-body lowering.
    atomic: Atomic,
    simd: Simd,
    /// Translator-internal: consume low and high i64 words and form a v128.
    pack_words,
};

pub const Simd = struct {
    op: opcode.SimdOp,
    memarg: MemArg = .{ .@"align" = 0, .offset = 0 },
    lane: u8 = 0,
    bytes: [16]u8 = @splat(0),

    pub fn hasMemArg(s: Simd) bool {
        return switch (@intFromEnum(s.op)) {
            0...11, 84...93 => true,
            else => false,
        };
    }

    pub fn laneCount(s: Simd) u8 {
        return switch (@intFromEnum(s.op)) {
            21...23, 84, 88 => 16,
            24...26, 85, 89 => 8,
            27...28, 31...32, 86, 90 => 4,
            29...30, 33...34, 87, 91 => 2,
            else => 0,
        };
    }
};

fn readSimd(r: *Reader) errors.ParseError!Simd {
    const sub = try leb128.readULEB128(u32, r);
    const op = std.enums.fromInt(opcode.SimdOp, sub) orelse return error.UnknownOpcode;
    var s: Simd = .{ .op = op };
    if (s.hasMemArg()) s.memarg = try readMemArg(r);
    if (s.laneCount() > 0) {
        s.lane = try r.readByte();
        if (s.lane >= s.laneCount()) return error.InvalidSimdLane;
    }
    if (op == .v128_const or op == .i8x16_shuffle) {
        @memcpy(&s.bytes, try r.readBytes(16));
        if (op == .i8x16_shuffle) for (s.bytes) |lane| {
            if (lane >= 32) return error.InvalidSimdLane;
        };
    }
    return s;
}

pub const Atomic = struct {
    /// Sub-opcode after the 0xFE prefix.
    op: u32,
    memarg: MemArg = .{ .@"align" = 0, .offset = 0 },

    pub const Kind = enum { notify, wait, fence, load, store, rmw, cmpxchg };

    pub fn kind(self: Atomic) ?Kind {
        return switch (self.op) {
            0x00 => .notify,
            0x01, 0x02 => .wait,
            0x03 => .fence,
            0x10...0x16 => .load,
            0x17...0x1D => .store,
            0x1E...0x47 => .rmw,
            0x48...0x4E => .cmpxchg,
            else => null,
        };
    }
};

// Compile-time invariant: every opcode in `spec` has a matching union tag,
// and the union has exactly the same number of fields as `spec` has entries.
comptime {
    @setEvalBranchQuota(100_000);
    const union_fields = @typeInfo(Instruction).@"union".fields;
    // The vector and atomic prefixes and the internal pack have their own tags.
    if (union_fields.len != opcode.spec.len + 3) {
        @compileError("Instruction union field count does not match opcode.spec length");
    }
    for (opcode.spec) |s| {
        var found = false;
        for (union_fields) |f| {
            if (std.mem.eql(u8, f.name, s.tag)) {
                found = true;
                break;
            }
        }
        if (!found) {
            @compileError("opcode.spec tag missing from Instruction union: " ++ s.tag);
        }
    }
}

// ----------------------------------------------------------------------
//  Walking a body
// ----------------------------------------------------------------------
//
// Walk the leaves of the instruction tree, including protected bodies and
// legacy catch bodies. Modern catch clauses hold label indices.

/// Call `visit` for every instruction of `body`.
pub fn forEach(body: []const Instruction, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Instruction) void) void {
    for (body) |ins| switch (ins) {
        .block, .loop => |b| forEach(b.body, ctx, visit),
        .if_ => |b| {
            forEach(b.then_body, ctx, visit);
            if (b.else_body) |e| forEach(e, ctx, visit);
        },
        .try_, .try_table => |b| {
            forEach(b.body, ctx, visit);
            for (b.catches) |c| if (c.target == .body) forEach(c.target.body, ctx, visit);
        },
        else => visit(ctx, ins),
    };
}

/// True if `found` holds for some instruction of `body`.
pub fn any(body: []const Instruction, ctx: anytype, comptime found: fn (@TypeOf(ctx), Instruction) bool) bool {
    for (body) |ins| switch (ins) {
        .block, .loop => |b| if (any(b.body, ctx, found)) return true,
        .if_ => |b| if (any(b.then_body, ctx, found) or (b.else_body != null and any(b.else_body.?, ctx, found))) return true,
        .try_, .try_table => |b| {
            if (any(b.body, ctx, found)) return true;
            for (b.catches) |c| if (c.target == .body and any(c.target.body, ctx, found)) return true;
        },
        else => if (found(ctx, ins)) return true,
    };
    return false;
}

/// A copy of `body` in which every instruction has been replaced by what
/// `replace` appended for it.
pub fn rewrite(
    arena: std.mem.Allocator,
    body: []const Instruction,
    ctx: anytype,
    comptime replace: fn (@TypeOf(ctx), Instruction, *std.ArrayList(Instruction), std.mem.Allocator) error{OutOfMemory}!void,
) error{OutOfMemory}![]const Instruction {
    return rewriteWithLoopPrefix(arena, body, ctx, replace, null);
}

/// Also insert an instruction at the entry of each loop, including when
/// reached from a backedge. Inserted instructions are not rewritten.
pub fn rewriteWithLoopPrefix(
    arena: std.mem.Allocator,
    body: []const Instruction,
    ctx: anytype,
    comptime replace: fn (@TypeOf(ctx), Instruction, *std.ArrayList(Instruction), std.mem.Allocator) error{OutOfMemory}!void,
    loop_prefix: ?Instruction,
) error{OutOfMemory}![]const Instruction {
    var out: std.ArrayList(Instruction) = try .initCapacity(arena, body.len);
    for (body) |ins| switch (ins) {
        .block => |b| try out.append(arena, .{ .block = .{ .bt = b.bt, .body = try rewriteWithLoopPrefix(arena, b.body, ctx, replace, loop_prefix) } }),
        .loop => |b| {
            var inner = try rewriteWithLoopPrefix(arena, b.body, ctx, replace, loop_prefix);
            if (loop_prefix) |prefix| inner = try std.mem.concat(arena, Instruction, &.{ &.{prefix}, inner });
            try out.append(arena, .{ .loop = .{ .bt = b.bt, .body = inner } });
        },
        .if_ => |b| try out.append(arena, .{ .if_ = .{
            .bt = b.bt,
            .then_body = try rewriteWithLoopPrefix(arena, b.then_body, ctx, replace, loop_prefix),
            .else_body = if (b.else_body) |e| try rewriteWithLoopPrefix(arena, e, ctx, replace, loop_prefix) else null,
        } }),
        inline .try_, .try_table => |b, tag| {
            const catches = try arena.dupe(Catch, b.catches);
            for (catches) |*c| if (c.target == .body) {
                c.target.body = try rewriteWithLoopPrefix(arena, c.target.body, ctx, replace, loop_prefix);
            };
            try out.append(arena, @unionInit(Instruction, @tagName(tag), Try{
                .bt = b.bt,
                .body = try rewriteWithLoopPrefix(arena, b.body, ctx, replace, loop_prefix),
                .catches = catches,
                .delegate = b.delegate,
            }));
        },
        else => try replace(ctx, ins, &out, arena),
    };
    return out.items;
}

/// Retarget direct calls while preserving first-class function identities.
pub fn mapCalls(arena: std.mem.Allocator, body: []const Instruction, ctx: anytype, comptime target: fn (@TypeOf(ctx), u32) u32) error{OutOfMemory}![]const Instruction {
    return mapFunctionIndices(arena, body, ctx, false, target);
}

/// When linking changes the function index space, remap ref.func as well.
pub fn mapFunctionIndices(arena: std.mem.Allocator, body: []const Instruction, ctx: anytype, comptime include_references: bool, comptime target: fn (@TypeOf(ctx), u32) u32) error{OutOfMemory}![]const Instruction {
    return rewrite(arena, body, ctx, struct {
        fn replace(c: @TypeOf(ctx), ins: Instruction, out: *std.ArrayList(Instruction), a: std.mem.Allocator) error{OutOfMemory}!void {
            try out.append(a, switch (ins) {
                .call => |f| .{ .call = target(c, f) },
                .return_call => |f| .{ .return_call = target(c, f) },
                .ref_func => |f| if (include_references) .{ .ref_func = target(c, f) } else ins,
                else => ins,
            });
        }
    }.replace);
}

fn readMemArg(r: *Reader) errors.ParseError!MemArg {
    const a = try leb128.readULEB128(u32, r);
    const o = try leb128.readULEB128(u64, r);
    return .{ .@"align" = a, .offset = o };
}

/// Deepest block/loop/if nesting the decoder accepts.
pub const max_nesting = 1024;

fn readBrTable(allocator: std.mem.Allocator, r: *Reader) errors.ParseError!BrTable {
    const n = try leb128.readULEB128(u32, r);
    if (n > r.remaining()) return error.UnexpectedEof;
    const labels = try allocator.alloc(u32, n);
    errdefer allocator.free(labels);
    for (labels) |*l| l.* = try leb128.readULEB128(u32, r);
    const default = try leb128.readULEB128(u32, r);
    return .{ .labels = labels, .default = default };
}

/// Decode a single instruction. For structured control instructions this
/// recursively decodes the nested body until the matching `end` (0x0B), or
/// until `else` (0x05) for the `if`-then branch.
pub fn decodeInstruction(allocator: std.mem.Allocator, r: *Reader) errors.ParseError!Instruction {
    return decodeAtDepth(allocator, r, 0);
}

fn decodeAtDepth(allocator: std.mem.Allocator, r: *Reader, depth: usize) errors.ParseError!Instruction {
    const op = try r.readByte();

    // 0x05 (else) and 0x0B (end) are terminators; they must never appear as
    // standalone instructions at this layer.
    if (op == 0x0B) return error.UnexpectedEndOpcode;
    if (op == 0x05) return error.UnexpectedElseOpcode;

    if (op == opcode.prefix_fd) return .{ .simd = try readSimd(r) };

    if (op == opcode.prefix_fe) {
        const atomic: Atomic = .{ .op = try leb128.readULEB128(u32, r) };
        const kind = atomic.kind() orelse return error.UnknownOpcode;
        if (kind == .fence) {
            if (try r.readByte() != 0x00) return error.MalformedReserved;
            return .{ .atomic = atomic };
        }
        return .{ .atomic = .{ .op = atomic.op, .memarg = try readMemArg(r) } };
    }

    const ext: u32 = if (op == opcode.prefix_fc) try leb128.readULEB128(u32, r) else 0;

    inline for (opcode.spec) |s| {
        if (s.opcode == op and s.ext == ext) {
            switch (s.imm) {
                .none => return @unionInit(Instruction, s.tag, {}),
                .try_, .try_table => return @unionInit(Instruction, s.tag, try decodeTry(allocator, r, depth + 1, s.imm == .try_table)),
                .tagidx, .labelidx, .funcidx, .localidx, .globalidx, .tableidx, .elemidx => {
                    const idx = try leb128.readULEB128(u32, r);
                    return @unionInit(Instruction, s.tag, idx);
                },
                .type_table => {
                    const tidx = try leb128.readULEB128(u32, r);
                    return @unionInit(Instruction, s.tag, .{ .type_index = tidx, .table = try leb128.readULEB128(u32, r) });
                },
                .elem_table => return .{ .table_init = .{ .elem = try leb128.readULEB128(u32, r), .table = try leb128.readULEB128(u32, r) } },
                .two_tables => return .{ .table_copy = .{ .dst = try leb128.readULEB128(u32, r), .src = try leb128.readULEB128(u32, r) } },
                .ref_type => return .{ .ref_null = try types.decodeRefType(r) },
                .value_types => return .{ .select_t = try types.decodeResultType(allocator, r) },
                .br_table => {
                    const bt = try readBrTable(allocator, r);
                    return @unionInit(Instruction, s.tag, bt);
                },
                .memarg => {
                    const m = try readMemArg(r);
                    return @unionInit(Instruction, s.tag, m);
                },
                .memory_op => {
                    const reserved = try r.readByte();
                    if (reserved != 0x00) return error.MalformedReserved;
                    return @unionInit(Instruction, s.tag, {});
                },
                .two_reserved => {
                    if (try r.readByte() != 0x00 or try r.readByte() != 0x00) return error.MalformedReserved;
                    return @unionInit(Instruction, s.tag, {});
                },
                .dataidx => {
                    const idx = try leb128.readULEB128(u32, r);
                    return @unionInit(Instruction, s.tag, idx);
                },
                .dataidx_reserved => {
                    const idx = try leb128.readULEB128(u32, r);
                    if (try r.readByte() != 0x00) return error.MalformedReserved;
                    return @unionInit(Instruction, s.tag, idx);
                },
                .i32_imm => {
                    const v = try leb128.readSLEB128(i32, r);
                    return @unionInit(Instruction, s.tag, v);
                },
                .i64_imm => {
                    const v = try leb128.readSLEB128(i64, r);
                    return @unionInit(Instruction, s.tag, v);
                },
                .f32_imm => {
                    const bytes = try r.readBytes(4);
                    const bits = std.mem.readInt(u32, bytes[0..4], .little);
                    const v: f32 = @bitCast(bits);
                    return @unionInit(Instruction, s.tag, v);
                },
                .f64_imm => {
                    const bytes = try r.readBytes(8);
                    const bits = std.mem.readInt(u64, bytes[0..8], .little);
                    const v: f64 = @bitCast(bits);
                    return @unionInit(Instruction, s.tag, v);
                },
                .block => {
                    const bt = try types.decodeBlockType(r);
                    const body = try decodeInstrSequenceUntil(allocator, r, .end_only, depth + 1);
                    return @unionInit(Instruction, s.tag, Block{ .bt = bt, .body = body.instrs });
                },
                .loop => {
                    const bt = try types.decodeBlockType(r);
                    const body = try decodeInstrSequenceUntil(allocator, r, .end_only, depth + 1);
                    return @unionInit(Instruction, s.tag, Block{ .bt = bt, .body = body.instrs });
                },
                .if_ => {
                    const bt = try types.decodeBlockType(r);
                    const then_seq = try decodeInstrSequenceUntil(allocator, r, .end_or_else, depth + 1);
                    var else_body: ?[]const Instruction = null;
                    if (then_seq.terminator == .else_) {
                        const else_seq = try decodeInstrSequenceUntil(allocator, r, .end_only, depth + 1);
                        else_body = else_seq.instrs;
                    }
                    return @unionInit(Instruction, s.tag, If{
                        .bt = bt,
                        .then_body = then_seq.instrs,
                        .else_body = else_body,
                    });
                },
            }
        }
    }
    return error.UnknownOpcode;
}

fn decodeTry(a: std.mem.Allocator, r: *Reader, depth: usize, table: bool) errors.ParseError!Try {
    const bt = try types.decodeBlockType(r);
    if (table) {
        const n = try leb128.readULEB128(u32, r);
        if (n > r.remaining() / 2) return error.UnexpectedEof;
        const catches = try a.alloc(Catch, n);
        errdefer a.free(catches);
        for (catches) |*c| {
            const kind = try r.readByte();
            if (kind > 3) return error.InvalidCatchClause;
            c.* = .{
                .tag = if (kind < 2) try leb128.readULEB128(u32, r) else null,
                .with_ref = kind & 1 != 0,
                .target = .{ .label = try leb128.readULEB128(u32, r) },
            };
        }
        const body = try decodeInstrSequenceUntil(a, r, .end_only, depth);
        return .{ .bt = bt, .body = body.instrs, .catches = catches };
    }
    const body = try decodeInstrSequenceUntil(a, r, .legacy_try, depth);
    if (body.terminator == .delegate) return .{ .bt = bt, .body = body.instrs, .delegate = try leb128.readULEB128(u32, r) };
    var term = body.terminator;
    var catches: std.ArrayList(Catch) = .empty;
    defer catches.deinit(a);
    while (term != .end) {
        const tag = switch (term) {
            .catch_ => try leb128.readULEB128(u32, r),
            .catch_all => null,
            else => return error.InvalidCatchClause,
        };
        const handler = try decodeInstrSequenceUntil(a, r, if (tag == null) .end_only else .legacy_try, depth);
        try catches.append(a, .{ .tag = tag, .target = .{ .body = handler.instrs } });
        term = handler.terminator;
    }
    return .{ .bt = bt, .body = body.instrs, .catches = try catches.toOwnedSlice(a) };
}

const SequenceTerminator = enum { end_only, end_or_else, legacy_try };
const ActualTerminator = enum { end, else_, catch_, catch_all, delegate };
const DecodedSequence = struct {
    instrs: []const Instruction,
    terminator: ActualTerminator,
};

fn decodeInstrSequenceUntil(
    allocator: std.mem.Allocator,
    r: *Reader,
    allowed: SequenceTerminator,
    depth: usize,
) errors.ParseError!DecodedSequence {
    // Real modules nest deeply (the Linux kernel: 226 blocks); the limit only
    // keeps hostile input from exhausting the decoder's native stack.
    if (depth > max_nesting) return error.NestingTooDeep;
    var list: std.ArrayList(Instruction) = .empty;
    errdefer list.deinit(allocator);

    while (true) {
        const op = try r.peekByte();
        if (op == 0x07 or op == 0x18 or op == 0x19) {
            if (allowed != .legacy_try) return error.InvalidCatchClause;
            _ = try r.readByte();
            return .{ .instrs = try list.toOwnedSlice(allocator), .terminator = switch (op) {
                0x07 => .catch_,
                0x18 => .delegate,
                else => .catch_all,
            } };
        }
        if (op == 0x0B) {
            _ = try r.readByte();
            return .{ .instrs = try list.toOwnedSlice(allocator), .terminator = .end };
        }
        if (op == 0x05) {
            if (allowed != .end_or_else) return error.UnexpectedElseOpcode;
            _ = try r.readByte();
            return .{ .instrs = try list.toOwnedSlice(allocator), .terminator = .else_ };
        }
        const inst = try decodeAtDepth(allocator, r, depth);
        try list.append(allocator, inst);
    }
}

/// Decode an `expr` — an instruction sequence terminated by `end` (0x0B).
pub fn decodeExpr(allocator: std.mem.Allocator, r: *Reader) errors.ParseError![]const Instruction {
    const seq = try decodeInstrSequenceUntil(allocator, r, .end_only, 0);
    return seq.instrs;
}

// ---------------- tests ----------------

fn mk(bytes: []const u8) Reader {
    return Reader.init(bytes);
}

test "Instruction union matches opcode.spec length" {
    const union_fields = @typeInfo(Instruction).@"union".fields;
    // Two prefix tags and the internal two-word packing instruction.
    try std.testing.expectEqual(opcode.spec.len + 3, union_fields.len);
}

test "atomic instructions decode with their memarg; fence has none" {
    var load = mk(&[_]u8{ 0xFE, 0x10, 0x02, 0x08 });
    const a = (try decodeInstruction(std.testing.allocator, &load)).atomic;
    try std.testing.expectEqual(Atomic.Kind.load, a.kind().?);
    try std.testing.expectEqual(@as(u32, 8), a.memarg.offset);
    var fence = mk(&[_]u8{ 0xFE, 0x03, 0x00 });
    try std.testing.expectEqual(Atomic.Kind.fence, (try decodeInstruction(std.testing.allocator, &fence)).atomic.kind().?);
    var cmpxchg = mk(&[_]u8{ 0xFE, 0x48, 0x02, 0x00 });
    try std.testing.expectEqual(Atomic.Kind.cmpxchg, (try decodeInstruction(std.testing.allocator, &cmpxchg)).atomic.kind().?);
    var unknown = mk(&[_]u8{ 0xFE, 0x7F });
    try std.testing.expectError(error.UnknownOpcode, decodeInstruction(std.testing.allocator, &unknown));
}

test "decode nop" {
    var r = mk(&[_]u8{0x01});
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expect(inst == .nop);
}

test "decode unreachable" {
    var r = mk(&[_]u8{0x00});
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expect(inst == .unreachable_);
}

test "decode i32.const negative" {
    // 0x41 sleb128(-1) = 41 7F
    var r = mk(&[_]u8{ 0x41, 0x7F });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(i32, -1), inst.i32_const);
}

test "decode i32.const 624485" {
    // ULEB-equivalent bytes but for sleb: 624485 = FF E5 8E 26? Let's just
    // use the LEB bytes from the spec example reversed for signed form:
    // 624485 is positive and fits in 24 bits, sleb: E5 8E 26 (since bit 21 == 0).
    var r = mk(&[_]u8{ 0x41, 0xE5, 0x8E, 0x26 });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(i32, 624485), inst.i32_const);
}

test "decode i64.const" {
    var r = mk(&[_]u8{ 0x42, 0x7F });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(i64, -1), inst.i64_const);
}

test "decode f32.const" {
    // 1.0f → 0x3F800000 little-endian: 00 00 80 3F
    var r = mk(&[_]u8{ 0x43, 0x00, 0x00, 0x80, 0x3F });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(f32, 1.0), inst.f32_const);
}

test "decode f64.const" {
    // 1.0 → 0x3FF0000000000000 little-endian: 00 00 00 00 00 00 F0 3F
    var r = mk(&[_]u8{ 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(f64, 1.0), inst.f64_const);
}

test "decode local.get 5" {
    var r = mk(&[_]u8{ 0x20, 0x05 });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(u32, 5), inst.local_get);
}

test "decode memory.size" {
    var r = mk(&[_]u8{ 0x3F, 0x00 });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expect(inst == .memory_size);
}

test "decode memory.size with bad reserved byte" {
    var r = mk(&[_]u8{ 0x3F, 0x01 });
    try std.testing.expectError(
        error.MalformedReserved,
        decodeInstruction(std.testing.allocator, &r),
    );
}

test "decode memory.grow" {
    var r = mk(&[_]u8{ 0x40, 0x00 });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expect(inst == .memory_grow);
}

test "decode call_indirect" {
    var r = mk(&[_]u8{ 0x11, 0x07, 0x00 });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(u32, 7), inst.call_indirect.type_index);
}

test "decode call_indirect with a padded nonzero table index" {
    var r = mk(&.{ 0x11, 0x07, 0x81, 0x00 });
    try std.testing.expectEqual(@as(u32, 1), (try decodeInstruction(std.testing.allocator, &r)).call_indirect.table);
}

test "decode reference, typed select and bulk table immediates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r = mk(&.{
        0xd0, 0x6f, 0xd1, 0xd2, 0x80, 0x01,
        0x1c, 2,    0x70, 0x7f, 0x25, 2,
        0x26, 3,    0xfc, 12,   3,    2,
        0xfc, 13,   3,    0xfc, 14,   2,
        1,    0xfc, 15,   1,    0xfc, 16,
        2,    0xfc, 17,   3,    0x0b,
    });
    const xs = try decodeExpr(arena.allocator(), &r);
    try std.testing.expectEqual(types.RefType.externref, xs[0].ref_null);
    try std.testing.expect(xs[1] == .ref_is_null);
    try std.testing.expectEqual(@as(u32, 128), xs[2].ref_func);
    try std.testing.expectEqualSlices(types.ValType, &.{ .funcref, .i32 }, xs[3].select_t);
    try std.testing.expectEqual(@as(u32, 2), xs[4].table_get);
    try std.testing.expectEqual(@as(u32, 3), xs[5].table_set);
    try std.testing.expectEqual(@as(u32, 3), xs[6].table_init.elem);
    try std.testing.expectEqual(@as(u32, 2), xs[6].table_init.table);
    try std.testing.expectEqual(@as(u32, 3), xs[7].elem_drop);
    try std.testing.expectEqual(@as(u32, 2), xs[8].table_copy.dst);
    try std.testing.expectEqual(@as(u32, 1), xs[8].table_copy.src);
    try std.testing.expectEqual(@as(u32, 1), xs[9].table_grow);
    try std.testing.expectEqual(@as(u32, 2), xs[10].table_size);
    try std.testing.expectEqual(@as(u32, 3), xs[11].table_fill);
}

test "decode tail calls with multibyte indices and a padded table zero" {
    var r = mk(&.{ 0x12, 0x81, 0x01, 0x13, 0x82, 0x01, 0x80, 0x00 });
    try std.testing.expectEqual(@as(u32, 129), (try decodeInstruction(std.testing.allocator, &r)).return_call);
    try std.testing.expectEqual(@as(u32, 130), (try decodeInstruction(std.testing.allocator, &r)).return_call_indirect.type_index);
    var indexed = mk(&.{ 0x13, 0x00, 0x01 });
    try std.testing.expectEqual(@as(u32, 1), (try decodeInstruction(std.testing.allocator, &indexed)).return_call_indirect.table);
}

test "decode br_table" {
    // br_table [3, 1] default=2
    var r = mk(&[_]u8{ 0x0E, 0x02, 0x03, 0x01, 0x02 });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    defer std.testing.allocator.free(inst.br_table.labels);
    try std.testing.expectEqualSlices(u32, &[_]u32{ 3, 1 }, inst.br_table.labels);
    try std.testing.expectEqual(@as(u32, 2), inst.br_table.default);
}

test "decode load instruction (memarg)" {
    // i32.load align=2 offset=4 → 28 02 04
    var r = mk(&[_]u8{ 0x28, 0x02, 0x04 });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(@as(u32, 2), inst.i32_load.@"align");
    try std.testing.expectEqual(@as(u32, 4), inst.i32_load.offset);
}

test "decode unknown opcode rejected" {
    var r = mk(&[_]u8{0x05});
    try std.testing.expectError(
        error.UnexpectedElseOpcode,
        decodeInstruction(std.testing.allocator, &r),
    );
    var r2 = mk(&[_]u8{0xC5});
    try std.testing.expectError(error.UnknownOpcode, decodeInstruction(std.testing.allocator, &r2));
    var r3 = mk(&[_]u8{ 0xFC, 0x7F });
    try std.testing.expectError(error.UnknownOpcode, decodeInstruction(std.testing.allocator, &r3));
}

test "decode sign-extension, saturating truncation and bulk memory" {
    var r = mk(&[_]u8{0xC0});
    try std.testing.expect(try decodeInstruction(std.testing.allocator, &r) == .i32_extend8_s);
    var r2 = mk(&[_]u8{ 0xFC, 0x02 });
    try std.testing.expect(try decodeInstruction(std.testing.allocator, &r2) == .i32_trunc_sat_f64_s);
    var r3 = mk(&[_]u8{ 0xFC, 0x0A, 0x00, 0x00 });
    try std.testing.expect(try decodeInstruction(std.testing.allocator, &r3) == .memory_copy);
    var r4 = mk(&[_]u8{ 0xFC, 0x0B, 0x00 });
    try std.testing.expect(try decodeInstruction(std.testing.allocator, &r4) == .memory_fill);
    var r5 = mk(&[_]u8{ 0xFC, 0x08, 0x03, 0x00 });
    try std.testing.expectEqual(@as(u32, 3), (try decodeInstruction(std.testing.allocator, &r5)).memory_init);
    var r6 = mk(&[_]u8{ 0xFC, 0x09, 0x02 });
    try std.testing.expectEqual(@as(u32, 2), (try decodeInstruction(std.testing.allocator, &r6)).data_drop);
    var r7 = mk(&[_]u8{ 0xFC, 0x0A, 0x00, 0x01 });
    try std.testing.expectError(error.MalformedReserved, decodeInstruction(std.testing.allocator, &r7));
}

test "decodeExpr empty" {
    var r = mk(&[_]u8{0x0B});
    const instrs = try decodeExpr(std.testing.allocator, &r);
    defer std.testing.allocator.free(instrs);
    try std.testing.expectEqual(@as(usize, 0), instrs.len);
}

test "decodeExpr i32.const 42; end" {
    // 41 2A 0B → i32.const 42, end
    var r = mk(&[_]u8{ 0x41, 0x2A, 0x0B });
    const instrs = try decodeExpr(std.testing.allocator, &r);
    defer std.testing.allocator.free(instrs);
    try std.testing.expectEqual(@as(usize, 1), instrs.len);
    try std.testing.expectEqual(@as(i32, 42), instrs[0].i32_const);
}

test "decode block with inner body" {
    // block (empty result) i32.const 7 i32.const 8 i32.add end
    // 02 40 41 07 41 08 6A 0B
    var r = mk(&[_]u8{ 0x02, 0x40, 0x41, 0x07, 0x41, 0x08, 0x6A, 0x0B });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    defer std.testing.allocator.free(inst.block.body);
    try std.testing.expect(inst.block.bt == .empty);
    try std.testing.expectEqual(@as(usize, 3), inst.block.body.len);
    try std.testing.expectEqual(@as(i32, 7), inst.block.body[0].i32_const);
    try std.testing.expectEqual(@as(i32, 8), inst.block.body[1].i32_const);
    try std.testing.expect(inst.block.body[2] == .i32_add);
}

test "decode if with else" {
    // if i32 (result) then i32.const 1 else i32.const 2 end
    // 04 7F 41 01 05 41 02 0B
    var r = mk(&[_]u8{ 0x04, 0x7F, 0x41, 0x01, 0x05, 0x41, 0x02, 0x0B });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    defer {
        std.testing.allocator.free(inst.if_.then_body);
        if (inst.if_.else_body) |eb| std.testing.allocator.free(eb);
    }
    try std.testing.expect(inst.if_.bt.value == .i32);
    try std.testing.expectEqual(@as(usize, 1), inst.if_.then_body.len);
    try std.testing.expectEqual(@as(i32, 1), inst.if_.then_body[0].i32_const);
    try std.testing.expect(inst.if_.else_body != null);
    try std.testing.expectEqual(@as(usize, 1), inst.if_.else_body.?.len);
    try std.testing.expectEqual(@as(i32, 2), inst.if_.else_body.?[0].i32_const);
}

test "decode if without else" {
    // if void then nop end → 04 40 01 0B
    var r = mk(&[_]u8{ 0x04, 0x40, 0x01, 0x0B });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    defer std.testing.allocator.free(inst.if_.then_body);
    try std.testing.expect(inst.if_.bt == .empty);
    try std.testing.expectEqual(@as(usize, 1), inst.if_.then_body.len);
    try std.testing.expect(inst.if_.then_body[0] == .nop);
    try std.testing.expect(inst.if_.else_body == null);
}

test "decode nested loop inside block" {
    // block void
    //   loop void
    //     br 1
    //   end
    // end
    // 02 40 03 40 0C 01 0B 0B
    var r = mk(&[_]u8{ 0x02, 0x40, 0x03, 0x40, 0x0C, 0x01, 0x0B, 0x0B });
    const inst = try decodeInstruction(std.testing.allocator, &r);
    defer {
        // Outer block body holds one loop; recursively free.
        std.testing.allocator.free(inst.block.body[0].loop.body);
        std.testing.allocator.free(inst.block.body);
    }
    try std.testing.expectEqual(@as(usize, 1), inst.block.body.len);
    try std.testing.expect(inst.block.body[0] == .loop);
    try std.testing.expectEqual(@as(usize, 1), inst.block.body[0].loop.body.len);
    try std.testing.expectEqual(@as(u32, 1), inst.block.body[0].loop.body[0].br);
}

test "fixed-width SIMD opcodes, immediates and reserved subopcodes" {
    var count: usize = 0;
    for (0..257) |code| {
        // Use two LEB bytes even for the low subopcodes.
        var buf: [22]u8 = @splat(0);
        buf[0] = 0xfd;
        buf[1] = @as(u8, @truncate(code)) | 0x80;
        buf[2] = @intCast(code >> 7);
        const op = std.enums.fromInt(opcode.SimdOp, code) orelse {
            var r = Reader.init(buf[0..3]);
            try std.testing.expectError(error.UnknownOpcode, decodeInstruction(std.testing.allocator, &r));
            continue;
        };
        count += 1;
        var end: usize = 3;
        if (code <= 11 or (code >= 84 and code <= 93)) {
            @memcpy(buf[end..][0..3], &[_]u8{ 1, 0x81, 1 });
            end += 3;
        }
        const lanes: u8 = switch (code) {
            21...23, 84, 88 => 16,
            24...26, 85, 89 => 8,
            27, 28, 31, 32, 86, 90 => 4,
            29, 30, 33, 34, 87, 91 => 2,
            else => 0,
        };
        if (lanes > 0) {
            buf[end] = lanes - 1;
            end += 1;
        }
        if (code == 12 or code == 13) {
            for (buf[end..][0..16], 0..) |*x, i| x.* = @intCast(i + 16);
            end += 16;
        }
        var r = Reader.init(buf[0..end]);
        const s = (try decodeInstruction(std.testing.allocator, &r)).simd;
        try std.testing.expect(r.eof());
        try std.testing.expectEqual(op, s.op);
        if (s.hasMemArg()) try std.testing.expectEqual(MemArg{ .@"align" = 1, .offset = 129 }, s.memarg);
        if (lanes > 0 or code == 13) {
            if (lanes > 0) try std.testing.expectEqual(lanes - 1, s.lane);
            buf[end - 1] = if (code == 13) 32 else lanes;
            var invalid = Reader.init(buf[0..end]);
            try std.testing.expectError(error.InvalidSimdLane, decodeInstruction(std.testing.allocator, &invalid));
        }
        if (end > 3) {
            var short = Reader.init(buf[0 .. end - 1]);
            try std.testing.expectError(error.UnexpectedEof, decodeInstruction(std.testing.allocator, &short));
        }
    }
    try std.testing.expectEqual(236, count);
}

test "SIMD immediates survive nested instruction visitors and call rewriting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = [_]u8{ 0x02, 0x7b, 0xfd, 12 } ++ [_]u8{0x95} ** 16 ++ [_]u8{ 0x10, 7, 0xb };
    var reader = Reader.init(&bytes);
    const block = try decodeInstruction(arena.allocator(), &reader);
    try std.testing.expectEqual(types.ValType.v128, block.block.bt.value);
    const body = try mapCalls(arena.allocator(), &.{block}, {}, struct {
        fn next(_: void, f: u32) u32 {
            return f + 1;
        }
    }.next);
    const Visitor = struct {
        fn matches(_: void, ins: Instruction) bool {
            return ins == .simd and ins.simd.op == .v128_const and std.mem.allEqual(u8, &ins.simd.bytes, 0x95);
        }
        fn count(result: *u32, ins: Instruction) void {
            if (matches({}, ins)) result.* += 1;
        }
    };
    try std.testing.expect(any(body, {}, Visitor.matches));
    var count: u32 = 0;
    forEach(body, &count, Visitor.count);
    try std.testing.expectEqual(1, count);
    try std.testing.expectEqual(8, body[0].block.body[1].call);
}

test "try_table decodes all four clause forms and ref.null exn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r = mk(&.{ 0x1f, 0x69, 4, 0, 5, 0, 1, 6, 1, 2, 2, 3, 3, 0xd0, 0x69, 0x0b });
    const b = (try decodeInstruction(arena.allocator(), &r)).try_table;
    try std.testing.expectEqual(types.ValType.exnref, b.bt.value);
    try std.testing.expect(b.body[0] == .ref_null);
    for (b.catches, 0..) |c, i| {
        try std.testing.expectEqual(if (i < 2) @as(?u32, @intCast(5 + i)) else null, c.tag);
        try std.testing.expectEqual(i % 2 != 0, c.with_ref);
        try std.testing.expectEqual(@as(u32, @intCast(i)), c.target.label);
    }
    try std.testing.expect(r.eof());
}

test "malformed exception handlers are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        &.{ 0x1f, 0x40, 1, 4, 0, 0x0b }, // unknown try_table clause
        &.{ 0x06, 0x40, 0x19, 0x07, 0, 0x0b }, // catch after catch_all
        &.{ 0x06, 0x40, 0x07, 0, 0x18, 0 }, // delegate after catch
        &.{ 0x02, 0x40, 0x18, 0 }, // delegate outside a try
    }) |bytes| {
        var r = mk(bytes);
        try std.testing.expectError(error.InvalidCatchClause, decodeInstruction(arena.allocator(), &r));
    }
}

test "memarg offsets retain all 64 bits" {
    var r = Reader.init(&([_]u8{ 0x28, 2 } ++ [_]u8{0xff} ** 9 ++ [_]u8{1}));
    const ins = try decodeInstruction(std.testing.allocator, &r);
    try std.testing.expectEqual(std.math.maxInt(u64), ins.i32_load.offset);
    try std.testing.expect(r.eof());
}
