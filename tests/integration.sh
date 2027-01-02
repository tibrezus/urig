#!/usr/bin/env bash
# Black-box integration suite for urig (TigerBeetle model: test the real
# artifact through its public surface). Usage: tests/integration.sh <urig-binary>
set -euo pipefail

BIN="${1:?usage: tests/integration.sh <urig-binary>}"
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

WORK="$(mktemp -d)"
cleanup() {
  if [ -n "${SERVER_PID:-}" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

PASS=0
FAIL=0
fail() { echo "FAIL: $1" >&2; FAIL=$((FAIL + 1)); }
pass() { PASS=$((PASS + 1)); }
check_contains() { # <desc> <needle> <haystack>
  if printf '%s' "$3" | grep -qF -- "$2"; then pass; else fail "$1: expected to find '$2' in output"; fi
}
check_not_contains() { # <desc> <needle> <haystack>
  if printf '%s' "$3" | grep -qF -- "$2"; then fail "$1: did not expect '$2'"; else pass; fi
}
check_eq() { # <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then pass; else fail "$1: expected '$2', got '$3'"; fi
}
check_rc() { # <desc> <expected-rc> <cmd...>
  local desc="$1" want="$2"; shift 2
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  check_eq "$desc (exit code)" "$want" "$rc"
}

# ---------------------------------------------------------------- fixture
cp -R "$ROOT/tests/fixtures/project" "$WORK/proj"
# A symbol-dense file so the god-file detector has something to flag.
{
  echo '// generated dense fixture'
  i=1
  while [ "$i" -le 45 ]; do
    echo "fn denseFn$i() void {}"
    i=$((i + 1))
  done
} > "$WORK/proj/src/dense.zig"
GRAPH="$WORK/proj/.urig/graph.urig"

# ---------------------------------------------------------------- version + index
check_contains "--version prints version" "urig 0.1.0" "$("$BIN" --version)"
check_contains "help lists commands" "brief --diff" "$("$BIN" help)"

OUT="$("$BIN" index "$WORK/proj")"
check_contains "index reports files" "indexed" "$OUT"
check_contains "index reports symbols" "symbols" "$OUT"
check_contains "index writes default graph path" ".urig/graph.urig" "$OUT"
if [ -f "$GRAPH" ]; then pass; else fail "graph file missing at $GRAPH"; fi

# ---------------------------------------------------------------- status + overview
OUT="$("$BIN" status "$WORK/proj")"
check_contains "status shows files" "files:" "$OUT"
check_contains "status shows generator metadata" "generator: urig 0.1.0" "$OUT"

OUT="$("$BIN" overview "$WORK/proj")"
check_contains "overview shows language breakdown" "zig=" "$OUT"
check_contains "overview shows typescript" "typescript=" "$OUT"
check_contains "overview shows go" "go=" "$OUT"
check_contains "overview shows python" "python=" "$OUT"
check_contains "overview shows components" "components (" "$OUT"
check_contains "overview summarises findings" "findings:" "$OUT"

# ---------------------------------------------------------------- search / query
OUT="$("$BIN" query greet "$GRAPH")"
check_contains "query finds greet" "greet" "$OUT"
check_contains "query finds formatGreeting (substring)" "formatGreeting" "$OUT"
OUT="$("$BIN" query 'denseFn4*' "$GRAPH")"
check_contains "query wildcard matches prefix" "denseFn40" "$OUT"

# ---------------------------------------------------------------- node / callers / callees
OUT="$("$BIN" node helper "$GRAPH")"
check_contains "node shows symbol header" "helper" "$OUT"
check_contains "node shows callers section" "callers (" "$OUT"
check_contains "node shows callees section" "callees (" "$OUT"

OUT="$("$BIN" callers helper "$GRAPH")"
check_contains "callers helper includes start" "start" "$OUT"
OUT="$("$BIN" callees start "$GRAPH")"
check_contains "callees start includes helper" "helper" "$OUT"
check_contains "callees start includes run" "run" "$OUT"

# ---------------------------------------------------------------- impact / trace
OUT="$("$BIN" impact run "$GRAPH")"
check_contains "impact run reaches start" "start" "$OUT"
OUT="$("$BIN" trace start run "$GRAPH")"
check_contains "trace prints start" "start" "$OUT"
check_contains "trace prints run" "run" "$OUT"
check_contains "trace prints an arrow" "->" "$OUT"

# ---------------------------------------------------------------- findings
OUT="$("$BIN" findings "$GRAPH")"
check_contains "findings reports the alpha<->beta import cycle" "src/alpha.zig" "$OUT"
check_contains "findings reports dead exports" "dead exports:" "$OUT"
check_contains "findings report god files" "god files:" "$OUT"
check_contains "findings flag the dense file" "dense.zig" "$OUT"
check_contains "findings report hubs by fan-in" "hubs by fan-in:" "$OUT"
check_contains "findings report components without tests" "components without tests:" "$OUT"

OUT="$("$BIN" cycles "$GRAPH")"
check_contains "cycles prints the cycle" "alpha.zig" "$OUT"
check_contains "cycles prints both ends" "beta.zig" "$OUT"

OUT="$("$BIN" dead --limit 100 "$GRAPH")"
check_contains "dead lists deadExport" "deadExport" "$OUT"
check_contains "dead reports the total" "dead exports:" "$OUT"

# ---------------------------------------------------------------- files
OUT="$("$BIN" files --limit 3 "$GRAPH")"
check_contains "files lists a zig file" "zig" "$OUT"
check_contains "files honours --limit" "more" "$OUT"

# ---------------------------------------------------------------- scope rules
# The graph describes this repository: nested repositories/worktrees,
# dot-directories and fixture directories below the index root are excluded.
SCOPE="$WORK/scope"
mkdir -p "$SCOPE/nested/.git" "$SCOPE/wt" "$SCOPE/.hidden" "$SCOPE/fixtures" \
         "$SCOPE/src" "$SCOPE/pkg/deep/.git" "$SCOPE/.hiddenrepo/.git"
echo 'fn scopeMain() void {}' > "$SCOPE/main.zig"
echo 'fn innerFn() void {}' > "$SCOPE/src/inner.zig"        # ordinary nested dir: must be indexed
echo 'fn nestedLeak() void {}' > "$SCOPE/nested/leak.zig"
echo 'gitdir: /elsewhere/main' > "$SCOPE/wt/.git"          # worktree: .git is a FILE
echo 'fn wtLeak() void {}' > "$SCOPE/wt/leak.zig"
echo 'fn hiddenLeak() void {}' > "$SCOPE/.hidden/leak.zig"
echo 'fn fixtureLeak() void {}' > "$SCOPE/fixtures/leak.zig"
echo 'fn deepLeak() void {}' > "$SCOPE/pkg/deep/leak.zig"  # repo marker at depth 2
echo 'fn hiddenRepoLeak() void {}' > "$SCOPE/.hiddenrepo/leak.zig" # hidden dir holding a repo
SCOPE_GRAPH="$WORK/scope.urig"

OUT="$("$BIN" index "$SCOPE" -o "$SCOPE_GRAPH")"
check_contains "index reports the excluded directory count" "6 directories excluded" "$OUT"
check_contains "scope default indexes root and ordinary nested dirs" "indexed 2 files" "$OUT"
check_contains "default indexes an ordinary nested directory" "innerFn" "$("$BIN" query innerFn "$SCOPE_GRAPH")"
check_contains "default still finds the root file" "scopeMain" "$("$BIN" query scopeMain "$SCOPE_GRAPH")"
SCOPE_OUT="$("$BIN" query leak "$SCOPE_GRAPH")"
check_not_contains "default misses nested repository file" "nestedLeak" "$SCOPE_OUT"
check_not_contains "default misses worktree file" "wtLeak" "$SCOPE_OUT"
check_not_contains "default misses dot-directory file" "hiddenLeak" "$SCOPE_OUT"
check_not_contains "default misses fixture file" "fixtureLeak" "$SCOPE_OUT"
check_not_contains "default misses deep repository file" "deepLeak" "$SCOPE_OUT"
check_not_contains "default misses hidden nested repository file" "hiddenRepoLeak" "$SCOPE_OUT"

OUT="$("$BIN" index "$SCOPE" --include-hidden -o "$SCOPE_GRAPH")"
check_contains "include-hidden indexes the dot-directory file" "indexed 3 files" "$OUT"
check_contains "include-hidden reports the remaining exclusions" "5 directories excluded" "$OUT"
check_contains "include-hidden finds the hidden file" "hiddenLeak" "$("$BIN" query hiddenLeak "$SCOPE_GRAPH")"
check_contains "include-hidden keeps ordinary nested dirs indexed" "innerFn" "$("$BIN" query innerFn "$SCOPE_GRAPH")"
SCOPE_OUT="$("$BIN" query leak "$SCOPE_GRAPH")"
check_not_contains "include-hidden still misses the nested repository" "nestedLeak" "$SCOPE_OUT"
check_not_contains "include-hidden still misses the worktree" "wtLeak" "$SCOPE_OUT"
check_not_contains "include-hidden still misses the fixture directory" "fixtureLeak" "$SCOPE_OUT"
check_not_contains "include-hidden still misses the deep repository" "deepLeak" "$SCOPE_OUT"
check_not_contains "include-hidden still prunes a hidden repository" "hiddenRepoLeak" "$SCOPE_OUT"

# The root itself is never pruned even when its basename is a prunable
# name: tests/fixtures carries the name `fixtures` and is still indexed
# in full when given as the index root.
ROOT_GRAPH="$WORK/rootcheck.urig"
OUT="$("$BIN" index "$ROOT/tests/fixtures" -o "$ROOT_GRAPH")"
check_contains "fixture-named root reports indexed files" "indexed " "$OUT"
check_not_contains "fixture-named root indexes a non-zero count" "indexed 0 files" "$OUT"
check_contains "fixture-named root query finds alpha" "alpha" "$("$BIN" query alpha "$ROOT_GRAPH")"

# ---------------------------------------------------------------- brief
OUT="$("$BIN" brief --diff "$ROOT/tests/fixtures/sample.diff" "$GRAPH")"
check_contains "brief names the touched file" "src/alpha.zig" "$OUT"
check_contains "brief shows touched symbols" "start" "$OUT"
check_contains "brief flags the cycle on a touched file" "cycle" "$OUT"

# ---------------------------------------------------------------- errors + env
check_rc "unknown command exits 2" 2 "$BIN" nosuchcommand
check_rc "unknown symbol exits 1" 1 "$BIN" node noSuchSymbolAnywhere "$GRAPH"
check_rc "missing graph exits 2" 2 "$BIN" status "$WORK/does-not-exist"
OUT="$(URIG_GRAPH="$GRAPH" "$BIN" status)"
check_contains "URIG_GRAPH env selects the graph" "symbols:" "$OUT"

# ---------------------------------------------------------------- HTTP API + WebUI
PORT=$(( 18000 + ($$ % 2000) ))
"$BIN" serve --port "$PORT" "$GRAPH" > "$WORK/serve.log" 2>&1 &
SERVER_PID=$!
READY=0
for _ in $(seq 1 50); do
  if curl -fsS "http://127.0.0.1:$PORT/api/status" >/dev/null 2>&1; then READY=1; break; fi
  sleep 0.1
done
if [ "$READY" = 1 ]; then pass; else fail "server did not come up: $(cat "$WORK/serve.log" 2>/dev/null)"; fi

OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/status")"
check_contains "api status has files count" '"files":' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/overview")"
check_contains "api overview has components" '"components":' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/findings")"
check_contains "api findings has dead list" '"dead":' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/search?q=greet")"
check_contains "api search finds greet" '"name":"greet"' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/node?name=greet")"
check_contains "api node has callers array" '"callers":[' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/callers?name=helper")"
check_contains "api callers finds start" '"name":"start"' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/cycles")"
check_contains "api cycles lists alpha" 'alpha.zig' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/api/graph?limit=10")"
check_contains "api graph has nodes" '"nodes":[' "$OUT"
check_contains "api graph has edges" '"edges":[' "$OUT"
OUT="$(curl -fsS "http://127.0.0.1:$PORT/")"
check_contains "webui is served" "urig" "$OUT"
check_contains "webui is html" "<!doctype html>" "$OUT"
CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/nope")"
check_eq "unknown api route returns 404" 404 "$CODE"
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

# ---------------------------------------------------------------- MCP over stdio
MCP_OUT="$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"urig_search","arguments":{"pattern":"greet","limit":3}}}' \
  '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"urig_findings","arguments":{"limit":3}}}' \
  | "$BIN" mcp "$GRAPH")"
check_contains "mcp initialize returns protocolVersion" '"protocolVersion"' "$MCP_OUT"
check_contains "mcp tools/list lists urig_search" '"urig_search"' "$MCP_OUT"
check_contains "mcp tools/call search returns greet" 'greet' "$MCP_OUT"
check_contains "mcp tools/call result carries isError false" '"isError":false' "$MCP_OUT"
check_contains "mcp tools/call findings works" 'dead exports' "$MCP_OUT"
# one response line per request with an id (4 ids, 1 notification)
LINES="$(printf '%s\n' "$MCP_OUT" | grep -c '"jsonrpc"')"
check_eq "mcp answered one line per request" 4 "$LINES"

# ---------------------------------------------------------------- pi extension syntax (if node)
if command -v node >/dev/null 2>&1; then
  if node --check "$ROOT/pi-extension/index.js" >/dev/null 2>&1; then pass; else fail "pi-extension/index.js does not parse"; fi
fi

# ---------------------------------------------------------------- summary
echo "integration: $PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then exit 1; fi
