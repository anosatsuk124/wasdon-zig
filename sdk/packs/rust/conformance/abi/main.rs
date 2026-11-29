#![no_std]
mod bindings;
use bindings::*;

#[inline(never)]
fn fib(n: i32) -> i32 {
    if n < 2 {
        n
    } else {
        fib(n - 1) + fib(n - 2)
    }
}
fn labelled(label: &str, n: i32) -> SystemString {
    concat(text(label), n.udon_text())
}

behaviour! {
    sync "manual";
    fields {
        count: i32 => set_count [export=true, default=3];
        switchOn: bool => set_switchOn [export=true, sync="none"];
        behaviour: Behaviour [default="this"];
    }
    events {
        fn _start() {
            log("Hello from Wasdon");
            log(labelled("sum=", (1..=100).sum()));
            log(labelled("fib(20)=", fib(20)));
            let r = Cell::<i32>::new();
            let q = SystemMath::div_rem_system_int32_system_int32_system_int32_ref(31, 4, r.0);
            log(concat(labelled("divrem=", q), labelled(",", r.value())));
            log(labelled("sqrt=", Mathf::round_to_int(Mathf::sqrt(1764.0))));
            log(labelled("len=", text("hello").get_length()));
            log(labelled("empty=", SystemString::is_null_or_empty(text("")) as i32));
            log(concat(text("i64="), (1_i64 << 40).udon_text()));
            log(labelled("f64=", SystemConvert::to_int32_system_double(SystemMath::sqrt(2.0) * 1e6)));
            log(labelled("count=", count::get()));
        }
        fn _interact() {
            switchOn::set(!switchOn::get());
            count::set(count::get() + 1);
            log(concat(labelled("switch=", switchOn::get() as i32), labelled(" count=", count::get())));
        }
        fn Ping() { log("ping"); send_event(behaviour::get(), "Pong"); }
        fn Pong() { log("pong") }
    }
}
