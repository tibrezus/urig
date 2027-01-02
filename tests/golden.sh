#!/usr/bin/env bash
# Byte-compared golden fixtures for the --json query surface.
# Usage: bash tests/golden.sh <urig-binary>
#   URIG_UPDATE_GOLDEN=1 bash tests/golden.sh zig-out/bin/urig   # regenerate
set -euo pipefail

BIN="${1:?usage: tests/golden.sh <urig-binary>}"
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GOLDEN="$ROOT/tests/golden"

TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

cd "$ROOT"
G="$TMP/graph.urig"
"$BIN" index tests/fixtures/project -o "$G" >/dev/null

PASS=0
FAIL=0

golden_case() { # <verb> <case-name> <args...>
  local verb="$1" name="$2"; shift 2
  local out="$TMP/$name.json"
  local rc=0
  "$BIN" "$verb" --json "$@" "$G" > "$out" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "FAIL: $verb --json exited $rc" >&2
    FAIL=$((FAIL + 1))
    return
  fi
  # The output must parse as JSON — this class of defect never regresses.
  if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$out" 2>/dev/null; then
    echo "FAIL: $name.json is not valid JSON" >&2
    FAIL=$((FAIL + 1))
    return
  fi
  local file="$GOLDEN/$name.json"
  if [ -n "${URIG_UPDATE_GOLDEN:-}" ]; then
    cp "$out" "$file"
    PASS=$((PASS + 1))
    return
  fi
  if cmp -s "$out" "$file"; then
    PASS=$((PASS + 1))
  else
    echo "FAIL: $verb.json differs from golden:" >&2
    diff -u "$file" "$out" >&2 || true
    FAIL=$((FAIL + 1))
  fi
}

mkdir -p "$GOLDEN"
golden_case query query init --limit 5
golden_case node node init
golden_case node node_container Point
golden_case node node_entrypoint defaultExport
golden_case callers callers helper
golden_case callees callees start
golden_case impact impact helper --limit 20
golden_case trace trace start helper
golden_case cycles cycles
golden_case dead dead --limit 20
golden_case findings findings --limit 20
golden_case brief brief --diff tests/fixtures/sample.diff

# A container golden must actually carry members (guards against the
# members array silently emptying).
if [ -s "$GOLDEN/node_container.json" ] && grep -q '"members":\[{' "$GOLDEN/node_container.json"; then
  PASS=$((PASS + 1))
else
  echo "FAIL: node_container.json has no members" >&2
  FAIL=$((FAIL + 1))
fi

echo "golden: $PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then exit 1; fi
