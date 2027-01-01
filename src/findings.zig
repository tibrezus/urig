//! Design-problem detectors — the "see problems in the design" layer.
//! Every detector is bounded and returns at most `max_report` rows.
//! Findings are cheap structural signals for humans and agents, not proofs.

const std = @import("std");
const graph = @import("graph.zig");
const query = @import("query.zig");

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

fn isEntrypointName(name: []const u8) bool {
    const entries = [_][]const u8{ "main", "_start", "WinMain", "wWinMain", "init", "deinit", "constructor", "destructor", "new", "create", "build" };
    for (entries) |e| {
        if (std.mem.eql(u8, name, e)) return true;
    }
    return false;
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
    for (rt.g.symbols, 0..) |s, idx| {
        if (rt.callersOf(@intCast(idx)).len > 0) continue;
        if (s.flags & graph.SymbolFlags.is_test != 0) continue;
        if (isEntrypointName(rt.g.str(s.name))) continue;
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
        if (map.getEntry(name)) |e| {
            const before = e.value_ptr.occ;
            e.value_ptr.occ += 1;
            if (before == 1) total.* += 1;
        } else {
            map.put(name, .{ .first_file = s.file, .occ = 1 }) catch return &.{};
        }
    }
    var out: std.ArrayList(Dup) = .empty;
    var it = map.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.occ < 2) continue;
        if (out.items.len >= max_report) break;
        // find a second file different from the first
        var other: u32 = e.value_ptr.first_file;
        for (rt.g.symbols) |s| {
            if (s.file != e.value_ptr.first_file and std.mem.eql(u8, rt.g.str(s.name), e.key_ptr.*)) {
                other = s.file;
                break;
            }
        }
        out.append(rt.alloc, .{
            .name = e.key_ptr.*,
            .first_file = e.value_ptr.first_file,
            .other_file = other,
            .occurrences = e.value_ptr.occ,
        }) catch break;
    }
    return out.items;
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
            if (out.items.len >= max_report) break;
            out.append(rt.alloc, e.key_ptr.*) catch break;
        }
    }
    return out.items;
}
