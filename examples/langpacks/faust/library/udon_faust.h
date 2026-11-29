/* Faust <-> Udon bridge header.
 *
 * Include this from a C harness or reference it from a Faust `.dsp` file via:
 *   udonSin = ffunction(float udonSin(float), "udon_faust.h", "");
 *   udonTime = ffunction(float udonTime(), "udon_faust.h", "");
 */
#ifndef WASDON_UDON_FAUST_H
#define WASDON_UDON_FAUST_H

#include "udon.h"

/* Numeric Udon externs exposed for Faust `ffunction(...)` calls. */
static inline __attribute__((always_inline)) float udonSin(float x) {
    return Mathf_Sin(x);
}

static inline __attribute__((always_inline)) float udonCos(float x) {
    return Mathf_Cos(x);
}

static inline __attribute__((always_inline)) float udonSqrt(float x) {
    return Mathf_Sqrt(x);
}

static inline __attribute__((always_inline)) int32_t udonRoundToInt(float x) {
    return Mathf_RoundToInt(x);
}

static inline __attribute__((always_inline)) float udonTime(void) {
    return Time_get_time();
}

static inline __attribute__((always_inline)) float udonDeltaTime(void) {
    return Time_get_deltaTime();
}

/* Exact signed 32-bit truncating integer division for Faust integer kernels. */
static inline __attribute__((always_inline)) int32_t udonTruncDiv(int32_t a, int32_t b) {
    return a / b;
}

/* Render `count` mono samples from a statically allocated Faust DSP into `buf`,
 * then copy them into an Udon `float[]` (`SingleArray`) if valid and large enough.
 */
#define UDON_FAUST_RENDER_MONO(DspName, dsp_ptr, buf, count, mem_arr, dst_f32_arr) \
    do { \
        float *__faust_outs[1] = { (buf) }; \
        compute##DspName((dsp_ptr), (count), (float **)0, __faust_outs); \
        if (SingleArray_is_valid((dst_f32_arr)) && SingleArray_get_Length((dst_f32_arr)) >= (count)) { \
            udon_copy_f32_to_array((mem_arr), (buf), (dst_f32_arr), 0, (count)); \
        } \
    } while (0)

#endif /* WASDON_UDON_FAUST_H */
