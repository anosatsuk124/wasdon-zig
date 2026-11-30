//! Convert between a typed extern or field and its Wasm scalar representation.
pub inline fn encode(comptime Raw: type, v: anytype) Raw {
    return switch (@TypeOf(v)) {
        bool => @intFromBool(v),
        u32, u64 => @bitCast(v),
        i8, u8, i16, u16, i32, i64, f32, f64 => v,
        else => v.raw(),
    };
}

pub inline fn decode(comptime T: type, v: anytype) T {
    return switch (T) {
        bool => v != 0,
        u32, u64 => @bitCast(v),
        i8, u8, i16, u16 => @intCast(v),
        i32, i64, f32, f64 => v,
        else => T.fromRaw(v),
    };
}
