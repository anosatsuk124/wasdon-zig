//! Translate, check and execute fixtures, then report static sizes and
//! deterministic VM counters. See docs/benchmark_methodology.md.

const std = @import("std");
const wasdon = @import("wasdon_zig");
const fixtures = @import("fixtures");
const vm = wasdon.udon.vm;
const Writer = std.Io.Writer;

const Suite = enum { all, examples, @"std-bench" };
const OpCounts = std.enums.EnumFieldStruct(vm.Opcode, u64, 0);
const Counters = struct {
    instructions: u64,
    externs: u64,
    opcodes: OpCounts,

    fn from(stats: vm.Stats) Counters {
        var opcodes: OpCounts = .{};
        inline for (std.meta.fields(vm.Opcode), stats.ops) |field, count| @field(opcodes, field.name) = count;
        return .{ .instructions = stats.instrs, .externs = stats.externs, .opcodes = opcodes };
    }
};
const Event = struct { name: []const u8, runs: u32, total: Counters };
const Row = struct {
    name: []const u8,
    category: []const u8,
    scenario: []const u8,
    measured_event: ?[]const u8,
    wasm_bytes: usize,
    heap_slots: u32,
    static_instructions: u32,
    static_externs: u32,
    code_bytes: u32,
    uasm_bytes: usize,
    dynamic: Counters,
    weighted_cost: u64,
    events: []const Event,

    fn comparisonMetrics(row: Row) [5]u64 {
        return .{ row.dynamic.instructions, row.dynamic.externs, row.weighted_cost, row.code_bytes, row.heap_slots };
    }
};
const Snapshot = struct {
    version: u32 = 1,
    suite: Suite,
    filter: ?[]const u8,
    control_flow_cleanup: bool,
    without: wasdon.translator.Disable,
    target_int64_xor_hash: bool,
    benchmarks: []const Row,
};
const Config = struct {
    suite: Suite = .all,
    filter: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    emit: ?[]const u8 = null,
    json: ?[]const u8 = null,
    baseline: ?[]const u8 = null,
    translation: wasdon.Options = .{},
};

fn parseArgs(args: []const []const u8) !Config {
    var config: Config = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--target-int64-xor-hash")) {
            config.translation.int64_xor_hash = true;
        } else if (eql(arg, "--no-opt")) {
            config.translation.optimize = false;
        } else if (eql(arg, "--json")) {
            config.json = "-";
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "--")) {
                i += 1;
                config.json = args[i];
            }
        } else if (eql(arg, "--suite") or eql(arg, "--filter") or eql(arg, "--profile") or
            eql(arg, "--emit") or eql(arg, "--baseline") or eql(arg, "--without"))
        {
            i += 1;
            if (i == args.len or std.mem.startsWith(u8, args[i], "--")) {
                std.debug.print("{s} requires a value\n", .{arg});
                return error.MissingValue;
            }
            const value = args[i];
            if (eql(arg, "--suite")) {
                config.suite = std.meta.stringToEnum(Suite, value) orelse {
                    std.debug.print("unknown suite '{s}' (expected all, examples or std-bench)\n", .{value});
                    return error.UnknownSuite;
                };
            } else if (eql(arg, "--filter")) {
                config.filter = value;
            } else if (eql(arg, "--profile")) {
                config.profile = value;
            } else if (eql(arg, "--emit")) {
                config.emit = value;
            } else if (eql(arg, "--baseline")) {
                config.baseline = value;
            } else {
                var names = std.mem.tokenizeScalar(u8, value, ',');
                while (names.next()) |name| {
                    inline for (std.meta.fields(wasdon.translator.Disable)) |field| {
                        if (eql(name, field.name)) {
                            @field(config.translation.disable, field.name) = true;
                            break;
                        }
                    } else {
                        std.debug.print("unknown optimization '{s}'\n", .{name});
                        return error.UnknownOptimization;
                    }
                }
            }
        } else {
            std.debug.print("unknown argument '{s}'\n", .{arg});
            return error.UnknownArgument;
        }
    }
    return config;
}

const table_header =
    "| Example | wasm bytes | heap | instr | externs (static) | code bytes | uasm bytes | executed instr | executed externs |\n" ++
    "|---|---:|---:|---:|---:|---:|---:|---:|---:|\n";
const event_header =
    "\nPer event (average over the scenario)\n\n" ++
    "| Example | event | runs | instr / run | externs / run |\n" ++
    "|---|---|---:|---:|---:|\n";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const config = parseArgs(args[1..]) catch return 2;
    const json_stdout = config.json != null and eql(config.json.?, "-");
    const baseline = if (config.baseline) |path| try readBaseline(init.io, arena, path) else null;

    wasdon.udon.nodes.loadForProcess(init) catch |err| {
        std.debug.print(
            "error: could not load the Udon node catalog ({s}, {t}). Run `zig build && zig-out/bin/wasdon nodes setup` (requires .NET 8 SDK), export `Library/Wasdon/udon_nodes.txt` from Unity, or set WASDON_NODE_CATALOG.\n",
            .{ init.environ_map.get("WASDON_NODE_CATALOG") orelse "project catalog", err },
        );
        return 1;
    };

    var out_buf: [8192]u8 = undefined;
    var out: std.Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    var err: std.Io.File.Writer = .init(.stderr(), init.io, &err_buf);
    const w = &out.interface;
    const report = if (json_stdout) &err.interface else w;
    var rows: std.ArrayList(Row) = .empty;
    var profiles: Writer.Allocating = .init(arena);
    var failed = false;
    for (fixtures.examples) |ex| {
        const standard = ex.category != null;
        if ((config.suite == .examples and standard) or (config.suite == .@"std-bench" and !standard)) continue;
        if (config.filter) |filter| if (std.mem.indexOf(u8, ex.name, filter) == null) continue;
        const row = measure(init.io, init.gpa, arena, ex, config, &profiles.writer) catch |e| {
            std.debug.print("{s}: {t}\n", .{ ex.name, e });
            failed = true;
            continue;
        };
        try rows.append(arena, row);
    }
    if (rows.items.len == 0) {
        std.debug.print("no benchmarks completed for the selected suite and filter\n", .{});
        return 1;
    }

    if (!json_stdout) try printMarkdown(w, arena, rows.items);
    try report.writeAll(profiles.written());
    if (baseline) |base| try printComparison(report, arena, base.benchmarks, rows.items);
    try report.flush();
    if (config.json) |path| {
        // A failed run must not replace a complete baseline.
        if (failed) return 1;
        const snapshot: Snapshot = .{
            .suite = config.suite,
            .filter = config.filter,
            .control_flow_cleanup = config.translation.optimizeAssembly(),
            .without = config.translation.disable,
            .target_int64_xor_hash = config.translation.int64_xor_hash,
            .benchmarks = rows.items,
        };
        if (json_stdout) {
            try writeSnapshot(w, snapshot);
        } else {
            var json: Writer.Allocating = .init(arena);
            try writeSnapshot(&json.writer, snapshot);
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = json.written() });
        }
    }
    try w.flush();
    return @intFromBool(failed);
}

fn measure(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, ex: fixtures.Example, config: Config, profiles: *Writer) !Row {
    var r = try fixtures.run(gpa, ex, config.translation);
    defer r.deinit();
    if (ex.uasm == null and !r.report.ok()) {
        for (r.report.errors[0..@min(20, r.report.errors.len)]) |finding| {
            std.debug.print("{s}:{d}: {s}\n", .{ ex.name, finding.line, finding.message });
        }
        return error.InvalidAssembly;
    }
    if (r.fault) |fault| {
        std.debug.print("{s}: pc=0x{X:0>8}: {s}\n", .{ ex.name, fault.pc, fault.message });
        return error.VmFault;
    }
    const events = try arena.alloc(Event, r.steps.len);
    var measured = r.vm.stats;
    for (r.steps, events) |step, *event| {
        if (!step.found) return error.EventNotFound;
        event.* = .{ .name = step.name, .runs = step.runs, .total = .from(step.stats) };
        if (ex.category != null and eql(step.name, fixtures.bench_run)) measured = step.stats;
    }
    if (ex.category != null) try ex.verify.?(r.vm);
    if (config.emit) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, try std.fmt.allocPrint(arena, "{s}.uasm", .{ex.name}) });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = r.uasm });
    }
    var weighted: u64 = 0;
    inline for (std.meta.fields(vm.Opcode), measured.ops) |field, count| {
        const op: vm.Opcode = @enumFromInt(field.value);
        weighted += count * switch (op) {
            .extern_ => @as(u64, 0),
            .jump_if_false, .jump_indirect, .copy => 2,
            else => 1,
        };
    }
    const profile = if (config.profile) |name| eql(name, ex.name) else false;
    var externs: std.ArrayList(vm.Resolved) = .empty;
    defer externs.deinit(gpa);
    if (profile) try externs.ensureTotalCapacity(gpa, r.vm.resolved.len);
    for (r.vm.resolved, 0..) |ext, i| {
        const count = if (r.work_externs) |counts| counts[i] else ext.count;
        if (count == 0) continue;
        weighted += count * externWeight(ext);
        if (profile) {
            var entry = ext;
            entry.count = count;
            externs.appendAssumeCapacity(entry);
        }
    }
    if (profile) try printProfile(profiles, ex.name, externs.items);
    return .{
        .name = ex.name,
        .category = if (ex.category) |category| @tagName(category) else "examples",
        .scenario = ex.scenario,
        .measured_event = if (ex.category != null) fixtures.bench_run else null,
        .wasm_bytes = ex.wasm.len,
        .heap_slots = r.report.heap_size,
        .static_instructions = r.report.instructions,
        .static_externs = r.report.externs,
        .code_bytes = r.report.code_bytes,
        .uasm_bytes = r.uasm.len,
        .dynamic = .from(measured),
        .weighted_cost = weighted,
        .events = events,
    };
}

fn externWeight(ext: vm.Resolved) u64 {
    const sig = ext.sig orelse return 4;
    const operands = if (ext.impl) |impl| @as(u64, impl.argc) else @as(u64, sig.staticParamCount()) + @intFromBool(sig.receiver != null);
    const surcharge: u64 = if ((eql(sig.type_name, "SystemBuffer") and eql(sig.method, "BlockCopy")) or
        (eql(sig.type_name, "SystemArray") and (eql(sig.method, "Copy") or eql(sig.method, "Clear")))) 8 else if (eql(sig.type_name, "SystemBitConverter") or std.mem.endsWith(u8, sig.type_name, "Array")) 3 else 0;
    return 4 + operands + surcharge;
}

fn printProfile(w: *Writer, name: []const u8, externs: []vm.Resolved) !void {
    std.mem.sort(vm.Resolved, externs, {}, struct {
        fn lessThan(_: void, a: vm.Resolved, b: vm.Resolved) bool {
            return a.count > b.count;
        }
    }.lessThan);
    try w.print("\nExtern profile of `{s}`\n\n| executions | signature |\n|---:|---|\n", .{name});
    for (externs) |ext| try w.print("| {d} | `{s}` |\n", .{ ext.count, ext.text });
}

fn printMarkdown(w: *Writer, arena: std.mem.Allocator, rows: []const Row) !void {
    try w.writeAll(table_header);
    for (rows) |row| {
        try w.print("| `{s}` | {d} | {d} | {d} | {d} | {d} | {d} | {d} | {d} |\n", .{
            row.name,            row.wasm_bytes, row.heap_slots, row.static_instructions,
            row.static_externs,  row.code_bytes, row.uasm_bytes, row.dynamic.instructions,
            row.dynamic.externs,
        });
    }
    try w.writeAll(event_header);
    for (rows) |row| {
        const Totals = struct { instructions: u64 = 0, externs: u64 = 0, runs: u64 = 0 };
        var totals: std.StringArrayHashMapUnmanaged(Totals) = .empty;
        defer totals.deinit(arena);
        for (row.events) |event| {
            if (event.runs == 0) continue;
            const entry = try totals.getOrPutValue(arena, event.name, .{});
            entry.value_ptr.instructions += event.total.instructions;
            entry.value_ptr.externs += event.total.externs;
            entry.value_ptr.runs += event.runs;
        }
        for (totals.keys(), totals.values()) |name, total| {
            try w.print("| `{s}` | `{s}` | {d} | {d} | {d} |\n", .{
                row.name, name, total.runs, total.instructions / total.runs, total.externs / total.runs,
            });
        }
    }
    try w.writeAll("\nExecuted opcodes and weighted cost (standard benchmarks count `Run`)\n\n");
    try w.writeAll("| Example | NOP | PUSH | POP | JUMP_IF_FALSE | JUMP | EXTERN | ANNOTATION | JUMP_INDIRECT | COPY | Weighted cost |\n");
    try w.writeAll("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n");
    for (rows) |row| {
        try w.print("| `{s}` |", .{row.name});
        inline for (std.meta.fields(vm.Opcode)) |field| {
            if (!comptime eql(field.name, "invalid")) try w.print(" {d} |", .{@field(row.dynamic.opcodes, field.name)});
        }
        try w.print(" {d} |\n", .{row.weighted_cost});
    }
}

fn writeSnapshot(w: *Writer, snapshot: Snapshot) !void {
    try std.json.Stringify.value(snapshot, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

fn readBaseline(io: std.Io, arena: std.mem.Allocator, path: []const u8) !Snapshot {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(32 * 1024 * 1024));
    const snapshot = try std.json.parseFromSliceLeaky(Snapshot, arena, data, .{ .ignore_unknown_fields = true });
    if (snapshot.version != 1) return error.UnsupportedSnapshotVersion;
    return snapshot;
}

const Ratio = struct {
    log_sum: f64 = 0,
    count: usize = 0,

    fn add(self: *Ratio, ratio: f64) void {
        self.log_sum += @log(ratio);
        self.count += 1;
    }

    fn mean(self: Ratio) ?f64 {
        return if (self.count == 0) null else @exp(self.log_sum / @as(f64, @floatFromInt(self.count)));
    }
};

fn printRatio(w: *Writer, value: ?f64) !void {
    if (value) |ratio| try w.print(" {d:.4}× |", .{ratio}) else try w.writeAll(" — |");
}

fn printComparison(w: *Writer, arena: std.mem.Allocator, baseline: []const Row, current: []const Row) !void {
    const columns = " executed instr | executed externs | weighted cost | code bytes | heap slots |\n";
    try w.writeAll("\nBaseline / current (ratios above 1 indicate a reduction)\n\n");
    try w.writeAll("| Example |" ++ columns ++ "|---|---:|---:|---:|---:|---:|\n");
    var by_name: std.StringHashMapUnmanaged(Row) = .empty;
    for (baseline) |row| {
        const entry = try by_name.getOrPut(arena, row.name);
        if (entry.found_existing) return error.DuplicateBaselineBenchmark;
        entry.value_ptr.* = row;
    }
    var categories: std.StringArrayHashMapUnmanaged([5]Ratio) = .empty;
    var all: [5]Ratio = @splat(.{});
    var paired: usize = 0;
    for (current) |row| {
        try w.print("| `{s}` |", .{row.name});
        const base = by_name.get(row.name) orelse {
            try w.writeAll(" Missing baseline | — | — | — | — |\n");
            continue;
        };
        if (!eql(base.category, row.category) or !eql(base.scenario, row.scenario) or
            ((base.measured_event == null) != (row.measured_event == null)) or
            !eql(base.measured_event orelse "", row.measured_event orelse ""))
        {
            try w.writeAll(" Different measurement scope | — | — | — | — |\n");
            continue;
        }
        paired += 1;
        const category = try categories.getOrPutValue(arena, row.category, @splat(.{}));
        for (base.comparisonMetrics(), row.comparisonMetrics(), &all, category.value_ptr) |before, after, *overall, *group| {
            const ratio: ?f64 = if (before > 0 and after > 0) @as(f64, @floatFromInt(before)) / @as(f64, @floatFromInt(after)) else null;
            try printRatio(w, ratio);
            if (ratio) |value| {
                overall.add(value);
                group.add(value);
            }
        }
        try w.writeByte('\n');
    }
    try w.print("\nGeometric mean speedup ({d}/{d} selected benchmarks paired, positive metrics only)\n\n", .{ paired, current.len });
    try w.writeAll("| Category |" ++ columns ++ "|---|---:|---:|---:|---:|---:|\n");
    try printMean(w, "all", all);
    for (categories.keys(), categories.values()) |name, ratios| try printMean(w, name, ratios);
}

fn printMean(w: *Writer, name: []const u8, ratios: [5]Ratio) !void {
    try w.print("| {s} |", .{name});
    for (ratios) |ratio| {
        if (ratio.mean()) |mean| try w.print(" {d:.4}× (n={d}) |", .{ mean, ratio.count }) else try printRatio(w, null);
    }
    try w.writeByte('\n');
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
