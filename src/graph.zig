//! Core graph model. Records are fixed-width, little-endian, offsets into a
//! single string table — identical in memory while building and on disk
//! (mmap), so queries run directly against mapped pages with zero copies.

const std = @import("std");

/// Slice into the string table. No NUL terminator; strings may contain any
/// bytes. `off`/`len` are validated at load time against `strings.len`.
pub const Str = extern struct {
    off: u32 = 0,
    len: u32 = 0,

    pub const empty: Str = .{ .off = 0, .len = 0 };
};

pub const Kind = enum(u8) {
    fn_def = 0,
    type_def = 1,
    const_def = 2,
    module_def = 3,
    unknown = 4,
};

pub const SymbolFlags = struct {
    pub const exported: u8 = 1 << 0;
    pub const is_test: u8 = 1 << 1;
    pub const generated: u8 = 1 << 2;
};

pub const SymbolRec = extern struct {
    name: Str,
    file: u32,
    line: u32,
    line_end: u32,
    kind: u8 = 0,
    flags: u8 = 0,
    _pad: u16 = 0,
    sig: Str = Str.empty,
};

pub const FileRec = extern struct {
    path: Str,
    lines: u32 = 0,
    bytes: u32 = 0,
    sym_start: u32 = 0,
    sym_count: u32 = 0,
    lang: u8 = 0,
    flags: u8 = 0,
    _pad: u16 = 0,
};

pub const EdgeRec = extern struct {
    caller: u32,
    callee: u32,
};

pub const ImportRec = extern struct {
    from_file: u32,
    to_file: u32,
};

pub const MetaRec = extern struct {
    key: Str,
    val: Str,
};

comptime {
    // Fixed-width on-disk records; the format doc depends on these sizes.
    std.debug.assert(@sizeOf(Str) == 8);
    std.debug.assert(@sizeOf(SymbolRec) == 32);
    std.debug.assert(@sizeOf(FileRec) == 28);
    std.debug.assert(@sizeOf(EdgeRec) == 8);
    std.debug.assert(@sizeOf(ImportRec) == 8);
    std.debug.assert(@sizeOf(MetaRec) == 16);
}

/// A read-only view over a graph. Slices point either into the build arena
/// or straight into a mapped file.
pub const Graph = struct {
    strings: []const u8 = &.{},
    files: []const FileRec = &.{},
    symbols: []const SymbolRec = &.{},
    edges: []const EdgeRec = &.{},
    imports: []const ImportRec = &.{},
    meta: []const MetaRec = &.{},

    pub fn str(self: *const Graph, s: Str) []const u8 {
        // Callers construct Graph through format.load (validated); clamp is
        // defence-in-depth for corrupted inputs.
        if (s.off >= self.strings.len) return "";
        const end = @min(self.strings.len, @as(usize, s.off) + s.len);
        return self.strings[s.off..end];
    }

    pub fn symbolName(self: *const Graph, idx: u32) []const u8 {
        if (idx >= self.symbols.len) return "";
        return self.str(self.symbols[idx].name);
    }

    pub fn symbolSig(self: *const Graph, idx: u32) []const u8 {
        if (idx >= self.symbols.len) return "";
        return self.str(self.symbols[idx].sig);
    }

    pub fn fileName(self: *const Graph, idx: u32) []const u8 {
        if (idx >= self.files.len) return "";
        return self.str(self.files[idx].path);
    }

    pub fn metaValue(self: *const Graph, key: []const u8) ?[]const u8 {
        for (self.meta) |m| {
            if (std.mem.eql(u8, self.str(m.key), key)) return self.str(m.val);
        }
        return null;
    }

    pub fn kindName(kind: u8) []const u8 {
        return switch (kind) {
            0 => "fn",
            1 => "type",
            2 => "const",
            3 => "module",
            else => "symbol",
        };
    }
};

test "record sizes are the format contract" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(SymbolRec));
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(FileRec));
}
