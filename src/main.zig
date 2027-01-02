const std = @import("std");
pub const memory = @import("memory.zig");
pub const lang = @import("lang.zig");
pub const graph = @import("graph.zig");
pub const format = @import("format.zig");
pub const builder = @import("builder.zig");
pub const extract = @import("extract.zig");
pub const query = @import("query.zig");
pub const findings = @import("findings.zig");
pub const cli = @import("cli.zig");
pub const server = @import("server.zig");
pub const mcp = @import("mcp.zig");
pub const sort = @import("sort.zig");
pub const zig = @import("zig.zig");
pub const args = @import("args.zig");
pub const json = @import("json.zig");

pub fn main(init: std.process.Init) !u8 {
    var arena = memory.FixedArena.init(memory.default_capacity) catch {
        std.debug.print("urig: cannot reserve the memory arena\n", .{});
        return 2;
    };
    const alloc = arena.allocator();

    var argv: std.ArrayList([]const u8) = .empty;
    var arg_it = init.minimal.args.iterate();
    while (arg_it.next()) |a| {
        const copy = alloc.dupe(u8, a) catch return 2;
        argv.append(alloc, copy) catch return 2;
    }

    const out_buf = alloc.alloc(u8, 256 * 1024) catch return 2;
    var w = std.Io.File.stdout().writer(init.io, out_buf);
    const env_graph: ?[]const u8 = if (init.environ_map.get("URIG_GRAPH")) |v| (alloc.dupe(u8, v) catch null) else null;

    var app: cli.App = .{
        .arena = &arena,
        .alloc = alloc,
        .io = init.io,
        .out = &w.interface,
        .env_graph = env_graph,
    };
    const code = cli.run(&app, argv.items) catch |err| blk: {
        app.out.print("urig: {t}\n", .{err}) catch {};
        break :blk @as(u8, 1);
    };
    w.interface.flush() catch {};
    return code;
}

test {
    std.testing.refAllDecls(@This());
}
