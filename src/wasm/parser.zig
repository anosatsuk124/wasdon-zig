//! Top-level entry point: consume a `.wasm` byte slice and return a Module.
//!
//! The parser walks the section envelope layer (`section.zig`), dispatches
//! payloads to their per-section decoders (`module.zig`), and enforces the
//! module-level constraints listed at the end of
//! docs/w3c_wasm_binary_format_note.md: magic/version, non-custom section
//! ordering and uniqueness, function/code count correspondence.
//!
//! The caller passes an allocator; use an arena so all nested slices share
//! a lifetime and can be freed in one `deinit()`.

const std = @import("std");
const errors = @import("errors.zig");
const Reader = @import("reader.zig").Reader;
const section = @import("section.zig");
const module = @import("module.zig");

pub const Module = module.Module;
pub const CustomSection = module.CustomSection;

pub const WASM_MAGIC = [_]u8{ 0x00, 0x61, 0x73, 0x6D };
pub const WASM_VERSION = [_]u8{ 0x01, 0x00, 0x00, 0x00 };

pub fn parseModule(allocator: std.mem.Allocator, bytes: []const u8) errors.ParseError!Module {
    var r = Reader.init(bytes);

    const magic = try r.readBytes(4);
    if (!std.mem.eql(u8, magic, &WASM_MAGIC)) return error.BadMagic;
    const version = try r.readBytes(4);
    if (!std.mem.eql(u8, version, &WASM_VERSION)) return error.BadVersion;

    var mod: Module = .{};
    // Track non-custom sections for ordering + duplicate checks. Custom
    // sections are permitted at any position and may repeat freely.
    var last_order: ?u8 = null;
    var seen = [_]bool{false} ** 14;
    var customs: std.ArrayList(CustomSection) = .empty;
    defer customs.deinit(allocator);

    while (!r.eof()) {
        const raw = try section.readSection(&r);
        const id_byte: u8 = @intFromEnum(raw.id);

        if (raw.id == .custom) {
            const c = try module.parseCustomSection(raw.payload);
            try customs.append(allocator, c);
            continue;
        }

        if (seen[id_byte]) return error.DuplicateSection;
        if (last_order) |prev| {
            if (raw.id.order() <= prev) return error.SectionOutOfOrder;
        }
        seen[id_byte] = true;
        last_order = raw.id.order();

        switch (raw.id) {
            .custom => unreachable,
            .type => mod.types_ = try module.parseTypeSection(allocator, raw.payload),
            .import => mod.imports = try module.parseImportSection(allocator, raw.payload),
            .function => mod.funcs = try module.parseFunctionSection(allocator, raw.payload),
            .table => mod.tables = try module.parseTableSection(allocator, raw.payload),
            .memory => mod.memories = try module.parseMemorySection(allocator, raw.payload),
            .tag => mod.tags = try module.parseTagSection(allocator, raw.payload),
            .global => mod.globals = try module.parseGlobalSection(allocator, raw.payload),
            .@"export" => mod.exports = try module.parseExportSection(allocator, raw.payload),
            .start => mod.start = try module.parseStartSection(raw.payload),
            .element => mod.elements = try module.parseElementSection(allocator, raw.payload),
            .code => mod.codes = try module.parseCodeSection(allocator, raw.payload),
            .data => mod.datas = try module.parseDataSection(allocator, raw.payload),
            // Only needed for single-pass validation; the data section
            // itself is authoritative here.
            .data_count => {},
        }
    }

    // Function/Code correspondence: the function section carries one typeidx
    // per non-imported function, and the code section carries one body per
    // non-imported function. Their counts must match exactly.
    if (mod.funcs.len != mod.codes.len) return error.FuncCodeCountMismatch;

    var tag_count = mod.tags.len;
    for (mod.imports) |imp| if (imp.desc == .tag) {
        const t = imp.desc.tag;
        if (t >= mod.types_.len or mod.types_[t].results.len != 0) return error.InvalidTagType;
        tag_count += 1;
    };
    for (mod.tags) |t| if (t >= mod.types_.len or mod.types_[t].results.len != 0) return error.InvalidTagType;
    for (mod.exports) |e| if (e.desc == .tag and e.desc.tag >= tag_count) return error.InvalidTagType;

    mod.customs = try customs.toOwnedSlice(allocator);
    return mod;
}

// ---------------- tests ----------------

fn leb_u32(writer: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    var n = v;
    while (true) {
        var b: u8 = @intCast(n & 0x7F);
        n >>= 7;
        if (n != 0) b |= 0x80;
        try writer.append(allocator, b);
        if (n == 0) break;
    }
}

test "tag declarations, imports and exports share a tag index space" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mod = try parseModule(arena.allocator(), &(.{ 0x00, 0x61, 0x73, 0x6d, 1, 0, 0, 0 } ++
        .{ 1, 5, 1, 0x60, 1, 0x7e, 0 } ++ // (i64) -> ()
        .{ 2, 9, 1, 1, 'm', 2, 'e', 'r', 4, 0, 0 } ++ // import tag
        .{ 5, 3, 1, 0, 1 } ++ .{ 13, 3, 1, 0, 0 } ++ .{ 6, 1, 0 } ++ // memory, tags, globals
        .{ 7, 9, 2, 1, 'a', 4, 0, 1, 'b', 4, 1 }));
    try std.testing.expectEqual(@as(u32, 0), mod.imports[0].desc.tag);
    try std.testing.expectEqualSlices(u32, &.{0}, mod.tags);
    try std.testing.expectEqual(@as(u32, 1), mod.exports[1].desc.tag);
}

test "tag attributes, function signatures, export indices and section order are checked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header = [_]u8{ 0, 0x61, 0x73, 0x6d, 1, 0, 0, 0 };
    const void_type = [_]u8{ 1, 4, 1, 0x60, 0, 0 };
    const tag = [_]u8{ 13, 3, 1, 0, 0 };
    try std.testing.expectError(error.InvalidTagType, parseModule(a, &(header ++ void_type ++ .{ 13, 3, 1, 1, 0 })));
    try std.testing.expectError(error.InvalidTagType, parseModule(a, &(header ++ tag)));
    try std.testing.expectError(error.InvalidTagType, parseModule(a, &(header ++ .{ 1, 5, 1, 0x60, 0, 1, 0x7f } ++ tag)));
    try std.testing.expectError(error.InvalidTagType, parseModule(a, &(header ++ void_type ++ tag ++ .{ 7, 5, 1, 1, 'e', 4, 1 })));
    try std.testing.expectError(error.SectionOutOfOrder, parseModule(a, &(header ++ void_type ++ .{ 6, 1, 0 } ++ tag)));
}

/// Build a synthetic section header + payload into `buf`.
fn pushSection(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    id: u8,
    payload: []const u8,
) !void {
    try buf.append(allocator, id);
    try leb_u32(buf, allocator, @intCast(payload.len));
    try buf.appendSlice(allocator, payload);
}

test "parseModule rejects bad magic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6E, 0x01, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.BadMagic, parseModule(arena.allocator(), &bytes));
}

test "parseModule rejects bad version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x02, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.BadVersion, parseModule(arena.allocator(), &bytes));
}

test "parseModule header-only (empty module)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 };
    const mod = try parseModule(arena.allocator(), &bytes);
    try std.testing.expectEqual(@as(usize, 0), mod.types_.len);
    try std.testing.expectEqual(@as(usize, 0), mod.funcs.len);
    try std.testing.expectEqual(@as(usize, 0), mod.codes.len);
    try std.testing.expect(mod.start == null);
}

test "parseModule simple: 1 type, 1 func, 1 code, 1 export" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, &WASM_MAGIC);
    try buf.appendSlice(gpa, &WASM_VERSION);

    // Type section: 1 functype () -> (i32)  → 60 00 01 7F
    try pushSection(&buf, gpa, 1, &[_]u8{ 0x01, 0x60, 0x00, 0x01, 0x7F });
    // Function section: 1 entry typeidx=0
    try pushSection(&buf, gpa, 3, &[_]u8{ 0x01, 0x00 });
    // Export section: 1 entry "main" func 0
    try pushSection(&buf, gpa, 7, &[_]u8{ 0x01, 0x04, 'm', 'a', 'i', 'n', 0x00, 0x00 });
    // Code section: 1 code, size=4, body={locals=00, expr=41 2A 0B}
    try pushSection(&buf, gpa, 10, &[_]u8{ 0x01, 0x04, 0x00, 0x41, 0x2A, 0x0B });

    const mod = try parseModule(arena.allocator(), buf.items);
    try std.testing.expectEqual(@as(usize, 1), mod.types_.len);
    try std.testing.expectEqual(@as(usize, 1), mod.funcs.len);
    try std.testing.expectEqual(@as(usize, 1), mod.codes.len);
    try std.testing.expectEqual(@as(usize, 1), mod.exports.len);
    try std.testing.expectEqualStrings("main", mod.exports[0].name);
    try std.testing.expectEqual(@as(i32, 42), mod.codes[0].body[0].i32_const);
}

test "parseModule rejects non-custom section out of order" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, &WASM_MAGIC);
    try buf.appendSlice(gpa, &WASM_VERSION);
    // function (3) before type (1)
    try pushSection(&buf, gpa, 3, &[_]u8{0x00});
    try pushSection(&buf, gpa, 1, &[_]u8{0x00});

    try std.testing.expectError(error.SectionOutOfOrder, parseModule(arena.allocator(), buf.items));
}

test "parseModule rejects duplicate non-custom section" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, &WASM_MAGIC);
    try buf.appendSlice(gpa, &WASM_VERSION);
    try pushSection(&buf, gpa, 1, &[_]u8{0x00});
    try pushSection(&buf, gpa, 1, &[_]u8{0x00});

    try std.testing.expectError(error.DuplicateSection, parseModule(arena.allocator(), buf.items));
}

test "parseModule accepts custom sections at arbitrary positions and preserves them" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, &WASM_MAGIC);
    try buf.appendSlice(gpa, &WASM_VERSION);
    // custom before type
    try pushSection(&buf, gpa, 0, &[_]u8{ 0x03, 'z', 'z', 'z', 0xAA });
    try pushSection(&buf, gpa, 1, &[_]u8{0x00});
    // custom between type and function
    try pushSection(&buf, gpa, 0, &[_]u8{ 0x03, 'a', 'a', 'a', 0xBB });
    try pushSection(&buf, gpa, 3, &[_]u8{0x00});

    const mod = try parseModule(arena.allocator(), buf.items);
    try std.testing.expectEqual(@as(usize, 2), mod.customs.len);
    try std.testing.expectEqualStrings("zzz", mod.customs[0].name);
    try std.testing.expectEqualSlices(u8, &[_]u8{0xAA}, mod.customs[0].bytes);
    try std.testing.expectEqualStrings("aaa", mod.customs[1].name);
}

test "parseModule enforces function/code count match" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, &WASM_MAGIC);
    try buf.appendSlice(gpa, &WASM_VERSION);
    // type: 1 functype ()->()
    try pushSection(&buf, gpa, 1, &[_]u8{ 0x01, 0x60, 0x00, 0x00 });
    // function: 2 entries
    try pushSection(&buf, gpa, 3, &[_]u8{ 0x02, 0x00, 0x00 });
    // code: only 1 entry (size=2, body={locals=00, end})
    try pushSection(&buf, gpa, 10, &[_]u8{ 0x01, 0x02, 0x00, 0x0B });

    try std.testing.expectError(error.FuncCodeCountMismatch, parseModule(arena.allocator(), buf.items));
}

test "memory64 and table64 active segments preserve i64 constant offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(a, &(WASM_MAGIC ++ WASM_VERSION));
    try pushSection(&bytes, a, 4, &.{ 1, 0x70, 4, 2 });
    try pushSection(&bytes, a, 5, &.{ 1, 4, 1 });
    try pushSection(&bytes, a, 9, &.{ 1, 0, 0x42, 1, 0x0b, 0 });
    try pushSection(&bytes, a, 11, &.{ 1, 0, 0x42, 0x80, 0x80, 0x80, 0x80, 0x10, 0x0b, 1, 'x' });
    const mod = try parseModule(a, bytes.items);
    try std.testing.expect(mod.memories[0].memory64 and mod.tables[0].limits.memory64);
    try std.testing.expectEqual(1, mod.elements[0].offset[0].i64_const);
    try std.testing.expectEqual(1 << 32, mod.datas[0].offset[0].i64_const);
    try std.testing.expectEqualStrings("x", mod.datas[0].init);
}
