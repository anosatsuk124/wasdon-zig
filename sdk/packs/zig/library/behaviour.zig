//! Comptime declarations shared by the field imports, metadata and event exports.
const std = @import("std");
const t = @import("typed.zig");

pub const SyncMode = enum { none, manual, continuous };
pub const Interpolation = enum { none, linear, smooth };
pub const Field = struct {
    T: type,
    writable: bool = false,
    public: bool = false,
    sync: ?Interpolation = null,
    udon_name: ?[]const u8 = null,
    initial: union(enum) { unset, this, integer: i64, number: f64, text: []const u8, boolean: bool } = .unset,
};

pub fn typeName(comptime T: type) []const u8 {
    return switch (T) {
        bool => "SystemBoolean",
        i32 => "SystemInt32",
        u32 => "SystemUInt32",
        i64 => "SystemInt64",
        u64 => "SystemUInt64",
        f32 => "SystemSingle",
        f64 => "SystemDouble",
        i8 => "SystemSByte",
        u8 => "SystemByte",
        i16 => "SystemInt16",
        u16 => "SystemUInt16",
        else => T.udonName,
    };
}

fn fieldType(comptime T: type) []const u8 {
    return switch (T) {
        t.VRCUdonCommonInterfacesIUdonEventReceiver => "VRCUdonUdonBehaviour",
        bool => "bool",
        i32 => "int",
        t.UnityEngineGameObject => "gameobject",
        else => typeName(T),
    };
}

fn Accessor(comptime name: []const u8, comptime spec: Field) type {
    const T = spec.T;
    const Raw = switch (T) {
        i64, u64 => i64,
        f32, f64 => T,
        else => i32,
    };
    return struct {
        const getter = @extern(*const fn () callconv(.c) Raw, .{ .library_name = "wasdon.field", .name = name });
        const setter = @extern(*const fn (Raw) callconv(.c) void, .{ .library_name = "wasdon.field", .name = "set_" ++ name });
        pub inline fn get() T {
            const v = getter();
            return switch (T) {
                bool => v != 0,
                u32, u64 => @bitCast(v),
                i8, u8, i16, u16 => @intCast(v),
                i32, i64, f32, f64 => v,
                else => T.fromRaw(v),
            };
        }
        pub inline fn set(v: T) void {
            if (!spec.writable) @compileError("Field is read-only: " ++ name);
            setter(switch (T) {
                bool => @intFromBool(v),
                u32, u64 => @bitCast(v),
                i8, u8, i16, u16, i32, i64, f32, f64 => v,
                else => v.raw(),
            });
        }
    };
}

fn json(comptime v: anytype) []const u8 {
    return std.fmt.comptimePrint("{f}", .{std.json.fmt(v, .{})});
}

/// fields is a named tuple of Field specs, events a named tuple of C-callable functions.
pub fn Behaviour(comptime mode: SyncMode, comptime fields: anytype, comptime events: anytype) type {
    return struct {
        pub fn field(comptime name: []const u8) type {
            return Accessor(name, @field(fields, name));
        }

        const meta = blk: {
            @setEvalBranchQuota(1_000_000);
            var s: []const u8 = "{\"version\":1,\"behaviour\":{\"syncMode\":" ++ json(@tagName(mode)) ++ "},\"fields\":{";
            for (std.meta.fieldNames(@TypeOf(fields)), 0..) |name, i| {
                const f: Field = @field(fields, name);
                s = s ++ (if (i == 0) "" else ",") ++ json(name) ++ ":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":" ++ json(name);
                if (f.writable) s = s ++ ",\"setter\":" ++ json("set_" ++ name);
                s = s ++ "},\"type\":" ++ json(fieldType(f.T)) ++ ",\"export\":" ++ json(f.public);
                if (f.udon_name) |n| s = s ++ ",\"udonName\":" ++ json(n);
                if (f.sync) |interp| s = s ++ ",\"sync\":{\"enabled\":true,\"mode\":" ++ json(@tagName(interp)) ++ "}";
                s = s ++ switch (f.initial) {
                    .unset => "",
                    .this => ",\"default\":\"this\"",
                    inline else => |v| ",\"default\":" ++ json(v),
                } ++ "}";
            }
            s = s ++ "},\"functions\":{";
            for (std.meta.fieldNames(@TypeOf(events)), 0..) |name, i| {
                s = s ++ (if (i == 0) "" else ",") ++ json(name) ++ ":{\"source\":{\"kind\":\"export\",\"name\":" ++ json(name) ++ "},\"label\":" ++ json(name) ++ "}";
            }
            break :blk s ++ "}}";
        };
        fn metaPtr() callconv(.c) usize {
            return @intFromPtr(meta.ptr);
        }
        fn metaLen() callconv(.c) usize {
            return meta.len;
        }

        const imports = blk: {
            var list: []const *const anyopaque = &.{};
            for (std.meta.fieldNames(@TypeOf(fields))) |name| {
                list = list ++ .{@as(*const anyopaque, @ptrCast(field(name).getter))};
                const f: Field = @field(fields, name);
                if (f.writable) list = list ++ .{@as(*const anyopaque, @ptrCast(field(name).setter))};
            }
            break :blk list[0..list.len].*;
        };

        pub fn install() void {
            @export(&metaPtr, .{ .name = "__udon_meta_ptr" });
            @export(&metaLen, .{ .name = "__udon_meta_len" });
            if (imports.len > 0) @export(&imports, .{ .name = "__wasdon_field_imports" });
            for (std.meta.fieldNames(@TypeOf(events))) |name| {
                const Event = struct {
                    fn invoke() callconv(.c) void {
                        @field(events, name)();
                    }
                };
                @export(&Event.invoke, .{ .name = name });
            }
        }
    };
}
