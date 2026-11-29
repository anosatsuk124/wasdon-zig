"""Generate nominal Rust wrappers and the complete Wasdon ABI import module."""
from wasdon_pack import escape, snake_case, unique, write

KEYWORDS = set("as break const continue crate else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while async await dyn abstract become box do final macro override priv typeof unsized virtual yield try gen".split())
SCALAR = dict(SystemBoolean="bool", SystemByte="u8", SystemSByte="i8", SystemChar="u16",
              SystemInt16="i16", SystemUInt16="u16", SystemInt32="i32", SystemUInt32="u32",
              SystemInt64="i64", SystemUInt64="u64", SystemSingle="f32", SystemDouble="f64")


def result(ty):
    return f" -> {ty}" if ty else ""


def rust_type(port, catalog):
    if port.role == "generic":
        return "SystemType"
    if port.passing == "cell":
        return port.type + "Array"
    if port.passing == "value":
        return SCALAR[port.type]
    return port.type if catalog.handle_type(port.type) else "SystemObject"


def member(node, catalog, name):
    args, raw = [], []
    for i, port in enumerate(node.params):
        ty = rust_type(port, catalog)
        arg = f"p{i}"
        if port.role == "receiver" and node.owner not in SCALAR:
            args.append("self")
            raw.append("self.0")
        else:
            args.append(f"{arg}: {ty}")
            raw.append(f"{arg} as {port.wasm}" if port.passing == "value" else f"{arg}.0")
    call = f"unsafe {{ sys::{node.symbol}({', '.join(raw)}) }}"
    ty = None
    if node.result:
        ty = rust_type(node.result, catalog)
        if ty == "bool":
            call = f"({call}) != 0"
        elif ty in SCALAR.values():
            call = f"({call}) as {ty}"
        else:
            call = f"{ty}({call})"
    return f"pub fn {name}({', '.join(args)}){result(ty)}", call


def generate(catalog, out):
    raw = ['#[link(wasm_import_module="wasdon.v1")]', 'extern "C" {']
    typed = ["use super::sys;", "use core::clone::Clone;", """pub trait Handle: Copy {
    fn from_raw(value: i32) -> Self;
    fn raw(self) -> i32;
    #[inline(always)] fn object(self) -> SystemObject { SystemObject(self.raw()) }
    #[inline(always)] fn cast<T: Handle>(self) -> T { T::from_raw(self.raw()) }
    #[inline(always)] fn is_valid(self) -> bool {
        unsafe { sys::VRCSDKBaseUtilities_IsValid__SystemObject__SystemBoolean(self.raw()) != 0 }
    }
}"""]
    handles = {t.name for t in catalog.types if t.is_handle}
    for owner, nodes in catalog.by_owner.items():
        if owner not in SCALAR and any(n.receiver for n in nodes):
            handles.add(owner)
        for node in nodes:
            handles.update(p.type + "Array" for p in node.params if p.passing == "cell")
    for ty in sorted(handles):
        typed.append(f"""#[repr(transparent)] #[derive(Clone, Copy)]
pub struct {ty}(pub i32);
impl Handle for {ty} {{
    #[inline(always)] fn from_raw(value: i32) -> Self {{ Self(value) }}
    #[inline(always)] fn raw(self) -> i32 {{ self.0 }}
}}""")
    cells = []
    for owner, nodes in catalog.by_owner.items():
        array = catalog.type(owner)
        if owner not in handles:
            typed.append(f"pub enum {owner} {{}}")
        typed.append(f"impl {owner} {{")
        names = unique([n.member_name for n in nodes], snake_case, KEYWORDS)
        for n in nodes:
            params = ", ".join(f"p{i}: {t}" for i, t in enumerate(n.wasm_params))
            raw.append(f'    #[link_name="{n.name}"] pub fn {n.symbol}({params}){result(n.wasm_result)};')
            decl, call = member(n, catalog, names[n.member_name])
            typed.append(f"    #[inline(always)] {decl} {{ {call} }}")
        if array and array.element:
            element = array.element
            signatures = {n.name: names[n.member_name] for n in nodes}
            ops = [f"{owner}.__ctor__SystemInt32__{owner}", f"{owner}.__Get__SystemInt32__{element}",
                   f"{owner}.__Set__SystemInt32_{element}__SystemVoid"]
            if element != "SystemChar" and all(op in signatures for op in ops) and (element in handles or element in SCALAR):
                args = ", ".join(signatures[op] for op in ops)
                cells.append(f"cell_element!({SCALAR.get(element, element)}, {owner}, {args});")
        typed.append("}")
    write(out / "cell_elements.rs", "\n".join(cells) + "\n")
    raw += ['}', '#[link(wasm_import_module="udon.static")]', 'extern "C" {',
            '#[link_name="SystemString.__Copy__SystemString__SystemString"] pub fn utf8_string(ptr: *const u8, len: usize) -> i32;', '}']
    write(out / "sys.rs", "\n".join(raw) + "\n")
    write(out / "typed.rs", "\n".join(typed) + "\n")
    write(out / "mod.rs", "#![no_std]\n#![allow(dead_code, non_snake_case, non_camel_case_types)]\npub mod sys;\npub mod typed;\npub mod fields;\npub use typed::*;\npub use fields::*;\n")
    write(out / "Cargo.toml", """[package]
name = "wasdon"
version = "0.1.0"
edition = "2021"

[lib]
path = "mod.rs"
""")


def describe(node, catalog):
    # A filtered request may omit the sibling that causes a typed-name collision.
    params = ", ".join(f"p{i}: {ty}" for i, ty in enumerate(node.wasm_params))
    return f"unsafe fn sys::{node.symbol}({params}){result(node.wasm_result)}"


def probe(catalog, project):
    lines = ['#![no_std]', '#![allow(non_snake_case, dead_code)]', '#[path="bindings/sys.rs"] mod sys;',
             '#[panic_handler] fn panic(_: &core::panic::PanicInfo) -> ! { core::arch::wasm32::unreachable() }',
             '#[no_mangle] pub extern "C" fn _start() {}']
    for i in range(0, len(catalog.externs), 64):
        lines.append(f'#[no_mangle] pub extern "C" fn Probe{i//64}() {{ unsafe {{')
        for n in catalog.externs[i:i+64]:
            args = ", ".join("0.0" if p.startswith("f") else "0" for p in n.wasm_params)
            lines.append(f"    sys::{n.symbol}({args});")
        lines.append("} }")
    write(project / "main.rs", "\n".join(lines) + "\n")
