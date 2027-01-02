//! Command-line surface for urig. Every handler writes human-readable text
//! to the process stdout writer; the same query engine backs MCP and HTTP.

const std = @import("std");
const graph = @import("graph.zig");
const format = @import("format.zig");
const memory = @import("memory.zig");
const builder = @import("builder.zig");
const extract = @import("extract.zig");
const lang = @import("lang.zig");
const query = @import("query.zig");
const findings = @import("findings.zig");
const server = @import("server.zig");
const mcp = @import("mcp.zig");
const json = @import("json.zig");
/// Argument plumbing lives in args.zig so json.zig can share it without a
/// circular import; handlers call it directly (`argsz.` prefix).
const argsz = @import("args.zig");

pub const version = "0.1.0";
pub const default_graph_rel = ".urig/graph.urig";
pub const default_port: u16 = 8787;

pub const App = struct {
    arena: *memory.FixedArena,
    alloc: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    env_graph: ?[]const u8 = null,
    /// Set by the MCP server so tool calls reuse its already-loaded runtime.
    preloaded: ?*query.Runtime = null,
};

pub fn helpText() []const u8 {
    return
    \\urig — Universal Repository Intelligence Graph
    \\
    \\USAGE
    \\  urig <command> [options] [path]
    \\
    \\INDEXING
    \\  index [path] [-o FILE] [--include-hidden]
    \\                             Build the graph (default .urig/graph.urig);
    \\                             --include-hidden also descends into dot-directories
    \\  status [path]              Graph statistics and health
    \\
    \\QUERIES (path defaults to .urig/graph.urig; env URIG_GRAPH overrides)
    \\  overview [path]            L0: counts, components, worst findings
    \\  files [--limit N] [path]   Indexed files
    \\  query <pattern> [--limit N] [path]   Search symbols (* wildcard ok)
    \\  node <name> [path]         Symbol details + callers/callees
    \\  callers <name> [path]      Symbols that call <name>
    \\  callees <name> [path]      Symbols <name> calls
    \\  impact <name> [--limit N] [path]   What changing <name> affects
    \\  trace <a> <b> [path]       Shortest call path a -> b
    \\  cycles [path]              Import cycles
    \\  dead [--limit N] [path]    Exported functions with zero callers
    \\  findings [--limit N] [path] Design problems (cycles, dead, hubs, ...)
    \\  brief --diff <file> [path] Review orientation for a unified diff
    \\
    \\  Every query verb above accepts --json for deterministic JSON output
    \\  (same shape as tests/golden/*.json).
    \\
    \\SURFACES
    \\  serve [--host H] [--port N] [path]  HTTP API + WebUI (default 127.0.0.1:8787)
    \\  mcp [path]                 MCP server over stdio (JSON-RPC 2.0)
    \\  version | --version        Print version
    \\  help                       This text
    \\
    ;
}

pub fn run(app: *App, argv: []const []const u8) !u8 {
    // argv[0] is the program name
    if (argv.len <= 1) {
        try app.out.writeAll(helpText());
        return 0;
    }
    const cmd = argv[1];
    var args: argsz.Args = .{ .items = if (argv.len > 2) argv[2..] else &.{} };

    // `--json` exists only on the ten query verbs; every other command
    // refuses loudly instead of silently ignoring the flag.
    if (argsz.hasFlag(&args, "--json") and !isJsonVerb(cmd)) {
        try app.out.print("error: --json is not supported for `{s}`\n", .{cmd});
        return 2;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try app.out.writeAll(helpText());
        return 0;
    }
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        try app.out.print("urig {s}\n", .{version});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "index")) return cmdIndex(app, &args);
    if (std.mem.eql(u8, cmd, "serve")) return cmdServe(app, &args);
    if (std.mem.eql(u8, cmd, "mcp")) return cmdMcp(app, &args);

    // Query commands: need a graph.
    const g = loadGraph(app, argsz.lastPathArg(&args, cmd)) catch |err| {
        try app.out.print("error: cannot load graph ({t}). Run `urig index <path>` first or pass the graph path.\n", .{err});
        return 2;
    };
    var rt = query.Runtime.init(app.arena, g) catch {
        try app.out.writeAll("error: out of arena memory while building query indices\n");
        return 2;
    };

    if (argsz.hasFlag(&args, "--json")) return jsonCommand(app, &rt, cmd, &args);
    if (std.mem.eql(u8, cmd, "status")) return cmdStatus(app, &rt);
    if (std.mem.eql(u8, cmd, "overview")) return cmdOverview(app, &rt);
    if (std.mem.eql(u8, cmd, "files")) return cmdFiles(app, &rt, &args);
    if (std.mem.eql(u8, cmd, "query") or std.mem.eql(u8, cmd, "search")) return cmdQuery(app, &rt, &args);
    if (std.mem.eql(u8, cmd, "node")) return cmdNode(app, &rt, &args);
    if (std.mem.eql(u8, cmd, "callers")) return cmdCallers(app, &rt, &args, true);
    if (std.mem.eql(u8, cmd, "callees")) return cmdCallers(app, &rt, &args, false);
    if (std.mem.eql(u8, cmd, "impact")) return cmdImpact(app, &rt, &args);
    if (std.mem.eql(u8, cmd, "trace")) return cmdTrace(app, &rt, &args);
    if (std.mem.eql(u8, cmd, "cycles")) return cmdCycles(app, &rt);
    if (std.mem.eql(u8, cmd, "dead")) return cmdDead(app, &rt, &args);
    if (std.mem.eql(u8, cmd, "findings")) return cmdFindings(app, &rt, &args);
    if (std.mem.eql(u8, cmd, "brief")) return cmdBrief(app, &rt, &args);

    try app.out.print("error: unknown command `{s}`. Run `urig help`.\n", .{cmd});
    return 2;
}

/// Dispatch a query command against an already-loaded runtime (MCP path).
/// No graph loading, no argument-path resolution: the server owns both.
pub fn runHandler(app: *App, argv: []const []const u8) !u8 {
    const rt = app.preloaded orelse return error.NoPreloadedGraph;
    const cmd = argv[1];
    var args: argsz.Args = .{ .items = if (argv.len > 2) argv[2..] else &.{} };
    if (std.mem.eql(u8, cmd, "status")) return cmdStatus(app, rt);
    if (std.mem.eql(u8, cmd, "overview")) return cmdOverview(app, rt);
    if (std.mem.eql(u8, cmd, "files")) return cmdFiles(app, rt, &args);
    if (std.mem.eql(u8, cmd, "query")) return cmdQuery(app, rt, &args);
    if (std.mem.eql(u8, cmd, "node")) return cmdNode(app, rt, &args);
    if (std.mem.eql(u8, cmd, "callers")) return cmdCallers(app, rt, &args, true);
    if (std.mem.eql(u8, cmd, "callees")) return cmdCallers(app, rt, &args, false);
    if (std.mem.eql(u8, cmd, "impact")) return cmdImpact(app, rt, &args);
    if (std.mem.eql(u8, cmd, "trace")) return cmdTrace(app, rt, &args);
    if (std.mem.eql(u8, cmd, "cycles")) return cmdCycles(app, rt);
    if (std.mem.eql(u8, cmd, "dead")) return cmdDead(app, rt, &args);
    if (std.mem.eql(u8, cmd, "findings")) return cmdFindings(app, rt, &args);
    if (std.mem.eql(u8, cmd, "brief")) return cmdBrief(app, rt, &args);
    return error.UnknownCommand;
}

/// The verbs that accept `--json`.
fn isJsonVerb(cmd: []const u8) bool {
    const verbs = [_][]const u8{ "query", "search", "node", "callers", "callees", "impact", "trace", "cycles", "dead", "findings", "brief" };
    std.debug.assert(verbs.len == 11); // ten verbs plus the query alias
    for (verbs) |v| {
        if (std.mem.eql(u8, v, cmd)) return true;
    }
    return false;
}

/// `urig <verb> --json …`: deterministic JSON on stdout for the ten query
/// verbs; anything else refuses with exit 2. Valueless flag by design.
fn jsonCommand(app: *App, rt: *const query.Runtime, cmd: []const u8, args: *argsz.Args) !u8 {
    std.debug.assert(cmd.len > 0);
    std.debug.assert(isJsonVerb(cmd)); // run() gated before dispatch
    if (std.mem.eql(u8, cmd, "query") or std.mem.eql(u8, cmd, "search")) return json.emitQuery(app.out, rt, args);
    if (std.mem.eql(u8, cmd, "node")) return json.emitNode(app.out, rt, args);
    if (std.mem.eql(u8, cmd, "callers")) return json.emitRefs(app.out, rt, args, true);
    if (std.mem.eql(u8, cmd, "callees")) return json.emitRefs(app.out, rt, args, false);
    if (std.mem.eql(u8, cmd, "impact")) return json.emitImpact(app.out, rt, args);
    if (std.mem.eql(u8, cmd, "trace")) return json.emitTrace(app.out, rt, args);
    if (std.mem.eql(u8, cmd, "cycles")) return json.emitCycles(app.out, rt);
    if (std.mem.eql(u8, cmd, "dead")) return json.emitDead(app.out, rt, args);
    if (std.mem.eql(u8, cmd, "findings")) return json.emitFindings(app.out, rt, args);
    if (std.mem.eql(u8, cmd, "brief")) return json.emitBrief(app.out, app.alloc, app.io, rt, args);
    try app.out.print("error: --json is not supported for `{s}`\n", .{cmd});
    return 2;
}

/// Resolve the graph path from an optional argument / env / default.
pub fn resolveGraphPath(app: *App, arg: ?[]const u8) ![]const u8 {
    if (arg) |p| {
        // A regular file that opens directly is the graph itself. Directories
        // open successfully on Linux, so the kind must be checked explicitly.
        if (std.Io.Dir.cwd().openFile(app.io, p, .{})) |f| {
            const is_dir = if (f.stat(app.io)) |st| st.kind == .directory else |_| false;
            f.close(app.io);
            if (!is_dir) return p;
        } else |_| {}
        const joined = try std.fmt.allocPrint(app.alloc, "{s}/{s}", .{ p, default_graph_rel });
        return joined;
    }
    if (app.env_graph) |g| return g;
    return default_graph_rel;
}

pub fn loadGraph(app: *App, arg: ?[]const u8) !graph.Graph {
    const gpath = try resolveGraphPath(app, arg);
    const f = try std.Io.Dir.cwd().openFile(app.io, gpath, .{});
    defer f.close(app.io);
    const st = try f.stat(app.io);
    if (st.size < format.header_size) return error.Truncated;
    if (st.size > 8 * 1024 * 1024 * 1024) return error.Corrupt;
    const mapped = try std.posix.mmap(
        null,
        @intCast(st.size),
        .{ .READ = true },
        .{ .TYPE = .PRIVATE },
        f.handle,
        0,
    );
    // The mapping is intentionally kept for the process lifetime: graph
    // slices point into it and the OS reclaims it at exit (zero allocations).
    return format.view(mapped);
}

// ------------------------------------------------------------------ index

fn cmdIndex(app: *App, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    const root = if (npos >= 1) pos[0] else ".";
    const explicit_out = argsz.flagValue(args, "-o") orelse argsz.flagValue(args, "--output");
    // Valueless boolean flag: it consumes no value and must NOT join
    // `value_flags`, or the argument after it would be swallowed as its
    // value by argsz.positionals()/argsz.lastPathArg().
    const include_hidden = argsz.hasFlag(args, "--include-hidden");

    var b = builder.Builder.init(app.arena) catch {
        try app.out.writeAll("error: out of arena memory allocating the builder\n");
        return 2;
    };
    var stats: extract.ScanStats = .{};
    extract.scan(app.arena, app.io, root, include_hidden, &b, &stats) catch |err| {
        try app.out.print("error: scan failed ({t})\n", .{err});
        return 1;
    };
    b.addMeta("generator", "urig " ++ version) catch {};
    b.addMeta("schema", "urig2") catch {};
    if (b.addMeta("root", root)) |_| {} else |_| {}

    const out_path = explicit_out orelse try std.fmt.allocPrint(app.alloc, "{s}/.urig/graph.urig", .{root});
    if (std.fs.path.dirname(out_path)) |dir| {
        if (dir.len > 0) std.Io.Dir.cwd().createDirPath(app.io, dir) catch |err| {
            try app.out.print("error: cannot create output directory `{s}` ({t})\n", .{ dir, err });
            return 1;
        };
    }
    const file = std.Io.Dir.cwd().createFile(app.io, out_path, .{ .truncate = true }) catch |err| {
        try app.out.print("error: cannot write `{s}` ({t})\n", .{ out_path, err });
        return 1;
    };
    const gv = b.view();
    format.write(file, app.io, &gv) catch |err| {
        file.close(app.io);
        try app.out.print("error: write failed ({t})\n", .{err});
        return 1;
    };
    file.close(app.io);

    // fallback suffix lives on the SAME stats line, printed only when
    // non-zero, so the normal output is byte-identical to the pre-guard era
    try app.out.print("indexed {d} files ({d} unknown skipped, {d} unreadable, {d} directories excluded), {d} symbols, {d} calls, {d} imports", .{
        stats.files_indexed, stats.files_unknown, stats.files_skipped, stats.dirs_excluded,
        gv.symbols.len,      gv.edges.len,        gv.imports.len,
    });
    if (stats.files_structural_fallback > 0) {
        try app.out.print(", {d} Zig files indexed structurally", .{stats.files_structural_fallback});
    }
    try app.out.writeAll("\n");
    try app.out.print("wrote {s}\n", .{out_path});

    // Findings preview: the immediate payoff of indexing.
    var rt = query.Runtime.init(app.arena, gv) catch return 0;
    const rep = findings.Report.compute(&rt);
    try app.out.print("findings: {d} cycle(s), {d} dead export(s), {d} dup name(s), {d} god file(s), {d} component(s) without tests\n", .{
        rep.cycles.len, rep.dead_total, rep.dup_total, rep.god_total, rep.no_test_components.len,
    });
    return 0;
}

// ----------------------------------------------------------------- status

pub fn cmdStatus(app: *App, rt: *const query.Runtime) !u8 {
    const g = &rt.g;
    try app.out.writeAll("urig graph\n");
    try app.out.print("  files:    {d}\n", .{g.files.len});
    try app.out.print("  symbols:  {d}\n", .{g.symbols.len});
    try app.out.print("  calls:    {d}\n", .{g.edges.len});
    try app.out.print("  imports:  {d}\n", .{g.imports.len});
    try app.out.print("  strings:  {d} bytes\n", .{g.strings.len});
    if (g.metaValue("generator")) |v| try app.out.print("  generator: {s}\n", .{v});
    if (g.metaValue("root")) |v| try app.out.print("  root:      {s}\n", .{v});
    if (g.metaValue("indexed_at")) |v| try app.out.print("  indexed_at: {s}\n", .{v});
    return 0;
}

// --------------------------------------------------------------- overview

pub fn cmdOverview(app: *App, rt: *const query.Runtime) !u8 {
    const g = &rt.g;
    try app.out.print("urig — {d} files, {d} symbols, {d} calls, {d} imports\n", .{
        g.files.len, g.symbols.len, g.edges.len, g.imports.len,
    });

    // language breakdown
    var lang_counts: [64]u32 = @splat(0);
    for (g.files) |f| {
        if (f.lang < lang_counts.len) lang_counts[f.lang] += 1;
    }
    try app.out.writeAll("languages:");
    for (lang_counts, 0..) |c, id| {
        if (c == 0) continue;
        const name = langNameOf(@intCast(id));
        try app.out.print(" {s}={d}", .{ name, c });
    }
    try app.out.writeAll("\n");

    // components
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
        } else {
            comps.append(app.alloc, .{ .name = cname, .files = 1, .symbols = f.sym_count }) catch break;
        }
    }
    // top components by symbol count (partial selection, bounded)
    const cap = @min(comps.items.len, 15);
    const shown = app.alloc.alloc(bool, comps.items.len) catch return 0;
    @memset(shown, false);
    try app.out.print("components ({d}):\n", .{comps.items.len});
    var k: usize = 0;
    while (k < cap) : (k += 1) {
        var best: usize = 0;
        var best_n: u32 = 0;
        var found = false;
        for (comps.items, 0..) |c, i| {
            if (shown[i]) continue;
            if (c.symbols + c.files > best_n) {
                best_n = c.symbols + c.files;
                best = i;
                found = true;
            }
        }
        if (!found) break;
        shown[best] = true;
        const c = comps.items[best];
        try app.out.print("  {s:<32} files={d:<5} symbols={d}\n", .{ c.name, c.files, c.symbols });
    }
    if (comps.items.len > cap) try app.out.print("  … {d} more\n", .{comps.items.len - cap});

    const rep = findings.Report.compute(rt);
    try app.out.print("findings: {d} cycle(s), {d} dead export(s), {d} dup name(s), {d} god file(s), {d} component(s) without tests\n", .{
        rep.cycles.len, rep.dead_total, rep.dup_total, rep.god_total, rep.no_test_components.len,
    });
    if (rep.god_files.len > 0) {
        try app.out.writeAll("god files:\n");
        for (rep.god_files) |fi| {
            const f = g.files[fi];
            try app.out.print("  {s:<48} symbols={d} lines={d}\n", .{ g.str(f.path), f.sym_count, f.lines });
        }
    }
    if (rep.cycles.len > 0) {
        try app.out.writeAll("cycles:\n");
        for (rep.cycles) |cyc| {
            for (cyc, 0..) |fi, i| {
                if (i > 0) try app.out.writeAll(" -> ");
                try app.out.writeAll(g.str(g.files[fi].path));
            }
            try app.out.writeAll("\n");
        }
    }
    return 0;
}

fn langNameOf(id: u8) []const u8 {
    for (lang.specs) |*s| {
        if (@backingInt(s.id) == id) return s.name;
    }
    return "unknown";
}

// ------------------------------------------------------------------ files

pub fn cmdFiles(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    const limit = argsz.parseLimit(args, 100);
    const g = &rt.g;
    try app.out.print("files ({d}):\n", .{g.files.len});
    for (g.files, 0..) |f, i| {
        if (i >= limit) break;
        try app.out.print("  {s:<10} {d:<6} {d:<5} {s}\n", .{
            langNameOf(f.lang), f.lines, f.sym_count, g.str(f.path),
        });
    }
    if (g.files.len > limit) try app.out.print("… {d} more\n", .{g.files.len - limit});
    return 0;
}

// ------------------------------------------------------------------ query

pub fn cmdQuery(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try app.out.writeAll("usage: urig query <pattern> [--limit N] [path]\n");
        return 2;
    }
    const pattern = pos[0];
    const limit = argsz.parseLimit(args, 50);
    const res = rt.search(pattern, limit);
    for (res) |idx| try printSymbolLine(app, rt, idx);
    if (res.len == 0) {
        try app.out.print("no symbols match `{s}`\n", .{pattern});
    } else {
        try app.out.print("{d} result(s)\n", .{res.len});
    }
    return 0;
}

fn printSymbolLine(app: *App, rt: *const query.Runtime, idx: u32) !void {
    const s = rt.g.symbols[idx];
    try app.out.print("  {s:<8} {s:<40} {s}:{d}\n", .{
        graph.Graph.kindName(s.kind), rt.g.str(s.name), rt.g.str(rt.g.files[s.file].path), s.line,
    });
}

// ------------------------------------------------------------------- node

pub fn cmdNode(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try app.out.writeAll("usage: urig node <name> [path]\n");
        return 2;
    }
    const idx = rt.findSymbol(pos[0]) orelse {
        try app.out.print("no symbol matches `{s}`\n", .{pos[0]});
        return 1;
    };
    const s = rt.g.symbols[idx];
    try app.out.print("{s}  {s}\n", .{ graph.Graph.kindName(s.kind), rt.g.str(s.name) });
    try app.out.print("  at {s}:{d}  flags=", .{ rt.g.str(rt.g.files[s.file].path), s.line });
    try writeFlagWords(app.out, s.flags);
    try app.out.writeAll("\n");
    if (s.parent != graph.no_parent) try printScope(app, rt, s.parent);
    if (rt.g.str(s.sig).len > 0) try app.out.print("  sig: {s}\n", .{rt.g.str(s.sig)});
    const callers = rt.callersOf(idx);
    try app.out.print("  callers ({d}):\n", .{callers.len});
    for (callers[0..@min(callers.len, 20)]) |c| try printRef(app, rt, c);
    const callees = rt.calleesOf(idx);
    try app.out.print("  callees ({d}):\n", .{callees.len});
    for (callees[0..@min(callees.len, 20)]) |c| try printRef(app, rt, c);
    if (s.flags & graph.SymbolFlags.container != 0) try printMembers(app, rt, idx);
    return 0;
}

/// The same flag set the JSON surface lists, space-separated text form.
fn writeFlagWords(w: *std.Io.Writer, flags: u8) !void {
    const known: u8 = graph.SymbolFlags.exported | graph.SymbolFlags.is_test |
        graph.SymbolFlags.generated | graph.SymbolFlags.container |
        graph.SymbolFlags.entrypoint;
    std.debug.assert(flags & ~known == 0); // no unknown bits reach the text
    const ordered = [_]struct { bit: u8, name: []const u8 }{
        .{ .bit = graph.SymbolFlags.exported, .name = "exported" },
        .{ .bit = graph.SymbolFlags.is_test, .name = "test" },
        .{ .bit = graph.SymbolFlags.generated, .name = "generated" },
        .{ .bit = graph.SymbolFlags.container, .name = "container" },
        .{ .bit = graph.SymbolFlags.entrypoint, .name = "entrypoint" },
    };
    std.debug.assert(ordered.len == 5); // same five bits as json.writeFlags
    var words: usize = 0;
    for (ordered) |f| {
        if (flags & f.bit == 0) continue;
        if (words > 0) try w.writeByte(' ');
        try w.writeAll(f.name);
        words += 1;
    }
    if (words == 0) try w.writeAll("none");
    std.debug.assert(words <= ordered.len); // never more words than bits
}

/// The symbol's enclosing container: name plus its location.
fn printScope(app: *App, rt: *const query.Runtime, parent: u32) !void {
    std.debug.assert(parent < rt.g.symbols.len);
    const p = rt.g.symbols[parent];
    try app.out.print("  scope: {s} ({s}:{d})\n", .{
        rt.g.str(p.name), rt.g.str(rt.g.files[p.file].path), p.line,
    });
}

/// Container members: children whose parent is `idx`, capped at 20 shown.
fn printMembers(app: *App, rt: *const query.Runtime, idx: u32) !void {
    var count: usize = 0;
    for (rt.g.symbols, 0..) |s, i| {
        if (s.parent == idx and i != idx) count += 1;
    }
    try app.out.print("  members ({d}):\n", .{count});
    var shown: usize = 0;
    for (rt.g.symbols, 0..) |s, i| {
        if (s.parent != idx or i == idx) continue;
        if (shown >= 20) break;
        try printRef(app, rt, @intCast(i));
        shown += 1;
    }
}

fn printRef(app: *App, rt: *const query.Runtime, idx: u32) !void {
    const s = rt.g.symbols[idx];
    try app.out.print("    {s}  ({s}:{d})\n", .{
        rt.g.str(s.name), rt.g.str(rt.g.files[s.file].path), s.line,
    });
}

// -------------------------------------------------------- callers / callees

pub fn cmdCallers(app: *App, rt: *const query.Runtime, args: *argsz.Args, incoming: bool) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try app.out.print("usage: urig {s} <name> [path]\n", .{if (incoming) "callers" else "callees"});
        return 2;
    }
    const idx = rt.findSymbol(pos[0]) orelse {
        try app.out.print("no symbol matches `{s}`\n", .{pos[0]});
        return 1;
    };
    const refs = if (incoming) rt.callersOf(idx) else rt.calleesOf(idx);
    try app.out.print("{s} of {s} ({d}):\n", .{ if (incoming) "callers" else "callees", rt.g.str(rt.g.symbols[idx].name), refs.len });
    for (refs[0..@min(refs.len, 50)]) |r| try printRef(app, rt, r);
    return 0;
}

// ----------------------------------------------------------------- impact

pub fn cmdImpact(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos == 0) {
        try app.out.writeAll("usage: urig impact <name> [--limit N] [path]\n");
        return 2;
    }
    const idx = rt.findSymbol(pos[0]) orelse {
        try app.out.print("no symbol matches `{s}`\n", .{pos[0]});
        return 1;
    };
    const limit = argsz.parseLimit(args, 50);
    const res = rt.impact(idx).refs;
    try app.out.print("changing {s} affects {d} symbol(s):\n", .{ rt.g.str(rt.g.symbols[idx].name), res.len });
    for (res[0..@min(res.len, limit)]) |r| try printSymbolLine(app, rt, r);
    if (res.len > limit) try app.out.print("… {d} more\n", .{res.len - limit});
    return 0;
}

// ------------------------------------------------------------------ trace

pub fn cmdTrace(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    if (npos < 2) {
        try app.out.writeAll("usage: urig trace <a> <b> [path]\n");
        return 2;
    }
    const a = rt.findSymbol(pos[0]) orelse {
        try app.out.print("no symbol matches `{s}`\n", .{pos[0]});
        return 1;
    };
    const b = rt.findSymbol(pos[1]) orelse {
        try app.out.print("no symbol matches `{s}`\n", .{pos[1]});
        return 1;
    };
    const path = rt.trace(a, b);
    if (path.len == 0) {
        try app.out.print("no call path from {s} to {s}\n", .{ rt.g.str(rt.g.symbols[a].name), rt.g.str(rt.g.symbols[b].name) });
        return 1;
    }
    for (path, 0..) |idx, i| {
        if (i > 0) try app.out.writeAll(" -> ");
        const s = rt.g.symbols[idx];
        try app.out.print("{s} ({s}:{d})", .{ rt.g.str(s.name), rt.g.str(rt.g.files[s.file].path), s.line });
    }
    try app.out.writeAll("\n");
    return 0;
}

// ---------------------------------------------------------- cycles/dead/...

pub fn cmdCycles(app: *App, rt: *const query.Runtime) !u8 {
    const cycles = rt.cycles();
    if (cycles.len == 0) {
        try app.out.writeAll("no import cycles\n");
        return 0;
    }
    try app.out.print("import cycles ({d}):\n", .{cycles.len});
    for (cycles, 0..) |cyc, i| {
        try app.out.print("{d}. ", .{i + 1});
        for (cyc, 0..) |fi, k| {
            if (k > 0) try app.out.writeAll(" -> ");
            try app.out.writeAll(rt.g.str(rt.g.files[fi].path));
        }
        try app.out.writeAll("\n");
    }
    return 0;
}

pub fn cmdDead(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    const limit = argsz.parseLimit(args, 30);
    var total: u32 = 0;
    var shown: usize = 0;
    for (rt.g.symbols, 0..) |_, idx| {
        if (!findings.isDeadExport(rt, @intCast(idx))) continue;
        total += 1;
        if (shown < limit) {
            try printSymbolLine(app, rt, @intCast(idx));
            shown += 1;
        }
    }
    try app.out.print("dead exports: {d}\n", .{total});
    if (total > limit) try app.out.print("… {d} more\n", .{total - limit});
    return 0;
}

pub fn cmdFindings(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    const limit = argsz.parseLimit(args, findings.max_report);
    const rep = findings.Report.compute(rt);
    const g = &rt.g;

    try app.out.print("cycles: {d}\n", .{rep.cycles.len});
    for (rep.cycles[0..@min(rep.cycles.len, limit)]) |cyc| {
        try app.out.writeAll("  ");
        for (cyc, 0..) |fi, i| {
            if (i > 0) try app.out.writeAll(" -> ");
            try app.out.writeAll(g.str(g.files[fi].path));
        }
        try app.out.writeAll("\n");
    }
    try app.out.print("dead exports: {d}\n", .{rep.dead_total});
    for (rep.dead[0..@min(rep.dead.len, limit)]) |idx| try printSymbolLine(app, rt, idx);
    try app.out.print("duplicate symbol names: {d}\n", .{rep.dup_total});
    for (rep.dups[0..@min(rep.dups.len, limit)]) |d| {
        try app.out.print("  {s}  x{d}  ({s} | {s})\n", .{
            d.name, d.occurrences, g.str(g.files[d.first_file].path), g.str(g.files[d.other_file].path),
        });
    }
    try app.out.print("god files: {d}\n", .{rep.god_total});
    for (rep.god_files[0..@min(rep.god_files.len, limit)]) |fi| {
        try app.out.print("  {s}  symbols={d} lines={d}\n", .{ g.str(g.files[fi].path), g.files[fi].sym_count, g.files[fi].lines });
    }
    try app.out.print("big files (>2000 lines): {d}\n", .{rep.big_files.len});
    for (rep.big_files[0..@min(rep.big_files.len, limit)]) |fi| {
        try app.out.print("  {s}  lines={d}\n", .{ g.str(g.files[fi].path), g.files[fi].lines });
    }
    try app.out.print("hubs by fan-in:\n", .{});
    for (rep.hubs_in[0..@min(rep.hubs_in.len, limit)]) |idx| {
        try app.out.print("  {s}  callers={d}\n", .{ g.str(g.symbols[idx].name), rt.callersOf(idx).len });
    }
    try app.out.print("hubs by fan-out:\n", .{});
    for (rep.hubs_out[0..@min(rep.hubs_out.len, limit)]) |idx| {
        try app.out.print("  {s}  callees={d}\n", .{ g.str(g.symbols[idx].name), rt.calleesOf(idx).len });
    }
    try app.out.print("components without tests: {d}\n", .{rep.no_test_components.len});
    for (rep.no_test_components[0..@min(rep.no_test_components.len, limit)]) |c| {
        try app.out.print("  {s}\n", .{c});
    }
    return 0;
}

// ------------------------------------------------------------------ brief

pub fn cmdBrief(app: *App, rt: *const query.Runtime, args: *argsz.Args) !u8 {
    const diff_path = argsz.flagValue(args, "--diff") orelse {
        try app.out.writeAll("usage: urig brief --diff <file> [path]\n");
        return 2;
    };
    const content = std.Io.Dir.cwd().readFileAlloc(app.io, diff_path, app.alloc, .limited(8 * 1024 * 1024)) catch |err| {
        try app.out.print("error: cannot read diff `{s}` ({t})\n", .{ diff_path, err });
        return 1;
    };
    const g = &rt.g;
    const changed = try json.changedPaths(app.alloc, content);
    if (changed.len == 0) {
        try app.out.writeAll("brief: no changed files found in diff\n");
        return 0;
    }

    // map changed paths to indexed files (exact or suffix match)
    var touched: std.ArrayList(u32) = .empty;
    for (changed) |cp| {
        if (json.matchIndexedFile(rt, cp)) |h| touched.append(app.alloc, h) catch break;
    }

    const rep = findings.Report.compute(rt);
    try app.out.print("brief — {d} changed path(s), {d} indexed of {d} files, {d} symbols\n", .{
        changed.len, touched.items.len, g.files.len, g.symbols.len,
    });
    try app.out.writeAll("touched files:\n");
    for (touched.items[0..@min(touched.items.len, 15)]) |fi| {
        const f = g.files[fi];
        try app.out.print("  {s}  ({d} symbols, {d} lines)\n", .{ g.str(f.path), f.sym_count, f.lines });
        var shown: usize = 0;
        for (g.symbols[f.sym_start .. f.sym_start + f.sym_count]) |s| {
            if (shown >= 5) break;
            try app.out.print("      {s} {s}:{d}\n", .{ graph.Graph.kindName(s.kind), g.str(s.name), s.line });
            shown += 1;
        }
    }
    // which touched files are flagged by findings?
    var notes: u32 = 0;
    try app.out.writeAll("signal:\n");
    for (touched.items) |fi| {
        for (rep.god_files) |gf| {
            if (gf == fi) {
                try app.out.print("  WARN god file: {s} ({d} symbols)\n", .{ g.str(g.files[fi].path), g.files[fi].sym_count });
                notes += 1;
            }
        }
        for (rep.cycles) |cyc| {
            for (cyc) |cf| {
                if (cf == fi) {
                    try app.out.print("  WARN touches an import cycle: {s}\n", .{g.str(g.files[fi].path)});
                    notes += 1;
                    break;
                }
            }
        }
        const comp = query.componentOf(g.str(g.files[fi].path));
        for (rep.no_test_components) |c| {
            if (std.mem.eql(u8, c, comp)) {
                try app.out.print("  NOTE component has no tests: {s}\n", .{c});
                notes += 1;
            }
        }
        if (notes > 20) break;
    }
    if (notes == 0) try app.out.writeAll("  no structural warnings on touched files\n");
    return 0;
}

// ----------------------------------------------------------- serve and mcp

fn cmdServe(app: *App, args: *argsz.Args) !u8 {
    const port_str = argsz.flagValue(args, "--port");
    const port: u16 = if (port_str) |p| std.fmt.parseInt(u16, p, 10) catch default_port else default_port;
    const host: []const u8 = argsz.flagValue(args, "--host") orelse "127.0.0.1";
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    const path_arg = if (npos >= 1) pos[0] else argsz.lastPathArg(args, "serve");
    const g = try loadGraph(app, path_arg);
    var rt = try query.Runtime.init(app.arena, g);
    return server.run(app.arena, app.io, app.out, &rt, host, port);
}

fn cmdMcp(app: *App, args: *argsz.Args) !u8 {
    var pos: [8][]const u8 = undefined;
    const npos = argsz.positionals(args, &pos);
    const path_arg = if (npos >= 1) pos[0] else argsz.lastPathArg(args, "mcp");
    const g = try loadGraph(app, path_arg);
    var rt = try query.Runtime.init(app.arena, g);
    return mcp.run(app.arena, app.io, &rt);
}
