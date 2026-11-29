#pragma once
#include "wasdon_types.hpp"

namespace wasdon {
/// Copy UTF-8 bytes into a managed string. The literal overload excludes the terminator.
inline String str(const char* bytes, int length) { return String(sys::copyString(bytes, length)); }
template<unsigned N> inline String str(const char (&text)[N]) { return str(text, N-1); }
inline String concat(String a, String b) { return String::concat_SystemString_SystemString(a,b); }
inline String toString(int n) { return Int32Ops::toString_void(n); }
inline String toString(long long n) { return Int64Ops::toString_void(n); }
inline String toString(float n) { return SingleOps::toString_void(n); }
inline String toString(double n) { return DoubleOps::toString_void(n); }

/// Send a managed object or UTF-8 literal to the Unity console.
inline void log(SystemObject x) { Debug::log_SystemObject(x); }
inline void warn(SystemObject x) { Debug::logWarning_SystemObject(x); }
inline void error(SystemObject x) { Debug::logError_SystemObject(x); }
template<unsigned N> inline void log(const char (&s)[N]) { log(str(s)); }
template<unsigned N> inline void warn(const char (&s)[N]) { warn(str(s)); }
template<unsigned N> inline void error(const char (&s)[N]) { error(str(s)); }

/// Use the local player as the new owner before mutating a synced variable.
inline void takeOwnership(GameObject go) {
    VRCSDKBaseNetworking::setOwner(VRCSDKBaseNetworking::get_LocalPlayer(), go);
}
inline bool isOwner(GameObject go) { return VRCSDKBaseNetworking::isOwner_UnityEngineGameObject(go); }
inline void requestSerialization(IUdonEventReceiver self) { self.requestSerialization(); }
inline void sendCustomEvent(IUdonEventReceiver target, String event) { target.sendCustomEvent(event); }
inline void sendCustomNetworkEvent(IUdonEventReceiver target, NetworkEventTarget group, String event) {
    target.sendCustomNetworkEvent_VRCUdonCommonInterfacesNetworkEventTarget_SystemString(group,event);
}
inline void setProgramVariable(IUdonEventReceiver target, String name, SystemObject value) {
    target.setProgramVariable(name,value);
}
inline SystemObject getProgramVariable(IUdonEventReceiver target, String name) {
    return target.getProgramVariable(name);
}
inline Type typeOf(SystemObject object) { return object.getType(); }
inline float deltaTime() { return Time::get_deltaTime(); }

/// Pass the __G__memory field, a byte range, and a managed array with sufficient capacity.
inline void copyToArray(ByteArray memory, const void* src, int length, ByteArray dst, int offset=0) {
    SystemBuffer::blockCopy(memory.cast<Array>(), reinterpret_cast<int>(src), dst.cast<Array>(), offset, length);
}
inline void copyFromArray(ByteArray memory, void* dst, int length, ByteArray src, int offset=0) {
    SystemBuffer::blockCopy(src.cast<Array>(), offset, memory.cast<Array>(), reinterpret_cast<int>(dst), length);
}

namespace detail {
// Used only in decltype to deduce the WASM representation.
template<class T> T fieldValue();
template<class T> constexpr auto encode(T value) {
    if constexpr (requires { value.raw; }) return value.raw;
    else return +value;
}

template<unsigned N> struct Json { char bytes[N]{}; unsigned length = 0; };
template<unsigned A, unsigned B, unsigned C>
consteval auto metadata(const char (&mode)[A], const char (&fields)[B], const char (&events)[C]) {
    Json<A+B+C+100> out;
    auto add = [&](const char* text) {
        while (*text) out.bytes[out.length++] = *text++;
    };
    auto members = [&](const char* text) {
        add(text);
        if (*text) --out.length; // remove the final list separator
    };
    add("{\"version\":1,\"behaviour\":{\"syncMode\":\"");
    add(mode);
    add("\"},\"fields\":{"); members(fields);
    add("},\"functions\":{"); members(events);
    add("}}");
    return out;
}
}
}

// Options for an entry in the project field list.
#define WD_EXPORT ",\"export\":true"
#define WD_DEFAULT(value) ",\"default\":" #value
#define WD_SYNC(mode) ",\"sync\":{\"enabled\":true,\"mode\":\"" #mode "\"}"
#define WD_NAME(name) ",\"udonName\":\"" #name "\""
#define WD_IMPORT(name) __attribute__((import_module("wasdon.field"), import_name(name)))
#define WD_GET(type, name) \
    extern "C" WD_IMPORT(#name) decltype(wasdon::detail::encode(wasdon::detail::fieldValue<type>())) wd_get_##name(); \
    __attribute__((used)) static constexpr auto keep_get_##name = &wd_get_##name; \
    inline type name() { return static_cast<type>(wd_get_##name()); }
#define WD_ACCESS_RO(type, name) WD_GET(type, name)
#define WD_ACCESS_RW(type, name) WD_GET(type, name) \
    extern "C" WD_IMPORT("set_" #name) void wd_set_##name(decltype(wd_get_##name())); \
    __attribute__((used)) static constexpr auto keep_set_##name = &wd_set_##name; \
    inline void set_##name(type value) { wd_set_##name(wasdon::detail::encode(value)); }
#define WD_FIELD(access, type, name, udonType, options) WD_ACCESS_##access(type, name)
#define WD_SETTER_RO(name) ""
#define WD_SETTER_RW(name) ",\"setter\":\"set_" #name "\""
#define WD_FIELD_JSON(access, type, name, udonType, options) \
    "\"" #name "\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"" #name "\"" \
    WD_SETTER_##access(name) "},\"type\":\"" #udonType "\"" options "},"
#define WD_EVENT(fn, label) extern "C" __attribute__((export_name(#label))) void fn();
#define WD_EVENT_JSON(fn, label) \
    "\"" #fn "\":{\"source\":{\"kind\":\"export\",\"name\":\"" #label "\"},\"label\":\"" #label "\"},"
/// Expand the two X-macro lists into accessors, export declarations and embedded metadata.
#define WD_BEHAVIOUR(mode, fields, events) \
    namespace field { fields(WD_FIELD) } \
    events(WD_EVENT) \
    static constexpr auto wd_metadata = wasdon::detail::metadata(#mode, "" fields(WD_FIELD_JSON), "" events(WD_EVENT_JSON)); \
    extern "C" __attribute__((export_name("__udon_meta_ptr"))) const char* wd_meta_ptr() { return wd_metadata.bytes; } \
    extern "C" __attribute__((export_name("__udon_meta_len"))) int wd_meta_len() { return wd_metadata.length; }
