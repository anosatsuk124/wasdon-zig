//! Fold integer literals and one global.get for active segment offsets and metadata locators.

const std = @import("std");
const errors = @import("errors.zig");
const module = @import("module.zig");
const Module = module.Module;
const Instruction = @import("instruction.zig").Instruction;

pub fn countImportedFuncs(mod: Module) u32 {
    var n: u32 = 0;
    for (mod.imports) |imp| switch (imp.desc) {
        .func => n += 1,
        else => {},
    };
    return n;
}

pub fn countImportedGlobals(mod: Module) u32 {
    var n: u32 = 0;
    for (mod.imports) |imp| switch (imp.desc) {
        .global => n += 1,
        else => {},
    };
    return n;
}

/// Metadata and segment expressions permit one literal or one global.get
/// of a global initialized by a literal. Keep the literal's Wasm type.
fn globalLiteral(mod: Module, index: u32) errors.ParseError!Instruction {
    const imported = countImportedGlobals(mod);
    if (index < imported or index - imported >= mod.globals.len) return error.NonConstMetaLocator;
    const init = mod.globals[index - imported].init;
    if (init.len != 1) return error.NonConstMetaLocator;
    return init[0];
}

fn literal(mod: Module, expr: []const Instruction) errors.ParseError!Instruction {
    if (expr.len != 1) return error.NonConstMetaLocator;
    return if (expr[0] == .global_get) globalLiteral(mod, expr[0].global_get) else expr[0];
}

pub fn evalConstI32(mod: Module, expr: []const Instruction) errors.ParseError!i32 {
    const ins = try literal(mod, expr);
    return if (ins == .i32_const) ins.i32_const else error.NonConstMetaLocator;
}

pub fn evalOffset(mod: Module, expr: []const Instruction, wide: bool) errors.ParseError!u64 {
    const ins = try literal(mod, expr);
    if (wide and ins == .i64_const) return @bitCast(ins.i64_const);
    if (!wide and ins == .i32_const) return @as(u32, @bitCast(ins.i32_const));
    return error.NonConstMetaLocator;
}

fn funcLiteral(mod: Module, index: u32) errors.ParseError!Instruction {
    const imported = countImportedFuncs(mod);
    if (index < imported or index - imported >= mod.codes.len) return error.NonConstMetaLocator;
    return literal(mod, mod.codes[index - imported].body);
}

pub fn evalFuncConstI32(mod: Module, funcidx: u32) errors.ParseError!i32 {
    const ins = try funcLiteral(mod, funcidx);
    return if (ins == .i32_const) ins.i32_const else error.NonConstMetaLocator;
}

fn exported(mod: Module, name: []const u8) errors.ParseError!?Instruction {
    for (mod.exports) |exp| {
        if (!std.mem.eql(u8, exp.name, name)) continue;
        return switch (exp.desc) {
            .global => |g| try globalLiteral(mod, g),
            .func => |f| try funcLiteral(mod, f),
            else => error.NonConstMetaLocator,
        };
    }
    return null;
}

pub fn evalExportedI32(mod: Module, name: []const u8) errors.ParseError!?i32 {
    const ins = try exported(mod, name) orelse return null;
    return if (ins == .i32_const) ins.i32_const else error.NonConstMetaLocator;
}

/// Memory64 producers may export a pointer-sized locator or a 32-bit length.
pub fn evalLocator(mod: Module, name: []const u8) errors.ParseError!?u64 {
    const ins = try exported(mod, name) orelse return null;
    const value: i64 = switch (ins) {
        .i32_const => |v| v,
        .i64_const => |v| if (mod.usesMemory64()) v else return error.NonConstMetaLocator,
        else => return error.NonConstMetaLocator,
    };
    return std.math.cast(u64, value) orelse error.NonConstMetaLocator;
}

// ---------------- tests ----------------

test "evalConstI32 on [i32.const 42]" {
    const mod: Module = .{};
    const expr = [_]Instruction{.{ .i32_const = 42 }};
    try std.testing.expectEqual(@as(i32, 42), try evalConstI32(mod, &expr));
}

test "evalConstI32 rejects multi-instruction expression" {
    const mod: Module = .{};
    const expr = [_]Instruction{ .{ .i32_const = 1 }, .{ .i32_const = 2 } };
    try std.testing.expectError(error.NonConstMetaLocator, evalConstI32(mod, &expr));
}

test "evalConstI32 rejects non-const opcode" {
    const mod: Module = .{};
    const expr = [_]Instruction{.i32_add};
    try std.testing.expectError(error.NonConstMetaLocator, evalConstI32(mod, &expr));
}

test "evalConstI32 follows a global.get hop" {
    // globals[0].init = [i32.const 99]; expr = [global.get 0]
    const gi = [_]Instruction{.{ .i32_const = 99 }};
    const globals = [_]module.Global{.{ .ty = .{ .valtype = .i32, .mut = .immutable }, .init = &gi }};
    const mod: Module = .{ .globals = &globals };
    const expr = [_]Instruction{.{ .global_get = 0 }};
    try std.testing.expectEqual(@as(i32, 99), try evalConstI32(mod, &expr));
}

test "evalConstI32 rejects global.get targeting imported global" {
    const imports = [_]module.Import{.{ .module = "env", .name = "g", .desc = .{ .global = .{ .valtype = .i32, .mut = .immutable } } }};
    const mod: Module = .{ .imports = &imports };
    const expr = [_]Instruction{.{ .global_get = 0 }};
    try std.testing.expectError(error.NonConstMetaLocator, evalConstI32(mod, &expr));
}
