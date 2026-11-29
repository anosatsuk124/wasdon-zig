# Rules of the Udon target

1. **Handles stay out of memory.** Objects, strings, vectors, arrays and
   every other non-numeric Udon value is an opaque handle. Keep handles in
   local variables, parameters and return values, or in fields. Never put
   one in a global variable that lives in linear memory, a struct reached
   through a pointer, an array or a closure, and never compute with one.
   Test for null or destroyed objects with the library's `isValid`.
2. **Events end.** Each event (`_update` included) must return; Udon halts a
   behaviour whose event runs more than 10 seconds, permanently. Split long
   computations across frames (`_update`, or a custom event re-sent with
   `SendCustomEventDelayedFrames`) and keep progress in variables.
3. **Every instruction costs.** Udon runs every WebAssembly instruction as
   interpreted Udon instructions and EXTERN calls. Use 32-bit integers for
   counters and coordinates, keep hot values in locals, prefer `switch` to
   long `if` chains, build strings with Udon's `String.Concat` (one call)
   instead of formatting in memory, and use speed-optimized builds for
   kernels. `wasdon run … --profile` shows where the time goes.
4. **What the translator rejects**: SIMD, exceptions (and `setjmp`/`longjmp`
   built on them), tail calls, multi-value blocks, reference types/GC,
   memory64. Packs configure their compilers to avoid them;
   `wasdon inspect` names the culprit if a library pulls one in.
5. **Strings into Udon** are handles made by the library (`str("…")`); a
   pointer is not a string.
6. **Enums**: Udon cannot create non-zero enum values from integers. Use an
   overload without the enum, a field of the enum type (its zero value or a
   value set in the Inspector), or a value read from an object that has it.
7. **Any WASM library works** if it compiles for wasm32 without the features
   in 4 and without needing a host beyond WASI preview 1: C libraries (zlib,
   stb, Lua, mruby), Rust crates (`no_std` or `wasm32-wasip1`), DSP code from
   Faust, interpreters. Their exported functions become events your Udon
   code and UdonSharp scripts can call.
