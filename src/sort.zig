//! Iterative heapsort over arena-held slices. Sorting file paths before id
//! assignment makes symbol ids — and therefore every finding order — a pure
//! function of the indexed tree, which the golden fixtures byte-compare.
//! No recursion, no allocation, no unbounded loops (design discipline).

const std = @import("std");

/// In-place heapsort. `lessThan(a, b)` returns true when `a` sorts before
/// `b`; the sort is stable-ordering only through the comparator (heapsort
/// itself is not stable), so comparators for deterministic output must
/// compare every significant key, e.g. name first, id second.
pub fn heapSort(comptime T: type, items: []T, comptime lessThan: fn (T, T) bool) void {
    std.debug.assert(items.len <= std.math.maxInt(u32)); // index arithmetic stays u32
    const n = items.len;
    if (n < 2) return;

    // Build a max-heap: sift every non-leaf down, deepest parents first.
    var parent: usize = n / 2;
    while (parent > 0) {
        parent -= 1;
        siftDown(T, items, parent, n, lessThan);
    }
    // Extract: swap the root (largest) behind the sorted suffix, re-sift.
    var end: usize = n;
    while (end > 1) {
        end -= 1;
        std.mem.swap(T, &items[0], &items[end]);
        siftDown(T, items, 0, end, lessThan);
    }
}

/// Push `items[start]` down until the subtree rooted there is a max-heap
/// again, considering only indices below `end`.
fn siftDown(comptime T: type, items: []T, start: usize, end: usize, comptime lessThan: fn (T, T) bool) void {
    std.debug.assert(start < end or (start == 0 and end == 0));
    std.debug.assert(end <= items.len);
    var root = start;
    while (true) {
        const left = 2 * root + 1;
        if (left >= end) return;
        // Pick the larger child (right only when it exists and wins).
        var big = left;
        const right = left + 1;
        if (right < end and lessThan(items[left], items[right])) big = right;
        if (!lessThan(items[root], items[big])) return;
        std.mem.swap(T, &items[root], &items[big]);
        root = big;
    }
}

/// Byte-order string comparison for sorting paths and names.
pub fn lessString(a: []const u8, b: []const u8) bool {
    const order = std.mem.order(u8, a, b);
    return order == .lt;
}

test "heapSort orders strings including duplicates and empties" {
    var strs = [_][]const u8{ "beta.zig", "alpha.zig", "", "beta.zig", "aaa", "Zig", "z", "" };
    heapSort([]const u8, &strs, lessString);
    try std.testing.expectEqualStrings("", strs[0]);
    try std.testing.expectEqualStrings("", strs[1]);
    try std.testing.expectEqualStrings("Zig", strs[2]);
    try std.testing.expectEqualStrings("aaa", strs[3]);
    try std.testing.expectEqualStrings("alpha.zig", strs[4]);
    try std.testing.expectEqualStrings("beta.zig", strs[5]);
    try std.testing.expectEqualStrings("beta.zig", strs[6]);
    try std.testing.expectEqualStrings("z", strs[7]);
}

test "heapSort handles single and empty slices without touching them" {
    var one = [_]u32{7};
    heapSort(u32, &one, lessU32);
    try std.testing.expectEqual(@as(u32, 7), one[0]);
    var none: [0]u32 = .{};
    heapSort(u32, &none, lessU32);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "heapSort sorts structs by key then id deterministically" {
    const Row = struct { key: u32, id: u32 };
    const lessRow = struct {
        fn less(a: Row, b: Row) bool {
            if (a.key != b.key) return a.key < b.key;
            return a.id < b.id;
        }
    }.less;
    var rows = [_]Row{
        .{ .key = 3, .id = 9 },
        .{ .key = 1, .id = 4 },
        .{ .key = 3, .id = 2 },
        .{ .key = 2, .id = 7 },
        .{ .key = 1, .id = 1 },
    };
    heapSort(Row, &rows, lessRow);
    try std.testing.expectEqual(@as(u32, 1), rows[0].id);
    try std.testing.expectEqual(@as(u32, 4), rows[1].id);
    try std.testing.expectEqual(@as(u32, 7), rows[2].id);
    try std.testing.expectEqual(@as(u32, 2), rows[3].id);
    try std.testing.expectEqual(@as(u32, 9), rows[4].id);
}

test "heapSort reverses an already-descending run" {
    var nums = [_]u32{ 9, 8, 7, 6, 5, 4, 3, 2, 1 };
    heapSort(u32, &nums, lessU32);
    for (nums, 0..) |v, i| try std.testing.expectEqual(@as(u32, @intCast(i + 1)), v);
}

fn lessU32(a: u32, b: u32) bool {
    return a < b;
}
