//! HTTP API + embedded WebUI. A hand-rolled HTTP/1.1 server on std.Io.net
//! sockets: no framework, no allocations — one reused response buffer sized
//! from the fixed arena at startup.

const std = @import("std");
const graph = @import("graph.zig");
const memory = @import("memory.zig");
const query = @import("query.zig");
const findings = @import("findings.zig");
const lang = @import("lang.zig");

pub const response_cap: usize = 512 * 1024;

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
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

fn langName(id: u8) []const u8 {
    for (lang.specs) |*s| {
        if (@backingInt(s.id) == id) return s.name;
    }
    return "unknown";
}

const Req = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    raw: []const u8, // request target without query

    fn param(self: Req, key: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, self.query, '&');
        while (it.next()) |kv| {
            if (std.mem.startsWith(u8, kv, key)) {
                if (kv.len > key.len and kv[key.len] == '=') return kv[key.len + 1 ..];
            }
        }
        return null;
    }
};

fn jsonUnescapeParam(alloc: std.mem.Allocator, raw: []const u8) []const u8 {
    // Minimal percent-decoding (+ as space). Bounded by the request buffer.
    if (std.mem.indexOfAny(u8, raw, "%+") == null) return raw;
    const out = alloc.alloc(u8, raw.len) catch return raw;
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '+') {
            out[n] = ' ';
            n += 1;
        } else if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch {
                out[n] = raw[i];
                n += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch {
                out[n] = raw[i];
                n += 1;
                continue;
            };
            out[n] = (hi << 4) | lo;
            n += 1;
            i += 2;
        } else {
            out[n] = raw[i];
            n += 1;
        }
    }
    return out[0..n];
}

pub fn run(arena: *memory.FixedArena, io: std.Io, out: *std.Io.Writer, rt: *query.Runtime, host: []const u8, port: u16) !u8 {
    var addr = std.Io.net.IpAddress.parse(host, port) catch {
        try out.writeAll("error: invalid listen port\n");
        return 2;
    };
    var srv = addr.listen(io, .{ .reuse_address = true }) catch |err| {
        try out.print("error: cannot listen on :{d} ({t})\n", .{ port, err });
        return 1;
    };
    defer srv.deinit(io);

    try out.print("urig serve — http://{s}:{d}/  (Ctrl-C to stop)\n", .{ host, port });
    try out.flush();

    const resp_buf = arena.alloc(u8, response_cap) catch {
        try out.writeAll("error: out of arena memory for the response buffer\n");
        return 2;
    };

    while (true) {
        const stream = srv.accept(io) catch continue;
        handleConn(arena, io, stream, rt, resp_buf) catch {};
        stream.close(io);
    }
}

fn handleConn(arena: *memory.FixedArena, io: std.Io, stream: std.Io.net.Stream, rt: *query.Runtime, resp_buf: []u8) !void {
    var req_buf: [8192]u8 = undefined;
    var n: usize = 0;
    // read until headers are complete or the buffer is full
    while (n < req_buf.len) {
        var iov = [1][]u8{req_buf[n..]};
        const got = stream.read(io, &iov) catch break;
        if (got == 0) break;
        n += got;
        if (std.mem.indexOf(u8, req_buf[0..n], "\r\n\r\n") != null) break;
    }
    if (n == 0) return;
    const req_bytes = req_buf[0..n];
    const line_end = std.mem.indexOf(u8, req_bytes, "\r\n") orelse return;
    const request_line = req_bytes[0..line_end];
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method = parts.next() orelse return;
    const target = parts.next() orelse return;

    var path = target;
    var q: []const u8 = "";
    if (std.mem.indexOfScalar(u8, target, '?')) |qi| {
        path = target[0..qi];
        q = target[qi + 1 ..];
    }
    const req: Req = .{ .method = method, .path = path, .query = q, .raw = target };

    var fw = std.Io.Writer.fixed(resp_buf);
    var content_type: []const u8 = "application/json";

    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
        content_type = "text/html; charset=utf-8";
        try fw.writeAll(webui_html);
    } else if (std.mem.eql(u8, path, "/api/status")) {
        try apiStatus(arena, &fw, rt);
    } else if (std.mem.eql(u8, path, "/api/overview")) {
        try apiOverview(arena, &fw, rt);
    } else if (std.mem.eql(u8, path, "/api/findings")) {
        try apiFindings(arena, &fw, rt);
    } else if (std.mem.eql(u8, path, "/api/files")) {
        try apiFiles(&fw, req, rt);
    } else if (std.mem.eql(u8, path, "/api/search")) {
        try apiSearch(arena, &fw, req, rt);
    } else if (std.mem.eql(u8, path, "/api/node")) {
        try apiNode(arena, &fw, req, rt);
    } else if (std.mem.eql(u8, path, "/api/callers")) {
        try apiRefs(arena, &fw, req, rt, true);
    } else if (std.mem.eql(u8, path, "/api/callees")) {
        try apiRefs(arena, &fw, req, rt, false);
    } else if (std.mem.eql(u8, path, "/api/impact")) {
        try apiImpact(arena, &fw, req, rt);
    } else if (std.mem.eql(u8, path, "/api/cycles")) {
        try apiCycles(&fw, rt);
    } else if (std.mem.eql(u8, path, "/api/dead")) {
        try apiDead(arena, &fw, req, rt);
    } else if (std.mem.eql(u8, path, "/api/graph")) {
        try apiGraph(&fw, req, rt);
    } else {
        const not_found = "{\"error\":\"not found\"}";
        try sendResponse(io, stream, "404 Not Found", "application/json", not_found);
        return;
    }

    const body = fw.buffered();
    try sendResponse(io, stream, "200 OK", content_type, body);
}

fn sendResponse(io: std.Io, stream: std.Io.net.Stream, status: []const u8, content_type: []const u8, body: []const u8) !void {
    var hdr_buf: [512]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return;
    var wbuf: [16 * 1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(hdr);
    try w.interface.writeAll(body);
    try w.interface.flush();
}

fn apiStatus(arena: *memory.FixedArena, w: *std.Io.Writer, rt: *query.Runtime) !void {
    _ = arena;
    const g = &rt.g;
    try w.print("{{\"files\":{d},\"symbols\":{d},\"calls\":{d},\"imports\":{d},\"strings\":{d}", .{
        g.files.len, g.symbols.len, g.edges.len, g.imports.len, g.strings.len,
    });
    if (g.metaValue("generator")) |v| {
        try w.writeAll(",\"generator\":");
        try writeJsonString(w, v);
    }
    if (g.metaValue("root")) |v| {
        try w.writeAll(",\"root\":");
        try writeJsonString(w, v);
    }
    try w.writeByte('}');
}

fn apiOverview(arena: *memory.FixedArena, w: *std.Io.Writer, rt: *query.Runtime) !void {
    const g = &rt.g;
    try w.print("{{\"files\":{d},\"symbols\":{d},\"calls\":{d},\"imports\":{d},\"languages\":[", .{
        g.files.len, g.symbols.len, g.edges.len, g.imports.len,
    });
    var counts: [64]u32 = @splat(0);
    for (g.files) |f| {
        if (f.lang < counts.len) counts[f.lang] += 1;
    }
    var first = true;
    for (counts, 0..) |c, id| {
        if (c == 0) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try w.print("{{\"name\":", .{});
        try writeJsonString(w, langName(@intCast(id)));
        try w.print(",\"files\":{d}}}", .{c});
    }
    try w.writeAll("],\"components\":[");

    const Comp = struct { name: []const u8, files: u32 = 0, symbols: u32 = 0 };
    var comps: std.ArrayList(Comp) = .empty;
    for (g.files) |f| {
        const cname = query.componentOf(g.str(f.path));
        if (cname.len == 0) continue;
        var found: ?usize = null;
        for (comps.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, cname)) {
                found = i;
                break;
            }
        }
        if (found) |i| {
            comps.items[i].files += 1;
            comps.items[i].symbols += f.sym_count;
        } else comps.append(arena.allocator(), .{ .name = cname, .files = 1, .symbols = f.sym_count }) catch break;
    }
    for (comps.items[0..@min(comps.items.len, 40)], 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, c.name);
        try w.print(",\"files\":{d},\"symbols\":{d}}}", .{ c.files, c.symbols });
    }
    const rep = findings.Report.compute(rt);
    try w.print("],\"findings\":{{\"cycles\":{d},\"dead\":{d},\"dups\":{d},\"god_files\":{d},\"no_test_components\":{d},\"hubs_in\":{d},\"hubs_out\":{d}}}}}", .{
        rep.cycles.len, rep.dead_total, rep.dup_total, rep.god_total, rep.no_test_components.len, rep.hubs_in.len, rep.hubs_out.len,
    });
}

fn apiFindings(arena: *memory.FixedArena, w: *std.Io.Writer, rt: *query.Runtime) !void {
    _ = arena;
    const g = &rt.g;
    const rep = findings.Report.compute(rt);
    try w.writeAll("{\"cycles\":[");
    for (rep.cycles, 0..) |cyc, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeByte('[');
        for (cyc, 0..) |fi, k| {
            if (k > 0) try w.writeByte(',');
            try writeJsonString(w, g.str(g.files[fi].path));
        }
        try w.writeByte(']');
    }
    try w.writeAll("],\"dead\":[");
    for (rep.dead, 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        const s = g.symbols[idx];
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(s.name));
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[s.file].path));
        try w.print(",\"line\":{d}}}", .{s.line});
    }
    try w.writeAll("],\"dups\":[");
    for (rep.dups, 0..) |d, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, d.name);
        try w.print(",\"occurrences\":{d},\"first\":", .{d.occurrences});
        try writeJsonString(w, g.str(g.files[d.first_file].path));
        try w.writeAll(",\"other\":");
        try writeJsonString(w, g.str(g.files[d.other_file].path));
        try w.writeByte('}');
    }
    try w.writeAll("],\"god_files\":[");
    for (rep.god_files, 0..) |fi, i| {
        if (i > 0) try w.writeByte(',');
        const f = g.files[fi];
        try w.writeAll("{\"path\":");
        try writeJsonString(w, g.str(f.path));
        try w.print(",\"symbols\":{d},\"lines\":{d}}}", .{ f.sym_count, f.lines });
    }
    try w.writeAll("],\"big_files\":[");
    for (rep.big_files, 0..) |fi, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeByte('{');
        try w.writeAll("\"path\":");
        try writeJsonString(w, g.str(g.files[fi].path));
        try w.print(",\"lines\":{d}}}", .{g.files[fi].lines});
    }
    try w.writeAll("],\"hubs_in\":[");
    for (rep.hubs_in, 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(g.symbols[idx].name));
        try w.print(",\"callers\":{d}}}", .{rt.callersOf(idx).len});
    }
    try w.writeAll("],\"hubs_out\":[");
    for (rep.hubs_out, 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(g.symbols[idx].name));
        try w.print(",\"callees\":{d}}}", .{rt.calleesOf(idx).len});
    }
    try w.writeAll("],\"no_test_components\":[");
    for (rep.no_test_components, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonString(w, c);
    }
    try w.writeAll("]}");
}

fn apiFiles(w: *std.Io.Writer, req: Req, rt: *query.Runtime) !void {
    const limit = if (req.param("limit")) |l| std.fmt.parseInt(usize, l, 10) catch 100 else 100;
    const g = &rt.g;
    try w.writeByte('[');
    for (g.files[0..@min(g.files.len, limit)], 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"path\":");
        try writeJsonString(w, g.str(f.path));
        try w.print(",\"lang\":", .{});
        try writeJsonString(w, langName(f.lang));
        try w.print(",\"lines\":{d},\"bytes\":{d},\"symbols\":{d}}}", .{ f.lines, f.bytes, f.sym_count });
    }
    try w.writeByte(']');
}

fn apiSearch(arena: *memory.FixedArena, w: *std.Io.Writer, req: Req, rt: *query.Runtime) !void {
    const raw_q = req.param("q") orelse "";
    const q = jsonUnescapeParam(arena.allocator(), raw_q);
    const limit = if (req.param("limit")) |l| std.fmt.parseInt(usize, l, 10) catch 50 else 50;
    const res = rt.search(q, limit);
    const g = &rt.g;
    try w.writeAll("{\"query\":");
    try writeJsonString(w, q);
    try w.writeAll(",\"results\":[");
    for (res, 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        const s = g.symbols[idx];
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(s.name));
        try w.writeAll(",\"kind\":");
        try writeJsonString(w, graph.Graph.kindName(s.kind));
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[s.file].path));
        try w.print(",\"line\":{d},\"sig\":", .{s.line});
        try writeJsonString(w, g.str(s.sig));
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

fn apiNode(arena: *memory.FixedArena, w: *std.Io.Writer, req: Req, rt: *query.Runtime) !void {
    const raw = req.param("name") orelse "";
    const name = jsonUnescapeParam(arena.allocator(), raw);
    const idx = rt.findSymbol(name) orelse {
        try w.writeAll("{\"error\":\"symbol not found\"}");
        return;
    };
    const g = &rt.g;
    const s = g.symbols[idx];
    try w.writeAll("{\"name\":");
    try writeJsonString(w, g.str(s.name));
    try w.writeAll(",\"kind\":");
    try writeJsonString(w, graph.Graph.kindName(s.kind));
    try w.writeAll(",\"file\":");
    try writeJsonString(w, g.str(g.files[s.file].path));
    try w.print(",\"line\":{d},\"sig\":", .{s.line});
    try writeJsonString(w, g.str(s.sig));
    try w.writeAll(",\"callers\":[");
    for (rt.callersOf(idx), 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(g.symbols[c].name));
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[g.symbols[c].file].path));
        try w.print(",\"line\":{d}}}", .{g.symbols[c].line});
    }
    try w.writeAll("],\"callees\":[");
    for (rt.calleesOf(idx), 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(g.symbols[c].name));
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[g.symbols[c].file].path));
        try w.print(",\"line\":{d}}}", .{g.symbols[c].line});
    }
    try w.writeAll("]}");
}

fn apiRefs(arena: *memory.FixedArena, w: *std.Io.Writer, req: Req, rt: *query.Runtime, incoming: bool) !void {
    const raw = req.param("name") orelse "";
    const name = jsonUnescapeParam(arena.allocator(), raw);
    const idx = rt.findSymbol(name) orelse {
        try w.writeAll("{\"error\":\"symbol not found\"}");
        return;
    };
    const g = &rt.g;
    const refs = if (incoming) rt.callersOf(idx) else rt.calleesOf(idx);
    try w.writeByte('[');
    for (refs, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        const s = g.symbols[c];
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(s.name));
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[s.file].path));
        try w.print(",\"line\":{d}}}", .{s.line});
    }
    try w.writeByte(']');
}

fn apiImpact(arena: *memory.FixedArena, w: *std.Io.Writer, req: Req, rt: *query.Runtime) !void {
    const raw = req.param("name") orelse "";
    const name = jsonUnescapeParam(arena.allocator(), raw);
    const idx = rt.findSymbol(name) orelse {
        try w.writeAll("{\"error\":\"symbol not found\"}");
        return;
    };
    const g = &rt.g;
    const res = rt.impact(idx);
    try w.writeByte('[');
    for (res, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        const s = g.symbols[c];
        try w.writeAll("{\"name\":");
        try writeJsonString(w, g.str(s.name));
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[s.file].path));
        try w.print(",\"line\":{d}}}", .{s.line});
    }
    try w.writeByte(']');
}

fn apiCycles(w: *std.Io.Writer, rt: *query.Runtime) !void {
    const g = &rt.g;
    const cycles = rt.cycles();
    try w.writeByte('[');
    for (cycles, 0..) |cyc, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeByte('[');
        for (cyc, 0..) |fi, k| {
            if (k > 0) try w.writeByte(',');
            try writeJsonString(w, g.str(g.files[fi].path));
        }
        try w.writeByte(']');
    }
    try w.writeByte(']');
}

fn apiDead(arena: *memory.FixedArena, w: *std.Io.Writer, req: Req, rt: *query.Runtime) !void {
    _ = arena;
    const limit = if (req.param("limit")) |l| std.fmt.parseInt(usize, l, 10) catch 50 else 50;
    const g = &rt.g;
    var count: usize = 0;
    try w.writeByte('[');
    for (g.symbols, 0..) |s, idx| {
        if (rt.callersOf(@intCast(idx)).len > 0) continue;
        if (s.flags & graph.SymbolFlags.is_test != 0) continue;
        const name = g.str(s.name);
        if (isEntryName(name)) continue;
        if (count >= limit) break;
        if (count > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, name);
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[s.file].path));
        try w.print(",\"line\":{d}}}", .{s.line});
        count += 1;
    }
    try w.writeByte(']');
}

fn isEntryName(name: []const u8) bool {
    const entries = [_][]const u8{ "main", "_start", "WinMain", "init", "deinit", "constructor", "destructor" };
    for (entries) |e| {
        if (std.mem.eql(u8, e, name)) return true;
    }
    return false;
}

fn apiGraph(w: *std.Io.Writer, req: Req, rt: *query.Runtime) !void {
    // Node/edge sample for the WebUI visualization: top symbols by degree.
    const limit = if (req.param("limit")) |l| std.fmt.parseInt(usize, l, 10) catch 120 else 120;
    const g = &rt.g;
    const n = g.symbols.len;
    const top = rt.alloc.alloc(bool, n) catch return;
    @memset(top, false);
    const chosen = rt.alloc.alloc(u32, @min(n, limit)) catch return;
    var count: usize = 0;
    // partial selection by callers+callees degree
    while (count < chosen.len) {
        var best: u32 = 0;
        var best_score: usize = 0;
        var found = false;
        for (0..n) |i| {
            if (top[i]) continue;
            const score = rt.callersOf(@intCast(i)).len + rt.calleesOf(@intCast(i)).len;
            if (score > best_score) {
                best_score = score;
                best = @intCast(i);
                found = true;
            }
        }
        if (!found) break;
        top[best] = true;
        chosen[count] = best;
        count += 1;
    }
    try w.writeAll("{\"nodes\":[");
    for (chosen[0..count], 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        const s = g.symbols[idx];
        try w.writeAll("{\"id\":");
        try w.print("{d},\"name\":", .{idx});
        try writeJsonString(w, g.str(s.name));
        try w.writeAll(",\"file\":");
        try writeJsonString(w, g.str(g.files[s.file].path));
        try w.print(",\"degree\":{d}}}", .{rt.callersOf(idx).len + rt.calleesOf(idx).len});
    }
    try w.writeAll("],\"edges\":[");
    var first_edge = true;
    for (chosen[0..count]) |a| {
        for (rt.calleesOf(a)) |b| {
            if (!top[b]) continue;
            if (!first_edge) try w.writeByte(',');
            first_edge = false;
            try w.print("[{d},{d}]", .{ a, b });
        }
    }
    try w.writeAll("]}");
}

const webui_html =
    \\<!doctype html>
    \\<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    \\<title>urig — Universal Repository Intelligence Graph</title>
    \\<style>
    \\:root{--bg:#0d1117;--panel:#161b22;--line:#30363d;--fg:#c9d1d9;--dim:#8b949e;--acc:#58a6ff;--warn:#f0883e;--bad:#f85149;--ok:#3fb950}
    \\*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace}
    \\header{padding:16px 24px;border-bottom:1px solid var(--line);display:flex;gap:24px;align-items:baseline;flex-wrap:wrap}
    \\h1{font-size:16px;margin:0;color:var(--acc)}h2{font-size:13px;text-transform:uppercase;letter-spacing:.08em;color:var(--dim);margin:0 0 8px}
    \\.stats{display:flex;gap:18px;color:var(--dim)}.stats b{color:var(--fg)}
    \\main{display:grid;grid-template-columns:repeat(auto-fit,minmax(340px,1fr));gap:16px;padding:16px 24px}
    \\section{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:14px}
    \\table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:3px 6px;border-bottom:1px solid var(--line);vertical-align:top}
    \\th{color:var(--dim);font-weight:normal}td.num{text-align:right;color:var(--acc)}
    \\.warn{color:var(--warn)}.bad{color:var(--bad)}.dim{color:var(--dim)}
    \\input{background:var(--bg);border:1px solid var(--line);color:var(--fg);padding:6px 8px;border-radius:4px;width:100%;font:inherit}
    \\svg{width:100%;height:320px;background:var(--bg);border-radius:6px}line{stroke:#30363d}circle{fill:var(--acc)}text{fill:var(--dim);font-size:9px}
    \\li{margin:2px 0}ul{margin:0;padding-left:18px}
    \\</style></head><body>
    \\<header><h1>urig</h1><div class="stats" id="stats"></div></header>
    \\<main>
    \\<section><h2>Components</h2><table id="components"></table></section>
    \\<section><h2>Findings</h2><div id="findings"></div></section>
    \\<section><h2>Symbol search</h2><input id="q" placeholder="search symbols..."><div id="results"></div></section>
    \\<section><h2>Call graph (top symbols)</h2><svg id="graph" viewBox="0 0 600 320"></svg></section>
    \\</main>
    \\<script>
    \\const $=s=>document.querySelector(s);
    \\const esc=s=>String(s).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
    \\async function j(u){const r=await fetch(u);return r.json()}
    \\(async()=>{
    \\ const s=await j('/api/status');
    \\ $('#stats').innerHTML=`<span><b>${s.files}</b> files</span><span><b>${s.symbols}</b> symbols</span><span><b>${s.calls}</b> calls</span><span><b>${s.imports}</b> imports</span><span class=dim>${esc(s.generator||'')}</span>`;
    \\ const o=await j('/api/overview');
    \\ $('#components').innerHTML='<tr><th>component</th><th>files</th><th>symbols</th></tr>'+o.components.map(c=>`<tr><td>${esc(c.name)}</td><td class=num>${c.files}</td><td class=num>${c.symbols}</td></tr>`).join('');
    \\ const f=await j('/api/findings');
    \\ const sec=(t,cls,items)=>`<div style="margin-bottom:10px"><b class="${cls}">${t} (${items.length})</b><ul>${items.slice(0,8).map(x=>`<li>${esc(x)}</li>`).join('')}</ul></div>`;
    \\ $('#findings').innerHTML=
    \\  sec('import cycles','bad',f.cycles.map(c=>c.join(' → ')))+
    \\  sec('god files','warn',f.god_files.map(x=>`${x.path} (${x.symbols} symbols, ${x.lines} lines)`))+
    \\  sec('dead exports','warn',f.dead.map(x=>`${x.name} — ${x.file}:${x.line}`))+
    \\  sec('duplicate names','dim',f.dups.map(x=>`${x.name} ×${x.occurrences}`))+
    \\  sec('hubs (fan-in)','dim',f.hubs_in.map(x=>`${x.name} (${x.callers} callers)`))+
    \\  sec('components without tests','dim',f.no_test_components);
    \\ $('#q').addEventListener('input',async e=>{
    \\   const q=e.target.value.trim(); if(!q){$('#results').innerHTML='';return}
    \\   const r=await j('/api/search?q='+encodeURIComponent(q));
    \\   $('#results').innerHTML='<table>'+r.results.map(x=>`<tr><td>${esc(x.kind)}</td><td>${esc(x.name)}</td><td class=dim>${esc(x.file)}:${x.line}</td></tr>`).join('')+'</table>';
    \\ });
    \\ const g=await j('/api/graph');
    \\ const svg=$('#graph'),W=600,H=320,n=g.nodes.length,pos={};
    \\ g.nodes.forEach((nd,i)=>{const a=i/Math.max(1,n)*Math.PI*2;pos[nd.id]=[W/2+Math.cos(a)*W*0.36,H/2+Math.sin(a)*H*0.36,nd]});
    \\ svg.innerHTML=g.edges.map(([a,b])=>{const p=pos[a],q=pos[b];return p&&q?`<line x1="${p[0]}" y1="${p[1]}" x2="${q[0]}" y2="${q[1]}" stroke-opacity=".35"/>`:''}).join('')
    \\  +g.nodes.map((nd)=>{const p=pos[nd.id];return `<circle cx="${p[0]}" cy="${p[1]}" r="${Math.min(9,3+Math.sqrt(nd.degree))}"/><text x="${p[0]+7}" y="${p[1]+3}">${esc(nd.name.slice(0,18))}</text>`}).join('');
    \\})();
    \\</script></body></html>
;
