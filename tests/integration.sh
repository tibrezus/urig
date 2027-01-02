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
OUT="$("$BIN" node defaultExport --json "$GRAPH")"
check_contains "esm default export is a live symbol" '"name":"defaultExport"' "$OUT"
check_contains "esm default export reports the entrypoint flag" '"entrypoint"' "$OUT"

OUT="$("$BIN" callers helper "$GRAPH")"
check_contains "callers helper includes start" "start" "$OUT"
check_contains "callers helper includes the scoped cross-file caller" "callBoth" "$OUT"
OUT="$("$BIN" callees start "$GRAPH")"
check_contains "callees start includes helper" "helper" "$OUT"
check_contains "callees start includes run" "run" "$OUT"
check_contains "callees start carries the beta file path" "src/beta.zig" "$OUT"
OUT="$("$BIN" callees callBoth "$GRAPH")"
check_contains "scoped chain callees callBoth includes alpha helper" "src/alpha.zig" "$OUT"
check_contains "scoped chain callees callBoth includes Point.init" "init" "$OUT"
check_contains "scoped chain callees callBoth includes shapes useShapes" "useShapes" "$OUT"
OUT="$("$BIN" trace callBoth useShapes "$GRAPH")"
check_contains "cross-file trace starts at the caller file" "src/calls.zig" "$OUT"
check_contains "cross-file trace crosses the alias into shapes" "src/shapes.zig" "$OUT"

# ---------------------------------------------------------------- impact / trace
# `run` exists in two fixture files (lib/engine.go, src/beta.zig); with
# deterministic path-ordered ids the name resolves to the first path, so
# the unique `helper` symbol is used here.
OUT="$("$BIN" impact helper "$GRAPH")"
check_contains "impact helper reaches start" "start" "$OUT"
OUT="$("$BIN" trace start helper "$GRAPH")"
check_contains "trace prints start" "start" "$OUT"
check_contains "trace prints helper" "helper" "$OUT"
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

OUT="$("$BIN" dead --limit 0 "$GRAPH")"
check_rc "dead --limit 0 exits 0" 0 "$BIN" dead --limit 0 "$GRAPH"
check_contains "dead --limit 0 still reports the total" "dead exports:" "$OUT"
OUT="$("$BIN" query greet --limit 0 "$GRAPH")"
check_contains "query --limit 0 yields no rows" "no symbols match" "$OUT"

# ------------------------------------------------- query past the search cap
# total=600 matches with --limit 501: rows stop at the 500-result search
# cap; the assert between total/limit/cap used to panic here.
BIGQ="$WORK/bigq"
mkdir -p "$BIGQ"
{ i=1; while [ "$i" -le 600 ]; do echo "fn genFn$i() void {}"; i=$((i + 1)); done; } > "$BIGQ/gen.zig"
check_rc "query past the search cap exits 0" 0 "$BIN" query 'genFn*' --limit 501 --json "$("$BIN" index "$BIGQ" -o "$BIGQ.urig" >/dev/null && echo "$BIGQ.urig")"
OUT="$("$BIN" query 'genFn*' --limit 501 --json "$BIGQ.urig")"
check_contains "query json reports the true total" '"total":600' "$OUT"
ROWS="$(printf '%s' "$OUT" | grep -o '"name"' | wc -l)"
check_eq "query json caps rows at the search cap" 500 "$ROWS"

OUT="$("$BIN" dead --limit 100 "$GRAPH")"
check_contains "dead lists deadExport" "deadExport" "$OUT"
check_contains "dead lists the container-level helper" "helper" "$OUT"
check_contains "dead reports the total" "dead exports:" "$OUT"
# struct fields and enum members are not symbols: they can never be dead
check_not_contains "dead misses struct field coord_x" "coord_x" "$OUT"
check_not_contains "dead misses struct field coord_y" "coord_y" "$OUT"
check_not_contains "dead misses enum member color_red" "color_red" "$OUT"
check_not_contains "dead misses enum member color_green" "color_green" "$OUT"
check_not_contains "dead misses enum member color_blue" "color_blue" "$OUT"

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

# ------------------------------------------------- zig fallback observability
# Under a lowered address-space limit every thread spawn fails and every
# .zig file falls back to the structural extractor; the stats line must
# say so, as a suffix on the normal line.
ULIMP_OK=0
if ( ulimit -v 1150000 ) 2>/dev/null; then ULIMP_OK=1; fi
if [ "$ULIMP_OK" = 1 ]; then
  mkdir -p "$WORK/fallbackobs"
  printf 'pub fn observed() void {}\n' > "$WORK/fallbackobs/a.zig"
  printf 'pub fn alsoObserved() void {}\n' > "$WORK/fallbackobs/b.zig"
  FB_OUT="$(bash -c 'ulimit -v 1150000 && "$1" index "$2" -o "$3"' _ "$BIN" "$WORK/fallbackobs" "$WORK/fallbackobs.urig")"
  check_contains "fallback suffix appears under address-space limit" "Zig files indexed structurally" "$FB_OUT"
  check_contains "fallback suffix carries the count" "2 Zig files indexed structurally" "$FB_OUT"
else
  echo "note: ulimit -v unavailable; fallback-suffix case skipped" >&2
fi

# ---------------------------------------------------------------- zig fallback
# Files the AST extractor refuses (syntax errors, nesting guard) fall back
# to the structural extractor without crashing the index run.
FALLBACK="$WORK/fallback"
mkdir -p "$FALLBACK"
printf 'fn broken(\n\nfn ok() void {}\n' > "$FALLBACK/broken.zig"
{ printf '('; head -c 100000 /dev/zero | tr '\0' '('; printf '\n\nfn ok() void {}\n'; } > "$FALLBACK/deep.zig"
# prefix-operator run: the AST parser recurses per `~`; must fall back, not crash
{ printf 'const x = '; head -c 160000 /dev/zero | tr '\0' '~'; printf '1;\n\nfn ok2() void {}\n'; } > "$FALLBACK/unary.zig"
# keyword-chain drivers: the parser descends once per keyword; each must
# hit the recursion guard and fall back instead of crashing.
gen_driver() { # <file> <unit> <count> <suffix>
  { printf 'fn f(){'; printf -- "$2%.0s" $(seq 1 "$3"); printf '%s\n\nfn ok3() void {}\n' "$4"; } > "$FALLBACK/$1"
}
gen_driver drv_comptime.zig 'comptime ' 50000 '1;'
gen_driver drv_ifelse.zig 'if (a) 1 else ' 35000 '2;'
gen_driver drv_ifelse_blk.zig 'if (a) 1 else ' 30000 ''
gen_driver drv_return.zig 'return ' 50000 '1;'
gen_driver drv_break.zig 'break ' 50000 '1;'
gen_driver drv_tryreturn.zig 'try return ' 40000 '1;'
gen_driver drv_while.zig 'while (a) ' 45000 ''
gen_driver drv_nosuspend.zig 'nosuspend ' 50000 '1;'
# brace-nesting drivers: nested blocks/containers recurse per `{`; each
# must hit the guard and fall back instead of crashing the parser.
{ printf 'const x = '; for i in $(seq 8000); do printf 'struct {'; done; printf ' '; for i in $(seq 8000); do printf '} '; done; printf ';\nfn ok5() void {}\n'; } > "$FALLBACK/drv_structnest.zig"
{ printf 'fn f() void {'; for i in $(seq 20000); do printf '{'; done; for i in $(seq 20000); do printf '}'; done; printf '\nfn ok5() void {}\n'; } > "$FALLBACK/drv_blocknest.zig"
{ printf 'fn f() void {'; for i in $(seq 20000); do printf 'if (a) {\n'; done; for i in $(seq 20001); do printf '}'; done; printf '\nfn ok5() void {}\n'; } > "$FALLBACK/drv_ifnest.zig"
# nested call chain: `(`/`,` alternate — the delimiter counter must keep
# the depth growing across the comma clears.
{ printf 'const x = '; for i in $(seq 20000); do printf 'f(a, '; done; printf '1'; for i in $(seq 20000); do printf ')'; done; printf ';\nfn ok6() void {}\n'; } > "$FALLBACK/drv_callchain.zig"
# token-budget drivers: recursion-capable token chains that leaked past
# every earlier heuristic guard.
{ printf 'const x = '; for i in $(seq 9000); do printf 'fn () '; done; printf ';\nfn ok7() void {}\n'; } > "$FALLBACK/drv_fntype.zig"
{ printf 'const x = '; for i in $(seq 30000); do printf 'anyframe->'; done; printf ';\nfn ok7() void {}\n'; } > "$FALLBACK/drv_anyframe.zig"
{ printf 'const x = '; for i in $(seq 30000); do printf 'for (a, b) '; done; printf ';\nfn ok7() void {}\n'; } > "$FALLBACK/drv_forheader.zig"
{ printf 'const x = '; for i in $(seq 10000); do printf 'fn (a: u8, b: u8) '; done; printf ';\nfn ok7() void {}\n'; } > "$FALLBACK/drv_fnheader.zig"
# a normal file in the same project: indexed by the AST path (the const
# table is only visible to the AST extractor, not the structural one)
# `(`x1272: would crash the Debug binary on the ambient 8 MiB stack
# (measured 1 272 counted tokens); on the dedicated parse stack it parses.
{ printf 'fn f() void { x = '; head -c 1272 /dev/zero | tr '\0' '('; printf '1'; head -c 1272 /dev/zero | tr '\0' ')'; printf '; }\n\nfn ok8() void {}\n'; } > "$FALLBACK/drv_parensmall.zig"
cat > "$FALLBACK/good.zig" << 'ZEOF'
const goodTable = &.{ good, doubled };
pub fn good(a: u32) u32 {
    return a;
}
pub fn doubled(a: u32) u32 {
    return a * 2;
}
ZEOF
FB_GRAPH="$WORK/fallback.urig"
OUT="$("$BIN" index "$FALLBACK" -o "$FB_GRAPH")"
check_contains "fallback project indexes every driver and good.zig" "indexed 21 files" "$OUT"
check_contains "fallback syntax-error file still yields ok" "ok" "$("$BIN" query ok "$FB_GRAPH")"
check_contains "fallback prefix-operator file still yields ok2" "ok2" "$("$BIN" query ok2 "$FB_GRAPH")"
check_contains "fallback keyword-chain files still yield ok3" "ok3" "$("$BIN" query ok3 "$FB_GRAPH")"
check_contains "fallback brace-nesting files still yield ok5" "ok5" "$("$BIN" query ok5 "$FB_GRAPH")"
check_contains "fallback call-chain file still yields ok6" "ok6" "$("$BIN" query ok6 "$FB_GRAPH")"
OUT="$("$BIN" query goodTable "$FB_GRAPH")"
check_contains "a normal sibling file still takes the AST path" "goodTable" "$OUT"
check_contains "the paren-1272 shape still yields ok8" "ok8" "$("$BIN" query ok8 "$FB_GRAPH")"
check_rc "fallback index exits 0" 0 "$BIN" index "$FALLBACK" -o "$FB_GRAPH"

# ------------------------------------------------- zig: is_test on type_def
# isTestLike flags by path ("laTEST.ts" contains "test"): the dead
# computation must tolerate a type_def carrying the flag (used to abort).
ENTRY="$WORK/entry"
mkdir -p "$ENTRY/src"
echo 'export class Widget {}' > "$ENTRY/src/latest.ts"
check_rc "test-flagged type_def indexes cleanly" 0 "$BIN" index "$ENTRY" -o "$ENTRY.urig"
check_contains "test-flagged type_def is indexed" "Widget" "$("$BIN" query Widget "$ENTRY.urig")"

# ------------------------------------------------- zig: file-relative imports
# `@import("util.zig")` binds the importing file's sibling, never a
# same-basename file elsewhere in the tree.
REL="$WORK/relimp"
mkdir -p "$REL/src" "$REL/zzz"
cat > "$REL/src/main.zig" << 'ZEOF'
const u = @import("util.zig");
pub fn go() void {
    u.h();
}
ZEOF
printf 'pub fn h() void {}\n' > "$REL/src/util.zig"
printf 'pub fn h() void {}\n' > "$REL/zzz/util.zig"
check_rc "file-relative project indexes" 0 "$BIN" index "$REL" -o "$REL.urig"
OUT="$("$BIN" callees go "$REL.urig")"
check_contains "import binds the file-local sibling" "src/util.zig" "$OUT"
OUT="$("$BIN" status "$REL.urig")"
check_contains "file-relative project has exactly one import" "imports:  1" "$OUT"

# ------------------------------------------------- zig: empty import
# `@import("")` parses fine and must not crash the emitter (rc 134 before).
EMPTY="$WORK/emptyimp"
mkdir -p "$EMPTY"
printf 'const x = @import("");\npub fn ok4() void { _ = x; }\n' > "$EMPTY/empty.zig"
check_rc "empty import target indexes cleanly" 0 "$BIN" index "$EMPTY" -o "$EMPTY.urig"
check_contains "empty import file still yields ok4" "ok4" "$("$BIN" query ok4 "$EMPTY.urig")"

# ------------------------------------------------- zig: external modules
# `std` names an external module, not a repo file: no import edge, no call
# edge, even when a repo file happens to be named std.zig.
EXT="$WORK/ext"
mkdir -p "$EXT/src"
printf 'pub fn alloc() void {}\n' > "$EXT/src/std.zig"
printf 'const std = @import("std");\npub fn main2() void { std.alloc(); }\n' > "$EXT/src/main.zig"
check_rc "external-module project indexes" 0 "$BIN" index "$EXT" -o "$EXT.urig"
OUT="$("$BIN" callees main2 "$EXT.urig")"
check_not_contains "std module chain produces no call edge" "alloc" "$OUT"
OUT="$("$BIN" status "$EXT.urig")"
check_contains "external module produces no import edge" "imports:  0" "$OUT"

# ------------------------------------------------- zig: scoped aliases
# Two container-scoped `b` aliases in one file must keep separate targets.
SCOPED="$WORK/scoped"
mkdir -p "$SCOPED/src"
cat > "$SCOPED/src/a.zig" << 'ZEOF'
pub const A = struct {
    const b = @import("b.zig");
    pub fn go() void {
        b.fromB();
    }
};
pub const C = struct {
    const b = @import("c2.zig");
    pub fn go2() void {
        b.fromB();
    }
};
ZEOF
printf 'pub fn fromB() void {}\n' > "$SCOPED/src/b.zig"
printf 'pub fn fromB() void {}\n' > "$SCOPED/src/c2.zig"
check_rc "scoped-alias project indexes" 0 "$BIN" index "$SCOPED" -o "$SCOPED.urig"
OUT="$("$BIN" callees go "$SCOPED.urig")"
check_contains "go resolves through A's b" "src/b.zig" "$OUT"
OUT="$("$BIN" callees go2 "$SCOPED.urig")"
check_contains "go2 resolves through C's b" "src/c2.zig" "$OUT"
check_not_contains "go2 does not leak to A's b target" "src/b.zig" "$OUT"

# ------------------------------------------------- zig: in-body imports
# `_ = @import(...)` inside a test body keeps its import edge, so the
# module-test-pull cycle is still detected.
NS="$WORK/ns"
mkdir -p "$NS"
cat > "$NS/m.zig" << 'ZEOF'
const n2 = @import("n2.zig");
pub fn m() void {
    n2.f();
}
ZEOF
cat > "$NS/n2.zig" << 'ZEOF'
test "pulls m tests" {
    _ = @import("m.zig");
    m();
}
ZEOF
# usingnamespace is gone from the language (0.17): the file fails to parse,
# falls back to the structural extractor, and the import edge survives.
printf 'pub fn nsFn() void {}\n' > "$NS/ns_target.zig"
printf 'usingnamespace @import("ns_target.zig");\n' > "$NS/ns.zig"
check_rc "in-body import project indexes" 0 "$BIN" index "$NS" -o "$NS.urig"
OUT="$("$BIN" cycles "$NS.urig")"
check_contains "in-body import still forms the cycle (m)" "m.zig" "$OUT"
check_contains "in-body import still forms the cycle (n2)" "n2.zig" "$OUT"
OUT="$("$BIN" status "$NS.urig")"
check_contains "usingnamespace fallback keeps its import edge" "imports:  3" "$OUT"


# ---------------------------------------------------------------- errors + env
check_rc "unknown command exits 2" 2 "$BIN" nosuchcommand
check_rc "--json on status exits 2" 2 "$BIN" status --json "$GRAPH"
OUT="$("$BIN" files --json "$GRAPH" 2>&1 || true)"
check_contains "--json refusal names the command" 'error: --json is not supported for `files`' "$OUT"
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

# ---------------------------------------------------------------- golden json
# Byte-compared --json golden fixtures overlay the black-box suite.
if bash "$ROOT/tests/golden.sh" "$BIN"; then
  pass
else
  fail "golden json fixtures differ (regenerate with URIG_UPDATE_GOLDEN=1)"
fi

# ---------------------------------------------------------------- summary
echo "integration: $PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then exit 1; fi
