# Gates

A gate is a measured experiment whose verdict decides whether a feature is enabled. Each gate has:

- a file `Gates/<gate>.json`;
- the JSONL logs it was computed from, `Gates/logs/<gate>-1.jsonl`, `-2`, `-3` and so on;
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

1. Run the gate through the screen runner, at most 50 trials at a time:
   `scripts/gui-run ProbeDriver focus-gate --trials 50`. Do not redirect the output into
   `Gates/logs`: ProbeDriver creates the next log file itself and never opens an existing one.
   `gui-run` then enters the log into the gate file, also after a failed or aborted run.
2. Repeat until there are enough trials. After an abort, just run it again.
3. Fill in what `check-gates` lists as "to do":
   - `cause` and `notes`, in the gate file. `cause` is required unless the verdict is `go`, and
     always for same-app-focus. It is cleared when the verdict changes.
   - why a log is not counted: `scripts/check-gates --update Gates/<gate>.json --why LOG "text"`.
     One text covers all logs with the same build and settings.
4. Run `scripts/check-gates`, and commit the gate file together with its logs after every session,
   finished or not, and before any `git stash`, `git clean` or `git restore`. Until then, one such
   command can remove the newest log together with its entry, and nothing would show that it existed.

Never edit, rename, replace or delete a log. Send the output of failure drills such as
`--stall-ms 400` or `--page no-drop-target` elsewhere: `scripts/gui-run --log-dir DIR ProbeDriver ...`.
`selftest` keeps a log only with `--log-dir`.

An empty log, or one without a single complete line, comes from a run that could not write its first
line, for example because the disk was full. The first line is written before anything is measured.
Keep the file, free some space, and explain it:
`scripts/check-gates --update Gates/<gate>.json --why LOG "the disk was full"`. It stays listed with
`acted: null`. If the gate has no other log yet, run the gate again first.

`scripts/check-gates --self-test` runs the cases in `scripts/check-gates-cases.py`.

## Writing a gate in ProbeDriver

```swift
guard let log = GateLog(gate: "browser-background", settings: [...], planned: 20) else { return ExitCode.failure }
// before every launch of a process that belongs to the test:
log.process(pid, role: .app)

let holds = ["otherAppFrontmost": ...]            // check first
guard !holds.values.contains(false) else { log.skip(sub: "launch", preconditions: holds); continue }
let trial = log.start(sub: "launch", preconditions: holds)
// only now act
trial.end(pass: ..., metrics: [...], notMeasured: [...])

log.finish()                                      // the run did what it set out to do
```

- Create the log before anything under test starts, and start a trial before it acts. Everything
  that belongs to the trial, also its clean-up, happens before `end`.
- A trial that crashed, hung or went wrong ends with `pass: false`. Give every wait inside a trial a
  timeout below `maxTrialSeconds`.
- A run that has to give up returns its exit code without `finish()`.
- `planned` counts valid trials. Trials that were skipped or interfered with do not fill it, so go on
  until the planned number of valid trials is reached.
- Tag every event you post, and set the tag once: CoreGraphics keeps the first value written to
  `eventSourceUserData` and ignores later ones. An untagged event ends the run as human input.
- mouse-seize: start the trial before the device is seized and end it after the release is confirmed.
  If the seizure fails, the second mouse moves the system cursor. The sentinel then ends the run, and
  the gate file shows a failed trial (`unfinished:pointerMoved`) and `no-go` without further code.
  - Use only the second mouse during the trial, and stop moving it before the release is tested: after
    a correct release it moves the cursor again, which would be recorded as a failure.
  - The gate's own wait for the movement must end before `maxTrialSeconds`, or "not moved" becomes
    `no-go` instead of `untested`.
  - A stray key press, a sleep or a screen lock during the trial blocks `go` for this build, because
    the log cannot tell it from a leaking device. Run `scripts/build-app` again, which gives a new
    build, and repeat the trial. The earlier run stays listed and needs a written reason.
- key-hold: write one trial per Korean sentence, in the negative control too. One long trial would
  exceed `maxTrialSeconds`, and in this gate that decides the verdict.
- key-hold: a replayed event that lost its tag looks like the owner's input. Treat a `cut:humanInput`
  in a run that nobody touched as a failure to investigate, not as an interruption.

## Log format

UTF-8, one JSON object per line, no repeated keys, no symlinks. `GateLog` fills in everything
marked (auto). The clock (auto) is three fields: `t`, the wall clock, and `awake` and `asleep`, the
seconds this Mac was awake and asleep since it started. Durations are differences of `awake`, so
neither a sleep nor a changed wall clock alters them.

| Line | Fields |
| --- | --- |
| `meta`, first line | `gate`, `number` (auto, as in the file name), `osBuild` (auto), `build` (auto, 16 hex digits of the executable's hash), `settings` (exactly the keys the thresholds list), `startedAt` (auto), `planned` |
| `process` | `pid`, `role`: `driver` (auto), `target` (auto) or `app`. One line for every process the harness launches or activates on purpose. |
| `start` | `sub`, `index` (auto, 1, 2, 3... per sub), clock, `preconditions`, optional `variant`. Written before the trial acts. |
| `end` | `sub`, `index`, clock, `pass`, `metrics`, `interference`; optional `notMeasured`, `detail`, and `locked: true` (auto) when the screen is locked |
| `skip` | like `start`, with `interference` and optional `locked` (auto): a precondition failed, so the trial did not act |
| `note` | `text`, optional `detail`. The checker only counts notes, so a failure never goes there alone. |
| `summary`, last line | clock, `trials`, `passes` (auto); optional `detail` |
| `abort`, last line | clock, `cause`. Written automatically instead of a summary, by ProbeDriver or, when it was killed, by `gui-run`. |

`preconditions` holds exactly the names the sub-verdict declares. Every bounded metric, every metric
in `passRequires` and every metric in `untestedWhen` is either in `metrics` or in `notMeasured` with
the reason: `"notMeasured": {"observedMovement": "only one pointing device"}`. Never write a value
that was not measured. `pass: true` is refused when it contradicts a metric or when a required
metric was not measured.

### What happens to each trial

| State | When | Effect |
| --- | --- | --- |
| clean | it ended in time | a measurement |
| interfered | it ended in time, with accepted interference | not counted as a trial, but its metrics count against every bound |
| overlong | it took longer than `maxTrialSeconds`, whatever ended it | a failure |
| unfinished | it was cut off by a cause that is not shown to be outside the test | a failure |
| lost | a precondition failed after an earlier trial acted, without accepted interference | a failure: a late effect of that trial looks the same |
| cut | it was cut off by a cause from outside, or the Mac slept or its screen was locked before it ended | not counted, nor are its metrics |
| unclear | the same in a sub-verdict with `measuresCursor` | not counted, and blocks a `go` |
| setup | a precondition failed before any trial of the log acted | not counted |
| explained | a precondition failed later, with accepted interference, or after a sleep or with the screen locked | not counted |

Every state except clean is tallied with its reason in `byReason`, such as `cut:sleep`. Trials that
are not counted are limited by `maxInvalidShare`. A sleep never excuses a hang or a crash: a trial
that was awake for longer than `maxTrialSeconds` is overlong, and what cut a trial off comes first.

Interference is accepted only where the sub-verdict declares it. The only cause is
`{"kind": "otherProcessActivation", "pid", "startedAt", "ancestors"}`. It is refused when the process
or an ancestor is a declared harness process, or when it started after the run did.
`TargetSession.interference(since:)` returns only activations that meet this; do not pass its result
to a sub-verdict that declares none.

### What an abort means

| Cause | A trial it cuts off | Between two trials |
| --- | --- | --- |
| `humanInput`, `pointerMoved`, `screenLocked`, `tapLost`, `heartbeatLost`, `signal`, `runnerGone` | cut (unclear with `measuresCursor`, where `pointerMoved` is a failure) | harmless |
| `secureInput` (an app under test can turn it on) | a failure | harmless |
| `timeout`, `driverDied`, `driverStopped` | a failure | the log may hide a failure: no `go` for this build and settings |

A summary with fewer valid trials than planned may hide a failure too. Before the first trial has
acted, every abort is harmless.

## Which logs count

All logs with the settings that the gate file chose, and of the newest build and OS build measured
with them. A build counts as measured once a trial of it has started. From then on it replaces every
older one, never the other way round; a run that ended before its first trial replaces nothing. Logs
with other settings, such as a rejected recipe, may be older or newer. `--update --chosen LOG`
chooses the settings of that log.

Every other log stays in the gate file with its own result and a written reason. Only a run without a
started trial needs no reason. The check fails
when a log is missing, changed, renamed or not listed, when the numbers have a gap, when two runs
overlap in time, and when `Gates/logs` holds anything else.

What remains: a log that was deleted before `gui-run` could enter it, or together with its entry in
the gate file, leaves a trace only if it was not the newest one.

## Gate file

Exactly these keys: `gate`, `osBuild`, `build`, `settings`, `trials`, `passes`, `metrics`,
`subVerdicts`, `logs`, `verdict`, `cause`, `notes`. All but the choice of `settings`, `cause`,
`notes` and the `why` of a log is computed.

- `metrics`: `{sub: {metric: {count, sum, min, max, mean, p50, p95, p99}}}` over the trials that
  ended. Percentiles use the nearest-rank method.
- `subVerdicts`: one entry for every sub-verdict of the thresholds, even without trials: `verdict`,
  `required`, `trials`, `passes`, `invalid`, `byReason`, `longestSeconds`, `notMeasured`, `variants`,
  `reasons`. A required gate appears as `"gate:<name>": {verdict}`. `longestSeconds` is the longest
  trial that started: compare it with `maxTrialSeconds` to see slow passes.
- `logs`: `{path: {sha256, counted, why, osBuild, build, settings, acted, trials, passes, ending,
  unfinished, failed, notes}}`. `acted` says whether a trial started. `unfinished` names the trial that an abort cut off, its duration and how it was
  judged.

## Thresholds

Per gate:

- `settings`: the exact setting names. A value is required as written, `null` allows any. Put
  everything that changes what is measured here (the chosen `recipe`, the launch method), because
  only logs with equal settings are summed. A factor that varies inside one run is a `variant`.
- `optionalFailuresDecide`: whether an optional `no-go` makes the gate `no-go` (key-hold only).
- `requiresGates`: a required gate that is `no-go` makes this gate `no-go`. One that is `untested`,
  missing, wrong or from another OS build caps it at `untested`. The own sub-verdicts are kept. Run
  `--update` again after the required gate changed.
- `causeRequired`, and `causeSupport`: a `go` needs one passing and one failing variant with enough
  trials each.
- `like`: the rules of another gate, except for the keys given here. `key-hold-private` is the
  key-hold gate of todo 19: the same rules with accelerators on, on top of same-app-focus-private.

Per sub-verdict: `required`, `minValidTrials`, `belowMinTrials` (the verdict when proof is missing),
`minPassRate`, `maxInvalidShare`, `maxTrialSeconds`, `preconditions`, `interference`, `metrics`
(`range`, `integer`, `bounds`), and optionally `measuresCursor`, `passRequires` (limits for each
passing trial), `trialsPerVariant`, `requires` (other sub-verdicts that must be `go`) and
`untestedWhen`.

The sub-verdict is the first that applies:

1. a trial failed as a whole (overlong, unfinished, lost), or a maximum was exceeded: `no-go`;
2. no trial ended: `untested`;
3. `untestedWhen` matches, or its metric was not measured: `untested`. This is mouse-seize with one
   device, no named device or no observed movement, and the Korean control without corruption;
4. a missed minimum or pass rate: `no-go`, however few trials there are;
5. a missing proof (an unclear trial, too few trials, a metric not measured, too few trials of a
   variant, too many trials that do not count): `belowMinTrials`;
6. `go`, unless a log may hide a failure or a sub-verdict it requires is not `go`.

The gate is `no-go` if a deciding sub-verdict is, otherwise `untested` if a required one is not
`go`, otherwise `go`. `causeSupport` and `requiresGates` then apply.

## Limits of the human input detector

During a run, `ProbeDriver`'s event tap sees keys, modifier keys, mouse buttons, movement, drags and
scrolling. It does **not** see media keys (volume, brightness, playback) or trackpad gestures
(pinch, rotate, swipe between Spaces), so those do not abort a run. Before the run the system idle
clocks decide.

Any input from real hardware ends a run, and so do a locked screen and secure event input. The `autorepeat` and
`secureInput` cases of key-hold can therefore not be measured through `gui-run` and stay `untested`.
Of input without the harness tag, a log holds only whether the pointer moved (`pointerMoved`) or
something else happened (`humanInput`), never which key or button.
