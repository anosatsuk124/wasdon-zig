//! Field access and behaviour declarations.
use super::*;
pub trait FieldValue: Copy {
    type Raw: Copy;
    fn decode(raw: Self::Raw) -> Self;
    fn encode(self) -> Self::Raw;
}
impl<T: Handle> FieldValue for T {
    type Raw = i32;
    fn decode(raw: i32) -> Self {
        T::from_raw(raw)
    }
    fn encode(self) -> i32 {
        self.raw()
    }
}
macro_rules! scalar {
    ($($ty:ty => $raw:ty),*) => {$(
        impl FieldValue for $ty {
            type Raw = $raw;
            fn decode(raw: $raw) -> Self { raw as Self }
            fn encode(self) -> $raw { self as $raw }
        }
    )*}
}
scalar!(i32=>i32, u32=>i32, i64=>i64, u64=>i64, f32=>f32, f64=>f64, u8=>i32, i8=>i32, u16=>i32, i16=>i32);
impl FieldValue for bool {
    type Raw = i32;
    fn decode(raw: i32) -> Self {
        raw != 0
    }
    fn encode(self) -> i32 {
        self as i32
    }
}

#[doc(hidden)]
#[macro_export]
macro_rules! field_type {
    (i32) => {
        "int"
    };
    (u32) => {
        "uint"
    };
    (i64) => {
        "SystemInt64"
    };
    (u64) => {
        "SystemUInt64"
    };
    (u8) => {
        "SystemByte"
    };
    (i8) => {
        "SystemSByte"
    };
    (u16) => {
        "SystemUInt16"
    };
    (i16) => {
        "SystemInt16"
    };
    (f32) => {
        "float"
    };
    (f64) => {
        "SystemDouble"
    };
    (Behaviour) => {
        "VRCUdonUdonBehaviour"
    };
    (GameObject) => {
        "gameobject"
    };
    (Transform) => {
        "transform"
    };
    ($t:ident) => {
        stringify!($t)
    };
}
#[doc(hidden)]
#[macro_export]
macro_rules! field_option {
    (sync = $v:literal) => {
        concat!(",\"sync\":{\"enabled\":true,\"mode\":", stringify!($v), "}")
    };
    ($k:ident = $v:literal) => {
        concat!(",\"", stringify!($k), "\":", stringify!($v))
    };
}
#[doc(hidden)]
#[macro_export]
macro_rules! json_entries {
    () => {""};
    ($first:expr $(,$rest:expr)*) => {concat!($first $(,",", $rest)*)};
}
/// Declare fields, metadata, and exported parameterless event bodies in one place.
#[macro_export]
macro_rules! behaviour {
    (sync $mode:literal;
     fields { $($name:ident : $ty:ident $(=> $setter:ident)? [$($key:ident = $val:literal),*] ;)* }
     events { $(fn $event:ident () $body:block)* }) => {
        $(#[allow(non_snake_case)] mod $name {
            use super::*;
            type Raw = <$ty as FieldValue>::Raw;
            #[link(wasm_import_module="wasdon.field")]
            extern "C" {
                #[link_name=stringify!($name)] fn read() -> Raw;
                $(#[link_name=stringify!($setter)] fn $setter(v: Raw);)?
            }
            #[used] static GET: unsafe extern "C" fn() -> Raw = read;
            pub fn get() -> $ty { FieldValue::decode(unsafe { read() }) }
            $(#[used] static SET: unsafe extern "C" fn(Raw) = $setter;
              pub fn set(v: $ty) { unsafe { $setter(v.encode()) } })?
        })*
        $(#[allow(non_snake_case)] #[no_mangle] pub extern "C" fn $event() $body)*
        const META: &str = concat!("{\"version\":1,\"behaviour\":{\"syncMode\":",stringify!($mode),"},\"fields\":{",
            json_entries!($(concat!("\"",stringify!($name),"\":{\"source\":{\"kind\":\"import\",\"module\":\"wasdon.field\",\"name\":\"",stringify!($name),"\"",
                $(",\"setter\":\"",stringify!($setter),"\"",)? "},\"type\":\"",field_type!($ty),"\"",
                $(field_option!($key=$val),)* "}")),*),
            "},\"functions\":{",json_entries!($(concat!("\"",stringify!($event),"\":{\"source\":{\"kind\":\"export\",\"name\":\"",stringify!($event),"\"},\"label\":\"",stringify!($event),"\"}")),*),"}}");
        #[no_mangle] pub extern "C" fn __udon_meta_ptr() -> *const u8 { META.as_ptr() }
        #[no_mangle] pub extern "C" fn __udon_meta_len() -> usize { META.len() }
    };
}
