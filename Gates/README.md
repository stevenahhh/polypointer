# Gates

A gate is a measured experiment whose verdict decides whether a feature is enabled. Each gate has:

- a file `Gates/<gate>.json`;
- the JSONL logs it was computed from, `Gates/logs/<gate>-1.jsonl`, `-2`, `-3` and so on;
- its rules in `Gates/thresholds.json`.

`scripts/check-gates` recomputes every gate file from its logs. It fails closed: a `go` needs
positive proof, and anything the thresholds do not declare is refused. A gate counts as done only
when it passes and its gate file exists. Without any gate file it prints `NOTHING CHECKED` and
exits 2.

## How the product reads a gate

Read `subVerdicts`, not only `verdict`. A consumer such as `scripts/gen-capabilities` or
the CDP driver enables a case only when its own sub-verdict is `go`, and disables only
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
Only a power loss can also empty a log that held results, so do not call that a full disk.
Keep the file, free some space, and explain it:
`scripts/check-gates --update Gates/<gate>.json --why LOG "the disk was full"`. It stays listed with
`acted: null`. If the gate has no other log yet, run the gate again first.

A log that the checker refuses, for example because of a misspelled metric name, stops every update of
its gate. Fix the cause, run `scripts/build-app`, which gives a new build, measure again, and explain the
refused log in the same way with `--why`. It stays listed with its hash, `ending: "refused: ..."` and
your reason, and nothing in it is judged. Because it may hold a failure, it blocks `go` until only
logs of another build, all newer than itself, count. A log without a closing line, with a cut-off last
line or under another name cannot be set aside: close or restore it.

When a verdict changed, also run `scripts/gen-capabilities` and commit its result, the file the app reads.
`scripts/gen-capabilities --check` says whether it is up to date.

When a gate file changed, also run `scripts/check-compat --update` and commit `docs/COMPATIBILITY.md`: its table is
generated from the gate files and the rows in `Compat/rows.json`. `scripts/check-compat` fails when they differ.

`scripts/check-gates --self-test` runs the cases in `scripts/check-gates-cases.py`,
`scripts/gui-run --self-test` those in `scripts/gui-run-cases.py`, and
`scripts/check-compat --self-test` those in `scripts/check-compat-cases.py`.

## Writing a gate in ProbeDriver

```swift
guard let log = GateLog(gate: "browser-background", settings: [...], planned: 20) else { return ExitCode.failure }
// before every launch of a process that belongs to the test:
log.process(pid, role: .app)

let holds = ["otherAppFrontmost": ...]            // check first
guard !holds.values.contains(false) else { log.skip(sub: "launch", preconditions: holds); continue }
let trial = log.start(sub: "launch", preconditions: holds)
// only now act
if frontmostChanges > 0 { trial.fail(["frontmostChanges": 1]) }   // as soon as a bound is missed
trial.end(pass: ..., metrics: [...], notMeasured: [...])

log.finish()                                      // the run did what it set out to do
```

- Create the log before anything under test starts, and start a trial before it acts. Everything
  that belongs to the trial, also its clean-up, happens before `end`.
- Report every missed bound with `trial.fail`, one by one, as soon as it is known and before the next
  `await`, also directly before `end`. `end` still follows. Name only metrics that missed their bound,
  and use `trial.fail([:])` for a failure without a metric. A recorded failure always counts: no
  interference, sleep, lock or abort excuses it. One that is first reported in `end` counts as known
  too, because nothing shows that the sleep or the abort came first.
- Never sit in a blocking call while a bound may already be missed, and keep every blocking call, such
  as an accessibility request, short. If the owner acts during it and the trial then ends with a bare
  `end(pass: false)`, that counts as a failure and costs the whole series: no `go` for this build.
- `trial.fail` is a failure in every sub-verdict, also in variants and negative controls, whatever its
  metrics. A trial that is expected to fail, such as a losing variant or the Korean negative control,
  records its outcome only with `end(pass: false, metrics: ...)`. So does a mouse-seize trial that
  could not measure anything. In a variant that is expected to pass, report a miss with `trial.fail`.
  If a sleep, a lock or an abort cuts off a trial that ends with `pass: false` where trials may be
  expected to fail, the log cannot tell which it was: the trial is `unclear` and blocks `go`.
- Run the variants first, before the recipe trials, so that such an interruption costs a batch or two
  and not the whole series. A trial that is expected to fail yields once (`await Task.yield()`) directly
  before `end(pass: false)`, which lets an abort that is already under way end the run first, and it
  gives A the focus back before `end`. Otherwise the next trial is skipped as `lost`, a failure.
- A timeout of the thing under test, such as a page that never loads, is the failed value
  (`pageLoaded: 0`), not `notMeasured`. That is only for what the harness could not measure.
- A trial that crashed, hung or went wrong ends with `pass: false`. Give every wait inside a trial a
  timeout below `maxTrialSeconds`.
- A run that has to give up returns its exit code without `finish()`.
- `planned` counts valid trials. Trials that were skipped or interfered with do not fill it, so go on
  until the planned number of valid trials is reached.
- Tag every event you post, and set the tag once: CoreGraphics keeps the first value written to
  `eventSourceUserData` and ignores later ones. An untagged event ends the run as human input.
- Gates use neither announced events nor `gui-run --attended` (see below).
- mouse-seize: start the trial before the device is seized and end it after the release is confirmed.
  If the seizure fails, the second mouse moves the system cursor. The sentinel then ends the run, and
  the gate file shows a failed trial (`unfinished:pointerMoved`) and `no-go` without further code.
  - A person moves the second mouse, but the run is not attended: a seized mouse no longer reaches the
    sentinel, and the sentinel ending the run is what shows a cursor that moved.
  - The program shows the person every step in Korean, in a window on each display that takes no click
    (`SeizeGuide.swift`), and plays three sounds. `seize-gate --guide-images DIR` draws all pages.
  - First the passive run: `scripts/gui-run --attended ProbeDriver seize-gate --listen`. It seizes nothing.
    The person moves the mouse with the cable, then the other one, 8 seconds each. The other order is
    refused. Being attached proves nothing: a receiver may have no mouse, and the lid may be closed. So only
    this run, at most 30 minutes old, shows that a mouse stays, and `deviceCount` counts only mice that moved
    in it. The line `mice` names both; ask the person whether this was the order.
  - Then `scripts/gui-run --attended ProbeDriver seize-gate --rest && POLY_SEIZE_DEVICE=<seize>
    POLY_KEEP_DEVICE=<keep> scripts/gui-run ProbeDriver seize-gate`. The first command explains the step and
    ends after a minute without input.
  - Then both again with `--unplug` at the end of each. After that the passive run is needed again. Both
    refuse while the receiver 046d:c539 is attached, because the mouse would go on by radio.
  - Other programs of the user: nobody can prove to ProbeDriver that gui-run started it, since a program can
    imitate everything that gui-run passes. So no mouse is read or seized unless the window server shows the
    page; it says how to stop, and 5 seconds pass before the first seizure. `--hold` obeys only a parent of
    the same build over an inherited socket. The record of the passive run can be forged, and then names
    another mouse as the one that stays; the pages say that any key ends the seizure. A run marked as attended
    ignores keys, so nothing is seized in one. `seize-gate --self-check` tries all this with invented devices.
  - Child processes get the grants of ProbeDriver. So they all get a fixed environment. `ChildProcess`
    makes `/bin/sh` and `/usr/bin/open`; `OwnChild` starts this program again, suspended until its running
    code is shown to be the same. A self-check that starts something exits 75 in the installed
    app and wherever a grant is held, also in a terminal that has one.
  - A mouse with media or sleep keys, such as a receiver, is refused, because a seizure takes the keys too.
  - A touch of the other mouse, or of any mouse while none is seized, ends the run with `otherPointer`. Run it
    again; the build is not lost. A key or a click still blocks it. So should a touch of the trackpad, by the
    mark that macOS gives to events of touch devices; that was never tried. Without the mark it is `no-go`.
    After a touch, the last page and the abort line ask whether it was one. If the answer is no, or the lid is
    closed, do not count a later run before that is explained.
  - The lid may be open or closed, but it must stay as it is. Both mice stay connected from the passive run to
    the last step; otherwise the passive run is needed again.
  - `releaseOnExit` and `releaseOnUnplug` do not decide the gate. The second-mouse seats need
    both to be `go` as well.
  - The gate's own wait for the movement must end before `maxTrialSeconds`, or "not moved" becomes
    `no-go` instead of `untested`.
  - A stray key press, a sleep or a screen lock during the trial blocks `go` for this build, because
    the log cannot tell it from a leaking device. Run `scripts/build-app` again, which gives a new
    build, and repeat the trial. The earlier run stays listed and needs a written reason.
- other-app-first-mouse-click (the first click into an app you are not using): clicks into ProbeTarget while ProbeDriver itself is in front,
  with a window over the target. `passedWindows` counts the windows of the target that came in front of a window of another
  application at any reading of the window server during the trial. A trial watches on for 0.5 s after the click,
  with nothing repaired meanwhile, so a front or an order that is lost late fails the click that caused it; the
  detail names the time. What shows later still is a failed precondition of the next trial (`lost`).
  A click that passed counts only if no two readings are more than 8 ms apart (`longestGapMs`, up to 50 ms after the
  last answer; `lateGapMs` in the detail is for the time after it). At most 400 clicks may be made for the 200.
  `repeatClick` has the same bounds for a second and a third click into B, which the click before it made the main
  window. Nothing is set back in between; if B is not the main window any more, the click is `lost`.
  `clickPlaces` has the same bounds near the four corners of the canvas and on a button with a target of its own,
  where the action of the button is the delivery. Both are required, and `click` requires a `go` from both: a failed
  trial of either makes the gate `no-go`, and a part that was not made leaves `click` `untested`.
  Nobody opens, closes or moves windows meanwhile: a window of another application that goes back by itself looks
  the same. A `go` holds only for views that accept the first click; the name says so, because the capability is
  read by its name. Survey logs have the setting `series: survey` and never count;
  a double click and a right click are only there.
  Measured in ProbeTarget only, on one Mac with one display. Not measured: more than three clicks in a row, clicks
  closer together than about 0.55 s, a button in a window that is already the main one.
- key-hold: write one trial per Korean sentence, in the negative control too. One long trial would
  exceed `maxTrialSeconds`, and in this gate that decides the verdict.
- key-hold and key-hold-private: a replayed key that lost its tag looks exactly like the
  owner's. These gates have `replaysKeys`, so once a trial of a run has acted, an abort with
  `humanInput` blocks `go` for that build, during a trial and between two trials. No written reason
  lifts this. So run them when nobody will touch the keyboard. After a real key press, run
  `scripts/build-app`, which gives a new build, and start over. If nobody touched the Mac, a key lost
  its tag: fix that first. Pointer movement (`pointerMoved`) stays harmless.

## Log format

UTF-8, one JSON object per line, no repeated keys, no symlinks. `GateLog` fills in everything
marked (auto). The clock (auto) is three fields: `t`, the wall clock, and `awake` and `asleep`, the
seconds this Mac was awake and asleep since the log began. Durations are differences of `awake`, so
neither a sleep nor a changed wall clock alters them.

Logs are committed to a public repository. They show when a run took place, how long the Mac was
awake and asleep during it, whether its screen was locked, and the number, size, scale and refresh rate
of its displays, never their names or serial numbers. They do not show when the Mac was
started or how long it slept before the run. Keep anything else about the owner out of `detail`.

| Line | Fields |
| --- | --- |
| `meta`, first line | `gate`, `number` (auto, as in the file name), `osBuild` (auto), `build` (auto, 16 hex digits of the executable's hash), `settings` (exactly the keys the thresholds list), `startedAt` (auto), `planned` |
| `process` | `pid`, `role`: `driver` (auto), `target` (auto) or `app`. One line for every process the harness launches or activates on purpose. |
| `start` | `sub`, `index` (auto, 1, 2, 3... per sub), clock, `preconditions`, optional `variant`. Written before the trial acts. |
| `end` | `sub`, `index`, clock, `pass`, `metrics`, `interference`; optional `notMeasured`, `detail`, and `locked: true` (auto) when the screen is locked |
| `fail` | `sub`, `index`, clock, `metrics` (those that missed a bound); optional `notMeasured`, `detail` and `locked` (auto). The running trial has failed. Behind an abort line also `atEnd: true` (auto) when `end` wrote it, and then `late` (auto): the bounds that `trial.fail` reported only after the abort. |
| `skip` | like `start`, with `interference` and optional `locked` (auto): a precondition failed, so the trial did not act |
| `note` | `text`, optional `detail`. The checker only counts notes, so a failure never goes there alone. `displays` (auto) names the displays at the start of the run: size in points, scale, refresh rate (0: unknown), which one is main. `check-gates` prints for each gate file over which of these set-ups its logs were made; no verdict depends on it. |
| `summary`, last line | clock, `trials`, `passes` (auto); optional `detail` |
| `abort`, last line | clock, `cause`. Written automatically instead of a summary, by ProbeDriver or, when it was killed, by `gui-run`. Only a `fail` line of the trial it cut off may follow, for a failure that is not shown to be later than the abort. |

`preconditions` holds exactly the names the sub-verdict declares. Every bounded metric, every metric
in `passRequires` and every metric in `untestedWhen` is either in `metrics` or in `notMeasured` with
the reason: `"notMeasured": {"observedMovement": "only one pointing device"}`. Never write a value
that was not measured. `pass: true` is refused when it contradicts a metric or when a required
metric was not measured.

### What happens to each trial

| State | When | Effect |
| --- | --- | --- |
| clean | it ended in time | a measurement |
| setAside | it passed, but the metric that `setAside` names is above its limit, so the measurement was too coarse | neither a trial nor invalid; with more than `maxTrials` of both kinds there is no `go` |
| interfered | it ended in time, with accepted interference | not counted as a trial, but its metrics count against every bound |
| overlong | it took longer than `maxTrialSeconds`, whatever ended it | a failure |
| unfinished | it was cut off by a cause that is not shown to be outside the test | a failure |
| failed | a failure is on record that is not shown to be later than a sleep, a lock or the abort; this comes before every other state | a failure, with its metrics |
| lost | a precondition failed after an earlier trial acted, without accepted interference | a failure: a late effect of that trial looks the same |
| cut | it was cut off by a cause from outside, or the Mac slept or its screen was locked before it ended | not counted, nor are its metrics |
| unclear | the same in a sub-verdict with `measuresCursor`, or by `humanInput` in a gate with `replaysKeys`, or a trial that need not pass (`minPassRate` 0) ended with `pass: false` | not counted, and blocks a `go` |
| setup | a precondition failed before any trial of the log acted | not counted |
| explained | a precondition failed later, with accepted interference, or after a sleep or with the screen locked | not counted |

Every state except clean is tallied with its reason in `byReason`, such as `cut:sleep`, or
`failed:sleep` for a trial that had failed and what cut it off (`failed:ended` if nothing did). Trials that
are not counted are limited by `maxInvalidShare`. A sleep never excuses a hang or a crash: a trial
that was awake for longer than `maxTrialSeconds` is overlong, and what cut a trial off comes first.

When the displays change, `GateLog` writes the note `displays changed` with the new set-up and marks the
running trial, or the next one that is skipped, with the interference `{"kind": "displaysChanged"}` (auto).
It is accepted in every sub-verdict, but only behind such a note. A gate that measured points on the screen
before asks `log.displaysChanged` before each trial and ends the run with that abort cause.

Any other interference is accepted only where the sub-verdict declares it. The only cause is
`{"kind": "otherProcessActivation", "pid", "startedAt", "ancestors"}`. It is refused when the process
or an ancestor is a declared harness process, or when it started after the run did.
`TargetSession.interference(since:)` returns only activations that meet this; do not pass its result
to a sub-verdict that declares none.

### What an abort means

| Cause | A trial it cuts off | Between two trials |
| --- | --- | --- |
| `otherPointer`: the cursor moved, and something other than the device under test is shown to have moved it | cut, also with `measuresCursor` | harmless |
| `humanInput`, `pointerMoved`, `screenLocked`, `tapLost`, `heartbeatLost`, `signal`, `runnerGone` | cut, or failed if it had already failed (unclear with `measuresCursor`, where `pointerMoved` is a failure) | harmless, except `humanInput` with `replaysKeys`: no `go` for this build and settings |
| `displaysChanged`, written by ProbeDriver | never cuts one off | harmless |
| `secureInput` (an app under test can turn it on) | a failure | harmless |
| `timeout`, `driverDied`, `driverStopped` | a failure | the log may hide a failure: no `go` for this build and settings |

A summary with fewer valid trials than planned may hide a failure too. Before the first trial has
acted, no abort changes a verdict.

## Which logs count

All logs with the settings that the gate file chose, and of the newest build and OS build measured
with them. A build counts as measured once a trial of it has started. From then on it replaces every
older one, never the other way round; a run that ended before its first trial replaces nothing. Logs
with other settings, such as a rejected recipe, may be older or newer. `--update --chosen LOG`
chooses the settings of that log.

Every other log stays in the gate file with its own result and a written reason. Only a run that a
cause of the first row above ended before its first trial needs none; a build that crashed or gave up
before it does. The check fails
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
  unfinished, failed, notes}}`. `acted` says whether a trial started. In a refused log `acted` and
  `failed` are null. `unfinished` names the trial that an abort cut off, its duration and how it was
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
- `replaysKeys`: the thing under test posts key events itself; see `humanInput` above.
- `causeRequired`, and `causeSupport`: a `go` needs one passing and one failing variant with enough
  trials each, in a sub-verdict that is itself `go`. The two must be one of its `pairs`, which differ in
  one factor.
- `like`: the rules of another gate, except for the keys given here. `key-hold-private` is the
  key-hold gate with accelerators on: the same rules, on top of same-app-focus-private.
- `logsOf`: the gate that wrote the logs, when it is not the name of this gate. The ax-live gates are one for each case,
  because a gate file counts the logs of one setting: `ax-live-text` holds logs whose meta line says `ax-live`, with
  `case` `text`. The logs are named `ax-live-text-N.jsonl`, and N is the number in their meta line.
  Every run of `ax-live` writes its own log with number 1, so a later run on a newer build gets gates of its own,
  such as `ax-live-text-50-run-21`. The gate file of the earlier build stays, and its `notes` say that it is superseded.

Per sub-verdict: `required`, `minValidTrials`, `belowMinTrials` (the verdict when proof is missing),
`minPassRate`, `maxInvalidShare`, `maxTrialSeconds`, `preconditions`, `interference`, `metrics`
(`range`, `integer`, `bounds`), and optionally `setAside`, `measuresCursor`, `passRequires` (limits for each
passing trial), `trialsPerVariant`, `requires` (other sub-verdicts that must be `go`) and
`untestedWhen`.

Two more keys are for a trial that holds many rounds, as one batch of `ax-live` does. `weigh` names two integer,
bounded metrics: the first is how many trials the trial counts for, the second how many of them passed. A trial that
failed counts its right rounds as passes, so one wrong round of 50 is 49 of 50. `minValidTrials` then counts rounds.
`variantPattern` is a regular expression that the `variant` of a trial, such as `batch 3`, has to match when it has one.

The sub-verdict is the first that applies:

1. a trial failed as a whole (overlong, unfinished, failed, lost), or a maximum was exceeded: `no-go`;
2. no trial ended: `untested`;
3. `untestedWhen` matches, or its metric was not measured: `untested`. This is mouse-seize with one
   device, no named device or no observed movement, and the Korean control without corruption;
4. a missed minimum or pass rate: `no-go`, however few trials there are;
5. a missing proof (an unclear trial, too few trials, a metric not measured, too few trials of a
   variant, too many trials that do not count): `belowMinTrials`;
6. `go`, unless a log may hide a failure or a sub-verdict it requires is not `go`.

The gate is `no-go` if a deciding sub-verdict is, otherwise `untested` if a required one is not
`go`, otherwise `go`. `causeSupport` and `requiresGates` then apply.

## Cases that are no gate

Both need `--log-dir DIR`, because the checker refuses such a log in Gates/logs.

- **An event without the harness tag.** Announce exactly one left click or key event, down or up,
  directly before posting it: `guard sentinel.announce(event) else { give up }; event.post(tap: ...)`.
  Announce each half of a click separately and wait until it has arrived. The allowance ends with the
  first event of the same type, timestamp and key or point, or after 0.25 s. Do not change the event in
  between. Anything else ends the run as input of the owner, also a posted event whose timestamp macOS
  replaced; the reason then says so. The log gets an `announced` line with the kind, never the key.
  `selftest --announced-event` and `--unannounced-event` show both outcomes on the screen.
- **Cases by the hand of the owner:** `scripts/gui-run --attended --log-dir DIR ProbeDriver ...`. Only
  when the owner asked for it and sits at the Mac. It asks for no idle time and does not end on input. The
  lock, the time limit, the clean-up and the front app work as always, and so do the aborts for a locked
  screen, secure event input and a lost tap. The meta line says `"attended": true`.

## Real agents in ProbeTarget

`scripts/gui-run scripts/agent-test run SCENARIO` lets the installed command omo work through the whole product while nobody
is at the Mac. The scenarios are in `AgentScenario.swift`: the task and its limits, what may be allowed, what must be refused,
and what ProbeTarget must have logged. The script starts the agents, and `ProbeDriver agent-host` runs the product; an agent
is never a child of ProbeDriver, because it would get the grants.

- **The wiring is the app's own.** `Sources/ProbeDriver/App` holds links to the files of the app, `Composition.swift` among
  them, so a guard that is added to one of these is here as well, or ProbeDriver does not build. When the app gets a new file that
  these need, link it too. Three files are not linked, and a guard in them is not tested here: `Prompts.swift`, for which
  ProbeDriver has a type of that name of its own, `AppDelegate.swift` and `main.swift`.
- **Nobody answers prompts there, so ProbeDriver does.** In Polypointer.app only the click of a person allows a
  connection or an action, and nothing in the app can change that. The approver exists only in ProbeDriver. It allows what
  the scenario lists, each entry once, and denies everything else. Every answer is in the log.
- **Who can connect:** the relay signed like ProbeDriver itself, as in the app, and only the child of an agent that this very
  run started. The socket is in the private directory of the run and not where the app listens. Another program can start a
  run of its own; it reaches nothing but ProbeTarget with it.
- **Where agents act:** in windows of the ProbeTargets that this run started, and only in the processes it started. They learn
  of no other window. The window is checked before the lease, and before each action again.
- **One ProbeTarget for each agent.** The product presses a native button only in the main window of its app, so in one process
  only one agent could press. The front stays with the app that had it before. The scenario `behind` expects the refusal
  `command_goes_elsewhere`: its button is in B, while A is the main window of the same process.
- **What the agent can use:** the tools of the relay and nothing else; `scripts/agent-test --help` says how.
- **Which omo and Claude Code:** only the versions in `TRIED` of `scripts/agent-test`. For others run `scripts/agent-test
  try-isolation` first: it asks no model and works in an invented home, not in that of the person.
- **Before and after a run with the login:** `scripts/agent-test before` says whether everything is ready and what the runner looks at
  himself. A run then compares the home by names, sizes and times, and fails when a lock, a process or its folder is left, when a
  new file could start a program, or when the first answer took in more tokens than `FIRST_ANSWER` allows. It opens no file with
  the state of the accounts, and makes a clone of it before omo starts, which only the user can open. When the person's own omo has answered after the run, call
  `scripts/agent-test after`: it deletes the clone. It keeps it and tells its name when the run may have hurt the file, and no new
  run begins while one is left.
- **What a run in the real home sends to the model service, by reading the tried versions.** The script cannot see those requests.
  Kept out: instructions, rules, hooks and settings of the plugin by the sandbox, and a run is refused while such files exist and
  no trial has passed with them closed; skills, prompts, memory, extensions, Claude Code's settings, plugins and agents by
  switches; names and tools of the person's MCP servers and connectors by `--strict-mcp-config` and the connector switch, where
  the connectors were never tried with a real login. Still sent, and the
  owner agreed to it in two answers on 2026-12-25: the address and the identifier of his account, for which the tried Claude Code
  has no switch; the user name, where a path of the home is told; the shell, the model of the Mac, the processor, the graphics
  processor, the number of cores, the architecture, the version of macOS, the date, the time zone and the installation
  identifier. Anything else fails a trial. The agent starts in a new folder below `/private/var/tmp`, whose path names nobody, and
  the telemetry and error reports of Claude Code are switched off. **Beside the requests to the model**, both programs ask the
  service about the account with his login, for example how much of the plan is used; no trial shows those calls. Outputs and logs
  of the script hold the names of such facts and never their values. And what the test itself is about: the task, the titles and
  elements of the ProbeTarget windows.
- **How it ends:** the script gives the host 15 s, then it kills ProbeDriver and every ProbeTarget of the run, and the run has failed.
- **What it does not prove:** the prompts of the installed app with their texts and limits, a connection that is held or not
  answered, quitting, its own grants, and anything about the hand of a person.

`scripts/agent-test --self-test` and `ProbeDriver agent-host --self-check` try the rules without a screen, an app or a model.
A log of `scripts/agent-test` holds what the agent did and said and stays out of the repository.

## Limits of the human input detector

During a run, `ProbeDriver`'s event tap sees keys, modifier keys, mouse buttons, movement, drags and
scrolling. It does **not** see media keys (volume, brightness, playback) or trackpad gestures
(pinch, rotate, swipe between Spaces), so those do not abort a run. Before the run the system idle
clocks decide.

Any input from real hardware ends a run, and so do a locked screen and secure event input. The `autorepeat` and
`secureInput` cases of key-hold can therefore not be measured through `gui-run` and stay `untested`.
Of input without the harness tag, a log holds only whether the pointer moved (`pointerMoved`) or
something else happened (`humanInput`), never which key or button.
