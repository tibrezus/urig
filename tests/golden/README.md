# Golden JSON fixtures

One byte-compared file per query verb, produced by `urig <verb> --json …`
against `tests/fixtures/project`. The flag contract (compact JSON, fixed key
order, no ids/timestamps/root paths) exists so these files can be compared
with `cmp`; `tests/golden.sh` runs all ten commands and diffs each output.

Run it:

```sh
zig build -Doptimize=ReleaseSafe
bash tests/golden.sh zig-out/bin/urig
```

`tests/integration.sh` invokes the same script, so a drift fails the black-box
suite too.

## Regenerating

Only regenerate when a JSON shape change is intentional:

```sh
URIG_UPDATE_GOLDEN=1 bash tests/golden.sh zig-out/bin/urig
git diff tests/golden
```

Inspect every hunk: a golden diff must be explained by the code change in the
same PR. Never hand-edit the JSON files.
