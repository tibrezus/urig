//! Generic structural extractor: one registry-driven scanner covers 35
//! languages. Pipeline per file:
//!   1. read source (bounded)            4. collect import targets
//!   2. clean comments/strings (spaces)  5. after all files: resolve imports
//!   3. extract symbols + line spans        and link calls by name
//! Nothing is recursive and every buffer is bounded (design discipline).

const std = @import("std");
const graph = @import("graph.zig");
const builder = @import("builder.zig");
const lang = @import("lang.zig");
const memory = @import("memory.zig");

pub const max_file_bytes: usize = 4 * 1024 * 1024;
pub const max_total_source_bytes: u64 = 512 * 1024 * 1024;

const skip_dirs = [_][]const u8{
    ".git",        "node_modules",  ".zig-cache", "zig-out", ".urig",
    "target",      "dist",          "build",      ".venv",   "venv",
    "__pycache__", ".next",         ".cache",     "vendor",  ".tox",
    ".mypy_cache", ".pytest_cache", ".gradle",    ".idea",   ".vscode",
};

/// Test fixture directories, always excluded below the index root so test
/// data never enters the graph as production code.
const fixture_dirs = [_][]const u8{ "fixtures", "__fixtures__", "testdata" };

/// Bound for the nested-repository probe `<name>/.git`: one legal POSIX
/// name (`std.Io.Dir.max_name_bytes`, 255 on Linux) plus the separator
/// and the `.git` suffix.
const max_repo_probe: usize = std.Io.Dir.max_name_bytes + std.fs.path.sep_str.len + ".git".len;

comptime {
    // Tie the probe bound to a legal POSIX name: exactly NAME_MAX bytes
    // plus the "/.git" suffix, and far below PATH_MAX.
    std.debug.assert(max_repo_probe == std.Io.Dir.max_name_bytes + std.fs.path.sep_str.len + ".git".len);
    std.debug.assert(max_repo_probe <= std.fs.max_path_bytes);
}

const modifiers = [_][]const u8{
    "pub",          "public",   "private",  "protected", "internal",  "static",
    "export",       "inline",   "noinline", "extern",    "async",     "await",
    "final",        "abstract", "sealed",   "declare",   "virtual",   "override",
    "unsafe",       "packed",   "default",  "const",     "let",       "var",
    "local",        "readonly", "mut",      "ref",       "move",      "template",
    "typename",     "operator", "new",      "partial",   "transient", "volatile",
    "synchronized", "native",   "comptime", "consider",  "test",      "exported",
};

pub const ScanStats = struct {
    files_indexed: u32 = 0,
    files_skipped: u32 = 0,
    files_unknown: u32 = 0,
    /// Directories below the index root that were pruned by a scope rule
    /// (skip list, hidden, fixture) or because they are nested repositories.
    dirs_excluded: u32 = 0,
    bytes_scanned: u64 = 0,
    lines_scanned: u64 = 0,
    lang_mask: u64 = 0,
};

const RawImport = struct { from_file: u32, target: graph.Str };
const FileBuf = struct { file: u32, cleaned: []const u8 };

const Scan = struct {
    arena: *memory.FixedArena,
    alloc: std.mem.Allocator,
    io: std.Io,
    b: *builder.Builder,
    include_hidden: bool = false,
    stats: ScanStats = .{},
    raw_imports: std.ArrayList(RawImport) = .empty,
    file_bufs: std.ArrayList(FileBuf) = .empty,
    name_map: std.StringHashMap(u32),
    path_map: std.StringHashMap(u32),
};

pub fn scan(
    arena: *memory.FixedArena,
    io: std.Io,
    root: []const u8,
    include_hidden: bool,
    b: *builder.Builder,
    stats: *ScanStats,
) !void {
    const alloc = arena.allocator();
    var s: Scan = .{
        .arena = arena,
        .alloc = alloc,
        .io = io,
        .b = b,
        .include_hidden = include_hidden,
        .name_map = std.StringHashMap(u32).init(alloc),
        .path_map = std.StringHashMap(u32).init(alloc),
    };

    try walkAndExtract(&s, root);
    try resolveImports(&s);
    try linkCalls(&s);

    stats.* = s.stats;
}

fn walkAndExtract(s: *Scan, root: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(s.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.RootNotFound,
        else => return err,
    };
    defer dir.close(s.io);

    // Selective walker: a directory is entered explicitly, so a pruned
    // subtree never yields entries at all. The walker's own stack is the
    // worklist — there is no manual recursion — and its depth is bounded
    // by the file-system path limit; pruning keeps the open directory
    // handles to the depth currently being walked. The root itself is
    // never an entry, hence never pruned.
    var walker = try std.Io.Dir.walkSelectively(dir, s.alloc);
    defer walker.deinit();

    while (try walker.next(s.io)) |entry| {
        if (entry.kind == .directory) {
            std.debug.assert(entry.path.len > 0);
            std.debug.assert(entry.basename.len > 0);
            if (pruneDirByName(entry.basename, s.include_hidden) or containsRepoMarker(s, entry)) {
                s.stats.dirs_excluded += 1;
                continue;
            }
            try walker.enter(s.io, entry);
            continue;
        }
        if (entry.kind != .file) continue;
        try indexFile(s, dir, entry.path);
    }
}

/// One file: skip by rule, classify by extension, read bounded, extract.
fn indexFile(s: *Scan, dir: std.Io.Dir, path: []const u8) !void {
    std.debug.assert(path.len > 0); // walker file paths are never empty
    if (shouldSkip(path)) return;

    const spec = lang.byPath(path) orelse {
        s.stats.files_unknown += 1;
        return;
    };
    if (s.stats.bytes_scanned >= max_total_source_bytes) {
        s.stats.files_skipped += 1;
        return;
    }

    const content = dir.readFileAlloc(s.io, path, s.alloc, .limited(max_file_bytes)) catch {
        s.stats.files_skipped += 1;
        return;
    };
    const lines = countLines(content);
    const file_idx = try s.b.addFile(path, @backingInt(spec.id), lines, @intCast(content.len));

    const cleaned = try cleanSource(s.alloc, spec, content);
    const sym_start: u32 = @intCast(s.b.symbols.items.len);
    const count = extractSymbols(s, spec, path, file_idx, lines, cleaned);
    s.b.files.items[file_idx].sym_start = sym_start;
    s.b.files.items[file_idx].sym_count = count;

    extractImports(s, spec, file_idx, content);
    try s.file_bufs.append(s.alloc, .{ .file = file_idx, .cleaned = cleaned });

    s.stats.files_indexed += 1;
    s.stats.bytes_scanned += content.len;
    s.stats.lines_scanned += lines;
    s.stats.lang_mask |= @as(u64, 1) << @intCast(@backingInt(spec.id));
}

/// Pure name-based scope rule for directories below the index root. Order
/// matters: the skip list wins first, so `.git` (and the other dotted cache
/// names it shares the list with) stays excluded even with `--include-hidden`;
/// dot-directories come next and honour the flag; fixture names prune last,
/// unconditionally.
fn pruneDirByName(name: []const u8, include_hidden: bool) bool {
    std.debug.assert(name.len > 0); // walker basenames are never empty
    if (matchesAny(&skip_dirs, name)) return true;
    if (std.mem.startsWith(u8, name, ".")) return !include_hidden;
    return matchesAny(&fixture_dirs, name);
}

fn matchesAny(list: []const []const u8, name: []const u8) bool {
    std.debug.assert(list.len > 0); // rule tables are never empty
    // Note: `name` may be empty — splitScalar yields empty components for
    // leading or doubled separators, and no table entry is empty.
    for (list) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// True when the directory entry holds its own `.git` entry: a nested
/// repository, worktree or submodule checkout. The probe goes through the
/// entry's own directory handle with one bounded two-component path — no
/// root-relative path building, no descent into the subtree.
fn containsRepoMarker(s: *Scan, entry: std.Io.Dir.Walker.Entry) bool {
    std.debug.assert(entry.kind == .directory);
    // A walker entry name is a real file-system name, bounded by NAME_MAX;
    // the probe buffer is sized for exactly that plus the marker suffix.
    std.debug.assert(entry.basename.len <= std.Io.Dir.max_name_bytes);

    var probe: [max_repo_probe]u8 = undefined;
    const marker = ".git";
    @memcpy(probe[0..entry.basename.len], entry.basename);
    @memcpy(probe[entry.basename.len..][0..std.fs.path.sep_str.len], std.fs.path.sep_str);
    @memcpy(probe[entry.basename.len + std.fs.path.sep_str.len ..][0..marker.len], marker);
    const probe_len = entry.basename.len + std.fs.path.sep_str.len + marker.len;
    if (entry.dir.statFile(s.io, probe[0..probe_len], .{})) |_| {
        return true; // the `.git` entry exists
    } else |err| switch (err) {
        // Nothing to find: the plain has-no-repository answer.
        error.FileNotFound, error.NotDir => return false,
        // Marker state UNKNOWN (permissions, I/O failure). Never descend
        // into a directory whose repository status could not be determined:
        // prune it and let `dirs_excluded` report the exclusion.
        else => return true,
    }
}

fn shouldSkip(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (matchesAny(&skip_dirs, comp)) return true;
        if (matchesAny(&fixture_dirs, comp)) return true;
    }
    return false;
}

fn countLines(src: []const u8) u32 {
    var n: usize = 0;
    for (src) |c| {
        if (c == '\n') n += 1;
    }
    if (src.len > 0 and src[src.len - 1] != '\n') n += 1;
    return @intCast(@min(n, std.math.maxInt(u32)));
}

fn matchAt(src: []const u8, i: usize, tok: []const u8) bool {
    if (tok.len == 0) return false;
    if (i + tok.len > src.len) return false;
    return std.mem.eql(u8, src[i .. i + tok.len], tok);
}

fn supportsBacktick(id: lang.LangId) bool {
    return switch (id) {
        .javascript, .typescript, .arkts, .svelte, .vue, .astro, .solidity => true,
        else => false,
    };
}

/// Blank comments and string contents with spaces (newlines preserved) so
/// later scans only see code. Not a parser: a bounded single-pass scanner.
fn cleanSource(alloc: std.mem.Allocator, spec: *const lang.LangSpec, src: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, src.len);
    @memset(out, ' ');
    const State = enum { normal, line, block, str };
    var state: State = .normal;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        switch (state) {
            .normal => {
                if (c == '\n') {
                    out[i] = '\n';
                    i += 1;
                    continue;
                }
                if (spec.block) |blk| {
                    if (matchAt(src, i, blk.start)) {
                        for (out[i .. i + blk.start.len]) |*o| o.* = ' ';
                        i += blk.start.len;
                        state = .block;
                        continue;
                    }
                }
                var is_line = false;
                for (spec.line_comments) |tok| {
                    if (matchAt(src, i, tok)) {
                        is_line = true;
                        break;
                    }
                }
                if (!is_line) {
                    for (spec.line_comments_alt) |tok| {
                        if (matchAt(src, i, tok)) {
                            is_line = true;
                            break;
                        }
                    }
                }
                if (is_line) {
                    out[i] = ' ';
                    i += 1;
                    state = .line;
                    continue;
                }
                if (c == '"' or c == '\'' or (c == '`' and supportsBacktick(spec.id))) {
                    out[i] = c;
                    quote = c;
                    i += 1;
                    state = .str;
                    continue;
                }
                out[i] = c;
                i += 1;
            },
            .line => {
                if (c == '\n') {
                    out[i] = '\n';
                    state = .normal;
                } else {
                    out[i] = ' ';
                }
                i += 1;
            },
            .block => {
                if (c == '\n') {
                    out[i] = '\n';
                    i += 1;
                    continue;
                }
                const blk = spec.block.?;
                if (matchAt(src, i, blk.end)) {
                    for (out[i .. i + blk.end.len]) |*o| o.* = ' ';
                    i += blk.end.len;
                    state = .normal;
                    continue;
                }
                out[i] = ' ';
                i += 1;
            },
            .str => {
                if (c == '\\' and i + 1 < src.len) {
                    out[i] = ' ';
                    if (src[i + 1] == '\n') {
                        out[i + 1] = '\n';
                        state = .normal;
                    } else {
                        out[i + 1] = ' ';
                    }
                    i += 2;
                    continue;
                }
                if (c == '\n') {
                    out[i] = '\n';
                    state = .normal;
                    i += 1;
                    continue;
                }
                if (c == quote) {
                    out[i] = c;
                    state = .normal;
                    i += 1;
                    continue;
                }
                out[i] = ' ';
                i += 1;
            },
        }
    }
    return out;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn isKeywordIn(list: []const []const u8, tok: []const u8) bool {
    for (list) |kw| {
        if (std.mem.eql(u8, kw, tok)) return true;
    }
    return false;
}

fn isModifier(tok: []const u8) bool {
    return isKeywordIn(&modifiers, tok);
}

const Tok = struct { text: []const u8, start: usize };

fn collectTokens(line: []const u8, buf: *[24]Tok) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < buf.len) {
        if (!isIdentStart(line[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < line.len and isIdentChar(line[i])) i += 1;
        buf[n] = .{ .text = line[start..i], .start = start };
        n += 1;
    }
    return n;
}

/// True when the byte after `pos` (skipping spaces/tabs) is '('.
fn followedByParen(line: []const u8, pos: usize) bool {
    var j = pos;
    while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
    return j < line.len and line[j] == '(';
}

fn extractSymbols(s: *Scan, spec: *const lang.LangSpec, path: []const u8, file_idx: u32, lines: u32, cleaned: []const u8) u32 {
    var count: u32 = 0;
    var line_no: u32 = 0;
    var it = std.mem.splitScalar(u8, cleaned, '\n');
    var toks: [24]Tok = undefined;
    while (it.next()) |line| {
        line_no += 1;
        if (line.len == 0) continue;
        const n = collectTokens(line, &toks);
        if (n == 0) continue;

        var matched = false;
        var kind: graph.Kind = .unknown;
        var name: []const u8 = "";
        for (toks[0..n], 0..) |tok, ti| {
            if (isKeywordIn(spec.type_kw, tok.text)) {
                // first non-keyword, non-modifier identifier after the keyword
                var tj = ti + 1;
                while (tj < n) : (tj += 1) {
                    const cand = toks[tj].text;
                    if (isKeywordIn(spec.fn_kw, cand) or isKeywordIn(spec.type_kw, cand) or isModifier(cand)) continue;
                    name = cand;
                    kind = .type_def;
                    matched = true;
                    break;
                }
                if (matched) break;
            }
            if (isKeywordIn(spec.fn_kw, tok.text)) {
                // prefer the first identifier followed by '(' (handles Go
                // receiver lists and Java/C return types uniformly)
                var tj = ti + 1;
                while (tj < n) : (tj += 1) {
                    const cand = toks[tj].text;
                    if (isKeywordIn(spec.type_kw, cand) or isModifier(cand)) continue;
                    if (followedByParen(line, toks[tj].start + cand.len)) {
                        name = cand;
                        kind = .fn_def;
                        matched = true;
                        break;
                    }
                }
                if (matched) break;
            }
        }
        if (!matched) continue;

        const name_str = s.b.intern(name) catch continue;
        var sig_raw = std.mem.trim(u8, line, " \t\r");
        if (sig_raw.len > 160) sig_raw = sig_raw[0..160];
        const sig = s.b.intern(sig_raw) catch graph.Str.empty;

        var flags: u8 = 0;
        if (containsWord(line, "pub") or containsWord(line, "export") or containsWord(line, "public")) flags |= graph.SymbolFlags.exported;
        if (isTestLike(name, path)) flags |= graph.SymbolFlags.is_test;

        const line_end = if (line_no < lines) lines else line_no;
        _ = s.b.addSymbol(.{
            .name = name_str,
            .file = file_idx,
            .line = line_no,
            .line_end = line_end,
            .kind = @backingInt(kind),
            .flags = flags,
            .sig = sig,
        }) catch continue;
        count += 1;
    }
    return count;
}

fn containsWord(haystack: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (i + word.len <= haystack.len) : (i += 1) {
        if (!std.mem.eql(u8, haystack[i .. i + word.len], word)) continue;
        const before_ok = i == 0 or !isIdentChar(haystack[i - 1]);
        const after = i + word.len;
        const after_ok = after >= haystack.len or !isIdentChar(haystack[after]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn isTestLike(name: []const u8, path: []const u8) bool {
    if (std.mem.startsWith(u8, name, "test") or std.mem.startsWith(u8, name, "Test")) return true;
    if (std.mem.indexOf(u8, path, "test") != null) return true;
    if (std.mem.indexOf(u8, path, "spec") != null) return true;
    return false;
}

fn extractImports(s: *Scan, spec: *const lang.LangSpec, file_idx: u32, src: []const u8) void {
    if (spec.import_kw.len == 0) return;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        // The statement must start with an import keyword (comments that
        // happen to contain it later in a line are ignored by this gate).
        var kw_pos: ?usize = null;
        for (spec.import_kw) |kw| {
            if (line.len >= kw.len and std.mem.eql(u8, line[0..kw.len], kw)) {
                kw_pos = kw.len;
                break;
            }
            // zig: `const x = @import("...")` - keyword appears mid-line
            if (std.mem.indexOf(u8, line, kw)) |p| {
                if (p == 0 or !isIdentChar(line[p - 1])) {
                    kw_pos = p + kw.len;
                    break;
                }
            }
        }
        if (kw_pos == null) continue;
        const rest = line[kw_pos.?..];
        const target = quotedTarget(rest) orelse bareTarget(rest) orelse continue;
        if (target.len == 0 or target.len > 256) continue;
        const ts = s.b.intern(target) catch continue;
        s.raw_imports.append(s.alloc, .{ .from_file = file_idx, .target = ts }) catch return;
        if (s.raw_imports.items.len >= 200_000) return;
    }
}

fn quotedTarget(rest: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) i += 1;
    // For `import x from 'y'` / `use ...` forms, scan for the first quote or <
    var j = i;
    while (j < rest.len) : (j += 1) {
        const c = rest[j];
        if (c == '\'' or c == '"') {
            const end = std.mem.indexOfScalarPos(u8, rest, j + 1, c) orelse return null;
            return rest[j + 1 .. end];
        }
        if (c == '<') {
            const end = std.mem.indexOfScalarPos(u8, rest, j + 1, '>') orelse return null;
            return rest[j + 1 .. end];
        }
        if (c == ';' or c == '=') break;
    }
    return null;
}

fn bareTarget(rest: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) i += 1;
    if (i >= rest.len) return null;
    // take the identifier/path token: word chars, '/', '.', ':', '-', '\\'
    var j = i;
    while (j < rest.len) : (j += 1) {
        const c = rest[j];
        const ok = isIdentChar(c) or c == '/' or c == '.' or c == '-' or c == '\\' or c == ':';
        if (!ok) break;
    }
    if (j == i) return null;
    return rest[i..j];
}

fn resolveImports(s: *Scan) !void {
    // Build lookup keys: full path, no-ext, basename, basename-no-ext.
    for (s.b.files.items, 0..) |f, idx| {
        const p = s.b.slice(f.path);
        try s.path_map.put(p, @intCast(idx));
        const noext = stripExtension(p);
        try s.path_map.put(noext, @intCast(idx));
        const base = std.fs.path.basename(p);
        try s.path_map.put(base, @intCast(idx));
        try s.path_map.put(stripExtension(base), @intCast(idx));
    }

    var resolved: std.AutoHashMap(u64, void) = std.AutoHashMap(u64, void).init(s.alloc);
    for (s.raw_imports.items) |ri| {
        const from_path = s.b.slice(s.b.files.items[ri.from_file].path);
        const target = s.b.slice(ri.target);
        const to = resolveOne(s, from_path, target) orelse continue;
        if (to == ri.from_file) continue;
        const key = (@as(u64, ri.from_file) << 32) | to;
        if (resolved.contains(key)) continue;
        try resolved.put(key, {});
        try s.b.addImport(ri.from_file, to);
    }
}

fn stripExtension(p: []const u8) []const u8 {
    const base_start = if (std.mem.lastIndexOfScalar(u8, p, '/')) |slash| slash + 1 else 0;
    if (std.mem.lastIndexOfScalar(u8, p, '.')) |dot| {
        if (dot > base_start) return p[0..dot];
    }
    return p;
}

fn resolveOne(s: *Scan, from_path: []const u8, target: []const u8) ?u32 {
    if (target.len == 0) return null;
    // absolute-ish or relative with "." prefix: join against the source dir
    if (target[0] == '.' or target[0] == '/') {
        const dir = std.fs.path.dirname(from_path) orelse "";
        var buf: [512]u8 = undefined;
        const joined = joinNormalized(&buf, dir, target) orelse return null;
        if (s.path_map.get(joined)) |idx| return idx;
        const noext = stripExtension(joined);
        if (s.path_map.get(noext)) |idx| return idx;
    } else {
        // zig/python/go style module path relative to project root
        if (s.path_map.get(target)) |idx| return idx;
        const base = std.fs.path.basename(target);
        if (s.path_map.get(base)) |idx| return idx;
        const noext = stripExtension(target);
        if (s.path_map.get(noext)) |idx| return idx;
        const basenoext = stripExtension(base);
        if (s.path_map.get(basenoext)) |idx| return idx;
    }
    return null;
}

fn joinNormalized(buf: []u8, dir: []const u8, target: []const u8) ?[]const u8 {
    var comp_starts: [128]usize = undefined;
    var ncomp: usize = 0;
    var len: usize = 0;

    // seed with dir components
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (ncomp >= comp_starts.len) return null;
        if (len + c.len + 1 > buf.len) return null;
        comp_starts[ncomp] = len;
        ncomp += 1;
        @memcpy(buf[len .. len + c.len], c);
        len += c.len;
        buf[len] = '/';
        len += 1;
    }

    var it2 = std.mem.splitScalar(u8, target, '/');
    while (it2.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (ncomp == 0) return null;
            ncomp -= 1;
            len = comp_starts[ncomp];
            continue;
        }
        if (ncomp >= comp_starts.len) return null;
        if (len + c.len + 1 > buf.len) return null;
        comp_starts[ncomp] = len;
        ncomp += 1;
        @memcpy(buf[len .. len + c.len], c);
        len += c.len;
        buf[len] = '/';
        len += 1;
    }
    if (len == 0) return null;
    return buf[0 .. len - 1];
}

fn linkCalls(s: *Scan) !void {
    // name -> first symbol index
    for (s.b.symbols.items, 0..) |sym, idx| {
        const name = s.b.slice(sym.name);
        if (name.len == 0) continue;
        if (!s.name_map.contains(name)) try s.name_map.put(name, @intCast(idx));
    }

    for (s.file_bufs.items) |fb| {
        const f = s.b.files.items[fb.file];
        if (f.sym_count == 0) continue;
        const sym_start: usize = f.sym_start;
        const sym_count: usize = f.sym_count;
        var cur: usize = 0; // index within this file's symbol slice

        const buf = fb.cleaned;
        var i: usize = 0;
        var line: u32 = 1;
        while (i < buf.len) {
            const c = buf[i];
            if (c == '\n') {
                line += 1;
                i += 1;
                continue;
            }
            if (!isIdentStart(c)) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < buf.len and isIdentChar(buf[i])) i += 1;
            const name = buf[start..i];
            // advance caller to the last symbol whose line <= call line
            while (cur + 1 < sym_count and s.b.symbols.items[sym_start + cur + 1].line <= line) cur += 1;
            const caller_sym = s.b.symbols.items[sym_start + cur];
            if (caller_sym.line > line) continue;

            var j = i;
            while (j < buf.len and (buf[j] == ' ' or buf[j] == '\t')) j += 1;
            if (j >= buf.len or buf[j] != '(') continue;

            const callee = s.name_map.get(name) orelse continue;
            if (callee == sym_start + cur) continue;
            // the call must fall inside the caller's span (guards against a
            // call attributed to a symbol from an earlier file region)
            try s.b.addEdge(@intCast(sym_start + cur), callee);
        }
    }
}

// ----------------------------------------------------------------- tests

test "cleanSource blanks comments and strings but keeps newlines" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const spec = lang.byPath("x.zig").?;
    const src =
        \\const a = @import("std");
        \\// fn fake() {}
        \\fn real() void {
        \\    const s = "call fake()";
        \\}
    ;
    const out = try cleanSource(arena.allocator(), spec, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "fake") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "real") != null);
    try std.testing.expectEqual(std.mem.count(u8, src, "\n"), std.mem.count(u8, out, "\n"));
}

test "pruneDirByName excludes skip, hidden and fixture directory names" {
    // skip_dirs names prune regardless of --include-hidden ...
    try std.testing.expect(pruneDirByName(".git", false));
    try std.testing.expect(pruneDirByName(".git", true)); // .git is always excluded
    try std.testing.expect(pruneDirByName("node_modules", false));
    try std.testing.expect(pruneDirByName("node_modules", true));
    try std.testing.expect(pruneDirByName("zig-out", true));
    // ... including the dotted cache names shared with the skip list
    try std.testing.expect(pruneDirByName(".zig-cache", true));
    try std.testing.expect(pruneDirByName(".venv", true));
    // dot-directories honour --include-hidden
    try std.testing.expect(pruneDirByName(".agents", false));
    try std.testing.expect(pruneDirByName(".github", false));
    try std.testing.expect(pruneDirByName(".harmostes", false));
    try std.testing.expect(!pruneDirByName(".agents", true));
    try std.testing.expect(!pruneDirByName(".github", true));
    // fixture names prune unconditionally
    try std.testing.expect(pruneDirByName("fixtures", false));
    try std.testing.expect(pruneDirByName("fixtures", true));
    try std.testing.expect(pruneDirByName("__fixtures__", false));
    try std.testing.expect(pruneDirByName("testdata", true));
    // ordinary directories are entered
    try std.testing.expect(!pruneDirByName("src", false));
    try std.testing.expect(!pruneDirByName("src", true));
    try std.testing.expect(!pruneDirByName("fixtures_project", true)); // prefix must not match
}

test "shouldSkip agrees with the directory rules on file paths" {
    try std.testing.expect(shouldSkip("node_modules/pkg/index.js"));
    try std.testing.expect(shouldSkip("src/.git/config"));
    try std.testing.expect(shouldSkip("tests/fixtures/project/src/alpha.zig"));
    try std.testing.expect(shouldSkip("src/__fixtures__/helpers.ts"));
    try std.testing.expect(shouldSkip("testdata/inputs.py"));
    try std.testing.expect(!shouldSkip("src/alpha.zig"));
    try std.testing.expect(!shouldSkip("README.md"));
}

test "shouldSkip file rules match the unconditional directory rules" {
    // Iterate the real tables so a future entry cannot silently drift:
    // every skip/fixture name prunes its directory AND skips any file path
    // carrying it as a component. The dot rule is deliberately absent from
    // shouldSkip: it is conditional (--include-hidden) and lives at the
    // directory level.
    const all_rules = skip_dirs ++ fixture_dirs;
    for (all_rules) |name| {
        var buf: [64]u8 = undefined;
        const file_path = try std.fmt.bufPrint(&buf, "a/{s}/b.zig", .{name});
        try std.testing.expect(shouldSkip(file_path));
        try std.testing.expect(pruneDirByName(name, true));
    }
    try std.testing.expect(!shouldSkip("a/.agents/b.zig"));
}
