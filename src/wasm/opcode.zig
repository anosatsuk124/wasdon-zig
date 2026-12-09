//! WebAssembly opcodes, immediate formats and fixed-width SIMD subopcodes.
//!
//! The scalar decoder and mnemonic lookup use `spec`. `SimdOp` enumerates
//! the fixed-width instructions in the 0xFD prefix.
//!
//! The companion `Instruction` union in `instruction.zig` must keep its tag
//! names in sync with the `tag` column below; `comptime` checks at module load
//! time assert the correspondence.

const std = @import("std");

pub const Immediate = enum {
    none,
    labelidx, // br, br_if
    funcidx, // call
    type_table,
    tableidx,
    elemidx,
    elem_table,
    two_tables,
    ref_type,
    value_types,
    localidx,
    globalidx,
    br_table,
    memarg,
    i32_imm,
    i64_imm,
    f32_imm,
    f64_imm,
    block,
    loop,
    if_,
    try_,
    try_table,
    tagidx,
    memory_op, // memory.size / memory.grow / memory.fill — consumes a reserved 0x00 byte
    dataidx, // data.drop
    dataidx_reserved, // memory.init (dataidx followed by 0x00)
    two_reserved, // memory.copy (two reserved 0x00 bytes)
};

/// First byte of the two-byte opcode space used by the saturating
/// truncation and bulk-memory instructions; the second part is a LEB128
/// sub-opcode stored in `OpSpec.ext`.
pub const prefix_fc: u8 = 0xFC;
/// Threads proposal (atomics).
pub const prefix_fe: u8 = 0xFE;

pub const OpSpec = struct {
    opcode: u8,
    /// Sub-opcode when `opcode == prefix_fc`.
    ext: u32 = 0,
    tag: []const u8,
    mnemonic: []const u8,
    imm: Immediate,
};

pub const spec = [_]OpSpec{
    // --- control ---
    .{ .opcode = 0x00, .tag = "unreachable_", .mnemonic = "unreachable", .imm = .none },
    .{ .opcode = 0x01, .tag = "nop", .mnemonic = "nop", .imm = .none },
    .{ .opcode = 0x02, .tag = "block", .mnemonic = "block", .imm = .block },
    .{ .opcode = 0x03, .tag = "loop", .mnemonic = "loop", .imm = .loop },
    .{ .opcode = 0x04, .tag = "if_", .mnemonic = "if", .imm = .if_ },
    .{ .opcode = 0x06, .tag = "try_", .mnemonic = "try", .imm = .try_ },
    .{ .opcode = 0x08, .tag = "throw_", .mnemonic = "throw", .imm = .tagidx },
    .{ .opcode = 0x09, .tag = "rethrow", .mnemonic = "rethrow", .imm = .labelidx },
    .{ .opcode = 0x0A, .tag = "throw_ref", .mnemonic = "throw_ref", .imm = .none },
    .{ .opcode = 0x1F, .tag = "try_table", .mnemonic = "try_table", .imm = .try_table },
    .{ .opcode = 0x0C, .tag = "br", .mnemonic = "br", .imm = .labelidx },
    .{ .opcode = 0x0D, .tag = "br_if", .mnemonic = "br_if", .imm = .labelidx },
    .{ .opcode = 0x0E, .tag = "br_table", .mnemonic = "br_table", .imm = .br_table },
    .{ .opcode = 0x0F, .tag = "return_", .mnemonic = "return", .imm = .none },
    .{ .opcode = 0x10, .tag = "call", .mnemonic = "call", .imm = .funcidx },
    .{ .opcode = 0x11, .tag = "call_indirect", .mnemonic = "call_indirect", .imm = .type_table },
    .{ .opcode = 0x12, .tag = "return_call", .mnemonic = "return_call", .imm = .funcidx },
    .{ .opcode = 0x13, .tag = "return_call_indirect", .mnemonic = "return_call_indirect", .imm = .type_table },

    // --- parametric ---
    .{ .opcode = 0x1A, .tag = "drop", .mnemonic = "drop", .imm = .none },
    .{ .opcode = 0x1B, .tag = "select", .mnemonic = "select", .imm = .none },

    // --- variable ---
    .{ .opcode = 0x20, .tag = "local_get", .mnemonic = "local.get", .imm = .localidx },
    .{ .opcode = 0x21, .tag = "local_set", .mnemonic = "local.set", .imm = .localidx },
    .{ .opcode = 0x22, .tag = "local_tee", .mnemonic = "local.tee", .imm = .localidx },
    .{ .opcode = 0x23, .tag = "global_get", .mnemonic = "global.get", .imm = .globalidx },
    .{ .opcode = 0x24, .tag = "global_set", .mnemonic = "global.set", .imm = .globalidx },

    // --- memory loads/stores (all take memarg) ---
    .{ .opcode = 0x28, .tag = "i32_load", .mnemonic = "i32.load", .imm = .memarg },
    .{ .opcode = 0x29, .tag = "i64_load", .mnemonic = "i64.load", .imm = .memarg },
    .{ .opcode = 0x2A, .tag = "f32_load", .mnemonic = "f32.load", .imm = .memarg },
    .{ .opcode = 0x2B, .tag = "f64_load", .mnemonic = "f64.load", .imm = .memarg },
    .{ .opcode = 0x2C, .tag = "i32_load8_s", .mnemonic = "i32.load8_s", .imm = .memarg },
    .{ .opcode = 0x2D, .tag = "i32_load8_u", .mnemonic = "i32.load8_u", .imm = .memarg },
    .{ .opcode = 0x2E, .tag = "i32_load16_s", .mnemonic = "i32.load16_s", .imm = .memarg },
    .{ .opcode = 0x2F, .tag = "i32_load16_u", .mnemonic = "i32.load16_u", .imm = .memarg },
    .{ .opcode = 0x30, .tag = "i64_load8_s", .mnemonic = "i64.load8_s", .imm = .memarg },
    .{ .opcode = 0x31, .tag = "i64_load8_u", .mnemonic = "i64.load8_u", .imm = .memarg },
    .{ .opcode = 0x32, .tag = "i64_load16_s", .mnemonic = "i64.load16_s", .imm = .memarg },
    .{ .opcode = 0x33, .tag = "i64_load16_u", .mnemonic = "i64.load16_u", .imm = .memarg },
    .{ .opcode = 0x34, .tag = "i64_load32_s", .mnemonic = "i64.load32_s", .imm = .memarg },
    .{ .opcode = 0x35, .tag = "i64_load32_u", .mnemonic = "i64.load32_u", .imm = .memarg },
    .{ .opcode = 0x36, .tag = "i32_store", .mnemonic = "i32.store", .imm = .memarg },
    .{ .opcode = 0x37, .tag = "i64_store", .mnemonic = "i64.store", .imm = .memarg },
    .{ .opcode = 0x38, .tag = "f32_store", .mnemonic = "f32.store", .imm = .memarg },
    .{ .opcode = 0x39, .tag = "f64_store", .mnemonic = "f64.store", .imm = .memarg },
    .{ .opcode = 0x3A, .tag = "i32_store8", .mnemonic = "i32.store8", .imm = .memarg },
    .{ .opcode = 0x3B, .tag = "i32_store16", .mnemonic = "i32.store16", .imm = .memarg },
    .{ .opcode = 0x3C, .tag = "i64_store8", .mnemonic = "i64.store8", .imm = .memarg },
    .{ .opcode = 0x3D, .tag = "i64_store16", .mnemonic = "i64.store16", .imm = .memarg },
    .{ .opcode = 0x3E, .tag = "i64_store32", .mnemonic = "i64.store32", .imm = .memarg },
    .{ .opcode = 0x3F, .tag = "memory_size", .mnemonic = "memory.size", .imm = .memory_op },
    .{ .opcode = 0x40, .tag = "memory_grow", .mnemonic = "memory.grow", .imm = .memory_op },

    // --- numeric constants ---
    .{ .opcode = 0x41, .tag = "i32_const", .mnemonic = "i32.const", .imm = .i32_imm },
    .{ .opcode = 0x42, .tag = "i64_const", .mnemonic = "i64.const", .imm = .i64_imm },
    .{ .opcode = 0x43, .tag = "f32_const", .mnemonic = "f32.const", .imm = .f32_imm },
    .{ .opcode = 0x44, .tag = "f64_const", .mnemonic = "f64.const", .imm = .f64_imm },

    // --- i32 tests / comparisons (0x45..0x4F) ---
    .{ .opcode = 0x45, .tag = "i32_eqz", .mnemonic = "i32.eqz", .imm = .none },
    .{ .opcode = 0x46, .tag = "i32_eq", .mnemonic = "i32.eq", .imm = .none },
    .{ .opcode = 0x47, .tag = "i32_ne", .mnemonic = "i32.ne", .imm = .none },
    .{ .opcode = 0x48, .tag = "i32_lt_s", .mnemonic = "i32.lt_s", .imm = .none },
    .{ .opcode = 0x49, .tag = "i32_lt_u", .mnemonic = "i32.lt_u", .imm = .none },
    .{ .opcode = 0x4A, .tag = "i32_gt_s", .mnemonic = "i32.gt_s", .imm = .none },
    .{ .opcode = 0x4B, .tag = "i32_gt_u", .mnemonic = "i32.gt_u", .imm = .none },
    .{ .opcode = 0x4C, .tag = "i32_le_s", .mnemonic = "i32.le_s", .imm = .none },
    .{ .opcode = 0x4D, .tag = "i32_le_u", .mnemonic = "i32.le_u", .imm = .none },
    .{ .opcode = 0x4E, .tag = "i32_ge_s", .mnemonic = "i32.ge_s", .imm = .none },
    .{ .opcode = 0x4F, .tag = "i32_ge_u", .mnemonic = "i32.ge_u", .imm = .none },

    // --- i64 tests / comparisons (0x50..0x5A) ---
    .{ .opcode = 0x50, .tag = "i64_eqz", .mnemonic = "i64.eqz", .imm = .none },
    .{ .opcode = 0x51, .tag = "i64_eq", .mnemonic = "i64.eq", .imm = .none },
    .{ .opcode = 0x52, .tag = "i64_ne", .mnemonic = "i64.ne", .imm = .none },
    .{ .opcode = 0x53, .tag = "i64_lt_s", .mnemonic = "i64.lt_s", .imm = .none },
    .{ .opcode = 0x54, .tag = "i64_lt_u", .mnemonic = "i64.lt_u", .imm = .none },
    .{ .opcode = 0x55, .tag = "i64_gt_s", .mnemonic = "i64.gt_s", .imm = .none },
    .{ .opcode = 0x56, .tag = "i64_gt_u", .mnemonic = "i64.gt_u", .imm = .none },
    .{ .opcode = 0x57, .tag = "i64_le_s", .mnemonic = "i64.le_s", .imm = .none },
    .{ .opcode = 0x58, .tag = "i64_le_u", .mnemonic = "i64.le_u", .imm = .none },
    .{ .opcode = 0x59, .tag = "i64_ge_s", .mnemonic = "i64.ge_s", .imm = .none },
    .{ .opcode = 0x5A, .tag = "i64_ge_u", .mnemonic = "i64.ge_u", .imm = .none },

    // --- f32 comparisons (0x5B..0x60) ---
    .{ .opcode = 0x5B, .tag = "f32_eq", .mnemonic = "f32.eq", .imm = .none },
    .{ .opcode = 0x5C, .tag = "f32_ne", .mnemonic = "f32.ne", .imm = .none },
    .{ .opcode = 0x5D, .tag = "f32_lt", .mnemonic = "f32.lt", .imm = .none },
    .{ .opcode = 0x5E, .tag = "f32_gt", .mnemonic = "f32.gt", .imm = .none },
    .{ .opcode = 0x5F, .tag = "f32_le", .mnemonic = "f32.le", .imm = .none },
    .{ .opcode = 0x60, .tag = "f32_ge", .mnemonic = "f32.ge", .imm = .none },

    // --- f64 comparisons (0x61..0x66) ---
    .{ .opcode = 0x61, .tag = "f64_eq", .mnemonic = "f64.eq", .imm = .none },
    .{ .opcode = 0x62, .tag = "f64_ne", .mnemonic = "f64.ne", .imm = .none },
    .{ .opcode = 0x63, .tag = "f64_lt", .mnemonic = "f64.lt", .imm = .none },
    .{ .opcode = 0x64, .tag = "f64_gt", .mnemonic = "f64.gt", .imm = .none },
    .{ .opcode = 0x65, .tag = "f64_le", .mnemonic = "f64.le", .imm = .none },
    .{ .opcode = 0x66, .tag = "f64_ge", .mnemonic = "f64.ge", .imm = .none },

    // --- i32 unary / binary (0x67..0x78) ---
    .{ .opcode = 0x67, .tag = "i32_clz", .mnemonic = "i32.clz", .imm = .none },
    .{ .opcode = 0x68, .tag = "i32_ctz", .mnemonic = "i32.ctz", .imm = .none },
    .{ .opcode = 0x69, .tag = "i32_popcnt", .mnemonic = "i32.popcnt", .imm = .none },
    .{ .opcode = 0x6A, .tag = "i32_add", .mnemonic = "i32.add", .imm = .none },
    .{ .opcode = 0x6B, .tag = "i32_sub", .mnemonic = "i32.sub", .imm = .none },
    .{ .opcode = 0x6C, .tag = "i32_mul", .mnemonic = "i32.mul", .imm = .none },
    .{ .opcode = 0x6D, .tag = "i32_div_s", .mnemonic = "i32.div_s", .imm = .none },
    .{ .opcode = 0x6E, .tag = "i32_div_u", .mnemonic = "i32.div_u", .imm = .none },
    .{ .opcode = 0x6F, .tag = "i32_rem_s", .mnemonic = "i32.rem_s", .imm = .none },
    .{ .opcode = 0x70, .tag = "i32_rem_u", .mnemonic = "i32.rem_u", .imm = .none },
    .{ .opcode = 0x71, .tag = "i32_and", .mnemonic = "i32.and", .imm = .none },
    .{ .opcode = 0x72, .tag = "i32_or", .mnemonic = "i32.or", .imm = .none },
    .{ .opcode = 0x73, .tag = "i32_xor", .mnemonic = "i32.xor", .imm = .none },
    .{ .opcode = 0x74, .tag = "i32_shl", .mnemonic = "i32.shl", .imm = .none },
    .{ .opcode = 0x75, .tag = "i32_shr_s", .mnemonic = "i32.shr_s", .imm = .none },
    .{ .opcode = 0x76, .tag = "i32_shr_u", .mnemonic = "i32.shr_u", .imm = .none },
    .{ .opcode = 0x77, .tag = "i32_rotl", .mnemonic = "i32.rotl", .imm = .none },
    .{ .opcode = 0x78, .tag = "i32_rotr", .mnemonic = "i32.rotr", .imm = .none },

    // --- i64 unary / binary (0x79..0x8A) ---
    .{ .opcode = 0x79, .tag = "i64_clz", .mnemonic = "i64.clz", .imm = .none },
    .{ .opcode = 0x7A, .tag = "i64_ctz", .mnemonic = "i64.ctz", .imm = .none },
    .{ .opcode = 0x7B, .tag = "i64_popcnt", .mnemonic = "i64.popcnt", .imm = .none },
    .{ .opcode = 0x7C, .tag = "i64_add", .mnemonic = "i64.add", .imm = .none },
    .{ .opcode = 0x7D, .tag = "i64_sub", .mnemonic = "i64.sub", .imm = .none },
    .{ .opcode = 0x7E, .tag = "i64_mul", .mnemonic = "i64.mul", .imm = .none },
    .{ .opcode = 0x7F, .tag = "i64_div_s", .mnemonic = "i64.div_s", .imm = .none },
    .{ .opcode = 0x80, .tag = "i64_div_u", .mnemonic = "i64.div_u", .imm = .none },
    .{ .opcode = 0x81, .tag = "i64_rem_s", .mnemonic = "i64.rem_s", .imm = .none },
    .{ .opcode = 0x82, .tag = "i64_rem_u", .mnemonic = "i64.rem_u", .imm = .none },
    .{ .opcode = 0x83, .tag = "i64_and", .mnemonic = "i64.and", .imm = .none },
    .{ .opcode = 0x84, .tag = "i64_or", .mnemonic = "i64.or", .imm = .none },
    .{ .opcode = 0x85, .tag = "i64_xor", .mnemonic = "i64.xor", .imm = .none },
    .{ .opcode = 0x86, .tag = "i64_shl", .mnemonic = "i64.shl", .imm = .none },
    .{ .opcode = 0x87, .tag = "i64_shr_s", .mnemonic = "i64.shr_s", .imm = .none },
    .{ .opcode = 0x88, .tag = "i64_shr_u", .mnemonic = "i64.shr_u", .imm = .none },
    .{ .opcode = 0x89, .tag = "i64_rotl", .mnemonic = "i64.rotl", .imm = .none },
    .{ .opcode = 0x8A, .tag = "i64_rotr", .mnemonic = "i64.rotr", .imm = .none },

    // --- f32 unary / binary (0x8B..0x98) ---
    .{ .opcode = 0x8B, .tag = "f32_abs", .mnemonic = "f32.abs", .imm = .none },
    .{ .opcode = 0x8C, .tag = "f32_neg", .mnemonic = "f32.neg", .imm = .none },
    .{ .opcode = 0x8D, .tag = "f32_ceil", .mnemonic = "f32.ceil", .imm = .none },
    .{ .opcode = 0x8E, .tag = "f32_floor", .mnemonic = "f32.floor", .imm = .none },
    .{ .opcode = 0x8F, .tag = "f32_trunc", .mnemonic = "f32.trunc", .imm = .none },
    .{ .opcode = 0x90, .tag = "f32_nearest", .mnemonic = "f32.nearest", .imm = .none },
    .{ .opcode = 0x91, .tag = "f32_sqrt", .mnemonic = "f32.sqrt", .imm = .none },
    .{ .opcode = 0x92, .tag = "f32_add", .mnemonic = "f32.add", .imm = .none },
    .{ .opcode = 0x93, .tag = "f32_sub", .mnemonic = "f32.sub", .imm = .none },
    .{ .opcode = 0x94, .tag = "f32_mul", .mnemonic = "f32.mul", .imm = .none },
    .{ .opcode = 0x95, .tag = "f32_div", .mnemonic = "f32.div", .imm = .none },
    .{ .opcode = 0x96, .tag = "f32_min", .mnemonic = "f32.min", .imm = .none },
    .{ .opcode = 0x97, .tag = "f32_max", .mnemonic = "f32.max", .imm = .none },
    .{ .opcode = 0x98, .tag = "f32_copysign", .mnemonic = "f32.copysign", .imm = .none },

    // --- f64 unary / binary (0x99..0xA6) ---
    .{ .opcode = 0x99, .tag = "f64_abs", .mnemonic = "f64.abs", .imm = .none },
    .{ .opcode = 0x9A, .tag = "f64_neg", .mnemonic = "f64.neg", .imm = .none },
    .{ .opcode = 0x9B, .tag = "f64_ceil", .mnemonic = "f64.ceil", .imm = .none },
    .{ .opcode = 0x9C, .tag = "f64_floor", .mnemonic = "f64.floor", .imm = .none },
    .{ .opcode = 0x9D, .tag = "f64_trunc", .mnemonic = "f64.trunc", .imm = .none },
    .{ .opcode = 0x9E, .tag = "f64_nearest", .mnemonic = "f64.nearest", .imm = .none },
    .{ .opcode = 0x9F, .tag = "f64_sqrt", .mnemonic = "f64.sqrt", .imm = .none },
    .{ .opcode = 0xA0, .tag = "f64_add", .mnemonic = "f64.add", .imm = .none },
    .{ .opcode = 0xA1, .tag = "f64_sub", .mnemonic = "f64.sub", .imm = .none },
    .{ .opcode = 0xA2, .tag = "f64_mul", .mnemonic = "f64.mul", .imm = .none },
    .{ .opcode = 0xA3, .tag = "f64_div", .mnemonic = "f64.div", .imm = .none },
    .{ .opcode = 0xA4, .tag = "f64_min", .mnemonic = "f64.min", .imm = .none },
    .{ .opcode = 0xA5, .tag = "f64_max", .mnemonic = "f64.max", .imm = .none },
    .{ .opcode = 0xA6, .tag = "f64_copysign", .mnemonic = "f64.copysign", .imm = .none },

    // --- conversion / reinterpretation (0xA7..0xBF) ---
    .{ .opcode = 0xA7, .tag = "i32_wrap_i64", .mnemonic = "i32.wrap_i64", .imm = .none },
    .{ .opcode = 0xA8, .tag = "i32_trunc_f32_s", .mnemonic = "i32.trunc_f32_s", .imm = .none },
    .{ .opcode = 0xA9, .tag = "i32_trunc_f32_u", .mnemonic = "i32.trunc_f32_u", .imm = .none },
    .{ .opcode = 0xAA, .tag = "i32_trunc_f64_s", .mnemonic = "i32.trunc_f64_s", .imm = .none },
    .{ .opcode = 0xAB, .tag = "i32_trunc_f64_u", .mnemonic = "i32.trunc_f64_u", .imm = .none },
    .{ .opcode = 0xAC, .tag = "i64_extend_i32_s", .mnemonic = "i64.extend_i32_s", .imm = .none },
    .{ .opcode = 0xAD, .tag = "i64_extend_i32_u", .mnemonic = "i64.extend_i32_u", .imm = .none },
    .{ .opcode = 0xAE, .tag = "i64_trunc_f32_s", .mnemonic = "i64.trunc_f32_s", .imm = .none },
    .{ .opcode = 0xAF, .tag = "i64_trunc_f32_u", .mnemonic = "i64.trunc_f32_u", .imm = .none },
    .{ .opcode = 0xB0, .tag = "i64_trunc_f64_s", .mnemonic = "i64.trunc_f64_s", .imm = .none },
    .{ .opcode = 0xB1, .tag = "i64_trunc_f64_u", .mnemonic = "i64.trunc_f64_u", .imm = .none },
    .{ .opcode = 0xB2, .tag = "f32_convert_i32_s", .mnemonic = "f32.convert_i32_s", .imm = .none },
    .{ .opcode = 0xB3, .tag = "f32_convert_i32_u", .mnemonic = "f32.convert_i32_u", .imm = .none },
    .{ .opcode = 0xB4, .tag = "f32_convert_i64_s", .mnemonic = "f32.convert_i64_s", .imm = .none },
    .{ .opcode = 0xB5, .tag = "f32_convert_i64_u", .mnemonic = "f32.convert_i64_u", .imm = .none },
    .{ .opcode = 0xB6, .tag = "f32_demote_f64", .mnemonic = "f32.demote_f64", .imm = .none },
    .{ .opcode = 0xB7, .tag = "f64_convert_i32_s", .mnemonic = "f64.convert_i32_s", .imm = .none },
    .{ .opcode = 0xB8, .tag = "f64_convert_i32_u", .mnemonic = "f64.convert_i32_u", .imm = .none },
    .{ .opcode = 0xB9, .tag = "f64_convert_i64_s", .mnemonic = "f64.convert_i64_s", .imm = .none },
    .{ .opcode = 0xBA, .tag = "f64_convert_i64_u", .mnemonic = "f64.convert_i64_u", .imm = .none },
    .{ .opcode = 0xBB, .tag = "f64_promote_f32", .mnemonic = "f64.promote_f32", .imm = .none },
    .{ .opcode = 0xBC, .tag = "i32_reinterpret_f32", .mnemonic = "i32.reinterpret_f32", .imm = .none },
    .{ .opcode = 0xBD, .tag = "i64_reinterpret_f64", .mnemonic = "i64.reinterpret_f64", .imm = .none },
    .{ .opcode = 0xBE, .tag = "f32_reinterpret_i32", .mnemonic = "f32.reinterpret_i32", .imm = .none },
    .{ .opcode = 0xBF, .tag = "f64_reinterpret_i64", .mnemonic = "f64.reinterpret_i64", .imm = .none },

    // --- sign-extension operators ---
    .{ .opcode = 0xC0, .tag = "i32_extend8_s", .mnemonic = "i32.extend8_s", .imm = .none },
    .{ .opcode = 0xC1, .tag = "i32_extend16_s", .mnemonic = "i32.extend16_s", .imm = .none },
    .{ .opcode = 0xC2, .tag = "i64_extend8_s", .mnemonic = "i64.extend8_s", .imm = .none },
    .{ .opcode = 0xC3, .tag = "i64_extend16_s", .mnemonic = "i64.extend16_s", .imm = .none },
    .{ .opcode = 0xC4, .tag = "i64_extend32_s", .mnemonic = "i64.extend32_s", .imm = .none },

    // --- non-trapping float-to-int conversions (0xFC 0..7) ---
    .{ .opcode = 0xFC, .ext = 0, .tag = "i32_trunc_sat_f32_s", .mnemonic = "i32.trunc_sat_f32_s", .imm = .none },
    .{ .opcode = 0xFC, .ext = 1, .tag = "i32_trunc_sat_f32_u", .mnemonic = "i32.trunc_sat_f32_u", .imm = .none },
    .{ .opcode = 0xFC, .ext = 2, .tag = "i32_trunc_sat_f64_s", .mnemonic = "i32.trunc_sat_f64_s", .imm = .none },
    .{ .opcode = 0xFC, .ext = 3, .tag = "i32_trunc_sat_f64_u", .mnemonic = "i32.trunc_sat_f64_u", .imm = .none },
    .{ .opcode = 0xFC, .ext = 4, .tag = "i64_trunc_sat_f32_s", .mnemonic = "i64.trunc_sat_f32_s", .imm = .none },
    .{ .opcode = 0xFC, .ext = 5, .tag = "i64_trunc_sat_f32_u", .mnemonic = "i64.trunc_sat_f32_u", .imm = .none },
    .{ .opcode = 0xFC, .ext = 6, .tag = "i64_trunc_sat_f64_s", .mnemonic = "i64.trunc_sat_f64_s", .imm = .none },
    .{ .opcode = 0xFC, .ext = 7, .tag = "i64_trunc_sat_f64_u", .mnemonic = "i64.trunc_sat_f64_u", .imm = .none },

    // --- bulk memory (0xFC 8..11) ---
    .{ .opcode = 0xFC, .ext = 8, .tag = "memory_init", .mnemonic = "memory.init", .imm = .dataidx_reserved },
    .{ .opcode = 0xFC, .ext = 9, .tag = "data_drop", .mnemonic = "data.drop", .imm = .dataidx },
    .{ .opcode = 0xFC, .ext = 10, .tag = "memory_copy", .mnemonic = "memory.copy", .imm = .two_reserved },
    .{ .opcode = 0xFC, .ext = 11, .tag = "memory_fill", .mnemonic = "memory.fill", .imm = .memory_op },

    // Reference types and table instructions.
    .{ .opcode = 0x1C, .tag = "select_t", .mnemonic = "select", .imm = .value_types },
    .{ .opcode = 0x25, .tag = "table_get", .mnemonic = "table.get", .imm = .tableidx },
    .{ .opcode = 0x26, .tag = "table_set", .mnemonic = "table.set", .imm = .tableidx },
    .{ .opcode = 0xD0, .tag = "ref_null", .mnemonic = "ref.null", .imm = .ref_type },
    .{ .opcode = 0xD1, .tag = "ref_is_null", .mnemonic = "ref.is_null", .imm = .none },
    .{ .opcode = 0xD2, .tag = "ref_func", .mnemonic = "ref.func", .imm = .funcidx },
    .{ .opcode = 0xFC, .ext = 12, .tag = "table_init", .mnemonic = "table.init", .imm = .elem_table },
    .{ .opcode = 0xFC, .ext = 13, .tag = "elem_drop", .mnemonic = "elem.drop", .imm = .elemidx },
    .{ .opcode = 0xFC, .ext = 14, .tag = "table_copy", .mnemonic = "table.copy", .imm = .two_tables },
    .{ .opcode = 0xFC, .ext = 15, .tag = "table_grow", .mnemonic = "table.grow", .imm = .tableidx },
    .{ .opcode = 0xFC, .ext = 16, .tag = "table_size", .mnemonic = "table.size", .imm = .tableidx },
    .{ .opcode = 0xFC, .ext = 17, .tag = "table_fill", .mnemonic = "table.fill", .imm = .tableidx },
};

/// Find the spec entry for a single-byte opcode. Returns `null` if the byte
/// is not one (including the `0xFC` prefix itself).
pub fn find(opcode: u8) ?OpSpec {
    if (opcode == prefix_fc) return null;
    inline for (spec) |s| {
        if (s.opcode == opcode) return s;
    }
    return null;
}

/// O(1) mnemonic lookup by tag (comptime-known).
pub fn mnemonicFor(comptime tag: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(10_000);
        for (spec) |s| {
            if (std.mem.eql(u8, s.tag, tag)) break :blk s.mnemonic;
        }
        @compileError("unknown instruction tag: " ++ tag);
    };
}

// ---------------- tests ----------------

test "opcode table: all opcodes unique" {
    @setEvalBranchQuota(50_000);
    comptime {
        for (spec, 0..) |a, i| {
            for (spec[i + 1 ..]) |b| {
                if (a.opcode == b.opcode and a.ext == b.ext) @compileError("duplicate opcode");
            }
        }
    }
}

test "opcode table: expected count" {
    // Core 1: 11 control + 2 parametric + 5 variable + 25 memory + 4 const
    // + 11 i32 cmp + 11 i64 cmp + 6 f32 cmp + 6 f64 cmp
    // + 18 i32 arith + 18 i64 arith + 14 f32 arith + 14 f64 arith + 25 conv
    // = 170, plus sign-extension, saturating truncation, bulk memory and references/tables and tail calls.
    try std.testing.expectEqual(@as(usize, 170 + 5 + 8 + 4 + 12 + 2 + 5), spec.len);
}

test "opcode table: critical entries present" {
    try std.testing.expect(find(0x00) != null);
    try std.testing.expect(std.mem.eql(u8, find(0x00).?.tag, "unreachable_"));
    try std.testing.expect(std.mem.eql(u8, find(0x41).?.tag, "i32_const"));
    try std.testing.expect(std.mem.eql(u8, find(0x11).?.tag, "call_indirect"));
    try std.testing.expect(find(0x11).?.imm == .type_table);
    try std.testing.expect(find(0x3F).?.imm == .memory_op);
    try std.testing.expect(find(0xBF) != null);
    // Unknown
    try std.testing.expect(find(0x05) == null);
    try std.testing.expect(find(0x14) == null);
    try std.testing.expect(std.mem.eql(u8, find(0xC0).?.tag, "i32_extend8_s"));
    try std.testing.expect(find(0xC5) == null);
    try std.testing.expect(find(0xFC) == null);
}

test "mnemonicFor returns canonical mnemonic" {
    try std.testing.expectEqualStrings("i32.const", mnemonicFor("i32_const"));
    try std.testing.expectEqualStrings("call_indirect", mnemonicFor("call_indirect"));
    try std.testing.expectEqualStrings("memory.size", mnemonicFor("memory_size"));
}

/// Fixed-width SIMD subopcodes following the 0xFD prefix.
pub const prefix_fd = 0xFD;
pub const SimdOp = enum(u8) {
    v128_load = 0x00,
    v128_load8x8_s = 0x01,
    v128_load8x8_u = 0x02,
    v128_load16x4_s = 0x03,
    v128_load16x4_u = 0x04,
    v128_load32x2_s = 0x05,
    v128_load32x2_u = 0x06,
    v128_load8_splat = 0x07,
    v128_load16_splat = 0x08,
    v128_load32_splat = 0x09,
    v128_load64_splat = 0x0a,
    v128_store = 0x0b,
    v128_const = 0x0c,
    i8x16_shuffle = 0x0d,
    i8x16_swizzle = 0x0e,
    i8x16_splat = 0x0f,
    i16x8_splat = 0x10,
    i32x4_splat = 0x11,
    i64x2_splat = 0x12,
    f32x4_splat = 0x13,
    f64x2_splat = 0x14,
    i8x16_extract_lane_s = 0x15,
    i8x16_extract_lane_u = 0x16,
    i8x16_replace_lane = 0x17,
    i16x8_extract_lane_s = 0x18,
    i16x8_extract_lane_u = 0x19,
    i16x8_replace_lane = 0x1a,
    i32x4_extract_lane = 0x1b,
    i32x4_replace_lane = 0x1c,
    i64x2_extract_lane = 0x1d,
    i64x2_replace_lane = 0x1e,
    f32x4_extract_lane = 0x1f,
    f32x4_replace_lane = 0x20,
    f64x2_extract_lane = 0x21,
    f64x2_replace_lane = 0x22,
    i8x16_eq = 0x23,
    i8x16_ne = 0x24,
    i8x16_lt_s = 0x25,
    i8x16_lt_u = 0x26,
    i8x16_gt_s = 0x27,
    i8x16_gt_u = 0x28,
    i8x16_le_s = 0x29,
    i8x16_le_u = 0x2a,
    i8x16_ge_s = 0x2b,
    i8x16_ge_u = 0x2c,
    i16x8_eq = 0x2d,
    i16x8_ne = 0x2e,
    i16x8_lt_s = 0x2f,
    i16x8_lt_u = 0x30,
    i16x8_gt_s = 0x31,
    i16x8_gt_u = 0x32,
    i16x8_le_s = 0x33,
    i16x8_le_u = 0x34,
    i16x8_ge_s = 0x35,
    i16x8_ge_u = 0x36,
    i32x4_eq = 0x37,
    i32x4_ne = 0x38,
    i32x4_lt_s = 0x39,
    i32x4_lt_u = 0x3a,
    i32x4_gt_s = 0x3b,
    i32x4_gt_u = 0x3c,
    i32x4_le_s = 0x3d,
    i32x4_le_u = 0x3e,
    i32x4_ge_s = 0x3f,
    i32x4_ge_u = 0x40,
    f32x4_eq = 0x41,
    f32x4_ne = 0x42,
    f32x4_lt = 0x43,
    f32x4_gt = 0x44,
    f32x4_le = 0x45,
    f32x4_ge = 0x46,
    f64x2_eq = 0x47,
    f64x2_ne = 0x48,
    f64x2_lt = 0x49,
    f64x2_gt = 0x4a,
    f64x2_le = 0x4b,
    f64x2_ge = 0x4c,
    v128_not = 0x4d,
    v128_and = 0x4e,
    v128_andnot = 0x4f,
    v128_or = 0x50,
    v128_xor = 0x51,
    v128_bitselect = 0x52,
    v128_any_true = 0x53,
    v128_load8_lane = 0x54,
    v128_load16_lane = 0x55,
    v128_load32_lane = 0x56,
    v128_load64_lane = 0x57,
    v128_store8_lane = 0x58,
    v128_store16_lane = 0x59,
    v128_store32_lane = 0x5a,
    v128_store64_lane = 0x5b,
    v128_load32_zero = 0x5c,
    v128_load64_zero = 0x5d,
    f32x4_demote_f64x2_zero = 0x5e,
    f64x2_promote_low_f32x4 = 0x5f,
    i8x16_abs = 0x60,
    i8x16_neg = 0x61,
    i8x16_popcnt = 0x62,
    i8x16_all_true = 0x63,
    i8x16_bitmask = 0x64,
    i8x16_narrow_i16x8_s = 0x65,
    i8x16_narrow_i16x8_u = 0x66,
    f32x4_ceil = 0x67,
    f32x4_floor = 0x68,
    f32x4_trunc = 0x69,
    f32x4_nearest = 0x6a,
    i8x16_shl = 0x6b,
    i8x16_shr_s = 0x6c,
    i8x16_shr_u = 0x6d,
    i8x16_add = 0x6e,
    i8x16_add_sat_s = 0x6f,
    i8x16_add_sat_u = 0x70,
    i8x16_sub = 0x71,
    i8x16_sub_sat_s = 0x72,
    i8x16_sub_sat_u = 0x73,
    f64x2_ceil = 0x74,
    f64x2_floor = 0x75,
    i8x16_min_s = 0x76,
    i8x16_min_u = 0x77,
    i8x16_max_s = 0x78,
    i8x16_max_u = 0x79,
    f64x2_trunc = 0x7a,
    i8x16_avgr_u = 0x7b,
    i16x8_extadd_pairwise_i8x16_s = 0x7c,
    i16x8_extadd_pairwise_i8x16_u = 0x7d,
    i32x4_extadd_pairwise_i16x8_s = 0x7e,
    i32x4_extadd_pairwise_i16x8_u = 0x7f,
    i16x8_abs = 0x80,
    i16x8_neg = 0x81,
    i16x8_q15mulr_sat_s = 0x82,
    i16x8_all_true = 0x83,
    i16x8_bitmask = 0x84,
    i16x8_narrow_i32x4_s = 0x85,
    i16x8_narrow_i32x4_u = 0x86,
    i16x8_extend_low_i8x16_s = 0x87,
    i16x8_extend_high_i8x16_s = 0x88,
    i16x8_extend_low_i8x16_u = 0x89,
    i16x8_extend_high_i8x16_u = 0x8a,
    i16x8_shl = 0x8b,
    i16x8_shr_s = 0x8c,
    i16x8_shr_u = 0x8d,
    i16x8_add = 0x8e,
    i16x8_add_sat_s = 0x8f,
    i16x8_add_sat_u = 0x90,
    i16x8_sub = 0x91,
    i16x8_sub_sat_s = 0x92,
    i16x8_sub_sat_u = 0x93,
    f64x2_nearest = 0x94,
    i16x8_mul = 0x95,
    i16x8_min_s = 0x96,
    i16x8_min_u = 0x97,
    i16x8_max_s = 0x98,
    i16x8_max_u = 0x99,
    i16x8_avgr_u = 0x9b,
    i16x8_extmul_low_i8x16_s = 0x9c,
    i16x8_extmul_high_i8x16_s = 0x9d,
    i16x8_extmul_low_i8x16_u = 0x9e,
    i16x8_extmul_high_i8x16_u = 0x9f,
    i32x4_abs = 0xa0,
    i32x4_neg = 0xa1,
    i32x4_all_true = 0xa3,
    i32x4_bitmask = 0xa4,
    i32x4_extend_low_i16x8_s = 0xa7,
    i32x4_extend_high_i16x8_s = 0xa8,
    i32x4_extend_low_i16x8_u = 0xa9,
    i32x4_extend_high_i16x8_u = 0xaa,
    i32x4_shl = 0xab,
    i32x4_shr_s = 0xac,
    i32x4_shr_u = 0xad,
    i32x4_add = 0xae,
    i32x4_sub = 0xb1,
    i32x4_mul = 0xb5,
    i32x4_min_s = 0xb6,
    i32x4_min_u = 0xb7,
    i32x4_max_s = 0xb8,
    i32x4_max_u = 0xb9,
    i32x4_dot_i16x8_s = 0xba,
    i32x4_extmul_low_i16x8_s = 0xbc,
    i32x4_extmul_high_i16x8_s = 0xbd,
    i32x4_extmul_low_i16x8_u = 0xbe,
    i32x4_extmul_high_i16x8_u = 0xbf,
    i64x2_abs = 0xc0,
    i64x2_neg = 0xc1,
    i64x2_all_true = 0xc3,
    i64x2_bitmask = 0xc4,
    i64x2_extend_low_i32x4_s = 0xc7,
    i64x2_extend_high_i32x4_s = 0xc8,
    i64x2_extend_low_i32x4_u = 0xc9,
    i64x2_extend_high_i32x4_u = 0xca,
    i64x2_shl = 0xcb,
    i64x2_shr_s = 0xcc,
    i64x2_shr_u = 0xcd,
    i64x2_add = 0xce,
    i64x2_sub = 0xd1,
    i64x2_mul = 0xd5,
    i64x2_eq = 0xd6,
    i64x2_ne = 0xd7,
    i64x2_lt_s = 0xd8,
    i64x2_gt_s = 0xd9,
    i64x2_le_s = 0xda,
    i64x2_ge_s = 0xdb,
    i64x2_extmul_low_i32x4_s = 0xdc,
    i64x2_extmul_high_i32x4_s = 0xdd,
    i64x2_extmul_low_i32x4_u = 0xde,
    i64x2_extmul_high_i32x4_u = 0xdf,
    f32x4_abs = 0xe0,
    f32x4_neg = 0xe1,
    f32x4_sqrt = 0xe3,
    f32x4_add = 0xe4,
    f32x4_sub = 0xe5,
    f32x4_mul = 0xe6,
    f32x4_div = 0xe7,
    f32x4_min = 0xe8,
    f32x4_max = 0xe9,
    f32x4_pmin = 0xea,
    f32x4_pmax = 0xeb,
    f64x2_abs = 0xec,
    f64x2_neg = 0xed,
    f64x2_sqrt = 0xef,
    f64x2_add = 0xf0,
    f64x2_sub = 0xf1,
    f64x2_mul = 0xf2,
    f64x2_div = 0xf3,
    f64x2_min = 0xf4,
    f64x2_max = 0xf5,
    f64x2_pmin = 0xf6,
    f64x2_pmax = 0xf7,
    i32x4_trunc_sat_f32x4_s = 0xf8,
    i32x4_trunc_sat_f32x4_u = 0xf9,
    f32x4_convert_i32x4_s = 0xfa,
    f32x4_convert_i32x4_u = 0xfb,
    i32x4_trunc_sat_f64x2_s_zero = 0xfc,
    i32x4_trunc_sat_f64x2_u_zero = 0xfd,
    f64x2_convert_low_i32x4_s = 0xfe,
    f64x2_convert_low_i32x4_u = 0xff,
};
