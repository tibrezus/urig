//! Command-line argument plumbing shared by the text handlers in cli.zig
//! and the JSON emitters in json.zig. Kept in its own module so neither
//! importer needs the other: the query dispatch stays a one-way graph.

const std = @import("std");

/// Flags that consume the following argument as their value. Argument
/// walkers skip the value so it is never taken for a path or a positional.
const value_flags = [_][]const u8{ "--limit", "--diff", "--port", "--host", "-o", "--output" };

/// True when `arg` is a flag that consumes the next argument as its value.
fn consumesValue(arg: []const u8) bool {
    std.debug.assert(arg.len > 0);
    for (value_flags) |f| {
        if (std.mem.eql(u8, f, arg)) return true;
    }
    return false;
}

/// Ordered command arguments (the argv tail after the command name).
pub const Args = struct {
    items: []const []const u8,
    pos: usize = 0,

    pub fn next(self: *Args) ?[]const u8 {
        if (self.pos >= self.items.len) return null;
        const v = self.items[self.pos];
        self.pos += 1;
        return v;
    }

    pub fn peek(self: *Args) ?[]const u8 {
        if (self.pos >= self.items.len) return null;
        return self.items[self.pos];
    }
};

/// Path is the final positional argument for all query commands. Commands
/// with their own leading positionals pass them before the path; the path
/// is always last. Flags and their values are skipped.
pub fn lastPathArg(args: *Args, cmd: []const u8) ?[]const u8 {
    _ = cmd;
    const items = args.items;
    var last: ?[]const u8 = null;
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        const a = items[i];
        if (consumesValue(a)) {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--")) continue; // valueless flag
        last = a;
    }
    return last;
}

/// Positional extractor ignoring flags and their values.
pub fn positionals(args: *Args, out: *[8][]const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < args.items.len and n < out.len) : (i += 1) {
        const a = args.items[i];
        if (consumesValue(a)) {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--")) continue; // valueless flag
        out[n] = a;
        n += 1;
    }
    return n;
}

/// Value of a `--flag value` pair, or null when absent or valueless.
pub fn flagValue(args: *Args, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 1 and name[0] == '-');
    var i: usize = 0;
    while (i < args.items.len) : (i += 1) {
        if (std.mem.eql(u8, args.items[i], name)) {
            if (i + 1 < args.items.len) return args.items[i + 1];
            return null;
        }
    }
    return null;
}

/// Presence check for valueless boolean flags (e.g. `--json`).
pub fn hasFlag(args: *Args, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    for (args.items) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

/// `--limit N` with a fallback default (unparseable values keep it too).
pub fn parseLimit(args: *Args, default: usize) usize {
    const v = flagValue(args, "--limit") orelse return default;
    return std.fmt.parseInt(usize, v, 10) catch default;
}

test "positionals skip value flags and valueless flags" {
    var argv = [_][]const u8{ "--limit", "5", "pattern", "--json", "graph/path" };
    var a: Args = .{ .items = &argv };
    var pos: [8][]const u8 = undefined;
    const n = positionals(&a, &pos);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("pattern", pos[0]);
    try std.testing.expectEqualStrings("graph/path", pos[1]);
}

test "lastPathArg and flagValue see through value flags" {
    var argv = [_][]const u8{ "--diff", "d.patch", "a", "b" };
    var a: Args = .{ .items = &argv };
    try std.testing.expectEqualStrings("d.patch", flagValue(&a, "--diff").?);
    try std.testing.expectEqualStrings("b", lastPathArg(&a, "brief").?);
    try std.testing.expect(hasFlag(&a, "--diff"));
    try std.testing.expect(!hasFlag(&a, "--json"));
    try std.testing.expectEqual(@as(usize, 7), parseLimit(&a, 7));
    try std.testing.expectEqualStrings("--diff", a.peek().?);
}
