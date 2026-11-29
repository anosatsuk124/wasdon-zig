/* Conformance case: `abi` — exercises all wasdon.v1 ABI features through
 * Layer 2 (udon_typed.h), Layer 3 (udon.h), and a Faust DSP (`abi.dsp`) calling
 * an Udon extern via `ffunction`.
 */
#include "udon.h"
#include "udon_faust.h"
#include "abi_dsp.h"

UDON_FIELD_I32_RW(count);
UDON_FIELD_BOOL_RW(switchOn);
UDON_FIELD_SELF_BEHAVIOUR(behaviour);

static abi_dsp g_abi_dsp;

static void say_int(String label, int32_t value) {
    udon_log_s(udon_concat(label, udon_i32_str(value)));
}

static int32_t fib(int32_t n) {
    return n < 2 ? n : fib(n - 1) + fib(n - 2);
}

UDON_EVENT(_start) {
    udon_log_str("Hello from Wasdon");

    int32_t sum = 0;
    for (int32_t i = 1; i <= 100; i++) {
        sum += i;
    }
    say_int(udon_str("sum="), sum);
    say_int(udon_str("fib(20)="), fib(20));

    Int32Array cell = udon_cell_i32_new();
    int32_t q = SystemMath_DivRem_SystemInt32_SystemInt32_SystemInt32Ref(31, 4, cell);
    int32_t r = udon_cell_i32_get(cell);
    udon_log_s(udon_concat4(udon_str("divrem="), udon_i32_str(q), udon_str(","), udon_i32_str(r)));

    /* Run the Faust DSP (which calls Udon Mathf.Sqrt via ffunction) on 1764.0f. */
    initabi_dsp(&g_abi_dsp, 48000);
    float in_buf[1] = { 1764.0f };
    float out_buf[1] = { 0.0f };
    float *ins[1] = { in_buf };
    float *outs[1] = { out_buf };
    computeabi_dsp(&g_abi_dsp, 1, ins, outs);
    say_int(udon_str("sqrt="), udon_round_to_int(out_buf[0]));

    say_int(udon_str("len="), udon_str_length(udon_str("hello")));
    say_int(udon_str("empty="), udon_str_is_null_or_empty(udon_str("")) ? 1 : 0);

    udon_log_s(udon_concat(udon_str("i64="), udon_i64_str((int64_t)1 << 40)));
    say_int(udon_str("f64="), SystemConvert_ToInt32_SystemDouble(SystemMath_Sqrt(2.0) * 1000000.0));
    say_int(udon_str("count="), count());
}

UDON_EVENT(_interact) {
    set_switchOn(!switchOn());
    set_count(count() + 1);
    udon_log_s(udon_concat4(
        udon_str("switch="),
        udon_i32_str(switchOn() ? 1 : 0),
        udon_str(" count="),
        udon_i32_str(count())
    ));
}

UDON_EVENT(Ping) {
    udon_log_str("ping");
    udon_send_custom_event(behaviour(), udon_str("Pong"));
}

UDON_EVENT(Pong) {
    udon_log_str("pong");
}
