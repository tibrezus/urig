//! MCP server over stdio: newline-delimited JSON-RPC 2.0. Implements
//! initialize / ping / tools/list / tools/call, delegating to the same CLI
//! handlers the terminal uses (single source of formatting truth).

const std = @import("std");
const memory = @import("memory.zig");
const query = @import("query.zig");
const cli = @import("cli.zig");

const protocol_version = "2025-06-18";
const max_line: usize = 4 * 1024 * 1024;

const Tool = struct {
    name: []const u8,
    description: []const u8,
    schema: []const u8,
};

const tools = [_]Tool{
    .{ .name = "urig_overview", .description = "L0 architecture overview: counts, languages, components, worst design findings. Start here for any 'understand this repo' question.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "urig_status", .description = "Graph statistics and metadata.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "urig_search", .description = "Search symbols by name (case-insensitive substring; '*' wildcard). Cheaper than grep: returns file:line for every match.", .schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"symbol name pattern\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"pattern\"]}" },
    .{ .name = "urig_node", .description = "One symbol's kind, location, signature, and its callers and callees.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}" },
    .{ .name = "urig_callers", .description = "All functions that call the named symbol.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}" },
    .{ .name = "urig_callees", .description = "All functions the named symbol calls.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}" },
    .{ .name = "urig_impact", .description = "Reverse-reachability blast radius: every symbol affected by changing the named one.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"name\"]}" },
    .{ .name = "urig_trace", .description = "Shortest call path between two symbols (a calls b how).", .schema = "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"string\"}},\"required\":[\"a\",\"b\"]}" },
    .{ .name = "urig_cycles", .description = "Import cycles in the codebase (design smell).", .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "urig_dead", .description = "Exported symbols with zero callers (dead exports).", .schema = "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\"}}}" },
    .{ .name = "urig_findings", .description = "Full design-problem report: cycles, dead exports, duplicate names, god files, hubs, components without tests.", .schema = "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\"}}}" },
    .{ .name = "urig_files", .description = "Indexed files with language, lines and symbol counts.", .schema = "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\"}}}" },
};

pub fn run(arena: *memory.FixedArena, io: std.Io, rt: *query.Runtime) !u8 {
    const alloc = arena.allocator();
    const line_buf = try alloc.alloc(u8, max_line);
    const out_buf = try alloc.alloc(u8, max_line);
    const text_buf = try alloc.alloc(u8, 256 * 1024);

    var in_reader = std.Io.File.stdin().reader(io, line_buf);
    var out_writer = std.Io.File.stdout().writer(io, out_buf);

    while (true) {
        const maybe_line = in_reader.interface.takeDelimiter('\n') catch return 0;
        const raw_line = maybe_line orelse break;
        const line = std.mem.trim(u8, raw_line, " \r\n\t");
        if (line.len == 0) continue;

        var fw = std.Io.Writer.fixed(text_buf);
        const handled = dispatch(arena, alloc, io, rt, line, &fw) catch |err| blk: {
            try fw.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":");
            try writeJsonString(&fw, @errorName(err));
            try fw.writeAll("}}");
            break :blk true;
        };
        if (!handled) continue;
        try out_writer.interface.writeAll(fw.buffered());
        try out_writer.interface.writeByte('\n');
        try out_writer.interface.flush();
    }
    return 0;
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

fn writeId(w: *std.Io.Writer, id: ?std.json.Value) !void {
    if (id) |v| switch (v) {
        .integer => |n| try w.print("{d}", .{n}),
        .string => |s| try writeJsonString(w, s),
        .float => |f| try w.print("{d}", .{f}),
        else => try w.writeAll("null"),
    } else try w.writeAll("null");
}

fn respondResult(w: *std.Io.Writer, id: ?std.json.Value, result_json: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(w, id);
    try w.writeAll(",\"result\":");
    try w.writeAll(result_json);
    try w.writeByte('}');
}

fn respondError(w: *std.Io.Writer, id: ?std.json.Value, code: i64, message: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(w, id);
    try w.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try writeJsonString(w, message);
    try w.writeAll("}}");
}

/// Returns true when a response should be written (requests, not notifications).
fn dispatch(arena: *memory.FixedArena, alloc: std.mem.Allocator, io: std.Io, rt: *query.Runtime, line: []const u8, w: *std.Io.Writer) !bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, line, .{}) catch {
        try respondError(w, null, -32700, "parse error");
        return true;
    };
    if (parsed != .object) {
        try respondError(w, null, -32600, "invalid request");
        return true;
    }
    const obj = parsed.object;
    const id: ?std.json.Value = obj.get("id");
    const method_val = obj.get("method") orelse {
        try respondError(w, id, -32600, "missing method");
        return true;
    };
    if (method_val != .string) {
        try respondError(w, id, -32600, "method must be a string");
        return true;
    }
    const method = method_val.string;

    // Notifications carry no id: no response.
    if (std.mem.startsWith(u8, method, "notifications/")) return false;

    if (std.mem.eql(u8, method, "initialize")) {
        var bw = std.Io.Writer.fixed(try alloc.alloc(u8, 4096));
        try bw.print("{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{\"listChanged\":false}}}},\"serverInfo\":{{\"name\":\"urig\",\"version\":\"{s}\"}}}}", .{ protocol_version, cli.version });
        try respondResult(w, id, bw.buffered());
        return true;
    }
    if (std.mem.eql(u8, method, "ping")) {
        try respondResult(w, id, "{}");
        return true;
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        var bw = std.Io.Writer.fixed(try alloc.alloc(u8, 32 * 1024));
        try bw.writeAll("{\"tools\":[");
        for (tools, 0..) |t, i| {
            if (i > 0) try bw.writeByte(',');
            try bw.writeAll("{\"name\":");
            try writeJsonString(&bw, t.name);
            try bw.writeAll(",\"description\":");
            try writeJsonString(&bw, t.description);
            try bw.writeAll(",\"inputSchema\":");
            try bw.writeAll(t.schema);
            try bw.writeByte('}');
        }
        try bw.writeAll("]}");
        try respondResult(w, id, bw.buffered());
        return true;
    }
    if (std.mem.eql(u8, method, "resources/list")) {
        try respondResult(w, id, "{\"resources\":[]}");
        return true;
    }
    if (std.mem.eql(u8, method, "prompts/list")) {
        try respondResult(w, id, "{\"prompts\":[]}");
        return true;
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        try dispatchToolCall(arena, alloc, io, rt, obj.get("params"), id, w);
        return true;
    }
    try respondError(w, id, -32601, "method not found");
    return true;
}

fn valueString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn valueInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        else => null,
    };
}

fn dispatchToolCall(arena: *memory.FixedArena, alloc: std.mem.Allocator, io: std.Io, rt: *query.Runtime, params_opt: ?std.json.Value, id: ?std.json.Value, w: *std.Io.Writer) !void {
    const params = params_opt orelse {
        try respondError(w, id, -32602, "missing params");
        return;
    };
    if (params != .object) {
        try respondError(w, id, -32602, "params must be an object");
        return;
    }
    const p = params.object;
    const name = valueString(p, "name") orelse {
        try respondError(w, id, -32602, "missing tool name");
        return;
    };
    const empty: std.json.ObjectMap = .empty;
    const arguments = if (p.get("arguments")) |a| switch (a) {
        .object => |o| o,
        else => empty,
    } else empty;

    // Build the CLI argv for the matching handler and reuse its formatting.
    var argv: [6][]const u8 = undefined;
    var argc: usize = 2;
    var limit_buf: [24]u8 = undefined;
    const limit_str: ?[]const u8 = if (valueInt(arguments, "limit")) |l| blk: {
        const s = std.fmt.bufPrint(&limit_buf, "{d}", .{@max(0, l)}) catch break :blk null;
        break :blk s;
    } else null;

    argv[0] = "urig";
    argv[1] = "noop";

    var is_err = false;
    if (std.mem.eql(u8, name, "urig_overview")) {
        argv[1] = "overview";
        argc = 2;
    } else if (std.mem.eql(u8, name, "urig_status")) {
        argv[1] = "status";
        argc = 2;
    } else if (std.mem.eql(u8, name, "urig_files")) {
        argv[1] = "files";
        if (limit_str) |ls| {
            argv[argc] = "--limit";
            argv[argc + 1] = ls;
            argc += 2;
        }
    } else if (std.mem.eql(u8, name, "urig_search")) {
        const pattern = valueString(arguments, "pattern") orelse {
            try respondError(w, id, -32602, "missing pattern");
            return;
        };
        argv[1] = "query";
        argv[argc] = pattern;
        argc += 1;
        if (limit_str) |ls| {
            argv[argc] = "--limit";
            argv[argc + 1] = ls;
            argc += 2;
        }
    } else if (std.mem.eql(u8, name, "urig_node")) {
        argv[1] = "node";
        argv[argc] = valueString(arguments, "name") orelse {
            try respondError(w, id, -32602, "missing name");
            return;
        };
        argc += 1;
    } else if (std.mem.eql(u8, name, "urig_callers")) {
        argv[1] = "callers";
        argv[argc] = valueString(arguments, "name") orelse {
            try respondError(w, id, -32602, "missing name");
            return;
        };
        argc += 1;
    } else if (std.mem.eql(u8, name, "urig_callees")) {
        argv[1] = "callees";
        argv[argc] = valueString(arguments, "name") orelse {
            try respondError(w, id, -32602, "missing name");
            return;
        };
        argc += 1;
    } else if (std.mem.eql(u8, name, "urig_impact")) {
        argv[1] = "impact";
        argv[argc] = valueString(arguments, "name") orelse {
            try respondError(w, id, -32602, "missing name");
            return;
        };
        argc += 1;
        if (limit_str) |ls| {
            argv[argc] = "--limit";
            argv[argc + 1] = ls;
            argc += 2;
        }
    } else if (std.mem.eql(u8, name, "urig_trace")) {
        argv[1] = "trace";
        argv[argc] = valueString(arguments, "a") orelse {
            try respondError(w, id, -32602, "missing a");
            return;
        };
        argc += 1;
        argv[argc] = valueString(arguments, "b") orelse {
            try respondError(w, id, -32602, "missing b");
            return;
        };
        argc += 1;
    } else if (std.mem.eql(u8, name, "urig_cycles")) {
        argv[1] = "cycles";
        argc = 2;
    } else if (std.mem.eql(u8, name, "urig_dead")) {
        argv[1] = "dead";
        if (limit_str) |ls| {
            argv[argc] = "--limit";
            argv[argc + 1] = ls;
            argc += 2;
        }
    } else if (std.mem.eql(u8, name, "urig_findings")) {
        argv[1] = "findings";
        if (limit_str) |ls| {
            argv[argc] = "--limit";
            argv[argc + 1] = ls;
            argc += 2;
        }
    } else {
        try respondError(w, id, -32602, "unknown tool");
        return;
    }

    // Run the CLI handler against a fixed output buffer.
    const text_buf = try alloc.alloc(u8, 256 * 1024);
    var fw = std.Io.Writer.fixed(text_buf);
    var app: cli.App = .{ .arena = arena, .alloc = alloc, .io = io, .out = &fw, .env_graph = null, .preloaded = rt };
    const rc = cli.runHandler(&app, argv[0..argc]) catch |err| blk: {
        try fw.writeAll("error: ");
        try fw.print("{t}\n", .{err});
        break :blk @as(u8, 1);
    };
    if (rc != 0) is_err = true;

    // JSON-encode the text as MCP tool result content.
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(w, id);
    try w.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try writeJsonString(w, fw.buffered());
    try w.print("}}],\"isError\":{s}}}}}", .{if (is_err) "true" else "false"});
}
