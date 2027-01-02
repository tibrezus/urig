# Changelog

All notable changes to urig are documented in this file. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning: [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Zig AST extraction: `.zig` files are parsed with `std.zig.Ast` — real declarations, container-scoped symbols (struct fields and enum members are no longer symbols), true line spans, `fn`/`extern fn`/`test`/`const`/`@import` classification. Call resolution for Zig is import- and container-scoped: a callee chain must start at the calling file's own `@import` alias and descend through containers; bare names must not be shadowed by locals and must resolve up the container chain to file root. Value-receiver calls (`x.foo()`) no longer produce edges, same-name symbols in different files no longer merge, and external modules (`std`, `builtin`, plain module names) never resolve inside the tree — no import or call edges. In-body `_ = @import(...)` test pulls keep their import edges (whole-token scan).
- `urig <verb> --json` on the ten query verbs (`query`, `node`, `callers`, `callees`, `impact`, `trace`, `cycles`, `dead`, `findings`, `brief`): compact, deterministic JSON with a fixed key order, byte-compared against checked-in fixtures in `tests/golden/` by `tests/golden.sh` (wired into `tests/integration.sh`). Unsupported verbs refuse `--json` with exit 2.
- `urig node` prints the enclosing `scope` and the `members` list of containers.
- `src/sort.zig`: iterative heapsort; file paths are sorted before id assignment, so symbol ids and finding order are a pure function of the indexed tree.
- `tests/fixtures/project/src/shapes.zig` and `calls.zig` exercise container members, scoped cross-file calls and the dead-export rule.

### Changed

- Graph format bumped to URIG2: `magic = "URIG2\0\0\0"`, version 2, meta `schema = "urig2"`, and `SymbolRec` gains `parent: u32` (36-byte records) carrying the container scope. URIG1 graph files are rejected at load (`BadMagic`/`UnsupportedVersion`); graphs are generated artifacts, so nothing migrates.
- Dead-export rule unified into one shared predicate (`findings.isDeadExport`): exported, non-test, file-root functions with zero callers. Container members, type/const symbols, entrypoint names and module entrypoints (`export default`, new `entrypoint` flag) are never reported; tests count as callers. `urig dead`, `urig findings` and the HTTP `/api/dead` now agree by construction.
- `duplicate symbol names` and `components without tests` findings are sorted (by name, then file) before truncation: output is deterministic across runs.
- Files above 512 KiB, files with syntax errors, or files over the recursion budget fall back from the AST extractor to the structural extractor for that file (and `urig index` then prints how many). The budget is a sound recursion bound, not a grammar mirror: recursive descent enters every frame through a token that is neither an operand (identifier, literal, builtin name) nor a closer/separator (`;` `,` `)` `]` `}` `.`), so the guard counts exactly those tokens with the real tokenizer, with no resets — 6 000 of them, and the parse runs on a thread with an owned stack (192 MiB virtual on Linux, 64 MiB on macOS where pthread rejects more) so parser frames do not depend on the caller's stack limit. Measured: crash floors are ~15 400 counted tokens in Debug and above 45 000 in ReleaseSafe on the Linux stack; this repository's largest file counts 3 775, so every file takes the AST path on Linux. On macOS the 2 400-token cap sends its largest files to the structural extractor — a documented precision loss, not a crash.
- HTTP and MCP JSON string escaping now shares one implementation (`json.writeString`); response shapes are unchanged.
- Import targets that are not file paths (`std`, `builtin`, `root`, bare module names) are external modules: no import edge, no binding, no call edges — even when a repo file happens to share the name. Container-scoped `@import` aliases of the same name keep their own targets, resolved through the enclosing container chain.
- Zig call resolution is bucketed (symbols indexed once per (file, container, name), locals per function): indexing is linear instead of quadratic in the number of calls and locals. Function-as-value references (`const h = usedFn;`) now produce the same edge as a call, so used-only-as-a-value functions are not false dead exports.
- `--limit 0` is honored uniformly: zero rows plus the true total, never a panic, on the text and JSON paths.
- `query --json` `total` counts all matches (uncapped scan) and `impact --json` `truncated` flips when the traversal hit its cap, so `truncated` never reads `false` while rows were dropped.
- Index scope: directories below the index root are now pruned instead of merely filtered per file. A directory is skipped when its name is in the skip list, when it is a dot-directory (unless `--include-hidden`), when its name is a fixture directory (`fixtures`, `__fixtures__`, `testdata`), or when it holds its own `.git` entry — a nested repository, worktree or submodule. The index root is never pruned, so `urig index tests/fixtures/project` still indexes that project.
- `urig index` prints the number of excluded directories next to the indexed/unknown/unreadable counts.
- `urig index .` now indexes the repository instead of the checkout inside it. Measured: tibrezus/agents, where 534 of 556 files were a nested git worktree, drops from 556 to 22 indexed files; this repository drops from 19 to 14 (the fixture project under `tests/fixtures/` is no longer indexed).

## [0.1.0] - Unreleased

Initial release scope, stated honestly:

### Added

- Multi-level repository intelligence graph: L0 overview, L1 components, L2 files, L3 symbols, L4 call and import edges.
- Generic structural extractor driven by a declarative registry covering 35 languages. It scans comment- and string-aware, detects imports, resolves calls heuristically against the symbol table. Deep parsers (Zig first) are future work; the docs state this wherever depth matters.
- Binary graph format URIG1 (little-endian, mmap-ready) written to `.urig/graph.urig`; `URIG_GRAPH` environment override; query commands accept a directory or graph file as trailing path argument.
- Design-problem findings: import cycles, god files, hubs (high fan-in/fan-out), dead exports, duplicate symbol names across files, components without tests.
- CLI: `index`, `status`, `overview`, `files`, `query`, `node`, `callers`, `callees`, `impact`, `trace`, `cycles`, `dead`, `findings`, `brief`, `serve`, `mcp`, `--version`, `help`.
- HTTP API with embedded single-page WebUI via `urig serve` (default port 8787), no external assets.
- MCP server over stdio via `urig mcp`.
- pi.dev extension package (`pi-extension/`) wrapping the CLI.
- Zero external dependencies (pure Zig standard library, static binary), zero heap allocation after the single startup arena reservation, engineering discipline rules documented in the wiki (`reference/discipline-rules`) and enforced in review.
