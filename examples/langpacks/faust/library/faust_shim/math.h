/* Minimal freestanding <math.h> for Faust -lang c on wasm32-freestanding.
 * Uses native WASM float instructions (via clang builtins) and Udon Mathf
 * externs for transcendentals, so no libm is required.
 */
#ifndef WASDON_FAUST_SHIM_MATH_H
#define WASDON_FAUST_SHIM_MATH_H

#include "udon_raw.h"

static inline float fabsf(float x) { return __builtin_fabsf(x); }
static inline double fabs(double x) { return __builtin_fabs(x); }
static inline float floorf(float x) { return __builtin_floorf(x); }
static inline double floor(double x) { return __builtin_floor(x); }
static inline float ceilf(float x) { return __builtin_ceilf(x); }
static inline double ceil(double x) { return __builtin_ceil(x); }
static inline float sqrtf(float x) { return __builtin_sqrtf(x); }
static inline double sqrt(double x) { return __builtin_sqrt(x); }
static inline float truncf(float x) { return __builtin_truncf(x); }
static inline double trunc(double x) { return __builtin_trunc(x); }
static inline float rintf(float x) { return __builtin_rintf(x); }
static inline double rint(double x) { return __builtin_rint(x); }
static inline float fminf(float a, float b) { return a < b ? a : b; }
static inline float fmaxf(float a, float b) { return a > b ? a : b; }
static inline double fmin(double a, double b) { return a < b ? a : b; }
static inline double fmax(double a, double b) { return a > b ? a : b; }

static inline float sinf(float x) { return UnityEngineMathf_Sin__SystemSingle__SystemSingle(x); }
static inline float cosf(float x) { return UnityEngineMathf_Cos__SystemSingle__SystemSingle(x); }
static inline float tanf(float x) { return UnityEngineMathf_Tan__SystemSingle__SystemSingle(x); }
static inline float asinf(float x) { return UnityEngineMathf_Asin__SystemSingle__SystemSingle(x); }
static inline float acosf(float x) { return UnityEngineMathf_Acos__SystemSingle__SystemSingle(x); }
static inline float atanf(float x) { return UnityEngineMathf_Atan__SystemSingle__SystemSingle(x); }
static inline float atan2f(float y, float x) { return UnityEngineMathf_Atan2__SystemSingle_SystemSingle__SystemSingle(y, x); }
static inline float expf(float x) { return UnityEngineMathf_Exp__SystemSingle__SystemSingle(x); }
static inline float logf(float x) { return UnityEngineMathf_Log__SystemSingle__SystemSingle(x); }
static inline float log10f(float x) { return UnityEngineMathf_Log10__SystemSingle__SystemSingle(x); }
static inline float powf(float a, float b) { return UnityEngineMathf_Pow__SystemSingle_SystemSingle__SystemSingle(a, b); }
static inline float fmodf(float x, float y) { return x - truncf(x / y) * y; }

static inline double sin(double x) { return SystemMath_Sin__SystemDouble__SystemDouble(x); }
static inline double cos(double x) { return SystemMath_Cos__SystemDouble__SystemDouble(x); }
static inline double tan(double x) { return SystemMath_Tan__SystemDouble__SystemDouble(x); }
static inline double exp(double x) { return SystemMath_Exp__SystemDouble__SystemDouble(x); }
static inline double log(double x) { return SystemMath_Log__SystemDouble__SystemDouble(x); }
static inline double log10(double x) { return SystemMath_Log10__SystemDouble__SystemDouble(x); }
static inline double pow(double a, double b) { return SystemMath_Pow__SystemDouble_SystemDouble__SystemDouble(a, b); }
static inline double fmod(double x, double y) { return x - trunc(x / y) * y; }

#endif /* WASDON_FAUST_SHIM_MATH_H */
