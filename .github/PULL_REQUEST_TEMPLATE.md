# Summary

What does this PR change and why? One paragraph.

Closes #<issue>

## Changes

-
-

## Checklist

- [ ] Tests added or updated (regression test fails before the fix, passes after)
- [ ] `zig fmt --check src build.zig` passes
- [ ] `zig build test` passes
- [ ] `zig build -Doptimize=ReleaseSafe` builds
- [ ] Invariants respected (AGENTS.md):
  - [ ] Zero external dependencies (nothing added to `build.zig.zon`)
  - [ ] Zero heap allocation after the single startup arena reservation
  - [ ] No recursion; loops bounded and asserted; fixed-size buffers
  - [ ] Functions at most 70 lines; explicit control flow; assertions on new arguments and invariants
- [ ] Docs updated in the same PR if CLI/HTTP/MCP/graph-format behavior changed
- [ ] Commit messages follow Conventional Commits and reference the issue
