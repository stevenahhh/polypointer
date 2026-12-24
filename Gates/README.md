# Gates

A gate is a measured experiment whose verdict decides whether a feature is enabled. Each gate has:

- a file `Gates/<gate>.json`;
- the JSONL logs it was computed from, in `Gates/logs/`;
- its rules in `Gates/thresholds.json`.

`scripts/check-gates` recomputes every gate file from its logs. It fails closed: a `go` needs
positive proof, and anything the thresholds do not declare is refused. Todos 3 to 6 are done only
when it passes and their gate file exists. Without any gate file it prints `NOTHING CHECKED` and
exits 2.

## How the product reads a gate

Read `subVerdicts`, not only `verdict`. A consumer such as `scripts/gen-capabilities` (todo 8) or
the CDP driver (todo 14) enables a case only when its own sub-verdict is `go`, and disables only
the cases without one. The gate `verdict` decides features that need the whole gate, such as focus
borrow. `untested` is treated as `no-go` everywhere.

## Workflow

1. Run the gate through the screen runner, one file per batch of at most 50 trials:
   `scripts/gui-run ProbeDriver focus-gate --trials 50 > Gates/logs/same-app-focus-1.jsonl`.
   Batches with the same OS build, ProbeDriver build and settings are numbered from 1 without
   gaps. A batch that was aborted keeps its number, and the rerun takes the next one.
2. Run `scripts/check-gates --update Gates/<gate>.json --log LOG [--log ...]
   [--superseded LOG build|settings|aborted "why"]`. It writes every computed field. It keeps
   `notes`, and `cause` as long as the verdict stays the same.
3. Write `cause` and `notes`, then run `scripts/check-gates`. `cause` is required unless the
   verdict is `go`, and always for same-app-focus.

Keep only logs of gate runs in `Gates/logs`. The logs of failure drills such as `--stall-ms 400` or
`--page no-drop-target` go to the evidence directory.

`scripts/check-gates --self-test` runs fixtures for the rules below.

## Log format

UTF-8, one JSON object per line, no repeated keys, no symlinks. Write it with `GateLog` in
`Sources/ProbeDriver`, which fills in everything marked (auto).

| Line | Fields |
| --- | --- |
| `meta`, first line | `gate`, `osBuild` (auto), `build` (auto, 16 hex digits of the executable's hash), `settings` (exactly the keys the thresholds list), `batch`, `runId` (auto), `startedAt` (auto), `planned` (number of trials this run sets out to record) |
| `process` | `pid`, `role`: `driver` (auto), `target` or `app`. One line for every process the harness launches or activates on purpose, such as Chrome: `log.process(pid, role: .app)`. |
| `trial` | `sub`, `index` (auto, 1, 2, 3... per sub), `t` (auto), `preconditions`, `interference`, `pass`, `metrics`; optional `notMeasured`, `variant`, `detail` |
| `note` | `text`, optional `detail`. Ignored by the checker, so never the only place for a failure. |
| `summary`, last line | `t`, `trials`, `passes` (auto); optional `detail`. Written by `log.finish()` when the run did what it set out to do, whatever the trials showed. |
| `abort`, last line | `t`, `cause`: `humanInput`, `tapLost`, `signal`, `runnerGone` or `timeout`. Written automatically instead of a summary. |

### Trials

- `preconditions` holds exactly the names the sub-verdict declares, checked before the trial acts.
- A trial whose precondition failed did not act. It has no metrics and no pass.
- Every bounded metric, every metric in `passRequires` and every metric in `untestedWhen` is either
  in `metrics` or in `notMeasured` with the reason: `"notMeasured": {"observedMovement": "only one
  pointing device"}`. Never write a value that was not measured. A metric that was not measured
  never supports `go`.
- `pass: true` is refused when it contradicts a metric or when a required metric was not measured.
- A trial that crashed, timed out or went wrong is a trial with `pass: false`, not a note.

### Which trials count

| State | When | Effect |
| --- | --- | --- |
| clean | it acted | a measurement |
| interfered | it acted, with accepted interference | not counted as a trial, but its metrics still count against every bound |
| setup | a precondition failed before any trial of this log acted | not counted |
| explained | a precondition failed later, with accepted interference | not counted |
| lost | a precondition failed later without it | a failure: a late effect of an earlier trial looks the same |

`setup`, `interfered` and `explained` trials are limited by `maxInvalidShare`.

Interference is accepted only where the sub-verdict declares it. The browser cases, the key-hold
cases other than `roundTrip`, and `variants` declare none, so every front change there is an
outcome. The only cause is `{"kind": "otherProcessActivation", "pid", "startedAt", "ancestors"}`.
The checker refuses it when the process or an ancestor is a declared harness process, or when it
started after the run did. `TargetSession.interference(since:)` returns only activations that meet
this; do not pass its result to a sub-verdict that declares none.

### How a run may end

- `summary` with at least `planned` trials: complete.
- `abort` by the owner, a lost tap, a signal or a dead runner: its trials count. If none of them is
  a failure it may be set aside instead, as `aborted`.
- Anything else (no closing line, fewer trials than planned, `timeout`) may hide a failure. The log
  must be listed, and no sub-verdict of that build and settings can be `go`.

## Every log is accounted for

The check fails when `Gates/logs` holds a log that its gate file does not list, a log of a gate
without a gate file, or a file that is not a readable log. Logs may not overlap in time. A log is
either in `logs` and counted, or in `superseded` with its own counts:

- `build`: it is older than every counted log and comes from another ProbeDriver or OS build;
- `settings`: it is older than every counted log and has other settings;
- `aborted`: same build and settings, aborted from outside, and without a failure.

Results of the same build and settings are never set aside because they failed.

## Gate file

Exactly these keys: `gate`, `osBuild`, `trials`, `passes`, `metrics`, `subVerdicts`, `logs`,
`superseded`, `verdict`, `cause`, `notes`.

- `metrics`: `{sub: {metric: {count, sum, min, max, mean, p50, p95, p99}}}` over the trials that
  acted. Percentiles use the nearest-rank method.
- `subVerdicts`: one entry for every sub-verdict of the thresholds, even without trials: `verdict`,
  `required`, `trials`, `passes`, `invalid`, `lost`, `byReason`, `notMeasured`, `variants`, `reasons`.
  A required gate appears as `"gate:<name>": {verdict}`.
- `logs`: `[{path, sha256}]`.
- `superseded`: `[{path, sha256, reason, explanation, osBuild, build, settings, batch, trials,
  passes, failed, ending}]`.

## Thresholds

Per gate:

- `settings`: the exact setting names. A value is required as written, `null` allows any. Put
  everything that changes what is measured here (the chosen `recipe`, the launch method), because
  only batches with equal settings are summed. A factor that varies inside one run is a `variant`.
- `optionalFailuresDecide`: whether an optional `no-go` makes the gate `no-go` (key-hold only).
- `requiresGates`: a required gate that is `no-go` makes this gate `no-go`. One that is `untested`,
  missing or from another OS build caps it at `untested`. The own sub-verdicts are kept.
- `causeRequired`, and `causeSupport`: a `go` needs one passing and one failing variant with enough
  trials each.

Per sub-verdict: `required`, `minValidTrials`, `belowMinTrials` (the verdict when proof is missing),
`minPassRate`, `maxInvalidShare`, `preconditions`, `interference`, `metrics` (`range`, `integer`,
`bounds`), and optionally `passRequires` (limits for each passing trial), `trialsPerVariant`,
`requires` (other sub-verdicts that must be `go`) and `untestedWhen`.

The sub-verdict is the first that applies:

1. no trial acted and none was lost: `untested`;
2. `untestedWhen` matches, or its metric was not measured: `untested`. This is mouse-seize with one
   device, no named device or no observed movement, and the Korean control without corruption;
3. a failed pass rate or bound, or a lost state: `no-go`, however few trials there are;
4. a missing proof (too few trials, a metric not measured, too few trials of a variant, too many
   invalid trials): `belowMinTrials`;
5. `go`, unless a log may hide a failure or a sub-verdict it requires is not `go`.

The gate is `no-go` if a deciding sub-verdict is, otherwise `untested` if a required one is not
`go`, otherwise `go`. `causeSupport` and `requiresGates` then apply.

## Limits of the human input detector

During a run, `ProbeDriver`'s event tap sees keys, modifier keys, mouse buttons, movement, drags and
scrolling. It does **not** see media keys (volume, brightness, playback) or trackpad gestures
(pinch, rotate, swipe between Spaces), so those do not abort a run. Before the run the system idle
clocks decide. Secure event input ends every run, so the `secureInput` case of key-hold cannot be
measured through `gui-run` and stays `untested`.
