//! wasdon-zig CLI. The only place that touches stdio and the file system;
//! everything else is library code under `src/`.

const std = @import("std");
const Io = std.Io;

const wasdon_zig = @import("wasdon_zig");
const build_options = @import("build_options");
const udon = wasdon_zig.udon;

const usage =
    \\Usage:
    \\  wasdon doctor [--json]
    \\      Report this installation: version, paths, packs, skills, project.
    \\  wasdon skills <list|install> [--agent claude|agents|all] [--global] [--project <dir>]
    \\      Install the bundled agent skills into .claude/skills and .agents/skills.
    \\  wasdon language <new|add|list|schema|info|context|validate|conformance|doctor|setup|bindings> [--help]
    \\  wasdon init [directory] --lang <id>
    \\  wasdon build [project] [--output <directory>] [--json]
    \\  wasdon nodes <setup|search|show|catalog|types|events|names> [--json] [--help]
    \\      Use --lang <id> with search or show to include the pack's declarations.
    \\  wasdon version
    \\  wasdon-zig translate <input.wasm> [-o <output.uasm>] [--meta <file.json>] [--strict] [--stats]
    \\                       [--stub-unknown-imports]
    \\      Translate a WebAssembly module to Udon Assembly (stdout without -o).
    \\      A module built for WASI (wasm32-wasi, wasm32-wasip1) needs nothing
    \\      more. --meta reads __udon_meta from a JSON file instead of from the
    \\      module; --strict rejects imports that are not Udon externs; --stats
    \\      prints the size of the result, including the heap size it needs;
    \\      --stub-unknown-imports links unresolved non-extern imports as halting
    \\      stubs so size and heap requirements can be previewed before binding them.
    \\      --without <a,b,…> leaves optimizations out, to see whether one of
    \\      them is behind a wrong result; an unknown name lists them.
    \\      --target-int64-xor-hash uses a target where Int64.GetHashCode is the
    \\      XOR of the two 32-bit words (verified Unity 2022.3 Mono profiles).
    \\  wasdon-zig inspect <input.wasm> [--meta <file.json>] [--imports] [--json]
    \\      Report the module's size, its imports, and everything in it the
    \\      translator does not support — all of it, where `translate` stops
    \\      at the first. --imports lists every import in module order; --json
    \\      writes the complete report and import list as JSON.
    \\  wasdon-zig check <program.uasm>
    \\      Validate Udon Assembly against the spec and the Udon node list, and
    \\      report the heap size it needs.
    \\  wasdon-zig run <program.uasm> [--events <list>] [--profile [N]] [--quiet] [--max-steps N]
    \\                 [--set <name>=<value>] [--set-bytes <name>=<path>] [--stop-at-store N]
    \\      Execute Udon Assembly in the bundled Udon VM emulator and print the
    \\      log output plus executed-instruction statistics. <list> is a comma
    \\      separated event sequence, each optionally repeated with *N, e.g.
    \\      "_start,_interact*3,_update*60" (default: "_start").
    \\      --set and --set-bytes (repeatable) populate Udon fields before events
    \\      run; --set parses the value for the variable's declared type and
    \\      --set-bytes loads a file into a SystemByteArray field.
    \\      --stop-at-store N halts at the N-th write to linear memory and
    \\      prints a digest of all writes so far: run two translations of one
    \\      module with the same N to find the first write where they differ.
    \\
;

const Cli = struct {
    init: std.process.Init,
    arena: std.mem.Allocator,
    out_buf: [8192]u8 = undefined,
    err_buf: [2048]u8 = undefined,
    out: Io.File.Writer = undefined,
    err: Io.File.Writer = undefined,

    fn fail(self: *Cli, comptime fmt: []const u8, args: anytype) u8 {
        const w = &self.err.interface;
        w.print("error: " ++ fmt ++ "\n", args) catch {};
        w.flush() catch {};
        return 1;
    }
};

pub fn main(init: std.process.Init) !u8 {
    var cli: Cli = .{ .init = init, .arena = init.arena.allocator() };
    cli.out = .init(.stdout(), init.io, &cli.out_buf);
    cli.err = .init(.stderr(), init.io, &cli.err_buf);
    defer cli.out.interface.flush() catch {};

    const args = try init.minimal.args.toSlice(cli.arena);
    if (args.len < 2) return cli.fail("missing subcommand\n\n{s}", .{usage});
    const cmd = args[1];
    const rest = args[2..];
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try cli.out.interface.writeAll(usage);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        try cli.out.interface.print("{s}\n", .{build_options.version});
        return 0;
    }
    for ([_][]const u8{ "language", "init", "build", "nodes", "skills", "doctor" }) |sdk_cmd|
        if (std.mem.eql(u8, cmd, sdk_cmd)) return runSdk(&cli, args[1..]);
    for ([_][]const u8{ "inspect", "translate", "run", "check", "linux-boot", "switch-test", "node-list", "node-catalog" }) |name| {
        if (!std.mem.eql(u8, cmd, name)) continue;
        udon.nodes.loadForProcess(init) catch |err| {
            // Offline inspection still works for modules without SDK externs.
            if (err == error.FileNotFound and std.mem.eql(u8, cmd, "inspect") and init.environ_map.get("WASDON_NODE_CATALOG") == null) break;
            return cli.fail(
                "could not load the node catalog ({s}, {t}). Open your Worlds project in Unity, run `wasdon nodes setup` here with the .NET SDK, or set WASDON_NODE_CATALOG to an exported file.",
                .{ init.environ_map.get("WASDON_NODE_CATALOG") orelse "project catalog", err },
            );
        };
        break;
    }
    if (std.mem.eql(u8, cmd, "inspect")) return runInspect(&cli, rest);
    if (std.mem.eql(u8, cmd, "node-catalog")) return udon.nodes.writeCatalog(&cli.out.interface, rest);
    if (std.mem.eql(u8, cmd, "node-list")) {
        // A closed pipe (`| head`) is the reader's choice, not a failure.
        cli.out.interface.writeAll(udon.nodes.catalog.text) catch {};
        cli.out.interface.flush() catch {};
        return 0;
    }
    if (std.mem.eql(u8, cmd, "switch-test")) return runSwitchTest(&cli, rest);
    if (std.mem.eql(u8, cmd, "linux-boot")) return runLinuxBoot(&cli, rest);
    if (std.mem.eql(u8, cmd, "translate")) return runTranslate(&cli, rest);
    if (std.mem.eql(u8, cmd, "run")) return runProgram(&cli, rest);
    if (std.mem.eql(u8, cmd, "check")) return runCheck(&cli, rest);
    return cli.fail("unknown subcommand '{s}'\n\n{s}", .{ cmd, usage });
}

fn runSdk(cli: *Cli, args: []const []const u8) !u8 {
    const io = cli.init.io;
    const a = cli.arena;
    const exe = try Io.Dir.realPathFileAbsoluteAlloc(io, try std.process.executablePathAlloc(io, a), a);
    const prefix = std.fs.path.dirname(std.fs.path.dirname(exe).?) orelse return cli.fail("SDK executable must be under its bin directory", .{});
    const windows = @import("builtin").os.tag == .windows;
    const python = try std.fs.path.join(a, &.{ prefix, "libexec", "python", if (windows) "python.exe" else "bin/python3" });
    var command: std.ArrayList([]const u8) = .empty;
    const interpreter = if (std.Io.Dir.accessAbsolute(io, python, .{})) |_| python else |_| if (windows) "python" else "python3";
    try command.appendSlice(a, &.{ interpreter, "-B", "-X", "utf8", try std.fs.path.join(a, &.{ prefix, "share", "wasdon", "host.py" }) });
    try command.append(a, exe);
    try command.appendSlice(a, args);
    var child = std.process.spawn(io, .{ .argv = command.items }) catch |e|
        return cli.fail("could not start SDK host '{s}': {t}", .{ command.items[0], e });
    return switch (try child.wait(io)) {
        .exited => |status| status,
        else => 1,
    };
}

/// The switches of `translate --without`, as the fields of `Disable` name
/// them.
const optimization_names = names: {
    var list: []const u8 = "";
    for (@typeInfo(wasdon_zig.translator.Disable).@"struct".fields, 0..) |f, i| list = list ++ (if (i == 0) "" else ", ") ++ f.name;
    break :names list;
};

fn runInspect(cli: *Cli, args: []const []const u8) !u8 {
    var list_imports = false;
    var as_json = false;
    var input: ?[]const u8 = null;
    var meta_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--meta")) {
            i += 1;
            if (i == args.len) return cli.fail("--meta requires a path", .{});
            meta_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--imports")) {
            list_imports = true;
        } else if (std.mem.eql(u8, args[i], "--json")) {
            as_json = true;
        } else if (args[i].len > 0 and args[i][0] == '-') {
            return cli.fail("unknown option '{s}'", .{args[i]});
        } else if (input == null) {
            input = args[i];
        } else return cli.fail("inspect takes one WASM file", .{});
    }
    const path = input orelse return cli.fail("inspect takes one WASM file", .{});
    const bytes = readFile(cli, path) catch |e| return cli.fail("{s}: {t}", .{ path, e });
    const mod = wasdon_zig.wasm.parseModule(cli.arena, bytes) catch |e| return cli.fail("{s}: not a module this parser reads: {t}", .{ path, e });
    // Metadata that cannot be read is reported by `translate`; here it only
    // decides which imports count as bound.
    const meta = if (meta_path) |p| meta: {
        const json = readFile(cli, p) catch |e| return cli.fail("cannot read {s}: {t}", .{ p, e });
        break :meta wasdon_zig.wasm.udon_meta.parse(cli.arena, json) catch null;
    } else wasdon_zig.wasm.parseUdonMetaFromModule(cli.arena, mod) catch null;
    const census = try wasdon_zig.translator.inspect.census(cli.arena, mod, meta);
    const w = &cli.out.interface;
    if (as_json) {
        try wasdon_zig.translator.inspect.reportJson(&census, w);
    } else {
        try wasdon_zig.translator.inspect.report(&census, w);
        if (list_imports) {
            try w.writeAll("\nImports in module order\n");
            try wasdon_zig.translator.inspect.reportImports(mod, w);
        }
    }
    try w.flush();
    return @intFromBool(!census.translatable());
}

fn readFile(cli: *Cli, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(cli.init.io, path, cli.arena, .limited(1 << 30));
}

fn runTranslate(cli: *Cli, args: []const []const u8) !u8 {
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var diagnostics: wasdon_zig.Diagnostics = .init(cli.arena);
    var options: wasdon_zig.Options = .{ .diagnostics = &diagnostics };
    var show_stats = false;
    var meta_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-o")) {
            i += 1;
            if (i == args.len) return cli.fail("-o requires a path", .{});
            output = args[i];
        } else if (std.mem.eql(u8, a, "--meta")) {
            i += 1;
            if (i == args.len) return cli.fail("--meta requires a path", .{});
            meta_path = args[i];
        } else if (std.mem.eql(u8, a, "--target-int64-xor-hash")) {
            options.int64_xor_hash = true;
        } else if (std.mem.eql(u8, a, "--without")) {
            i += 1;
            if (i == args.len) return cli.fail("--without requires a list of optimizations", .{});
            var names = std.mem.tokenizeScalar(u8, args[i], ',');
            while (names.next()) |name| {
                var known = false;
                inline for (@typeInfo(@TypeOf(options.disable)).@"struct".fields) |f| {
                    if (std.mem.eql(u8, name, f.name)) {
                        @field(options.disable, f.name) = true;
                        known = true;
                    }
                }
                if (!known) return cli.fail("unknown optimization '{s}' (" ++ optimization_names ++ ")", .{name});
            }
        } else if (std.mem.eql(u8, a, "--strict")) {
            options.strict = true;
        } else if (std.mem.eql(u8, a, "--stub-unknown-imports")) {
            options.stub_unknown_imports = true;
        } else if (std.mem.eql(u8, a, "--stats")) {
            show_stats = true;
        } else if (a.len > 0 and a[0] == '-') {
            return cli.fail("unknown option '{s}'", .{a});
        } else input = a;
    }
    if (options.strict == true and options.stub_unknown_imports)
        return cli.fail("--stub-unknown-imports cannot be combined with --strict", .{});
    const in_path = input orelse return cli.fail("translate requires an input path", .{});
    const wasm_bytes = readFile(cli, in_path) catch |e| return cli.fail("cannot read {s}: {t}", .{ in_path, e });

    // Translate fully before touching the output so a failure leaves no
    // half-written file behind.
    const meta_json: ?[]const u8 = if (meta_path) |p| readFile(cli, p) catch |e| return cli.fail("cannot read {s}: {t}", .{ p, e }) else null;
    var text: Io.Writer.Allocating = .init(cli.arena);
    const stats = wasdon_zig.translateWithMeta(cli.arena, wasm_bytes, meta_json, &text.writer, options) catch |e|
        return cli.fail("{s}: {t}{s}{s}", .{ in_path, e, if (diagnostics.message.len != 0) ": " else "", diagnostics.message });
    const err = &cli.err.interface;
    for (diagnostics.warnings.items) |w| try err.print("warning: {s}\n", .{w});
    if (show_stats) try err.print(
        "{s}: heap {d} slots ({d} variables + {d} extern signatures), {d} instructions ({d} externs), {d} code bytes\n",
        .{ in_path, stats.heapSize(), stats.vars, stats.unique_externs, stats.instructions, stats.externs, stats.code_bytes },
    );
    try err.flush();
    if (output) |p| {
        try std.Io.Dir.cwd().writeFile(cli.init.io, .{ .sub_path = p, .data = text.written() });
    } else {
        try cli.out.interface.writeAll(text.written());
    }
    return 0;
}

fn loadProgram(cli: *Cli, path: []const u8) !?udon.program.Program {
    // Generated assembly is frequently much larger than its Wasm input.
    const text = std.Io.Dir.cwd().readFileAlloc(cli.init.io, path, cli.arena, .unlimited) catch |e| {
        _ = cli.fail("cannot read {s}: {t}", .{ path, e });
        return null;
    };
    var diag: udon.program.Diagnostic = .{};
    return udon.program.parse(cli.arena, text, &diag) catch |e| switch (e) {
        error.SyntaxError => {
            _ = cli.fail("{s}:{d}: {s}", .{ path, diag.line, diag.message });
            return null;
        },
        else => |x| return x,
    };
}

fn runCheck(cli: *Cli, args: []const []const u8) !u8 {
    if (args.len != 1) return cli.fail("check requires exactly one .uasm path", .{});
    const prog = (try loadProgram(cli, args[0])) orelse return 1;
    const report = try udon.check.check(cli.arena, &prog);
    const w = &cli.out.interface;
    for (report.errors) |e| try w.print("{s}:{d}: {s}\n", .{ args[0], e.line, e.message });
    try w.print(
        \\{s}: {d} error(s)
        \\  heap slots     {d}  ({d} variables + {d} string literals; the stock assembler heap is {d})
        \\  instructions   {d}  ({d} EXTERN, {d} distinct signatures)
        \\  code bytes     {d}
        \\
    , .{
        args[0],                              report.errors.len,
        report.heap_size,                     report.named_vars,
        report.heap_size - report.named_vars, udon.check.default_heap_size,
        report.instructions,                  report.externs,
        report.unique_externs,                report.code_bytes,
    });
    return @intFromBool(!report.ok());
}

fn runProgram(cli: *Cli, args: []const []const u8) !u8 {
    const Assignment = struct { name: []const u8, value: []const u8, is_bytes_file: bool };
    var input: ?[]const u8 = null;
    var events: []const u8 = "_start";
    var profile_top: ?usize = null;
    var quiet = false;
    var options: udon.vm.Options = .{};
    var assignments: std.ArrayList(Assignment) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--events")) {
            i += 1;
            if (i == args.len) return cli.fail("--events requires a list", .{});
            events = args[i];
        } else if (std.mem.eql(u8, a, "--set") or std.mem.eql(u8, a, "--set-bytes")) {
            const is_bytes = std.mem.eql(u8, a, "--set-bytes");
            i += 1;
            if (i == args.len) return cli.fail("{s} requires <name>=<value>", .{a});
            const eq = std.mem.indexOfScalar(u8, args[i], '=') orelse
                return cli.fail("{s} expects <name>=<value>, got '{s}'", .{ a, args[i] });
            if (eq == 0) return cli.fail("{s} variable name cannot be empty", .{a});
            try assignments.append(cli.arena, .{
                .name = args[i][0..eq],
                .value = args[i][eq + 1 ..],
                .is_bytes_file = is_bytes,
            });
        } else if (std.mem.eql(u8, a, "--max-steps")) {
            i += 1;
            if (i == args.len) return cli.fail("--max-steps requires a number", .{});
            options.max_steps = std.fmt.parseInt(u64, args[i], 10) catch return cli.fail("bad --max-steps", .{});
        } else if (std.mem.eql(u8, a, "--stop-at-store")) {
            i += 1;
            if (i == args.len) return cli.fail("--stop-at-store requires a number", .{});
            options.stop_at_store = std.fmt.parseInt(u64, args[i], 10) catch return cli.fail("bad --stop-at-store", .{});
        } else if (std.mem.eql(u8, a, "--profile")) {
            profile_top = 15;
            if (i + 1 < args.len) if (std.fmt.parseInt(usize, args[i + 1], 10)) |n| {
                profile_top = n;
                i += 1;
            } else |_| {};
        } else if (std.mem.eql(u8, a, "--quiet")) {
            quiet = true;
        } else if (a.len > 0 and a[0] == '-') {
            return cli.fail("unknown option '{s}'", .{a});
        } else input = a;
    }
    const path = input orelse return cli.fail("run requires a .uasm path", .{});
    const prog = (try loadProgram(cli, path)) orelse return 1;
    for (prog.issues) |issue| return cli.fail("{s}:{d}: {s}", .{ path, issue.line, issue.message });

    const vm = try udon.vm.Vm.init(cli.arena, &prog, options);
    for (assignments.items) |asg| {
        if (asg.is_bytes_file) {
            const data = std.Io.Dir.cwd().readFileAlloc(cli.init.io, asg.value, cli.arena, .unlimited) catch |e|
                return cli.fail("cannot read bytes file '{s}' for --set-bytes {s}: {t}", .{ asg.value, asg.name, e });
            vm.setVarBytes(asg.name, data) catch |e| switch (e) {
                error.UnknownVariable => return cli.fail("--set-bytes: unknown variable '{s}'", .{asg.name}),
                error.UnsupportedType => return cli.fail("--set-bytes: variable '{s}' is not a SystemByteArray", .{asg.name}),
                error.InvalidValue => return cli.fail("--set-bytes: file '{s}' is too large for a SystemByteArray", .{asg.value}),
                error.OutOfMemory => return error.OutOfMemory,
            };
        } else {
            vm.setVarFromString(asg.name, asg.value) catch |e| switch (e) {
                error.UnknownVariable => return cli.fail("--set: unknown variable '{s}'", .{asg.name}),
                error.UnsupportedType => return cli.fail("--set: variable '{s}' has an unsupported type for --set", .{asg.name}),
                error.InvalidValue => return cli.fail("--set: invalid value '{s}' for variable '{s}'", .{ asg.value, asg.name }),
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }
    const w = &cli.out.interface;
    var steps: std.ArrayList(udon.vm.EventStat) = .empty;
    const outcome = vm.runScenario(events, &steps);
    if (!quiet) for (vm.logs.items) |l| try w.print("[{t}] {s}\n", .{ l.level, l.text });
    try w.print("{s}: heap {d} slots ({d} named), code {d} bytes\n", .{ path, prog.heapSize(), prog.named_count, prog.code_size });
    try w.print("{s:<16} {s:>6} {s:>14} {s:>12} {s:>12}\n", .{ "event", "runs", "instructions", "externs", "per run" });
    for (steps.items) |st| {
        if (!st.found) {
            try w.print("{s:<16} (not exported)\n", .{st.name});
            continue;
        }
        try w.print("{s:<16} {d:>6} {d:>14} {d:>12} {d:>12}\n", .{ st.name, st.runs, st.stats.instrs, st.stats.externs, st.stats.instrs / @max(st.runs, 1) });
    }
    try w.print("{s:<16} {s:>6} {d:>14} {d:>12}\n", .{ "total", "", vm.stats.instrs, vm.stats.externs });
    var status: u8 = 0;
    outcome catch |e| {
        const f = vm.fault orelse udon.vm.Fault{ .pc = 0, .message = "" };
        try w.flush();
        status = cli.fail("halted at pc=0x{X:0>8}: {t}: {s}", .{ f.pc, e, f.message });
        // How control got there: the jumps taken last.
        var buf: [64]u32 = undefined;
        const ew = &cli.err.interface;
        try ew.writeAll("  last jumps:");
        for (vm.trailSlice(&buf)) |pc| try ew.print(" {X}", .{pc});
        try ew.writeAll("\n");
        try ew.flush();
    };
    if (profile_top) |top| {
        try w.writeAll("\nextern profile (executions):\n");
        for ((try vm.profile())[0..@min(top, vm.resolved.len)]) |r| {
            if (r.count == 0) break;
            try w.print("{d:>12}  {s}\n", .{ r.count, r.text });
        }
    }
    return status;
}

/// `switch-test <program.uasm>`: the shared-switch scenario of the starter
/// templates on two VM heaps with a simulated network — the owner toggles,
/// a late joiner receives the synced state, ownership moves and comes back.
fn runSwitchTest(cli: *Cli, args: []const []const u8) !u8 {
    if (args.len != 1) return cli.fail("switch-test takes one .uasm path", .{});
    const prog = (try loadProgram(cli, args[0])) orelse return 1;
    const Vm = udon.vm.Vm;
    const S = struct {
        fn start(vm: *Vm, is_owner: bool) !void {
            vm.host.is_owner = is_owner;
            const target = try vm.newObject("UnityEngineGameObject");
            if (!vm.setVar("target", .{ .object = target })) return error.NoTargetField;
            if (!try vm.runEvent("_start")) return error.NoStartEvent;
            try expectState(vm, false);
        }
        fn expectState(vm: *Vm, enabled: bool) !void {
            const on = vm.getVar("switchOn") orelse return error.NoSwitchField;
            if (on != .boolean) return error.SwitchIsNotBoolean;
            if (on.boolean != enabled) return error.WrongSwitchState;
            const target = vm.getVar("target").?.object;
            const active = target.get("activeSelf") orelse return error.TargetNeverSet;
            if (active.boolean != enabled) return error.WrongTargetState;
        }
        fn deliver(sender: *Vm, receiver: *Vm) !void {
            const index = sender.prog.varIndex("switchOn") orelse return error.NoSwitchField;
            if (sender.prog.vars[index].sync == null) return error.SwitchNotSynced;
            if (!sender.host.is_owner or sender.host.serializations == 0) return error.NoSerialization;
            _ = receiver.setVar("switchOn", sender.heap[index]);
            if (!try receiver.runEvent("_onDeserialization")) return error.NoDeserializationEvent;
        }
        fn scenario(a: std.mem.Allocator, p: *const udon.program.Program) !void {
            const owner = try Vm.init(a, p, .{});
            try start(owner, true);
            if (!try owner.runEvent("_interact")) return error.NoInteractEvent;
            try owner.serialize();
            try expectState(owner, true);
            const joiner = try Vm.init(a, p, .{});
            try start(joiner, false);
            try deliver(owner, joiner);
            try expectState(joiner, true);
            _ = try joiner.runEvent("_interact");
            try joiner.serialize();
            try expectState(joiner, false);
            if (!joiner.host.is_owner) return error.OwnershipNotTaken;
            owner.host.is_owner = false;
            try deliver(joiner, owner);
            try expectState(owner, false);
        }
    };
    S.scenario(cli.arena, &prog) catch |e| return cli.fail("{s}: shared switch scenario failed: {t}", .{ args[0], e });
    try cli.out.interface.print("{s}: shared switch scenario passed\n", .{args[0]});
    return 0;
}

/// `linux-boot <vmlinux.wasm> -o <out.uasm>` (not in the usage text): the
/// Unity Linux example's program, exactly what `zig build unity -Dlinux=`
/// writes. The Unity editor runs it to prepare the example locally, since
/// the GPL kernel image is not redistributed with the package.
fn runLinuxBoot(cli: *Cli, args: []const []const u8) !u8 {
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-o") and i + 1 < args.len) {
            i += 1;
            output = args[i];
        } else if (input == null and !std.mem.startsWith(u8, args[i], "-")) {
            input = args[i];
        } else return cli.fail("usage: linux-boot <vmlinux.wasm> -o <out.uasm>", .{});
    }
    const in_path = input orelse return cli.fail("usage: linux-boot <vmlinux.wasm> -o <out.uasm>", .{});
    const out_path = output orelse return cli.fail("linux-boot requires -o <out.uasm>", .{});
    const gpa = cli.init.gpa;
    const io = cli.init.io;
    const wasm = std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .limited(1 << 30)) catch |e|
        return cli.fail("cannot read {s}: {t}", .{ in_path, e });
    defer gpa.free(wasm);
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    @import("linux_boot").translate(gpa, wasm, null, &text.writer) catch |e|
        return cli.fail("{s}: {t}", .{ in_path, e });
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = text.written() }) catch |e|
        return cli.fail("cannot write {s}: {t}", .{ out_path, e });
    return 0;
}
