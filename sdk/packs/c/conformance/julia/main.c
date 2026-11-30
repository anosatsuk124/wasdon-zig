/* Julia-set benchmark (the cross-language gallery interface): integer Q12
 * kernel, pixels in linear memory, copied to an Udon byte[] by Read. */
#include "bindings/udon.h"

#define FIELDS(F)                                                        \
  UDON_MEMORY_FIELD(F, memory)                                           \
  F(data,        ByteArray, "SystemByteArray", UDON_EXPORT)              \
  F(side,        int32_t,   "int",             UDON_EXPORT UDON_DEFAULT(64))    \
  F(cre,         int32_t,   "int",             UDON_EXPORT UDON_DEFAULT(-3277)) \
  F(cim,         int32_t,   "int",             UDON_EXPORT UDON_DEFAULT(639))   \
  F(maxIter,     int32_t,   "int",             UDON_EXPORT UDON_DEFAULT(32))    \
  F(rowsPerStep, int32_t,   "int",             UDON_EXPORT UDON_DEFAULT(8))     \
  F(finished,    int32_t,   "int",             UDON_EXPORT)
UDON_BEHAVIOUR(UDON_SYNC_NONE, FIELDS)

#define MAX_SIDE 256
static uint8_t pixels[MAX_SIDE * MAX_SIDE];
static struct { int32_t side, cre, cim, max_iter, row; } st;

static inline int32_t clamp(int32_t v, int32_t lo, int32_t hi) { return v < lo ? lo : v > hi ? hi : v; }

/* Iterations before |z| exceeds 2, in Q12 fixed point (4096 = 1.0). */
static inline int32_t escape(int32_t x, int32_t y, int32_t side, int32_t cre, int32_t cim, int32_t max_iter) {
  int32_t zr = (2 * x + 1 - side) * 6144 / side; /* C division truncates toward zero */
  int32_t zi = (2 * y + 1 - side) * 6144 / side;
  int32_t n = 0;
  while (n < max_iter) {
    int32_t zr2 = (zr * zr) >> 12; /* arithmetic shift on int32_t (clang) */
    int32_t zi2 = (zi * zi) >> 12;
    if (zr2 + zi2 > 16384) break;
    zi = ((zr * zi) >> 11) + cim;
    zr = zr2 - zi2 + cre;
    n++;
  }
  return n;
}

static void rows(int32_t count) {
  int32_t side = st.side, cre = st.cre, cim = st.cim, max_iter = st.max_iter;
  int32_t row = st.row;
  int32_t end = row + count < side ? row + count : side;
  for (; row < end; row++) {
    uint8_t *line = pixels + row * side;
    for (int32_t x = 0; x < side; x++) line[x] = (uint8_t)escape(x, row, side, cre, cim, max_iter);
  }
  st.row = row;
  set_finished(row >= side ? 1 : 0);
}

UDON_EVENT(Load) {
  st.side = clamp(side(), 1, MAX_SIDE);
  st.cre = cre();
  st.cim = cim();
  st.max_iter = clamp(maxIter(), 1, 255);
  st.row = 0;
  set_finished(0);
}

UDON_EVENT(Step) { rows(rowsPerStep() > 1 ? rowsPerStep() : 1); }

UDON_EVENT(Run) { rows(st.side); }

UDON_EVENT(Read) {
  ByteArray target = data();
  int32_t n = st.side * st.side;
  if (udon_valid(target) && udon_byte_array_length(target) >= n) udon_copy_to_array(memory(), pixels, n, target, 0);
}

static void decimal(char *out, int32_t len, uint32_t v) {
  for (int32_t i = len - 1; i >= 0; i--) { out[i] = (char)('0' + v % 10); v /= 10; }
}

UDON_EVENT(SelfTest) {
  Load();
  Run();
  uint32_t h = 0x811C9DC5u;
  int32_t n = st.side * st.side;
  for (int32_t i = 0; i < n; i++) h = (h ^ pixels[i]) * 16777619u;
  static char text[] = "julia 000x000 iter=000 fnv=0x00000000";
  decimal(text + 6, 3, (uint32_t)st.side);
  decimal(text + 10, 3, (uint32_t)st.side);
  decimal(text + 19, 3, (uint32_t)st.max_iter);
  static const char hex[] = "0123456789abcdef";
  for (int32_t i = 0; i < 8; i++) text[29 + i] = hex[(h >> (28 - 4 * i)) & 15];
  udon_log(udon_string(text, (int32_t)sizeof(text) - 1));
}
