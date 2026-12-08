//! A census of a WebAssembly module from the translator's point of view:
//! how big it is, what it imports, and which of the things it uses the
//! translator — or the Udon VM itself — cannot provide.
//!
//! `translate` stops at the first unsupported construct. This reports all
//! of them at once, which is what one wants to know before deciding
//! whether a module can be made to fit (`wasdon-zig inspect`).

const std = @import("std");
const wasm = @import("wasm");
const udon = @import("udon");

const Instruction = wasm.Instruction;

pub const ImportStatus = enum {
    wasi_implemented,
    wasi_stubbed,
    bound,
    @"extern",
    unknown,
    non_func,
};

pub const ImportEntry = struct {
    module: []const u8,
    name: []const u8,
    kind: []const u8,
    status: ImportStatus,
    params: []const wasm.types.ValType = &.{},
    results: []const wasm.types.ValType = &.{},
};

pub const Census = struct {
    functions: usize = 0,
    imported_functions: usize = 0,
    instructions: u64 = 0,
    /// Deepest nesting of blocks in any function.
    max_block_depth: u32 = 0,
    calls: u64 = 0,
    tags: usize = 0,
    try_blocks: u64 = 0,
    try_tables: u64 = 0,
    throws: u64 = 0,
    indirect_calls: u64 = 0,
    memory_accesses: u64 = 0,
    simd_instructions: u64 = 0,

    memory: ?wasm.types.MemType = null,
    memory_imported: bool = false,
    active_segments: usize = 0,
    passive_segments: usize = 0,
    data_bytes: u64 = 0,
    tables: usize = 0,
    table_operations: u64 = 0,
    reference_operations: u64 = 0,
    element_segments: std.enums.EnumFieldStruct(@FieldType(wasm.module.Element, "mode"), usize, 0) = .{},
    table_size: u64 = 0,
    table64: bool = false,
    globals: usize = 0,
    exports: usize = 0,
    /// Exported functions without parameters or results: the ones that
    /// become Udon events when there is no `__udon_meta`.
    event_candidates: usize = 0,

    extern_imports: usize = 0,
    bound_imports: usize = 0,
    /// WASI functions the translator implements, and ones it accepts but
    /// answers "not available".
    wasi_implemented: usize = 0,
    wasi_stubbed: usize = 0,
    unknown_imports: std.ArrayList([]const u8) = .empty,
    /// All module imports in module order, with classification.
    imports: std.ArrayList(ImportEntry) = .empty,

    atomics: [@typeInfo(wasm.instruction.Atomic.Kind).@"enum".fields.len]u64 = @splat(0),
    cooperative: bool = false,
    memory_init: u64 = 0,
    data_drop: u64 = 0,
    multi_value_blocks: u64 = 0,

    pub fn atomicTotal(c: *const Census) u64 {
        var n: u64 = 0;
        for (c.atomics) |x| n += x;
        return n;
    }

    /// Nothing in the module is beyond the translator.
    pub fn translatable(c: *const Census) bool {
        return c.unknown_imports.items.len == 0;
    }
};

pub fn isKnownExtern(imp: wasm.module.Import) bool {
    if (std.mem.eql(u8, imp.module, "wasdon.v1")) return udon.nodes.exists(imp.name);
    var name_buf: [512]u8 = undefined;
    return udon.nodes.resolveExtern(imp.name, &name_buf) != null;
}

pub fn boundByMetaField(fields: []const wasm.udon_meta.Field, imp: wasm.module.Import) bool {
    for (fields) |f| {
        if (f.source.kind != .import) continue;
        if (f.source.module) |module| if (!std.mem.eql(u8, module, imp.module)) continue;
        if (f.source.name) |n| if (std.mem.eql(u8, n, imp.name)) return true;
        if (f.source.setter) |s| if (std.mem.eql(u8, s, imp.name)) return true;
    }
    return false;
}

pub fn census(arena: std.mem.Allocator, mod: wasm.Module, meta: ?wasm.UdonMeta) !Census {
    var c: Census = .{ .functions = mod.codes.len, .globals = mod.globals.len, .exports = mod.exports.len, .tags = mod.tags.len };
    c.cooperative = @import("wasi.zig").cooperative(mod, meta);

    var func_types: std.ArrayList(u32) = .empty;
    for (mod.imports) |imp| switch (imp.desc) {
        .func => |type_index| {
            c.imported_functions += 1;
            try func_types.append(arena, type_index);
            const wasi = @import("wasi.zig");
            const from_wasi = std.mem.eql(u8, imp.module, wasi.module_name);
            var status: ImportStatus = .unknown;
            if (wasi.isSpawn(imp) or (c.cooperative and wasi.matches("wasi_snapshot_preview1.sched_yield", imp)) or (from_wasi and wasi.support(imp.name) == .implemented)) {
                c.wasi_implemented += 1;
                status = .wasi_implemented;
            } else if (from_wasi and wasi.support(imp.name) == .stubbed) {
                c.wasi_stubbed += 1;
                status = .wasi_stubbed;
            } else if (boundByMeta(meta, imp)) {
                c.bound_imports += 1;
                status = .bound;
            } else if (isKnownExtern(imp)) {
                c.extern_imports += 1;
                status = .@"extern";
            } else {
                try c.unknown_imports.append(arena, try std.fmt.allocPrint(arena, "{s}.{s}", .{ imp.module, imp.name }));
            }
            const sig: ?wasm.types.FuncType = if (type_index < mod.types_.len) mod.types_[type_index] else null;
            try c.imports.append(arena, .{
                .module = imp.module,
                .name = imp.name,
                .kind = "func",
                .status = status,
                .params = if (sig) |s| s.params else &.{},
                .results = if (sig) |s| s.results else &.{},
            });
        },
        .memory => {
            c.memory_imported = true;
            try c.imports.append(arena, .{ .module = imp.module, .name = imp.name, .kind = "memory", .status = .non_func });
        },
        .table => |t| {
            c.tables += 1;
            c.table_size += t.limits.min;
            c.table64 = c.table64 or t.limits.memory64;
            try c.imports.append(arena, .{ .module = imp.module, .name = imp.name, .kind = "table", .status = .non_func });
        },
        .tag => {
            c.tags += 1;
            try c.imports.append(arena, .{ .module = imp.module, .name = imp.name, .kind = "tag", .status = .non_func });
        },
        .global => {
            try c.imports.append(arena, .{ .module = imp.module, .name = imp.name, .kind = "global", .status = .non_func });
        },
    };
    try func_types.appendSlice(arena, mod.funcs);
    c.memory = mod.memoryLimits();
    c.tables += mod.tables.len;
    for (mod.tables) |t| {
        c.table_size += t.limits.min;
        c.table64 = c.table64 or t.limits.memory64;
    }

    for (mod.elements) |segment| switch (segment.mode) {
        inline else => |mode| @field(c.element_segments, @tagName(mode)) += 1,
    };
    for (mod.datas) |d| {
        if (d.passive) c.passive_segments += 1 else c.active_segments += 1;
        c.data_bytes += d.init.len;
    }
    for (mod.exports) |e| if (e.desc == .func and e.desc.func < func_types.items.len) {
        const ty = mod.types_[func_types.items[e.desc.func]];
        if (ty.params.len == 0 and ty.results.len == 0) c.event_candidates += 1;
    };
    for (mod.codes) |code| walk(&c, mod, code.body, 1);
    return c;
}

fn boundByMeta(meta: ?wasm.UdonMeta, imp: wasm.module.Import) bool {
    const m = meta orelse return false;
    for (m.imports) |b| if (@import("wasi.zig").matches(b.pattern, imp)) return true;
    return boundByMetaField(m.fields, imp);
}

fn walk(c: *Census, mod: wasm.Module, body: []const Instruction, depth: u32) void {
    c.max_block_depth = @max(c.max_block_depth, depth);
    for (body) |ins| {
        c.instructions += 1;
        switch (ins) {
            .block, .loop => |b| {
                multiValue(c, mod, b.bt);
                walk(c, mod, b.body, depth + 1);
            },
            .try_, .try_table => |b| {
                multiValue(c, mod, b.bt);
                if (ins == .try_) c.try_blocks += 1 else c.try_tables += 1;
                walk(c, mod, b.body, depth + 1);
                for (b.catches) |handler| if (handler.target == .body) walk(c, mod, handler.target.body, depth + 1);
            },
            .if_ => |b| {
                multiValue(c, mod, b.bt);
                walk(c, mod, b.then_body, depth + 1);
                if (b.else_body) |e| walk(c, mod, e, depth + 1);
            },
            .call, .return_call => c.calls += 1,
            .call_indirect, .return_call_indirect => c.indirect_calls += 1,
            .ref_func, .ref_is_null, .ref_null => c.reference_operations += 1,
            .table_get, .table_set, .table_fill, .table_copy, .table_init, .table_grow, .table_size, .elem_drop => c.table_operations += 1,
            .throw_, .rethrow, .throw_ref => c.throws += 1,
            .memory_init => c.memory_init += 1,
            .data_drop => c.data_drop += 1,
            .simd => |s| {
                c.simd_instructions += 1;
                if (s.hasMemArg()) c.memory_accesses += 1;
            },
            .atomic => |a| c.atomics[@intFromEnum(a.kind().?)] += 1,
            else => if (std.mem.indexOf(u8, @tagName(ins), "_load") != null or std.mem.indexOf(u8, @tagName(ins), "_store") != null) {
                c.memory_accesses += 1;
            },
        }
    }
}

/// Count block signatures with parameters or multiple results.
fn multiValue(c: *Census, mod: wasm.Module, bt: wasm.types.BlockType) void {
    switch (bt) {
        .type_index => |i| if (i < mod.types_.len) {
            const ty = mod.types_[i];
            if (ty.params.len != 0 or ty.results.len > 1) c.multi_value_blocks += 1;
        },
        else => {},
    }
}

pub fn reportImports(mod: wasm.Module, w: *std.Io.Writer) !void {
    for (mod.imports) |imp| {
        try w.print("  {s}.{s}  {s}", .{ imp.module, imp.name, @tagName(imp.desc) });
        if (imp.desc == .func and imp.desc.func < mod.types_.len) {
            const sig = mod.types_[imp.desc.func];
            try w.writeAll(" (");
            for (sig.params, 0..) |ty, i| {
                if (i != 0) try w.writeAll(", ");
                try w.writeAll(@tagName(ty));
            }
            try w.writeAll(") -> (");
            for (sig.results, 0..) |ty, i| {
                if (i != 0) try w.writeAll(", ");
                try w.writeAll(@tagName(ty));
            }
            try w.writeByte(')');
        }
        try w.writeByte('\n');
    }
}

pub fn reportJson(c: *const Census, w: *std.Io.Writer) !void {
    var json: std.json.Stringify = .{ .writer = w };
    try json.beginObject();
    try json.objectField("translatable");
    try json.write(c.translatable());
    try json.objectField("functions");
    try json.write(c.functions);
    try json.objectField("importedFunctions");
    try json.write(c.imported_functions);
    try json.objectField("instructions");
    try json.write(c.instructions);
    try json.objectField("maxBlockDepth");
    try json.write(c.max_block_depth);
    try json.objectField("exceptionTags");
    try json.write(c.tags);
    try json.objectField("legacyTryBlocks");
    try json.write(c.try_blocks);
    try json.objectField("tryTables");
    try json.write(c.try_tables);
    try json.objectField("throwInstructions");
    try json.write(c.throws);
    try json.objectField("calls");
    try json.write(c.calls);
    try json.objectField("indirectCalls");
    try json.write(c.indirect_calls);
    try json.objectField("simdInstructions");
    try json.write(c.simd_instructions);
    try json.objectField("memoryAccesses");
    try json.write(c.memory_accesses);
    try json.objectField("memory");
    if (c.memory) |m| {
        try json.beginObject();
        try json.objectField("min");
        try json.write(m.min);
        try json.objectField("max");
        try json.write(m.max);
        try json.objectField("memory64");
        try json.write(m.memory64);
        try json.objectField("shared");
        try json.write(m.shared);
        try json.objectField("imported");
        try json.write(c.memory_imported);
        try json.endObject();
    } else try json.write(null);
    try json.objectField("dataBytes");
    try json.write(c.data_bytes);
    try json.objectField("activeSegments");
    try json.write(c.active_segments);
    try json.objectField("passiveSegments");
    try json.write(c.passive_segments);
    try json.objectField("tables");
    try json.write(c.tables);
    try json.objectField("tableOperations");
    try json.write(c.table_operations);
    try json.objectField("referenceInstructions");
    try json.write(c.reference_operations);
    try json.objectField("elementSegments");
    try json.write(c.element_segments);
    try json.objectField("table64");
    try json.write(c.table64);
    try json.objectField("tableSize");
    try json.write(c.table_size);
    try json.objectField("globals");
    try json.write(c.globals);
    try json.objectField("exports");
    try json.write(c.exports);
    try json.objectField("eventCandidates");
    try json.write(c.event_candidates);
    try json.objectField("externImports");
    try json.write(c.extern_imports);
    try json.objectField("boundImports");
    try json.write(c.bound_imports);
    try json.objectField("wasiImplemented");
    try json.write(c.wasi_implemented);
    try json.objectField("wasiStubbed");
    try json.write(c.wasi_stubbed);
    try json.objectField("multiValueBlocks");
    try json.write(c.multi_value_blocks);
    try json.objectField("atomicInstructions");
    try json.write(c.atomicTotal());
    try json.objectField("threadMode");
    try json.write(if (c.cooperative) "cooperative" else "single");
    try json.objectField("unknownImports");
    try json.beginArray();
    for (c.unknown_imports.items) |name| try json.write(name);
    try json.endArray();
    try json.objectField("imports");
    try json.beginArray();
    for (c.imports.items) |entry| {
        try json.beginObject();
        try json.objectField("module");
        try json.write(entry.module);
        try json.objectField("name");
        try json.write(entry.name);
        try json.objectField("kind");
        try json.write(entry.kind);
        try json.objectField("status");
        try json.write(@tagName(entry.status));
        if (std.mem.eql(u8, entry.kind, "func")) {
            try json.objectField("params");
            try json.beginArray();
            for (entry.params) |ty| try json.write(@tagName(ty));
            try json.endArray();
            try json.objectField("results");
            try json.beginArray();
            for (entry.results) |ty| try json.write(@tagName(ty));
            try json.endArray();
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try w.writeByte('\n');
}

pub fn report(c: *const Census, w: *std.Io.Writer) !void {
    try w.print("functions            {d} defined, {d} imported\n", .{ c.functions, c.imported_functions });
    try w.print("instructions         {d} (blocks nest up to {d} deep)\n", .{ c.instructions, c.max_block_depth });
    try w.print("calls                {d} direct, {d} indirect\n", .{ c.calls, c.indirect_calls });
    try w.print("tables               {d} ({d} initial slots, {d} table operations)\n", .{ c.tables, c.table_size, c.table_operations });
    if (c.simd_instructions > 0) try w.print("SIMD instructions    {d}\n", .{c.simd_instructions});
    if (c.tags != 0 or c.try_blocks != 0 or c.try_tables != 0 or c.throws != 0)
        try w.print("exceptions           {d} tags, {d} legacy try blocks, {d} try tables, {d} throws\n", .{ c.tags, c.try_blocks, c.try_tables, c.throws });
    try w.print("memory accesses      {d}\n", .{c.memory_accesses});
    if (c.memory) |m| {
        try w.print("memory               {d} pages initially", .{m.min});
        if (m.max) |max| try w.print(", at most {d}", .{max});
        try w.print("{s}{s}{s}\n", .{ if (m.memory64) ", memory64" else "", if (m.shared) ", shared" else "", if (c.memory_imported) ", imported" else "" });
    } else try w.writeAll("memory               none\n");
    if (c.reference_operations != 0) try w.print("reference operations {d}\n", .{c.reference_operations});
    if (c.element_segments.active + c.element_segments.passive + c.element_segments.declarative != 0)
        try w.print("element segments     {d} active, {d} passive, {d} declarative\n", .{ c.element_segments.active, c.element_segments.passive, c.element_segments.declarative });
    try w.print("data                 {d} bytes in {d} active and {d} passive segments\n", .{ c.data_bytes, c.active_segments, c.passive_segments });
    try w.print("globals, exports     {d}, {d} ({d} exported functions could be events)\n", .{ c.globals, c.exports, c.event_candidates });
    try w.print("imports              {d} Udon externs, {d} bound by __udon_meta, {d} unknown\n", .{ c.extern_imports, c.bound_imports, c.unknown_imports.items.len });
    if (c.wasi_implemented + c.wasi_stubbed != 0)
        try w.print("WASI imports         {d} functions implemented, {d} answered \"not available\"\n", .{ c.wasi_implemented, c.wasi_stubbed });

    const shared = if (c.memory) |m| m.shared else false;
    if (shared or c.cooperative or c.atomicTotal() != 0) {
        try w.print("threads              {s}{d} atomic instructions, {s}:", .{ if (shared) "shared memory, " else "", c.atomicTotal(), if (c.cooperative) "cooperative scheduler" else "run as the one thread there is" });
        inline for (@typeInfo(wasm.instruction.Atomic.Kind).@"enum".fields, 0..) |f, i| {
            if (c.atomics[i] != 0) try w.print(" {s} {d}", .{ f.name, c.atomics[i] });
        }
        try w.writeAll("\n");
    }

    if (c.multi_value_blocks != 0)
        try w.print("multi-value blocks   {d}\n", .{c.multi_value_blocks});
    try w.writeAll("\nNot supported by the translator:\n");
    if (c.unknown_imports.items.len != 0) {
        try w.print("  - {d} imports that are neither Udon externs nor bound by __udon_meta:\n", .{c.unknown_imports.items.len});
        for (c.unknown_imports.items) |name| try w.print("      {s}\n", .{name});
    } else try w.writeAll("  nothing\n");
}

test "the complete import listing includes recognized, wasdon.v1, and non-function imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    const known = "SystemConvert.__ToInt32__SystemInt64__SystemInt32";
    const mod: wasm.Module = .{ .types_ = &.{.{ .params = &.{.i64}, .results = &.{.i32} }}, .imports = &.{
        .{ .module = "wasdon.v1", .name = known, .desc = .{ .func = 0 } },
        .{ .module = "env", .name = "linmem", .desc = .{ .memory = .{ .min = 1, .max = 1, .memory64 = true } } },
    } };
    const c = try census(a, mod, null);
    try std.testing.expect(c.translatable());
    try std.testing.expectEqual(@as(usize, 1), c.extern_imports);
    try reportImports(mod, &out.writer);
    try std.testing.expectEqualStrings("  wasdon.v1." ++ known ++ "  func (i64) -> (i32)\n  env.linmem  memory\n", out.written());

    // JSON report parses cleanly and carries all imports without truncation.
    var json_out: std.Io.Writer.Allocating = .init(a);
    try reportJson(&c, &json_out.writer);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json_out.written(), .{});
    try std.testing.expect(parsed.object.get("translatable").?.bool);
    try std.testing.expect(parsed.object.get("memory").?.object.get("memory64").?.bool);
    try std.testing.expectEqual(@as(i64, 1), parsed.object.get("externImports").?.integer);
    try std.testing.expectEqual(@as(usize, 2), parsed.object.get("imports").?.array.items.len);
}

test "report prints every unknown import without truncation and respects field module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var imps: [15]wasm.module.Import = undefined;
    for (&imps, 0..) |*imp, i| {
        imp.* = .{ .module = "env", .name = try std.fmt.allocPrint(a, "missing_{d}", .{i}), .desc = .{ .func = 0 } };
    }
    const mod: wasm.Module = .{ .types_ = &.{.{ .params = &.{}, .results = &.{} }}, .imports = &imps };
    const meta = wasm.UdonMeta{ .version = 1, .fields = &.{.{
        .key = "other",
        .source = .{ .kind = .import, .module = "other_mod", .name = "missing_0" },
    }} };
    const c = try census(a, mod, meta);
    // Module mismatch means missing_0 is still unknown.
    try std.testing.expectEqual(@as(usize, 15), c.unknown_imports.items.len);
    var out: std.Io.Writer.Allocating = .init(a);
    try report(&c, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "env.missing_14") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "more") == null);
}

test "census of a module with nothing unusual" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = [_]Instruction{ .{ .i32_const = 0 }, .{ .i32_load = .{ .@"align" = 2, .offset = 0 } }, .drop, .{ .block = .{ .bt = .empty, .body = &.{.nop} } } };
    const mod: wasm.Module = .{
        .types_ = &.{.{ .params = &.{}, .results = &.{} }},
        .funcs = &.{0},
        .codes = &.{.{ .locals = &.{}, .body = &body }},
        .memories = &.{.{ .min = 1, .max = null }},
        .exports = &.{.{ .name = "_start", .desc = .{ .func = 0 } }},
    };
    var c = try census(arena.allocator(), mod, null);
    try std.testing.expect(c.translatable());
    try std.testing.expectEqual(@as(u64, 5), c.instructions);
    try std.testing.expectEqual(@as(u64, 1), c.memory_accesses);
    try std.testing.expectEqual(@as(u32, 2), c.max_block_depth);
    try std.testing.expectEqual(@as(usize, 1), c.event_candidates);
}

test "typed blocks and both tail call forms are translatable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mod: wasm.Module = .{
        .types_ = &.{
            .{ .params = &.{}, .results = &.{} },
            .{ .params = &.{.i32}, .results = &.{.i32} },
            .{ .params = &.{.i32}, .results = &.{} },
        },
        .funcs = &.{ 0, 2, 0 },
        .codes = &.{
            .{ .locals = &.{}, .body = &.{
                .{ .i32_const = 4 }, .{ .block = .{ .bt = .{ .type_index = 1 }, .body = &.{} } }, .{ .return_call = 1 },
            } },
            .{ .locals = &.{}, .body = &.{ .{ .i32_const = 0 }, .{ .return_call_indirect = .{ .type_index = 0 } } } },
            .{ .locals = &.{}, .body = &.{ .{ .i32_const = 37 }, .{ .global_set = 0 } } },
        },
        .tables = &.{.{ .elem = .funcref, .limits = .{ .min = 1, .max = null } }},
        .elements = &.{.{ .table_index = 0, .offset = &.{.{ .i32_const = 0 }}, .init = &.{.{ .ref_func = 2 }} }},
        .globals = &.{.{ .ty = .{ .valtype = .i32, .mut = .mutable }, .init = &.{.{ .i32_const = 0 }} }},
        .exports = &.{ .{ .name = "run", .desc = .{ .func = 0 } }, .{ .name = "value", .desc = .{ .global = 0 } } },
    };
    const c = try census(arena.allocator(), mod, null);
    try std.testing.expect(c.translatable());
    try std.testing.expectEqual(@as(u64, 1), c.multi_value_blocks);
    try std.testing.expectEqual(@as(u64, 1), c.calls);
    try std.testing.expectEqual(@as(u64, 1), c.indirect_calls);
    try @import("tests.zig").expectRunGlobal(mod, "__G__value", .{ .int32 = 37 });
}

test "census names what a threaded module needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = [_]Instruction{
        .{ .i32_const = 0 },   .{ .atomic = .{ .op = 0x10 } }, .drop,
        .{ .i32_const = 0 },   .{ .i32_const = 0 },            .{ .i32_const = 4 },
        .{ .memory_init = 0 },
    };
    const mod: wasm.Module = .{
        .types_ = &.{.{ .params = &.{}, .results = &.{} }},
        .funcs = &.{0},
        .codes = &.{.{ .locals = &.{}, .body = &body }},
        .imports = &.{
            .{ .module = "env", .name = "memory", .desc = .{ .memory = .{ .min = 15, .max = 65536, .shared = true } } },
            .{ .module = "env", .name = "spawn_worker", .desc = .{ .func = 0 } },
            .{ .module = "env", .name = "UnityEngineDebug.__Log__SystemString__SystemVoid", .desc = .{ .func = 0 } },
        },
        .datas = &.{.{ .memory_index = 0, .passive = true, .offset = &.{}, .init = "abcd" }},
    };
    var c = try census(arena.allocator(), mod, null);
    try std.testing.expect(!c.translatable());
    // Bound by the metadata, the one unknown import is no obstacle.
    const bound = try census(arena.allocator(), mod, .{ .version = 1, .imports = &.{.{ .pattern = "env.spawn_*", .as = .halt }} });
    try std.testing.expect(bound.translatable());
    try std.testing.expectEqual(@as(usize, 1), bound.bound_imports);
    try std.testing.expect(c.memory.?.shared and c.memory_imported);
    try std.testing.expectEqual(@as(u64, 1), c.atomicTotal());
    try std.testing.expectEqual(@as(usize, 1), c.passive_segments);
    try std.testing.expectEqual(@as(u64, 1), c.memory_init);
    try std.testing.expectEqual(@as(usize, 1), c.extern_imports);
    try std.testing.expectEqualStrings("env.spawn_worker", c.unknown_imports.items[0]);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try report(&c, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "shared memory, 1 atomic instructions, run as the one thread there is: load 1") != null);
}
