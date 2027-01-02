//! Zero-allocation memory model: one fixed-size virtual reservation made at
//! startup and carved up by bump allocation.
//!
//! The process reserves ONE fixed-size virtual memory arena at startup and
//! never calls the OS for memory again; the only exception is the .zig
//! parser's per-file thread stack, reserved and released around each parse.
//! Nothing is ever freed: bump
//! allocation only. The reservation is virtual, so unused pages cost nothing
//! until touched.
//!
//! A `std.mem.Allocator` adapter exists solely so the standard library's JSON
//! parser can use the same arena; it never allocates from the heap.

const std = @import("std");

/// Virtual reservation size. Address space only; pages are committed on
/// first touch. 1 GiB holds graphs of millions of symbols with headroom.
pub const default_capacity: usize = 1024 * 1024 * 1024;

pub const FixedArena = struct {
    base: []align(std.heap.page_size_min) u8,
    cursor: usize = 0,

    pub const Error = error{ OutOfMemory, MmapFailed };

    pub fn init(cap: usize) Error!FixedArena {
        const base = std.posix.mmap(
            null,
            cap,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return error.MmapFailed;
        return .{ .base = base };
    }

    pub fn deinit(self: *FixedArena) void {
        std.posix.munmap(self.base);
        self.* = undefined;
    }

    pub fn used(self: *const FixedArena) usize {
        return self.cursor;
    }

    pub fn capacity(self: *const FixedArena) usize {
        return self.base.len;
    }

    pub fn allocBytes(self: *FixedArena, len: usize, alignment: std.mem.Alignment) Error![]u8 {
        if (len == 0) return &.{};
        const start = alignment.forward(self.cursor);
        const end = std.math.add(usize, start, len) catch return error.OutOfMemory;
        if (end > self.base.len) return error.OutOfMemory;
        self.cursor = end;
        return self.base[start..end];
    }

    pub fn alloc(self: *FixedArena, comptime T: type, count: usize) Error![]T {
        const bytes = try self.allocBytes(count * @sizeOf(T), .of(T));
        const ptr: [*]T = @ptrCast(@alignCast(bytes.ptr));
        return ptr[0..count];
    }

    pub fn create(self: *FixedArena, comptime T: type) Error!*T {
        const items = try self.alloc(T, 1);
        return &items[0];
    }

    /// Copy a string into the arena. Returns an immutable slice.
    pub fn dupe(self: *FixedArena, s: []const u8) Error![]const u8 {
        if (s.len == 0) return "";
        const bytes = try self.allocBytes(s.len, .of(u8));
        @memcpy(bytes, s);
        return bytes;
    }

    /// Copy a string, NUL-terminated, into the arena (for C-ish key compare).
    pub fn dupeZ(self: *FixedArena, s: []const u8) Error![:0]const u8 {
        const bytes = try self.allocBytes(s.len + 1, .of(u8));
        @memcpy(bytes[0..s.len], s);
        bytes[s.len] = 0;
        return bytes[0..s.len :0];
    }

    /// Growable list bound to the arena. Growth leaks the old backing buffer
    /// (bump allocator; no free) — callers should presize with `ensureTotalCapacity`
    /// when the size is known, which is the common case here.
    pub fn list(self: *FixedArena, comptime T: type) std.ArrayList(T) {
        return .{ .items = &.{}, .capacity = 0, .allocator = self.allocator() };
    }

    /// Allocator adapter for std library APIs (JSON parsing). Backed by the
    /// fixed arena: allocations never touch the heap and free is a no-op.
    pub fn allocator(self: *FixedArena) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = vtableAlloc,
        .resize = vtableResize,
        .remap = vtableRemap,
        .free = vtableFree,
    };

    fn vtableAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *FixedArena = @ptrCast(@alignCast(ctx));
        const bytes = self.allocBytes(len, alignment) catch return null;
        return bytes.ptr;
    }

    fn vtableResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ret_addr;
        const self: *FixedArena = @ptrCast(@alignCast(ctx));
        // In-place shrink or grow only when the allocation is the arena top.
        const start = @intFromPtr(memory.ptr) - @intFromPtr(self.base.ptr);
        const end = start + memory.len;
        if (end != self.cursor) return false;
        const new_end = std.math.add(usize, start, new_len) catch return false;
        const aligned_end = alignment.forward(new_end);
        if (aligned_end > self.base.len) return false;
        self.cursor = aligned_end;
        return true;
    }

    fn vtableRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (vtableResize(ctx, memory, alignment, new_len, ret_addr)) return memory.ptr;
        const self: *FixedArena = @ptrCast(@alignCast(ctx));
        const bytes = self.allocBytes(new_len, alignment) catch return null;
        const copy_len = @min(memory.len, new_len);
        @memcpy(bytes[0..copy_len], memory[0..copy_len]);
        return bytes.ptr;
    }

    fn vtableFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = ret_addr;
    }
};

test "fixed arena bump allocation never frees" {
    var arena = FixedArena.init(1 << 20) catch return error.SkipZigTest;
    defer arena.deinit();

    const p = try arena.alloc(u32, 10);
    try std.testing.expectEqual(@as(usize, 40), arena.used());
    p[0] = 7;
    try std.testing.expectEqual(@as(u32, 7), p[0]);

    const s = try arena.dupe("urig");
    try std.testing.expectEqualStrings("urig", s);
    try std.testing.expectEqual(@as(usize, 44), arena.used());

    const alloc = arena.allocator();
    const buf = try alloc.alloc(u8, 3);
    buf[0] = 1;
    alloc.free(buf); // no-op, cursor unchanged
    try std.testing.expectEqual(@as(usize, 47), arena.used());
}

test "fixed arena returns OutOfMemory past capacity" {
    var arena = FixedArena.init(4096) catch return error.SkipZigTest;
    defer arena.deinit();
    try std.testing.expectError(error.OutOfMemory, arena.alloc(u8, 4097));
    _ = try arena.alloc(u8, 4096);
    try std.testing.expectError(error.OutOfMemory, arena.alloc(u8, 1));
}
