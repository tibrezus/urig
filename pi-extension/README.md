# @tibrezus/pi-urig

A [pi](https://pi.dev) extension package that exposes the `urig` CLI — the
Universal Repository Intelligence Graph of this repo — as a native agent tool.
`urig` indexes a repository into a binary graph file (`.urig/graph.urig`) and
answers code-intelligence queries (callers, callees, impact, call paths,
cycles, dead code, findings). This package gives the coding agent that
power as **one tool with an `action` parameter**, so structural questions get
answered from the static index instead of burning context on grep/read loops.

## Install

Once published to npm:

```bash
pi install npm:@tibrezus/pi-urig
```

From a local checkout (this repository):

```bash
pi install ./pi-extension
```

To try it for a single invocation without adding it to settings:

```bash
pi -e ./pi-extension
```

## Requirements

- The **`urig` binary**, resolved from the `URIG_BIN` env var if set, else from
  `PATH`. Build it from this repository's Zig sources
  (`zig build -Doptimize=ReleaseFast`) and put it on `PATH`, or point
  `URIG_BIN` at the binary.
- Node ≥ 18 (pi ships with its own Node runtime).

No npm packages are required at runtime or as peers.

## The `urig` tool

One tool, thirteen actions. Parameters not listed for an action are ignored;
required ones are validated with a clear error message.

| `action`  | CLI invocation                          | Required params        | Optional params |
|-----------|-----------------------------------------|------------------------|-----------------|
| `overview`| `urig overview [path]`                  | —                      | `path`          |
| `status`  | `urig status [path]`                    | —                      | `path`          |
| `search`  | `urig query <pattern> [--limit N] [path]` | `pattern`            | `limit`, `path` |
| `node`    | `urig node <name> [path]`               | `name`                 | `path`          |
| `callers` | `urig callers <name> [path]`            | `name`                 | `path`          |
| `callees` | `urig callees <name> [path]`            | `name`                 | `path`          |
| `impact`  | `urig impact <name> [--limit N] [path]` | `name`                 | `limit`, `path` |
| `trace`   | `urig trace <a> <b> [path]`             | `a`, `b`               | `path`          |
| `cycles`  | `urig cycles [path]`                    | —                      | `path`          |
| `dead`    | `urig dead [--limit N] [path]`          | —                      | `limit`, `path` |
| `findings`| `urig findings [--limit N] [path]`      | —                      | `limit`, `path` |
| `files`   | `urig files [path] [--limit N]`         | —                      | `limit`, `path` |
| `brief`   | `urig brief --diff <file> [path]`       | `diff`                 | `path`          |

Note the one verb/name mismatch: the tool action `search` maps to the CLI
command `query`. The graph path/dir is always passed as the CLI's last
positional argument.

### Auto-indexing

If the graph file (`<repo>/.urig/graph.urig`) is missing, the tool runs
`urig index <repo>` first and then answers the query, noting the indexing in
its output. Action `status` is exempt — it exists to report index health, so
it is passed through untouched.

### Guardrails

- **Timeout:** every `urig` invocation is killed after 30 s with a clean error
  (indexing a very large repository can hit this; run `urig index <repo>` in a
  terminal in that case — subsequent calls will find the graph).
- **Output cap:** returned text is capped at ~24 KB with a visible
  `[urig output truncated: …]` marker.
- **Missing binary:** a clean error tells you to install `urig` or set
  `URIG_BIN`.
- **Missing graph:** auto-indexed (see above); if indexing fails, the error
  carries the CLI's output.
- **Cancellation:** respects pi's tool abort signal.

### Environment variables

| Variable     | Meaning                                                    |
|--------------|------------------------------------------------------------|
| `URIG_BIN`   | Path to the `urig` binary (default: `urig` on `PATH`).      |
| `URIG_GRAPH` | Default graph path/dir, used when the `path` param is absent (the CLI also honors it directly). |

## Agent guidance

The tool registers a `promptSnippet` and `promptGuidelines`, so the model is
told to prefer `urig` for structural questions (who calls this, what does this
call, blast radius, call paths, cycles, dead code, findings) instead of
grep loops, and to start with `overview` / `brief` when orienting or
reviewing changes.

## Implementation notes

- **Zero npm dependencies.** Source is a single ESM file (`index.js`) using
  only `node:child_process`, `node:fs`, `node:path`, `node:util`.
- **No typebox needed.** pi validates tool parameters as JSON Schema
  (`@earendil-works/pi-schema`) regardless of what built the schema, so the
  tool declares a **plain JSON Schema object**. No peer dependencies are
  declared.
- The tool returns `isError: true` results (with clean, model-readable text)
  rather than throwing, so scripts and renderers still receive details.

## License

Apache-2.0 (same as the `urig` repository).
