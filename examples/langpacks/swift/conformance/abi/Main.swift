// Wasdon Swift ABI Conformance Program.
// Exercises strings, recursion, cells (ref/out), math, 64-bit ints, doubles,
// fields, synced booleans, and custom events using Layer 2 & Layer 3 APIs.

@inline(__always)
func logInt(_ label: StaticString, _ value: Int32) {
    Udon.log(Udon.str(label) + value.toUdonString())
}

@inline(never)
func fib(_ n: Int32) -> Int32 {
    if n < 2 { return n }
    return fib(n &- 1) &+ fib(n &- 2)
}

@_expose(wasm, "_start")
@_cdecl("_start")
public func _start() {
    Udon.log("Hello from Wasdon")

    var sum: Int32 = 0
    var i: Int32 = 1
    while i <= 100 {
        sum &+= i
        i &+= 1
    }
    logInt("sum=", sum)
    logInt("fib(20)=", fib(20))

    let remCell = Cell<Int32>.make()
    let q = Udon.divRem(31, 4, remainder: remCell)
    Udon.log(
        Udon.concat(
            Udon.str("divrem="),
            q.toUdonString(),
            Udon.str(","),
            remCell.value.toUdonString()
        )
    )

    logInt("sqrt=", Udon.roundToInt(Udon.sqrt(Float(1764.0))))
    logInt("len=", Udon.str("hello").length)
    logInt("empty=", Udon.str("").isNullOrEmpty ? 1 : 0)

    let big: Int64 = Int64(1) << 40
    Udon.log(Udon.str("i64=") + big.toUdonString())

    logInt("f64=", Udon.toInt32(Udon.sqrt(Double(2.0)) * 1_000_000.0))
    logInt("count=", Fields.count)
}

@_expose(wasm, "_interact")
@_cdecl("_interact")
public func _interact() {
    Fields.switchOn = !Fields.switchOn
    Fields.count = Fields.count &+ 1
    let sw: Int32 = Fields.switchOn ? 1 : 0
    Udon.log(
        Udon.concat(
            Udon.str("switch="),
            sw.toUdonString(),
            Udon.str(" count="),
            Fields.count.toUdonString()
        )
    )
}

@_expose(wasm, "Ping")
@_cdecl("Ping")
public func Ping() {
    Udon.log("ping")
    Fields.behaviour.sendCustomEvent("Pong")
}

@_expose(wasm, "Pong")
@_cdecl("Pong")
public func Pong() {
    Udon.log("pong")
}
