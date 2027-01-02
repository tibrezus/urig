//! Design-problem detectors — the "see problems in the design" layer.
//! Every detector is bounded and returns at most `max_report` rows.
//! Findings are cheap structural signals for humans and agents, not proofs.

const std = @import("std");
const graph = @import("graph.zig");
const memory = @import("memory.zig");
const builder = @import("builder.zig");
const query = @import("query.zig");
const sort = @import("sort.zig");

pub const max_report: usize = 20;

pub const Dup = struct {
    name: []const u8,
    first_file: u32,
    other_file: u32,
    occurrences: u32,
};

pub const Report = struct {
    cycles: [][]const u32 = &.{},
    dead: []const u32 = &.{},
    hubs_in: []const u32 = &.{},
    hubs_out: []const u32 = &.{},
    god_files: []const u32 = &.{},
    big_files: []const u32 = &.{},
    dups: []const Dup = &.{},
    no_test_components: []const []const u8 = &.{},
    dead_total: u32 = 0,
    god_total: u32 = 0,
    dup_total: u32 = 0,

    pub fn compute(rt: *const query.Runtime) Report {
        var r: Report = .{};
        r.cycles = rt.cycles();
        r.dead = computeDead(rt, &r.dead_total);
        r.hubs_in = topSymbols(rt, true, 10);
        r.hubs_out = topSymbols(rt, false, 10);
        r.god_files = computeGodFiles(rt, &r.god_total);
        r.big_files = computeBigFiles(rt);
        r.dups = computeDups(rt, &r.dup_total);
        r.no_test_components = computeNoTestComponents(rt);
        return r;
    }

    pub fn total(self: *const Report) u32 {
        return @as(u32, @intCast(self.cycles.len)) + self.dead_total + @as(u32, @intCast(self.dups.len)) +
            @as(u32, @intCast(self.god_files.len)) + @as(u32, @intCast(self.no_test_components.len)) +
            @as(u32, @intCast(self.hubs_in.len + self.hubs_out.len));
    }
};

/// The single entrypoint-name list shared by dead-export detection in
/// findings, `urig dead` and the HTTP API. Never duplicate this list.
pub fn isEntrypointName(name: []const u8) bool {
    const entries = [_][]const u8{ "main", "_start", "WinMain", "wWinMain", "init", "deinit", "constructor", "destructor", "new", "create", "build" };
    std.debug.assert(entries.len == 11); // the wider list, single copy
    for (entries) |e| {
        if (std.mem.eql(u8, name, e)) return true;
    }
    return false;
}

/// Shared dead-export predicate: an exported, non-test, file-root function
/// that no other symbol calls. Container members and const/type symbols are
/// not dead exports (members are API surface by construction). Two flags
/// make a function non-dead beyond callers: `is_test` and `entrypoint`
/// (module entrypoints like an ESM default export are consumed outside the
/// graph, so they are API even with zero in-graph callers).
/// Note: the structural extractor sets `is_test` from the file PATH, so a
/// `type_def` may carry the flag; the kind check already excludes it, which
/// is exactly why no is_test/kind coupling may be asserted here.
pub fn isDeadExport(rt: *const query.Runtime, idx: u32) bool {
    if (idx >= rt.g.symbols.len) return false;
    const s = rt.g.symbols[idx];
    std.debug.assert(s.parent == graph.no_parent or s.parent < idx); // containers precede members
    if (s.kind != @backingInt(graph.Kind.fn_def)) return false;
    if (s.flags & graph.SymbolFlags.exported == 0) return false;
    if (s.flags & graph.SymbolFlags.is_test != 0) return false;
    if (s.flags & graph.SymbolFlags.entrypoint != 0) return false;
    if (s.parent != graph.no_parent) return false;
    if (isEntrypointName(rt.g.str(s.name))) return false;
    return rt.callersOf(idx).len == 0;
}

fn isGenericName(name: []const u8) bool {
    const generic = [_][]const u8{
        "init",  "deinit", "new",   "get",      "set",    "run",     "free",
        "close", "open",   "read",  "write",    "update", "process", "handle",
        "build", "test",   "setup", "teardown", "create", "start",   "stop",
        "help",  "usage",  "main",  "default",  "parse",  "format",  "render",
        "reset", "clear",  "add",   "remove",   "find",   "list",    "load",
    };
    for (generic) |g| {
        if (std.mem.eql(u8, name, g)) return true;
    }
    return false;
}

fn computeDead(rt: *const query.Runtime, total: *u32) []const u32 {
    var out: std.ArrayList(u32) = .empty;
    const alloc = rt.alloc;
    for (rt.g.symbols, 0..) |_, idx| {
        if (!isDeadExport(rt, @intCast(idx))) continue;
        total.* += 1;
        if (out.items.len < max_report) out.append(alloc, @intCast(idx)) catch break;
    }
    return out.items;
}

fn topSymbols(rt: *const query.Runtime, incoming: bool, k: usize) []const u32 {
    const n = rt.g.symbols.len;
    if (n == 0) return &.{};
    const done = rt.alloc.alloc(bool, n) catch return &.{};
    @memset(done, false);
    var out: std.ArrayList(u32) = .empty;
    var rounds: usize = 0;
    while (out.items.len < k and rounds < k) : (rounds += 1) {
        var best_idx: u32 = 0;
        var best_score: usize = 0;
        var found = false;
        for (0..n) |i| {
            if (done[i]) continue;
            const score = if (incoming) rt.callersOf(@intCast(i)).len else rt.calleesOf(@intCast(i)).len;
            if (score > best_score) {
                best_score = score;
                best_idx = @intCast(i);
                found = true;
            }
        }
        if (!found) break;
        done[best_idx] = true;
        out.append(rt.alloc, best_idx) catch break;
    }
    return out.items;
}

fn computeGodFiles(rt: *const query.Runtime, total: *u32) []const u32 {
    const n = rt.g.files.len;
    if (n == 0) return &.{};
    const done = rt.alloc.alloc(bool, n) catch return &.{};
    @memset(done, false);
    var out: std.ArrayList(u32) = .empty;
    // threshold: absolute floor of 40 symbols, or 3x the average when higher
    var sum: u64 = 0;
    for (rt.g.files) |f| sum += f.sym_count;
    const avg = if (n > 0) sum / n else 0;
    const threshold = @max(@as(u64, 40), avg * 3);
    while (out.items.len < 10) {
        var best_idx: u32 = 0;
        var best: u32 = 0;
        var found = false;
        for (0..n) |i| {
            if (done[i]) continue;
            const sc = rt.g.files[i].sym_count;
            if (sc > best) {
                best = sc;
                best_idx = @intCast(i);
                found = true;
            }
        }
        if (!found or best < threshold) break;
        done[best_idx] = true;
        out.append(rt.alloc, best_idx) catch break;
        total.* += 1;
    }
    return out.items;
}

fn computeBigFiles(rt: *const query.Runtime) []const u32 {
    const n = rt.g.files.len;
    if (n == 0) return &.{};
    const done = rt.alloc.alloc(bool, n) catch return &.{};
    @memset(done, false);
    var out: std.ArrayList(u32) = .empty;
    while (out.items.len < 5) {
        var best_idx: u32 = 0;
        var best: u32 = 0;
        var found = false;
        for (0..n) |i| {
            if (done[i]) continue;
            const sc = rt.g.files[i].lines;
            if (sc > best) {
                best = sc;
                best_idx = @intCast(i);
                found = true;
            }
        }
        if (!found or best < 2000) break;
        done[best_idx] = true;
        out.append(rt.alloc, best_idx) catch break;
    }
    return out.items;
}

const DupState = struct { first_file: u32, occ: u32 };

fn computeDups(rt: *const query.Runtime, total: *u32) []const Dup {
    var map = std.StringHashMap(DupState).init(rt.alloc);
    for (rt.g.symbols) |s| {
        const name = rt.g.str(s.name);
        if (name.len < 4) continue;
        if (isGenericName(name)) continue;
        if (s.flags & graph.SymbolFlags.is_test != 0) continue;
        // Import aliases (`const beta = @import(...)`) carry the module's
        // name into every importing file: the same import, not a dup smell.
        if (s.kind == @backingInt(graph.Kind.module_def)) continue;
        if (map.getEntry(name)) |e| {
            const before = e.value_ptr.occ;
            e.value_ptr.occ += 1;
            if (before == 1) total.* += 1;
        } else {
            map.put(name, .{ .first_file = s.file, .occ = 1 }) catch return &.{};
        }
    }
    // Collect all, sort by name then first file, truncate: deterministic
    // output independent of hash iteration order (required by goldens).
    var all: std.ArrayList(Dup) = .empty;
    var it = map.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.occ < 2) continue;
        // find a second file different from the first
        var other: u32 = e.value_ptr.first_file;
        for (rt.g.symbols) |s| {
            if (s.file != e.value_ptr.first_file and std.mem.eql(u8, rt.g.str(s.name), e.key_ptr.*)) {
                other = s.file;
                break;
            }
        }
        all.append(rt.alloc, .{
            .name = e.key_ptr.*,
            .first_file = e.value_ptr.first_file,
            .other_file = other,
            .occurrences = e.value_ptr.occ,
        }) catch break;
    }
    sortDups(all.items);
    return all.items[0..@min(all.items.len, max_report)];
}

/// In-place sort by name, then first_file: total order over (name, file).
fn sortDups(items: []Dup) void {
    sort.heapSort(Dup, items, lessDupByNameThenFile);
}

fn lessDupByNameThenFile(a: Dup, b: Dup) bool {
    const name_order = std.mem.order(u8, a.name, b.name);
    if (name_order != .eq) return name_order == .lt;
    if (a.first_file != b.first_file) return a.first_file < b.first_file;
    return a.other_file < b.other_file;
}

fn computeNoTestComponents(rt: *const query.Runtime) []const []const u8 {
    const CompState = struct { files: u32 = 0, tests: u32 = 0 };
    var map = std.StringHashMap(CompState).init(rt.alloc);
    for (rt.g.files, 0..) |f, fi| {
        const comp = query.componentOf(rt.g.str(f.path));
        if (comp.len == 0) continue;
        const gop = map.getOrPut(comp) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.files += 1;
        // any symbol flagged test, or a test-like path, marks the component
        for (rt.g.symbols[f.sym_start .. f.sym_start + f.sym_count]) |s| {
            if (s.flags & graph.SymbolFlags.is_test != 0) {
                gop.value_ptr.tests += 1;
                break;
            }
        }
        _ = fi;
    }
    var out: std.ArrayList([]const u8) = .empty;
    var it = map.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.tests == 0 and e.value_ptr.files >= 3) {
            out.append(rt.alloc, e.key_ptr.*) catch break;
        }
    }
    sortStrings(out.items);
    return out.items[0..@min(out.items.len, max_report)];
}

/// In-place byte-order sort of component names: deterministic truncation.
fn sortStrings(items: [][]const u8) void {
    sort.heapSort([]const u8, items, sort.lessString);
}

test "sortDups orders by name then first file" {
    var dups = [_]Dup{
        .{ .name = "helper", .first_file = 2, .other_file = 1, .occurrences = 2 },
        .{ .name = "alpha", .first_file = 3, .other_file = 0, .occurrences = 5 },
        .{ .name = "helper", .first_file = 0, .other_file = 9, .occurrences = 2 },
    };
    sortDups(&dups);
    try std.testing.expectEqualStrings("alpha", dups[0].name);
    try std.testing.expectEqual(@as(u32, 0), dups[1].first_file);
    try std.testing.expectEqual(@as(u32, 2), dups[2].first_file);
}

test "sortStrings byte-orders component names" {
    var names = [_][]const u8{ "src", "lib", "apps", "src" };
    sortStrings(&names);
    try std.testing.expectEqualStrings("apps", names[0]);
    try std.testing.expectEqualStrings("lib", names[1]);
    try std.testing.expectEqualStrings("src", names[2]);
    try std.testing.expectEqualStrings("src", names[3]);
}

test "isDeadExport applies every clause of the dead rule" {
    // Builder pre-reserves the full 16 MiB string table plus query CSR
    // arrays: 64 MiB keeps the mini graph comfortably inside the arena.
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try builder.Builder.init(&arena);
    const f = try b.addFile("src/a.zig", 1, 40, 400);
    // 1. exported root fn, no callers: dead
    const orphan = try b.addSymbol(.{ .name = try b.intern("orphan"), .file = f, .line = 1, .kind = 0, .flags = graph.SymbolFlags.exported });
    // 2. exported root fn with a caller: alive
    const helper = try b.addSymbol(.{ .name = try b.intern("helper"), .file = f, .line = 2, .kind = 0, .flags = graph.SymbolFlags.exported });
    // 3. unexported root fn, no callers: not a dead export
    _ = try b.addSymbol(.{ .name = try b.intern("privateFn"), .file = f, .line = 3, .kind = 0, .flags = 0 });
    // 4. exported test fn: alive by definition
    _ = try b.addSymbol(.{ .name = try b.intern("testThing"), .file = f, .line = 4, .kind = 0, .flags = graph.SymbolFlags.exported | graph.SymbolFlags.is_test });
    // 5. exported entrypoint name: not reported
    _ = try b.addSymbol(.{ .name = try b.intern("main"), .file = f, .line = 5, .kind = 0, .flags = graph.SymbolFlags.exported });
    // 6. exported container member fn: scope member, not dead
    const container = try b.addSymbol(.{ .name = try b.intern("Point"), .file = f, .line = 6, .kind = 1, .flags = graph.SymbolFlags.exported | graph.SymbolFlags.container });
    const member = try b.addSymbol(.{ .name = try b.intern("init"), .file = f, .line = 7, .parent = container, .kind = 0, .flags = graph.SymbolFlags.exported });
    // an exported container member nobody calls: still not a dead export
    const uncalled_member = try b.addSymbol(.{ .name = try b.intern("move"), .file = f, .line = 8, .parent = container, .kind = 0, .flags = graph.SymbolFlags.exported });
    // 7. exported container type_def: never dead
    _ = try b.addSymbol(.{ .name = try b.intern("Shape"), .file = f, .line = 9, .kind = 1, .flags = graph.SymbolFlags.exported | graph.SymbolFlags.container });
    // caller of helper: exported fn with a caller of its own (orphan has none)
    const caller = try b.addSymbol(.{ .name = try b.intern("caller"), .file = f, .line = 10, .kind = 0, .flags = graph.SymbolFlags.exported });
    try b.addEdge(caller, helper);
    try b.addEdge(caller, member);

    const rt = try query.Runtime.init(&arena, b.view());
    try std.testing.expect(isDeadExport(&rt, orphan));
    try std.testing.expect(!isDeadExport(&rt, helper)); // has caller
    try std.testing.expect(!isDeadExport(&rt, 2)); // unexported
    try std.testing.expect(!isDeadExport(&rt, 3)); // test
    try std.testing.expect(!isDeadExport(&rt, 4)); // entrypoint name
    try std.testing.expect(!isDeadExport(&rt, member)); // container member, called
    try std.testing.expect(!isDeadExport(&rt, uncalled_member)); // container member, uncalled
    try std.testing.expect(!isDeadExport(&rt, container)); // type_def
    try std.testing.expect(isDeadExport(&rt, caller)); // exported, no callers
    try std.testing.expect(!isDeadExport(&rt, 999)); // out of range
    try std.testing.expect(isEntrypointName("main"));
    try std.testing.expect(isEntrypointName("build"));
    try std.testing.expect(!isEntrypointName("orphan"));
}

test "isDeadExport excludes module entrypoints flagged by the extractor" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try builder.Builder.init(&arena);
    const f = try b.addFile("pi-extension/index.js", 11, 30, 300);
    const e = try b.addSymbol(.{
        .name = try b.intern("urigExtension"),
        .file = f,
        .line = 98,
        .kind = @backingInt(graph.Kind.fn_def),
        .flags = graph.SymbolFlags.exported | graph.SymbolFlags.entrypoint,
    });
    // the same shape without the flag would be dead
    _ = try b.addSymbol(.{
        .name = try b.intern("plainExport"),
        .file = f,
        .line = 100,
        .kind = @backingInt(graph.Kind.fn_def),
        .flags = graph.SymbolFlags.exported,
    });
    const rt = try query.Runtime.init(&arena, b.view());
    try std.testing.expectEqual(@as(usize, 0), rt.callersOf(e).len);
    try std.testing.expect(!isDeadExport(&rt, e));
    try std.testing.expect(isDeadExport(&rt, 1));
}

test "dead computation tolerates a type_def carrying the is_test flag" {
    // isTestLike flags symbols by PATH, so `p/src/latest.ts` gives a
    // type_def the is_test bit; the dead computation must not assert.
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try builder.Builder.init(&arena);
    const f = try b.addFile("p/src/latest.ts", 2, 5, 50);
    _ = try b.addSymbol(.{ .name = try b.intern("Widget"), .file = f, .line = 1, .kind = @backingInt(graph.Kind.type_def), .flags = graph.SymbolFlags.exported | graph.SymbolFlags.is_test });
    const rt = try query.Runtime.init(&arena, b.view());
    var total: u32 = 0;
    const dead = computeDead(&rt, &total);
    try std.testing.expectEqual(@as(u32, 0), total);
    try std.testing.expectEqual(@as(usize, 0), dead.len);
    try std.testing.expect(!isDeadExport(&rt, 0));
}
