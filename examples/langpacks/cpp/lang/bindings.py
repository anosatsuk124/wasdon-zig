"""Emit freestanding C++ declarations from the SDK catalog."""
from collections import defaultdict
from wasdon_pack import escape, lower_camel, sanitize, unique, write

KEYWORDS = set("""alignas alignof and and_eq asm auto bitand bitor bool break case catch
char char8_t char16_t char32_t class compl concept const consteval constexpr constinit
const_cast continue co_await co_return co_yield decltype default delete do double dynamic_cast
else enum explicit export extern false float for friend goto if inline int long mutable
namespace new noexcept not not_eq nullptr operator or or_eq private protected public
register reinterpret_cast requires return short signed sizeof static static_assert static_cast
struct switch template this thread_local throw true try typedef typeid typename union unsigned
using virtual void volatile wchar_t while xor xor_eq""".split())
WASM = {"i32": "int", "i64": "long long", "f32": "float", "f64": "double", None: "void"}
SCALARS = dict(zip(("System" + t for t in
                    "Boolean Byte SByte Char Int16 UInt16 Int32 UInt32 Int64 UInt64 Single Double".split()),
                   ["bool", "unsigned char", "signed char", "char16_t", "short", "unsigned short",
                    "int", "unsigned", "long long", "unsigned long long", "float", "double"]))


def ident(name):
    return escape(sanitize(name), KEYWORDS)


def raw_decl(n):
    args = ", ".join(WASM[p] for p in n.wasm_params)
    return f"{WASM[n.wasm_result]} {ident(n.symbol)}({args})"


def describe(node, catalog):
    return raw_decl(node).replace(ident(node.symbol) + "(", "wasdon::sys::" + ident(node.symbol) + "(", 1)


def owner_name(c, name):
    t = c.type(name)
    return ident(t.short) + ("" if t.is_handle else "Ops") if t else ident(name)


def value_type(c, name):
    if name in SCALARS:
        return SCALARS[name]
    t = c.handle_type(name)
    return "wasdon::" + (ident(t.short) if t else "SystemObject")


def typed(c, p):
    if p is None:
        return "void"
    if p.role == "generic":
        return "wasdon::Type"
    t = value_type(c, p.type)
    return f"wasdon::Cell<{t}>" if p.passing == "cell" else t


def generate(c, out):
    raw = ['#pragma once', 'namespace wasdon::sys {', 'extern "C" {',
           '__attribute__((import_module("udon.static"), import_name("SystemString.__Copy__SystemString__SystemString"))) int copyString(const char*, int);']
    owners = {t.name: owner_name(c, t.name) for t in c.types}
    owners.update({o: owner_name(c, o) for o in c.by_owner})
    header = ['#pragma once', '#include "wasdon_sys.hpp"', 'namespace wasdon {']
    header.extend(f"struct {name};" for name in owners.values())
    header.extend(['struct Handle {', '    int raw;',
                   '    explicit constexpr Handle(int h) : raw(h) {}',
                   '    template<class T> constexpr T cast() const { return T(raw); }',
                   '    constexpr operator SystemObject() const;',
                   '    bool isValid() const { return sys::VRCSDKBaseUtilities_IsValid__SystemObject__SystemBoolean(raw) != 0; }',
                   '};', 'template<class T> struct ArrayOf;',
                   '''template<class T> struct Cell : Handle {
    using Handle::Handle;
    using Traits = ArrayOf<T>;
    static Cell make() { return Cell(Traits::Array::ctor(1).raw); }
    T value() const { return this->template cast<typename Traits::Array>().get(0); }
    void set(T value) const { this->template cast<typename Traits::Array>().set(0, value); }
};'''])
    declarations = defaultdict(list)
    bodies = []
    for owner, nodes in c.by_owner.items():
        name = owners[owner]
        names = unique([n.member_name for n in nodes], lower_camel, KEYWORDS)
        for n in nodes:
            raw.append(f'__attribute__((import_module("wasdon.v1"), import_name("{n.name}"))) {raw_decl(n)};')
            instance = not n.static and c.handle_type(owner)
            ports = n.arguments if instance else n.params
            params = ", ".join(f"{typed(c,p)} p{i}" for i,p in enumerate(ports))
            args = ["raw"] if instance else []
            args.extend(f"p{i}" + ("" if p.passing == "value" else ".raw") for i,p in enumerate(ports))
            sig = f"{names[n.member_name]}({params})" + (" const" if instance else "")
            result = typed(c, n.result)
            declarations[owner].append("    " + ("" if instance else "static ") + f"{result} {sig};")
            call = f"sys::{ident(n.symbol)}({', '.join(args)})"
            expr = call if not n.result else f"return static_cast<{result}>({call})"
            bodies.append(f"inline __attribute__((always_inline)) {result} {name}::{sig} {{ {expr}; }}")
    for owner,name in owners.items():
        base = " : Handle" if c.handle_type(owner) else ""
        header.append(f"struct {name}{base} {{")
        if base:
            header.append("    using Handle::Handle;")
        header.extend(declarations[owner])
        header.append("};")
    header.append("constexpr Handle::operator SystemObject() const { return SystemObject(raw); }")
    for t in c.types:
        if t.element and (c.handle_type(t.element) or t.element in SCALARS):
            header.append(f"template<> struct ArrayOf<{value_type(c,t.element)}> {{ using Array = {owners[t.name]}; }};")
    write(out / "wasdon_sys.hpp", "\n".join(raw + ["}", "}", ""]))
    write(out / "wasdon_types.hpp", "\n".join(header + bodies + ["}", ""]))


def probe(catalog, project):
    lines = ['#include "wasdon_sys.hpp"', 'extern "C" __attribute__((export_name("_start"))) void start() {}']
    for i, n in enumerate(catalog.externs):
        if i % 64 == 0:
            lines.append(f'extern "C" __attribute__((export_name("Probe{i//64}"))) void probe{i//64}() {{')
        lines.append(f"    wasdon::sys::{ident(n.symbol)}({', '.join('0' for _ in n.params)});")
        if i % 64 == 63 or i + 1 == len(catalog.externs):
            lines.append("}")
    write(project / "main.cpp", "\n".join(lines) + "\n")
