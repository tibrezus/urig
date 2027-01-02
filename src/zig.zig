//! Zig AST extractor (std.zig.Ast): real declarations, containers and spans
//! for `.zig` files, plus the strict scope facts — import bindings, call
//! chains, function locals — that the import-scoped symbol table resolves.
//! Pure module: every allocation goes through the passed allocator (a
//! FixedBufferAllocator over a reused scratch slab). No recursion: container
//! members are walked with a fixed frame stack; line lookup is a binary
//! search over a line-start table.

const std = @import("std");
const graph = @import("graph.zig");

/// Files above this size never reach the AST parser (structural fallback).
pub const max_parse_bytes: usize = 512 * 1024;
/// Per-file scratch slab size (one lazily allocated arena block, reused).
pub const scratch_bytes: usize = 16 << 20;
/// Longest dotted call chain captured (`a.b.c.d(`); longer chains drop.
pub const max_chain_segs: usize = 4;
/// Fixed frame-stack depth for the container walk (bounds nesting).
pub const max_container_frames: usize = 64;
/// Longest signature line kept on a symbol record.
pub const max_sig_bytes: usize = 160;

pub const RawSym = struct {
    name: []const u8,
    kind: u8,
    flags: u8,
    line: u32,
    line_end: u32,
    /// Slot index of the container symbol, or graph.no_parent at file root.
    parent_slot: u32,
    sig: []const u8,
};

/// `const alias = @import("<target>")`; target has quotes stripped and
/// points into the parsed source text.
pub const Binding = struct { alias: []const u8, target: []const u8 };

pub const ZigCall = struct {
    /// Slot of the fn/test whose body contains the call (the edge's caller).
    caller_slot: u32,
    /// Slot of that fn's nearest container ancestor, no_parent at file root:
    /// start of the bare-name container-chain lookup.
    scope_slot: u32,
    /// Slot whose locals shadow bare names for this call (same fn body).
    owner_slot: u32,
    /// Left-aligned chain segments: valid at 0..nseg-1, root first.
    segs: [max_chain_segs][]const u8,
    nseg: u8,
};

pub const ZigLocal = struct { owner_slot: u32, name: []const u8 };

/// A function used as a value (not called): recorded when an identifier
/// inside a fn/test body is NOT followed by `(` and passes the same
/// chain-root guards as calls (no preceding `.`, single segment, not a
/// declaration name). Resolution keeps only `fn_def` targets, so consts
/// and import aliases never flood the fan-in hubs.
pub const ZigRef = struct { owner_slot: u32, scope_slot: u32, name: []const u8 };

pub const Collection = struct {
    symbols: []RawSym,
    bindings: []Binding,
    calls: []ZigCall,
    locals: []ZigLocal,
    refs: []ZigRef,
    /// Every `@import("<target>")` string in the file (whole token scan):
    /// in-body `_ = @import("x.zig")` test pulls and container-level
    /// aliases must keep their import edges.
    imports: [][]const u8,
};

/// True when an import target names a file path and may resolve inside the
/// indexed tree. Anything else (`std`, `builtin`, `root`, another module
/// name, or the empty string from the legal `@import("")`) is external:
/// no import edge, no binding, no calls. Emptiness is INPUT here, not an
/// invariant: it must never be asserted.
pub fn isPathTarget(target: []const u8) bool {
    if (target.len == 0) return false; // `@import("")` is legal input
    if (target[0] == '.' or target[0] == '/') return true;
    return std.mem.endsWith(u8, target, ".zig");
}

/// Keywords whose chained use drives one parser frame each in
/// std.zig.Parse (the reviewed stack-overflow drivers all live here). A
/// plain identifier never recurses by itself.
/// Token tags that do NOT drive parser recursion: operands, the
/// separators that close or delimit, and end-of-file. Everything else —
/// every keyword, every operator, and `.invalid` bytes — counts as a
/// recursion-capable token. This table is spelled out member by member so
/// a stdlib tag rename fails to compile instead of silently miscounting.
const non_driving_tags = [_]std.zig.Token.Tag{
    .identifier,
    .number_literal,
    .string_literal,
    .multiline_string_literal_line,
    .char_literal,
    .builtin, // a name (@import, @compileError): its parens drive, it does not
    .doc_comment,
    .container_doc_comment,
    .eof,
    .semicolon,
    .comma,
    .r_paren,
    .r_bracket,
    .r_brace,
    .period,
};

fn isNonDrivingTag(tag: std.zig.Token.Tag) bool {
    std.debug.assert(non_driving_tags.len == 15); // the reviewed set
    for (non_driving_tags) |t| {
        if (t == tag) return true;
    }
    return false;
}

/// Counted-token budget: the number of tokens of `src` that are not
/// operands or closing/separator tokens.
///
/// Why this bounds the parser: std.zig.Parse is recursive descent, so
/// every additional recursion frame is entered through at least one token
/// that is neither an operand (identifier, number, string, char,
/// multiline string line) nor a closer/separator (`;` `,` `)` `]` `}`
/// `.`), with only a fixed chain of ~15 precedence functions on top.
/// Because there is no reset anywhere in the count, no ordering of tokens
/// — alternating keywords, comma-separated headers, keyword soup — can
/// hide depth the way the earlier brace/keyword heuristics leaked.
///
/// Measured ambient-stack crash floors (ReleaseSafe, 8 MiB stack, counted
/// tokens before the parser overflows): `(` 7 396, `[` 12 717, `@foo(`
/// 14 792, `fn () ` 17 530, `{` 17 678, `?` 26 072, `*` 26 069,
/// `return` 45 339 — shape-dependent because frames differ. The cap of
/// 6000 sits under the smallest of them with room, and is chosen against
/// the largest file of this repository (src/extract.zig, 3 775 counted
/// tokens, shallow nesting): every repo file stays on the AST path. On
/// the dedicated parse stack (`parse_stack_bytes`) the measured floors
/// are 15 400+ counted tokens in Debug and 45 000+ in ReleaseSafe — this
/// budget only decides which extractor runs; depth safety is the
/// Early-aborting token count (the tokenizer is iterative and never
/// recurses; it reports `.invalid`/`.eof` for bad input, and `.invalid`
/// bytes count as drivers — unparsable input is conservative input).
pub fn tokenBudget(src: [:0]const u8) u32 {
    std.debug.assert(src.len > 0); // callers never hand over empty content
    var tok: std.zig.Tokenizer = .init(src);
    var count: u32 = 0;
    while (true) {
        const t = tok.next();
        if (t.tag == .eof) break;
        if (isNonDrivingTag(t.tag)) continue;
        count += 1;
        std.debug.assert(count > 0); // u32 headroom
        if (count > max_parse_tokens) return count; // bounded work: stop here
    }
    std.debug.assert(count <= max_parse_tokens); // over() returned earlier
    return count;
}

/// Parse `src` and collect its symbols, bindings, calls and locals.
/// Returns null when the file must fall back to the structural extractor:
/// nesting guard tripped, oversized, parse OOM, or syntax errors present.
/// Stack we own for the recursive-descent parse: a virtual reservation
/// (lazily committed page by page on Linux), sized so the worst in-cap
/// parse fits in BOTH build modes — Debug parser frames measure ~3.4 KB
/// per level vs ~1.1 KB in ReleaseSafe, which is exactly the mode gap
/// that crashed the old ambient-8-MiB-stack arrangement at 1 272 counted
/// tokens. Measured on this stack: the Debug parse overflows between
/// 15 000 and 15 400 counted tokens (nested `(`), ReleaseSafe well above
/// 45 000 — the cap of 6 000 is 2.6x below the Debug floor. Measured
/// stack cost is ~13.1 KB per counted token (192 MiB / 15 400), so the
/// 6 000-token cap uses ~78 MB (~0.41 of this stack).
///
/// Platform split: Darwin's pthread rejects stacks above 64 MiB inside an
/// assert (std/Thread.zig pthread_attr_setstacksize), which would abort
/// `urig index` at startup — so macOS gets a 64 MiB stack and a cap
/// derived from the same measured per-token cost (64 MiB / 13.1 KB ~= a
/// 5 100-token floor; 2 400 = 5 100 / 2.1, keeping >2x margin). At the
/// macOS cap a parse uses ~31 MB of its 64 MiB. Consequence on macOS:
/// this repository's largest files (extract.zig 3 775, zig.zig, cli.zig
/// counted tokens) exceed the cap and take the structural extractor — a
/// documented precision loss, not a crash.
pub const parse_stack_bytes: usize = if (@import("builtin").os.tag == .macos) 64 << 20 else 192 << 20;
/// Derived from the same per-counted-token measurement (see
/// `parse_stack_bytes`): floor ~= stack / 13.1 KB, cap = floor / 2.1.
/// Measured per-counted-token stack cost is ~13.1 KB (192 MiB / 15 400),
/// so a linux cap-sized parse uses ~78 MB (~0.41 of the stack).
pub const max_parse_tokens: u32 = if (@import("builtin").os.tag == .macos) 2_400 else 6_000;

comptime {
    // cap x ~3 frames/token x ~3.5 KB/frame (measured Debug worst) must
    // fit in half the stack, on every platform we build for:
    //   linux:  6000 x 3 x 3500 =  63 MB <= 96 MB (192 MiB / 2)
    //   macos:  2400 x 3 x 3500 = 25.2 MB <= 32 MB (64 MiB / 2)
    std.debug.assert(max_parse_tokens * 3 * 3_500 <= parse_stack_bytes / 2);
}

pub fn collect(fba: std.mem.Allocator, src: [:0]const u8) ?Collection {
    std.debug.assert(src.len > 0); // callers never hand over empty content
    if (src.len > max_parse_bytes) return null;
    if (tokenBudget(src) > max_parse_tokens) return null;

    // Parse and walk on a thread with the stack we chose: parser frames
    // stop depending on the ambient 8 MiB stack or the user's ulimit. The
    // thread writes into `fba` (our scratch slab) and `src` (our NUL
    // copy); join() gives happens-before, so the returned Collection
    // slices are valid on this thread. A spawn failure is a parse
    // failure like any other: the caller falls back to the structural
    // extractor. Cost: one spawn+join per .zig file.
    const Worker = struct {
        fn run(alloc: std.mem.Allocator, s: [:0]const u8, out: *?Collection) void {
            out.* = collectOnSpawnedStack(alloc, s);
        }
    };
    var result: ?Collection = null;
    const thread = std.Thread.spawn(.{ .stack_size = parse_stack_bytes }, Worker.run, .{ fba, src, &result }) catch return null;
    thread.join();
    return result;
}

/// The plain collect body (parse + walk), run on the spawned stack.
fn collectOnSpawnedStack(fba: std.mem.Allocator, src: [:0]const u8) ?Collection {
    const tree = std.zig.Ast.parse(fba, src, .{ .recover = true, .mode = .zig }) catch return null;
    // Fatal errors leave the root node uninitialized: any rootDecls() call
    // past this point is undefined behaviour unless the gate holds.
    if (tree.errors.len != 0) return null;

    var c: Collector = .{
        .fba = fba,
        .tree = tree,
        .line_starts = buildLineTable(fba, src) orelse return null,
        .syms = .empty,
        .binds = .empty,
        .calls = .empty,
        .locals = .empty,
        .refs = .empty,
        .imports = .empty,
    };
    for (tree.rootDecls()) |decl| {
        if (!c.decl(decl, graph.no_parent)) return null; // OOM inside walk
    }
    if (!c.drainFrames()) return null;
    if (!c.scanImports()) return null;
    std.debug.assert(c.syms.items.len <= std.math.maxInt(u32));
    std.debug.assert(c.binds.items.len <= c.syms.items.len); // one alias symbol per binding
    return .{
        .symbols = c.syms.items,
        .bindings = c.binds.items,
        .calls = c.calls.items,
        .locals = c.locals.items,
        .refs = c.refs.items,
        .imports = c.imports.items,
    };
}

const Frame = struct {
    container_slot: u32,
    members: []const std.zig.Ast.Node.Index,
    idx: usize,
};

const Collector = struct {
    fba: std.mem.Allocator,
    tree: std.zig.Ast,
    line_starts: []const u32,
    syms: std.ArrayList(RawSym),
    binds: std.ArrayList(Binding),
    calls: std.ArrayList(ZigCall),
    locals: std.ArrayList(ZigLocal),
    refs: std.ArrayList(ZigRef),
    imports: std.ArrayList([]const u8),
    frames: [max_container_frames]Frame = undefined,
    /// fullContainerDecl/fullFnProto return slices pointing INTO the caller's
    /// buffer; these live per frame for the whole traversal so member and
    /// param slices never dangle. One fn buffer is enough: fn bodies are
    /// processed to completion before the next fn is classified.
    member_bufs: [max_container_frames][2]std.zig.Ast.Node.Index = undefined,
    fn_buf: [1]std.zig.Ast.Node.Index = undefined,
    depth: usize = 0,

    /// Classify one declaration node at file root or inside a container.
    /// False only on allocation failure.
    fn decl(c: *Collector, node: std.zig.Ast.Node.Index, parent_slot: u32) bool {
        return switch (c.tree.nodeTag(node)) {
            // Struct fields and enum members: never symbols, never recursed.
            .container_field, .container_field_align, .container_field_init => true,
            .fn_decl => c.addFn(node, parent_slot),
            .test_decl => c.addTest(node, parent_slot),
            else => c.declFallback(node, parent_slot),
        };
    }

    /// Extern fn prototypes, var declarations, everything else skipped.
    fn declFallback(c: *Collector, node: std.zig.Ast.Node.Index, parent_slot: u32) bool {
        const tag = c.tree.nodeTag(node);
        // Fields are handled explicitly in decl(); if one ever lands here the
        // skip arm was removed — loud failure beats silent acceptance.
        std.debug.assert(tag != .container_field and tag != .container_field_align and tag != .container_field_init);
        if (tag != .fn_decl and c.tree.fullFnProto(&c.fn_buf, node) != null) {
            return c.addFnProto(node, parent_slot);
        }
        if (c.tree.fullVarDecl(node)) |vd| return c.addVar(node, vd, parent_slot);
        return true; // comptime blocks, usingnamespace, …: no symbol
    }

    fn pushSym(c: *Collector, sym: RawSym) ?u32 {
        std.debug.assert(sym.name.len > 0); // symbols are always named
        std.debug.assert(sym.line >= 1); // line numbers are 1-based
        const slot: u32 = @intCast(c.syms.items.len);
        c.syms.append(c.fba, sym) catch return null;
        std.debug.assert(slot + 1 == c.syms.items.len);
        return slot;
    }

    fn addFn(c: *Collector, node: std.zig.Ast.Node.Index, parent_slot: u32) bool {
        const fp = c.tree.fullFnProto(&c.fn_buf, node);
        std.debug.assert(fp != null); // .fn_decl always carries a fn proto
        const slot = c.symFromProto(node, fp.?, parent_slot) orelse return false;
        const body = c.tree.nodeData(node).node_and_node[1];
        return c.addParamLocals(slot, fp.?) and c.scanBody(slot, parent_slot, body);
    }

    fn addFnProto(c: *Collector, node: std.zig.Ast.Node.Index, parent_slot: u32) bool {
        var buf: [1]std.zig.Ast.Node.Index = undefined;
        const fp = c.tree.fullFnProto(&buf, node);
        std.debug.assert(fp != null);
        // extern fn declarations carry no body: nothing to scan.
        return c.symFromProto(node, fp.?, parent_slot) != null;
    }

    fn addTest(c: *Collector, node: std.zig.Ast.Node.Index, parent_slot: u32) bool {
        const name = c.testName(node) orelse return false;
        const slot = c.pushSym(.{
            .name = name,
            .kind = @backingInt(graph.Kind.fn_def),
            .flags = graph.SymbolFlags.is_test, // tests carry no other flag
            .line = c.lineOfToken(c.tree.firstToken(node)),
            .line_end = c.lineOfToken(c.tree.lastToken(node)),
            .parent_slot = parent_slot,
            .sig = c.sigOf(node),
        }) orelse return false;
        const body = c.tree.nodeData(node).opt_token_and_node[1];
        return c.scanBody(slot, parent_slot, body);
    }

    fn addVar(c: *Collector, node: std.zig.Ast.Node.Index, vd: std.zig.Ast.full.VarDecl, parent_slot: u32) bool {
        const name_tok = vd.ast.mut_token + 1;
        std.debug.assert(c.tree.tokenTag(name_tok) == .identifier);
        std.debug.assert(parent_slot == graph.no_parent or parent_slot < c.syms.items.len); // container precedes
        const name = c.tree.tokenSlice(name_tok);
        const exported = c.varExported(vd);
        const init = vd.ast.init_node.unwrap() orelse return c.addPlainVar(node, name, parent_slot, exported);
        if (c.depth >= max_container_frames) return c.addPlainVar(node, name, parent_slot, exported);
        if (c.containerInit(&c.member_bufs[c.depth], init)) |members| {
            const slot = c.pushSym(.{
                .name = name,
                .kind = @backingInt(graph.Kind.type_def),
                .flags = graph.SymbolFlags.container | (if (exported) graph.SymbolFlags.exported else 0),
                .line = c.lineOfToken(c.tree.firstToken(node)),
                .line_end = c.lineOfToken(c.tree.lastToken(node)),
                .parent_slot = parent_slot,
                .sig = c.sigOf(node),
            }) orelse return false;
            return c.pushFrame(slot, members);
        }
        if (c.importTarget(init)) |target| {
            c.binds.append(c.fba, .{ .alias = name, .target = target }) catch return false;
            return c.pushSym(.{
                .name = name,
                .kind = @backingInt(graph.Kind.module_def),
                .flags = 0,
                .line = c.lineOfToken(c.tree.firstToken(node)),
                .line_end = c.lineOfToken(c.tree.lastToken(node)),
                .parent_slot = parent_slot,
                .sig = c.sigOf(node),
            }) != null;
        }
        return c.addPlainVar(node, name, parent_slot, exported);
    }

    fn varExported(c: *Collector, vd: std.zig.Ast.full.VarDecl) bool {
        if (vd.visib_token != null) return true;
        if (vd.extern_export_token) |t| return c.tree.tokenTag(t) == .keyword_export;
        return false;
    }

    fn addPlainVar(c: *Collector, node: std.zig.Ast.Node.Index, name: []const u8, parent_slot: u32, exported: bool) bool {
        return c.pushSym(.{
            .name = name,
            .kind = @backingInt(graph.Kind.const_def),
            .flags = if (exported) graph.SymbolFlags.exported else 0,
            .line = c.lineOfToken(c.tree.firstToken(node)),
            .line_end = c.lineOfToken(c.tree.lastToken(node)),
            .parent_slot = parent_slot,
            .sig = c.sigOf(node),
        }) != null;
    }

    fn pushFrame(c: *Collector, container_slot: u32, members: []const std.zig.Ast.Node.Index) bool {
        std.debug.assert(container_slot < c.syms.items.len); // container already pushed
        if (c.depth >= max_container_frames) return true; // guard: stop descending
        std.debug.assert(c.depth < c.frames.len);
        c.frames[c.depth] = .{ .container_slot = container_slot, .members = members, .idx = 0 };
        c.depth += 1;
        std.debug.assert(c.depth <= c.frames.len);
        return true;
    }

    /// Iteratively drain the frame stack: every pending container's members
    /// are classified with the container's slot as their parent.
    fn drainFrames(c: *Collector) bool {
        while (c.depth > 0) {
            const frame = &c.frames[c.depth - 1];
            std.debug.assert(frame.idx <= frame.members.len);
            if (frame.idx >= frame.members.len) {
                c.depth -= 1;
                continue;
            }
            const member = frame.members[frame.idx];
            frame.idx += 1;
            const container_slot = frame.container_slot;
            std.debug.assert(container_slot < c.syms.items.len); // parent is live
            if (!c.decl(member, container_slot)) return false;
        }
        std.debug.assert(c.depth == 0);
        return true;
    }

    /// The init node's member list when it declares a container, else null.
    /// `buf` must outlive the returned slice: small containers return
    /// members pointing into it (std.zig.Ast buffer-returning accessor).
    fn containerInit(c: *Collector, buf: *[2]std.zig.Ast.Node.Index, init: std.zig.Ast.Node.Index) ?[]const std.zig.Ast.Node.Index {
        const cd = c.tree.fullContainerDecl(buf, init) orelse return null;
        std.debug.assert(cd.ast.members.len <= 2 or cd.ast.members.ptr != buf); // large containers point into tree.extra
        return cd.ast.members;
    }

    /// The import path (quotes stripped) when init is `@import("…")`.
    fn importTarget(c: *Collector, init: std.zig.Ast.Node.Index) ?[]const u8 {
        switch (c.tree.nodeTag(init)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => return null,
        }
        const main_tok = c.tree.nodeMainToken(init);
        if (!std.mem.eql(u8, c.tree.tokenSlice(main_tok), "@import")) return null;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const params = c.tree.builtinCallParams(&buf, init) orelse return null;
        if (params.len != 1) return null;
        if (c.tree.nodeTag(params[0]) != .string_literal) return null;
        const lit = c.tree.tokenSlice(c.tree.nodeMainToken(params[0]));
        std.debug.assert(lit.len >= 2); // tokenizer guarantees closed quotes
        const target = lit[1 .. lit.len - 1];
        std.debug.assert(target.len + 2 == lit.len); // both quotes stripped
        return target;
    }

    /// Emit the fn symbol record for a declaration carrying a fn proto and
    /// return its slot.
    fn symFromProto(c: *Collector, node: std.zig.Ast.Node.Index, fp: std.zig.Ast.full.FnProto, parent_slot: u32) ?u32 {
        const name_tok = fp.name_token orelse return null; // anonymous: skip
        var flags: u8 = 0;
        if (fp.visib_token != null) flags |= graph.SymbolFlags.exported;
        if (fp.extern_export_inline_token) |t| {
            if (c.tree.tokenTag(t) == .keyword_export) flags |= graph.SymbolFlags.exported;
        }
        std.debug.assert(c.tree.tokenTag(name_tok) == .identifier);
        return c.pushSym(.{
            .name = c.tree.tokenSlice(name_tok),
            .kind = @backingInt(graph.Kind.fn_def),
            .flags = flags,
            .line = c.lineOfToken(c.tree.firstToken(node)),
            .line_end = c.lineOfToken(c.tree.lastToken(node)),
            .parent_slot = parent_slot,
            .sig = c.sigOf(node),
        });
    }

    fn testName(c: *Collector, node: std.zig.Ast.Node.Index) ?[]const u8 {
        const opt = c.tree.nodeData(node).opt_token_and_node[0].unwrap() orelse return "test";
        const lit = c.tree.tokenSlice(opt);
        std.debug.assert(lit.len >= 1); // quoted literal or bare identifier
        if (lit[0] != '"') return lit; // `test identifier` form
        if (lit.len < 2) return "test";
        return lit[1 .. lit.len - 1];
    }

    fn addParamLocals(c: *Collector, slot: u32, fp: std.zig.Ast.full.FnProto) bool {
        std.debug.assert(slot < c.syms.items.len); // fn symbol already pushed
        var it = fp.iterate(&c.tree);
        while (it.next()) |param| {
            const name_tok = param.name_token orelse continue;
            std.debug.assert(c.tree.tokenTag(name_tok) == .identifier);
            c.locals.append(c.fba, .{ .owner_slot = slot, .name = c.tree.tokenSlice(name_tok) }) catch return false;
        }
        return true;
    }

    /// Token scan of a fn/test body: call chains and local bindings.
    fn scanBody(c: *Collector, caller_slot: u32, scope_slot: u32, body: std.zig.Ast.Node.Index) bool {
        std.debug.assert(caller_slot < c.syms.items.len); // owner symbol exists
        std.debug.assert(scope_slot == graph.no_parent or scope_slot < caller_slot); // containers precede members
        const t0 = c.tree.firstToken(body);
        const t1 = c.tree.lastToken(body);
        std.debug.assert(t0 <= t1); // a block always wraps its tokens
        var t = t0;
        while (t <= t1) : (t += 1) {
            switch (c.tree.tokenTag(t)) {
                .keyword_const, .keyword_var => {
                    if (t + 1 <= t1 and c.tree.tokenTag(t + 1) == .identifier) {
                        c.locals.append(c.fba, .{ .owner_slot = caller_slot, .name = c.tree.tokenSlice(t + 1) }) catch return false;
                    }
                },
                .pipe => {
                    if (t + 2 <= t1 and c.tree.tokenTag(t + 1) == .identifier and c.tree.tokenTag(t + 2) == .pipe) {
                        c.locals.append(c.fba, .{ .owner_slot = caller_slot, .name = c.tree.tokenSlice(t + 1) }) catch return false;
                    }
                },
                .identifier => {
                    if (!c.callAt(caller_slot, scope_slot, t, t1, t0)) return false;
                    if (!c.refAt(caller_slot, scope_slot, t, t1)) return false;
                },
                else => {},
            }
        }
        return true;
    }

    /// Record a call when the identifier at `t` is the last segment of a
    /// chain immediately followed by `(`. Declaration names (`fn foo(`),
    /// builtin calls (`@import(`) and value-rooted forms (`.lit(`, `f().g(`)
    /// are excluded.
    fn callAt(c: *Collector, caller_slot: u32, scope_slot: u32, t: std.zig.Ast.TokenIndex, t1: std.zig.Ast.TokenIndex, t0: std.zig.Ast.TokenIndex) bool {
        var paren = t + 1;
        while (paren <= t1 and c.tree.tokenTag(paren) == .doc_comment) paren += 1;
        if (paren > t1 or c.tree.tokenTag(paren) != .l_paren) return true;
        if (t >= 1 and c.tree.tokenTag(t - 1) == .keyword_fn) return true; // decl name

        var segs: [max_chain_segs][]const u8 = undefined;
        segs[max_chain_segs - 1] = c.tree.tokenSlice(t);
        var n: usize = 1;
        var j = t;
        while (n < max_chain_segs and j >= t0 + 2 and
            c.tree.tokenTag(j - 1) == .period and c.tree.tokenTag(j - 2) == .identifier)
        {
            n += 1;
            segs[max_chain_segs - n] = c.tree.tokenSlice(j - 2);
            j -= 2;
        }
        // Rooted by an enum literal or a call result: not a nameable path.
        if (j >= 1 and c.tree.tokenTag(j - 1) == .period) return true;
        if (n == 1 and j >= 1 and c.tree.tokenTag(j - 1) == .r_paren) return true;

        std.debug.assert(n >= 1 and n <= max_chain_segs); // chain size held
        std.debug.assert(segs[max_chain_segs - 1].len > 0); // callee segment named
        // Left-align the chain before storing: consumers index 0..nseg-1.
        var out: [max_chain_segs][]const u8 = undefined;
        for (0..n) |k| out[k] = segs[max_chain_segs - n + k];
        std.debug.assert(out[0].len > 0); // root segment named after the shift
        c.calls.append(c.fba, .{
            .caller_slot = caller_slot,
            .scope_slot = scope_slot,
            .owner_slot = caller_slot,
            .segs = out,
            .nseg = @intCast(n),
        }) catch return false;
        return true;
    }

    /// Whole-token `@import` scan: builtin call whose single parameter is
    /// a string literal. Container bindings are re-found here
    /// (resolveImports dedupes); in-body imports appear only here.
    fn scanImports(c: *Collector) bool {
        const last = c.tree.tokens.len - 1; // eof token
        std.debug.assert(last >= 1);
        var t: std.zig.Ast.TokenIndex = 0;
        while (t + 2 < last) : (t += 1) {
            if (c.tree.tokenTag(t) != .builtin) continue;
            if (!std.mem.eql(u8, c.tree.tokenSlice(t), "@import")) continue;
            if (c.tree.tokenTag(t + 1) != .l_paren) continue;
            if (c.tree.tokenTag(t + 2) != .string_literal) continue;
            const lit = c.tree.tokenSlice(t + 2);
            std.debug.assert(lit.len >= 2); // tokenizer guarantees closed quotes
            c.imports.append(c.fba, lit[1 .. lit.len - 1]) catch return false;
        }
        std.debug.assert(c.imports.items.len <= last); // at most one per `(`
        return true;
    }

    /// Record a function-as-value reference candidate: identifier not
    /// followed by `(`, not preceded by `fn`/`.` (declaration name, field
    /// or enum literal). Single-segment by construction.
    fn refAt(c: *Collector, caller_slot: u32, scope_slot: u32, t: std.zig.Ast.TokenIndex, t1: std.zig.Ast.TokenIndex) bool {
        std.debug.assert(c.tree.tokenTag(t) == .identifier);
        var next = t + 1;
        while (next <= t1 and c.tree.tokenTag(next) == .doc_comment) next += 1;
        if (next <= t1 and c.tree.tokenTag(next) == .l_paren) return true; // call territory
        if (t >= 1) {
            const before = c.tree.tokenTag(t - 1);
            // declaration name, field or enum literal
            if (before == .keyword_fn or before == .period) return true;
            // `break :label` / `continue :label`: a label use, not a function
            if (before == .colon) return true;
            if (t >= 2 and (before == .identifier or before == .colon)) {
                const before2 = c.tree.tokenTag(t - 2);
                if (before2 == .keyword_break or before2 == .keyword_continue) return true;
            }
        }
        // a label DECLARATION (`blk: { …`): never a function reference
        if (next <= t1 and c.tree.tokenTag(next) == .colon) return true;
        const name = c.tree.tokenSlice(t);
        std.debug.assert(name.len > 0); // identifier token is never empty
        std.debug.assert(c.tree.tokenTag(t) == .identifier); // ref, not keyword
        c.refs.append(c.fba, .{
            .owner_slot = caller_slot,
            .scope_slot = scope_slot,
            .name = name,
        }) catch return false;
        return true;
    }

    fn sigOf(c: *Collector, node: std.zig.Ast.Node.Index) []const u8 {
        const src = c.tree.getNodeSource(node);
        std.debug.assert(src.len > 0); // declarations always carry source
        const nl = std.mem.indexOfScalar(u8, src, '\n') orelse src.len;
        const line = std.mem.trim(u8, src[0..nl], " \t\r");
        std.debug.assert(line.len <= src.len);
        return line[0..@min(line.len, max_sig_bytes)];
    }

    fn lineOfToken(c: *Collector, tok: std.zig.Ast.TokenIndex) u32 {
        return c.lineOf(c.tree.tokenStart(tok));
    }

    /// 1-based line number of a byte offset via binary search over the
    /// line-start table.
    fn lineOf(c: *Collector, off: u32) u32 {
        std.debug.assert(c.line_starts.len > 0);
        var lo: usize = 0;
        var hi: usize = c.line_starts.len - 1;
        std.debug.assert(c.line_starts[lo] <= off); // table starts at 0
        while (lo < hi) {
            const mid = (lo + hi + 1) / 2;
            if (c.line_starts[mid] <= off) lo = mid else hi = mid - 1;
        }
        std.debug.assert(c.line_starts[lo] <= off);
        return @intCast(lo + 1);
    }
};

/// Offsets of every line start (table[0] == 0), for binary-searched lines.
fn buildLineTable(fba: std.mem.Allocator, src: [:0]const u8) ?[]const u32 {
    var starts: std.ArrayList(u32) = .empty;
    starts.append(fba, 0) catch return null;
    for (src, 0..) |c, i| {
        if (c == '\n' and i + 1 < src.len) {
            std.debug.assert(starts.items[starts.items.len - 1] < i + 1); // strictly rising
            starts.append(fba, @intCast(i + 1)) catch return null;
        }
    }
    std.debug.assert(starts.items.len >= 1);
    std.debug.assert(starts.items[0] == 0);
    return starts.items;
}

// ------------------------------------------------------------------ tests

const test_slab: usize = 4 * 1024 * 1024;

/// BSS, not the test thread stack: a multi-megabyte stack array corrupts
/// the frames around it. Tests run sequentially, so one shared slab is safe.
var test_slab_bytes: [test_slab]u8 = undefined;

fn collectFor(src: []const u8) ?Collection {
    var fba = std.heap.FixedBufferAllocator.init(&test_slab_bytes);
    const zsrc = fba.allocator().dupeSentinel(u8, src, 0) catch return null;
    return collect(fba.allocator(), zsrc);
}

fn findRaw(coll: Collection, name: []const u8) ?RawSym {
    for (coll.symbols) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

fn expectContainsName(coll: Collection, name: []const u8) !void {
    try std.testing.expect(findRaw(coll, name) != null);
}

test "tokenBudget refuses every reviewed crash input" {
    const allocator = std.testing.allocator;
    const Case = struct { prefix: []const u8, unit: []const u8, n: usize, middle: []const u8, close: []const u8, suffix: []const u8 };
    const cases = [_]Case{
        .{ .prefix = "const x = ", .unit = "fn () ", .n = 9_000, .middle = "", .close = "", .suffix = ";" },
        .{ .prefix = "const x = ", .unit = "anyframe->", .n = 30_000, .middle = "", .close = "", .suffix = ";" },
        .{ .prefix = "const x = ", .unit = "for (a, b) ", .n = 30_000, .middle = "", .close = "", .suffix = ";" },
        .{ .prefix = "const x = ", .unit = "fn (a: u8, b: u8) ", .n = 10_000, .middle = "", .close = "", .suffix = ";" },
        .{ .prefix = "const x = ", .unit = "comptime ", .n = 50_000, .middle = "", .close = "", .suffix = "1;" },
        .{ .prefix = "const x = ", .unit = "if (a) 1 else ", .n = 35_000, .middle = "", .close = "", .suffix = "2;" },
        .{ .prefix = "fn f() void {", .unit = "{", .n = 20_000, .middle = "", .close = "}", .suffix = "" },
        .{ .prefix = "const x = ", .unit = "struct {", .n = 8_000, .middle = " } ", .close = "}", .suffix = ";" },
        .{ .prefix = "const x = ", .unit = "(", .n = 8_000, .middle = "", .close = ")", .suffix = ";" },
        .{ .prefix = "const x = ", .unit = "f(a, ", .n = 20_000, .middle = "1", .close = ")", .suffix = ";" },
        .{ .prefix = "const x = ", .unit = "~", .n = 160_000, .middle = "1", .close = "", .suffix = ";" },
    };
    std.debug.assert(cases.len == 11); // every reviewed refusal, all rounds
    for (cases) |d| {
        const total = d.prefix.len + d.unit.len * d.n + d.middle.len + d.close.len + d.suffix.len;
        const buf: [:0]u8 = try allocator.allocSentinel(u8, total, 0);
        defer allocator.free(buf);
        var at: usize = 0;
        @memcpy(buf[at..][0..d.prefix.len], d.prefix);
        at += d.prefix.len;
        var k: usize = 0;
        while (k < d.n) : (k += 1) {
            @memcpy(buf[at..][0..d.unit.len], d.unit);
            at += d.unit.len;
        }
        @memcpy(buf[at..][0..d.middle.len], d.middle);
        at += d.middle.len;
        @memcpy(buf[at..][0..d.close.len], d.close);
        at += d.close.len;
        @memcpy(buf[at..][0..d.suffix.len], d.suffix);
        at += d.suffix.len;
        std.debug.assert(at == total); // assembled exactly
        try std.testing.expect(tokenBudget(buf) > max_parse_tokens);
        try std.testing.expect(collectFor(buf) == null); // refused, not parsed
    }
}

test "tokenBudget keeps this repository's own files on the AST path" {
    const files = [_][]const u8{
        "args.zig",   "builder.zig", "cli.zig",   "extract.zig", "findings.zig",
        "format.zig", "graph.zig",   "json.zig",  "lang.zig",    "main.zig",
        "mcp.zig",    "memory.zig",  "query.zig", "server.zig",  "sort.zig",
    };
    std.debug.assert(files.len == 15); // every sibling source file
    var largest: u32 = 0;
    var largest_file: []const u8 = "";
    inline for (files) |f| {
        const budget = tokenBudget(@embedFile(f));
        std.debug.print("{s}: {d}\n", .{ f, budget });
        try std.testing.expect(budget > 0); // real files always count something
        try std.testing.expect(budget < max_parse_tokens); // the real gate
        // and the AST extractor accepts every one of them
        try std.testing.expect(collectFor(@embedFile(f)) != null);
        if (budget > largest) {
            largest = budget;
            largest_file = f;
        }
    }
    // the largest file of the tree, pinned: measured 3775 on the current
    // tree (extract.zig) — 4.8x under the 18 000-token crash floor
    try std.testing.expectEqualStrings("extract.zig", largest_file);
    try std.testing.expect(largest <= 3800);
    try std.testing.expect(largest >= 3600); // guards a silent under-count
}

test "collect parses at the exact token cap on the owned stack" {
    const allocator = std.testing.allocator;
    // ( x 6000 = exactly max_parse_tokens counted tokens: the budget gate
    // passes and the parse runs on the dedicated stack. This input
    // segfaults a Debug build on the ambient 8 MiB stack (measured crash
    // at 1 272 counted tokens) — passing here in BOTH modes is the proof
    // the owned stack does its job.
    // "const" + "=" add 2 counted tokens: 5 998 parens land the budget on
    // the cap exactly
    const parens = max_parse_tokens - 2;
    const total = "const x = ".len + parens + 1 + parens + 1;
    const buf: [:0]u8 = try allocator.allocSentinel(u8, total, 0);
    defer allocator.free(buf);
    @memcpy(buf[0.."const x = ".len], "const x = ");
    var at = "const x = ".len;
    @memset(buf[at..][0..parens], '(');
    at += parens;
    buf[at] = '1';
    at += 1;
    @memset(buf[at..][0..parens], ')');
    at += parens;
    buf[at] = ';';
    std.debug.assert(at + 1 == total); // assembled exactly
    try std.testing.expectEqual(@as(u32, max_parse_tokens), tokenBudget(buf));
    const coll = collectFor(buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(coll.symbols.len >= 1); // parsed, not just refused
}

test "parse stack and token cap satisfy the platform invariant" {
    // current target: the comptime assert already guards this; re-state it
    // at runtime so a violation fails HERE with a readable message
    const stack = comptime parse_stack_bytes;
    const cap = comptime max_parse_tokens;
    try std.testing.expect(cap * 3 * 3_500 <= stack / 2);
    // the other platform's triple, checked comptime (macOS: 64 MiB stack,
    // 2400 cap — Darwin's pthread asserts stacks above 64 MiB away)
    if (comptime @import("builtin").os.tag != .macos) {
        comptime {
            const mac_stack: usize = 64 << 20;
            const mac_cap: u32 = 2_400;
            std.debug.assert(mac_cap * 3 * 3_500 <= mac_stack / 2);
        }
    }
    // on macOS the current-target triple IS the macos triple
    if (comptime @import("builtin").os.tag == .macos) {
        try std.testing.expectEqual(@as(usize, 64 << 20), stack);
        try std.testing.expectEqual(@as(u32, 2_400), cap);
    } else {
        try std.testing.expectEqual(@as(usize, 192 << 20), stack);
        try std.testing.expectEqual(@as(u32, 6_000), cap);
    }
}

test "tokenBudget soundness: names and separators never count" {
    // flat identifiers are pure operands: no frames, no budget
    try std.testing.expectEqual(@as(u32, 0), tokenBudget("a b c d e f g h"));
    var ident_buf: [1000]u8 = @splat('a');
    const one_long_identifier: [:0]const u8 = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}", .{ident_buf[0..]}, 0);
    defer std.testing.allocator.free(one_long_identifier);
    try std.testing.expectEqual(@as(u32, 0), tokenBudget(one_long_identifier)); // an operand never counts
    // separators and closers do not count either (the `(` is the only driver here)
    try std.testing.expectEqual(@as(u32, 1), tokenBudget("f(a, b); } ] )."));
    // but the adversarial drivers of the earlier leaks blow past the cap:
    // runtime-built because the tokenizer needs NUL-terminated buffers
    const unit = "fn () ";
    const chain_total = unit.len * 9_000 + 1;
    const chain = try std.testing.allocator.allocSentinel(u8, chain_total, 0);
    defer std.testing.allocator.free(chain);
    @memset(chain[0 .. chain_total - 1], 'x');
    // spell the driver manually: `fn () ` repeated, assembled by units
    var at: usize = 0;
    var k: usize = 0;
    while (k < 9_000) : (k += 1) {
        @memcpy(chain[at..][0..unit.len], unit);
        at += unit.len;
    }
    const chain_z: [:0]const u8 = chain[0..chain_total :0];
    // early abort pins the exact returned budget: the loop stops one count
    // past the cap instead of walking the whole 18 000-token input
    try std.testing.expectEqual(@as(u32, max_parse_tokens + 1), tokenBudget(chain_z));
    try std.testing.expect(collectFor(chain_z) == null); // refused
}
