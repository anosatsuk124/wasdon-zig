//! Decoders for the primitive type encodings of WASM Core 1.
//!
//! Coverage (per docs/w3c_wasm_binary_format_note.md):
//!   * ValType            (§ Value Types)
//!   * ResultType         (§ Result Types)
//!   * FuncType           (§ Function Types)
//!   * Limits             (§ Limits)
//!   * MemType / TableType (§ Memory / Table Types)
//!   * GlobalType         (§ Global Types)
//!   * Name               (§ Names — UTF-8 validated)
//!   * BlockType          (§ blocktype — encoded as s33)
//!
//! Every function leaves the reader's cursor positioned immediately past the
//! decoded value when successful, or at an undefined position on error.

const std = @import("std");
const errors = @import("errors.zig");
const Reader = @import("reader.zig").Reader;
const leb128 = @import("leb128.zig");

pub const ValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
    v128 = 0x7B,
    funcref = 0x70,
    externref = 0x6F,

    exnref = 0x69,
    /// (ref exn), encoded as 0x64 followed by the exn heap type.
    exnref_nonnull = 0x64,

    pub fn accepts(expected: ValType, actual: ValType) bool {
        return expected == actual or (expected == .exnref and actual == .exnref_nonnull);
    }

    pub fn isRef(self: ValType) bool {
        return self == .funcref or self == .externref or self == .exnref or self == .exnref_nonnull;
    }

    pub fn isNum(self: ValType) bool {
        return self != .v128 and !self.isRef();
    }
};

pub fn decodeValType(r: *Reader) errors.ParseError!ValType {
    const b = try r.readByte();
    return switch (b) {
        0x7F => .i32,
        0x7E => .i64,
        0x7D => .f32,
        0x7C => .f64,
        0x7B => .v128,
        0x70 => .funcref,
        0x6F => .externref,
        0x69 => .exnref,
        0x63, 0x64 => if (try r.readByte() == 0x69)
            (if (b == 0x63) ValType.exnref else ValType.exnref_nonnull)
        else
            error.InvalidValType,
        else => error.InvalidValType,
    };
}

pub fn decodeResultType(allocator: std.mem.Allocator, r: *Reader) errors.ParseError![]ValType {
    const n = try leb128.readULEB128(u32, r);
    if (n > r.remaining()) return error.UnexpectedEof;
    const out = try allocator.alloc(ValType, n);
    errdefer allocator.free(out);
    for (out) |*v| v.* = try decodeValType(r);
    return out;
}

pub const FuncType = struct {
    params: []const ValType,
    results: []const ValType,
};

pub fn decodeFuncType(allocator: std.mem.Allocator, r: *Reader) errors.ParseError!FuncType {
    const tag = try r.readByte();
    if (tag != 0x60) return error.MalformedFuncType;
    const params = try decodeResultType(allocator, r);
    errdefer allocator.free(params);
    const results = try decodeResultType(allocator, r);
    return .{ .params = params, .results = results };
}

pub const Limits = struct {
    min: u64,
    max: ?u64,
    /// Threads proposal: the memory may be shared between agents.
    shared: bool = false,
    /// Memory64 and table64 use i64 operands and u64 binary limits.
    memory64: bool = false,
};

pub fn decodeLimits(r: *Reader) errors.ParseError!Limits {
    const flags = try r.readByte();
    if (flags > 0x07) return error.MalformedLimits;
    const wide = flags & 4 != 0;
    const min = try readLimit(r, wide);
    const max = if (flags & 1 != 0) try readLimit(r, wide) else null;
    return .{ .min = min, .max = max, .shared = flags & 2 != 0, .memory64 = wide };
}

fn readLimit(r: *Reader, wide: bool) errors.ParseError!u64 {
    return if (wide) leb128.readULEB128(u64, r) else try leb128.readULEB128(u32, r);
}

pub const MemType = Limits;

pub fn decodeMemType(r: *Reader) errors.ParseError!MemType {
    return decodeLimits(r);
}

pub const RefType = enum(u8) {
    funcref = 0x70,
    externref = 0x6F,
    exnref = 0x69,

    pub fn valType(self: RefType) ValType {
        return @enumFromInt(@intFromEnum(self));
    }
};

pub const ElemType = RefType;

pub fn decodeRefType(r: *Reader) errors.ParseError!RefType {
    return switch (try r.readByte()) {
        0x69 => .exnref,
        0x70 => .funcref,
        0x6F => .externref,
        else => error.InvalidElemType,
    };
}

pub const TableType = struct {
    elem: ElemType,
    limits: Limits,
};

pub fn decodeTableType(r: *Reader) errors.ParseError!TableType {
    const e = try decodeRefType(r);
    const limits = try decodeLimits(r);
    return .{ .elem = e, .limits = limits };
}

pub const Mutability = enum(u8) {
    immutable = 0x00,
    mutable = 0x01,
};

pub const GlobalType = struct {
    valtype: ValType,
    mut: Mutability,
};

pub fn decodeGlobalType(r: *Reader) errors.ParseError!GlobalType {
    const vt = try decodeValType(r);
    const mb = try r.readByte();
    const mut: Mutability = switch (mb) {
        0x00 => .immutable,
        0x01 => .mutable,
        else => return error.MalformedMut,
    };
    return .{ .valtype = vt, .mut = mut };
}

/// name := vec(byte); the bytes must be valid UTF-8. Returned slice aliases
/// the reader's underlying buffer — the caller does not own it.
pub fn decodeName(r: *Reader) errors.ParseError![]const u8 {
    const n = try leb128.readULEB128(u32, r);
    const bytes = try r.readBytes(n);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8Name;
    return bytes;
}

pub const BlockType = union(enum) {
    empty,
    value: ValType,
    /// Multi-value block signature in the type section, encoded as a
    /// non-negative s33 and stored as a u32 like other indices.
    type_index: u32,
};

pub fn decodeBlockType(r: *Reader) errors.ParseError!BlockType {
    // Core 1 blocktype is encoded as s33: negative values denote the single
    // `empty` marker (0x40 → -64) or a valtype (e.g. 0x7F → -1, ...).
    // Non-negative s33 values are a typeidx in the binary format.
    // We peek the first byte to disambiguate the common short forms quickly.
    const first = try r.peekByte();
    if (first == 0x40) {
        _ = try r.readByte();
        return .empty;
    }
    switch (first) {
        0x7F, 0x7E, 0x7D, 0x7C, 0x7B, 0x69, 0x63, 0x64, 0x70, 0x6F => {
            const vt = try decodeValType(r);
            return .{ .value = vt };
        },
        else => {},
    }
    // Otherwise: positive s33 typeidx.
    const raw = try leb128.readSLEB128(i33, r);
    if (raw < 0) return error.InvalidBlockType;
    return .{ .type_index = @intCast(raw) };
}

// ---------------- tests ----------------

fn mk(bytes: []const u8) Reader {
    return Reader.init(bytes);
}

test "decodeValType all four" {
    var r1 = mk(&[_]u8{0x7F});
    try std.testing.expectEqual(ValType.i32, try decodeValType(&r1));
    var r2 = mk(&[_]u8{0x7E});
    try std.testing.expectEqual(ValType.i64, try decodeValType(&r2));
    var r3 = mk(&[_]u8{0x7D});
    try std.testing.expectEqual(ValType.f32, try decodeValType(&r3));
    var r4 = mk(&[_]u8{0x7C});
    try std.testing.expectEqual(ValType.f64, try decodeValType(&r4));
}

test "decodeValType rejects unknown byte" {
    var r = mk(&[_]u8{0x6E});
    try std.testing.expectError(error.InvalidValType, decodeValType(&r));
}

test "reference types in value, block and table positions" {
    for ([_]RefType{ .funcref, .externref }) |ty| {
        const byte = @intFromEnum(ty);
        var r = mk(&.{ byte, byte, byte, 0, 1 });
        const vt = try decodeValType(&r);
        try std.testing.expect(vt.isRef() and !vt.isNum());
        try std.testing.expectEqual(ty.valType(), vt);
        try std.testing.expectEqual(vt, (try decodeBlockType(&r)).value);
        try std.testing.expectEqual(ty, (try decodeTableType(&r)).elem);
    }
    try std.testing.expect(ValType.i32.isNum());
    try std.testing.expect(!ValType.v128.isNum() and !ValType.v128.isRef());
}

test "decodeFuncType empty signature" {
    // 0x60 00 00 → functype with no params and no results
    var r = mk(&[_]u8{ 0x60, 0x00, 0x00 });
    const ft = try decodeFuncType(std.testing.allocator, &r);
    defer std.testing.allocator.free(ft.params);
    defer std.testing.allocator.free(ft.results);
    try std.testing.expectEqual(@as(usize, 0), ft.params.len);
    try std.testing.expectEqual(@as(usize, 0), ft.results.len);
}

test "decodeFuncType (i32 i32) -> (i32)" {
    // 0x60 02 7F 7F 01 7F
    var r = mk(&[_]u8{ 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F });
    const ft = try decodeFuncType(std.testing.allocator, &r);
    defer std.testing.allocator.free(ft.params);
    defer std.testing.allocator.free(ft.results);
    try std.testing.expectEqualSlices(ValType, &[_]ValType{ .i32, .i32 }, ft.params);
    try std.testing.expectEqualSlices(ValType, &[_]ValType{.i32}, ft.results);
}

test "decodeFuncType rejects missing 0x60 tag" {
    var r = mk(&[_]u8{ 0x61, 0x00, 0x00 });
    try std.testing.expectError(error.MalformedFuncType, decodeFuncType(std.testing.allocator, &r));
}

test "decodeLimits min only" {
    var r = mk(&[_]u8{ 0x00, 0x01 });
    const l = try decodeLimits(&r);
    try std.testing.expectEqual(@as(u32, 1), l.min);
    try std.testing.expect(l.max == null);
}

test "decodeLimits min + max" {
    var r = mk(&[_]u8{ 0x01, 0x01, 0x10 });
    const l = try decodeLimits(&r);
    try std.testing.expectEqual(@as(u32, 1), l.min);
    try std.testing.expectEqual(@as(u32, 16), l.max.?);
}

test "decodeLimits rejects bad tag" {
    var r = mk(&[_]u8{ 0x08, 0x01 });
    try std.testing.expectError(error.MalformedLimits, decodeLimits(&r));
}

test "64-bit limits decode all combinations of maximum and shared" {
    for (4..8) |flags| {
        const bytes = [_]u8{@intCast(flags)} ++ [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x10 } ++ [_]u8{ 0x81, 0x80, 0x80, 0x80, 0x10 };
        var r = mk(if (flags & 1 != 0) &bytes else bytes[0..6]);
        const l = try decodeLimits(&r);
        try std.testing.expect(l.memory64 and r.eof());
        try std.testing.expectEqual(flags & 2 != 0, l.shared);
        try std.testing.expectEqual(1 << 32, l.min);
        try std.testing.expectEqual(if (flags & 1 != 0) @as(?u64, (1 << 32) + 1) else null, l.max);
    }
}

test "decodeLimits reads the shared flag" {
    var r = mk(&[_]u8{ 0x03, 0x0F, 0x80, 0x80, 0x04 });
    const l = try decodeLimits(&r);
    try std.testing.expect(l.shared);
    try std.testing.expectEqual(@as(u32, 15), l.min);
    try std.testing.expectEqual(@as(u32, 65536), l.max.?);
}

test "decodeTableType funcref" {
    var r = mk(&[_]u8{ 0x70, 0x00, 0x01 });
    const t = try decodeTableType(&r);
    try std.testing.expectEqual(ElemType.funcref, t.elem);
    try std.testing.expectEqual(@as(u32, 1), t.limits.min);
}

test "decodeTableType rejects unknown reference type" {
    var r = mk(&[_]u8{ 0x6E, 0x00, 0x01 });
    try std.testing.expectError(error.InvalidElemType, decodeTableType(&r));
}

test "decodeGlobalType immutable i32" {
    var r = mk(&[_]u8{ 0x7F, 0x00 });
    const g = try decodeGlobalType(&r);
    try std.testing.expectEqual(ValType.i32, g.valtype);
    try std.testing.expectEqual(Mutability.immutable, g.mut);
}

test "decodeGlobalType mutable f64" {
    var r = mk(&[_]u8{ 0x7C, 0x01 });
    const g = try decodeGlobalType(&r);
    try std.testing.expectEqual(ValType.f64, g.valtype);
    try std.testing.expectEqual(Mutability.mutable, g.mut);
}

test "decodeGlobalType rejects bad mut" {
    var r = mk(&[_]u8{ 0x7F, 0x02 });
    try std.testing.expectError(error.MalformedMut, decodeGlobalType(&r));
}

test "decodeName ascii" {
    // 5 'h' 'e' 'l' 'l' 'o'
    var r = mk(&[_]u8{ 0x05, 'h', 'e', 'l', 'l', 'o' });
    const s = try decodeName(&r);
    try std.testing.expectEqualStrings("hello", s);
}

test "decodeName utf8 multibyte" {
    // "日" is E6 97 A5, 3 bytes.
    var r = mk(&[_]u8{ 0x03, 0xE6, 0x97, 0xA5 });
    const s = try decodeName(&r);
    try std.testing.expectEqualStrings("日", s);
}

test "decodeName rejects invalid utf8" {
    // 0xC3 alone is the start of a 2-byte sequence but here it has no
    // continuation byte — invalid UTF-8.
    var r = mk(&[_]u8{ 0x01, 0xC3 });
    try std.testing.expectError(error.InvalidUtf8Name, decodeName(&r));
}

test "decodeBlockType empty (0x40)" {
    var r = mk(&[_]u8{0x40});
    const bt = try decodeBlockType(&r);
    try std.testing.expect(bt == .empty);
}

test "decodeBlockType single valtype" {
    var r = mk(&[_]u8{0x7F});
    const bt = try decodeBlockType(&r);
    switch (bt) {
        .value => |vt| try std.testing.expectEqual(ValType.i32, vt),
        else => try std.testing.expect(false),
    }
}

test "decodeBlockType typeidx positive" {
    // typeidx 3, encoded as positive s33: 0x03 (single byte, fits 6 bits).
    var r = mk(&[_]u8{0x03});
    const bt = try decodeBlockType(&r);
    switch (bt) {
        .type_index => |idx| try std.testing.expectEqual(@as(u32, 3), idx),
        else => try std.testing.expect(false),
    }
}

test "decodeBlockType typeidx multi-byte" {
    // typeidx 128 → positive s33 encoding: 80 01
    var r = mk(&[_]u8{ 0x80, 0x01 });
    const bt = try decodeBlockType(&r);
    switch (bt) {
        .type_index => |idx| try std.testing.expectEqual(@as(u32, 128), idx),
        else => try std.testing.expect(false),
    }
}
