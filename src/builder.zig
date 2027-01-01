//! Graph builder: appends records into arena-backed lists with interning.
//! All caps are fixed constants — a bounded design is a TigerStyle rule:
//! exceeding a cap is a loud error, never silent growth.

const std = @import("std");
const graph = @import("graph.zig");
const memory = @import("memory.zig");

pub const max_string_bytes: usize = 16 * 1024 * 1024;
pub const max_files: u32 = 200_000;
pub const max_symbols: u32 = 2_000_000;
pub const max_edges: u32 = 4_000_000;
pub const max_imports: u32 = 200_000;
pub const max_meta: u32 = 256;

pub const BuildError = error{
    LimitExceeded,
    OutOfMemory,
};

pub const Builder = struct {
    arena: *memory.FixedArena,
    alloc: std.mem.Allocator,

    strings: std.ArrayList(u8) = .empty,
    intern_map: std.StringHashMap(graph.Str),
    files: std.ArrayList(graph.FileRec) = .empty,
    symbols: std.ArrayList(graph.SymbolRec) = .empty,
    edges: std.ArrayList(graph.EdgeRec) = .empty,
    imports: std.ArrayList(graph.ImportRec) = .empty,
    meta: std.ArrayList(graph.MetaRec) = .empty,
    edge_set: std.AutoHashMap(u64, void),

    pub fn init(arena: *memory.FixedArena) BuildError!Builder {
        const alloc = arena.allocator();
        var b: Builder = .{
            .arena = arena,
            .alloc = alloc,
            .intern_map = std.StringHashMap(graph.Str).init(alloc),
            .edge_set = std.AutoHashMap(u64, void).init(alloc),
        };
        // Pre-reserve the string table so interned key slices never move: the
        // map keys point into `strings` and must stay valid across appends.
        b.strings.ensureTotalCapacity(alloc, max_string_bytes) catch return error.OutOfMemory;
        return b;
    }

    pub fn intern(self: *Builder, s: []const u8) BuildError!graph.Str {
        if (s.len == 0) return graph.Str.empty;
        if (self.intern_map.get(s)) |st| return st;
        if (self.strings.items.len + s.len > max_string_bytes) return error.LimitExceeded;
        const off = self.strings.items.len;
        self.strings.appendSlice(self.alloc, s) catch return error.OutOfMemory;
        const st: graph.Str = .{ .off = @intCast(off), .len = @intCast(s.len) };
        // Key slice points into the pre-reserved buffer (append above cannot
        // have reallocated it because capacity was reserved at init).
        self.intern_map.put(self.strings.items[off .. off + s.len], st) catch return error.OutOfMemory;
        return st;
    }

    pub fn slice(self: *const Builder, st: graph.Str) []const u8 {
        if (st.off >= self.strings.items.len) return "";
        const end = @min(self.strings.items.len, st.off + st.len);
        return self.strings.items[st.off..end];
    }

    pub fn addFile(self: *Builder, path: []const u8, lang_id: u8, lines: u32, bytes: u32) BuildError!u32 {
        if (self.files.items.len >= max_files) return error.LimitExceeded;
        const rec: graph.FileRec = .{
            .path = try self.intern(path),
            .lines = lines,
            .bytes = bytes,
            .lang = lang_id,
        };
        const idx: u32 = @intCast(self.files.items.len);
        self.files.append(self.alloc, rec) catch return error.OutOfMemory;
        return idx;
    }

    pub fn addSymbol(self: *Builder, rec: graph.SymbolRec) BuildError!u32 {
        if (self.symbols.items.len >= max_symbols) return error.LimitExceeded;
        const idx: u32 = @intCast(self.symbols.items.len);
        self.symbols.append(self.alloc, rec) catch return error.OutOfMemory;
        return idx;
    }

    pub fn addEdge(self: *Builder, caller: u32, callee: u32) BuildError!void {
        if (caller == callee) return;
        const key: u64 = (@as(u64, caller) << 32) | @as(u64, callee);
        if (self.edge_set.contains(key)) return;
        if (self.edges.items.len >= max_edges) return error.LimitExceeded;
        self.edge_set.put(key, {}) catch return error.OutOfMemory;
        self.edges.append(self.alloc, .{ .caller = caller, .callee = callee }) catch return error.OutOfMemory;
    }

    pub fn addImport(self: *Builder, from_file: u32, to_file: u32) BuildError!void {
        if (from_file == to_file) return;
        if (self.imports.items.len >= max_imports) return error.LimitExceeded;
        self.imports.append(self.alloc, .{ .from_file = from_file, .to_file = to_file }) catch return error.OutOfMemory;
    }

    pub fn addMeta(self: *Builder, key: []const u8, val: []const u8) BuildError!void {
        if (self.meta.items.len >= max_meta) return error.LimitExceeded;
        self.meta.append(self.alloc, .{
            .key = try self.intern(key),
            .val = try self.intern(val),
        }) catch return error.OutOfMemory;
    }

    pub fn view(self: *const Builder) graph.Graph {
        return .{
            .strings = self.strings.items,
            .files = self.files.items,
            .symbols = self.symbols.items,
            .edges = self.edges.items,
            .imports = self.imports.items,
            .meta = self.meta.items,
        };
    }
};

test "builder interns strings and dedupes call edges" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try Builder.init(&arena);

    const s1 = try b.intern("hello");
    const s2 = try b.intern("hello");
    try std.testing.expectEqual(s1.off, s2.off);
    try std.testing.expectEqualStrings("hello", b.slice(s1));

    try b.addEdge(1, 2);
    try b.addEdge(1, 2);
    try b.addEdge(1, 1); // self edges dropped
    try std.testing.expectEqual(@as(usize, 1), b.edges.items.len);

    const g = b.view();
    try std.testing.expectEqual(@as(usize, 1), g.edges.len);
}
