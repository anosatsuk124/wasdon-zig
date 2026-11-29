package main

import "wasdon/bindings/udon"

//wasdon:behaviour
type AbiBehaviour struct {
	Count     int32              `udon:"count,export,default=3,setter"`
	SwitchOn  bool               `udon:"switchOn,export,sync=none,setter"`
	Behaviour udon.UdonBehaviour `udon:"behaviour,default=this"`
}

func sayInt(label string, value int32) {
	udon.Log(udon.Concat(udon.Str(label), udon.Int32String(value)))
}

func fib(n int32) int32 {
	if n < 2 {
		return n
	}
	return fib(n-1) + fib(n-2)
}

//export _start
func _start() {
	udon.LogStr("Hello from Wasdon")

	var sum int32
	for i := int32(1); i <= 100; i++ {
		sum += i
	}
	sayInt("sum=", sum)
	sayInt("fib(20)=", fib(20))

	q, r := udon.DivRem(31, 4)
	udon.Log(udon.Concat4(udon.Str("divrem="), udon.Int32String(q), udon.Str(","), udon.Int32String(r)))

	sayInt("sqrt=", udon.RoundToInt(udon.Sqrtf(1764.0)))
	sayInt("len=", udon.Str("hello").Get_Length())
	sayInt("empty=", udon.BoolToInt32(udon.IsNullOrEmpty(udon.Str(""))))

	udon.Log(udon.Concat(udon.Str("i64="), udon.Int64String(int64(1)<<40)))
	sayInt("f64=", udon.ToInt32(udon.Sqrt(2.0)*1000000.0))
	sayInt("count=", GetCount())
}

//export _interact
func _interact() {
	SetSwitchOn(!GetSwitchOn())
	SetCount(GetCount() + 1)
	udon.Log(udon.Concat4(
		udon.Str("switch="),
		udon.Int32String(udon.BoolToInt32(GetSwitchOn())),
		udon.Str(" count="),
		udon.Int32String(GetCount()),
	))
}

//export Ping
func Ping() {
	udon.LogStr("ping")
	udon.SendCustomEvent(GetBehaviour(), "Pong")
}

//export Pong
func Pong() {
	udon.LogStr("pong")
}

func main() {}
