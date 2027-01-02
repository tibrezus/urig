# urig

**urig** (Universal Repository Intelligence Graph) indexes a repository into a compact, queryable graph of files, symbols, call and import edges plus design-problem findings, and serves that graph to humans (CLI, embedded WebUI) and coding agents (MCP, HTTP). It is a standalone, dependency-free, zero-allocation Zig (0.17.1) engine built from first principles: one binary, one graph format, one query engine behind every surface.

## Guarantees

- **Zero external dependencies.** Pure Zig standard library. Nothing to download at build time, one static binary to ship.
- **Zero heap allocation.** One fixed-size virtual memory reservation at process start; every data structure lives in that arena. Graph files are mmap-read zero-copy: slices point into the mapped pages. No per-operation allocator; the sole exception is the .zig parser's per-file thread stack, reserved from the OS and released when the parse ends.
- **Design discipline.** Assertions, no recursion, bounded loops and fixed-size buffers, explicit control flow. Rules: [discipline rules](https://github.com/tibrezus/urig/wiki/discipline-rules).

## Quick start

Requires Zig 0.17.1.

```sh
zig build -Doptimize=ReleaseSafe
```

Index and query the current repository:

```sh
./zig-out/bin/urig index .                       # writes .urig/graph.urig
./zig-out/bin/urig status
./zig-out/bin/urig overview                      # L0: counts, languages, components, findings
./zig-out/bin/urig files --limit 20
./zig-out/bin/urig query parseGraph --limit 10   # symbol search
./zig-out/bin/urig node parseGraph               # file, line span, signature
./zig-out/bin/urig callers parseGraph
./zig-out/bin/urig callees parseGraph
./zig-out/bin/urig impact parseGraph --limit 20
./zig-out/bin/urig trace parseGraph writeGraph   # reachability from a to b
./zig-out/bin/urig cycles                        # import cycles
./zig-out/bin/urig dead --limit 20               # dead exports
./zig-out/bin/urig findings                      # all design-problem findings
./zig-out/bin/urig brief --diff changed.patch    # one-screen review brief
./zig-out/bin/urig findings --json               # machine-readable JSON on stdout
```

Serve humans and agents:

```sh
./zig-out/bin/urig serve            # HTTP API + embedded WebUI at http://localhost:8787
./zig-out/bin/urig serve --port 9000
./zig-out/bin/urig mcp              # MCP server over stdio
```

pi.dev agents install the extension that wraps the CLI:

```sh
pi install github:tibrezus/urig/pi-extension
```

Every query command accepts an optional path (a directory or a graph file) as its last positional argument. The `URIG_GRAPH` environment variable overrides the graph path.

## Surfaces

| Surface | Entry point |
| --- | --- |
| CLI | `urig <command>` |
| HTTP API + WebUI | `urig serve [--port N]` (default 8787); single-page WebUI embedded in the binary, no external assets |
| MCP server | `urig mcp` (JSON-RPC over stdio) |
| pi.dev extension | `pi-extension/` package wrapping the CLI |

## Data model

Five detail levels for humans and agents: L0 overview (counts, languages, components, findings), L1 components (derived from paths), L2 files, L3 symbols (name, kind, file, line span, signature), L4 edges (calls, imports). On top of the graph, urig reports design-problem findings: import cycles, god files, hubs (high fan-in/fan-out symbols), dead exports, duplicate symbol names across files, components without tests.

## Architecture in five lines

`main.zig` parses argv and dispatches. `memory.zig` reserves the fixed arena. `lang.zig` and `extract.zig` scan sources into symbols and edges; `.zig` files go through `zig.zig` (std.zig.Ast): real declarations, container-scoped symbols, and import-scoped call resolution with no global name fallback. `graph.zig` builds the model and indices; `format.zig` reads and writes the URIG2 binary format over mmap. `query.zig`, `findings.zig`, `server.zig`, and `mcp.zig` answer questions against the in-memory graph; `json.zig` renders the deterministic `--json` output of the query verbs. Full map and data flow: [architecture](https://github.com/tibrezus/urig/wiki/architecture).

## Languages

A declarative registry covers 35 languages: zig, typescript, javascript, python, go, rust, java, csharp, php, ruby, c, cpp, objc, metal, cuda, swift, kotlin, scala, dart, svelte, vue, astro, liquid, delphi, lua, luau, r, cfml, cobol, vbnet, erlang, solidity, terraform, nix. v0.1 extraction is a generic structural extractor driven by the registry; deep parsers (starting with Zig) are on the roadmap, and the docs say so everywhere depth matters. Coverage and depth per language: [languages](https://github.com/tibrezus/urig/wiki/languages).

## Status

v0.1.0, unreleased. Scope: core graph, CLI, MCP, HTTP/WebUI, pi extension, generic extractor, findings. Direction: [roadmap](https://github.com/tibrezus/urig/wiki/roadmap). Design rationale lives in the living [explanation pages](https://github.com/tibrezus/urig/wiki/index) (edited in place as the design evolves).

## Documentation

| Document | Contents |
| --- | --- |
| [CLI reference](https://github.com/tibrezus/urig/wiki/cli) | Every command, flags, path arguments, `URIG_GRAPH` |
| [HTTP API](https://github.com/tibrezus/urig/wiki/http-api) | HTTP API and embedded WebUI behind `urig serve` |
| [MCP server](https://github.com/tibrezus/urig/wiki/mcp) | MCP tools behind `urig mcp` |
| [Graph schema](https://github.com/tibrezus/urig/wiki/graph-schema) | URIG2 byte-level graph schema |
| [Architecture](https://github.com/tibrezus/urig/wiki/architecture) | Module map, data flow, memory model, format and WebUI rationale, threat model |
| [Languages](https://github.com/tibrezus/urig/wiki/languages) | Language table, extraction depth, how to add a language |
| [Discipline rules](https://github.com/tibrezus/urig/wiki/discipline-rules) | Checkable engineering rules for this codebase |
| [Roadmap](https://github.com/tibrezus/urig/wiki/roadmap) | Milestones |
| [Code extraction](https://github.com/tibrezus/urig/wiki/extraction) | How the registry-driven extractor works and why |

## License

Apache-2.0. See [LICENSE](LICENSE).
