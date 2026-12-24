# Gates

A gate is a measured experiment whose verdict decides whether a feature is enabled. Each gate
has:

- a file `Gates/<gate>.json`;
- the JSONL logs it was computed from, in `Gates/logs/`;
- its rules in `Gates/thresholds.json`.

`scripts/check-gates` recomputes every gate file from its logs and fails on any difference.
Todos 3 to 6 are done only when it passes.

## How the product reads a gate

Read `subVerdicts`, not only `verdict`. Each case has its own sub-verdict:

- the browser cases `launch`, `coveredDrag`, `sameSiteIframe`, `crossOriginIframe`, `minimized` and `otherSpace`;
- the key-hold cases.

A consumer such as `scripts/gen-capabilities` (todo 8) or the CDP driver (todo 14) enables a case
only when its own sub-verdict is `go` and disables only the cases without a `go`. The gate
`verdict` decides features that need the whole gate, such as focus borrow. `untested` is treated
as `no-go` everywhere.

## Workflow

1. Run the gate through the screen runner, writing the log into `Gates/logs/`, for example
   `scripts/gui-run ProbeDriver focus-gate --trials 50 > Gates/logs/same-app-focus-1.jsonl`.
   - Runs are split into batches of at most 50 trials.
   - Each batch gets its own file and a distinct `batch` number.
   - Batches are summed only when they share the same build and settings.
2. Run `scripts/check-gates --update Gates/<gate>.json --log Gates/logs/<file>.jsonl [--log ...]`.
   It writes every computed field and keeps `cause` and `notes`.
3. Write `cause` and `notes`, then run `scripts/check-gates`.
   - `cause` is required unless the verdict is `go`.
   - It is always required where the gate sets `causeRequired: "always"`.

`scripts/check-gates --self-test` runs the checker against fixtures for every rule below.

## Log format (one JSON object per line, UTF-8, regular files only, no symlinks)

| Line | Fields |
| --- | --- |
| first line, `"type": "meta"` | Exactly these keys: `gate`, `osBuild` (`kern.osversion`), `build` (executable hash prefix), `settings` (object), `batch` (integer), `runId` (unique per run). |
| `"type": "trial"` | `sub` (a sub-verdict from the thresholds), `index` (unique per sub within the log), `t` (epoch seconds, increasing within the log), `preconditions` (non-empty object of booleans), `interference` (list), `valid` (bool), `pass` (bool), `metrics` (object). Optional: `variant` (string) and `detail` (object). |
| `"type": "note"` or `"summary"` | Free-form; ignored by the checker. |

### Validity: one rule for every gate

A trial is invalid only when one of these holds:

- a precondition checked before the trial acted is false;
- interference attributed to another process was recorded during the trial. The only allowed
  form is `{"kind": "otherProcessActivation", "pid": N}`, which `TargetSession.interference`
  collects from the target's log. Human input is not a form: it ends the whole run.

Everything observed after the action is an outcome, and a bad outcome is a failure, never an
invalid trial. That includes the target window losing key focus, keys arriving in the wrong
place, and missing deliveries.

`GateLog.trial` in `Sources/ProbeDriver` derives `valid` this way. check-gates recomputes it and
rejects any log that disagrees, and an invalid trial cannot pass. The gate file tallies invalid
trials per reason (`invalidByReason`).

### Data checks

check-gates rejects:

- a repeated `(sub, index)` within a log;
- a repeated `runId` or `batch` across logs;
- an identical trial line in two logs;
- a metric that is not declared for its sub-verdict;
- a value outside its declared `range`;
- a fractional value for an `integer` metric;
- a valid trial that lacks a metric its sub-verdict bounds or uses in `untestedWhen`;
- settings that differ from the gate's `requiredSettings`.

## Gate file (`Gates/<gate>.json`)

It has exactly these keys:

- `gate`: the file's base name, and a key in `thresholds.json`.
- `osBuild`: taken from the logs.
- `trials`, `passes`: valid trials and passes, summed over the sub-verdicts.
- `metrics`: `{sub: {metric: {count, sum, min, max, mean, p50, p95, p99}}}` over valid trials.
  Percentiles use the nearest-rank method.
- `subVerdicts`: `{sub: {verdict, required, trials, passes, invalid, invalidByReason, reasons}}`,
  one entry for every sub-verdict in the thresholds, even without trials.
  - The `causeSupport` sub also lists `variants: {name: {trials, passes}}`.
  - A required gate appears as `"gate:<name>": {verdict}`, where `missing` means its file does not exist.
- `logs`: `[{path, sha256}]`, with paths relative to the repository and inside `Gates/logs/`.
- `verdict`: `go`, `no-go` or `untested`.
- `cause`, `notes`: plain text.

## Thresholds (`Gates/thresholds.json`)

### Per gate

- `optionalFailuresDecide`: whether a `no-go` from an optional sub-verdict makes the gate `no-go`.
  Only key-hold sets it, as the plan says for todo 4.
- `requiresGates`: gates whose verdict caps this one. A required gate that is `no-go` makes this
  gate `no-go` while its own sub-verdicts are still computed and kept. A required gate that is
  `untested` or missing caps this gate at `untested`. key-hold requires same-app-focus.
- `causeRequired`: `"always"` to require a cause even for `go` (same-app-focus).
- `causeSupport`: `{sub, minTrialsPerVariant}`. A `go` also needs that sub's trials, grouped by
  `variant`, to contain one passing and one failing variant with enough trials each (todo 3);
  otherwise the gate is `untested`.
- `requiredSettings`: meta settings that every log must carry, such as 15 keys per second for key-hold.

### Per sub-verdict

- `required`
- `minValidTrials`
- `belowMinTrials`: the verdict when there are some valid trials but fewer than the minimum,
  `untested` or `no-go`. same-app-focus uses `no-go`.
- `minPassRate`
- `maxInvalidShare`
- `metrics`: `{name: {range: [min, max|null], integer?, bounds?: {stat: {min?, max?}}}}`
- `untestedWhen` (optional): `[{metric, stat, below|above}]`
- `requires` (optional): other sub-verdicts that must be `go`

### Order of the sub-verdict decision

1. No valid trials: `untested`.
2. A matching `untestedWhen`: `untested`. For example, mouse-seize without observed movement or
   with fewer than two pointing devices, or a Korean negative control without corruption.
3. Fewer than `minValidTrials`: the `belowMinTrials` verdict.
4. A failed pass rate or bound: `no-go`.
5. Otherwise `go`. A `go` becomes `untested` when invalid trials make up more than
   `maxInvalidShare` of all trials.
6. A sub-verdict whose `requires` are not all `go` becomes `untested`, unless it is already
   `no-go`. This is how a negative control without corruption leaves the Korean case `untested`
   without failing the gate by itself.

### Gate verdict

1. `no-go` if a deciding sub-verdict is `no-go`. Required ones always decide; optional ones
   decide only with `optionalFailuresDecide`.
2. Otherwise `untested` if a required sub-verdict is `untested`.
3. Otherwise `go`.

`causeSupport` and `requiresGates` then apply as described above. Sub-verdicts that need real
hardware are `required: false` and stay `untested` without it.
