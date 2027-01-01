# Changelog

All notable changes to urig are documented in this file. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning: [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Nothing yet.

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
