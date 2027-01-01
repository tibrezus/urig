# Contributing to urig

Thanks for helping. This page is the long form of [AGENTS.md](AGENTS.md); the invariants there are binding.

## Dev setup

- Install [Zig 0.17.1](https://ziglang.org/download/). It is the only toolchain; the project has no other dependencies by design, and keeping it that way is part of the deal.
- Build and test:

  ```sh
  git clone https://github.com/tibrezus/urig && cd urig
  zig build
  zig build test
  zig build run -- overview          # run step passes args through to the binary
  ```

## Test rules

- Unit tests live in `src` as Zig `test` blocks next to the code; `zig build test` runs them. Every bug fix lands with a regression test that failed first.
- Extractor behavior is tested with small checked-in fixture snippets (one per language) asserting the expected symbols, edges, and findings. Fixtures live next to the extractor tests in `src`; follow the layout of the existing fixtures.
- Tests touch no network and write only to temp directories. Tests obey the same invariants as production code.

## Code style

[design discipline](https://github.com/tibrezus/urig/wiki/reference/discipline-rules) is the rulebook. Summary:

- Safety first, then performance, then developer experience.
- Assert arguments, pre/postconditions, and invariants; split compound assertions.
- No recursion. Iterative bounded worklists only.
- Bounded loops, fixed-size buffers, explicit control flow.
- Functions at most 70 lines.
- Zero heap allocation after the single startup arena reservation.
- Full-word names, comptime over runtime.
- `zig fmt --check src build.zig` must pass.

## PR process

1. Open an issue first (bug report, feature request, or language request template).
2. Branch off main: `feat/<n>-slug`, `fix/<n>-slug`, `docs/<n>-slug`.
3. Commit with Conventional Commits, referencing the issue (`feat: incremental sync (#12)`).
4. Local preflight: `zig fmt --check src build.zig`, `zig build test`, `zig build -Doptimize=ReleaseSafe`.
5. Open a PR using the template. One logical change per PR. Green CI is required before merge.

## Adding a language

v0.1 language support is a declarative registry record consumed by the generic structural extractor; deep parsers are not required for a contribution.

1. Open a `language_request` issue describing the language (extensions, comment and string syntax, import forms, symbol keywords, a sample repository).
2. Add a record to the registry in `src/lang.zig`: name, extensions, comment/string tokens, import patterns, symbol keywords.
3. Add a fixture snippet plus a behavior test next to the extractor fixtures, asserting symbols, imports, and at least one call edge on the fixture.
4. Add the language to the table in [languages](https://github.com/tibrezus/urig/wiki/reference/languages) (extensions and import detection).
5. Run the preflight from the PR process and open the PR with the `language-support` label.

## Documentation truth rule

If your PR changes CLI, HTTP, MCP, or graph-format behavior, update the matching reference page in the wiki (`reference/cli`, `reference/http-api`, `reference/mcp`, `reference/graph-schema`) in the same PR. Describe extraction depth exactly as the code behaves.
