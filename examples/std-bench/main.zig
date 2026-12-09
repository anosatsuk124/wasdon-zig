//! Udon event adapter. Keep input preparation and output transfer separate
//! from the measured kernel.
const std = @import("std");
const udon = @import("udon");
const core = @import("core");

var state: core.State = undefined;

extern "env" fn @"bench.seed"() i32;
extern "env" fn @"bench.output"() udon.ByteArray;

export fn Load() void {
    state.init(@bitCast(@"bench.seed"()));
}

export fn Run() void {
    state.run();
}

export fn Read() void {
    udon.copyToArray(std.mem.asBytes(&state.output), @"bench.output"(), 0);
}

comptime {
    udon.exportMeta("{ \"version\": 1, \"fields\": {" ++ udon.memory_field ++ "," ++
        \\ "seed": { "source": {"kind":"import","name":"bench.seed"}, "udonName":"seed", "type":"int", "export":true },
        \\ "output": { "source": {"kind":"import","name":"bench.output"}, "udonName":"output", "type":"SystemByteArray", "export":true }
        \\}}
    );
}
