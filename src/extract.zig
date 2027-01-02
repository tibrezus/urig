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
const sort = @import("sort.zig");
const zig = @import("zig.zig");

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
    /// .zig files that fell back to the structural extractor (budget,
    /// spawn failure or syntax errors). Printed only when non-zero.
    files_structural_fallback: u32 = 0,
    /// Directories below the index root that were pruned by a scope rule
    /// (skip list, hidden, fixture) or because they are nested repositories.
    dirs_excluded: u32 = 0,
    bytes_scanned: u64 = 0,
    lines_scanned: u64 = 0,
    lang_mask: u64 = 0,
};

const RawImport = struct {
    from_file: u32,
    target: graph.Str,
    via_zig: bool = false, // resolved with the Zig path rules, not basename
};
const FileBuf = struct { file: u32, cleaned: []const u8 };

/// Zig AST path scope records (global symbol ids, interned strings — the
/// per-file scratch they were parsed from is reused for the next file).
/// One binding per import-alias SYMBOL: container-scoped aliases of the
/// same name keep their own targets.
const ZigBindingSym = struct { alias_sym: u32, target: graph.Str };
const ZigCallSym = struct {
    caller: u32,
    scope: u32, // nearest container, graph.no_parent at file root
    owner: u32, // fn whose locals shadow bare names
    segs: [zig.max_chain_segs]graph.Str,
    nseg: u8,
};
const ZigLocalSym = struct { owner: u32, name: graph.Str };
const ZigRefSym = struct { caller: u32, scope: u32, owner: u32, name: graph.Str };

/// Emits one parsed Zig file into the builder. Split from Scan so tests
/// can drive the AST path (and the resolver below) without an index walk.
const ZigEmitter = struct {
    alloc: std.mem.Allocator,
    b: *builder.Builder,
    raw_imports: ?*std.ArrayList(RawImport) = null, // null: caller ignores edges
    bindings: std.ArrayList(ZigBindingSym) = .empty,
    calls: std.ArrayList(ZigCallSym) = .empty,
    locals: std.ArrayList(ZigLocalSym) = .empty,
    refs: std.ArrayList(ZigRefSym) = .empty,

    /// AST extraction for one .zig file. True when the graph now carries
    /// the file's AST symbols and scope facts; false when the structural
    /// extractor must handle it (nesting guard, syntax errors, oversized,
    /// parse OOM, scratch exhaustion).
    fn emitFile(self: *ZigEmitter, file_idx: u32, content: []const u8, scratch: []u8) !bool {
        std.debug.assert(content.len > 0); // indexFile never sees empty files
        if (content.len > zig.max_parse_bytes) return false;
        if (content.len + 1 > scratch.len) return false;
        // NUL-terminated source the parser requires; collected names point
        // into it only until the emit loop interns them into the table.
        @memcpy(scratch[0..content.len], content);
        scratch[content.len] = 0;
        const zsrc: [:0]const u8 = scratch[0..content.len :0];
        var fba = std.heap.FixedBufferAllocator.init(scratch[content.len + 1 ..]);
        const coll = zig.collect(fba.allocator(), zsrc) orelse return false;

        const sym_start: u32 = @intCast(self.b.symbols.items.len);
        // Per-file scratch list on the same FBA the parser used: dies with
        // the file instead of leaking into the arena like self.alloc would.
        var bind_slots: std.ArrayList(u32) = .empty;
        for (coll.symbols, 0..) |rs, slot| {
            if (rs.kind == @backingInt(graph.Kind.module_def)) {
                bind_slots.append(fba.allocator(), @intCast(slot)) catch return error.OutOfMemory;
            }
        }
        std.debug.assert(bind_slots.items.len == coll.bindings.len); // paired in order
        try self.emitSymbols(file_idx, sym_start, coll.symbols);
        try self.emitScopeFacts(sym_start, coll, bind_slots.items);
        self.b.files.items[file_idx].sym_start = sym_start;
        self.b.files.items[file_idx].sym_count = @intCast(self.b.symbols.items.len - sym_start);
        return true;
    }

    /// Slot-ordered symbol records; parents map from slots to global ids.
    fn emitSymbols(self: *ZigEmitter, file_idx: u32, sym_start: u32, raws: []const zig.RawSym) !void {
        for (raws) |rs| {
            std.debug.assert(rs.parent_slot == graph.no_parent or rs.parent_slot < raws.len);
            _ = try self.b.addSymbol(.{
                .name = try self.b.intern(rs.name),
                .sig = try self.b.intern(rs.sig),
                .file = file_idx,
                .line = rs.line,
                .line_end = rs.line_end,
                .parent = if (rs.parent_slot == graph.no_parent) graph.no_parent else sym_start + rs.parent_slot,
                .kind = rs.kind,
                .flags = rs.flags,
            });
        }
    }

    /// Intern and append bindings (also as raw imports for resolveImports),
    /// calls, references and locals. Scratch-backed slices die here; only
    /// interned Strs survive.
    fn emitScopeFacts(self: *ZigEmitter, sym_start: u32, coll: zig.Collection, bind_slots: []const u32) !void {
        std.debug.assert(bind_slots.len == coll.bindings.len);
        for (coll.bindings, bind_slots) |bnd, slot| {
            const target = try self.b.intern(bnd.target);
            // External module names (`std`, `builtin`, `root`, plain module
            // names) never resolve inside the tree: drop entirely.
            if (!zig.isPathTarget(bnd.target)) continue;
            if (self.raw_imports) |ri| {
                if (ri.items.len < 200_000) {
                    try ri.append(self.alloc, .{ .from_file = self.b.symbols.items[sym_start + slot].file, .target = target, .via_zig = true });
                }
            }
            try self.bindings.append(self.alloc, .{ .alias_sym = sym_start + slot, .target = target });
        }
        for (coll.calls) |call| {
            std.debug.assert(call.nseg >= 1 and call.nseg <= zig.max_chain_segs);
            var zc: ZigCallSym = .{
                .caller = sym_start + call.caller_slot,
                .scope = if (call.scope_slot == graph.no_parent) graph.no_parent else sym_start + call.scope_slot,
                .owner = sym_start + call.owner_slot,
                .segs = @splat(graph.Str.empty),
                .nseg = call.nseg,
            };
            for (0..call.nseg) |k| zc.segs[k] = try self.b.intern(call.segs[k]);
            try self.calls.append(self.alloc, zc);
        }
        for (coll.refs) |ref| {
            const name = try self.b.intern(ref.name);
            try self.refs.append(self.alloc, .{
                .caller = sym_start + ref.owner_slot,
                .scope = if (ref.scope_slot == graph.no_parent) graph.no_parent else sym_start + ref.scope_slot,
                .owner = sym_start + ref.owner_slot,
                .name = name,
            });
        }
        for (coll.locals) |local| {
            const name = try self.b.intern(local.name);
            try self.locals.append(self.alloc, .{ .owner = sym_start + local.owner_slot, .name = name });
        }
        // In-body and stray `@import("path.zig")` targets keep their edges.
        if (self.raw_imports) |ri| {
            for (coll.imports) |target| {
                if (!zig.isPathTarget(target)) continue;
                if (ri.items.len >= 200_000) break;
                const ts = try self.b.intern(target);
                try ri.append(self.alloc, .{ .from_file = self.b.symbols.items[sym_start].file, .target = ts, .via_zig = true });
            }
        }
    }
};

/// Per-scope name index entry: first symbol of each useful kind in
/// declaration order. `none` marks absence.
const ZigCandidates = struct {
    any: u32 = zig_none,
    callable: u32 = zig_none, // fn_def | const_def | module_def
    fn_def: u32 = zig_none,
    container_type: u32 = zig_none, // type_def carrying the container flag
    module: u32 = zig_none, // import-alias module_def
};

const zig_none: u32 = std.math.maxInt(u32);

/// Bucketed, linear-time resolver for the Zig AST scope facts (finding 9):
/// symbols indexed once by (file, parent, name), locals grouped by owner,
/// alias targets per module symbol — every lookup is a hash probe, so the
/// whole pass is O(symbols + calls + refs + locals).
const ZigResolver = struct {
    b: *builder.Builder,
    zig_paths: *const std.StringHashMap(u32),
    scopes: std.AutoHashMap(u64, u32), // (file << 32) | parent -> table slot
    tables: std.ArrayList(std.StringHashMap(ZigCandidates)),
    locals: std.AutoHashMap(u32, std.StringHashMap(void)),
    alias_targets: std.AutoHashMap(u32, u32),

    fn init(alloc: std.mem.Allocator, b: *builder.Builder, zig_paths: *const std.StringHashMap(u32)) ZigResolver {
        return .{
            .b = b,
            .zig_paths = zig_paths,
            .scopes = std.AutoHashMap(u64, u32).init(alloc),
            .tables = .empty,
            .locals = std.AutoHashMap(u32, std.StringHashMap(void)).init(alloc),
            .alias_targets = std.AutoHashMap(u32, u32).init(alloc),
        };
    }

    /// One linear pass over all symbols: first-wins per name and kind.
    fn indexSymbols(self: *ZigResolver, alloc: std.mem.Allocator) !void {
        for (self.b.symbols.items, 0..) |s, idx| {
            std.debug.assert(s.parent == graph.no_parent or s.parent < idx); // emission order
            const key = (@as(u64, s.file) << 32) | s.parent;
            const gop = try self.scopes.getOrPut(key);
            if (!gop.found_existing) {
                gop.value_ptr.* = @intCast(self.tables.items.len);
                try self.tables.append(alloc, std.StringHashMap(ZigCandidates).init(alloc));
            }
            const table = &self.tables.items[gop.value_ptr.*];
            const name = self.b.slice(s.name);
            std.debug.assert(name.len > 0); // emitted symbols are named
            const entry = try table.getOrPut(name);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            const c = entry.value_ptr;
            if (c.any == zig_none) c.any = @intCast(idx);
            if (c.callable == zig_none and (s.kind == @backingInt(graph.Kind.fn_def) or
                s.kind == @backingInt(graph.Kind.const_def) or s.kind == @backingInt(graph.Kind.module_def))) c.callable = @intCast(idx);
            if (c.fn_def == zig_none and s.kind == @backingInt(graph.Kind.fn_def)) c.fn_def = @intCast(idx);
            if (c.container_type == zig_none and s.kind == @backingInt(graph.Kind.type_def) and
                s.flags & graph.SymbolFlags.container != 0) c.container_type = @intCast(idx);
            if (c.module == zig_none and s.kind == @backingInt(graph.Kind.module_def)) c.module = @intCast(idx);
        }
    }

    /// Locals grouped by owning fn: one probe per shadow check.
    fn indexLocals(self: *ZigResolver, items: []const ZigLocalSym, alloc: std.mem.Allocator) !void {
        for (items) |zl| {
            const gop = try self.locals.getOrPut(zl.owner);
            if (!gop.found_existing) gop.value_ptr.* = std.StringHashMap(void).init(alloc);
            try gop.value_ptr.put(self.b.slice(zl.name), {});
        }
    }

    /// Resolve each alias symbol's target file through the Zig path
    /// rules; unresolvable aliases simply have no entry.
    fn indexAliases(self: *ZigResolver, items: []const ZigBindingSym) !void {
        for (items) |zb| {
            std.debug.assert(zb.alias_sym < self.b.symbols.items.len);
            const file = self.b.symbols.items[zb.alias_sym].file;
            const from_path = self.b.slice(self.b.files.items[file].path);
            const to = resolveZigTarget(self.zig_paths, from_path, self.b.slice(zb.target)) orelse continue;
            try self.alias_targets.put(zb.alias_sym, to);
        }
    }

    fn candidates(self: *ZigResolver, file: u32, parent: u32, name: []const u8) ZigCandidates {
        const key = (@as(u64, file) << 32) | parent;
        const slot = self.scopes.get(key) orelse return .{};
        const table = &self.tables.items[slot];
        std.debug.assert(slot < self.tables.items.len);
        return table.get(name) orelse .{};
    }

    fn isLocal(self: *ZigResolver, owner: u32, name: []const u8) bool {
        const set = self.locals.get(owner) orelse return false;
        return set.contains(name);
    }

    /// Walk the caller's container chain outward (fn scope -> file root)
    /// for a module_def child named `name`; return its target file.
    fn aliasFileFor(self: *ZigResolver, caller_file: u32, scope: u32, name: []const u8) ?u32 {
        var cur = scope;
        var hops: u32 = 0;
        while (hops <= zig.max_container_frames) : (hops += 1) {
            const c = self.candidates(caller_file, cur, name);
            if (c.module != zig_none) return self.alias_targets.get(c.module);
            if (cur == graph.no_parent) return null;
            cur = self.b.symbols.items[cur].parent;
        }
        return null; // unreachable: parent chains are bounded
    }

    /// Bare-name walk with the shared kind filter; drop when shadowed.
    fn bareLookup(self: *ZigResolver, caller_file: u32, scope: u32, owner: u32, name: []const u8, want_fn_only: bool) ?u32 {
        if (self.isLocal(owner, name)) return null;
        var cur = scope;
        var hops: u32 = 0;
        while (hops <= zig.max_container_frames) : (hops += 1) {
            const c = self.candidates(caller_file, cur, name);
            const hit = if (want_fn_only) c.fn_def else c.callable;
            if (hit != zig_none) return hit;
            if (cur == graph.no_parent) return null;
            cur = self.b.symbols.items[cur].parent;
        }
        return null; // unreachable: parent chains are bounded
    }

    /// Chain callee: seg0 is the caller's own import alias (scoped!), mid
    /// segments are containers, the final segment names any member.
    fn resolveCall(self: *ZigResolver, zc: ZigCallSym) ?u32 {
        std.debug.assert(zc.nseg >= 1 and zc.nseg <= zig.max_chain_segs);
        if (zc.nseg == 1) {
            return self.bareLookup(self.b.symbols.items[zc.caller].file, zc.scope, zc.owner, self.b.slice(zc.segs[0]), false);
        }
        const caller_file = self.b.symbols.items[zc.caller].file;
        std.debug.assert(zc.segs[0].len > 0); // interned alias is never empty
        const target_file = self.aliasFileFor(caller_file, zc.scope, self.b.slice(zc.segs[0])) orelse return null;
        var parent: u32 = graph.no_parent;
        var i: usize = 1;
        while (i + 1 < zc.nseg) : (i += 1) {
            const c = self.candidates(target_file, parent, self.b.slice(zc.segs[i]));
            parent = c.container_type; // none propagates the miss
            if (parent == zig_none) return null;
        }
        const final = self.candidates(target_file, parent, self.b.slice(zc.segs[zc.nseg - 1]));
        return if (final.any == zig_none) null else final.any;
    }

    /// Function-as-value reference: same shadow/chain rules as a bare
    /// call, but only fn_def targets qualify (documented call-or-reference).
    fn resolveRef(self: *ZigResolver, zr: ZigRefSym) ?u32 {
        return self.bareLookup(self.b.symbols.items[zr.caller].file, zr.scope, zr.owner, self.b.slice(zr.name), true);
    }
};

const Scan = struct {
    arena: *memory.FixedArena,
    alloc: std.mem.Allocator,
    io: std.Io,
    b: *builder.Builder,
    include_hidden: bool = false,
    stats: ScanStats = .{},
    raw_imports: *std.ArrayList(RawImport),
    /// Exact full-path keys only (plus their stem): no basename keys, so
    /// Zig import targets can never bind to an unrelated same-name file.
    zig_paths: std.StringHashMap(u32),
    file_bufs: std.ArrayList(FileBuf) = .empty,
    /// Lazily allocated once; reused (FBA reset by re-init) for every file.
    zig_scratch: ?[]u8 = null,
    zig: ZigEmitter,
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
    var raw_imports: std.ArrayList(RawImport) = .empty;
    var s: Scan = .{
        .arena = arena,
        .alloc = alloc,
        .io = io,
        .b = b,
        .include_hidden = include_hidden,
        .raw_imports = &raw_imports,
        .zig = .{ .alloc = alloc, .b = b, .raw_imports = &raw_imports },
        .name_map = std.StringHashMap(u32).init(alloc),
        .path_map = std.StringHashMap(u32).init(alloc),
        .zig_paths = std.StringHashMap(u32).init(alloc),
    };

    try walkAndExtract(&s, root);
    try resolveImports(&s);
    try resolveZigCalls(&s);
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

    // Deterministic ids: accept every file the scope rules keep, sort the
    // paths by byte order, and only then assign ids by indexing. File ids
    // (and therefore finding order) become a pure function of the tree.
    var found_paths: std.ArrayList([]const u8) = .empty;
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
        if (shouldSkip(entry.path)) continue;
        if (found_paths.items.len >= builder.max_files) return error.LimitExceeded;
        const dup = try s.alloc.dupe(u8, entry.path);
        try found_paths.append(s.alloc, dup);
    }
    sort.heapSort([]const u8, found_paths.items, sort.lessString);
    for (found_paths.items) |path| try indexFile(s, dir, path);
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

    // Zig files get the AST extractor: real declarations, import-scoped
    // resolution, no field noise. On any refusal (syntax errors, nesting
    // guard, oversized, scratch exhaustion) fall through to the structural
    // extractor below.
    if (spec.id == .zig and try indexZigAst(s, file_idx, content)) {
        s.stats.files_indexed += 1;
        s.stats.bytes_scanned += content.len;
        s.stats.lines_scanned += lines;
        s.stats.lang_mask |= @as(u64, 1) << @intCast(@backingInt(spec.id));
        return;
    }
    if (spec.id == .zig) s.stats.files_structural_fallback += 1;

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
        // `export default` marks a module entrypoint: consumed by the module
        // system, never by an in-graph caller.
        if (containsWord(line, "export") and containsWord(line, "default")) flags |= graph.SymbolFlags.entrypoint;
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
    try fillPathMap(s.b, &s.path_map);
    try fillZigPaths(s.b, &s.zig_paths);
    std.debug.assert(s.path_map.count() >= s.b.files.items.len); // every file keyed
    std.debug.assert(s.zig_paths.count() >= s.b.files.items.len);

    var resolved: std.AutoHashMap(u64, void) = std.AutoHashMap(u64, void).init(s.alloc);
    for (s.raw_imports.items) |ri| {
        const from_path = s.b.slice(s.b.files.items[ri.from_file].path);
        const target = s.b.slice(ri.target);
        const to = if (ri.via_zig)
            resolveZigTarget(&s.zig_paths, from_path, target) orelse continue
        else
            resolveOne(&s.path_map, from_path, target) orelse continue;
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

/// Resolve an import target against a filled path map. Pure over the map:
/// shared by resolveImports and the Zig alias resolver (tests included).
fn resolveOne(path_map: *const std.StringHashMap(u32), from_path: []const u8, target: []const u8) ?u32 {
    if (target.len == 0) return null;
    std.debug.assert(path_map.count() > 0); // resolveImports filled it first
    // absolute-ish or relative with "." prefix: join against the source dir
    if (target[0] == '.' or target[0] == '/') {
        const dir = std.fs.path.dirname(from_path) orelse "";
        var buf: [512]u8 = undefined;
        const joined = joinNormalized(&buf, dir, target) orelse return null;
        if (path_map.get(joined)) |idx| return idx;
        const noext = stripExtension(joined);
        if (path_map.get(noext)) |idx| return idx;
    } else {
        // zig/python/go style module path relative to project root
        if (path_map.get(target)) |idx| return idx;
        const base = std.fs.path.basename(target);
        if (path_map.get(base)) |idx| return idx;
        const noext = stripExtension(target);
        if (path_map.get(noext)) |idx| return idx;
        const basenoext = stripExtension(base);
        if (path_map.get(basenoext)) |idx| return idx;
    }
    return null;
}

/// Fill the lookup keys: full path, no-ext, basename, basename-no-ext.
fn fillPathMap(b: *builder.Builder, map: *std.StringHashMap(u32)) !void {
    std.debug.assert(map.count() == 0); // built exactly once per scan
    for (b.files.items, 0..) |f, idx| {
        const p = b.slice(f.path);
        try map.put(p, @intCast(idx));
        const noext = stripExtension(p);
        try map.put(noext, @intCast(idx));
        const base = std.fs.path.basename(p);
        try map.put(base, @intCast(idx));
        try map.put(stripExtension(base), @intCast(idx));
    }
}

/// Exact keys only: full path and its stem. Zig import resolution uses
/// this map — a basename like "util.zig" never matches "zzz/util.zig".
fn fillZigPaths(b: *builder.Builder, map: *std.StringHashMap(u32)) !void {
    std.debug.assert(map.count() == 0); // built exactly once per scan
    for (b.files.items, 0..) |f, idx| {
        const p = b.slice(f.path);
        try map.put(p, @intCast(idx));
        try map.put(stripExtension(p), @intCast(idx));
    }
}

/// Zig import resolution: relative to the importing file's directory
/// first, then the exact root-relative path. No basename or stem
/// fallback — `@import("util.zig")` from src/main.zig must bind
/// src/util.zig even when zzz/util.zig exists, and an unresolvable
/// `@import("std/foo.zig")` yields nothing.
fn resolveZigTarget(zig_paths: *const std.StringHashMap(u32), from_path: []const u8, target: []const u8) ?u32 {
    if (target.len == 0) return null;
    std.debug.assert(zig.isPathTarget(target)); // callers pre-filter externals
    const dir = std.fs.path.dirname(from_path) orelse "";
    var buf: [512]u8 = undefined;
    const joined = joinNormalized(&buf, dir, target) orelse return null;
    std.debug.assert(joined.len <= buf.len); // the join stayed in the buffer
    if (zig_paths.get(joined)) |idx| return idx;
    const jnoext = stripExtension(joined);
    if (zig_paths.get(jnoext)) |idx| return idx;
    if (zig_paths.get(target)) |idx| return idx;
    const tnoext = stripExtension(target);
    if (zig_paths.get(tnoext)) |idx| return idx;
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

// ------------------------------------------------------- zig AST path

/// The per-file scratch slab, allocated once from the arena on first use
/// and reused for every subsequent file (FBA re-initialized over it).
fn zigScratch(s: *Scan) ![]u8 {
    if (s.zig_scratch) |slab| return slab;
    const slab = try s.alloc.alloc(u8, zig.scratch_bytes);
    std.debug.assert(slab.len == zig.scratch_bytes);
    s.zig_scratch = slab;
    return slab;
}

/// AST extraction for one .zig file via the shared emitter. False when the
/// structural extractor must handle the file.
fn indexZigAst(s: *Scan, file_idx: u32, content: []const u8) !bool {
    std.debug.assert(s.zig_scratch != null or content.len > 0); // emitter owns emission
    return s.zig.emitFile(file_idx, content, try zigScratch(s));
}

/// Bucketed strict resolution of Zig calls and function references (see
/// ZigResolver). No global name fallback: `std.*`, value receivers and
/// homonyms in other files all drop.
fn resolveZigCalls(s: *Scan) !void {
    var r = ZigResolver.init(s.alloc, s.b, &s.zig_paths);
    try r.indexSymbols(s.alloc);
    try r.indexLocals(s.zig.locals.items, s.alloc);
    try r.indexAliases(s.zig.bindings.items);
    std.debug.assert(r.tables.items.len <= s.b.symbols.items.len); // <= one table per scope
    var edges: usize = 0;
    for (s.zig.calls.items) |zc| {
        if (r.resolveCall(zc)) |callee| {
            try s.b.addEdge(zc.caller, callee);
            edges += 1;
        }
    }
    // Function-as-value references emit the same call edge (documented
    // call-or-reference); only fn_def targets qualify.
    for (s.zig.refs.items) |zr| {
        if (r.resolveRef(zr)) |callee| {
            try s.b.addEdge(zr.caller, callee);
            edges += 1;
        }
    }
    std.debug.assert(edges <= s.zig.calls.items.len + s.zig.refs.items.len);
}

// ----------------------------------------------------------------- tests

/// BSS, not the test thread stack (see zig.zig): a 16 MiB stack array
/// corrupts surrounding frames. Tests run sequentially.
var test_zig_slab: [zig.scratch_bytes]u8 = undefined;

const scoped_a =
    \\pub const A = struct {
    \\    const b = @import("b.zig");
    \\    pub fn go() void {
    \\        b.fromB();
    \\    }
    \\};
    \\pub const C = struct {
    \\    const b = @import("c2.zig");
    \\    pub fn go2() void {
    \\        b.fromB();
    \\    }
    \\};
;

const ref_src =
    \\pub const Point = struct { x: i32 };
    \\pub fn usedFn() void {}
    \\pub fn onlyRef() void {}
    \\pub fn refOnly() void {
    \\    const r = onlyRef;
    \\    _ = r;
    \\}
    \\pub fn passer() void {
    \\    const h = usedFn;
    \\    _ = h;
    \\    usedFn();
    \\}
    \\pub fn shadowedCaller() void {
    \\    usedFn();
    \\}
    \\pub fn fieldUser(v: Point) void {
    \\    _ = v.x;
    \\}
;

fn symbolIdxByName(b: *builder.Builder, name: []const u8) ?u32 {
    for (b.symbols.items, 0..) |s, i| {
        if (std.mem.eql(u8, b.slice(s.name), name)) return @intCast(i);
    }
    return null;
}

fn edgeCount(b: *builder.Builder, caller: u32) usize {
    var n: usize = 0;
    for (b.edges.items) |e| {
        if (e.caller == caller) n += 1;
    }
    return n;
}

fn edgeTo(b: *builder.Builder, caller: u32, callee: u32) bool {
    for (b.edges.items) |e| {
        if (e.caller == caller and e.callee == callee) return true;
    }
    return false;
}

test "zig resolver scopes aliases per container, drops external modules, keeps fn refs" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try builder.Builder.init(&arena);
    var emitter = ZigEmitter{ .alloc = arena.allocator(), .b = &b, .raw_imports = null };

    const a_idx: u32 = try b.addFile("a.zig", 1, 12, 120);
    try std.testing.expect(try emitter.emitFile(a_idx, scoped_a, &test_zig_slab));
    const val_idx: u32 = try b.addFile("val.zig", 1, 16, 160);
    try std.testing.expect(try emitter.emitFile(val_idx, ref_src, &test_zig_slab));
    _ = try b.addFile("b.zig", 1, 1, 25);
    const b_idx: u32 = @intCast(b.files.items.len - 1);
    _ = try b.addFile("c2.zig", 1, 1, 25);
    const c2_idx: u32 = @intCast(b.files.items.len - 1);
    _ = try b.addFile("std.zig", 1, 1, 24);
    const std_idx: u32 = @intCast(b.files.items.len - 1);
    const stdmain =
        \\const std = @import("std");
        \\pub fn main2() void {
        \\    std.alloc();
        \\}
    ;
    _ = try b.addFile("main.zig", 1, 4, 60);
    const main_idx: u32 = @intCast(b.files.items.len - 1);
    try std.testing.expect(try emitter.emitFile(main_idx, stdmain, &test_zig_slab));

    // b/c2/std get their symbols directly (hand-built: no AST round trip)
    const fromB_b = try b.addSymbol(.{ .name = try b.intern("fromB"), .file = @intCast(b_idx), .line = 1, .kind = @backingInt(graph.Kind.fn_def), .flags = graph.SymbolFlags.exported });
    const fromB_c2 = try b.addSymbol(.{ .name = try b.intern("fromB"), .file = @intCast(c2_idx), .line = 1, .kind = @backingInt(graph.Kind.fn_def), .flags = graph.SymbolFlags.exported });
    _ = try b.addSymbol(.{ .name = try b.intern("alloc"), .file = @intCast(std_idx), .line = 1, .kind = @backingInt(graph.Kind.fn_def), .flags = graph.SymbolFlags.exported });

    // fix 5: the `std` import is an external module — no binding at all
    var bindings_for_main: usize = 0;
    for (emitter.bindings.items) |zb| {
        if (b.symbols.items[zb.alias_sym].file == main_idx) bindings_for_main += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), bindings_for_main);
    // fix 6: both container-scoped `b` aliases exist as their own symbols
    try std.testing.expectEqual(@as(usize, 2), emitter.bindings.items.len);

    var path_map = std.StringHashMap(u32).init(arena.allocator());
    try fillPathMap(&b, &path_map);
    var r = ZigResolver.init(arena.allocator(), &b, &path_map);
    try r.indexSymbols(arena.allocator());
    try r.indexLocals(emitter.locals.items, arena.allocator());
    try r.indexAliases(emitter.bindings.items);

    for (emitter.calls.items) |zc| {
        if (r.resolveCall(zc)) |callee| try b.addEdge(zc.caller, callee);
    }
    for (emitter.refs.items) |zr| {
        if (r.resolveRef(zr)) |callee| try b.addEdge(zr.caller, callee);
    }

    // go -> b.zig:fromB, go2 -> c2.zig:fromB (NOT both to b.zig)
    const go = symbolIdxByName(&b, "go").?;
    const go2 = symbolIdxByName(&b, "go2").?;
    try std.testing.expect(edgeTo(&b, go, fromB_b));
    try std.testing.expect(!edgeTo(&b, go, fromB_c2));
    try std.testing.expect(edgeTo(&b, go2, fromB_c2));
    try std.testing.expect(!edgeTo(&b, go2, fromB_b));
    // fix 5: std.alloc() never resolves, even with a repo file named std.zig
    const main2 = symbolIdxByName(&b, "main2").?;
    const alloc_sym = symbolIdxByName(&b, "alloc").?;
    try std.testing.expectEqual(@as(usize, 0), edgeCount(&b, main2));
    try std.testing.expect(!edgeTo(&b, main2, alloc_sym));

    // fix 15a: fn-as-value ref edges once; calls and refs dedupe together
    const passer = symbolIdxByName(&b, "passer").?;
    const used_fn = symbolIdxByName(&b, "usedFn").?;
    try std.testing.expect(edgeTo(&b, passer, used_fn));
    try std.testing.expectEqual(@as(usize, 1), edgeCount(&b, passer)); // call+ref dedupe
    // reference-only: the fn is never called, the value use keeps it alive
    const ref_only = symbolIdxByName(&b, "refOnly").?;
    const only_ref = symbolIdxByName(&b, "onlyRef").?;
    try std.testing.expect(edgeTo(&b, ref_only, only_ref));
    // field access is never even a ref candidate
    const field_user = symbolIdxByName(&b, "fieldUser").?;
    try std.testing.expectEqual(@as(usize, 0), edgeCount(&b, field_user));
}

test "zig imports without a local sibling stay unresolvable" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try builder.Builder.init(&arena);
    var emitter = ZigEmitter{ .alloc = arena.allocator(), .b = &b, .raw_imports = null };
    const main_src =
        \\const u = @import("util.zig");
        \\pub fn go() void {
        \\    u.h();
        \\}
    ;
    const util_src = "pub fn h() void {}\n";
    _ = try b.addFile("main.zig", 1, 5, 60);
    const main_idx: u32 = @intCast(b.files.items.len - 1);
    try std.testing.expect(try emitter.emitFile(main_idx, main_src, &test_zig_slab));
    _ = try b.addFile("zzz/util.zig", 1, 1, 20);
    const zzz_idx: u32 = @intCast(b.files.items.len - 1);
    try std.testing.expect(try emitter.emitFile(zzz_idx, util_src, &test_zig_slab));

    var zig_paths = std.StringHashMap(u32).init(arena.allocator());
    try fillZigPaths(&b, &zig_paths);
    var r = ZigResolver.init(arena.allocator(), &b, &zig_paths);
    try r.indexSymbols(arena.allocator());
    try r.indexLocals(emitter.locals.items, arena.allocator());
    try r.indexAliases(emitter.bindings.items);
    for (emitter.calls.items) |zc| {
        if (r.resolveCall(zc)) |callee| try b.addEdge(zc.caller, callee);
    }
    // main.zig has no sibling util.zig: the zzz namesake must not bind
    const go = symbolIdxByName(&b, "go") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), edgeCount(&b, go));
}

test "zig bare-name resolution defers to locals over container symbols" {
    // A local cannot legally shadow a container declaration (compile
    // error), so the precedence is only reachable on trees that parse but
    // do not compile — exactly where the check must protect the graph.
    // The shadow is therefore fed synthetically, not written as Zig.
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try builder.Builder.init(&arena);
    var emitter = ZigEmitter{ .alloc = arena.allocator(), .b = &b, .raw_imports = null };
    const src =
        \\pub fn usedFn() void {}
        \\pub fn shadowedCaller() void {
        \\    usedFn();
        \\}
    ;
    _ = try b.addFile("val.zig", 1, 5, 60);
    const val_idx: u32 = @intCast(b.files.items.len - 1);
    try std.testing.expect(try emitter.emitFile(val_idx, src, &test_zig_slab));
    const used_fn = symbolIdxByName(&b, "usedFn").?;
    const shadowed = symbolIdxByName(&b, "shadowedCaller").?;

    var zig_paths = std.StringHashMap(u32).init(arena.allocator());
    try fillZigPaths(&b, &zig_paths);
    var r = ZigResolver.init(arena.allocator(), &b, &zig_paths);
    try r.indexSymbols(arena.allocator());
    // the synthetic shadow: without it the same call resolves cleanly
    try emitter.locals.append(arena.allocator(), .{ .owner = shadowed, .name = try b.intern("usedFn") });
    try r.indexLocals(emitter.locals.items, arena.allocator());

    const zc = emitter.calls.items[0];
    try std.testing.expectEqual(shadowed, zc.caller);
    try std.testing.expect(r.resolveCall(zc) == null); // shadow wins
    try std.testing.expect(r.resolveRef(.{ .caller = shadowed, .scope = graph.no_parent, .owner = shadowed, .name = try b.intern("usedFn") }) == null);
    // without the local the same bare name resolves
    try std.testing.expectEqual(used_fn, r.bareLookup(val_idx, graph.no_parent, shadowed + 100, "usedFn", false));
}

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

test "zig imports resolve file-relative, never by basename" {
    var arena = memory.FixedArena.init(64 * 1024 * 1024) catch return error.SkipZigTest;
    defer arena.deinit();
    var b = try builder.Builder.init(&arena);
    var emitter = ZigEmitter{ .alloc = arena.allocator(), .b = &b, .raw_imports = null };
    const main_src =
        \\const u = @import("util.zig");
        \\const sf = @import("std/foo.zig");
        \\
        \\pub fn go() void {
        \\    u.h();
        \\}
        \\
        \\pub fn goSf() void {
        \\    sf.h();
        \\}
    ;
    const util_src = "pub fn h() void {}\n";
    _ = try b.addFile("src/main.zig", 1, 10, 100);
    const main_idx: u32 = @intCast(b.files.items.len - 1);
    try std.testing.expect(try emitter.emitFile(main_idx, main_src, &test_zig_slab));
    _ = try b.addFile("src/util.zig", 1, 1, 20);
    const util_idx: u32 = @intCast(b.files.items.len - 1);
    try std.testing.expect(try emitter.emitFile(util_idx, util_src, &test_zig_slab));
    _ = try b.addFile("zzz/util.zig", 1, 1, 20);
    const zzz_idx: u32 = @intCast(b.files.items.len - 1);
    try std.testing.expect(try emitter.emitFile(zzz_idx, util_src, &test_zig_slab));
    const h_util = symbolIdxByName(&b, "h").?; // first h belongs to src/util.zig
    try std.testing.expectEqual(util_idx, b.symbols.items[h_util].file);
    var h_zzz_id: ?u32 = null;
    for (b.symbols.items, 0..) |s, i| {
        if (std.mem.eql(u8, b.slice(s.name), "h") and s.file == zzz_idx) h_zzz_id = @intCast(i);
    }
    std.debug.assert(h_zzz_id != null); // the zzz sibling really exists

    var zig_paths = std.StringHashMap(u32).init(arena.allocator());
    try fillZigPaths(&b, &zig_paths);
    var r = ZigResolver.init(arena.allocator(), &b, &zig_paths);
    try r.indexSymbols(arena.allocator());
    try r.indexLocals(emitter.locals.items, arena.allocator());
    try r.indexAliases(emitter.bindings.items);
    for (emitter.calls.items) |zc| {
        if (r.resolveCall(zc)) |callee| try b.addEdge(zc.caller, callee);
    }

    // go -> src/util.zig:h, never the zzz sibling
    for (b.symbols.items, 0..) |s, i| std.debug.print("sym {d}: {s}\n", .{ i, b.slice(s.name) });
    const go = symbolIdxByName(&b, "go") orelse return error.TestUnexpectedResult;
    try std.testing.expect(edgeTo(&b, go, h_util));
    try std.testing.expect(h_zzz_id != null and !edgeTo(&b, go, h_zzz_id.?));
    // unresolvable root-relative "std/foo.zig": no edge from goSf at all
    const go_sf = symbolIdxByName(&b, "goSf").?;
    try std.testing.expectEqual(@as(usize, 0), edgeCount(&b, go_sf));
}
