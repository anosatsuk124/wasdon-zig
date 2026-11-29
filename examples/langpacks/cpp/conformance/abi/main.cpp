#include "wasdon.hpp"
using namespace wasdon;

#define FIELDS(X) \
    X(RW, int, count, int, WD_EXPORT WD_DEFAULT(3)) \
    X(RW, bool, switchOn, bool, WD_EXPORT WD_SYNC(none)) \
    X(RO, IUdonEventReceiver, behaviour, VRCUdonUdonBehaviour, WD_DEFAULT("this"))
#define EVENTS(X) X(start, _start) X(interact, _interact) X(ping, Ping) X(pong, Pong)
WD_BEHAVIOUR(manual, FIELDS, EVENTS)

static int fib(int n) { return n < 2 ? n : fib(n-1) + fib(n-2); }
template<unsigned N, class T> static void number(const char (&label)[N], T n) {
    log(concat(str(label), toString(n)));
}
void start() {
    log("Hello from Wasdon");
    int sum = 0;
    for (int i = 1; i <= 100; ++i) sum += i;
    number("sum=", sum);
    number("fib(20)=", fib(20));
    auto remainder = Cell<int>::make();
    int q = SystemMath::divRem_SystemInt32_SystemInt32_SystemInt32Ref(31,4,remainder);
    log(concat(concat(str("divrem="), toString(q)), concat(str(","), toString(remainder.value()))));
    number("sqrt=", Mathf::roundToInt(Mathf::sqrt(1764.f)));
    number("len=", str("hello").get_Length());
    number("empty=", int(String::isNullOrEmpty(str(""))));
    number("i64=", 1LL << 40);
    number("f64=", SystemConvert::toInt32_SystemDouble(SystemMath::sqrt(2.) * 1e6));
    number("count=", field::count());
}
void interact() {
    field::set_switchOn(!field::switchOn());
    field::set_count(field::count()+1);
    log(concat(concat(str("switch="), toString(int(field::switchOn()))),
               concat(str(" count="), toString(field::count()))));
}
void ping() {
    log("ping");
    sendCustomEvent(field::behaviour(), str("Pong"));
}
void pong() { log("pong"); }
