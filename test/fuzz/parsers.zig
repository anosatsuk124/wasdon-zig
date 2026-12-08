//! Robustness of everything that reads untrusted input before translation:
//! the WebAssembly parser (including metadata discovery
//! and the name section), the `__udon_meta` JSON reader, and extern signature
//! parsing. Arbitrary input must give a result or an error — never a
//! crash, a leak, a hang, or an allocation out of proportion to its size.

const std = @import("std");
const wasdon = @import("wasdon_zig");
const harness = @import("harness.zig");
const gen = @import("wasm_gen.zig");

const wasm = wasdon.wasm;
const udon = wasdon.udon;
const Src = harness.Src;
const framed = harness.framed;

var input_buf: [1 << 17]u8 = undefined;

/// What one input may allocate: the parsers keep a few dozen bytes per
/// input byte (decoded instructions, slices), plus a fixed amount.
fn budgetFor(len: usize) usize {
    return (1 << 20) + 256 * len;
}

// ----------------------------------------------------------------------
//  WebAssembly modules
// ----------------------------------------------------------------------

pub fn parseModuleBytes(bytes: []const u8) !void {
    var budget: harness.Budget = .init(std.testing.allocator, budgetFor(bytes.len));
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    defer if (budget.exceeded) std.debug.print("a {d}-byte module allocated more than {d} bytes\n", .{ bytes.len, budget.limit });
    const mod = wasm.parseModule(a, bytes) catch |e| {
        if (budget.exceeded) return error.AllocationOutOfProportion;
        return switch (e) {
            error.OutOfMemory => e,
            else => {},
        };
    };
    _ = wasm.parseUdonMetaFromModule(a, mod) catch {};
    var n_funcs: usize = mod.funcs.len;
    for (mod.imports) |imp| n_funcs += @intFromBool(imp.desc == .func);
    if (n_funcs < 1 << 16) _ = wasm.module.functionNames(a, mod, @intCast(n_funcs)) catch {};
    if (budget.exceeded) return error.AllocationOutOfProportion;
}

fn wasmOne(src: *Src) anyerror!void {
    try parseModuleBytes(src.bytes(&input_buf));
}

const meta_module = @embedFile("corpus/wasm/meta.wasm");
const empty_module = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 };

test "fuzz: WebAssembly parser" {
    // Seeds: a module with __udon_meta, the empty module, and a few
    // generated programs (every instruction family the translator lowers).
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var corpus: std.ArrayList([]const u8) = .empty;
    try corpus.append(a, framed(meta_module));
    try corpus.append(a, framed(&empty_module));
    for (0..6) |i| {
        var src: Src = .initSeed(i);
        const mod = try gen.generate(a, &src);
        const mask = try gen.Mask.init(a, &mod);
        const bytes = try gen.encode(a, &mod, &mask);
        const f = try a.alloc(u8, bytes.len + 4);
        std.mem.writeInt(u32, f[0..4], @intCast(bytes.len), .little);
        @memcpy(f[4..], bytes);
        try corpus.append(a, f);
    }
    try harness.run(wasmOne, corpus.items, harness.iterations(240));
}

test "parser: counts larger than the input are rejected before allocating" {
    // A type section claiming 2^32-1 entries in a few bytes.
    const bytes = empty_module ++ [_]u8{ 0x01, 0x05, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F };
    try parseModuleBytes(&bytes);
}

fn nestedModule(a: std.mem.Allocator, depth: usize) !std.ArrayList(u8) {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    try body.append(a, 0x00); // no locals
    for (0..depth) |_| try body.appendSlice(a, &.{ 0x02, 0x40 });
    for (0..depth) |_| try body.append(a, 0x0B);
    try body.append(a, 0x0B);
    try buf.appendSlice(a, &empty_module);
    try buf.appendSlice(a, &.{ 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00 });
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    try code.append(a, 0x01);
    try leb(&code, a, body.items.len);
    try code.appendSlice(a, body.items);
    try buf.append(a, 0x0A);
    try leb(&buf, a, code.items.len);
    try buf.appendSlice(a, code.items);
    return buf;
}

test "parser: deep nesting is an error, not a stack overflow" {
    const a = std.testing.allocator;
    var buf = try nestedModule(a, wasm.instruction.max_nesting + 2);
    defer buf.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectError(error.NestingTooDeep, wasm.parseModule(arena.allocator(), buf.items));
}

test "parser: real-world nesting depth still parses" {
    // vmlinux.wasm nests blocks 226 deep (examples/linux/README.md).
    const a = std.testing.allocator;
    var buf = try nestedModule(a, 512);
    defer buf.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try wasm.parseModule(arena.allocator(), buf.items);
}

fn leb(list: *std.ArrayList(u8), a: std.mem.Allocator, v: usize) !void {
    var x = v;
    while (true) {
        const b: u8 = @truncate(x & 0x7F);
        x >>= 7;
        if (x == 0) return list.append(a, b);
        try list.append(a, b | 0x80);
    }
}

// ----------------------------------------------------------------------
//  __udon_meta
// ----------------------------------------------------------------------

fn metaOne(src: *Src) anyerror!void {
    const bytes = src.bytes(&input_buf);
    var budget: harness.Budget = .init(std.testing.allocator, budgetFor(bytes.len));
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    _ = wasm.parseUdonMeta(arena.allocator(), bytes) catch {};
    if (budget.exceeded) {
        std.debug.print("{d} bytes of JSON allocated more than {d} bytes\n", .{ bytes.len, budget.limit });
        return error.AllocationOutOfProportion;
    }
}

const meta_seeds = [_][]const u8{
    framed(@embedFile("corpus/meta/minimal.json")),
    framed(@embedFile("corpus/meta/full.json")),
    framed(@embedFile("corpus/meta/linux.json")),
    framed("{\"version\":1}"),
    framed("{\"version\":2}"),
    framed("[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]"),
};

test "fuzz: __udon_meta JSON" {
    try harness.run(metaOne, &meta_seeds, harness.iterations(240));
}

// ----------------------------------------------------------------------
//  Extern signatures and names
// ----------------------------------------------------------------------

const name_parts = [_][]const u8{
    "System",      "SystemInt32",   "SystemString", "SystemObject", "SystemVoid",       "SystemSingle",
    "UnityEngine", "Debug",         "Log",          "VRCSDKBase",   "SystemBoolean",    "Array",
    "T",           "TArray",        "ListT",        "IEnumerableT", "op_Addition",      "ctor",
    "get_",        "set_",          "Type_",        "Event_",       "__",               ".__",
    "_",           "SystemString_", "Ref",          "Out",          "SystemInt32Array", "VRCUdonCommonInterfacesIUdonEventReceiver",
    "",            "Interact",      "_start",       "_update",      "\x00",             "\xff",
};

fn namesOne(src: *Src) anyerror!void {
    var buf: [1024]u8 = undefined;
    var name: []const u8 = undefined;
    exerciseName(src.bytes(buf[0..512]));
    {
        var n: usize = 0;
        for (0..src.below(12)) |_| {
            const part = src.pick([]const u8, &name_parts);
            if (n + part.len > 512) break;
            @memcpy(buf[n..][0..part.len], part);
            n += part.len;
        }
        name = buf[0..n];
    }
    exerciseName(name);
}

fn exerciseName(name: []const u8) void {
    if (udon.nodes.parseSignature(name)) |sig| {
        _ = sig.args();
        _ = sig.returnsValue();
        _ = sig.staticParamCount();
        _ = sig.isGeneric();
        _ = sig.isKnownStatic();
    }
    var wide: [600]u8 = undefined;
    if (udon.nodes.resolveExtern(name, &wide)) |r| std.debug.assert(udon.nodes.exists(r));
    var tiny: [4]u8 = undefined;
    _ = udon.nodes.resolveExtern(name, &tiny);
    _ = udon.nodes.exists(name);
    _ = udon.nodes.isType(name);
    _ = udon.nodes.isThisTarget(name);
    _ = udon.nodes.isStandardEvent(name);
    _ = udon.nodes.AbiType.of(name);
    _ = udon.check.isValidName(name);
    _ = udon.externs.lookup(name);
}

const name_seeds = [_][]const u8{
    framed("UnityEngineDebug.__Log__SystemObject__SystemVoid"),
    framed("UnityEngineDebug.__Log__SystemString__SystemVoid"),
    framed("SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32"),
    framed("SystemByteArray.__ctor__SystemInt32__SystemByteArray"),
    framed("SystemConvert.__ToInt32__SystemDouble__SystemInt32"),
    framed("VRCSDKBaseNetworking.__get_LocalPlayer__VRCSDKBaseVRCPlayerApi"),
    framed("SystemObjectArray.__Get__SystemInt32__SystemObject"),
    framed("Type_SystemInt32"),
    framed("Event_Interact"),
};

test "fuzz: extern signatures and names" {
    try harness.run(namesOne, &name_seeds, harness.iterations(512));
}
