/*
 * udon.h — the Wasdon C library (Layer 3).
 *
 * Hand-written, header-only, allocation-free. Everything here inlines to the
 * Udon EXTERNs it names; nothing keeps a handle in linear memory.
 *
 *   #include "bindings/udon.h"
 *
 * Layers below it (generated into the same bindings/ folder):
 *   udon_sys.h    Layer 1: one `wasdon.v1` import per extern, raw int32/int64/float/double
 *   udon_types.h  Layer 2: one `typedef struct { int32_t h; } T;` per Udon handle type
 *   udon_typed.h  Layer 2: `static inline` `<Type>_<member>(...)` for every extern
 *
 * Declaring a behaviour (fields, sync, metadata) with an X-macro:
 *
 *   #define FIELDS(F) \
 *     F(behaviour, UdonBehaviour, "VRCUdonUdonBehaviour", UDON_THIS) \
 *     F(count,     int32_t,       "int",  UDON_EXPORT UDON_DEFAULT(3)) \
 *     F(switchOn,  bool,          "bool", UDON_EXPORT UDON_SYNC)
 *   UDON_BEHAVIOUR(UDON_SYNC_MANUAL, FIELDS)
 *
 *   UDON_EVENT(_start)   { udon_log("Hello from Wasdon"); }
 *   UDON_EVENT(_interact){ set_count(count() + 1); }
 *   UDON_EVENT(Ping)     { udon_send_custom_event(behaviour(), "Pong"); }
 *
 * UDON_BEHAVIOUR declares, for every field, the getter `name()` and the setter
 * `set_name(v)` (imports from module `wasdon.field`), keeps both imports alive,
 * and embeds the matching `__udon_meta` JSON (exports __udon_meta_ptr/_len).
 * Use it exactly once per program (in one .c file).
 */
#ifndef WASDON_UDON_H
#define WASDON_UDON_H

#include <stdint.h>
#include <stdbool.h>
#include "udon_typed.h"

#define UDON_INLINE static inline __attribute__((always_inline))

/* VRCUdonUdonBehaviour (variables) and IUdonEventReceiver (externs) are one handle type. */
typedef IUdonEventReceiver UdonBehaviour;

/* ===================================================================== handles */

/* Raw heap slot of any handle, or a fresh String handle for C text. */
#define udon_raw(x) UDON_HANDLE(x)
/* Any handle (or C text) as System.Object — for parameters typed SystemObject. */
#define udon_obj(x) ((SystemObject){ UDON_HANDLE(x) })
/* Unchecked cast between handle types (the catalog has no inheritance data). */
#define udon_cast(T, x) ((T){ UDON_HANDLE(x) })
/* False for null and destroyed objects (VRCSDKBase.Utilities.IsValid). */
#define udon_valid(x) VRCSDKBaseUtilities_IsValid(udon_obj(x))
/* System.Type of an object, for `generic` ports (GetComponent<T> and friends). */
#define udon_type_of(x) SystemObject_GetType(udon_obj(x))

/* ===================================================================== strings */

/* String handle from a string literal; the length is a compile-time constant. */
#define udon_str(lit) ((String){ udon_sys_string_copy("" lit, (int32_t)(sizeof(lit) - 1)) })
/* String handle from `n` UTF-8 bytes at `p` in linear memory. */
UDON_INLINE String udon_string(const void *p, int32_t n) { return (String){ udon_sys_string_copy(p, n) }; }
/* String handle from a NUL-terminated C string. */
UDON_INLINE String udon_cstr(const char *s) { return (String){ udon__h_text(s) }; }
/* String or C text as a String handle. */
#define udon_as_string(x) ((String){ UDON_HANDLE(x) })

/* Concatenation (System.String.Concat); arguments are Strings or C text. */
#define udon_concat(a, b) String_Concat_SystemString_SystemString(udon_as_string(a), udon_as_string(b))
#define udon_concat3(a, b, c) \
  String_Concat_SystemString_SystemString_SystemString(udon_as_string(a), udon_as_string(b), udon_as_string(c))
#define udon_concat4(a, b, c, d)                                                                      \
  String_Concat_SystemString_SystemString_SystemString_SystemString(udon_as_string(a), udon_as_string(b), \
                                                                     udon_as_string(c), udon_as_string(d))

/* Numbers and booleans to String with Udon's ToString (one EXTERN each). */
UDON_INLINE String udon_itos(int32_t v) { return Int32_ToString_void(v); }
UDON_INLINE String udon_ltos(int64_t v) { return Int64_ToString_void(v); }
UDON_INLINE String udon_ftos(float v) { return Single_ToString_void(v); }
UDON_INLINE String udon_dtos(double v) { return Double_ToString_void(v); }
UDON_INLINE String udon_btos(bool v) { return Boolean_ToString_void(v); }
#define udon_to_string(v) \
  _Generic((v), int32_t: udon_itos, int64_t: udon_ltos, float: udon_ftos, double: udon_dtos, bool: udon_btos)(v)

UDON_INLINE int32_t udon_string_length(String s) { return String_get_Length(s); }
UDON_INLINE bool udon_string_equals(String a, String b) { return String_op_Equality(a, b); }

/* Copy a String's UTF-8 bytes into a new byte[] (read it back with udon_copy_from_array). */
UDON_INLINE ByteArray udon_string_utf8(String s) {
  return Encoding_GetBytes_SystemString(Encoding_get_UTF8(), s);
}

/* ===================================================================== logging */

/* Debug.Log / LogWarning / LogError of a string literal, C text or any handle. */
#define udon_log(x) Debug_Log_SystemObject(udon_obj(x))
#define udon_warn(x) Debug_LogWarning_SystemObject(udon_obj(x))
#define udon_error(x) Debug_LogError_SystemObject(udon_obj(x))

/* ===================================================================== events */

/* Export a C function as an Udon event. Standard events: _start, _update,
 * _interact, _onDeserialization, _onPlayerJoined, ... (see `wasdon nodes events`).
 * Custom events are any other name (Ping, Run) and can be called from C too. */
#define UDON_EVENT(label) __attribute__((export_name(#label))) void label(void)
/* Same, with a C name different from the Udon label. */
#define UDON_EVENT_AS(label, cname) __attribute__((export_name(#label))) void cname(void)

/* ===================================================================== fields + metadata */

/* Behaviour sync modes (first argument of UDON_BEHAVIOUR). */
#define UDON_SYNC_NONE "none"
#define UDON_SYNC_MANUAL "manual"
#define UDON_SYNC_CONTINUOUS "continuous"

/* Field options: adjacent string fragments, combine freely: UDON_EXPORT UDON_SYNC UDON_DEFAULT(3). */
#define UDON_PRIVATE ""
#define UDON_EXPORT ",\"export\":true"
#define UDON_SYNC ",\"sync\":{\"enabled\":true,\"mode\":\"none\"}"
#define UDON_SYNC_LINEAR ",\"sync\":{\"enabled\":true,\"mode\":\"linear\"}"
#define UDON_SYNC_SMOOTH ",\"sync\":{\"enabled\":true,\"mode\":\"smooth\"}"
#define UDON_THIS ",\"default\":\"this\""
#define UDON_DEFAULT(number) ",\"default\":" #number
#define UDON_DEFAULT_STRING(lit) ",\"default\":\"" lit "\""
#define UDON_UDON_NAME(lit) ",\"udonName\":\"" lit "\""

/* Ready-made field: linear memory as byte[] (`__G__memory`), getter `name()`. */
#define UDON_MEMORY_FIELD(F, name) F(name, ByteArray, "SystemByteArray", UDON_UDON_NAME("__G__memory"))

#define UDON__FIELD_DECL(name, CType, utype, options)                                                    \
  __attribute__((import_module("wasdon.field"), import_name(#name))) CType name(void);                   \
  __attribute__((import_module("wasdon.field"), import_name("set_" #name))) void set_##name(CType value);
#define UDON__FIELD_KEEP(name, CType, utype, options) (void (*)(void))name, (void (*)(void))set_##name,
#define UDON__FIELD_JSON(name, CType, utype, options)                                                      \
  "\"" #name "\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"" #name        \
  "\",\"setter\":\"set_" #name "\"},\"type\":\"" utype "\"" options "},"

#define UDON__META_HEAD(sync) "{\"version\":1,\"behaviour\":{\"syncMode\":\"" sync "\"},\"fields\":{"
#define UDON__META_TAIL "}}"

/* UDON_BEHAVIOUR(sync, FIELDS): FIELDS is an X-macro `FIELDS(F)` calling
 * F(name, CType, "udon type", options) once per field (at least one field).
 * The JSON entries all end in ',', so the struct drops the last byte of the
 * field list: the metadata is one contiguous constant, built at compile time. */
#define UDON_BEHAVIOUR(sync, FIELDS)                                                                   \
  FIELDS(UDON__FIELD_DECL)                                                                             \
  __attribute__((used)) static void (*const udon__keep_fields[])(void) = {FIELDS(UDON__FIELD_KEEP)};    \
  _Pragma("clang diagnostic push") _Pragma("clang diagnostic ignored \"-Wexcess-initializers\"")                \
  _Pragma("clang diagnostic ignored \"-Wunknown-warning-option\"")                                  \
  _Pragma("clang diagnostic ignored \"-Wunterminated-string-initialization\"")                      \
  __attribute__((used)) static const struct {                                                          \
    char head[sizeof(UDON__META_HEAD(sync)) - 1];                                                      \
    char fields[sizeof(FIELDS(UDON__FIELD_JSON)) - 2];                                                 \
    char tail[sizeof(UDON__META_TAIL) - 1];                                                            \
  } udon__meta = {UDON__META_HEAD(sync), FIELDS(UDON__FIELD_JSON), UDON__META_TAIL};                   \
  _Pragma("clang diagnostic pop")                                                                      \
  __attribute__((export_name("__udon_meta_ptr"))) const void *udon__meta_ptr(void) { return &udon__meta; } \
  __attribute__((export_name("__udon_meta_len"))) int32_t udon__meta_len(void) { return (int32_t)sizeof(udon__meta); }

/* ===================================================================== networking */

UDON_INLINE VRCPlayerApi udon_local_player(void) { return VRCSDKBaseNetworking_get_LocalPlayer(); }
UDON_INLINE bool udon_is_owner(GameObject go) { return VRCSDKBaseNetworking_IsOwner_UnityEngineGameObject(go); }
/* Networking.SetOwner(Networking.LocalPlayer, go). */
UDON_INLINE void udon_take_ownership(GameObject go) { VRCSDKBaseNetworking_SetOwner(udon_local_player(), go); }
UDON_INLINE bool udon_is_master(void) { return VRCSDKBaseNetworking_get_IsMaster(); }

/* Behaviour calls: `b` is an UdonBehaviour (or any behaviour handle), names are C text or Strings. */
#define udon_request_serialization(b) IUdonEventReceiver_RequestSerialization(udon_cast(IUdonEventReceiver, b))
#define udon_send_custom_event(b, name) \
  IUdonEventReceiver_SendCustomEvent(udon_cast(IUdonEventReceiver, b), udon_as_string(name))
#define udon_send_custom_event_delayed_seconds(b, name, seconds, timing)                                  \
  IUdonEventReceiver_SendCustomEventDelayedSeconds(udon_cast(IUdonEventReceiver, b), udon_as_string(name), \
                                                   (seconds), (timing))
/* `target` is a NetworkEventTarget handle (All / Owner); Udon cannot construct
 * enum constants from numbers, so take it from an exported field set in the Inspector. */
#define udon_send_custom_network_event(b, target, name)                                                   \
  IUdonEventReceiver_SendCustomNetworkEvent_VRCUdonCommonInterfacesNetworkEventTarget_SystemString(        \
      udon_cast(IUdonEventReceiver, b), (target), udon_as_string(name))
#define udon_set_program_variable(b, name, value) \
  IUdonEventReceiver_SetProgramVariable(udon_cast(IUdonEventReceiver, b), udon_as_string(name), udon_obj(value))
#define udon_get_program_variable(b, name) \
  IUdonEventReceiver_GetProgramVariable(udon_cast(IUdonEventReceiver, b), udon_as_string(name))

/* ===================================================================== memory <-> byte[] */

/* Copy `n` bytes at `src` (linear memory) into `dst[dst_offset..]`; `memory` is the
 * UDON_MEMORY_FIELD getter's value. One EXTERN (System.Buffer.BlockCopy). */
UDON_INLINE void udon_copy_to_array(ByteArray memory, const void *src, int32_t n, ByteArray dst, int32_t dst_offset) {
  SystemBuffer_BlockCopy(udon_cast(Array, memory), (int32_t)(uintptr_t)src, udon_cast(Array, dst), dst_offset, n);
}
/* Copy `n` bytes from `src[src_offset..]` into linear memory at `dst`. */
UDON_INLINE void udon_copy_from_array(ByteArray memory, ByteArray src, int32_t src_offset, void *dst, int32_t n) {
  SystemBuffer_BlockCopy(udon_cast(Array, src), src_offset, udon_cast(Array, memory), (int32_t)(uintptr_t)dst, n);
}
UDON_INLINE int32_t udon_byte_array_length(ByteArray a) { return ByteArray_get_Length(a); }

/* ===================================================================== cells (ref / out) */

/* A one-element array for a `cell` port: `Int32Array c = udon_cell_new(Int32Array);`
 * pass `c`, then read `udon_cell_get(Int32Array, c)`. Works for every <T>Array type. */
#define udon_cell_new(ArrayT) ArrayT##_ctor(1)
#define udon_cell_get(ArrayT, cell) ArrayT##_Get((cell), 0)
#define udon_cell_set(ArrayT, cell, value) ArrayT##_Set((cell), 0, (value))

/* ===================================================================== math / time */

UDON_INLINE float udon_delta_time(void) { return Time_get_deltaTime(); }
UDON_INLINE float udon_time(void) { return Time_get_time(); }
UDON_INLINE float udon_sqrtf(float x) { return Mathf_Sqrt(x); }
UDON_INLINE int32_t udon_round_to_int(float x) { return Mathf_RoundToInt(x); }
UDON_INLINE double udon_sqrt(double x) { return SystemMath_Sqrt(x); }

#endif /* WASDON_UDON_H */
