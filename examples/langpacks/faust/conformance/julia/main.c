/* Conformance case: `julia` — Q12 fixed-point Julia-set benchmark.
 *
 * The entire Q12 fixed-point coordinate initialization and recursive iteration
 * state machine (`julia_iter`) is written in Faust (`julia.dsp`) and compiled
 * to C via `faust -lang c -cn julia_dsp`.
 *
 * The C harness manages Udon fields, events (`Load`, `Step`, `Run`, `Read`,
 * `SelfTest`), the pixel buffer in linear memory, `Buffer.BlockCopy` to the
 * Udon `byte[]`, and FNV-1a logging.
 */
#include "udon.h"
#include "udon_faust.h"
#include "julia_dsp.h"

UDON_FIELD_MEMORY(memory);
UDON_FIELD_HANDLE(ByteArray, data);
UDON_FIELD_I32(side);
UDON_FIELD_I32(cre);
UDON_FIELD_I32(cim);
UDON_FIELD_I32(maxIter);
UDON_FIELD_I32(rowsPerStep);
UDON_FIELD_I32_RW(finished);

#define MAX_SIDE 256

static uint8_t g_pixels[MAX_SIDE * MAX_SIDE];
static int32_t g_side = 0;
static int32_t g_max_iter = 0;
static int32_t g_row = 0;
static julia_dsp g_dsp;

/* Bind Faust `nentry` UI parameters directly to pointers via UIGlue. */
typedef struct {
    FAUSTFLOAT *cre_zone;
    FAUSTFLOAT *cim_zone;
    FAUSTFLOAT *side_zone;
} JuliaZones;

static JuliaZones g_zones;

static void ui_noop_box(void *ui, const char *label) { (void)ui; (void)label; }
static void ui_noop_close(void *ui) { (void)ui; }
static int str_eq(const char *a, const char *b) {
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}
static void ui_add_nentry(
    void *ui, const char *label, FAUSTFLOAT *zone,
    FAUSTFLOAT init, FAUSTFLOAT min, FAUSTFLOAT max, FAUSTFLOAT step
) {
    (void)init; (void)min; (void)max; (void)step;
    JuliaZones *z = (JuliaZones *)ui;
    if (str_eq(label, "cre")) z->cre_zone = zone;
    else if (str_eq(label, "cim")) z->cim_zone = zone;
    else if (str_eq(label, "side")) z->side_zone = zone;
}

static inline int32_t clamp_i32(int32_t v, int32_t lo, int32_t hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static uint8_t escape_pixel(int32_t x, int32_t y) {
    float reset1 = 1.0f;
    float reset0 = 0.0f;
    float xf = (float)x;
    float yf = (float)y;
    float escaped = 0.0f;

    float *ins_init[3] = { &reset1, &xf, &yf };
    float *ins_step[3] = { &reset0, &xf, &yf };
    float *outs[1] = { &escaped };

    int32_t max_it = g_max_iter;
    /* Iteration 0: reset=1 initializes (zr, zi) inside Faust and tests escape. */
    computejulia_dsp(&g_dsp, 1, ins_init, outs);
    if (escaped != 0.0f) {
        return 0;
    }
    int32_t n = 1;
    /* Subsequent iterations: reset=0 advances pure int32 recursive state (~) in Faust. */
    while (n < max_it) {
        computejulia_dsp(&g_dsp, 1, ins_step, outs);
        if (escaped != 0.0f) {
            break;
        }
        n++;
    }
    return (uint8_t)n;
}

static void render_rows(int32_t count) {
    int32_t end = g_row + count;
    if (end > g_side) end = g_side;
    while (g_row < end) {
        int32_t base = g_row * g_side;
        for (int32_t x = 0; x < g_side; x++) {
            g_pixels[base + x] = escape_pixel(x, g_row);
        }
        g_row++;
    }
    set_finished(g_row >= g_side ? 1 : 0);
}

static void write_dec3(char *out, uint32_t v) {
    out[2] = (char)('0' + (v % 10));
    v /= 10;
    out[1] = (char)('0' + (v % 10));
    v /= 10;
    out[0] = (char)('0' + (v % 10));
}

UDON_EVENT(Load) {
    initjulia_dsp(&g_dsp, 48000);
    UIGlue ui = { 0 };
    ui.uiInterface = &g_zones;
    ui.openVerticalBox = ui_noop_box;
    ui.closeBox = ui_noop_close;
    ui.addNumEntry = ui_add_nentry;
    buildUserInterfacejulia_dsp(&g_dsp, &ui);

    g_side = clamp_i32(side(), 1, MAX_SIDE);
    g_max_iter = clamp_i32(maxIter(), 1, 255);
    *g_zones.side_zone = (FAUSTFLOAT)g_side;
    *g_zones.cre_zone = (FAUSTFLOAT)cre();
    *g_zones.cim_zone = (FAUSTFLOAT)cim();
    g_row = 0;
    set_finished(0);
}

UDON_EVENT(Step) {
    int32_t rps = rowsPerStep();
    render_rows(rps > 1 ? rps : 1);
}

UDON_EVENT(Run) {
    render_rows(g_side);
}

UDON_EVENT(Read) {
    ByteArray target = data();
    int32_t n = g_side * g_side;
    if (ByteArray_is_valid(target) && ByteArray_get_Length(target) >= n) {
        udon_copy_to_bytes(memory(), g_pixels, target, 0, n);
    }
}

UDON_EVENT(SelfTest) {
    Load();
    Run();
    uint32_t hash = 0x811C9DC5u;
    int32_t total = g_side * g_side;
    for (int32_t i = 0; i < total; i++) {
        hash = (hash ^ (uint32_t)g_pixels[i]) * 16777619u;
    }
    char text[37] = "julia 000x000 iter=000 fnv=0x00000000";
    write_dec3(text + 6, (uint32_t)g_side);
    write_dec3(text + 10, (uint32_t)g_side);
    write_dec3(text + 19, (uint32_t)g_max_iter);
    static const char hex[16] = "0123456789abcdef";
    for (int32_t i = 0; i < 8; i++) {
        text[29 + i] = hex[(hash >> (28 - 4 * i)) & 15u];
    }
    udon_log_s(udon_str_len(text, 37));
}
