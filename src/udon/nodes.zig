//! The project-local Udon node catalog and extern-signature parsing.
//!
//! The list is the ground truth for what the Udon VM can call: a program
//! whose `EXTERN` names a signature that is not in it loads, then halts
//! without running any event (`docs/udon_specs.md` §7.4). It also carries
//! `Type_<UdonTypeName>` and `Event_<Name>` entries, which the checker uses
//! to validate data declarations and exported labels.

const std = @import("std");

const header = "# wasdon-nodes-v1\t";
pub const project_path = "Library/Wasdon/udon_nodes.txt";

pub const Catalog = struct {
    text: []const u8 = "",
    version: []const u8 = "",
    rows: []const u8 = "",

    fn split(text: []const u8) !Catalog {
        const end = std.mem.indexOfScalar(u8, text, '\n') orelse return error.InvalidCatalog;
        if (!std.mem.startsWith(u8, text[0..end], header) or end == header.len)
            return error.InvalidCatalog;
        return .{ .text = text, .version = text[header.len..end], .rows = text[end + 1 ..] };
    }

    /// Slices borrow the input, which must outlive all lookups and parsed signatures.
    pub fn parse(text: []const u8) !Catalog {
        const result = try split(text);
        if (result.rows.len == 0 or !std.unicode.utf8ValidateSlice(text) or
            std.mem.indexOfAny(u8, text, "\r\x00") != null) return error.InvalidCatalog;
        var previous: []const u8 = "";
        var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, result.rows, "\n"), '\n');
        while (rows.next()) |row| {
            var fields = std.mem.splitScalar(u8, row, '\t');
            const name = fields.next().?;
            if (std.mem.order(u8, previous, name) != .lt) return error.InvalidCatalog;
            previous = name;
            while (fields.next()) |field| {
                var port = std.mem.splitScalar(u8, field, ':');
                _ = std.meta.stringToEnum(@FieldType(Port, "direction"), port.next().?) orelse return error.InvalidCatalog;
                if (port.next() == null or port.next() == null or port.next() != null) return error.InvalidCatalog;
            }
        }
        return result;
    }
};

/// Set once before using the translator, checker or VM on any thread.
/// Library callers can supply a borrowed Catalog.parse() result directly.
pub var catalog: Catalog = if (@import("builtin").is_test)
    Catalog.split(@embedFile("test_nodes")) catch unreachable
else
    .{};

pub fn loadForProcess(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const path = init.environ_map.get("WASDON_NODE_CATALOG") orelse path: {
        var parent: []const u8 = try std.process.currentPathAlloc(init.io, arena);
        while (true) {
            for ([_][]const u8{ project_path, ".wasdon/udon_nodes.txt" }) |rel| {
                const candidate = try std.fs.path.join(arena, &.{ parent, rel });
                std.Io.Dir.cwd().access(init.io, candidate, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                break :path candidate;
            }
            parent = std.fs.path.dirname(parent) orelse return error.FileNotFound;
        }
    };
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.arena.allocator(), .limited(64 << 20));
    catalog = try Catalog.parse(text);
}

fn nodeName(row: []const u8) []const u8 {
    return row[0 .. std.mem.indexOfScalar(u8, row, '\t') orelse row.len];
}

/// True iff the sorted SDK catalog contains this node name.
pub fn exists(name: []const u8) bool {
    return lookup(name) != null;
}

fn lookup(name: []const u8) ?[]const u8 {
    const list = catalog.rows;
    var lo: usize = 0;
    var hi: usize = list.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const start = if (std.mem.lastIndexOfScalar(u8, list[0..mid], '\n')) |i| i + 1 else 0;
        const end = std.mem.indexOfScalarPos(u8, list, start, '\n') orelse list.len;
        const row = list[start..end];
        switch (std.mem.order(u8, name, nodeName(row))) {
            .eq => return row,
            .lt => hi = start,
            .gt => lo = @min(end + 1, list.len),
        }
    }
    return null;
}

/// The node an import named `raw` calls: `raw` itself if it is a node, or
/// the overload that takes `SystemObject` where `raw` says `SystemString`
/// (`Debug.Log` and friends have no string overload; a string is an
/// object). Null if neither exists. The result is `raw` or lies in `buf`.
pub fn resolveExtern(raw: []const u8, buf: []u8) ?[]const u8 {
    if (exists(raw)) return raw;
    const size = std.mem.replacementSize(u8, raw, "SystemString_", "SystemObject_");
    if (size > buf.len) return null;
    _ = std.mem.replace(u8, raw, "SystemString_", "SystemObject_", buf);
    const widened = buf[0..size];
    // A sole string argument is followed by the "__" before the result.
    if (std.mem.indexOf(u8, widened, "__SystemString__")) |at| @memcpy(widened[at + 2 ..][0.."SystemObject".len], "SystemObject");
    return if (exists(widened)) widened else null;
}

/// The type of the behaviour itself. It has no node — extern signatures
/// call it `VRCUdonCommonInterfacesIUdonEventReceiver` — but the assembler
/// resolves it for variable declarations, and it is the type a
/// self-reference must be declared with (`isThisTarget`).
pub const behaviour_type = "VRCUdonUdonBehaviour";

/// True iff `type_name` can be the type of a variable: a type the node
/// list knows, or the behaviour type.
pub fn isType(type_name: []const u8) bool {
    if (std.mem.eql(u8, type_name, behaviour_type)) return true;
    var buf: [256]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "Type_{s}", .{type_name}) catch return false;
    return exists(key);
}

/// True iff a variable of this type may be initialized with `this`. The
/// assembler accepts `this` for any reference type, but when the behaviour
/// loads, only these types resolve to the owning instance; any other type
/// fails initialization (`docs/udon_specs.md` §4.6).
pub fn isThisTarget(type_name: []const u8) bool {
    const targets = [_][]const u8{ "UnityEngineGameObject", "UnityEngineTransform", behaviour_type, "UnityEngineObject" };
    for (targets) |t| if (std.mem.eql(u8, type_name, t)) return true;
    return false;
}

/// True iff `label` is a standard event label (`_start`, `_onPlayerJoined`,
/// …): the node list has `Event_<Name>` where `<Name>` is the label with the
/// underscore dropped and the first letter upper-cased
/// (`docs/udon_specs.md` §8.2).
pub fn isStandardEvent(label: []const u8) bool {
    if (label.len < 2 or label[0] != '_') return false;
    var buf: [128]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "Event_{c}{s}", .{ std.ascii.toUpper(label[1]), label[2..] }) catch return false;
    return exists(key);
}

pub const void_type = "SystemVoid";

pub const Arg = struct {
    /// Udon type name with any `Ref` suffix removed.
    type_name: []const u8,
    /// The signature marked this parameter `ref`/`out`.
    is_ref: bool = false,
};

pub const Port = struct {
    name: []const u8,
    type: []const u8,
    direction: enum { in, in_out, out },
    role: enum { receiver, argument, generic, result, event },
    wasm: enum { i32, i64, f32, f64 },
    passing: enum { value, handle, cell },
};

pub const AbiType = enum {
    i32,
    i64,
    f32,
    f64,
    boolean,
    narrow,
    uint32,
    uint64,
    handle,

    pub fn of(name: []const u8) AbiType {
        const types = std.StaticStringMap(AbiType).initComptime(.{
            .{ "SystemInt32", .i32 },     .{ "SystemInt64", .i64 },     .{ "SystemSingle", .f32 },      .{ "SystemDouble", .f64 },
            .{ "SystemUInt32", .uint32 }, .{ "SystemUInt64", .uint64 }, .{ "SystemBoolean", .boolean }, .{ "SystemByte", .narrow },
            .{ "SystemSByte", .narrow },  .{ "SystemInt16", .narrow },  .{ "SystemUInt16", .narrow },   .{ "SystemChar", .narrow },
        });
        return types.get(name) orelse .handle;
    }

    fn wasm(self: AbiType) @FieldType(Port, "wasm") {
        return switch (self) {
            .f32 => .f32,
            .f64 => .f64,
            .i64, .uint64 => .i64,
            else => .i32,
        };
    }
};

fn portOf(text: []const u8, first: bool, generic: bool, event: bool) Port {
    var parts = std.mem.splitScalar(u8, text, ':');
    const direction = std.meta.stringToEnum(@FieldType(Port, "direction"), parts.next().?).?;
    const name = parts.next().?;
    const t = parts.next().?;
    const eq = std.mem.eql;
    const cell = direction == .in_out;
    const ty = AbiType.of(t);
    return .{
        .name = name,
        .type = t,
        .direction = direction,
        .role = if (event) .event else if (direction == .out) .result else if (first and eq(u8, name, "instance")) .receiver else if (generic and eq(u8, t, "SystemType")) .generic else .argument,
        .wasm = if (cell) .i32 else ty.wasm(),
        .passing = if (cell) .cell else if (ty == .handle) .handle else .value,
    };
}

/// Ordered SDK operand ports, including receivers and every out/ref operand.
pub const Ports = struct {
    fields: std.mem.SplitIterator(u8, .scalar),
    first: bool = true,
    generic: bool,

    pub fn next(self: *Ports) ?Port {
        const field = self.fields.next() orelse return null;
        const port = portOf(field, self.first, self.generic, false);
        self.first = false;
        return port;
    }
};

pub fn ports(name: []const u8) ?Ports {
    var fields = std.mem.splitScalar(u8, lookup(name) orelse return null, '\t');
    _ = fields.next();
    return .{ .fields = fields, .generic = genericName(name) };
}

fn genericName(name: []const u8) bool {
    const dot = std.mem.indexOf(u8, name, ".__") orelse return false;
    const method_end = std.mem.indexOfPos(u8, name, dot + 3, "__") orelse return false;
    var tokens = std.mem.tokenizeScalar(u8, name[method_end..], '_');
    while (tokens.next()) |token| if (isTypeParam(token)) return true;
    return false;
}

pub fn writeCatalog(out: *std.Io.Writer, args: []const []const u8) !u8 {
    if (args.len != 2) return 1;
    const limit = try std.fmt.parseInt(usize, args[1], 10);
    try out.writeAll("{\"abi\":\"wasdon.v1\",\"sdkVersion\":");
    try std.json.Stringify.value(catalog.version, .{}, out);
    try out.writeAll(",\"nodes\":[");
    var rows = std.mem.tokenizeScalar(u8, catalog.rows, '\n');
    var count: usize = 0;
    while (rows.next()) |row| {
        var fields = std.mem.splitScalar(u8, row, '\t');
        const name = fields.next().?;
        const event = std.mem.startsWith(u8, name, "Event_");
        const is_extern = std.mem.indexOf(u8, name, ".__") != null;
        if (!event and !is_extern and !std.mem.startsWith(u8, name, "Type_")) continue;
        if (std.ascii.findIgnoreCase(name, args[0]) == null) continue;
        if (count > 0) try out.writeByte(',');
        var json: std.json.Stringify = .{ .writer = out };
        try json.beginObject();
        try json.objectField("name");
        try json.write(name);
        try json.objectField("kind");
        try json.write(@as([]const u8, if (event) "event" else if (is_extern) "extern" else "type"));
        try json.objectField("ports");
        try json.beginArray();
        var first = true;
        while (fields.next()) |field| {
            try json.write(portOf(field, first, genericName(name), event));
            first = false;
        }
        try json.endArray();
        try json.endObject();
        count += 1;
        if (limit != 0 and count == limit) break;
    }
    try out.writeAll("]}\n");
    return 0;
}

/// A parsed `<Type>.__<method>__<args>__<ret>` signature
/// (`docs/udon_specs.md` §7). All slices alias the input string.
pub const Signature = struct {
    raw: []const u8,
    type_name: []const u8,
    method: []const u8,
    args_buf: [max_args]Arg = undefined,
    args_len: u8 = 0,
    ret: []const u8,
    receiver: ?[]const u8 = null,
    sdk_definition: bool = false,
    generic: bool = false,

    pub const max_args = 16;

    pub fn args(self: *const Signature) []const Arg {
        return self.args_buf[0..self.args_len];
    }

    pub fn returnsValue(self: *const Signature) bool {
        return !std.mem.eql(u8, self.ret, void_type);
    }

    /// Heap indices the VM pops for this extern when it is static: one per
    /// argument plus the trailing return slot. An instance method pops one
    /// more (the leading `this`), identified by the SDK receiver port.
    pub fn staticParamCount(self: *const Signature) u32 {
        return @as(u32, self.args_len) + @intFromBool(self.returnsValue());
    }

    /// Signatures with open type parameters (`T`, `TArray`, `IEnumerableT`)
    /// take hidden `SystemType` arguments (`docs/udon_specs.md` §7.4).
    pub fn isGeneric(self: *const Signature) bool {
        if (self.generic) return true;
        if (isTypeParam(self.ret)) return true;
        for (self.args()) |a| if (isTypeParam(a.type_name)) return true;
        return false;
    }

    /// Methods that are static by construction. Everything else may be
    /// either; callers decide from the argument count they were given.
    pub fn isKnownStatic(self: *const Signature) bool {
        if (self.sdk_definition) return self.receiver == null;
        return std.mem.eql(u8, self.method, "ctor") or std.mem.startsWith(u8, self.method, "op_");
    }
};

fn isTypeParam(t: []const u8) bool {
    return std.mem.eql(u8, t, "T") or std.mem.eql(u8, t, "TArray") or std.mem.eql(u8, t, "IEnumerableT") or std.mem.eql(u8, t, "ListT");
}

/// Parse an extern signature. Returns null when `name` does not have the
/// signature shape at all (plain import names such as `print`).
pub fn parseSignature(name: []const u8) ?Signature {
    const dot = std.mem.indexOf(u8, name, ".__") orelse return null;
    const type_name = name[0..dot];
    if (type_name.len == 0 or !std.ascii.isAlphabetic(type_name[0])) return null;
    const body = name[dot + 3 ..];

    // body = method "__" [args "__"] ret. The method never contains "__";
    // an empty args segment (`__ctor____T`) means no arguments.
    const m_end = std.mem.indexOf(u8, body, "__") orelse return null;
    const method = body[0..m_end];
    if (method.len == 0) return null;
    const tail = body[m_end + 2 ..];
    var sig: Signature = .{ .raw = name, .type_name = type_name, .method = method, .ret = tail };
    if (lookup(name)) |row| {
        var fields = std.mem.splitScalar(u8, row, '\t');
        _ = fields.next();
        sig.sdk_definition = true;
        sig.ret = void_type;
        sig.generic = genericName(name);
        var first = true;
        while (fields.next()) |field| {
            const port = portOf(field, first, sig.generic, false);
            first = false;
            switch (port.role) {
                .receiver => sig.receiver = port.type,
                .result => sig.ret = port.type,
                else => {
                    if (sig.args_len == Signature.max_args) return null;
                    sig.args_buf[sig.args_len] = .{ .type_name = port.type, .is_ref = port.passing == .cell };
                    sig.args_len += 1;
                },
            }
        }
        return sig;
    }
    if (std.mem.lastIndexOf(u8, tail, "__")) |r| {
        sig.ret = tail[r + 2 ..];
        const args_text = tail[0..r];
        if (args_text.len != 0 and !std.mem.eql(u8, args_text, void_type)) {
            if (!splitArgs(&sig, args_text)) return null;
        }
    }
    if (sig.ret.len == 0) return null;
    return sig;
}

/// Split `T1_T2_…`. Udon type names may themselves contain `_`
/// (`TMProTMP_Text`), so a token that is not a known type is joined with the
/// following ones until it is.
fn splitArgs(sig: *Signature, text: []const u8) bool {
    var start: usize = 0;
    while (start < text.len) {
        var end = std.mem.indexOfScalarPos(u8, text, start, '_') orelse text.len;
        while (end < text.len and !isArgType(text[start..end])) {
            end = std.mem.indexOfScalarPos(u8, text, end + 1, '_') orelse text.len;
        }
        const tok = text[start..end];
        if (tok.len == 0 or sig.args_len == Signature.max_args) return false;
        const base = if (std.mem.endsWith(u8, tok, "Ref")) tok[0 .. tok.len - 3] else tok;
        const is_ref = base.len != tok.len and isArgType(base);
        sig.args_buf[sig.args_len] = .{ .type_name = if (is_ref) base else tok, .is_ref = is_ref };
        sig.args_len += 1;
        start = end + 1;
    }
    return true;
}

fn isArgType(tok: []const u8) bool {
    if (isTypeParam(tok) or isType(tok)) return true;
    return std.mem.endsWith(u8, tok, "Ref") and tok.len > 3 and isArgType(tok[0 .. tok.len - 3]);
}

// ------------------------------- tests -------------------------------

const testing = std.testing;

test "exists: first, last and middle entries" {
    try testing.expect(exists("Block"));
    try testing.expect(exists("SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32"));
    try testing.expect(exists("SystemBuffer.__BlockCopy__SystemArray_SystemInt32_SystemArray_SystemInt32_SystemInt32__SystemVoid"));
    try testing.expect(!exists("SystemInt32.__op_Modulus__SystemInt32_SystemInt32__SystemInt32"));
    try testing.expect(!exists(""));
    const last_start = std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, catalog.rows, "\n"), '\n').? + 1;
    try testing.expect(exists(nodeName(std.mem.trimEnd(u8, catalog.rows[last_start..], "\n"))));
}

test "types and events" {
    try testing.expect(isType("SystemInt32"));
    try testing.expect(isType("SystemByteArray"));
    try testing.expect(isType("UnityEngineTransform"));
    try testing.expect(!isType("SystemNope"));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("UnityEngineDebug.__Log__SystemObject__SystemVoid", resolveExtern("UnityEngineDebug.__Log__SystemString__SystemVoid", &buf).?);
    try testing.expectEqualStrings("SystemInt32.__Parse__SystemString__SystemInt32", resolveExtern("SystemInt32.__Parse__SystemString__SystemInt32", &buf).?);
    try testing.expect(resolveExtern("env.spawn_worker", &buf) == null);
    try testing.expect(isType(behaviour_type));
    try testing.expect(isThisTarget("UnityEngineTransform"));
    try testing.expect(isThisTarget(behaviour_type));
    // The interface extern signatures use is not something `this` resolves to.
    try testing.expect(!isThisTarget("VRCUdonCommonInterfacesIUdonEventReceiver"));
    try testing.expect(!isThisTarget("SystemObject"));
    try testing.expect(isStandardEvent("_start"));
    try testing.expect(isStandardEvent("_onPlayerJoined"));
    try testing.expect(!isStandardEvent("_notAnEvent"));
    try testing.expect(!isStandardEvent("Custom"));
}

test "parse binary operator" {
    const s = parseSignature("SystemInt32.__op_Addition__SystemInt32_SystemInt32__SystemInt32").?;
    try testing.expectEqualStrings("SystemInt32", s.type_name);
    try testing.expectEqualStrings("op_Addition", s.method);
    try testing.expectEqual(@as(usize, 2), s.args().len);
    try testing.expectEqualStrings("SystemInt32", s.ret);
    try testing.expectEqual(@as(u32, 3), s.staticParamCount());
    try testing.expect(s.isKnownStatic());
}

test "parse getter without an argument section" {
    const s = parseSignature("UnityEngineTime.__get_deltaTime__SystemSingle").?;
    try testing.expectEqualStrings("get_deltaTime", s.method);
    try testing.expectEqual(@as(usize, 0), s.args().len);
    try testing.expectEqualStrings("SystemSingle", s.ret);
}

test "parse explicit void and empty argument lists" {
    const a = parseSignature("UnityEngineTexture2D.__Apply__SystemVoid").?;
    try testing.expectEqual(@as(usize, 0), a.args().len);
    try testing.expect(!a.returnsValue());
    const b = parseSignature("SystemObject.__ctor____SystemObject").?;
    try testing.expectEqual(@as(usize, 0), b.args().len);
    try testing.expectEqualStrings("SystemObject", b.ret);
}

test "parse ref argument" {
    const s = parseSignature("SystemMath.__DivRem__SystemInt64_SystemInt64_SystemInt64Ref__SystemInt64").?;
    try testing.expectEqual(@as(usize, 3), s.args().len);
    try testing.expect(s.args()[2].is_ref);
    try testing.expectEqualStrings("SystemInt64", s.args()[2].type_name);
    try testing.expect(!s.args()[0].is_ref);
}

test "parse argument type containing an underscore" {
    const s = parseSignature("TMProTMP_Text.__set_text__SystemString__SystemVoid").?;
    try testing.expectEqualStrings("TMProTMP_Text", s.type_name);
    try testing.expectEqual(@as(usize, 1), s.args().len);
}

test "generic signatures are flagged" {
    try testing.expect(parseSignature("UnityEngineComponent.__GetComponent__T").?.isGeneric());
    try testing.expect(!parseSignature("UnityEngineDebug.__Log__SystemObject__SystemVoid").?.isGeneric());
}

test "non-signatures are rejected" {
    try testing.expect(parseSignature("print") == null);
    try testing.expect(parseSignature("udon.self") == null);
    try testing.expect(parseSignature("A.__b") == null);
}

test "every extern-shaped node parses" {
    var it = std.mem.splitScalar(u8, catalog.rows, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, ".__") == null) continue;
        const s = parseSignature(nodeName(line)) orelse {
            std.debug.print("unparsed node: {s}\n", .{line});
            return error.TestUnexpectedResult;
        };
        try testing.expect(s.ret.len > 0);
        n += 1;
    }
    try testing.expect(n > 0);
}

test "catalog rejects invalid ports and unsorted rows" {
    try testing.expectError(error.InvalidCatalog, Catalog.parse(header ++ "test\nA\tsideways:x:T\n"));
    try testing.expectError(error.InvalidCatalog, Catalog.parse(header ++ "test\nB\nA\n"));
}
