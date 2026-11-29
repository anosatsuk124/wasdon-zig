//! Reference for the `abi` conformance case, written against the bare
//! `wasdon.v1` ABI. `wasdon language conformance` expects every pack's
//! `conformance/abi` project to print exactly what this program prints.
const ext = struct {
    fn f(comptime T: type, comptime name: []const u8) *const T {
        return @extern(*const T, .{ .library_name = "wasdon.v1", .name = name });
    }
};
const log = ext.f(fn (i32) callconv(.c) void, "UnityEngineDebug.__Log__SystemObject__SystemVoid");
const concat = ext.f(fn (i32, i32) callconv(.c) i32, "SystemString.__Concat__SystemString_SystemString__SystemString");
const intToString = ext.f(fn (i32) callconv(.c) i32, "SystemInt32.__ToString__SystemString");
const longToString = ext.f(fn (i64) callconv(.c) i32, "SystemInt64.__ToString__SystemString");
const divRem = ext.f(fn (i32, i32, i32) callconv(.c) i32, "SystemMath.__DivRem__SystemInt32_SystemInt32_SystemInt32Ref__SystemInt32");
const newIntArray = ext.f(fn (i32) callconv(.c) i32, "SystemInt32Array.__ctor__SystemInt32__SystemInt32Array");
const intArrayGet = ext.f(fn (i32, i32) callconv(.c) i32, "SystemInt32Array.__Get__SystemInt32__SystemInt32");
const sqrtf = ext.f(fn (f32) callconv(.c) f32, "UnityEngineMathf.__Sqrt__SystemSingle__SystemSingle");
const roundToInt = ext.f(fn (f32) callconv(.c) i32, "UnityEngineMathf.__RoundToInt__SystemSingle__SystemInt32");
const sqrt = ext.f(fn (f64) callconv(.c) f64, "SystemMath.__Sqrt__SystemDouble__SystemDouble");
const toInt32 = ext.f(fn (f64) callconv(.c) i32, "SystemConvert.__ToInt32__SystemDouble__SystemInt32");
const length = ext.f(fn (i32) callconv(.c) i32, "SystemString.__get_Length__SystemInt32");
const isNullOrEmpty = ext.f(fn (i32) callconv(.c) i32, "SystemString.__IsNullOrEmpty__SystemString__SystemBoolean");
const sendCustomEvent = ext.f(fn (i32, i32) callconv(.c) void, "VRCUdonCommonInterfacesIUdonEventReceiver.__SendCustomEvent__SystemString__SystemVoid");

const copyString = @extern(*const fn ([*]const u8, usize) callconv(.c) i32, .{ .library_name = "udon.static", .name = "SystemString.__Copy__SystemString__SystemString" });
fn field(comptime T: type, comptime name: []const u8) *const fn () callconv(.c) T {
    return @extern(*const fn () callconv(.c) T, .{ .library_name = "wasdon.field", .name = name });
}
fn setter(comptime T: type, comptime name: []const u8) *const fn (T) callconv(.c) void {
    return @extern(*const fn (T) callconv(.c) void, .{ .library_name = "wasdon.field", .name = name });
}
const count = field(i32, "count");
const setCount = setter(i32, "set_count");
const switchOn = field(i32, "switchOn");
const setSwitch = setter(i32, "set_switchOn");
const behaviour = field(i32, "behaviour");

fn str(text: []const u8) i32 {
    return copyString(text.ptr, text.len);
}
fn say(text: []const u8) void {
    log(str(text));
}
fn sayInt(label: []const u8, value: i32) void {
    log(concat(str(label), intToString(value)));
}
fn fib(n: i32) i32 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}

export fn _start() void {
    say("Hello from Wasdon");
    var sum: i32 = 0;
    var i: i32 = 1;
    while (i <= 100) : (i += 1) sum += i;
    sayInt("sum=", sum);
    sayInt("fib(20)=", fib(20));
    const cell = newIntArray(1);
    const q = divRem(31, 4, cell);
    log(concat(concat(str("divrem="), intToString(q)), concat(str(","), intToString(intArrayGet(cell, 0)))));
    sayInt("sqrt=", roundToInt(sqrtf(1764.0)));
    sayInt("len=", length(str("hello")));
    sayInt("empty=", isNullOrEmpty(str("")));
    log(concat(str("i64="), longToString(@as(i64, 1) << 40)));
    sayInt("f64=", toInt32(sqrt(2.0) * 1000000.0));
    sayInt("count=", count());
}

export fn _interact() void {
    setSwitch(@intFromBool(switchOn() == 0));
    setCount(count() + 1);
    log(concat(concat(str("switch="), intToString(switchOn())), concat(str(" count="), intToString(count()))));
}

export fn Ping() void {
    say("ping");
    sendCustomEvent(behaviour(), str("Pong"));
}

export fn Pong() void {
    say("pong");
}
