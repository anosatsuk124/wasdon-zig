//! Fixed-width deterministic input generator, shared by native and Wasm.
pub fn next(seed: *u32) u32 {
    seed.* = seed.* *% 1664525 +% 1013904223;
    return seed.*;
}
