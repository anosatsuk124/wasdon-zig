#![no_std]
//! Wasdon bindings for a single-threaded Udon behaviour.
#![allow(dead_code, non_snake_case, non_camel_case_types, unused_imports)]
pub mod sys;
pub mod typed;
pub use typed::*;
mod fields;
pub use fields::*;

/// Copy UTF-8 from Wasm memory into a managed string.
#[inline(always)]
pub fn text(s: &str) -> SystemString {
    SystemString(unsafe { sys::utf8_string(s.as_ptr(), s.len()) })
}
/// Join managed strings without allocating in Wasm.
pub fn concat(a: SystemString, b: SystemString) -> SystemString {
    SystemString::concat_string_string(a, b)
}
pub trait UdonText {
    fn udon_text(self) -> SystemString;
}
macro_rules! numeric_text {
    ($($ty:ty => $ops:ident),*) => {$(
        impl UdonText for $ty {
            fn udon_text(self) -> SystemString { $ops::to_string(self) }
        }
    )*}
}
numeric_text!(i32 => SystemInt32, i64 => SystemInt64, f32 => SystemSingle, f64 => SystemDouble);
pub trait LogValue {
    fn log_object(self) -> SystemObject;
}
impl<T: Handle> LogValue for T {
    fn log_object(self) -> SystemObject {
        self.object()
    }
}
impl LogValue for &str {
    fn log_object(self) -> SystemObject {
        text(self).object()
    }
}
/// Send a literal or any managed handle to Unity's console.
pub fn log(x: impl LogValue) {
    UnityEngineDebug::log(x.log_object())
}
pub fn warn(x: impl LogValue) {
    UnityEngineDebug::log_warning(x.log_object())
}
pub fn error(x: impl LogValue) {
    UnityEngineDebug::log_error(x.log_object())
}

pub type Behaviour = VRCUdonCommonInterfacesIUdonEventReceiver;
pub type GameObject = UnityEngineGameObject;
pub type Transform = UnityEngineTransform;
/// Obtain the System.Type required by a generic extern.
pub fn type_of(value: impl Handle) -> SystemType {
    value.object().get_type()
}
pub fn take_ownership(go: GameObject) {
    VRCSDKBaseNetworking::set_owner(VRCSDKBaseNetworking::get_local_player(), go)
}
pub fn is_owner(go: GameObject) -> bool {
    VRCSDKBaseNetworking::is_owner(go)
}
pub fn send_event(target: Behaviour, name: &str) {
    target.send_custom_event(text(name))
}
pub fn send_network_event(
    target: Behaviour,
    audience: VRCUdonCommonInterfacesNetworkEventTarget,
    name: &str,
) {
    target.send_custom_network_event(
        audience,
        text(name),
    )
}
pub fn set_variable(target: Behaviour, name: &str, value: impl Handle) {
    target.set_program_variable(text(name), value.object())
}
pub fn get_variable(target: Behaviour, name: &str) -> SystemObject {
    target.get_program_variable(text(name))
}
pub fn delta_time() -> f32 {
    UnityEngineTime::get_delta_time()
}
pub use UnityEngineMathf as Mathf;

/// Copy between a Wasm slice and a managed byte array. Pass the __G__memory field.
pub fn copy_to_array(memory: SystemByteArray, src: &[u8], dest: SystemByteArray, offset: i32) {
    SystemBuffer::block_copy(
        memory.cast(),
        src.as_ptr() as i32,
        dest.cast(),
        offset,
        src.len() as i32,
    )
}
pub fn copy_from_array(
    memory: SystemByteArray,
    src: SystemByteArray,
    offset: i32,
    dest: &mut [u8],
) {
    SystemBuffer::block_copy(
        src.cast(),
        offset,
        memory.cast(),
        dest.as_mut_ptr() as i32,
        dest.len() as i32,
    )
}

/// Types with a catalogued one-dimensional managed array constructor and indexers.
pub trait CellElement: Copy {
    type Array: Handle;
    fn allocate() -> Self::Array;
    fn read(a: Self::Array) -> Self;
    fn write(a: Self::Array, v: Self);
}
macro_rules! cell_element {
    // Both managed element types map to u16. Cell<u16> uses SystemUInt16Array.
    (u16, SystemCharArray, $ctor:ident, $get:ident, $set:ident) => {};
    ($t:ty, $a:ident, $ctor:ident, $get:ident, $set:ident) => {
        impl CellElement for $t {
            type Array = $a;
            fn allocate() -> $a {
                $a::$ctor(1)
            }
            fn read(a: $a) -> Self {
                a.$get(0)
            }
            fn write(a: $a, v: Self) {
                a.$set(0, v)
            }
        }
    };
}
include!("cell_elements.rs");
/// A one-element managed array for a ref/out argument.
pub struct Cell<T: CellElement>(pub T::Array);
impl<T: CellElement> Cell<T> {
    pub fn new() -> Self {
        Self(T::allocate())
    }
    pub fn value(&self) -> T {
        T::read(self.0)
    }
    pub fn set(&self, v: T) {
        T::write(self.0, v)
    }
}
#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    core::arch::wasm32::unreachable()
}
