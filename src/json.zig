//! Deterministic JSON emitters for the ten query verbs (`urig <verb>
//! --json …`). Compact output, fixed key order, integers unquoted, one
//! trailing newline; no ids, timestamps or graph root paths ever leak into
//! the output, so the golden fixtures can be byte-compared. The HTTP server
//! and MCP surface share `writeString`; their response shapes are separate
//! and unchanged.

const std = @import("std");
const graph = @import("graph.zig");
const query = @import("query.zig");
const findings = @import("findings.zig");
const argsz = @import("args.zig");
const builder = @import("builder.zig");
const memory = @import("memory.zig");

/// JSON string literal with the minimal escape set (quote, backslash,
/// control characters as \uXXXX).
pub fn writeString(w: *std.Io.Writer, s: []const u8) !void {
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
                    std.debug.assert(c >= 0); // u8 escape arm takes control chars only
                    try w.print("\\u{x:0>4}", .{c});
                } else try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

/// The emit contract: non-empty output ending in exactly one newline.
fn endLine(w: *std.Io.Writer) void {
    const b = w.buffered();
    std.debug.assert(b.len > 0); // every verb writes at least one byte
    std.debug.assert(b[b.len - 1] == '\n'); // one trailing newline, no more
}

/// Flag subset in the fixed golden order.
fn writeFlags(w: *std.Io.Writer, flags: u8) !void {
    const known: u8 = graph.SymbolFlags.exported | graph.SymbolFlags.is_test |
        graph.SymbolFlags.generated | graph.SymbolFlags.container |
        graph.SymbolFlags.entrypoint;
    std.debug.assert(flags & ~known == 0); // no unknown flag bits leak out
    try w.writeByte('[');
    var first = true;
    const ordered = [_]struct { bit: u8, name: []const u8 }{
        .{ .bit = graph.SymbolFlags.exported, .name = "exported" },
        .{ .bit = graph.SymbolFlags.is_test, .name = "test" },
        .{ .bit = graph.SymbolFlags.generated, .name = "generated" },
        .{ .bit = graph.SymbolFlags.container, .name = "container" },
        .{ .bit = graph.SymbolFlags.entrypoint, .name = "entrypoint" },
    };
    std.debug.assert(ordered.len == 5); // the golden flag order, all five bits
    for (ordered) |f| {
        if (flags & f.bit == 0) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try writeString(w, f.name);
    }
    try w.writeByte(']');
}

/// Parent scope name or null.
fn writeScope(w: *std.Io.Writer, rt: *const query.Runtime, sym: graph.SymbolRec) !void {
    if (sym.parent == graph.no_parent) {
        try w.writeAll("null");
        return;
    }
    std.debug.assert(sym.parent < rt.g.symbols.len);
    try writeString(w, rt.g.symbolName(sym.parent));
}

fn writeRef(w: *std.Io.Writer, rt: *const query.Runtime, idx: u32) !void {
    std.debug.assert(idx < rt.g.symbols.len);
    const s = rt.g.symbols[idx];
    std.debug.assert(s.file < rt.g.files.len);
    try w.writeAll("{\"name\":");
    try writeString(w, rt.g.str(s.name));
    try w.writeAll(",\"kind\":");
    try writeString(w, graph.Graph.kindName(s.kind));
    try w.writeAll(",\"file\":");
    try writeString(w, rt.g.str(rt.g.files[s.file].path));
    try w.print(",\"line\":{d}}}", .{s.line});
}

fn writeRefs(w: *std.Io.Writer, rt: *const query.Runtime, refs: []const u32) !void {
    try w.writeByte('[');
    var rows: usize = 0;
    for (refs, 0..) |r, i| {
        std.debug.assert(r < rt.g.symbols.len); // every ref is a live symbol
        if (i > 0) try w.writeByte(',');
        try writeRef(w, rt, r);
        rows += 1;
    }
    std.debug.assert(rows == refs.len); // the array length matches the input
    try w.writeByte(']');
}

/// Symbol object fields without braces; emitNode reuses this and then
/// appends its extra keys, so the object must stay open here.
fn writeSymBody(w: *std.Io.Writer, rt: *const query.Runtime, idx: u32) !void {
    std.debug.assert(idx < rt.g.symbols.len);
    const s = rt.g.symbols[idx];
    std.debug.assert(s.line <= s.line_end); // spans never invert
    try w.writeAll("\"name\":");
    try writeString(w, rt.g.str(s.name));
    try w.writeAll(",\"kind\":");
    try writeString(w, graph.Graph.kindName(s.kind));
    try w.writeAll(",\"file\":");
    try writeString(w, rt.g.str(rt.g.files[s.file].path));
    try w.print(",\"line\":{d},\"line_end\":{d},\"scope\":", .{ s.line, s.line_end });
    try writeScope(w, rt, s);
    try w.writeAll(",\"flags\":");
    try writeFlags(w, s.flags);
    try w.writeAll(",\"sig\":");
    try writeString(w, rt.g.str(s.sig));
}

/// Full symbol record with scope, flags and signature.
fn writeSym(w: *std.Io.Writer, rt: *const query.Runtime, idx: u32) !void {
    try w.writeByte('{');
    try writeSymBody(w, rt, idx);
    try w.writeByte('}');
}

fn writeNotFound(w: *std.Io.Writer, name: []const u8) !void {
    std.debug.assert(name.len > 0); // the miss is always reported by name
    try w.writeAll("{\"error\":\"symbol not found\",\"name\":");
    try writeString(w, name);
    try w.writeAll("}\n");
}

fn writeUsage(w: *std.Io.Writer, message: []const u8) !void {
    std.debug.assert(message.len > 0); // a usage error says what was wrong
    try w.writeAll("{\"error\":\"usage\",\"message\":");
    try writeString(w, message);
    try w.writeAll("}\n");
}

/// {"query":"p","limit":50,"total":N,"truncated":bool,"results":[sym…]}
pub fn emitQuery(w: *std.Io.Writer, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try writeUsage(w, "query needs a pattern");
        return 2;
    }
    const pattern = pos[0];
    const limit = argsz.parseLimit(args, 50);
    // total is the TRUE match count (uncapped scan), so truncated is exact
    // even beyond max_search_results.
    const total = rt.searchTotal(pattern);
    const results = rt.search(pattern, limit);
    // search caps at max_search_results: with total and limit above it the
    // result count stops at the cap, not at total or limit.
    std.debug.assert(results.len == @min(total, @min(limit, query.max_search_results)));
    try w.writeAll("{\"query\":");
    try writeString(w, pattern);
    try w.print(",\"limit\":{d},\"total\":{d},\"truncated\":{s},\"results\":", .{
        limit, total, if (total > results.len) "true" else "false",
    });
    try w.writeByte('[');
    for (results, 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        try writeSym(w, rt, idx);
    }
    try w.writeAll("]}\n");
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

/// {"name":…,"kind":…,…,"callers":[ref…],"callees":[ref…],"members":[ref…]}
pub fn emitNode(w: *std.Io.Writer, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try writeUsage(w, "node needs a symbol name");
        return 2;
    }
    const idx = rt.findSymbol(pos[0]) orelse {
        try writeNotFound(w, pos[0]);
        return 1;
    };
    std.debug.assert(idx < rt.g.symbols.len); // findSymbol returned a live index
    // One object: the symbol body keeps the braces open for our keys.
    try w.writeByte('{');
    try writeSymBody(w, rt, idx);
    try w.writeAll(",\"callers\":");
    try writeRefs(w, rt, rt.callersOf(idx));
    try w.writeAll(",\"callees\":");
    try writeRefs(w, rt, rt.calleesOf(idx));
    try w.writeAll(",\"members\":[");
    var members: usize = 0;
    var first = true;
    for (rt.g.symbols, 0..) |member, i| {
        if (member.parent != idx or i == idx) continue;
        members += 1;
        if (!first) try w.writeByte(',');
        first = false;
        try writeRef(w, rt, @intCast(i));
    }
    try w.writeAll("]}\n"); // writeSymBody left the object open for our keys
    std.debug.assert(first == (members == 0)); // array length matches count
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

/// {"symbol":"name","count":N,"refs":[ref…]} for callers/callees.
pub fn emitRefs(w: *std.Io.Writer, rt: *const query.Runtime, args: *argsz.Args, incoming: bool) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try writeUsage(w, "this verb needs a symbol name");
        return 2;
    }
    const idx = rt.findSymbol(pos[0]) orelse {
        try writeNotFound(w, pos[0]);
        return 1;
    };
    std.debug.assert(idx < rt.g.symbols.len);
    const refs = if (incoming) rt.callersOf(idx) else rt.calleesOf(idx);
    try w.writeAll("{\"symbol\":");
    try writeString(w, rt.g.str(rt.g.symbols[idx].name));
    try w.print(",\"count\":{d},\"refs\":", .{refs.len});
    try writeRefs(w, rt, refs);
    try w.writeAll("}\n");
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

/// {"symbol":"name","limit":50,"total":N,"truncated":bool,"refs":[ref…]}
pub fn emitImpact(w: *std.Io.Writer, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try writeUsage(w, "impact needs a symbol name");
        return 2;
    }
    const idx = rt.findSymbol(pos[0]) orelse {
        try writeNotFound(w, pos[0]);
        return 1;
    };
    const limit = argsz.parseLimit(args, 50);
    const impact = rt.impact(idx);
    const res = impact.refs;
    // truncated flips both on the user limit and on the traversal cap:
    // with capped=true, refs is only a prefix of the true impact set.
    std.debug.assert(idx < rt.g.symbols.len);
    std.debug.assert(res.len <= query.max_impact); // traversal cap respected
    std.debug.assert(!impact.capped or res.len == query.max_impact); // cap semantics
    const truncated = impact.capped or res.len > limit;
    std.debug.assert(truncated or res.len <= limit); // uncapped fits the limit
    try w.writeAll("{\"symbol\":");
    try writeString(w, rt.g.str(rt.g.symbols[idx].name));
    try w.print(",\"limit\":{d},\"total\":{d},\"truncated\":{s},\"refs\":", .{
        limit, res.len, if (truncated) "true" else "false",
    });
    try writeRefs(w, rt, res[0..@min(res.len, limit)]);
    try w.writeAll("}\n");
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

/// {"from":"a","to":"b","found":bool,"path":[ref…]}; not-found exits 1.
pub fn emitTrace(w: *std.Io.Writer, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos < 2) {
        try writeUsage(w, "trace needs two symbol names");
        return 2;
    }
    const a = rt.findSymbol(pos[0]) orelse {
        try writeNotFound(w, pos[0]);
        return 1;
    };
    const b = rt.findSymbol(pos[1]) orelse {
        try writeNotFound(w, pos[1]);
        return 1;
    };
    const path = rt.trace(a, b);
    std.debug.assert(path.len != 1 or a == b); // a real path has both ends
    try w.writeAll("{\"from\":");
    try writeString(w, rt.g.str(rt.g.symbols[a].name));
    try w.writeAll(",\"to\":");
    try writeString(w, rt.g.str(rt.g.symbols[b].name));
    try w.print(",\"found\":{s},\"path\":", .{if (path.len > 0) "true" else "false"});
    try writeRefs(w, rt, path);
    try w.writeAll("}\n");
    endLine(w); // emit contract: non-empty, one trailing newline
    return if (path.len > 0) 0 else 1;
}

/// {"count":N,"cycles":[["src/a.zig","src/b.zig"],…]}
pub fn emitCycles(w: *std.Io.Writer, rt: *const query.Runtime) !u8 {
    const cycles = rt.cycles();
    std.debug.assert(cycles.len <= 16); // query.zig caps the DFS report
    try w.print("{{\"count\":{d},\"cycles\":[", .{cycles.len});
    for (cycles, 0..) |cyc, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeByte('[');
        for (cyc, 0..) |fi, k| {
            if (k > 0) try w.writeByte(',');
            try writeString(w, rt.g.str(rt.g.files[fi].path));
        }
        try w.writeByte(']');
    }
    try w.writeAll("]}\n");
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

/// {"limit":30,"total":N,"truncated":bool,"dead":[ref…]}
pub fn emitDead(w: *std.Io.Writer, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    const limit = argsz.parseLimit(args, 30);
    var total: u32 = 0;
    var items: std.ArrayList(u32) = .empty;
    for (rt.g.symbols, 0..) |_, idx| {
        if (!findings.isDeadExport(rt, @intCast(idx))) continue;
        total += 1;
        if (items.items.len < limit) items.append(rt.alloc, @intCast(idx)) catch break;
    }
    try w.print("{{\"limit\":{d},\"total\":{d},\"truncated\":{s},\"dead\":", .{
        limit, total, if (total > items.items.len) "true" else "false",
    });
    std.debug.assert(items.items.len <= limit); // cap respected exactly
    std.debug.assert(total >= items.items.len); // items are a prefix of total
    try writeRefs(w, rt, items.items);
    try w.writeAll("}\n");
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

// ---------------------------------------------------------------- findings

fn writeCycleList(w: *std.Io.Writer, rt: *const query.Runtime, cycles: []const []const u32) !void {
    try w.writeByte('[');
    for (cycles, 0..) |cyc, i| {
        std.debug.assert(cyc.len >= 1); // a cycle has at least one file
        if (i > 0) try w.writeByte(',');
        try w.writeByte('[');
        for (cyc, 0..) |fi, k| {
            if (k > 0) try w.writeByte(',');
            try writeString(w, rt.g.str(rt.g.files[fi].path));
        }
        try w.writeByte(']');
    }
    try w.writeByte(']');
}

fn writeDeadSection(w: *std.Io.Writer, rt: *const query.Runtime, rep: findings.Report, limit: usize) !void {
    try w.print("{{\"total\":{d},\"items\":", .{rep.dead_total});
    try writeRefs(w, rt, rep.dead[0..@min(rep.dead.len, limit)]);
    try w.writeByte('}');
}

fn writeDupsSection(w: *std.Io.Writer, rt: *const query.Runtime, rep: findings.Report, limit: usize) !void {
    std.debug.assert(rep.dups.len <= findings.max_report); // detector cap
    try w.print("{{\"total\":{d},\"items\":[", .{rep.dup_total});
    var rows: usize = 0;
    for (rep.dups[0..@min(rep.dups.len, limit)], 0..) |d, i| {
        std.debug.assert(d.occurrences >= 2); // only real duplicates listed
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeString(w, d.name);
        try w.print(",\"occurrences\":{d},\"first\":", .{d.occurrences});
        try writeString(w, rt.g.str(rt.g.files[d.first_file].path));
        try w.writeAll(",\"other\":");
        try writeString(w, rt.g.str(rt.g.files[d.other_file].path));
        try w.writeByte('}');
        rows += 1;
    }
    std.debug.assert(rows == @min(rep.dups.len, limit)); // length matches limit
    try w.writeAll("]}");
}

fn writeGodFilesSection(w: *std.Io.Writer, rt: *const query.Runtime, rep: findings.Report, limit: usize) !void {
    std.debug.assert(rep.god_files.len <= 10); // detector cap
    std.debug.assert(rep.god_files.len <= rep.god_total); // items within total
    try w.print("{{\"total\":{d},\"items\":[", .{rep.god_total});
    var rows: usize = 0;
    for (rep.god_files[0..@min(rep.god_files.len, limit)], 0..) |fi, i| {
        std.debug.assert(fi < rt.g.files.len); // god files are file indices
        if (i > 0) try w.writeByte(',');
        const f = rt.g.files[fi];
        try w.writeAll("{\"path\":");
        try writeString(w, rt.g.str(f.path));
        try w.print(",\"symbols\":{d},\"lines\":{d}}}", .{ f.sym_count, f.lines });
        rows += 1;
    }
    std.debug.assert(rows == @min(rep.god_files.len, limit)); // length matches limit
    try w.writeAll("]}");
}

fn writeHubList(w: *std.Io.Writer, rt: *const query.Runtime, hubs: []const u32, key: []const u8, limit: usize) !void {
    std.debug.assert(std.mem.eql(u8, key, "callers") or std.mem.eql(u8, key, "callees"));
    try w.writeByte('[');
    var rows: usize = 0;
    for (hubs[0..@min(hubs.len, limit)], 0..) |idx, i| {
        std.debug.assert(idx < rt.g.symbols.len); // hub ids are live symbols
        if (i > 0) try w.writeByte(',');
        const score = if (std.mem.eql(u8, key, "callers"))
            rt.callersOf(idx).len
        else
            rt.calleesOf(idx).len;
        try w.writeAll("{\"name\":");
        try writeString(w, rt.g.str(rt.g.symbols[idx].name));
        try w.writeAll(",\"file\":");
        try writeString(w, rt.g.str(rt.g.files[rt.g.symbols[idx].file].path));
        try w.print(",\"{s}\":{d}}}", .{ key, score });
        rows += 1;
    }
    std.debug.assert(rows == @min(hubs.len, limit)); // length matches limit
    try w.writeByte(']');
}

fn writeBigFiles(w: *std.Io.Writer, rt: *const query.Runtime, big: []const u32, limit: usize) !void {
    try w.writeByte('[');
    var rows: usize = 0;
    for (big[0..@min(big.len, limit)], 0..) |fi, i| {
        std.debug.assert(fi < rt.g.files.len); // big files are file indices
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"path\":");
        try writeString(w, rt.g.str(rt.g.files[fi].path));
        try w.print(",\"lines\":{d}}}", .{rt.g.files[fi].lines});
        rows += 1;
    }
    std.debug.assert(rows == @min(big.len, limit)); // length matches limit
    try w.writeByte(']');
}

fn writeComponents(w: *std.Io.Writer, comps: []const []const u8, limit: usize) !void {
    try w.writeByte('[');
    for (comps[0..@min(comps.len, limit)], 0..) |c, i| {
        std.debug.assert(c.len > 0); // components are never empty names
        if (i > 0) try w.writeByte(',');
        try writeString(w, c);
    }
    try w.writeByte(']');
}

/// {"limit":20,"cycles":[…],"dead":{…},"dups":{…},"god_files":{…},
///  "big_files":[…],"hubs_in":[…],"hubs_out":[…],"no_test_components":[…]}
pub fn emitFindings(w: *std.Io.Writer, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    const limit = argsz.parseLimit(args, findings.max_report);
    const rep = findings.Report.compute(rt);
    try w.print("{{\"limit\":{d},\"cycles\":", .{limit});
    try writeCycleList(w, rt, rep.cycles[0..@min(rep.cycles.len, limit)]);
    try w.writeAll(",\"dead\":");
    try writeDeadSection(w, rt, rep, limit);
    try w.writeAll(",\"dups\":");
    try writeDupsSection(w, rt, rep, limit);
    try w.writeAll(",\"god_files\":");
    try writeGodFilesSection(w, rt, rep, limit);
    try w.writeAll(",\"big_files\":");
    try writeBigFiles(w, rt, rep.big_files, limit);
    try w.writeAll(",\"hubs_in\":");
    try writeHubList(w, rt, rep.hubs_in, "callers", limit);
    try w.writeAll(",\"hubs_out\":");
    try writeHubList(w, rt, rep.hubs_out, "callees", limit);
    try w.writeAll(",\"no_test_components\":");
    try writeComponents(w, rep.no_test_components, limit);
    try w.writeAll("}\n");
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

// ------------------------------------------------------------------- brief

fn writeTouchedFile(w: *std.Io.Writer, rt: *const query.Runtime, fi: u32) !void {
    std.debug.assert(fi < rt.g.files.len);
    const f = rt.g.files[fi];
    std.debug.assert(f.sym_start + f.sym_count <= rt.g.symbols.len); // span in bounds
    try w.writeAll("{\"path\":");
    try writeString(w, rt.g.str(f.path));
    try w.print(",\"symbols\":{d},\"lines\":{d},\"symbols_top\":[", .{ f.sym_count, f.lines });
    const top_end = f.sym_start + @min(f.sym_count, 5);
    std.debug.assert(@min(f.sym_count, 5) <= 5); // symbols_top caps at five
    for (rt.g.symbols[f.sym_start..top_end], 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"kind\":");
        try writeString(w, graph.Graph.kindName(s.kind));
        try w.writeAll(",\"name\":");
        try writeString(w, rt.g.str(s.name));
        try w.print(",\"line\":{d}}}", .{s.line});
    }
    try w.writeAll("]}");
}

/// god_file, cycle, no_tests — in that order — per touched file.
fn writeSignal(w: *std.Io.Writer, rt: *const query.Runtime, rep: findings.Report, touched: []const u32) !void {
    try w.writeByte('[');
    var first = true;
    for (touched) |fi| {
        std.debug.assert(fi < rt.g.files.len); // touched ids are file indices
        for (rep.god_files) |gf| {
            if (gf != fi) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"kind\":\"god_file\",\"path\":");
            try writeString(w, rt.g.str(rt.g.files[fi].path));
            try w.writeByte('}');
        }
        cycle: for (rep.cycles) |cyc| {
            for (cyc) |cf| {
                if (cf != fi) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try w.writeAll("{\"kind\":\"cycle\",\"path\":");
                try writeString(w, rt.g.str(rt.g.files[fi].path));
                try w.writeByte('}');
                continue :cycle;
            }
        }
        const comp = query.componentOf(rt.g.str(rt.g.files[fi].path));
        for (rep.no_test_components) |c| {
            if (!std.mem.eql(u8, c, comp)) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"kind\":\"no_tests\",\"component\":");
            try writeString(w, comp);
            try w.writeByte('}');
        }
    }
    try w.writeAll("]");
}

/// {"counts":{…},"changed":[…],"touched":[…],"signal":[…]}
pub fn emitBrief(w: *std.Io.Writer, alloc: std.mem.Allocator, io: std.Io, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    const diff_path = argsz.flagValue(args, "--diff") orelse {
        try writeUsage(w, "brief needs --diff <file>");
        return 2;
    };
    const content = std.Io.Dir.cwd().readFileAlloc(io, diff_path, alloc, .limited(8 * 1024 * 1024)) catch {
        try writeUsage(w, "cannot read the diff file");
        return 2;
    };
    const changed = try changedPaths(alloc, content);
    var touched: std.ArrayList(u32) = .empty;
    for (changed) |cp| {
        if (matchIndexedFile(rt, cp)) |fi| touched.append(rt.alloc, fi) catch break;
    }
    const rep = findings.Report.compute(rt);
    std.debug.assert(touched.items.len <= changed.len); // at most one hit per path
    try w.print("{{\"counts\":{{\"changed\":{d},\"indexed\":{d},\"files\":{d},\"symbols\":{d}}},\"changed\":[", .{
        changed.len, touched.items.len, rt.g.files.len, rt.g.symbols.len,
    });
    for (changed, 0..) |cp, i| {
        if (i > 0) try w.writeByte(',');
        try writeString(w, cp);
    }
    try w.writeAll("],\"touched\":[");
    for (touched.items, 0..) |fi, i| {
        if (i > 0) try w.writeByte(',');
        try writeTouchedFile(w, rt, fi);
    }
    try w.writeAll("],\"signal\":");
    try writeSignal(w, rt, rep, touched.items);
    try w.writeAll("}\n"); // writeSignal closes its own array
    endLine(w); // emit contract: non-empty, one trailing newline
    return 0;
}

/// Changed paths of a unified diff (`+++ b/` lines), trimmed, deduped, in
/// order of appearance. Shared by the text and JSON brief emitters.
pub fn changedPaths(alloc: std.mem.Allocator, content: []const u8) ![][]const u8 {
    var changed: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        var p: ?[]const u8 = null;
        if (std.mem.startsWith(u8, line, "+++ b/")) {
            p = line[6..];
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            p = line[4..];
        }
        const raw = p orelse continue;
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "/dev/null")) continue;
        var dup = false;
        for (changed.items) |c| {
            if (std.mem.eql(u8, c, trimmed)) {
                dup = true;
                break;
            }
        }
        if (!dup) changed.append(alloc, trimmed) catch break;
        std.debug.assert(changed.items.len <= content.len); // one entry max per line
    }
    return changed.items;
}

/// Exact or suffix match of a changed path against indexed files.
pub fn matchIndexedFile(rt: *const query.Runtime, cp: []const u8) ?u32 {
    std.debug.assert(cp.len > 0);
    for (rt.g.files, 0..) |f, i| {
        const fp = rt.g.str(f.path);
        if (std.mem.eql(u8, fp, cp) or std.mem.endsWith(u8, fp, cp) or std.mem.endsWith(u8, cp, fp)) {
            return @intCast(i);
        }
    }
    return null;
}

// ------------------------------------------------------------------ tests

test "writeString escapes quotes, backslash and control characters" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeString(&w, "a\"b\\c\nd\re\tf\x01");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\re\\tf\\u0001\"", w.buffered());
}

test "writeString keeps plain text and utf-8 bytes verbatim" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeString(&w, "plain/üñí");
    try std.testing.expectEqualStrings("\"plain/üñí\"", w.buffered());
}

test "emitQuery stays consistent past the search cap" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = builder.Builder.init(&arena) catch return error.SkipZigTest;
    const f = try b.addFile("gen.zig", 1, 10, 100);
    for (0..600) |k| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "gen{d:0>4}", .{k});
        const line: u32 = @intCast(k + 1);
        _ = try b.addSymbol(.{ .name = try b.intern(name), .file = f, .line = line, .line_end = line, .kind = 0, .flags = 0 });
    }
    const rt = try query.Runtime.init(&arena, b.view());
    var slab: [1 << 20]u8 = undefined;
    var argv = [_][]const u8{ "gen*", "--limit", "501" };
    var a: argsz.Args = .{ .items = &argv };
    var w = std.Io.Writer.fixed(&slab);
    const rc = try emitQuery(&w, &rt, &a);
    try std.testing.expectEqual(@as(u8, 0), rc);
    const out = w.buffered();
    std.debug.assert(out.len > 0);
    // 600 true matches, but rows stop at the 500-result search cap
    const needle_total = "\"total\":600";
    try std.testing.expect(std.mem.indexOf(u8, out, needle_total) != null);
    try std.testing.expectEqual(@as(usize, query.max_search_results), std.mem.count(u8, out, "\"kind\""));
    endLine(&w);
}
