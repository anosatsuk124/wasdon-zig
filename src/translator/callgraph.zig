//! Call graph of a WASM module and its strongly connected components.
//!
//! Udon has no call stack, so every function's parameters, locals and
//! temporaries live in fixed heap slots. That is only sound while a function
//! is active at most once; the translator therefore needs to know which
//! functions can be re-entered (the members of a call-graph cycle) so it can
//! save their frames around the calls that may re-enter them
//! (`docs/spec_call_return_conversion.md` §6).
//!
//! Indirect calls are represented through one virtual hub node per canonical
//! function signature: each caller with `call_indirect t` has one edge to the
//! hub of `t`'s canonical signature, and that hub has one edge to each table
//! function of the same signature. That preserves reachability and SCCs
//! exactly while keeping edge count O(call sites + table entries) instead of
//! O(call sites * table entries).

const std = @import("std");
const wasm = @import("wasm");

const Instruction = wasm.Instruction;
const FuncType = wasm.types.FuncType;

pub const no_scc: u32 = std.math.maxInt(u32);

pub const Info = struct {
    /// Component id per function index (imports included; each import is
    /// its own component). Every id is strictly less than `scc.len`.
    scc: []u32,
    /// The function is on a call-graph cycle (including a self call).
    recursive: []bool,
    /// Direct callees of function `f` are
    /// `direct_edges[direct_first[f]..direct_first[f + 1]]`, one entry per
    /// direct call site so caller counts stay exact.
    direct_first: []u32,
    direct_edges: []u32,
    /// Distinct canonical signature ids called indirectly by function `f`
    /// (restricted to signatures with at least one table entry).
    indirect_first: []u32,
    indirect_sigs: []u32,
    /// Distinct table functions belonging to canonical signature `s`.
    sig_first: []u32,
    sig_funcs: []u32,
    /// Maps each Wasm type index to its canonical signature id.
    canonical_type: []u32,
    /// SCC id of canonical signature `s`'s hub node, or `no_scc` when the
    /// hub is not on a cycle with any function.
    sig_scc: []u32,
    /// Throw reachability per graph node: functions followed by signature hubs.
    can_throw: []bool,

    pub fn deinit(self: *Info, gpa: std.mem.Allocator) void {
        gpa.free(self.scc);
        gpa.free(self.recursive);
        gpa.free(self.direct_first);
        gpa.free(self.direct_edges);
        gpa.free(self.indirect_first);
        gpa.free(self.indirect_sigs);
        gpa.free(self.sig_first);
        gpa.free(self.sig_funcs);
        gpa.free(self.canonical_type);
        gpa.free(self.sig_scc);
        gpa.free(self.can_throw);
    }

    pub fn directCallees(self: *const Info, f: u32) []const u32 {
        return self.direct_edges[self.direct_first[f]..self.direct_first[f + 1]];
    }

    pub fn indirectSigs(self: *const Info, f: u32) []const u32 {
        return self.indirect_sigs[self.indirect_first[f]..self.indirect_first[f + 1]];
    }

    pub fn sigFuncs(self: *const Info, sig: u32) []const u32 {
        return self.sig_funcs[self.sig_first[sig]..self.sig_first[sig + 1]];
    }

    pub fn indirectCanThrow(self: *const Info, type_index: u32) bool {
        return type_index < self.canonical_type.len and self.can_throw[self.scc.len + self.canonical_type[type_index]];
    }

    /// Reverse reachability from runtime functions that can suspend. An
    /// indirect signature is one extra node, as in the forward graph.
    pub fn suspending(self: *const Info, arena: std.mem.Allocator, roots: []const u32) ![]bool {
        const n: u32 = @intCast(self.scc.len);
        const callers = try arena.alloc(std.ArrayList(u32), n + self.sig_scc.len);
        @memset(callers, .empty);
        for (0..n) |i| {
            const f: u32 = @intCast(i);
            for (self.directCallees(f)) |callee| if (callee < n) {
                try callers[callee].append(arena, f);
            };
            for (self.indirectSigs(f)) |sig| try callers[n + sig].append(arena, f);
        }
        for (0..self.sig_scc.len) |i| {
            const sig: u32 = @intCast(i);
            for (self.sigFuncs(sig)) |f| try callers[f].append(arena, n + sig);
        }
        const seen = try arena.alloc(bool, callers.len);
        @memset(seen, false);
        var work: std.ArrayList(u32) = .empty;
        try work.appendSlice(arena, roots);
        while (work.pop()) |node| {
            if (seen[node]) continue;
            seen[node] = true;
            try work.appendSlice(arena, callers[node].items);
        }
        return seen;
    }

    /// A direct call from `caller` to `callee` can re-enter `caller` before
    /// it returns.
    pub fn mayReenter(self: *const Info, caller: u32, callee: u32) bool {
        return self.recursive[caller] and self.scc[caller] == self.scc[callee];
    }

    /// An indirect call of `type_index` from `caller` can re-enter `caller`
    /// before it returns. O(1) via the canonical signature hub's SCC.
    pub fn mayReenterIndirect(self: *const Info, caller: u32, type_index: u32) bool {
        if (!self.recursive[caller] or type_index >= self.canonical_type.len) return false;
        const sig = self.canonical_type[type_index];
        return self.sig_scc[sig] == self.scc[caller];
    }
};

pub fn sameFuncType(a: FuncType, b: FuncType) bool {
    return std.mem.eql(wasm.types.ValType, a.params, b.params) and std.mem.eql(wasm.types.ValType, a.results, b.results);
}

const FuncTypeContext = struct {
    pub fn hash(_: @This(), ty: FuncType) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.sliceAsBytes(ty.params));
        h.update(&.{0xFF});
        h.update(std.mem.sliceAsBytes(ty.results));
        return h.final();
    }
    pub fn eql(_: @This(), a: FuncType, b: FuncType) bool {
        return sameFuncType(a, b);
    }
};

const Builder = struct {
    gpa: std.mem.Allocator,
    canonical_type: []const u32,
    sig_has_funcs: []const bool,
    seen_sig_gen: []u32,
    gen: u32 = 0,
    throws: bool = false,
    direct_edges: std.ArrayList(u32) = .empty,
    indirect_sigs: std.ArrayList(u32) = .empty,

    fn collect(self: *Builder, body: []const Instruction) !void {
        for (body) |ins| switch (ins) {
            .throw_, .rethrow, .throw_ref => {
                self.throws = true;
                break;
            },
            .try_, .try_table => |b| {
                try self.collect(b.body);
                for (b.catches) |c| if (c.target == .body) try self.collect(c.target.body);
            },
            .unreachable_, .return_, .br, .br_table => break,
            .call, .return_call => |f| {
                try self.direct_edges.append(self.gpa, f);
                if (ins == .return_call) break;
            },
            .call_indirect, .return_call_indirect => |site| {
                const t = site.type_index;
                if (t < self.canonical_type.len) {
                    const sig = self.canonical_type[t];
                    if (self.sig_has_funcs[sig] and self.seen_sig_gen[sig] != self.gen) {
                        self.seen_sig_gen[sig] = self.gen;
                        try self.indirect_sigs.append(self.gpa, sig);
                    }
                }
                if (ins == .return_call_indirect) break;
            },
            .block, .loop => |b| try self.collect(b.body),
            .if_ => |b| {
                try self.collect(b.then_body);
                if (b.else_body) |e| try self.collect(e);
            },
            else => {},
        };
    }
};

/// `table_funcs` lists functions whose references the module can produce.
/// Duplicates are ignored.
pub fn analyze(gpa: std.mem.Allocator, mod: wasm.Module, num_imported: u32, table_funcs: []const u32) !Info {
    const n: u32 = num_imported + @as(u32, @intCast(mod.codes.len));

    // Canonicalize structurally identical function types in O(types).
    const canonical_type = try gpa.alloc(u32, mod.types_.len);
    errdefer gpa.free(canonical_type);
    var n_sigs: u32 = 0;
    {
        var map: std.HashMapUnmanaged(FuncType, u32, FuncTypeContext, 80) = .empty;
        defer map.deinit(gpa);
        try map.ensureTotalCapacity(gpa, @intCast(mod.types_.len));
        for (mod.types_, 0..) |ty, i| {
            const gop = try map.getOrPut(gpa, ty);
            if (!gop.found_existing) {
                gop.value_ptr.* = n_sigs;
                n_sigs += 1;
            }
            canonical_type[i] = gop.value_ptr.*;
        }
    }

    // Resolve each function's canonical signature once in O(funcs + imports).
    const func_sig = try gpa.alloc(u32, n);
    defer gpa.free(func_sig);
    {
        var i: u32 = 0;
        for (mod.imports) |imp| switch (imp.desc) {
            .func => |t| {
                func_sig[i] = if (t < canonical_type.len) canonical_type[t] else 0;
                i += 1;
            },
            else => {},
        };
        for (mod.funcs, 0..) |t, def| {
            func_sig[num_imported + @as(u32, @intCast(def))] = if (t < canonical_type.len) canonical_type[t] else 0;
        }
    }

    // Group distinct table functions by canonical signature.
    const sig_first = try gpa.alloc(u32, n_sigs + 1);
    errdefer gpa.free(sig_first);
    @memset(sig_first, 0);
    const seen_table = try gpa.alloc(bool, n);
    defer gpa.free(seen_table);
    @memset(seen_table, false);
    var unique_table_count: u32 = 0;
    for (table_funcs) |f| {
        if (f >= n or seen_table[f]) continue;
        seen_table[f] = true;
        if (n_sigs != 0) {
            sig_first[func_sig[f] + 1] += 1;
            unique_table_count += 1;
        }
    }
    for (1..sig_first.len) |i| sig_first[i] += sig_first[i - 1];
    const sig_funcs = try gpa.alloc(u32, unique_table_count);
    errdefer gpa.free(sig_funcs);
    const sig_has_funcs = try gpa.alloc(bool, n_sigs);
    defer gpa.free(sig_has_funcs);
    {
        const cursor = try gpa.dupe(u32, sig_first[0..n_sigs]);
        defer gpa.free(cursor);
        @memset(seen_table, false);
        for (table_funcs) |f| {
            if (f >= n or seen_table[f]) continue;
            seen_table[f] = true;
            if (n_sigs != 0) {
                const s = func_sig[f];
                sig_funcs[cursor[s]] = f;
                cursor[s] += 1;
            }
        }
        for (0..n_sigs) |s| sig_has_funcs[s] = sig_first[s] < sig_first[s + 1];
    }

    // Collect direct edges and deduplicated per-function indirect signature edges.
    const seen_sig_gen = try gpa.alloc(u32, n_sigs);
    defer gpa.free(seen_sig_gen);
    @memset(seen_sig_gen, 0);
    var b: Builder = .{
        .gpa = gpa,
        .canonical_type = canonical_type,
        .sig_has_funcs = sig_has_funcs,
        .seen_sig_gen = seen_sig_gen,
    };
    errdefer b.direct_edges.deinit(gpa);
    errdefer b.indirect_sigs.deinit(gpa);

    const direct_first = try gpa.alloc(u32, n + 1);
    errdefer gpa.free(direct_first);
    @memset(direct_first[0 .. num_imported + 1], 0);
    const indirect_first = try gpa.alloc(u32, n + 1);
    errdefer gpa.free(indirect_first);
    @memset(indirect_first[0 .. num_imported + 1], 0);
    const total = n + n_sigs;
    const can_throw = try gpa.alloc(bool, total);
    errdefer gpa.free(can_throw);
    @memset(can_throw, false);
    for (mod.codes, 0..) |code, i| {
        b.gen += 1;
        b.throws = false;
        try b.collect(code.body);
        can_throw[num_imported + i] = b.throws;
        direct_first[num_imported + i + 1] = @intCast(b.direct_edges.items.len);
        indirect_first[num_imported + i + 1] = @intCast(b.indirect_sigs.items.len);
    }

    const direct_edges = try b.direct_edges.toOwnedSlice(gpa);
    errdefer gpa.free(direct_edges);
    const indirect_sigs = try b.indirect_sigs.toOwnedSlice(gpa);
    errdefer gpa.free(indirect_sigs);

    const scc = try gpa.alloc(u32, n);
    errdefer gpa.free(scc);
    const recursive = try gpa.alloc(bool, n);
    errdefer gpa.free(recursive);
    @memset(recursive, false);
    const sig_scc = try gpa.alloc(u32, n_sigs);
    errdefer gpa.free(sig_scc);
    @memset(sig_scc, no_scc);

    var info: Info = .{
        .scc = scc,
        .recursive = recursive,
        .direct_first = direct_first,
        .direct_edges = direct_edges,
        .indirect_first = indirect_first,
        .indirect_sigs = indirect_sigs,
        .sig_first = sig_first,
        .sig_funcs = sig_funcs,
        .canonical_type = canonical_type,
        .sig_scc = sig_scc,
        .can_throw = can_throw,
    };

    for (0..n) |f| {
        for (info.directCallees(@intCast(f))) |callee| if (callee == f) {
            info.recursive[f] = true;
            break;
        };
    }

    // Tarjan's algorithm over n function nodes + n_sigs hub nodes with an
    // explicit work stack.
    const unvisited = std.math.maxInt(u32);
    const index = try gpa.alloc(u32, total);
    defer gpa.free(index);
    const low = try gpa.alloc(u32, total);
    defer gpa.free(low);
    const on_stack = try gpa.alloc(bool, total);
    defer gpa.free(on_stack);
    @memset(index, unvisited);
    @memset(on_stack, false);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(gpa);
    // For function node v < n:
    //   phase 0 iterates direct_edges[pos .. direct_first[v+1]]
    //   phase 1 iterates indirect_sigs[pos .. indirect_first[v+1]]
    // For hub node v = n + s:
    //   phase 0 iterates sig_funcs[pos .. sig_first[s+1]]
    const Frame = struct { v: u32, pos: u32, phase: u8 = 0 };
    var work: std.ArrayList(Frame) = .empty;
    defer work.deinit(gpa);
    var counter: u32 = 0;
    var func_components: u32 = 0;

    for (0..total) |root| {
        if (index[root] != unvisited) continue;
        const rv: u32 = @intCast(root);
        const start_pos = if (rv < n) direct_first[rv] else sig_first[rv - n];
        try work.append(gpa, .{ .v = rv, .pos = start_pos, .phase = 0 });
        // Tarjan finishes callees before their callers. Fold throws up the
        // DFS tree and publish one answer to every member of a cycle.
        while (work.items.len != 0) {
            const top = &work.items[work.items.len - 1];
            const v = top.v;
            if (index[v] == unvisited) {
                index[v] = counter;
                low[v] = counter;
                counter += 1;
                try stack.append(gpa, v);
                on_stack[v] = true;
            }
            var next_neighbor: ?u32 = null;
            if (v < n) {
                if (top.phase == 0) {
                    if (top.pos < direct_first[v + 1]) {
                        next_neighbor = direct_edges[top.pos];
                        top.pos += 1;
                        // Reachability diagnoses invalid function indices.
                        if (next_neighbor.? >= n) continue;
                    } else {
                        top.phase = 1;
                        top.pos = indirect_first[v];
                    }
                }
                if (top.phase == 1 and next_neighbor == null) {
                    if (top.pos < indirect_first[v + 1]) {
                        next_neighbor = n + indirect_sigs[top.pos];
                        top.pos += 1;
                    }
                }
            } else {
                const s = v - n;
                if (top.pos < sig_first[s + 1]) {
                    next_neighbor = sig_funcs[top.pos];
                    top.pos += 1;
                }
            }
            if (next_neighbor) |w| {
                if (w >= total) continue;
                can_throw[v] = can_throw[v] or can_throw[w];
                if (index[w] == unvisited) {
                    const w_start = if (w < n) direct_first[w] else sig_first[w - n];
                    try work.append(gpa, .{ .v = w, .pos = w_start, .phase = 0 });
                } else if (on_stack[w]) {
                    low[v] = @min(low[v], index[w]);
                }
                continue;
            }
            if (low[v] == index[v]) {
                const cyclic = stack.items[stack.items.len - 1] != v;
                // A singleton hub SCC contains no function and does not take
                // a function component id. Every cyclic SCC includes at least
                // one function because hubs only point to functions.
                const has_func = cyclic or v < n;
                const comp_id = if (has_func) func_components else no_scc;
                while (true) {
                    const w = stack.pop().?;
                    on_stack[w] = false;
                    can_throw[w] = can_throw[v];
                    if (w < n) {
                        info.scc[w] = comp_id;
                        if (cyclic) info.recursive[w] = true;
                    } else {
                        info.sig_scc[w - n] = comp_id;
                    }
                    if (w == v) break;
                }
                if (has_func) func_components += 1;
            }
            _ = work.pop();
            if (work.items.len != 0) {
                const parent = work.items[work.items.len - 1].v;
                can_throw[parent] = can_throw[parent] or can_throw[v];
                low[parent] = @min(low[parent], low[v]);
            }
        }
    }
    return info;
}

/// All function identities that can become runtime values. Declarative
/// segments declare names but never instantiate their entries.
pub fn referencedFunctions(a: std.mem.Allocator, mod: wasm.Module, count: usize) ![]u32 {
    const seen = try a.alloc(bool, count);
    defer a.free(seen);
    @memset(seen, false);
    const mark = struct {
        fn visit(flags: []bool, ins: Instruction) void {
            if (ins == .ref_func and ins.ref_func < flags.len) flags[ins.ref_func] = true;
        }
    }.visit;
    for (mod.elements) |e| if (e.mode != .declarative) {
        for (e.init) |ins| mark(seen, ins);
    };
    for (mod.globals) |g| wasm.instruction.forEach(g.init, seen, mark);
    for (mod.codes) |code| wasm.instruction.forEach(code.body, seen, mark);
    var funcs: std.ArrayList(u32) = .empty;
    for (seen, 0..) |v, i| if (v) {
        try funcs.append(a, @intCast(i));
    };
    return funcs.toOwnedSlice(a);
}

fn constantTableIndex(ins: Instruction, wide: bool) ?u32 {
    return switch (ins) {
        .i32_const => |v| if (wide) null else @bitCast(v),
        .i64_const => |v| if (wide) std.math.cast(u32, v) else null,
        else => null,
    };
}

/// Rewrite a known index in a private immutable table before constructing
/// the call graph. Type equality is structural (two different type indices
/// can describe the same function). Leave the general dispatch in place
/// for tables a host can supply or mutate.
pub fn directTableCalls(a: std.mem.Allocator, mod: wasm.Module, imported: u32) ![]const wasm.module.Code {
    if (mod.tables.len == 0) return mod.codes;
    var n_imports: u32 = 0;
    for (mod.imports) |imp| n_imports += @intFromBool(imp.desc == .table);
    const fixed = try a.alloc(bool, n_imports + mod.tables.len);
    @memset(fixed, true);
    @memset(fixed[0..n_imports], false);
    for (mod.exports) |exp| if (exp.desc == .table and exp.desc.table < fixed.len) {
        fixed[exp.desc.table] = false;
    };
    for (mod.codes) |code| wasm.instruction.forEach(code.body, fixed, struct {
        fn visit(flags: []bool, ins: Instruction) void {
            const dst = switch (ins) {
                .table_set, .table_grow, .table_fill => |idx| idx,
                .table_copy => |op| op.dst,
                .table_init => |op| op.table,
                else => return,
            };
            if (dst < flags.len) flags[dst] = false;
        }
    }.visit);
    const Slots = std.AutoHashMapUnmanaged(struct { u32, u32 }, u32);
    var slots: Slots = .empty;
    defer slots.deinit(a);
    for (mod.elements) |e| {
        if (e.mode != .active or e.table_index >= fixed.len or !fixed[e.table_index]) continue;
        // A global offset can be supplied or overridden by the host.
        const wide = mod.tables[e.table_index - n_imports].limits.memory64;
        const offset = if (e.offset.len == 1) constantTableIndex(e.offset[0], wide) else null;
        const base = offset orelse {
            fixed[e.table_index] = false;
            continue;
        };
        for (e.init, 0..) |ins, i| {
            const index = std.math.add(u32, base, @intCast(i)) catch break;
            const key = .{ e.table_index, index };
            if (ins == .ref_func) try slots.put(a, key, ins.ref_func) else _ = slots.remove(key);
        }
    }
    if (slots.count() == 0) return mod.codes;
    const Pass = struct {
        fn body(alloc: std.mem.Allocator, m: wasm.Module, table: *const Slots, immutable: []const bool, n: u32, instructions: []const Instruction) std.mem.Allocator.Error![]const Instruction {
            var copy: ?[]Instruction = null;
            for (instructions, 0..) |ins, i| {
                var op = ins;
                switch (op) {
                    .block, .loop => |*b| {
                        const sub = try body(alloc, m, table, immutable, n, b.body);
                        if (sub.ptr == b.body.ptr) continue;
                        b.body = sub;
                    },
                    .if_ => |*b| {
                        const yes = try body(alloc, m, table, immutable, n, b.then_body);
                        const no = if (b.else_body) |old| try body(alloc, m, table, immutable, n, old) else null;
                        if (yes.ptr == b.then_body.ptr and (no == null or no.?.ptr == b.else_body.?.ptr)) continue;
                        b.then_body = yes;
                        b.else_body = no;
                    },
                    .call_indirect, .return_call_indirect => |site| {
                        const sig = site.type_index;
                        if (site.table >= immutable.len or !immutable[site.table]) continue;
                        if (i == 0 or sig >= m.types_.len) continue;
                        const defined = site.table - (immutable.len - m.tables.len);
                        const index = constantTableIndex(instructions[i - 1], m.tables[defined].limits.memory64) orelse continue;
                        const f = table.get(.{ site.table, index }) orelse continue;
                        if (f < n or f - n >= m.funcs.len or !sameFuncType(m.types_[sig], m.types_[m.funcs[f - n]])) continue;
                        if (copy == null) copy = try alloc.dupe(Instruction, instructions);
                        copy.?[i - 1] = .nop;
                        op = if (ins == .return_call_indirect) .{ .return_call = f } else .{ .call = f };
                    },
                    else => continue,
                }
                if (copy == null) copy = try alloc.dupe(Instruction, instructions);
                copy.?[i] = op;
            }
            return copy orelse instructions;
        }
    };
    var codes: ?[]wasm.module.Code = null;
    for (mod.codes, 0..) |code, i| {
        const body = try Pass.body(a, mod, &slots, fixed, imported, code.body);
        if (body.ptr != code.body.ptr) {
            if (codes == null) codes = try a.dupe(wasm.module.Code, mod.codes);
            codes.?[i].body = body;
        }
    }
    return codes orelse mod.codes;
}

// ------------------------------- tests -------------------------------

const testing = std.testing;

fn moduleWithBodies(bodies: []const []const Instruction, codes: []wasm.module.Code, funcs: []u32, types: []const FuncType) wasm.Module {
    for (bodies, 0..) |b, i| {
        codes[i] = .{ .locals = &.{}, .body = b };
        funcs[i] = 0;
    }
    return .{ .types_ = types, .funcs = funcs, .codes = codes };
}

const void_type = [_]FuncType{.{ .params = &.{}, .results = &.{} }};

test "self recursion" {
    var codes: [1]wasm.module.Code = undefined;
    var funcs: [1]u32 = undefined;
    const mod = moduleWithBodies(&.{&.{.{ .call = 0 }}}, &codes, &funcs, &void_type);
    var info = try analyze(testing.allocator, mod, 0, &.{});
    defer info.deinit(testing.allocator);
    try testing.expect(info.recursive[0]);
    try testing.expect(info.mayReenter(0, 0));
    try testing.expectEqual(@as(usize, 1), info.directCallees(0).len);
}

test "mutual recursion shares a component; a leaf does not" {
    var codes: [3]wasm.module.Code = undefined;
    var funcs: [3]u32 = undefined;
    const mod = moduleWithBodies(&.{
        &.{ .{ .call = 1 }, .{ .call = 2 } },
        &.{.{ .call = 0 }},
        &.{},
    }, &codes, &funcs, &void_type);
    var info = try analyze(testing.allocator, mod, 0, &.{});
    defer info.deinit(testing.allocator);
    try testing.expect(info.recursive[0] and info.recursive[1] and !info.recursive[2]);
    try testing.expect(info.mayReenter(0, 1) and info.mayReenter(1, 0));
    try testing.expect(!info.mayReenter(0, 2));
}

test "a linear chain is not recursive" {
    var codes: [3]wasm.module.Code = undefined;
    var funcs: [3]u32 = undefined;
    const mod = moduleWithBodies(&.{ &.{.{ .call = 1 }}, &.{.{ .call = 2 }}, &.{} }, &codes, &funcs, &void_type);
    var info = try analyze(testing.allocator, mod, 0, &.{});
    defer info.deinit(testing.allocator);
    for (info.recursive) |r| try testing.expect(!r);
}

test "call_indirect reaches table functions of the same type only" {
    const types = [_]FuncType{
        .{ .params = &.{}, .results = &.{} },
        .{ .params = &.{.i32}, .results = &.{} },
    };
    var codes: [2]wasm.module.Code = undefined;
    var funcs: [2]u32 = undefined;
    // f0 (type 0) does call_indirect of type 0; the table holds f0 and f1.
    var mod = moduleWithBodies(&.{ &.{.{ .call_indirect = .{ .type_index = 0 } }}, &.{} }, &codes, &funcs, &types);
    funcs[1] = 1;
    mod.funcs = &funcs;
    var info = try analyze(testing.allocator, mod, 0, &.{ 0, 1 });
    defer info.deinit(testing.allocator);
    try testing.expect(info.recursive[0]);
    try testing.expect(info.mayReenterIndirect(0, 0));
    try testing.expect(!info.mayReenterIndirect(0, 1));
    try testing.expect(!info.recursive[1]);
}

test "unassigned nodes are not marked recursive when an earlier SCC is cyclic" {
    // f0 <-> f1 form SCC 0 (size 2), while f2..f5 have not been visited yet
    // when SCC 0 is popped. Uninitialized scc[] slots must not falsely mark
    // f2..f5 recursive.
    var codes: [6]wasm.module.Code = undefined;
    var funcs: [6]u32 = undefined;
    const mod = moduleWithBodies(&.{
        &.{.{ .call = 1 }},
        &.{.{ .call = 0 }},
        &.{.{ .call = 3 }},
        &.{.{ .call = 4 }},
        &.{.{ .call = 5 }},
        &.{},
    }, &codes, &funcs, &void_type);
    var info = try analyze(testing.allocator, mod, 0, &.{});
    defer info.deinit(testing.allocator);
    try testing.expect(info.recursive[0] and info.recursive[1]);
    for (2..6) |f| try testing.expect(!info.recursive[f]);
}

test "calls after an unconditional transfer do not create edges" {
    var codes: [2]wasm.module.Code = undefined;
    var funcs: [2]u32 = undefined;
    const mod = moduleWithBodies(&.{
        &.{ .return_, .{ .call = 0 }, .{ .call = 1 } },
        &.{},
    }, &codes, &funcs, &void_type);
    var info = try analyze(testing.allocator, mod, 0, &.{});
    defer info.deinit(testing.allocator);
    try testing.expect(!info.recursive[0]);
    try testing.expectEqual(@as(usize, 0), info.directCallees(0).len);
}

test "many functions calling indirectly into a large table stay linear in edges" {
    const n_funcs = 2000;
    const a = testing.allocator;
    const body = [_]Instruction{ .{ .call_indirect = .{ .type_index = 0 } }, .{ .call_indirect = .{ .type_index = 0 } }, .{ .call_indirect = .{ .type_index = 0 } } };
    const codes = try a.alloc(wasm.module.Code, n_funcs);
    defer a.free(codes);
    const funcs = try a.alloc(u32, n_funcs);
    defer a.free(funcs);
    const table = try a.alloc(u32, n_funcs);
    defer a.free(table);
    for (0..n_funcs) |i| {
        codes[i] = .{ .locals = &.{}, .body = &body };
        funcs[i] = 0;
        table[i] = @intCast(i);
    }
    const mod: wasm.Module = .{ .types_ = &void_type, .funcs = funcs, .codes = codes };
    var info = try analyze(a, mod, 0, table);
    defer info.deinit(a);
    // Compressed graph stores one indirect edge per caller + one per table entry,
    // not 3 * 2000 * 2000 = 12,000,000 edges.
    try testing.expectEqual(@as(usize, n_funcs), info.indirect_sigs.len);
    try testing.expectEqual(@as(usize, n_funcs), info.sig_funcs.len);
    try testing.expect(info.recursive[0] and info.mayReenterIndirect(0, 0));
    for (info.scc) |c| try testing.expect(c < n_funcs);
}
