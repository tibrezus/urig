//! Language registry: 35 languages handled by the generic structural
//! extractor. Every entry is data, not code — adding a language is adding a
//! row. Deep per-language parsers (starting with Zig) will plug in on top of
//! this registry without changing the graph schema.

const std = @import("std");

pub const LangId = enum(u8) {
    unknown = 0,
    zig,
    typescript,
    javascript,
    arkts,
    python,
    go,
    rust,
    java,
    csharp,
    php,
    ruby,
    c,
    cpp,
    objc,
    metal,
    cuda,
    swift,
    kotlin,
    scala,
    dart,
    svelte,
    vue,
    astro,
    liquid,
    delphi,
    lua,
    luau,
    r,
    cfml,
    cobol,
    vbnet,
    erlang,
    solidity,
    terraform,
    nix,
};

pub const Kind = enum(u8) {
    fn_def = 0,
    type_def = 1,
    const_def = 2,
    module_def = 3,
    unknown = 4,
};

pub const BlockComment = struct { start: []const u8, end: []const u8 };

pub const LangSpec = struct {
    id: LangId,
    name: []const u8,
    exts: []const []const u8,
    line_comments: []const []const u8,
    line_comments_alt: []const []const u8 = &.{},
    block: ?BlockComment = null,
    fn_kw: []const []const u8 = &.{},
    type_kw: []const []const u8 = &.{},
    import_kw: []const []const u8 = &.{},
};

const c_like_line: []const []const u8 = &.{"//"};
const hash_line: []const []const u8 = &.{"#"};
const c_block: ?BlockComment = .{ .start = "/*", .end = "*/" };
const dash_line: []const []const u8 = &.{"--"};
const html_block: ?BlockComment = .{ .start = "<!--", .end = "-->" };
const pct_line: []const []const u8 = &.{"%"};
const dq_line: []const []const u8 = &.{ "\"", "!" };
const c2_line: []const []const u8 = &.{"*"};

pub const specs: []const LangSpec = &.{
    .{ .id = .zig, .name = "zig", .exts = &.{".zig"}, .line_comments = &.{"//"}, .fn_kw = &.{"fn"}, .type_kw = &.{ "struct", "enum", "union", "opaque" }, .import_kw = &.{"@import"} },
    .{ .id = .typescript, .name = "typescript", .exts = &.{ ".ts", ".tsx", ".mts", ".cts" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "function", "fn", "def" }, .type_kw = &.{ "class", "interface", "type", "enum", "namespace" }, .import_kw = &.{ "import", "require" } },
    .{ .id = .javascript, .name = "javascript", .exts = &.{ ".js", ".jsx", ".mjs", ".cjs" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "function", "fn" }, .type_kw = &.{"class"}, .import_kw = &.{ "import", "require" } },
    .{ .id = .arkts, .name = "arkts", .exts = &.{".ets"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{"function"}, .type_kw = &.{ "class", "interface", "enum", "struct", "type" }, .import_kw = &.{ "import", "require" } },
    .{ .id = .python, .name = "python", .exts = &.{ ".py", ".pyi" }, .line_comments = hash_line, .fn_kw = &.{"def"}, .type_kw = &.{"class"}, .import_kw = &.{ "import", "from" } },
    .{ .id = .go, .name = "go", .exts = &.{".go"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{"func"}, .type_kw = &.{ "type", "struct", "interface" }, .import_kw = &.{"import"} },
    .{ .id = .rust, .name = "rust", .exts = &.{".rs"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{"fn"}, .type_kw = &.{ "struct", "enum", "trait", "impl", "union", "mod", "type" }, .import_kw = &.{"use"} },
    .{ .id = .java, .name = "java", .exts = &.{".java"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "void", "public", "private", "protected", "static" }, .type_kw = &.{ "class", "interface", "enum", "record" }, .import_kw = &.{"import"} },
    .{ .id = .csharp, .name = "csharp", .exts = &.{".cs"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "public", "private", "protected", "internal", "static", "void" }, .type_kw = &.{ "class", "interface", "enum", "struct", "record" }, .import_kw = &.{"using"} },
    .{ .id = .php, .name = "php", .exts = &.{".php"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "function", "fn" }, .type_kw = &.{ "class", "interface", "trait", "enum" }, .import_kw = &.{ "require", "include", "use" } },
    .{ .id = .ruby, .name = "ruby", .exts = &.{ ".rb", ".rake" }, .line_comments = hash_line, .fn_kw = &.{"def"}, .type_kw = &.{ "class", "module" }, .import_kw = &.{ "require", "require_relative", "include" } },
    .{ .id = .c, .name = "c", .exts = &.{ ".c", ".h" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "void", "int", "char", "static", "struct", "size_t" }, .type_kw = &.{ "struct", "union", "enum", "typedef" }, .import_kw = &.{"#include"} },
    .{ .id = .cpp, .name = "cpp", .exts = &.{ ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".hxx" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "void", "int", "auto", "static", "virtual", "class", "struct" }, .type_kw = &.{ "class", "struct", "enum", "union", "namespace", "template" }, .import_kw = &.{"#include"} },
    .{ .id = .objc, .name = "objective-c", .exts = &.{ ".m", ".mm" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "-", "+", "void", "id" }, .type_kw = &.{ "@interface", "@implementation", "@protocol" }, .import_kw = &.{"#import"} },
    .{ .id = .metal, .name = "metal", .exts = &.{".metal"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "kernel", "vertex", "fragment", "void" }, .type_kw = &.{ "struct", "enum", "typedef" }, .import_kw = &.{"#include"} },
    .{ .id = .cuda, .name = "cuda", .exts = &.{ ".cu", ".cuh" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "__global__", "__device__", "__host__", "void", "int", "auto" }, .type_kw = &.{ "struct", "enum", "union", "class", "typedef" }, .import_kw = &.{"#include"} },
    .{ .id = .swift, .name = "swift", .exts = &.{".swift"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{"func"}, .type_kw = &.{ "class", "struct", "enum", "protocol", "extension", "actor" }, .import_kw = &.{"import"} },
    .{ .id = .kotlin, .name = "kotlin", .exts = &.{ ".kt", ".kts" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{"fun"}, .type_kw = &.{ "class", "object", "interface", "enum", "data" }, .import_kw = &.{"import"} },
    .{ .id = .scala, .name = "scala", .exts = &.{ ".scala", ".sc" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{"def"}, .type_kw = &.{ "class", "object", "trait", "enum", "case" }, .import_kw = &.{"import"} },
    .{ .id = .dart, .name = "dart", .exts = &.{".dart"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "void", "Future", "Stream" }, .type_kw = &.{ "class", "mixin", "enum", "extension" }, .import_kw = &.{ "import", "export" } },
    .{ .id = .svelte, .name = "svelte", .exts = &.{".svelte"}, .line_comments = c_like_line, .block = html_block, .fn_kw = &.{ "function", "fn" }, .type_kw = &.{ "class", "interface", "type" }, .import_kw = &.{ "import", "require" } },
    .{ .id = .vue, .name = "vue", .exts = &.{".vue"}, .line_comments = c_like_line, .block = html_block, .fn_kw = &.{ "function", "fn" }, .type_kw = &.{ "class", "interface", "type" }, .import_kw = &.{ "import", "require" } },
    .{ .id = .astro, .name = "astro", .exts = &.{".astro"}, .line_comments = c_like_line, .block = html_block, .fn_kw = &.{ "function", "fn" }, .type_kw = &.{ "class", "interface", "type" }, .import_kw = &.{ "import", "require" } },
    .{ .id = .liquid, .name = "liquid", .exts = &.{".liquid"}, .line_comments = &.{"{%"}, .fn_kw = &.{}, .type_kw = &.{}, .import_kw = &.{ "include", "render" } },
    .{ .id = .delphi, .name = "delphi", .exts = &.{ ".pas", ".dpr", ".dpk", ".lpr" }, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "procedure", "function", "constructor", "destructor" }, .type_kw = &.{ "class", "record", "interface", "type" }, .import_kw = &.{"uses"} },
    .{ .id = .lua, .name = "lua", .exts = &.{".lua"}, .line_comments = dash_line, .block = dash_line_block, .fn_kw = &.{"function"}, .type_kw = &.{}, .import_kw = &.{ "require", "dofile", "loadfile" } },
    .{ .id = .luau, .name = "luau", .exts = &.{".luau"}, .line_comments = dash_line, .block = dash_line_block, .fn_kw = &.{"function"}, .type_kw = &.{ "type", "export" }, .import_kw = &.{ "require", "dofile" } },
    .{ .id = .r, .name = "r", .exts = &.{ ".r", ".R" }, .line_comments = hash_line, .fn_kw = &.{"function"}, .type_kw = &.{ "setClass", "setRefClass" }, .import_kw = &.{ "library", "require", "source" } },
    .{ .id = .cfml, .name = "cfml", .exts = &.{ ".cfc", ".cfm" }, .line_comments = &.{"!"}, .block = html_block, .fn_kw = &.{ "function", "cffunction" }, .type_kw = &.{ "component", "cfcomponent" }, .import_kw = &.{"include"} },
    .{ .id = .cobol, .name = "cobol", .exts = &.{ ".cbl", ".cob", ".cpy" }, .line_comments = c2_line, .line_comments_alt = &.{"*"}, .fn_kw = &.{ "PROGRAM-ID", "SECTION", "PARAGRAPH" }, .type_kw = &.{}, .import_kw = &.{ "COPY", "CALL" } },
    .{ .id = .vbnet, .name = "vbnet", .exts = &.{".vb"}, .line_comments = &.{"'"}, .fn_kw = &.{ "Sub", "Function", "Property" }, .type_kw = &.{ "Class", "Module", "Interface", "Structure", "Enum" }, .import_kw = &.{"Imports"} },
    .{ .id = .erlang, .name = "erlang", .exts = &.{ ".erl", ".hrl", ".escript" }, .line_comments = pct_line, .fn_kw = &.{}, .type_kw = &.{ "record", "type" }, .import_kw = &.{ "-include", "-import" } },
    .{ .id = .solidity, .name = "solidity", .exts = &.{".sol"}, .line_comments = c_like_line, .block = c_block, .fn_kw = &.{ "function", "modifier", "constructor" }, .type_kw = &.{ "contract", "library", "interface", "struct", "enum" }, .import_kw = &.{"import"} },
    .{ .id = .terraform, .name = "terraform", .exts = &.{ ".tf", ".tfvars", ".tofu" }, .line_comments = &.{ "#", "//" }, .block = c_block, .fn_kw = &.{}, .type_kw = &.{ "resource", "data", "module", "variable", "output", "provider" }, .import_kw = &.{"source"} },
    .{ .id = .nix, .name = "nix", .exts = &.{".nix"}, .line_comments = hash_line, .block = c_block, .fn_kw = &.{ "callPackage", "mkDerivation" }, .type_kw = &.{ "module", "imports" }, .import_kw = &.{ "import", "callPackage" } },
};

const dash_line_block: ?BlockComment = .{ .start = "--[[", .end = "]]" };

/// Return the spec for a file path (by extension), or null when unknown.
pub fn byPath(path: []const u8) ?*const LangSpec {
    const ext = extensionOf(path) orelse return null;
    for (specs) |*spec| {
        for (spec.exts) |e| {
            if (std.mem.eql(u8, e, ext)) return spec;
        }
    }
    return null;
}

/// Return the spec for a language name (case-insensitive), or null.
pub fn byName(name: []const u8) ?*const LangSpec {
    for (specs) |*spec| {
        if (std.ascii.eqlIgnoreCase(spec.name, name)) return spec;
    }
    return null;
}

pub fn extensionOf(path: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    if (dot + 1 >= base.len) return null;
    return base[dot..];
}

pub fn supports(path: []const u8) bool {
    return byPath(path) != null;
}

test "registry covers codegraph languages plus zig" {
    try std.testing.expectEqual(@as(usize, 35), specs.len);
    try std.testing.expectEqual(@as(?LangId, .zig), if (byPath("src/main.zig")) |s| s.id else null);
    try std.testing.expectEqual(@as(?LangId, .typescript), if (byPath("a/b.tsx")) |s| s.id else null);
    try std.testing.expectEqual(@as(?LangId, .cpp), if (byPath("x.hh")) |s| s.id else null);
    try std.testing.expectEqual(@as(?LangId, .terraform), if (byPath("infra/main.tf")) |s| s.id else null);
    try std.testing.expect(byPath("README.md") == null);
    try std.testing.expect(byPath("noext") == null);
}

test "byName is case-insensitive" {
    try std.testing.expectEqual(@as(?LangId, .cobol), if (byName("COBOL")) |s| s.id else null);
    try std.testing.expect(byName("notalang") == null);
}
