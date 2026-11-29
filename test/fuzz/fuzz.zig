//! Fuzz tests (`docs/fuzzing.md`). `zig build test` runs each target over
//! its seed corpus and a fixed number of deterministic inputs;
//! `zig build fuzz --fuzz` runs them under Zig's fuzzer.

test {
    _ = @import("harness.zig");
    _ = @import("wasm_gen.zig");
    _ = @import("parsers.zig");
    _ = @import("udon_program.zig");
    _ = @import("translate_diff.zig");
}
