//! URIG2 binary format: header + fixed-width sections + string table.
//! Little-endian, 8-byte aligned section starts, designed for mmap zero-copy
//! reads. URIG2 adds `SymbolRec.parent` (container scope, 36-byte records);
//! URIG1 files are rejected at load (graphs are generated, never committed).

const std = @import("std");
const builtin = @import("builtin");
const graph = @import("graph.zig");
const memory = @import("memory.zig");

pub const magic = "URIG2\x00\x00\x00";
pub const version: u32 = 2;
pub const header_size: usize = 128;

comptime {
    if (builtin.cpu.arch.endian() != .little) @compileError("URIG2 is little-endian; big-endian targets unsupported");
}

pub const Header = struct {
    version: u32 = 2,
    flags: u32 = 0,
    n_files: u32 = 0,
    n_symbols: u32 = 0,
    n_edges: u32 = 0,
    n_imports: u32 = 0,
    n_meta: u32 = 0,
    strings_len: u32 = 0,
    off_strings: u64 = 0,
    off_files: u64 = 0,
    off_symbols: u64 = 0,
    off_edges: u64 = 0,
    off_imports: u64 = 0,
    off_meta: u64 = 0,
};

pub const LoadError = error{
    BadMagic,
    UnsupportedVersion,
    Truncated,
    Corrupt,
};

fn alignUp8(x: u64) u64 {
    return (x + 7) & ~@as(u64, 7);
}

fn writeU32(buf: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], v, .little);
}

fn writeU64(buf: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, buf[off..][0..8], v, .little);
}

fn readU32(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

fn readU64(buf: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, buf[off..][0..8], .little);
}

pub fn encodeHeader(h: Header) [header_size]u8 {
    var buf: [header_size]u8 = @splat(0);
    @memcpy(buf[0..8], magic);
    writeU32(&buf, 8, h.version);
    writeU32(&buf, 12, h.flags);
    writeU32(&buf, 16, h.n_files);
    writeU32(&buf, 20, h.n_symbols);
    writeU32(&buf, 24, h.n_edges);
    writeU32(&buf, 28, h.n_imports);
    writeU32(&buf, 32, h.n_meta);
    writeU32(&buf, 36, h.strings_len);
    writeU64(&buf, 40, h.off_strings);
    writeU64(&buf, 48, h.off_files);
    writeU64(&buf, 56, h.off_symbols);
    writeU64(&buf, 64, h.off_edges);
    writeU64(&buf, 72, h.off_imports);
    writeU64(&buf, 80, h.off_meta);
    return buf;
}

pub fn decodeHeader(buf: []const u8) LoadError!Header {
    if (buf.len < header_size) return error.Truncated;
    if (!std.mem.eql(u8, buf[0..8], magic)) return error.BadMagic;
    const v = readU32(buf, 8);
    if (v != version) return error.UnsupportedVersion;
    return .{
        .version = v,
        .flags = readU32(buf, 12),
        .n_files = readU32(buf, 16),
        .n_symbols = readU32(buf, 20),
        .n_edges = readU32(buf, 24),
        .n_imports = readU32(buf, 28),
        .n_meta = readU32(buf, 32),
        .strings_len = readU32(buf, 36),
        .off_strings = readU64(buf, 40),
        .off_files = readU64(buf, 48),
        .off_symbols = readU64(buf, 56),
        .off_edges = readU64(buf, 64),
        .off_imports = readU64(buf, 72),
        .off_meta = readU64(buf, 80),
    };
}

/// Serialize a graph view. All sections are written in one streaming pass.
pub fn write(file: std.Io.File, io: std.Io, g: *const graph.Graph) !void {
    var h: Header = .{
        .version = version,
        .n_files = @intCast(g.files.len),
        .n_symbols = @intCast(g.symbols.len),
        .n_edges = @intCast(g.edges.len),
        .n_imports = @intCast(g.imports.len),
        .n_meta = @intCast(g.meta.len),
        .strings_len = @intCast(g.strings.len),
    };
    var off: u64 = header_size;
    h.off_strings = off;
    off = alignUp8(off + g.strings.len);
    h.off_files = off;
    off = alignUp8(off + g.files.len * @sizeOf(graph.FileRec));
    h.off_symbols = off;
    off = alignUp8(off + g.symbols.len * @sizeOf(graph.SymbolRec));
    h.off_edges = off;
    off = alignUp8(off + g.edges.len * @sizeOf(graph.EdgeRec));
    h.off_imports = off;
    off = alignUp8(off + g.imports.len * @sizeOf(graph.ImportRec));
    h.off_meta = off;
    off = alignUp8(off + g.meta.len * @sizeOf(graph.MetaRec));

    // A 64 KiB writer buffer keeps syscalls coarse; zero heap (stack).
    var wbuf: [64 * 1024]u8 = undefined;
    var w = file.writer(io, &wbuf);

    const header_bytes = encodeHeader(h);
    try w.interface.writeAll(&header_bytes);
    var written: u64 = header_size;

    try writePadded(&w.interface, &written, g.strings);
    try writePadded(&w.interface, &written, std.mem.sliceAsBytes(g.files));
    try writePadded(&w.interface, &written, std.mem.sliceAsBytes(g.symbols));
    try writePadded(&w.interface, &written, std.mem.sliceAsBytes(g.edges));
    try writePadded(&w.interface, &written, std.mem.sliceAsBytes(g.imports));
    try writePadded(&w.interface, &written, std.mem.sliceAsBytes(g.meta));
    try w.interface.flush();
}

fn writePadded(w: *std.Io.Writer, written: *u64, bytes: []const u8) !void {
    try w.writeAll(bytes);
    written.* += bytes.len;
    const aligned = alignUp8(written.*);
    const pad: [8]u8 = @splat(0);
    if (aligned > written.*) {
        try w.writeAll(pad[0..@intCast(aligned - written.*)]);
        written.* = aligned;
    }
}

/// Validate and view a mapped buffer as a Graph (zero copy: slices point
/// into `mapped`). Every section range and string reference is validated.
pub fn view(mapped: []const u8) LoadError!graph.Graph {
    const h = try decodeHeader(mapped);
    const total: u64 = mapped.len;

    const strs = try section(mapped, h.off_strings, h.strings_len);
    const files = try sectionTyped(mapped, h.off_files, h.n_files, @sizeOf(graph.FileRec));
    const symbols = try sectionTyped(mapped, h.off_symbols, h.n_symbols, @sizeOf(graph.SymbolRec));
    const edges = try sectionTyped(mapped, h.off_edges, h.n_edges, @sizeOf(graph.EdgeRec));
    const imports = try sectionTyped(mapped, h.off_imports, h.n_imports, @sizeOf(graph.ImportRec));
    const meta = try sectionTyped(mapped, h.off_meta, h.n_meta, @sizeOf(graph.MetaRec));

    const g: graph.Graph = .{
        .strings = strs,
        .files = @as([*]const graph.FileRec, @ptrCast(@alignCast(files.ptr)))[0..h.n_files],
        .symbols = @as([*]const graph.SymbolRec, @ptrCast(@alignCast(symbols.ptr)))[0..h.n_symbols],
        .edges = @as([*]const graph.EdgeRec, @ptrCast(@alignCast(edges.ptr)))[0..h.n_edges],
        .imports = @as([*]const graph.ImportRec, @ptrCast(@alignCast(imports.ptr)))[0..h.n_imports],
        .meta = @as([*]const graph.MetaRec, @ptrCast(@alignCast(meta.ptr)))[0..h.n_meta],
    };

    // Structural invariants: symbol file indices and string ranges in bounds.
    for (g.files) |f| {
        try checkStr(&g, f.path);
        if (f.sym_start > g.symbols.len or f.sym_count > g.symbols.len - f.sym_start) return error.Corrupt;
    }
    for (g.symbols, 0..) |s, i| {
        if (s.file >= g.files.len) return error.Corrupt;
        try checkStr(&g, s.name);
        try checkStr(&g, s.sig);
        // parent is the sentinel (file-root symbol) or a strictly smaller
        // index: containers are always emitted before their members.
        if (s.parent != graph.no_parent and s.parent >= i) return error.Corrupt;
    }
    for (g.edges) |e| {
        if (e.caller >= g.symbols.len or e.callee >= g.symbols.len) return error.Corrupt;
    }
    for (g.imports) |i| {
        if (i.from_file >= g.files.len or i.to_file >= g.files.len) return error.Corrupt;
    }
    for (g.meta) |m| {
        try checkStr(&g, m.key);
        try checkStr(&g, m.val);
    }
    _ = total;
    return g;
}

fn checkStr(g: *const graph.Graph, s: graph.Str) LoadError!void {
    if (s.off > g.strings.len) return error.Corrupt;
    if (@as(u64, s.off) + s.len > g.strings.len) return error.Corrupt;
}

fn section(mapped: []const u8, off: u64, len: u64) LoadError![]const u8 {
    const end = std.math.add(u64, off, len) catch return error.Corrupt;
    if (end > mapped.len) return error.Truncated;
    return mapped[@intCast(off)..@intCast(end)];
}

fn sectionTyped(mapped: []const u8, off: u64, count: u32, elem_size: usize) LoadError![]const u8 {
    if (off % @alignOf(u64) != 0) return error.Corrupt;
    const len = std.math.mul(u64, count, elem_size) catch return error.Corrupt;
    return section(mapped, off, len);
}

test "header roundtrip" {
    const h: Header = .{ .version = 2, .n_files = 4, .n_symbols = 42, .off_files = 512 };
    const enc = encodeHeader(h);
    const dec = try decodeHeader(&enc);
    try std.testing.expectEqual(h.n_symbols, dec.n_symbols);
    try std.testing.expectEqual(h.off_files, dec.off_files);
    try std.testing.expectEqual(@as(u32, 2), dec.version);
}

test "decodeHeader rejects bad magic and truncation" {
    var buf: [header_size]u8 = @splat(0);
    try std.testing.expectError(error.BadMagic, decodeHeader(&buf));
    try std.testing.expectError(error.Truncated, decodeHeader(buf[0..10]));
}

// Minimal on-disk graph builder for view() corruption tests: header plus
// one file and `syms` symbols, no edges/imports/meta.
fn encodeMiniGraph(buf: []u8, syms: []const graph.SymbolRec) []const u8 {
    var strings: [16]u8 = @splat(0);
    @memcpy(strings[0..3], "abc");
    var files = [_]graph.FileRec{.{ .path = .{ .off = 0, .len = 3 }, .lines = 1, .sym_start = 0, .sym_count = @intCast(syms.len) }};
    const h: Header = .{
        .n_files = 1,
        .n_symbols = @intCast(syms.len),
        .strings_len = 8,
        .off_strings = header_size,
        .off_files = header_size + 8,
        .off_symbols = header_size + 8 + 32, // files padded to 8
        .off_edges = header_size + 8 + 32 + syms.len * @sizeOf(graph.SymbolRec),
        .off_imports = header_size + 8 + 32 + syms.len * @sizeOf(graph.SymbolRec),
        .off_meta = header_size + 8 + 32 + syms.len * @sizeOf(graph.SymbolRec),
    };
    const head = encodeHeader(h);
    @memcpy(buf[0..header_size], &head);
    @memcpy(buf[header_size .. header_size + 8], strings[0..8]);
    @memcpy(buf[header_size + 8 .. header_size + 8 + @sizeOf(graph.FileRec)], std.mem.sliceAsBytes(&files));
    @memcpy(buf[header_size + 40 .. header_size + 40 + syms.len * @sizeOf(graph.SymbolRec)], std.mem.sliceAsBytes(syms));
    return buf[0 .. header_size + 40 + syms.len * @sizeOf(graph.SymbolRec)];
}

test "view enforces parent < index for container members" {
    var buf: [512]u8 = @splat(0);
    const syms = [_]graph.SymbolRec{
        .{ .name = .{ .off = 0, .len = 3 }, .line = 1, .parent = graph.no_parent, .kind = 1, .flags = graph.SymbolFlags.container },
        .{ .name = .{ .off = 0, .len = 3 }, .line = 2, .parent = 0, .kind = 0 },
    };
    const bytes = encodeMiniGraph(&buf, &syms);
    _ = try view(bytes); // container at 0, member at 1: valid
    var bad = syms;
    bad[1].parent = 1; // self-parent
    const bytes2 = encodeMiniGraph(&buf, &bad);
    try std.testing.expectError(error.Corrupt, view(bytes2));
    bad[1].parent = 5; // forward reference beyond the symbol count
    const bytes3 = encodeMiniGraph(&buf, &bad);
    try std.testing.expectError(error.Corrupt, view(bytes3));
    bad[1].parent = graph.no_parent; // sentinel stays legal
    const bytes4 = encodeMiniGraph(&buf, &bad);
    _ = try view(bytes4);
}
