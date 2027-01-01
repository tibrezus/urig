/**
 * @tibrezus/pi-urig — pi.dev extension that wraps the `urig` CLI as an agent tool.
 *
 * Registers a single `urig` tool with an `action` parameter (agent-native dispatch:
 * one schema instead of a tool per query). Supported actions: overview, status,
 * search, node, callers, callees, impact, trace, cycles, dead, findings, files,
 * brief. Every action shells out to the `urig` binary (resolved from the URIG_BIN
 * env var, else `urig` on PATH). When the graph file (.urig/graph.urig) is missing
 * for a query action, `urig index` runs first automatically.
 *
 * Zero npm dependencies: node builtins only. The parameter schema is a plain JSON
 * Schema object — pi validates tool parameters as JSON Schema via
 * @earendil-works/pi-schema, so typebox is not required and no peer dependency
 * is declared.
 */

import { execFile } from "node:child_process";
import { existsSync, statSync } from "node:fs";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

/** CLI verbs are deliberately distinct from the tool's `action` names (search → query). */
const ACTIONS = [
  "overview",
  "status",
  "search",
  "node",
  "callers",
  "callees",
  "impact",
  "trace",
  "cycles",
  "dead",
  "findings",
  "files",
  "brief",
];

/** Actions that must NOT auto-index (status exists precisely to report index health). */
const NO_AUTO_INDEX = new Set(["status"]);

const TIMEOUT_MS = 30_000;
const MAX_OUTPUT_CHARS = 24 * 1024; // ~24 KB cap with truncation marker
const GRAPH_FILE = join(".urig", "graph.urig");

const parameters = {
  type: "object",
  additionalProperties: false,
  required: ["action"],
  properties: {
    action: {
      type: "string",
      enum: ACTIONS.slice(),
      description:
        "overview: repo summary; status: index health/staleness; search: query symbols by pattern (CLI verb `query`); " +
        "node: one symbol's dossier; callers/callees: direct call edges of a symbol; impact: blast radius of a symbol; " +
        "trace: reachability path between two symbols; cycles: import cycles; dead: dead code; findings: review findings; " +
        "files: indexed files; brief: one-call review orientation from a diff.",
    },
    path: {
      type: "string",
      description:
        "Repository directory or .urig graph file, passed as the CLI's trailing positional graph argument. " +
        "Default: session cwd, or URIG_GRAPH env var.",
    },
    pattern: {
      type: "string",
      description: "Search pattern (required for action \"search\").",
    },
    name: {
      type: "string",
      description: "Symbol name (required for actions node, callers, callees, impact).",
    },
    a: { type: "string", description: "First symbol (required for action trace)." },
    b: { type: "string", description: "Second symbol (required for action trace)." },
    diff: {
      type: "string",
      description: "Path to a unified diff file (required for action brief).",
    },
    limit: {
      type: "number",
      description: "Max entries returned (actions files, search, impact, dead, findings).",
    },
  },
};

const TOOL_DESCRIPTION =
  "Query the urig repository intelligence graph (binary index at .urig/graph.urig) with one tool. " +
  "Actions: overview (repo summary), status (index health/staleness), search (find symbols by pattern), " +
  "node (one symbol's dossier), callers/callees (direct call edges), impact (blast radius of a change), " +
  "trace (reachability path between two symbols), cycles (import cycles), dead (dead code), " +
  "findings (review findings), files (indexed files), brief (review orientation from a diff file). " +
  "Requires the `urig` binary on PATH or via URIG_BIN. If the graph is missing, `urig index` runs first " +
  "(except for action status). Output is capped at ~24 KB; each call times out after 30 s.";

export default function urigExtension(pi) {
  pi.registerTool({
    name: "urig",
    label: "URIG",
    description: TOOL_DESCRIPTION,
    promptSnippet:
      "Query the repository intelligence graph: overview, symbol search, callers/callees, " +
      "impact of a change, call-path traces, cycles, dead code, findings, diff brief",
    promptGuidelines: [
      "Use urig for structural code questions — who calls a symbol (callers), what a symbol calls (callees), " +
        "blast radius of a change (impact), reachability between two symbols (trace), import cycles (cycles), " +
        "dead code (dead), and pre-existing findings (findings) — instead of repeated grep/read loops.",
      "Orient on an unfamiliar repository with urig action overview first, and run urig action brief with a " +
        "diff file before reviewing changes; urig indexes the repository automatically the first time the graph is missing.",
    ],
    parameters,

    async execute(_toolCallId, params, signal, onUpdate, ctx) {
      const cwd = ctx?.cwd ?? process.cwd();
      const action = params.action;

      if (signal?.aborted) {
        return errorResult("Cancelled before urig started.", action);
      }

      // Per-action argument validation (plain JSON Schema cannot express these
      // conditionals with readable model-facing messages, so validate here).
      const missing = [];
      if (action === "search" && !nonEmpty(params.pattern)) missing.push("pattern");
      if ((action === "node" || action === "callers" || action === "callees" || action === "impact")
        && !nonEmpty(params.name)) {
        missing.push("name");
      }
      if (action === "trace") {
        if (!nonEmpty(params.a)) missing.push("a");
        if (!nonEmpty(params.b)) missing.push("b");
      }
      if (action === "brief" && !nonEmpty(params.diff)) missing.push("diff");
      if (missing.length > 0) {
        return errorResult(
          `urig action "${action}" requires parameter(s): ${missing.join(", ")}. ` +
            "See the urig tool description for the parameters each action needs.",
          action,
        );
      }
      if (params.limit !== undefined
        && !(typeof params.limit === "number" && Number.isInteger(params.limit) && params.limit >= 1)) {
        return errorResult("urig parameter `limit` must be a positive integer.", action);
      }

      const bin = process.env.URIG_BIN || "urig";

      const target = resolveTarget(params.path, cwd);
      let indexed = false;
      let note = "";
      if (!NO_AUTO_INDEX.has(action) && !existsSync(target.graphFile)) {
        onUpdate?.({
          content: [{ type: "text", text: `Graph missing — running \`urig index ${target.repoDir}\`…` }],
          details: { action, truncated: false, indexed: false },
        });
        try {
          await runUrig(bin, ["index", target.repoDir], cwd, signal);
          indexed = true;
        } catch (err) {
          return errorResult(
            `urig index failed, so action "${action}" could not run.\n${explain(err, bin, signal, cwd)}` +
              `\nYou can run \`urig index ${target.repoDir}\` manually (large repos may exceed the 30 s tool timeout).`,
            action,
          );
        }
        if (!existsSync(target.graphFile)) {
          return errorResult(
            `urig index did not produce ${target.graphFile}. ` +
              "Run `urig index` manually and check its output before retrying.",
            action,
          );
        }
        note = `(ran \`urig index ${target.repoDir}\` first because the graph was missing)\n\n`;
      }

      const argv = buildArgv(action, params, target.graphArg);
      if (action === "brief" && !existsSync(resolve(cwd, params.diff))) {
        return errorResult(`urig brief: diff file not found: ${params.diff}`, action);
      }

      onUpdate?.({
        content: [{ type: "text", text: `Running \`${bin} ${argv.join(" ")}\`…` }],
        details: { action, truncated: false, indexed },
      });

      let result;
      try {
        result = await runUrig(bin, argv, cwd, signal);
      } catch (err) {
        return errorResult(
          `urig ${argv[0]} failed.\n${explain(err, bin, signal, cwd)}`,
          action,
        );
      }

      let text = note + result.stdout;
      const stderr = (result.stderr ?? "").trim();
      if (stderr.length > 0) text += `\n${stderr}`;

      const capped = capOutput(text);
      return {
        content: [{ type: "text", text: capped.text }],
        details: { action, truncated: capped.truncated, indexed },
      };
    },
  });
}

/** Resolve the repo/graph target: explicit path param > URIG_GRAPH env > cwd. */
function resolveTarget(pathParam, cwd) {
  const explicit = pathParam ?? process.env.URIG_GRAPH;
  if (explicit) {
    const abs = isAbsolute(explicit) ? explicit : resolve(cwd, explicit);
    let isFile = false;
    try {
      isFile = statSync(abs).isFile();
    } catch {
      // Not there yet — treat as a directory that `urig index` can fill in.
    }
    if (isFile) {
      // Explicit graph file: repo dir is two levels up (<repo>/.urig/graph.urig).
      return { graphArg: explicit, repoDir: dirname(dirname(abs)), graphFile: abs };
    }
    return { graphArg: explicit, repoDir: abs, graphFile: join(abs, GRAPH_FILE) };
  }
  return { graphArg: undefined, repoDir: cwd, graphFile: join(cwd, GRAPH_FILE) };
}

/**
 * Map action + params to the exact CLI argv. Contract (graph path/dir is always
 * the LAST positional argument):
 *   index   [path]
 *   overview [path]                    status  [path]
 *   files [path] [--limit N]           query <pattern> [--limit N] [path]
 *   node <name> [path]                 callers <name> [path]          callees <name> [path]
 *   impact <name> [--limit N] [path]   trace <a> <b> [path]           cycles [path]
 *   dead [--limit N] [path]            findings [--limit N] [path]    brief --diff <file> [path]
 */
function buildArgv(action, params, graphArg) {
  const tail = graphArg !== undefined ? [graphArg] : [];
  const limitFlag = params.limit !== undefined ? ["--limit", String(params.limit)] : [];
  switch (action) {
    case "overview":
      return ["overview", ...tail];
    case "status":
      return ["status", ...tail];
    case "files":
      return ["files", ...tail, ...limitFlag];
    case "search":
      return ["query", params.pattern, ...limitFlag, ...tail];
    case "node":
      return ["node", params.name, ...tail];
    case "callers":
      return ["callers", params.name, ...tail];
    case "callees":
      return ["callees", params.name, ...tail];
    case "impact":
      return ["impact", params.name, ...limitFlag, ...tail];
    case "trace":
      return ["trace", params.a, params.b, ...tail];
    case "cycles":
      return ["cycles", ...tail];
    case "dead":
      return ["dead", ...limitFlag, ...tail];
    case "findings":
      return ["findings", ...limitFlag, ...tail];
    case "brief":
      return ["brief", "--diff", params.diff, ...tail];
    default:
      return [action, ...tail]; // unreachable: `action` is enum-validated
  }
}

function runUrig(bin, argv, cwd, signal) {
  return execFileAsync(bin, argv, {
    cwd,
    timeout: TIMEOUT_MS,
    killSignal: "SIGTERM",
    maxBuffer: 16 * 1024 * 1024, // cap output in memory; the returned text is capped at ~24 KB
    windowsHide: true,
    signal,
  });
}

/** Human-readable explanation for a failed urig invocation. */
function explain(err, bin, signal, cwd) {
  if (err && err.code === "ENOENT") {
    return `\`${bin}\` was not found. Install urig (https://github.com/tibrezus/urig — build with ` +
      `\`zig build -Doptimize=ReleaseFast\` and put the binary on PATH) or point the URIG_BIN env var at it.`;
  }
  if (signal?.aborted) {
    return "Cancelled.";
  }
  if (err && err.killed) {
    return `Timed out after ${TIMEOUT_MS / 1000} s (cwd: ${cwd}). ` +
      "Run the command manually in a terminal if it needs longer.";
  }
  if (err && typeof err.code === "number") {
    const stderr = (err.stderr ?? "").trim();
    const stdout = (err.stdout ?? "").trim();
    const body = stderr.length > 0 ? stderr : stdout;
    return `Exited with code ${err.code}.${body.length > 0 ? `\n${capOutput(body).text}` : ""}`;
  }
  return err?.message ?? String(err);
}

/** Cap output at ~24 KB with a visible truncation marker. */
function capOutput(text) {
  if (text.length <= MAX_OUTPUT_CHARS) {
    return { text, truncated: false };
  }
  const kb = (n) => Math.round(n / 1024);
  return {
    text: `${text.slice(0, MAX_OUTPUT_CHARS)}\n\n[urig output truncated: showing first ` +
      `${kb(MAX_OUTPUT_CHARS)} KB of ${kb(text.length)} KB]`,
    truncated: true,
  };
}

function errorResult(text, action) {
  return {
    isError: true,
    content: [{ type: "text", text }],
    details: { action, truncated: false, indexed: false },
  };
}

function nonEmpty(value) {
  return typeof value === "string" && value.trim().length > 0;
}
