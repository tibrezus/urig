//! Query engine over a loaded Graph. All indices are built once in the
//! fixed arena; every query is iterative and bounded.

const std = @import("std");
const graph = @import("graph.zig");
const memory = @import("memory.zig");
const lang = @import("lang.zig");
const builder = @import("builder.zig");

pub const max_search_results: usize = 500;
pub const max_impact: usize = 256;
pub const max_trace_depth: usize = 32;

pub fn componentOf(path: []const u8) []const u8 {
    // component = two leading segments for src/ and packages/, else one
    var it = std.mem.splitScalar(u8, path, '/');
    const first = it.next() orelse return "";
    const second = it.next() orelse return first;
    if (std.mem.eql(u8, first, "src") or std.mem.eql(u8, first, "packages") or
        std.mem.eql(u8, first, "lib") or std.mem.eql(u8, first, "apps") or
        std.mem.eql(u8, first, "internal") or std.mem.eql(u8, first, "pkg"))
    {
        if (it.next() != null) {
            // slice covering first + '/' + second
            const end = first.len + 1 + second.len;
            return path[0..end];
        }
    }
    return first;
}

pub const Runtime = struct {
    arena: *memory.FixedArena,
    alloc: std.mem.Allocator,
    g: graph.Graph,
    out_off: []const u32 = &.{},
    out_adj: []const u32 = &.{},
    in_off: []const u32 = &.{},
    in_adj: []const u32 = &.{},
    import_off: []const u32 = &.{},
    import_adj: []const u32 = &.{},

    pub fn init(arena: *memory.FixedArena, g: graph.Graph) !Runtime {
        var rt: Runtime = .{ .arena = arena, .alloc = arena.allocator(), .g = g };
        try rt.buildCallCsr();
        try rt.buildImportCsr();
        return rt;
    }

    fn buildCallCsr(self: *Runtime) !void {
        const ns = self.g.symbols.len;
        const ne = self.g.edges.len;
        const o_off = try self.alloc.alloc(u32, ns + 1);
        const i_off = try self.alloc.alloc(u32, ns + 1);
        const o_adj = try self.alloc.alloc(u32, ne);
        const i_adj = try self.alloc.alloc(u32, ne);
        @memset(o_off, 0);
        @memset(i_off, 0);
        for (self.g.edges) |e| {
            o_off[e.caller + 1] += 1;
            i_off[e.callee + 1] += 1;
        }
        for (1..ns + 1) |k| {
            o_off[k] += o_off[k - 1];
            i_off[k] += i_off[k - 1];
        }
        const o_cur = try self.alloc.alloc(u32, ns + 1);
        const i_cur = try self.alloc.alloc(u32, ns + 1);
        @memcpy(o_cur, o_off);
        @memcpy(i_cur, i_off);
        for (self.g.edges) |e| {
            o_adj[o_cur[e.caller]] = e.callee;
            o_cur[e.caller] += 1;
            i_adj[i_cur[e.callee]] = e.caller;
            i_cur[e.callee] += 1;
        }
        self.out_off = o_off;
        self.out_adj = o_adj;
        self.in_off = i_off;
        self.in_adj = i_adj;
    }

    fn buildImportCsr(self: *Runtime) !void {
        const nf = self.g.files.len;
        const ni = self.g.imports.len;
        const off = try self.alloc.alloc(u32, nf + 1);
        const adj = try self.alloc.alloc(u32, ni);
        @memset(off, 0);
        for (self.g.imports) |im| off[im.from_file + 1] += 1;
        for (1..nf + 1) |k| off[k] += off[k - 1];
        const cur = try self.alloc.alloc(u32, nf + 1);
        @memcpy(cur, off);
        for (self.g.imports) |im| {
            adj[cur[im.from_file]] = im.to_file;
            cur[im.from_file] += 1;
        }
        self.import_off = off;
        self.import_adj = adj;
    }

    pub fn callersOf(self: *const Runtime, sym: u32) []const u32 {
        if (sym >= self.g.symbols.len) return &.{};
        return self.in_adj[self.in_off[sym]..self.in_off[sym + 1]];
    }

    pub fn calleesOf(self: *const Runtime, sym: u32) []const u32 {
        if (sym >= self.g.symbols.len) return &.{};
        return self.out_adj[self.out_off[sym]..self.out_off[sym + 1]];
    }

    pub fn importsOf(self: *const Runtime, file: u32) []const u32 {
        if (file >= self.g.files.len) return &.{};
        return self.import_adj[self.import_off[file]..self.import_off[file + 1]];
    }

    /// Exact name first, then case-insensitive substring (first match).
    pub fn findSymbol(self: *const Runtime, needle_in: []const u8) ?u32 {
        if (needle_in.len == 0) return null;
        // "file.symbol" / "module.symbol" convenience: try the last segment
        var needle = needle_in;
        if (std.mem.lastIndexOfScalar(u8, needle_in, '.')) |dot| {
            if (dot + 1 < needle_in.len) needle = needle_in[dot + 1 ..];
        }
        var exact: ?u32 = null;
        var ci: ?u32 = null;
        for (self.g.symbols, 0..) |s, idx| {
            const name = self.g.str(s.name);
            if (std.mem.eql(u8, name, needle)) {
                exact = @intCast(idx);
                break;
            }
            if (ci == null and containsIgnoreCase(name, needle)) ci = @intCast(idx);
        }
        return exact orelse ci;
    }

    /// All symbols matching `pattern`: '*' is a wildcard, otherwise
    /// case-insensitive substring. Capped and deterministic (by name then file).
    /// A limit of 0 yields zero rows.
    pub fn search(self: *const Runtime, pattern: []const u8, limit: usize) []const u32 {
        const cap = @min(limit, max_search_results);
        if (cap == 0) return &.{};
        var res: std.ArrayList(u32) = .empty;
        res.ensureTotalCapacity(self.alloc, cap) catch {};
        if (pattern.len == 0) return res.items;
        const has_star = std.mem.indexOfScalar(u8, pattern, '*') != null;
        for (self.g.symbols, 0..) |s, idx| {
            if (res.items.len >= cap) break; // cap checked before append
            const name = self.g.str(s.name);
            if (!matchesPattern(pattern, name, has_star)) continue;
            res.append(self.alloc, @intCast(idx)) catch break;
        }
        std.debug.assert(res.items.len <= cap);
        return res.items;
    }

    /// True total of matches, uncapped: the honest `total` behind
    /// `truncated` in the JSON surface.
    pub fn searchTotal(self: *const Runtime, pattern: []const u8) usize {
        if (pattern.len == 0) return 0;
        const has_star = std.mem.indexOfScalar(u8, pattern, '*') != null;
        var n: usize = 0;
        for (self.g.symbols) |s| {
            if (matchesPattern(pattern, self.g.str(s.name), has_star)) n += 1;
        }
        return n;
    }

    /// Impact result plus whether the traversal hit its cap: with the cap
    /// reached, `refs` is a prefix of the true set and `capped` says so.
    pub const Impact = struct { refs: []const u32, capped: bool = false };

    /// Reverse reachability (what is affected by changing `sym`), BFS over
    /// callers. Excludes the seed. Capped at max_impact.
    pub fn impact(self: *const Runtime, seed: u32) Impact {
        if (seed >= self.g.symbols.len) return .{ .refs = &.{} };
        const n = self.g.symbols.len;
        const visited = self.alloc.alloc(bool, n) catch return .{ .refs = &.{} };
        @memset(visited, false);
        var queue: std.ArrayList(u32) = .empty;
        defer queue.deinit(self.alloc);
        var out: std.ArrayList(u32) = .empty;
        queue.append(self.alloc, seed) catch return .{ .refs = &.{} };
        visited[seed] = true;
        var qi: usize = 0;
        while (qi < queue.items.len) : (qi += 1) {
            const cur = queue.items[qi];
            for (self.callersOf(cur)) |c| {
                if (visited[c]) continue;
                visited[c] = true;
                out.append(self.alloc, c) catch break;
                queue.append(self.alloc, c) catch break;
                if (out.items.len >= max_impact) return .{ .refs = out.items, .capped = true };
            }
        }
        return .{ .refs = out.items, .capped = out.items.len >= max_impact };
    }

    /// Shortest call path a -> b (BFS over callees). Returns the path
    /// including both ends, capped at max_trace_depth hops, else empty.
    pub fn trace(self: *const Runtime, a: u32, b: u32) []const u32 {
        const n = self.g.symbols.len;
        if (a >= n or b >= n) return &.{};
        if (a == b) {
            const one = self.alloc.alloc(u32, 1) catch return &.{};
            one[0] = a;
            return one;
        }
        const parent = self.alloc.alloc(u32, n) catch return &.{};
        @memset(parent, std.math.maxInt(u32));
        var queue: std.ArrayList(u32) = .empty;
        queue.append(self.alloc, a) catch return &.{};
        parent[a] = a;
        var qi: usize = 0;
        var found = false;
        while (qi < queue.items.len and !found) : (qi += 1) {
            const cur = queue.items[qi];
            for (self.calleesOf(cur)) |c| {
                if (parent[c] != std.math.maxInt(u32)) continue;
                parent[c] = cur;
                if (c == b) {
                    found = true;
                    break;
                }
                queue.append(self.alloc, c) catch break;
            }
        }
        if (!found) return &.{};
        // reconstruct, bounded
        var rev: [max_trace_depth + 2]u32 = undefined;
        var len: usize = 0;
        var cur = b;
        while (true) {
            if (len >= rev.len) return &.{};
            rev[len] = cur;
            len += 1;
            if (cur == a) break;
            cur = parent[cur];
            if (cur == std.math.maxInt(u32)) return &.{};
        }
        const path = self.alloc.alloc(u32, len) catch return &.{};
        for (0..len) |k| path[k] = rev[len - 1 - k];
        return path;
    }

    /// Import cycles over the file graph. Iterative DFS, capped at 16 cycles.
    pub fn cycles(self: *const Runtime) [][]const u32 {
        var result: std.ArrayList([]const u32) = .empty;
        const n = self.g.files.len;
        if (n == 0) return result.items;
        const color = self.alloc.alloc(u8, n) catch return result.items;
        @memset(color, 0);
        const stack_nodes = self.alloc.alloc(u32, n) catch return result.items;
        const stack_next = self.alloc.alloc(u32, n) catch return result.items;

        for (0..n) |start_usize| {
            const start: u32 = @intCast(start_usize);
            if (color[start] != 0) continue;
            var sp: usize = 0;
            stack_nodes[0] = start;
            stack_next[0] = self.import_off[start];
            color[start] = 1;
            while (sp < n and result.items.len < 16) {
                const u = stack_nodes[sp];
                const next_i = stack_next[sp];
                if (next_i >= self.import_off[u + 1]) {
                    color[u] = 2;
                    if (sp == 0) break;
                    sp -= 1;
                    continue;
                }
                stack_next[sp] = next_i + 1;
                const v = self.import_adj[next_i];
                if (color[v] == 0) {
                    if (sp + 1 >= n) {
                        color[v] = 2;
                        continue;
                    }
                    sp += 1;
                    stack_nodes[sp] = v;
                    stack_next[sp] = self.import_off[v];
                    color[v] = 1;
                } else if (color[v] == 1) {
                    // v is on the stack: cycle = stack[v..=sp]
                    var from_idx: usize = 0;
                    while (from_idx <= sp and stack_nodes[from_idx] != v) from_idx += 1;
                    if (from_idx <= sp) {
                        const len = sp - from_idx + 1;
                        const cyc = self.alloc.alloc(u32, len) catch continue;
                        for (0..len) |k| cyc[k] = stack_nodes[from_idx + k];
                        result.append(self.alloc, cyc) catch break;
                    }
                }
            }
        }
        return result.items;
    }

    /// Transitive import closure count for a file (bounded), for impact of
    /// file-level changes.
    pub fn fileImpactCount(self: *const Runtime, file: u32) u32 {
        const n = self.g.files.len;
        if (file >= n) return 0;
        const seen = self.alloc.alloc(bool, n) catch return 0;
        @memset(seen, false);
        var stack: std.ArrayList(u32) = .empty;
        stack.append(self.alloc, file) catch return 0;
        seen[file] = true;
        var count: u32 = 0;
        // reverse import edges: who imports this file. Linear scan fallback
        // is O(files) per level — fine for bounded use (called only by brief).
        var changed = true;
        while (changed and count < 4096) {
            changed = false;
            var k: usize = 0;
            while (k < stack.items.len and count < 4096) : (k += 1) {
                const target_file = stack.items[k];
                for (self.g.imports) |im| {
                    if (im.to_file == target_file and !seen[im.from_file]) {
                        seen[im.from_file] = true;
                        stack.append(self.alloc, im.from_file) catch {};
                        count += 1;
                        changed = true;
                    }
                }
            }
        }
        return count;
    }
};

fn matchesPattern(pattern: []const u8, name: []const u8, has_star: bool) bool {
    return if (has_star) globMatch(pattern, name) else containsIgnoreCase(name, pattern);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn globMatch(pattern: []const u8, text: []const u8) bool {
    // '*' wildcard only; anchored full match, iterative, bounded.
    const star = std.mem.indexOfScalar(u8, pattern, '*');
    if (star == null) return std.ascii.eqlIgnoreCase(pattern, text);
    const pre = pattern[0..star.?];
    const post = pattern[star.? + 1 ..];
    if (pre.len + post.len > text.len) return false;
    if (!std.ascii.eqlIgnoreCase(text[0..pre.len], pre)) return false;
    return std.ascii.eqlIgnoreCase(text[text.len - post.len ..], post);
}

test "componentOf derives stable component names" {
    try std.testing.expectEqualStrings("src/core", componentOf("src/core/quant.zig"));
    try std.testing.expectEqualStrings("packages/urig", componentOf("packages/urig/src/a.zig"));
    try std.testing.expectEqualStrings("scripts", componentOf("scripts/gen.sh"));
    try std.testing.expectEqualStrings("README.md", componentOf("README.md"));
}

test "searchTotal counts past the cap and search honours a zero limit" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = builder.Builder.init(&arena) catch return error.SkipZigTest;
    const f = try b.addFile("gen.zig", 1, 10, 100);
    for (0..600) |k| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "dup{d:0>4}", .{k});
        _ = try b.addSymbol(.{ .name = try b.intern(name), .file = f, .line = @intCast(k + 1), .kind = 0, .flags = 0 });
    }
    const rt = try Runtime.init(&arena, b.view());
    try std.testing.expectEqual(@as(usize, 600), rt.searchTotal("dup*"));
    try std.testing.expectEqual(@as(usize, max_search_results), rt.search("dup*", max_search_results).len);
    try std.testing.expectEqual(@as(usize, 0), rt.search("dup*", 0).len); // no stray row
    try std.testing.expectEqual(@as(usize, 7), rt.search("dup*", 7).len);
}

test "impact reports when the traversal hit its cap" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = builder.Builder.init(&arena) catch return error.SkipZigTest;
    const f = try b.addFile("chain.zig", 1, 10, 100);
    // seed <- caller0 <- caller1 <- ... : max_impact + 5 dependents
    const depth = max_impact + 5;
    const seed = try b.addSymbol(.{ .name = try b.intern("seed"), .file = f, .line = 1, .kind = 0, .flags = 0 });
    var prev = seed;
    for (0..depth) |k| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "caller{d}", .{k});
        const c = try b.addSymbol(.{ .name = try b.intern(name), .file = f, .line = @intCast(k + 2), .kind = 0, .flags = 0 });
        try b.addEdge(c, prev);
        prev = c;
    }
    const rt = try Runtime.init(&arena, b.view());
    const hit = rt.impact(seed);
    try std.testing.expect(hit.capped);
    try std.testing.expectEqual(@as(usize, max_impact), hit.refs.len);
    // a leaf symbol (no callers): empty result, never capped
    const near = try b.addSymbol(.{ .name = try b.intern("near"), .file = f, .line = 999, .kind = 0, .flags = 0 });
    const rt2 = try Runtime.init(&arena, b.view());
    const small = rt2.impact(near);
    try std.testing.expect(!small.capped);
    try std.testing.expectEqual(@as(usize, 0), small.refs.len);
}

test "glob and case-insensitive search helpers" {
    try std.testing.expect(globMatch("run*", "runChain"));
    try std.testing.expect(globMatch("*Chain", "runChain"));
    try std.testing.expect(!globMatch("run*", "attemptMember"));
    try std.testing.expect(containsIgnoreCase("runChain", "chain"));
}
