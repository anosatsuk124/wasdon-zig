"""Translate the Wasdon catalog into Zig imports and zero-cost typed members."""
import json
from wasdon_pack import lower_camel, unique, write

SCALARS = {
    "SystemBoolean": "bool", "SystemByte": "u8", "SystemSByte": "i8",
    "SystemChar": "u16", "SystemInt16": "i16", "SystemUInt16": "u16",
    "SystemInt32": "i32", "SystemUInt32": "u32", "SystemInt64": "i64",
    "SystemUInt64": "u64", "SystemSingle": "f32", "SystemDouble": "f64",
}
RESERVED = set("""addrspace align allowzero and anyframe anytype asm async await break
callconv catch comptime const continue defer deinit else enum errdefer error export
extern false fn for if inline linksection noalias noinline nosuspend null opaque or
orelse packed pub resume return struct suspend switch test threadlocal true try union
unreachable usingnamespace var volatile while fromRaw raw asObject cast isValid udonName""".split())


def port_type(p, catalog):
    if p.passing == "value":
        return SCALARS[p.type]
    name = "SystemType" if p.role == "generic" else p.type
    if p.passing == "cell":
        name += "Array"
    handle = catalog.handle_type(name)
    return "t." + (handle.name if handle else "SystemObject")


def raw_value(value, ty):
    if ty.startswith("t."):
        return f"@intFromEnum({value})"
    if ty == "bool":
        return f"@intFromBool({value})"
    if ty in ("u32", "u64"):
        return f"@bitCast({value})"
    return value


def typed_value(value, ty):
    if ty.startswith("t."):
        return f"@enumFromInt({value})"
    if ty == "bool":
        return value + " != 0"
    if ty in ("u32", "u64"):
        return f"@bitCast({value})"
    if ty in ("i8", "i16", "u8", "u16"):
        return f"@intCast({value})"
    return value


def describe(node, catalog):
    args = ", ".join(node.wasm_params)
    return f"sys.{node.symbol}: fn ({args}) callconv(.c) {node.wasm_result or 'void'}"


def generate(catalog, out):
    raw = ['pub const copyString = @extern(*const fn ([*]const u8, usize) callconv(.c) i32, .{ .library_name = "udon.static", .name = "SystemString.__Copy__SystemString__SystemString" });']
    typed = ['const sys = @import("sys.zig");', 'const t = @This();']
    for owner in sorted({v.name for v in catalog.types} | catalog.by_owner.keys()):
        handle = catalog.handle_type(owner)
        typed.append(f"pub const {owner} = " + ("enum(i32) {\n    _," if handle else "struct {"))
        if handle:
            typed.extend([
                f'    pub const udonName = "{owner}";',
                '    pub inline fn fromRaw(v: i32) @This() { return @enumFromInt(v); }',
                '    pub inline fn raw(v: @This()) i32 { return @intFromEnum(v); }',
                '    pub inline fn asObject(v: @This()) t.SystemObject { return v.cast(t.SystemObject); }',
                '    pub inline fn cast(v: @This(), comptime T: type) T { return @enumFromInt(v.raw()); }',
                '    pub inline fn isValid(v: @This()) bool { return sys.VRCSDKBaseUtilities_IsValid__SystemObject__SystemBoolean(v.raw()) != 0; }',
            ])
        nodes = catalog.by_owner.get(owner, [])
        names = unique([n.member_name for n in nodes], lower_camel, RESERVED)
        for n in nodes:
            raw.append(f'pub const {n.symbol} = @extern(*const fn ({", ".join(n.wasm_params)}) callconv(.c) {n.wasm_result or "void"}, .{{ .library_name = "wasdon.v1", .name = {json.dumps(n.name)} }});')
            signature, args = [], []
            for i, p in enumerate(n.params):
                name = "self" if p.role == "receiver" else f"p{i}"
                ty = port_type(p, catalog)
                signature.append(f"{name}: {ty}")
                args.append(raw_value(name, ty))
            ret = port_type(n.result, catalog) if n.result else "void"
            call = f"sys.{n.symbol}({', '.join(args)})"
            typed.append(f"    pub inline fn {names[n.member_name]}({', '.join(signature)}) {ret} {{ return {typed_value(call, ret)}; }}")
        typed.append("};")
    write(out / "sys.zig", "\n".join(raw) + "\n")
    write(out / "typed.zig", "\n".join(typed) + "\n")


def probe(catalog, project):
    lines = ['const sys = @import("wasdon").sys;', 'export fn _start() void {}']
    for start in range(0, len(catalog.externs), 64):
        lines.append(f"export fn Probe{start // 64}() void {{")
        for n in catalog.externs[start:start + 64]:
            args = ", ".join("0.0" if t.startswith("f") else "0" for t in n.wasm_params)
            discard = "_ = " if n.result else ""
            lines.append(f"    {discard}sys.{n.symbol}({args});")
        lines.append("}")
    write(project / "main.zig", "\n".join(lines) + "\n")
