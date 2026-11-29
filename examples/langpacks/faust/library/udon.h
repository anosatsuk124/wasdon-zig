/* Layer 3 — Idiomatic Udon library for the Wasdon Faust language pack.
 *
 * Zero heap allocation, zero formatting runtime, no handles stored in linear
 * memory. All wrappers are `static inline` so unused code is eliminated.
 */
#ifndef WASDON_UDON_H
#define WASDON_UDON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "udon_typed.h"

/* Alias VRCUdonUdonBehaviour (used in metadata) to IUdonEventReceiver (used in externs). */
typedef IUdonEventReceiver UdonBehaviour;

/* ------------------------------------------------------------------ Events */

/* Export an Udon event (e.g. UDON_EVENT(_start) { ... }, UDON_EVENT(Ping) { ... }). */
#define UDON_EVENT(name) \
    __attribute__((export_name(#name))) void name(void)

/* ------------------------------------------------------------------ Fields */

#define UDON_FIELD_I32(name) \
    WASDON_IMPORT("wasdon.field", #name) extern int32_t name(void)

#define UDON_FIELD_I32_RW(name) \
    UDON_FIELD_I32(name); \
    WASDON_IMPORT("wasdon.field", "set_" #name) extern void set_##name(int32_t value)

#define UDON_FIELD_U32(name) \
    WASDON_IMPORT("wasdon.field", #name) extern uint32_t name(void)

#define UDON_FIELD_U32_RW(name) \
    UDON_FIELD_U32(name); \
    WASDON_IMPORT("wasdon.field", "set_" #name) extern void set_##name(uint32_t value)

#define UDON_FIELD_I64(name) \
    WASDON_IMPORT("wasdon.field", #name) extern int64_t name(void)

#define UDON_FIELD_I64_RW(name) \
    UDON_FIELD_I64(name); \
    WASDON_IMPORT("wasdon.field", "set_" #name) extern void set_##name(int64_t value)

#define UDON_FIELD_F32(name) \
    WASDON_IMPORT("wasdon.field", #name) extern float name(void)

#define UDON_FIELD_F32_RW(name) \
    UDON_FIELD_F32(name); \
    WASDON_IMPORT("wasdon.field", "set_" #name) extern void set_##name(float value)

#define UDON_FIELD_F64(name) \
    WASDON_IMPORT("wasdon.field", #name) extern double name(void)

#define UDON_FIELD_F64_RW(name) \
    UDON_FIELD_F64(name); \
    WASDON_IMPORT("wasdon.field", "set_" #name) extern void set_##name(double value)

#define UDON_FIELD_BOOL(name) \
    WASDON_IMPORT("wasdon.field", #name) extern int32_t __udon_raw_get_##name(void); \
    static inline __attribute__((always_inline)) bool name(void) { return __udon_raw_get_##name() != 0; }

#define UDON_FIELD_BOOL_RW(name) \
    UDON_FIELD_BOOL(name) \
    WASDON_IMPORT("wasdon.field", "set_" #name) extern void __udon_raw_set_##name(int32_t value); \
    static inline __attribute__((always_inline)) void set_##name(bool value) { __udon_raw_set_##name(value ? 1 : 0); }

#define UDON_FIELD_HANDLE(HandleType, name) \
    WASDON_IMPORT("wasdon.field", #name) extern int32_t __udon_raw_get_##name(void); \
    static inline __attribute__((always_inline)) HandleType name(void) { HandleType r = { __udon_raw_get_##name() }; return r; }

#define UDON_FIELD_HANDLE_RW(HandleType, name) \
    UDON_FIELD_HANDLE(HandleType, name) \
    WASDON_IMPORT("wasdon.field", "set_" #name) extern void __udon_raw_set_##name(int32_t value); \
    static inline __attribute__((always_inline)) void set_##name(HandleType value) { __udon_raw_set_##name(value.h); }

/* Special Udon fields (metadata "default": "this" or "udonName": "__G__memory"). */
#define UDON_FIELD_SELF_GAMEOBJECT(name) UDON_FIELD_HANDLE(GameObject, name)
#define UDON_FIELD_SELF_BEHAVIOUR(name)  UDON_FIELD_HANDLE(UdonBehaviour, name)
#define UDON_FIELD_SELF_TRANSFORM(name)  UDON_FIELD_HANDLE(Transform, name)
#define UDON_FIELD_MEMORY(name)          UDON_FIELD_HANDLE(ByteArray, name)
#define UDON_FIELD_EVENT_ARG(Type, name) UDON_FIELD_HANDLE(Type, name)

/* ----------------------------------------------------- Declarative Metadata */

/* Embed __udon_meta JSON directly into the WASM module (abi.md §8).
 * When using UDON_META(...), no external wasdon.meta.json file is required.
 */
#define UDON_META(json_literal) \
    static const char __udon_meta_json[] = json_literal; \
    __attribute__((export_name("__udon_meta_ptr"))) \
    int32_t __udon_meta_ptr(void) { return (int32_t)(uintptr_t)__udon_meta_json; } \
    __attribute__((export_name("__udon_meta_len"))) \
    int32_t __udon_meta_len(void) { return (int32_t)(sizeof(__udon_meta_json) - 1); }

/* Composable JSON field helpers for UDON_META(...) */
#define UDON_META_FIELD_I32(name, exp, def_str) \
    "\"" #name "\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"" #name "\",\"setter\":\"set_" #name "\"},\"type\":\"int\",\"export\":" #exp ",\"default\":" def_str "}"

#define UDON_META_FIELD_BOOL_SYNC(name, exp, sync_mode) \
    "\"" #name "\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"" #name "\",\"setter\":\"set_" #name "\"},\"type\":\"bool\",\"export\":" #exp ",\"sync\":{\"enabled\":true,\"mode\":\"" sync_mode "\"}}"

#define UDON_META_FIELD_HANDLE(name, udon_type, exp) \
    "\"" #name "\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"" #name "\"},\"type\":\"" udon_type "\",\"export\":" #exp "}"

#define UDON_META_FIELD_SELF(name, udon_type) \
    "\"" #name "\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"" #name "\"},\"type\":\"" udon_type "\",\"export\":false,\"default\":\"this\"}"

#define UDON_META_FIELD_MEMORY(name) \
    "\"" #name "\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"" #name "\"},\"udonName\":\"__G__memory\",\"type\":\"SystemByteArray\"}"

/* ----------------------------------------------------------------- Strings */

static inline __attribute__((always_inline)) String udon_str_len(const char *ptr, int32_t len) {
    return String_from_raw(udon_raw_string_copy(ptr, len));
}

#define udon_str(lit) udon_str_len((lit), (int32_t)(sizeof(lit) - 1))

static inline __attribute__((always_inline)) String udon_concat(String a, String b) {
    return String_Concat_SystemString_SystemString(a, b);
}

static inline __attribute__((always_inline)) String udon_concat3(String a, String b, String c) {
    return udon_concat(udon_concat(a, b), c);
}

static inline __attribute__((always_inline)) String udon_concat4(String a, String b, String c, String d) {
    return udon_concat(udon_concat(a, b), udon_concat(c, d));
}

static inline __attribute__((always_inline)) String udon_i32_str(int32_t v) {
    return Int32_ToString_void(v);
}

static inline __attribute__((always_inline)) String udon_i64_str(int64_t v) {
    return Int64_ToString_void(v);
}

static inline __attribute__((always_inline)) String udon_f32_str(float v) {
    return Single_ToString_void(v);
}

static inline __attribute__((always_inline)) String udon_f64_str(double v) {
    return Double_ToString_void(v);
}

static inline __attribute__((always_inline)) int32_t udon_str_length(String s) {
    return String_get_Length(s);
}

static inline __attribute__((always_inline)) bool udon_str_is_null_or_empty(String s) {
    return String_IsNullOrEmpty(s);
}

/* ----------------------------------------------------------------- Logging */

static inline __attribute__((always_inline)) void udon_log(SystemObject obj) {
    Debug_Log_SystemObject(obj);
}

static inline __attribute__((always_inline)) void udon_log_s(String s) {
    Debug_Log_SystemObject(String_as_object(s));
}

#define udon_log_str(lit) udon_log_s(udon_str(lit))

static inline __attribute__((always_inline)) void udon_warn(SystemObject obj) {
    Debug_LogWarning_SystemObject(obj);
}

static inline __attribute__((always_inline)) void udon_warn_s(String s) {
    Debug_LogWarning_SystemObject(String_as_object(s));
}

#define udon_warn_str(lit) udon_warn_s(udon_str(lit))

static inline __attribute__((always_inline)) void udon_error(SystemObject obj) {
    Debug_LogError_SystemObject(obj);
}

static inline __attribute__((always_inline)) void udon_error_s(String s) {
    Debug_LogError_SystemObject(String_as_object(s));
}

#define udon_error_str(lit) udon_error_s(udon_str(lit))

/* -------------------------------------------------------------- Networking */

static inline __attribute__((always_inline)) VRCPlayerApi udon_local_player(void) {
    return VRCSDKBaseNetworking_get_LocalPlayer();
}

static inline __attribute__((always_inline)) void udon_take_ownership(GameObject go) {
    VRCSDKBaseNetworking_SetOwner(VRCSDKBaseNetworking_get_LocalPlayer(), go);
}

static inline __attribute__((always_inline)) bool udon_is_owner(GameObject go) {
    return VRCSDKBaseNetworking_IsOwner_UnityEngineGameObject(go);
}

static inline __attribute__((always_inline)) void udon_request_serialization(UdonBehaviour self) {
    IUdonEventReceiver_RequestSerialization(self);
}

static inline __attribute__((always_inline)) void udon_send_custom_event(UdonBehaviour target, String event_name) {
    IUdonEventReceiver_SendCustomEvent(target, event_name);
}

static inline __attribute__((always_inline)) void udon_send_custom_network_event(
    UdonBehaviour target, NetworkEventTarget dest, String event_name
) {
    IUdonEventReceiver_SendCustomNetworkEvent_VRCUdonCommonInterfacesNetworkEventTarget_SystemString(
        target, dest, event_name
    );
}

static inline __attribute__((always_inline)) void udon_set_program_variable(
    UdonBehaviour target, String name, SystemObject value
) {
    IUdonEventReceiver_SetProgramVariable(target, name, value);
}

static inline __attribute__((always_inline)) SystemObject udon_get_program_variable(
    UdonBehaviour target, String name
) {
    return IUdonEventReceiver_GetProgramVariable(target, name);
}

/* -------------------------------------------------- Memory <-> Udon Arrays */

static inline __attribute__((always_inline)) void udon_copy_to_bytes(
    ByteArray mem, const void *src, ByteArray dst, int32_t dst_offset, int32_t byte_len
) {
    SystemBuffer_BlockCopy(
        UDON_CAST(Array, mem), (int32_t)(uintptr_t)src,
        UDON_CAST(Array, dst), dst_offset, byte_len
    );
}

static inline __attribute__((always_inline)) void udon_copy_from_bytes(
    ByteArray mem, ByteArray src, int32_t src_offset, void *dst, int32_t byte_len
) {
    SystemBuffer_BlockCopy(
        UDON_CAST(Array, src), src_offset,
        UDON_CAST(Array, mem), (int32_t)(uintptr_t)dst, byte_len
    );
}

static inline __attribute__((always_inline)) void udon_copy_f32_to_array(
    ByteArray mem, const float *src, SingleArray dst, int32_t dst_offset_elems, int32_t elem_count
) {
    SystemBuffer_BlockCopy(
        UDON_CAST(Array, mem), (int32_t)(uintptr_t)src,
        UDON_CAST(Array, dst), dst_offset_elems * 4, elem_count * 4
    );
}

static inline __attribute__((always_inline)) void udon_copy_f32_from_array(
    ByteArray mem, SingleArray src, int32_t src_offset_elems, float *dst, int32_t elem_count
) {
    SystemBuffer_BlockCopy(
        UDON_CAST(Array, src), src_offset_elems * 4,
        UDON_CAST(Array, mem), (int32_t)(uintptr_t)dst, elem_count * 4
    );
}

/* --------------------------------------------------------- Cells (ref/out) */

#define UDON_CELL_NEW(ArrayType)            ArrayType##_ctor(1)
#define UDON_CELL_GET(ArrayType, cell)      ArrayType##_Get((cell), 0)
#define UDON_CELL_SET(ArrayType, cell, val) ArrayType##_Set((cell), 0, (val))

static inline __attribute__((always_inline)) Int32Array udon_cell_i32_new(void) {
    return Int32Array_ctor(1);
}

static inline __attribute__((always_inline)) int32_t udon_cell_i32_get(Int32Array cell) {
    return Int32Array_Get(cell, 0);
}

static inline __attribute__((always_inline)) void udon_cell_i32_set(Int32Array cell, int32_t v) {
    Int32Array_Set(cell, 0, v);
}

static inline __attribute__((always_inline)) SingleArray udon_cell_f32_new(void) {
    return SingleArray_ctor(1);
}

static inline __attribute__((always_inline)) float udon_cell_f32_get(SingleArray cell) {
    return SingleArray_Get(cell, 0);
}

static inline __attribute__((always_inline)) void udon_cell_f32_set(SingleArray cell, float v) {
    SingleArray_Set(cell, 0, v);
}

/* ------------------------------------------------------------------- Types */

static inline __attribute__((always_inline)) Type udon_type_of(SystemObject obj) {
    return SystemObject_GetType(obj);
}

/* ------------------------------------------------------------- Math & Time */

static inline __attribute__((always_inline)) float udon_delta_time(void) {
    return Time_get_deltaTime();
}

static inline __attribute__((always_inline)) float udon_time(void) {
    return Time_get_time();
}

static inline __attribute__((always_inline)) float udon_sqrtf(float x) {
    return Mathf_Sqrt(x);
}

static inline __attribute__((always_inline)) int32_t udon_round_to_int(float x) {
    return Mathf_RoundToInt(x);
}

static inline __attribute__((always_inline)) float udon_sinf(float x) {
    return Mathf_Sin(x);
}

static inline __attribute__((always_inline)) float udon_cosf(float x) {
    return Mathf_Cos(x);
}

#endif /* WASDON_UDON_H */
