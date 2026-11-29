const w = @import("wasdon");
const t = w.types;
const B = w.Behaviour(.manual, .{
    .count = w.Field{ .T = i32, .initial = .{ .integer = 3 }, .public = true, .writable = true },
    .switchOn = w.Field{ .T = bool, .public = true, .writable = true, .sync = .none },
    .behaviour = w.Field{ .T = w.Self, .initial = .this },
}, .{ ._start = start, ._interact = interact, .Ping = ping, .Pong = pong });
comptime {
    B.install();
}
const count = B.field("count");
const state = B.field("switchOn");

fn labelled(label: []const u8, n: i32) w.String {
    return w.concat(w.str(label), w.intString(n));
}
fn fib(n: i32) i32 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}
fn start() callconv(.c) void {
    w.log("Hello from Wasdon");
    var sum: i32 = 0;
    var i: i32 = 1;
    while (i <= 100) : (i += 1) sum += i;
    w.log(labelled("sum=", sum));
    w.log(labelled("fib(20)=", fib(20)));
    const cell = w.Cell(i32).init();
    const q = t.SystemMath.divRem_SystemInt32_SystemInt32_SystemInt32Ref(31, 4, cell.array);
    w.log(w.concat(labelled("divrem=", q), labelled(",", cell.get())));
    w.log(labelled("sqrt=", w.Mathf.roundToInt(w.Mathf.sqrt(1764))));
    w.log(labelled("len=", w.str("hello").get_Length()));
    w.log(labelled("empty=", @intFromBool(w.String.isNullOrEmpty(w.str("")))));
    w.log(w.concat(w.str("i64="), t.SystemInt64.toString_void(@as(i64, 1) << 40)));
    w.log(labelled("f64=", t.SystemConvert.toInt32_SystemDouble(t.SystemMath.sqrt(2.0) * 1e6)));
    w.log(labelled("count=", count.get()));
}
fn interact() callconv(.c) void {
    state.set(!state.get());
    count.set(count.get() + 1);
    w.log(w.concat(labelled("switch=", @intFromBool(state.get())), labelled(" count=", count.get())));
}
fn ping() callconv(.c) void {
    w.log("ping");
    w.sendCustomEvent(B.field("behaviour").get(), w.str("Pong"));
}
fn pong() callconv(.c) void {
    w.log("pong");
}
