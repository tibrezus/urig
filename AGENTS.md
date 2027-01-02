# AGENTS.md

Instructions for AI agents working in this repository. The rules apply to humans too; CONTRIBUTING.md is the long form.

## Build and test

```sh
zig build                      # debug build, binary at ./zig-out/bin/urig
zig build test                 # unit tests
zig build -Doptimize=ReleaseSafe
zig fmt --check src build.zig
```

CI (`.github/workflows/ci.yml`) runs these checks, each unit suite in Debug and ReleaseSafe, the black-box integration suite (`tests/integration.sh`) against a ReleaseSafe build and against the static musl binary, and cross-compiles the remaining targets.

## Non-negotiable invariants

1. **Zero external dependencies.** Pure Zig standard library only. Never add a dependency to `build.zig.zon`. Static binary release.
2. **Zero heap allocation after startup.** One fixed-size virtual memory reservation at process start (`src/memory.zig`); all data structures live in that arena. Graph files are mmap-read zero-copy; slices point into the mapped pages. No per-operation allocator, no heap growth at runtime; the sole exception is the .zig parser's per-file thread stack, reserved from the OS and released when the parse ends.
3. **Design discipline** ([discipline rules](https://github.com/tibrezus/urig/wiki/discipline-rules)): no recursion (iterative bounded worklists), bounded loops and fixed-size buffers, explicit control flow, assertions (average at least two per function), functions at most 70 lines, full-word naming, comptime over runtime.

Reviewers reject PRs that violate an invariant even when tests pass.

## Commit style

Conventional Commits (`feat:`, `fix:`, `docs:`, `refactor:`, `test:`, `ci:`), referencing the issue in the subject:

```
feat: incremental sync (#12)
```

## PR flow

1. Work comes from an issue.
2. Branch off main: `feat/<n>-slug` (also `fix/`, `docs/`).
3. Local preflight before pushing: `zig fmt --check src build.zig`, `zig build test`, `zig build -Doptimize=ReleaseSafe`.
4. Open a PR with the repository template. Green CI is required before merge. Never commit to main directly.

## Where docs live

- Surface references, kept in sync with `src/` in the same PR that changes behavior: the wiki reference pages `cli`, `http-api`, `mcp`, `graph-schema` (byte layout of URIG2).
- Project-level design lives in the GitHub wiki (https://github.com/tibrezus/urig/wiki): `architecture`, `extraction`, `design-discipline`, `roadmap`, `languages` (wiki page titles; the wiki repo keeps them under `explanation/` and `reference/`, but GitHub flattens the page URLs to the basename). These are living pages: when a design decision changes, edit the page (and link to the section you changed) — the wiki git history preserves the older reasoning. There are no ADRs and no decision records. This repository keeps no `docs/` folder.

## What not to touch

- `LICENSE`, `SECURITY.md`, `CODE_OF_CONDUCT.md`, `.gitignore`: maintainer-owned.
- `.urig/` artifacts: generated, never commit.
- Release tags (`v*`): maintainer-only; the tag push triggers `release.yml`.

## Honesty rule

If a change affects documented behavior, update the matching doc in the same PR. Never describe extraction depth, allocation behavior, or language coverage more optimistically than the code allows.
