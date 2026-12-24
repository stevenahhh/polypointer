# Gates

A gate is a measured experiment whose verdict decides whether a feature is enabled. Each gate
has a file `Gates/<gate>.json`, the JSONL logs it was computed from in `Gates/logs/`, and its
thresholds in `Gates/thresholds.json`. `scripts/check-gates` recomputes every gate file from
its logs and fails on any difference. The product treats `untested` as `no-go`.

## Workflow

1. Run the gate through the screen runner, writing the log into `Gates/logs/`, for example
   `scripts/gui-run ProbeDriver focus-gate --trials 50 > Gates/logs/same-app-focus-1.jsonl`.
   Runs are split into batches of at most 50 trials; give each batch its own file and a
   distinct `batch` number.
2. `scripts/check-gates --update Gates/<gate>.json --log Gates/logs/<file>.jsonl [--log ...]`
   writes every computed field and keeps `cause` and `notes`.
3. Edit `cause` (required unless the verdict is `go`) and `notes`, then run `scripts/check-gates`.

`scripts/check-gates --self-test` exercises the checker against generated fixtures.

## Log format (one JSON object per line, UTF-8)

| Line | Fields |
| --- | --- |
| first line, `"type": "meta"` | `gate`, `osBuild` (`kern.osversion`), `build` (executable hash prefix), `settings` (object), `batch` (integer). Exactly these keys. |
| `"type": "trial"` | `sub` (sub-verdict name from the thresholds), `index` (integer), `valid` (bool), `pass` (bool), `metrics` (object of finite numbers); optional `reason` (string, why a trial is invalid) and `detail` (object). |
| `"type": "note"` or `"summary"` | free-form; ignored by the checker. |

Only valid trials count. An invalid trial is logged with its reason and never counted as a
pass or a failure. Batches of one gate must share `osBuild`, `build` and `settings`. Never log
human key identity: count human key events only. `GateLog` in `Sources/ProbeDriver` writes
this format.

## Gate file (`Gates/<gate>.json`)

Exactly these keys:

- `gate`: the file's base name, and a key in `thresholds.json`.
- `osBuild`: copied from the logs.
- `trials`, `passes`: valid trials and passes summed over all sub-verdicts.
- `metrics`: `{sub: {metric: {count, sum, min, max, mean, p50, p95, p99}}}` over valid trials.
  Percentiles use the nearest-rank method.
- `subVerdicts`: `{sub: {verdict, trials, passes, invalid, reasons}}`.
- `logs`: `[{path, sha256}]`, with paths relative to the repository and inside `Gates/logs/`.
- `verdict`: `go`, `no-go` or `untested`.
- `cause`: plain text; required unless the verdict is `go`.
- `notes`: plain text.

## Thresholds (`Gates/thresholds.json`)

`gates.<gate>.subs.<sub>` holds:

- `required` (bool)
- `minValidTrials` (integer)
- `minPassRate` (0 to 1)
- `metrics`: `{metric: {stat: {min?, max?}}}`
- `requires` (optional): a list of other sub-verdicts that must be `go`

A sub-verdict is computed as follows:

- `untested` when it has no valid trials or fewer than `minValidTrials`.
- `no-go` when the pass rate or a metric bound fails.
- `untested` when a bounded metric was never recorded.
- `go` otherwise.

The gate verdict is computed as follows:

- `no-go` if any sub-verdict is `no-go`.
- Otherwise `untested` if a required sub-verdict is `untested`.
- Otherwise `go`.

Sub-verdicts that need real hardware are `required: false` and stay `untested` without it.
