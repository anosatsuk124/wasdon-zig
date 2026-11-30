//! Package the examples as importable WebAssembly, preserving program asset GUIDs.
//! Linux alone needs an additional assembly pass and stays local. Pack gallery
//! lanes stage conformance/julia with fresh bindings and check its pixels in the VM.

const std = @import("std");
const wasdon = @import("wasdon_zig");
const fixtures = @import("fixtures");
const linux_boot = @import("linux_boot");

/// GUID of `unity/Wasdon/Editor/WasdonProgramAsset.cs` (from its .meta).
const program_asset_script = "db8885294ebd4dce1bbd53442e33630b";

const usage =
    \\usage: unity_assets <unity/Wasdon/Examples directory>
    \\         [--cli <wasdon> --packs-root <sdk/packs> --example-packs <examples/langpacks>
    \\          [--langpacks <id,id,…|all>] [--langpack-dirs <dir,dir,…>]]
    \\
;

const Options = struct {
    dir: []const u8,
    check_lanes: bool = false,
    cli: ?[]const u8 = null,
    packs_root: ?[]const u8 = null,
    example_packs: ?[]const u8 = null,
    langpacks: ?[]const u8 = null,
    langpack_dirs: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !u8 {
    try wasdon.udon.nodes.loadForProcess(init);
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = parseArgs(args) orelse {
        std.debug.print(usage, .{});
        return 2;
    };
    const dir = options.dir;
    const io = init.io;

    const julia = try std.fs.path.join(arena, &.{ dir, "Julia" });
    if (options.check_lanes) {
        _ = try buildPackLanes(init, arena, options, julia);
        return 0;
    }
    var count: usize = 0;
    for (fixtures.examples) |ex| {
        if (!fixtures.hasUnityAsset(ex)) continue;
        try writeWasm(io, arena, dir, "Examples", ex.name, ex.wasm, ex.meta);
        count += 1;
    }
    if (fixtures.find("linux")) |ex| {
        var sliced: std.Io.Writer.Allocating = .init(init.gpa);
        defer sliced.deinit();
        try linux_boot.translate(init.gpa, ex.wasm, ex.meta, &sliced.writer);
        try writeLinux(io, arena, dir, sliced.written());
        count += 1;
    }

    // The Julia gallery: the reference lane, then one per language pack.
    try std.Io.Dir.cwd().createDirPath(io, julia);
    try write(io, arena, dir, "Examples/Julia.meta", try std.fmt.allocPrint(arena, folder_meta, .{guid("Examples/Julia")}));
    const reference = fixtures.find("julia-reference").?;
    {
        var text: std.Io.Writer.Allocating = .init(arena);
        _ = try wasdon.translateWithMeta(arena, reference.wasm, reference.meta, &text.writer, .{});
        const source = try std.fmt.allocPrint(arena, "Reference (Zig)\n=== sdk/conformance/reference/julia.zig ===\n{s}", .{@embedFile("julia-reference.source")});
        try verifyJuliaLane(init.gpa, "reference", text.written());
        try writeJuliaLane(io, arena, julia, "reference", reference.wasm, reference.meta, source);
        count += 1;
    }
    if (options.langpacks != null or options.langpack_dirs != null) {
        count += buildPackLanes(init, arena, options, julia) catch |e| {
            std.debug.print("Julia gallery lanes from language packs failed: {t}\n", .{e});
            return 1;
        };
    }
    std.debug.print("wrote {d} examples to {s}\n", .{ count, dir });
    return 0;
}

fn parseArgs(args: []const [:0]const u8) ?Options {
    if (args.len < 2) return null;
    var options: Options = .{ .dir = args[1] };
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--check-lanes")) {
            options.check_lanes = true;
            continue;
        }
        if (i + 1 == args.len) return null;
        const value: []const u8 = args[i + 1];
        if (std.mem.eql(u8, a, "--cli")) {
            options.cli = value;
        } else if (std.mem.eql(u8, a, "--packs-root")) {
            options.packs_root = value;
        } else if (std.mem.eql(u8, a, "--example-packs")) {
            options.example_packs = value;
        } else if (std.mem.eql(u8, a, "--langpacks")) {
            options.langpacks = value;
        } else if (std.mem.eql(u8, a, "--langpack-dirs")) {
            options.langpack_dirs = value;
        } else return null;
        i += 1;
    }
    return options;
}

fn writeLinux(io: std.Io, arena: std.mem.Allocator, dir: []const u8, assembly: []const u8) !void {
    const uasm = "Examples/linux-boot.uasm.txt";
    try write(io, arena, dir, uasm, assembly);
    try write(io, arena, dir, try meta(arena, uasm), try std.fmt.allocPrint(arena, text_meta, .{guid(uasm)}));
    try writeAsset(io, arena, dir, "Examples/linux-boot.asset", "linux-boot", try std.fmt.allocPrint(arena, "  assemblySource: {{fileID: 4900000, guid: {s}, type: 3}}", .{guid(uasm)}));
}

fn writeAsset(io: std.Io, arena: std.mem.Allocator, dir: []const u8, asset: []const u8, name: []const u8, source: []const u8) !void {
    try write(io, arena, dir, asset, try std.fmt.allocPrint(arena, asset_yaml, .{ program_asset_script, name, source }));
    try write(io, arena, dir, try meta(arena, asset), try std.fmt.allocPrint(arena, asset_meta, .{guid(asset)}));
}

fn writeWasm(io: std.Io, arena: std.mem.Allocator, dir: []const u8, prefix: []const u8, name: []const u8, wasm: []const u8, metadata: ?[]const u8) !void {
    const binary = try std.fmt.allocPrint(arena, "{s}/{s}.wasm", .{ prefix, name });
    try write(io, arena, dir, binary, try fixtures.packageWasm(arena, wasm));
    try write(io, arena, dir, try meta(arena, binary), try std.fmt.allocPrint(arena, wasm_meta, .{guid(binary)}));
    const sidecar = try std.fmt.allocPrint(arena, "{s}/{s}.udon_meta.json", .{ prefix, name });
    if (metadata) |json| {
        try write(io, arena, dir, sidecar, json);
        try write(io, arena, dir, try meta(arena, sidecar), try std.fmt.allocPrint(arena, text_meta, .{guid(sidecar)}));
    } else {
        for ([_][]const u8{ sidecar, try meta(arena, sidecar) }) |stale| {
            const path = try std.fs.path.join(arena, &.{ dir, std.fs.path.basename(stale) });
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
        }
    }
    // WasdonWasmImporter adds the WasdonProgramAsset as "program". Unity uses
    // this stable local ID for that object in every imported WebAssembly module.
    const source = try std.fmt.allocPrint(arena, "  sourceKind: 1\n  wasmSource: {{fileID: -2686810026668816932, guid: {s}, type: 3}}", .{guid(binary)});
    const asset = try std.fmt.allocPrint(arena, "{s}/{s}.asset", .{ prefix, name });
    try writeAsset(io, arena, dir, asset, name, source);
}

fn writeJuliaLane(io: std.Io, arena: std.mem.Allocator, julia: []const u8, id: []const u8, wasm: []const u8, metadata: ?[]const u8, source: []const u8) !void {
    const name = try std.fmt.allocPrint(arena, "julia-{s}", .{id});
    const text = try std.fmt.allocPrint(arena, "Examples/Julia/{s}.source.txt", .{name});
    try writeWasm(io, arena, julia, "Examples/Julia", name, wasm, metadata);
    try write(io, arena, julia, text, source);
    try write(io, arena, julia, try meta(arena, text), try std.fmt.allocPrint(arena, text_meta, .{guid(text)}));
}

fn verifyJuliaLane(gpa: std.mem.Allocator, id: []const u8, assembly: []const u8) !void {
    var program = try wasdon.udon.program.parse(gpa, assembly, null);
    defer program.deinit();
    var report = try wasdon.udon.check.check(gpa, &program);
    defer report.deinit();
    if (!report.ok()) {
        for (report.errors[0..@min(report.errors.len, 20)]) |e| std.debug.print("julia-{s}:{d}: {s}\n", .{ id, e.line, e.message });
        return error.JuliaLaneInvalid;
    }
    const vm = try wasdon.udon.vm.Vm.init(gpa, &program, .{ .strict_stack = true });
    defer vm.deinit();
    if (!try vm.runEvent("SelfTest")) return error.JuliaLaneMissingSelfTest;
    const log = try vm.logText();
    if (!std.mem.eql(u8, log, fixtures.julia_self_test)) {
        std.debug.print("julia-{s}: SelfTest logged {s}, expected {s}", .{ id, log, fixtures.julia_self_test });
        return error.JuliaLaneWrongChecksum;
    }
    fixtures.juliaVerify(vm) catch |e| {
        std.debug.print("julia-{s}: the gallery interface differs from the reference: {t}\n", .{ id, e });
        return error.JuliaLaneWrongInterface;
    };
}

// ---------------------------------------------------------------------
//  Language pack lanes
// ---------------------------------------------------------------------

const Pack = struct { dir: []const u8, id: []const u8, display_name: []const u8 };

/// Directories never copied from or listed in a pack's project, as
/// `wasdon language conformance` stages it.
const ignored_dirs = [_][]const u8{ ".wasdon", "target", ".zig-cache", "zig-out", "bindings", ".build" };

fn buildPackLanes(init: std.process.Init, arena: std.mem.Allocator, options: Options, julia: []const u8) !usize {
    const io = init.io;
    const cli = options.cli orelse return error.MissingCli;
    var packs: std.ArrayList(Pack) = .empty;
    if (options.langpacks) |list| {
        const root = options.packs_root orelse return error.MissingPacksRoot;
        const examples = options.example_packs orelse return error.MissingPacksRoot;
        if (std.mem.eql(u8, std.mem.trim(u8, list, " "), "all")) {
            for ([_][]const u8{ root, examples }) |dir|
                if (isDir(io, dir)) try collectPacks(init, arena, cli, dir, &packs, false);
        } else {
            var ids = std.mem.tokenizeAny(u8, list, ", ");
            while (ids.next()) |id| {
                const bundled = try std.fs.path.join(arena, &.{ root, id });
                const dir = if (isDir(io, bundled)) bundled else try std.fs.path.join(arena, &.{ examples, id });
                _ = try addPack(init, arena, cli, dir, &packs, true);
            }
        }
    }
    if (options.langpack_dirs) |list| {
        var dirs = std.mem.tokenizeScalar(u8, list, ',');
        while (dirs.next()) |raw| {
            const path = try std.Io.Dir.cwd().realPathFileAlloc(io, std.mem.trim(u8, raw, " "), arena);
            if (try hasManifest(io, arena, path)) {
                _ = try addPack(init, arena, cli, path, &packs, true);
            } else try collectPacks(init, arena, cli, path, &packs, true);
        }
    }
    if (packs.items.len == 0) {
        std.debug.print("no language pack with a conformance/julia project was found\n", .{});
        return 0;
    }
    // Stand-alone pack projects must not inherit this repository's Cargo
    // workspace (or comparable toolchain settings) from a parent directory.
    const temporary = init.environ_map.get("TMPDIR") orelse init.environ_map.get("TEMP") orelse "/tmp";
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const subdir = try std.fmt.allocPrint(arena, "wasdon-julia-{x}", .{&nonce});
    const scratch = try std.fs.path.join(arena, &.{ temporary, subdir });
    try std.Io.Dir.cwd().createDir(io, scratch, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
    // The CLI resolves packs it does not bundle through a language lock.
    const share = std.fs.path.dirname(std.fs.path.dirname(cli) orelse ".") orelse ".";
    for (packs.items) |pack| {
        std.debug.print("julia-{s}: building {s}/conformance/julia\n", .{ pack.id, pack.dir });
        const stage = try std.fs.path.join(arena, &.{ scratch, pack.id });
        const project = try std.fs.path.join(arena, &.{ stage, "julia" });
        const source_dir = try std.fs.path.join(arena, &.{ pack.dir, "conformance", "julia" });
        try copyTree(io, arena, source_dir, project);
        _ = try runCli(init, arena, &.{ cli, "language", "bindings", pack.dir, "--output", try std.fs.path.join(arena, &.{ project, "bindings" }), "--json" });
        // `wasdon.json`, version 1, as `wasdon init` writes it.
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ project, "wasdon.json" }),
            .data = try std.fmt.allocPrint(arena, "{{\"version\": 1, \"language\": \"{s}\"}}\n", .{pack.id}),
        });
        const bundled = try std.fs.path.join(arena, &.{ share, "share", "wasdon", "packs", pack.id });
        if (!try hasManifest(io, arena, bundled)) {
            _ = try runCli(init, arena, &.{ cli, "language", "add", pack.dir, "--registry", stage, "--json" });
        }
        const reply = try runCli(init, arena, &.{ cli, "build", project, "--output", try std.fs.path.join(arena, &.{ stage, "out" }), "--json" });
        const parsed = std.json.parseFromSliceLeaky(struct { assembly: []const u8, wasm: []const u8, metadata: ?[]const u8 = null }, arena, reply, .{ .ignore_unknown_fields = true }) catch {
            std.debug.print("julia-{s}: unexpected reply from wasdon build: {s}\n", .{ pack.id, reply });
            return error.UnexpectedBuildReply;
        };
        const assembly = try std.Io.Dir.cwd().readFileAlloc(io, parsed.assembly, arena, .limited(256 << 20));
        const source = try sourceText(io, arena, pack, source_dir);
        const wasm = try std.Io.Dir.cwd().readFileAlloc(io, parsed.wasm, arena, .limited(64 << 20));
        const metadata = if (parsed.metadata) |path| try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20)) else null;
        if (options.check_lanes) {
            for ([_][]const u8{ "wasm", "source.txt", "udon_meta.json" }, [_]?[]const u8{ try fixtures.packageWasm(arena, wasm), source, metadata }) |suffix, fresh| {
                const path = try std.fmt.allocPrint(arena, "{s}/julia-{s}.{s}", .{ julia, pack.id, suffix });
                if (fresh) |expected| {
                    const checked_in = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20));
                    if (std.mem.eql(u8, expected, checked_in)) continue;
                } else if (!isFile(io, path)) continue;
                std.debug.print("{s} is out of date: regenerate this lane with zig build unity\n", .{path});
                return error.StaleJuliaLane;
            }
        } else {
            try verifyJuliaLane(init.gpa, pack.id, assembly);
            try writeJuliaLane(io, arena, julia, pack.id, wasm, metadata, source);
        }
    }
    return packs.items.len;
}

/// Every pack under `root` that has a `conformance/julia` project.
fn collectPacks(init: std.process.Init, arena: std.mem.Allocator, cli: []const u8, root: []const u8, packs: *std.ArrayList(Pack), required: bool) !void {
    const io = init.io;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |e| {
        std.debug.print("cannot read the pack directory {s}: {t}\n", .{ root, e });
        return e;
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    var found = false;
    for (names.items) |name| {
        if (try addPack(init, arena, cli, try std.fs.path.join(arena, &.{ root, name }), packs, false)) found = true;
    }
    if (required and !found) {
        std.debug.print("{s} holds no language pack with a conformance/julia project\n", .{root});
        return error.NoPacks;
    }
}

fn hasManifest(io: std.Io, arena: std.mem.Allocator, dir: []const u8) !bool {
    for ([_][]const u8{ "wasdon-language.toml", "wasdon-language.json" }) |name| {
        if (isFile(io, try std.fs.path.join(arena, &.{ dir, name }))) return true;
    }
    return false;
}

fn addPack(init: std.process.Init, arena: std.mem.Allocator, cli: []const u8, dir: []const u8, packs: *std.ArrayList(Pack), required: bool) !bool {
    const io = init.io;
    const julia = try std.fs.path.join(arena, &.{ dir, "conformance", "julia" });
    if (!isDir(io, julia) or !try hasManifest(io, arena, dir)) {
        if (!required) return false;
        std.debug.print("{s} is not a language pack with a conformance/julia project\n", .{dir});
        return error.NotAJuliaPack;
    }
    const json = try runCli(init, arena, &.{ cli, "language", "info", dir, "--json" });
    const manifest = try std.json.parseFromSliceLeaky(struct { id: []const u8, displayName: ?[]const u8 = null }, arena, json, .{ .ignore_unknown_fields = true });
    for (manifest.id) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return error.InvalidPackId;
    }
    if (manifest.id.len == 0 or std.mem.eql(u8, manifest.id, "reference")) return error.InvalidPackId;
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, dir, arena);
    for (packs.items) |p| if (std.mem.eql(u8, p.id, manifest.id)) {
        if (std.mem.eql(u8, p.dir, absolute)) return true;
        std.debug.print("language pack {s} is listed twice ({s} and {s})\n", .{ manifest.id, p.dir, dir });
        return error.DuplicatePack;
    };
    try packs.append(arena, .{ .dir = absolute, .id = manifest.id, .display_name = manifest.displayName orelse manifest.id });
    return true;
}

/// The display name, then every file of the project except JSON
/// (metadata, manifests) and build directories, each under its path.
fn sourceText(io: std.Io, arena: std.mem.Allocator, pack: Pack, source_dir: []const u8) ![]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    try listFiles(io, arena, source_dir, "", &files);
    std.mem.sort([]const u8, files.items, {}, lessThan);
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{s}\n", .{pack.display_name});
    for (files.items) |rel| {
        if (std.mem.endsWith(u8, rel, ".json")) continue;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ source_dir, rel }), arena, .limited(1 << 20));
        if (std.mem.indexOfScalar(u8, text, 0) != null) continue; // binary
        try out.writer.print("=== {s}/conformance/julia/{s} ===\n{s}", .{ pack.id, rel, text });
        if (!std.mem.endsWith(u8, text, "\n")) try out.writer.writeByte('\n');
    }
    return out.written();
}

fn listFiles(io: std.Io, arena: std.mem.Allocator, root: []const u8, rel: []const u8, files: *std.ArrayList([]const u8)) !void {
    const path = if (rel.len == 0) root else try std.fs.path.join(arena, &.{ root, rel });
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = if (rel.len == 0) try arena.dupe(u8, entry.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, entry.name });
        switch (entry.kind) {
            .file => try files.append(arena, child),
            .directory => if (!isIgnored(entry.name)) try listFiles(io, arena, root, child, files),
            else => {},
        }
    }
}

fn copyTree(io: std.Io, arena: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    var files: std.ArrayList([]const u8) = .empty;
    try listFiles(io, arena, from, "", &files);
    try std.Io.Dir.cwd().createDirPath(io, to);
    for (files.items) |rel| {
        const dest = try std.fs.path.join(arena, &.{ to, rel });
        if (std.fs.path.dirname(dest)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        const data = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ from, rel }), arena, .limited(64 << 20));
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = data });
    }
}

fn isIgnored(name: []const u8) bool {
    for (ignored_dirs) |d| if (std.mem.eql(u8, name, d)) return true;
    return false;
}

fn runCli(init: std.process.Init, arena: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = std.process.run(arena, init.io, .{ .argv = argv }) catch |e| {
        std.debug.print("cannot run {s}: {t}\n", .{ argv[0], e });
        return e;
    };
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("`{s}` failed:\n{s}{s}\n", .{ try std.mem.join(arena, " ", argv), result.stderr, result.stdout });
        return error.CliFailed;
    }
    return result.stdout;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

fn isDir(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn lessThan(_: void, l: []const u8, r: []const u8) bool {
    return std.mem.lessThan(u8, l, r);
}

// ---------------------------------------------------------------------
//  Unity files
// ---------------------------------------------------------------------

fn meta(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.meta", .{path});
}

/// `path` is relative to `unity/Wasdon/`; `dir` is the folder it is in.
fn write(io: std.Io, arena: std.mem.Allocator, dir: []const u8, path: []const u8, data: []const u8) !void {
    const full = try std.fs.path.join(arena, &.{ dir, std.fs.path.basename(path) });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
}

/// A Unity GUID that depends only on the asset's path inside
/// `unity/Wasdon/`.
fn guid(path: []const u8) [32]u8 {
    var digest: [16]u8 = undefined;
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update("wasdon-zig/unity/Wasdon/");
    md5.update(path);
    md5.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

const folder_meta =
    \\fileFormatVersion: 2
    \\guid: {s}
    \\folderAsset: yes
    \\DefaultImporter:
    \\  externalObjects: {{}}
    \\  userData:
    \\  assetBundleName:
    \\  assetBundleVariant:
    \\
;

const wasm_meta =
    \\fileFormatVersion: 2
    \\guid: {s}
    \\ScriptedImporter:
    \\  internalIDToNameTable: []
    \\  externalObjects: {{}}
    \\  serializedVersion: 2
    \\  script: {{fileID: 11500000, guid: 8c911be45f694c8ea3c9677aba7467d8, type: 3}}
    \\
;

const text_meta =
    \\fileFormatVersion: 2
    \\guid: {s}
    \\TextScriptImporter:
    \\  externalObjects: {{}}
    \\  userData: 
    \\  assetBundleName: 
    \\  assetBundleVariant: 
    \\
;

const asset_meta =
    \\fileFormatVersion: 2
    \\guid: {s}
    \\NativeFormatImporter:
    \\  externalObjects: {{}}
    \\  mainObjectFileID: 11400000
    \\  userData: 
    \\  assetBundleName: 
    \\  assetBundleVariant: 
    \\
;

/// A `WasdonProgramAsset` whose assembly comes from the text file. The
/// serialized program is left empty: the Udon SDK creates it on import.
const asset_yaml =
    \\%YAML 1.1
    \\%TAG !u! tag:unity3d.com,2011:
    \\--- !u!114 &11400000
    \\MonoBehaviour:
    \\  m_ObjectHideFlags: 0
    \\  m_CorrespondingSourceObject: {{fileID: 0}}
    \\  m_PrefabInstance: {{fileID: 0}}
    \\  m_PrefabAsset: {{fileID: 0}}
    \\  m_GameObject: {{fileID: 0}}
    \\  m_Enabled: 1
    \\  m_EditorHideFlags: 0
    \\  m_Script: {{fileID: 11500000, guid: {s}, type: 3}}
    \\  m_Name: {s}
    \\  m_EditorClassIdentifier: 
    \\  serializedUdonProgramAsset: {{fileID: 0}}
    \\  udonAssembly: 
    \\  assemblyError: 
    \\{s}
    \\  heapSize: 0
    \\
;
