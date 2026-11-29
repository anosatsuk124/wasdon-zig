/* ABI conformance program: every wasdon.v1 feature through the typed layer
 * (Layer 2) and the library (Layer 3). Must log exactly the 14 expected lines. */
#include "bindings/udon.h"

#define FIELDS(F)                                                         \
  F(count,     int32_t,       "int",                  UDON_EXPORT UDON_DEFAULT(3)) \
  F(switchOn,  bool,          "bool",                 UDON_EXPORT UDON_SYNC) \
  F(behaviour, UdonBehaviour, "VRCUdonUdonBehaviour", UDON_THIS)
UDON_BEHAVIOUR(UDON_SYNC_NONE, FIELDS)

static int32_t fib(int32_t n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }

static void log_int(const char *label, int32_t value) { udon_log(udon_concat(label, udon_itos(value))); }

UDON_EVENT(_start) {
  udon_log("Hello from Wasdon");

  int32_t sum = 0;
  for (int32_t i = 1; i <= 100; i++) sum += i;
  log_int("sum=", sum);
  log_int("fib(20)=", fib(20));

  Int32Array cell = udon_cell_new(Int32Array);
  int32_t q = SystemMath_DivRem_SystemInt32_SystemInt32_SystemInt32Ref(31, 4, cell);
  udon_log(udon_concat4("divrem=", udon_itos(q), ",", udon_itos(udon_cell_get(Int32Array, cell))));

  log_int("sqrt=", udon_round_to_int(udon_sqrtf(1764.0f)));
  log_int("len=", udon_string_length(udon_str("hello")));
  log_int("empty=", String_IsNullOrEmpty(udon_str("")) ? 1 : 0);
  udon_log(udon_concat("i64=", udon_ltos((int64_t)1 << 40)));
  log_int("f64=", SystemConvert_ToInt32_SystemDouble(udon_sqrt(2.0) * 1e6));
  log_int("count=", count());
}

UDON_EVENT(_interact) {
  set_switchOn(!switchOn());
  set_count(count() + 1);
  udon_log(udon_concat4("switch=", udon_itos(switchOn() ? 1 : 0), " count=", udon_itos(count())));
}

UDON_EVENT(Ping) {
  udon_log("ping");
  udon_send_custom_event(behaviour(), "Pong");
}

UDON_EVENT(Pong) { udon_log("pong"); }
