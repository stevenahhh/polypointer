"""The cases of `scripts/check-gates --self-test`: every failing fixture of the reviews, and at least one
case per rule. Each states the exit status and the text or gate-file fact a correct checker produces.
usage: check-gates-cases.py CHECKER"""
import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import tempfile

START = 1000.0
IN_A = {"aFront": True, "aKey": True, "targetActive": True, "targetFrontmost": True}
KOREAN = {**IN_A, "koreanInputSource": True}
COVERED = {"otherAppFrontmost": True, "windowCovered": True}
PRECONDITIONS = {"launch": {"otherAppFrontmost": True}, "idleOpen": {"otherAppFrontmost": True},
                 "coveredDrag": COVERED, "sameSiteIframe": COVERED,
                 "crossOriginIframe": COVERED, "minimized": {"otherAppFrontmost": True, "windowMinimized": True},
                 "seize": {}, "korean": KOREAN, "koreanNegativeControl": KOREAN}
SETTINGS = {"same-app-focus": {"recipe": "r", "stallMs": 0},
            "same-app-focus-private": {"accelerators": True, "recipe": "r", "stallMs": 0},
            "key-hold": {"inject": "none", "keysPerSecond": 15, "recipe": "r"},
            "key-hold-private": {"accelerators": True, "inject": "none", "keysPerSecond": 15, "recipe": "r"},
            "browser-background": {"antiThrottling": True, "focusEmulation": True, "launchMethod": "m",
                                   "page": "drop-target"}}
OUTSIDER = {"kind": "otherProcessActivation", "pid": 77, "startedAt": 5.0, "ancestors": [1]}
AX_COVERED = ["driverInFront", "driverOverB", "isWindowOfThisRun", "mainIsB", "targetHasNoKeyWindow", "targetInactive"]



def displays(hz, text="displays"):
    return {"type": "note", "text": text, "detail": {"displays": [
        {"width": 1800, "height": 1169, "scale": 2, "hz": hz, "main": True}]}}


CONTROL = {"latencyMs": 3.5, "delivered": 1, "keyChanges": 0, "untaggedKeyEvents": 0, "tapSawGeneratedEvent": 1}
RECIPE = {"deliveries": 1, "restoredToA": 1, "orderChanged": 0, "noKeyMs": 40.0, "wrongWindowClicks": 0,
          "selectionChanged": 0, "firstResponderChanged": 0}
MISSED = dict(RECIPE, deliveries=0)
KEYS = {"keysInB": 0, "missing": 0, "duplicated": 0, "reordered": 0}
DRAG = {"frontmostChanges": 0, "trustedDrop": 1, "payloadIntact": 1,
        "keyWindowChanges": 0, "dragEnded": 1, "leftPlace": 0}
LAUNCH = {"frontmostChanges": 0, "pageLoaded": 1, "keyWindowChanges": 0, "windowsOverFront": 0, "closed": 1}
IDLE = dict(LAUNCH, openSeconds=5.1)
SEIZE = {"deviceCount": 2, "observedMovement": 5.0, "systemCursorMovement": 0.0, "refusedWhileHeld": 1,
         "releasedAfterSigkill": 1}
NOT_SEIZED = ("observedMovement", "systemCursorMovement", "refusedWhileHeld", "releasedAfterSigkill")


def build(gate, groups, number=1, settings=None, build_id="b" * 16, os_build="TEST", end="summary", planned=None,
          cut=None, processes=((50, "driver"), (51, "target")), preconditions=None, meta_gate=None):
    """The lines of one log. groups: (sub, count, metrics, extra); extra may set fail (indices), without
    (failed preconditions), seconds, sleep (seconds asleep during the trial or before the skip), variant, or any
    field of the end line. cut: (sub, seconds, extra) of a last trial that never ends. end: 'summary', None or
    the cause of an abort. extra may also set missed, the metrics of a fail line, and when: before or after the
    sleep, or late, behind the abort line (line: more fields of the fail line). then: the metrics of a further fail line after the sleep."""
    start = START * number
    lines = [{"type": "meta", "gate": meta_gate or gate, "number": number, "osBuild": os_build, "build": build_id,
              "settings": SETTINGS.get(gate, {}) if settings is None else settings, "startedAt": start, "planned": 1}]
    lines += [{"type": "process", "pid": pid, "role": role} for pid, role in processes]
    t, slept, index, valid, passes = start, 0, {}, 0, 0

    def clock():
        return {"t": round(t, 2), "awake": round(t - slept, 2), "asleep": 100 + slept}

    def begin(kind, sub, without, extra, **fields):
        index[sub] = index.get(sub, 0) + 1
        line = {"type": kind, "sub": sub, "index": index[sub], **clock(),
                "preconditions": {k: k not in without for k in (
                    PRECONDITIONS.get(sub, IN_A) if preconditions is None else preconditions)}, **fields}
        variant = extra.get("variant")
        if sub == "recipe" and variant is None:
            variant = "refusesFirstMouse" if index[sub] % 5 else "acceptsFirstMouse"
        lines.append(line if variant is None else {**line, "variant": variant})

    def missed(sub, extra, when):
        if "missed" in extra and extra.get("when", "before") == when:
            lines.append({"type": "fail", "sub": sub, "index": index[sub], **clock(), "metrics": extra["missed"],
                          **({"locked": True} if when == "after" and extra.get("locked") else {}),
                          **extra.get("line", {})})

    for sub, count, metrics, extra in groups:
        fields = {k: v for k, v in extra.items() if k not in ("fail", "without", "seconds", "sleep", "variant", "missed", "when",
                                                              "then", "line")}
        for i in range(count):
            t += 0.01
            if extra.get("without"):
                t, slept = t + extra.get("sleep", 0), slept + extra.get("sleep", 0)
                begin("skip", sub, extra["without"], extra, **{"interference": [], **fields})
                continue
            begin("start", sub, (), extra)
            t += extra.get("seconds", 0.01)
            missed(sub, extra, "before")
            t, slept = t + extra.get("sleep", 0) + 0.01 * ("missed" in extra), slept + extra.get("sleep", 0)
            missed(sub, extra, "after")
            if "then" in extra:
                t += 0.01
                missed(sub, {**extra, "missed": extra["then"], "when": "after"}, "after")
            t += 0.01 * ("missed" in extra)
            line = {"type": "end", "sub": sub, "index": index[sub], **clock(), "interference": [],
                    "pass": i not in extra.get("fail", ()), "metrics": dict(metrics), **fields}
            lines.append(line)
            valid += not (line["interference"] or extra.get("sleep") or extra.get("locked"))
            passes += line["pass"]
    if cut:
        t += 0.01
        extra = cut[2] if len(cut) > 2 else {}
        begin("start", cut[0], (), extra)
        t += cut[1]
        missed(cut[0], extra, "before")
        t, slept = t + extra.get("sleep", 0), slept + extra.get("sleep", 0)
    lines[0]["planned"] = max(1, valid) if planned is None else planned
    t += 0.01
    if end == "summary":
        lines.append({"type": "summary", **clock(), "trials": sum(index.values()), "passes": passes})
    elif end:
        lines.append({"type": "abort", **clock(), "cause": end})
        if cut:
            t += 0.01
            missed(cut[0], extra, "late")
    return lines


def control(*extra_groups, first=20, **options):
    return build("selftest", [("control", first, CONTROL, {}), *extra_groups], **options)


def focus(count=1000, variants=True, fail=(), passing=RECIPE, extra=(), gate="same-app-focus", **options):
    groups = [("recipe", count, RECIPE, {"fail": fail})]
    if variants:
        groups += [("variants", 20, passing, {"variant": "firstMouse"}),
                   ("variants", 20, MISSED, {"variant": "baseline", "fail": range(20)})]
    return build(gate, [*groups, *extra], **options)


def hold(autorepeat_fail=(), korean_fail=(), corruptions=1, gate="key-hold", **options):
    return build(gate, [
        ("roundTrip", 1000, dict(KEYS, holdMs=30.0), {}),
        ("korean", 200, {"identicalToControl": 1, "roundTripsDuringComposition": 0}, {"fail": korean_fail}),
        ("koreanNegativeControl", 1, {"corruptions": corruptions}, {"pass": False}),
        ("modifier", 100, KEYS, {}), ("clickDuringHold", 100, KEYS, {}), ("commandTab", 100, KEYS, {}),
        ("tapDisabled", 100, {"tapReenabled": 1, "aKeyAfter": 1, "unaccountedKeys": 0}, {}),
        ("autorepeat", 100 if autorepeat_fail else 0, KEYS, {"fail": autorepeat_fail})], **options)


def browser(launches=(("launch", 20, LAUNCH, {}),), idle=(("idleOpen", 20, IDLE, {}),),
            drags=(("coveredDrag", 100, DRAG, {}),), rest=(), **options):
    return build("browser-background", [*launches, *idle, *drags, *rest], **options)


def seize(metrics=None, cut=None, end="summary", **extra):
    groups = [] if metrics is None else [("seize", 1, metrics, extra)]
    return lambda number=1, **options: build("mouse-seize", groups, number=number, cut=cut, end=end, **options)


OTHER_APP = "other-app-first-mouse-click"
BEHIND = {"targetInactive": True, "driverInFront": True, "driverOverB": True}
CLICKED = {"deliveries": 1, "activations": 0, "passedWindows": 0, "frontLost": 0, "longestGapMs": 8.0}
BLURRED = {**CLICKED, "longestGapMs": 8.1}
COMMANDED = {"pressed": 1, "mainIsB": 1, "commandsInPressedWindow": 1, "commandsInOtherWindow": 0, "activations": 0,
             "passedWindows": 0, "frontLost": 0}

PRECONDITIONS.update(click=BEHIND, clickPlaces=BEHIND, commandMainB=BEHIND, repeatClick={**BEHIND, "bIsMain": True})


def other_app(count=200, extra=(), series="count", **options):
    return build(OTHER_APP, [("click", count, CLICKED, {}), *extra], settings={"series": series}, **options)


def every_sub(checker):
    """(gate, sub, rule, options for `build`) for every sub-verdict in the thresholds beside the checker."""
    with open(os.path.join(os.path.dirname(os.path.dirname(checker)), "Gates", "thresholds.json")) as f:
        gates = json.load(f)["gates"]
    for gate, spec in gates.items():
        spec = {**gates.get(spec.get("like"), {}), **spec}
        for sub, rule in spec["subs"].items():
            named = "trialsPerVariant" in rule or spec.get("causeSupport", {}).get("sub") == sub
            yield gate, sub, rule, {
                **({"meta_gate": spec["logsOf"]} if "logsOf" in spec else {}),
                "settings": {name: "x" if value is None else value for name, value in spec["settings"].items()},
                "preconditions": rule["preconditions"],
                "variant": {"variant": next(iter(rule.get("trialsPerVariant", ["x"])))} if named else {}}


def metric_values(rule):
    """Metrics that meet every limit of a sub-verdict, and for each limited metric a value that misses it."""
    good, bad = {}, []
    for name, declared in rule["metrics"].items():
        limits = [*declared.get("bounds", {}).values(), rule.get("passRequires", {}).get(name, {})]
        least = [limit["min"] for limit in limits if "min" in limit]
        least += [c["below"] for c in rule.get("untestedWhen", []) if c["metric"] == name]
        most = [limit["max"] for limit in limits if "max" in limit]
        good[name] = max([declared["range"][0], *least])
        if most or least:
            bad.append({name: max(most) + 1 if most else min(least) - 1})
    return good, bad


class Root:
    """A temporary directory with Gates/ and the checker to run on it."""

    def __init__(self, checker):
        self.checker, self.path = checker, tempfile.mkdtemp(prefix="check-gates-")
        os.makedirs(self.p("Gates", "logs"))

    def p(self, *parts):
        return os.path.join(self.path, *parts)

    def run(self, *args):
        return subprocess.run([self.checker, "--root", self.path, *args], capture_output=True, text=True)

    def log(self, lines, name=None):
        """Writes a log under the name its meta line gives it, over any log of that name."""
        name = name or f"{lines[0]['gate']}-{lines[0]['number']}.jsonl"
        with open(self.p("Gates", "logs", name), "w") as f:
            f.write("".join((line if isinstance(line, str) else json.dumps(line)) + "\n" for line in lines))
        return name

    def gate_path(self, gate):
        return self.p("Gates", gate + ".json")

    def update(self, gate, *logs, chosen=None, why=(), cause="explained"):
        for lines in logs:
            self.log(lines, f"{gate}-{lines[0]['number']}.jsonl" if lines[0]["gate"] == "ax-live" else None)
        args = ["--update", self.gate_path(gate)]
        if chosen:
            args += ["--chosen", chosen]
        for item in why:
            args += ["--why", *item]
        result = self.run(*args)
        if result.returncode == 0 and cause is not None:
            self.edit(gate, lambda g: g.update(cause=cause))
        return result

    def edit(self, gate, change):
        data = self.gate(gate)
        change(data)
        with open(self.gate_path(gate), "w") as f:
            json.dump(data, f)

    def gate(self, gate):
        with open(self.gate_path(gate)) as f:
            return json.load(f)

    def check(self, *gates):
        return self.run(*[self.gate_path(gate) for gate in gates])

    def record(self, gate, *logs, **options):
        result = self.update(gate, *logs, **options)
        return result if result.returncode else self.check(gate)


def verdict(gate, want, **subs):
    def fact(r):
        found = r.gate(gate)
        return found["verdict"] == want and all(found["subVerdicts"][s]["verdict"] == v for s, v in subs.items())
    return fact


def tally(gate, sub, want):
    return lambda r: r.gate(gate)["subVerdicts"][sub]["byReason"] == want


def both(*facts):
    return lambda r: all(fact(r) for fact in facts)


def all_cases(checker):
    """[(name, fixture, wanted exit, wanted text, wanted fact)]"""
    cases = []

    def add(name, fixture, want_exit=0, want_text=None, fact=None):
        cases.append((name, fixture, want_exit, want_text, fact))

    def case(name, want_exit=0, want_text=None, fact=None):
        return lambda fixture: add(name, fixture, want_exit, want_text, fact)

    def one(name, gate, lines, want_exit=0, want_text=None, fact=None):
        """One log, recorded and checked."""
        add(name, lambda r: r.record(gate, lines() if callable(lines) else lines), want_exit, want_text, fact)

    def go(name, gate, lines, want, **subs):
        one(name, gate, lines, 0, None, verdict(gate, want, **subs))

    def refused(name, want_text, *groups, change=None, **options):
        """A selftest log, optionally edited, that the checker must refuse."""
        def lines():
            built = control(*groups, **options)
            return change(built) or built if change else built
        one(name, "selftest", lines, 1, want_text)

    def line(position, **fields):
        return lambda lines: lines[position].update(fields)

    def before_last(*new):
        return lambda lines: [*lines[:-1], *new, lines[-1]]

    failure = ("control", 1, CONTROL, {"pass": False})

    # --- the gate file against its logs
    one("a consistent gate passes", "selftest", control(), 0, "ok", verdict("selftest", "go", control="go"))

    def edited(name, want_text, change, *groups):
        def fixture(r):
            r.update("selftest", control(*groups))
            r.edit("selftest", change)
            return r.check("selftest")
        add(name, fixture, 1, want_text)

    edited("pass count differs", "passes: gate file says 19, logs give 20", lambda g: g.update(passes=19))
    edited("sub-verdict pass count differs", "subVerdicts.control.passes",
           lambda g: g["subVerdicts"]["control"].update(passes=19))
    edited("wrong hash", "sha256", lambda g: g["logs"]["Gates/logs/selftest-1.jsonl"].update(sha256="0" * 64))
    edited("verdict raised by hand", 'verdict: gate file says "go"', lambda g: g.update(verdict="go"), failure)
    edited("no-go without a cause", "cause: empty", lambda g: g.update(cause=" "), failure)
    edited("a computed object replaced by a number", "metrics: gate file says 5", lambda g: g.update(metrics=5))
    edited("a computed number replaced by an object", "trials: gate file says {}", lambda g: g.update(trials={}))
    edited("a computed 0 replaced by false", "invalid: gate file says false",
           lambda g: g["subVerdicts"]["control"].update(invalid=False))
    edited("a computed field removed", "missing from the gate file", lambda g: g["subVerdicts"]["control"].pop("invalid"))
    edited("a field added", "not computed from the logs", lambda g: g["subVerdicts"].update(extra={}))
    edited("settings that no log has", "no log has the settings", lambda g: g.update(settings={"x": 1}))
    edited("unknown gate key", "extra ['thresholds']", lambda g: g.update(thresholds={}))
    edited("another gate's file", "does not match the file name", lambda g: g.update(gate="key-hold"))
    edited("a cause that is no text", "cause and notes must be strings", lambda g: g.update(cause=5))
    for logs in ([], {"x": 5}, {"x": {"why": ""}}, {"x": {"sha256": "0"}}):
        edited(f"logs that are {json.dumps(logs)}", "one object per log", lambda g, logs=logs: g.update(logs=logs))

    @case("duplicate key in a gate file", 1, "repeats a key")
    def _(r):
        r.update("selftest", control(failure))
        with open(r.gate_path("selftest")) as f:
            text = f.read()
        with open(r.gate_path("selftest"), "w") as f:
            f.write(text.replace('"verdict": "no-go", "cause"', '"verdict": "no-go", "verdict": "go", "cause"'))
        return r.check("selftest")

    add("no gate file is not a pass", lambda r: r.check(), 2, "NOTHING CHECKED")
    add("a named gate file that does not exist fails", lambda r: r.check("selftest"), 1, "is missing")
    add("a go needs no cause", lambda r: r.record("selftest", control(), cause=None), 0, "ok")
    add("--update says that a cause is needed", lambda r: r.update("selftest", control(failure), cause=None), 0,
        "to do: cause: empty")
    add("--why without --update", lambda r: r.run("--why", "x", "y"), 2, "belong to --update")
    add("--chosen without --update", lambda r: r.run("--chosen", "x"), 2, "belong to --update")

    @case("--update keeps cause and notes while the verdict is unchanged", 0, None,
          lambda r: (r.gate("selftest")["cause"], r.gate("selftest")["notes"]) == ("why", "seen twice"))
    def _(r):
        r.update("selftest", control())
        r.edit("selftest", lambda g: g.update(cause="why", notes="seen twice"))
        return r.update("selftest", cause=None)

    @case("an old cause does not survive a changed verdict", 1, "cause: empty")
    def _(r):
        r.update("selftest", control())
        return r.record("selftest", control(failure, number=2), cause=None)

    # --- what may excuse a trial
    held = {**IN_A, "aKey": False}
    refused("an undeclared precondition", "must be exactly", change=line(-3, preconditions={**IN_A, "aKeyAfter": True}))
    refused("a missing precondition", "must be exactly", change=lambda lines: lines[-3]["preconditions"].pop("aKey") and None)
    refused("a trial that starts although a precondition failed", "a trial starts when", change=line(-3, preconditions=held))
    refused("a trial skipped although its preconditions hold", "is skipped when", ("control", 1, CONTROL, {"without": ["aKey"]}),
            change=line(-2, preconditions=IN_A))
    refused("a skipped trial with an outcome", "a skip line has", ("control", 1, CONTROL, {"without": ["aKey"]}),
            change=line(-2, metrics=CONTROL))
    one("a state lost after a passing trial is a failure", "selftest", control(("control", 1, CONTROL, {"without": ["aKey"]})),
        0, None, both(verdict("selftest", "no-go"), tally("selftest", "control", {"lost:aKey": 1})))

    def setup_failures(count):
        return build("selftest", [("control", count, CONTROL, {"without": ["aKey"]}), ("control", 20, CONTROL, {})])
    one("a failed setup before the first trial is excused and tallied", "selftest", setup_failures(2), 0, None,
        both(verdict("selftest", "go"), tally("selftest", "control", {"setup:aKey": 2})))
    go("an invalid share above the limit cannot be go", "selftest", setup_failures(3), "untested")
    one("outside interference is not counted", "selftest", control(("control", 1, CONTROL, {
        "interference": [OUTSIDER], "pass": False})), 0, None, both(
            verdict("selftest", "go"), lambda r: r.gate("selftest")["trials"] == 20,
            tally("selftest", "control", {"interfered:otherProcessActivation": 1})))
    go("outside interference explains a lost state", "selftest",
       control(("control", 1, CONTROL, {"without": ["aKey"], "interference": [OUTSIDER]})), "go")
    for name, change in (("an exceeded maximum", {"keyChanges": 1}), ("a missed minimum", {"tapSawGeneratedEvent": 0})):
        go(f"interference cannot excuse {name}", "selftest", control(("control", 1, {**CONTROL, **change}, {
            "interference": [OUTSIDER], "pass": False})), "no-go")

    changed, moment = displays(60, "displays changed"), {"interference": [{"kind": "displaysChanged"}], "pass": False}

    def during(lines, *notes):
        return [*lines[:-2], *notes, *lines[-2:]]
    one("a trial during which the displays changed is not counted", "selftest", during(
        control(("control", 1, CONTROL, moment)), changed), 0, None, both(verdict("selftest", "go"),
            lambda r: r.gate("selftest")["trials"] == 20, tally("selftest", "control", {"interfered:displaysChanged": 1})))
    go("the same in a sub-verdict that declares no interference", "browser-background", during(browser(rest=[
        ("coveredDrag", 1, DRAG, moment)]), changed), "go")
    go("changed displays do not excuse an exceeded maximum", "selftest", during(control(
        ("control", 1, {**CONTROL, "keyChanges": 1}, moment)), changed), "no-go")
    go("changed displays explain a lost state", "selftest", during(control(("control", 1, CONTROL, {
        "without": ["aKey"], "interference": moment["interference"]})), changed), "go")
    one("changed displays without a note", "selftest", control(("control", 1, CONTROL, moment)), 1, "no note says")
    one("displays that changed before the trial", "selftest", (lambda lines: [*lines[:-3], changed, *lines[-3:]])(
        control(("control", 1, CONTROL, moment))), 1, "no note says")
    go("a run that ended because the displays changed", "selftest",
       before_last(changed)(control(end="displaysChanged")), "go")
    one("such an end without a note", "selftest", control(end="displaysChanged"), 1, "no note says")
    one("such an end during a trial", "selftest", before_last(changed)(
        control(end="displaysChanged", cut=("control", 0.01))), 1, "between two trials")
    one("the displays before and after a change are printed", "selftest", during((lambda lines: [
        lines[0], displays(120), *lines[1:]])(control(("control", 1, CONTROL, moment))), changed), 0, "120 Hz, main -> 1800 x 1169 points, scale 2, 60 Hz")

    def interference(name, want_text, item):
        refused(f"interference {name}", want_text, ("control", 1, CONTROL, {"interference": item, "pass": False}))
        refused(f"skipped, interference {name}", want_text, ("control", 1, CONTROL, {"interference": item, "without": ["aKey"]}))

    interference("by a harness process", "belongs to the harness", [{**OUTSIDER, "pid": 51}])
    interference("by a child of the harness", "belongs to the harness", [{**OUTSIDER, "ancestors": [50, 1]}])
    interference("by a process started during the run", "started during the run", [{**OUTSIDER, "startedAt": START + 0.05}])
    interference("with an undeclared cause", "is not declared", [{**OUTSIDER, "kind": "humanInput"}])
    interference("that is no list", "must be a list", {})
    interference("that is no object", "is not declared", [5])
    interference("without attribution", "needs exactly", [{"kind": "otherProcessActivation", "pid": 77}])
    for fields in ({"pid": 0}, {"pid": 1.5}, {"startedAt": "x"}, {"ancestors": []}, {"ancestors": 5},
                   {"ancestors": [1.5, 1]}, {"ancestors": [5]}):
        interference(f"with {json.dumps(fields)}", "must attribute", [{**OUTSIDER, **fields}])
    refused("a log that does not name its driver", "names the driver", processes=((51, "target"),))

    front_change = {"interference": [OUTSIDER], "pass": False}
    one("browser launch: a front change recorded as interference", "browser-background", browser(launches=[
        ("launch", 20, LAUNCH, {}), ("launch", 2, dict(LAUNCH, frontmostChanges=1), front_change)]),
        1, "is not declared for launch")
    one("covered drag: a front change recorded as interference", "browser-background", browser(drags=[
        ("coveredDrag", 100, DRAG, {}), ("coveredDrag", 11, dict(DRAG, frontmostChanges=1), front_change)]),
        1, "is not declared for coveredDrag")
    go("browser launch: a late front change is a failure", "browser-background", browser(launches=[
        ("launch", 20, LAUNCH, {}), ("launch", 1, LAUNCH, {"without": ["otherAppFrontmost"]})]), "no-go", launch="no-go")

    # --- trials that did not end, and trials that took too long
    outside = ("pointerMoved", "otherPointer", "humanInput", "screenLocked", "tapLost", "heartbeatLost", "signal", "runnerGone")
    inside = ("secureInput", "timeout", "driverDied", "driverStopped")
    for cause in outside:
        one(f"a short trial cut off by {cause} is excused, not counted, and visible", "selftest",
            control(cut=("control", 1), end=cause), 0, None, both(
                verdict("selftest", "go"), tally("selftest", "control", {f"cut:{cause}": 1}),
                lambda r, cause=cause: r.gate("selftest")["trials"] == 20
                and r.gate("selftest")["logs"]["Gates/logs/selftest-1.jsonl"]["ending"] == f"aborted: {cause}"
                and r.gate("selftest")["logs"]["Gates/logs/selftest-1.jsonl"]["unfinished"]
                == {"sub": "control", "index": 21, "seconds": 1.01, "judged": "cut"}))
        one(f"a long trial cut off by {cause} is a failure", "selftest", control(cut=("control", 11), end=cause), 0, None,
            both(verdict("selftest", "no-go"), tally("selftest", "control", {f"overlong:{cause}": 1})))
        go(f"{cause} between two trials is harmless", "selftest", control(end=cause), "go")
    for cause in inside:
        one(f"a trial cut off by {cause} is a failure", "selftest", control(cut=("control", 1), end=cause), 0, None,
            both(verdict("selftest", "no-go"), tally("selftest", "control", {f"unfinished:{cause}": 1})))
        go(f"{cause} between two trials", "selftest", control(end=cause), "go" if cause == "secureInput" else "untested")

        @case(f"{cause} before the first trial is harmless", 0, None, verdict("selftest", "go"))
        def _(r, cause=cause):
            return r.record("selftest", build("selftest", [("control", 1, CONTROL, {"without": ["aKey"]})], end=cause),
                            control(number=2))
    one("a trial that ended too late is a failure even when it claims a pass", "selftest",
        control(("control", 1, CONTROL, {"seconds": 11})), 0, None, both(
            verdict("selftest", "no-go"), tally("selftest", "control", {"overlong:ended": 1}),
            lambda r: (r.gate("selftest")["trials"], r.gate("selftest")["passes"]) == (21, 20)))
    go("a trial within its time is a measurement", "selftest", control(("control", 1, CONTROL, {"seconds": 9})), "go")
    go("interference does not excuse a trial that took too long", "selftest",
       control(("control", 1, CONTROL, {"seconds": 11, "interference": [OUTSIDER]})), "no-go")
    go("a state lost after a trial that was too long", "selftest", build("selftest", [
        ("control", 1, CONTROL, {"seconds": 11}), ("control", 1, CONTROL, {"without": ["aKey"]})]), "no-go")

    @case("a hang ended by a signal does not disappear behind a second batch", 0, None,
          verdict("browser-background", "no-go", launch="no-go"))
    def _(r):
        return r.record("browser-background", browser(launches=[("launch", 7, LAUNCH, {})], drags=[], end="signal",
                                                      cut=("launch", 900)), browser(number=2))

    @case("many cut trials exceed the invalid share", 0, None, verdict("selftest", "untested"))
    def _(r):
        return r.record("selftest", *[control(first=7, number=n, cut=("control", 1), end="humanInput") for n in (1, 2, 3)])

    # --- a Mac that slept or was locked
    broken = {**CONTROL, "keyChanges": 1}
    for name, state, extra in (("a sleep", "sleep", {"sleep": 600}), ("a screen lock", "screenLocked", {"locked": True})):
        one(f"{name} during a trial is excused, not counted, and visible", "selftest",
            control(("control", 1, CONTROL, extra)), 0, None, both(
                verdict("selftest", "go"), tally("selftest", "control", {f"cut:{state}": 1}),
                lambda r: (r.gate("selftest")["trials"], r.gate("selftest")["subVerdicts"]["control"]["invalid"]) == (20, 1)))
        one(f"a hang does not hide behind {name}", "selftest", control(("control", 1, CONTROL, {**extra, "seconds": 11})),
            0, None, both(verdict("selftest", "no-go"), tally("selftest", "control", {f"overlong:{state}": 1})))
        go(f"{name} in too many trials", "selftest", control(("control", 3, CONTROL, extra)), "untested")
        one(f"{name} explains a lost state", "selftest", control(("control", 1, CONTROL, {**extra, "without": ["aKey"]})),
            0, None, both(verdict("selftest", "go"), tally("selftest", "control", {f"explained:{state}": 1})))
        go(f"{name} does not fill a gap in the plan", "selftest", control(("control", 1, CONTROL, extra), planned=21), "untested")

        @case(f"mouse seize: {name} during the trial blocks go", 0, None, both(
            verdict("mouse-seize", "untested"), tally("mouse-seize", "seize", {f"unclear:{state}": 1})))
        def _(r, extra=extra):
            return r.record("mouse-seize", seize(SEIZE, **extra)(planned=1), seize(SEIZE)(number=2))
        failed = both(verdict("selftest", "no-go"), tally("selftest", "control", {f"failed:{state}": 1}),
                      lambda r: r.gate("selftest")["logs"]["Gates/logs/selftest-1.jsonl"]["failed"])
        one(f"a failure recorded before {name} counts", "selftest", control(
            ("control", 1, broken, {**extra, "pass": False, "missed": {"keyChanges": 1}})), 0, None, failed)
        one(f"a failure counts when nothing shows that {name} came first", "selftest", control(
            ("control", 1, broken, {**extra, "pass": False})), 0, None, failed)
        go(f"{name} excuses a trial that could not be measured", "selftest", control(("control", 1, {
            k: v for k, v in CONTROL.items() if k != "keyChanges"}, {
                **extra, "pass": False, "notMeasured": {"keyChanges": "x"}})), "go")
        go(f"{name} does not excuse a variant that ended without a pass", "same-app-focus", focus(
            extra=[("variants", 1, MISSED, {**extra, "variant": "baseline", "pass": False})]), "untested")
        go(f"mouse seize: {name} without movement stays untested", "mouse-seize", seize(
            dict(SEIZE, observedMovement=0), **extra, **{"pass": False})(planned=1), "untested")
        go(f"mouse seize: the cursor moved, and {name} during the trial", "mouse-seize", seize(
            dict(SEIZE, observedMovement=0, systemCursorMovement=9), **extra, **{"pass": False})(planned=1), "no-go")
    one("a failure recorded after a sleep is excused", "selftest", control(
        ("control", 1, broken, {"sleep": 600, "pass": False, "missed": {"keyChanges": 1}, "when": "after"})), 0, None,
        both(verdict("selftest", "go"), tally("selftest", "control", {"cut:sleep": 1})))

    # --- a failure that was known when the trial was cut off
    for cause in outside:
        for when, how in (("before", "before"), ("late", "known before, but written after")):
            one(f"a failure {how} {cause} counts", "selftest", control(
                cut=("control", 1, {"missed": {"keyChanges": 2}, "when": when}), end=cause), 0, None, both(
                    verdict("selftest", "no-go"), tally("selftest", "control", {f"failed:{cause}": 1}),
                    lambda r: "keyChanges.sum = 2 exceeds 0" in r.gate("selftest")["subVerdicts"]["control"]["reasons"],
                    lambda r: r.gate("selftest")["logs"]["Gates/logs/selftest-1.jsonl"]["unfinished"]["judged"] == "failed"))
    late = control(cut=("control", 1, {"missed": {"keyChanges": 1}, "when": "late"}), end="screenLocked")
    late[-1]["locked"] = True
    one("a failure known before a lock and written while locked counts", "selftest", late, 0, None, both(
        verdict("selftest", "no-go"), tally("selftest", "control", {"failed:screenLocked": 1})))
    go("a failure without a metric counts", "selftest", control(cut=("control", 1, {"missed": {}}), end="humanInput"), "no-go")
    expected = focus(cut=("variants", 1, {"variant": "baseline", "missed": MISSED, "when": "late"}), end="humanInput")
    go("a recorded failure in a losing variant fails the variants", "same-app-focus", expected, "no-go", variants="no-go")
    for cause in outside:
        go(f"a recorded failure in the passing variant, then {cause}", "same-app-focus", focus(cut=(
            "variants", 1, {"variant": "firstMouse", "missed": {"restoredToA": 0}}), end=cause), "no-go", variants="no-go")
    one("a variant that ended without a pass after the abort may have failed before it", "same-app-focus", [
        *expected[:-1], {**expected[-1], "atEnd": True}], 0, None, both(
            verdict("same-app-focus", "untested", variants="untested"),
            tally("same-app-focus", "variants", {"unclear:humanInput": 1})))
    stuck = {**RECIPE, "restoredToA": 0}  # A never got the focus back
    del stuck["noKeyMs"]
    unknown, twice = {"noKeyMs": "A never became key again"}, {**RECIPE, "restoredToA": 0, "deliveries": 2}
    first = {"variant": "firstMouse", "pass": False}
    for name, metrics, extra, more in (
            ("with a metric not measured", stuck, {"notMeasured": unknown}, {"notMeasured": unknown}),
            ("beside one reported late", twice, {"missed": {"restoredToA": 0}, "when": "after"}, {"late": {"restoredToA": 0}})):
        for cut in ({"sleep": 600}, {"locked": True}):
            go(f"the passing variant failed, {name}, {next(iter(cut))}", "same-app-focus", focus(
                extra=[("variants", 1, metrics, {**first, **extra, **cut})]), "untested", variants="untested")
        go(f"the passing variant failed, {name}, key of the owner", "same-app-focus", focus(cut=("variants", 1, {
            "variant": "firstMouse", "missed": metrics, "when": "late", "line": {"atEnd": True, **more}}), end="humanInput"),
           "untested", variants="untested")
    one("mouse seize: a failure before other input", "mouse-seize", seize(cut=(
        "seize", 3, {"missed": {"releasedAfterSigkill": 0}}), end="humanInput")(), 0, None, both(
            verdict("mouse-seize", "no-go"), tally("mouse-seize", "seize", {"failed:humanInput": 1})))
    one("a failure in a trial that ended is counted once", "selftest", control(
        ("control", 1, broken, {"pass": False, "missed": {"keyChanges": 1}})), 0, None, both(
            verdict("selftest", "no-go"), tally("selftest", "control", {"failed:ended": 1}),
            lambda r: r.gate("selftest")["metrics"]["control"]["keyChanges"]["sum"] == 1))
    # --- a recorded failure counts, whatever else the lines of the trial say
    came_back = {"pass": False, "interference": [OUTSIDER]}
    for name, missed in (("A came back", {"restoredToA": 0}), ("it has no metric", {})):
        one(f"interference does not hide a recorded failure: {name}", "same-app-focus", focus(
            extra=[("recipe", 1, RECIPE, {**came_back, "missed": missed})]), 0, None, both(
                verdict("same-app-focus", "no-go", recipe="no-go"),
                lambda r: r.gate("same-app-focus")["logs"]["Gates/logs/same-app-focus-1.jsonl"]["failed"]))
    one("the end of a trial does not overwrite the metric that failed", "selftest", control(
        ("control", 1, CONTROL, {"pass": False, "missed": {"keyChanges": 3}})), 0, None,
        lambda r: r.gate("selftest")["metrics"]["control"]["keyChanges"]["sum"] == 3)
    both_missed = {**LAUNCH, "frontmostChanges": 1, "pageLoaded": 0}
    one("a bound that failed after a sleep does not hide one that failed before", "browser-background", browser(launches=[
        ("launch", 20, LAUNCH, {}), ("launch", 1, both_missed, {
            "sleep": 600, "pass": False, "missed": {"pageLoaded": 0}, "when": "after"})]), 0, None, both(
                verdict("browser-background", "no-go", launch="no-go"), tally("browser-background", "launch", {"failed:sleep": 1})))
    go("both bounds failed after the sleep", "browser-background", browser(launches=[
        ("launch", 20, LAUNCH, {}), ("launch", 1, both_missed, {"sleep": 600, "pass": False, "missed": {"pageLoaded": 0},
                                                                "when": "after", "then": {"frontmostChanges": 1}})]), "go")

    def behind(late, metrics=both_missed, **trial):
        """A launch cut off by the owner whose end came after the abort. late: what fail had reported after it."""
        lines = browser(cut=("launch", 1, trial), end="humanInput")
        start = next(x for x in reversed(lines) if x["type"] == "start")
        return [*lines, {"type": "fail", "sub": "launch", "index": start["index"], "metrics": metrics, "late": late, "atEnd": True,
                         **{k: lines[-1][k] + (k == "t") for k in ("t", "awake", "asleep")}}]
    for name, late, want in (("one of two", {"pageLoaded": 0}, "no-go"), ("both", {"pageLoaded": 0, "frontmostChanges": 1}, "go"),
                             ("none by name", {}, "no-go"), ("one that had not failed", {"frontmostChanges": 0}, "no-go")):
        go(f"a trial that ended after the abort, reported after it: {name}", "browser-background", behind(late), want)
    go("a failure without a metric that was reported after the abort", "browser-background", behind({}, LAUNCH), "go")
    one("a late failure that names an undeclared metric", "browser-background", behind({"made_up": 1}), 1, "is not declared")
    refused("a fail line before the abort that calls itself late", "a fail line has", ("control", 1, broken, {
        "missed": {"keyChanges": 1}, "pass": False}), change=line(-3, late={}))
    for name, fields in (("late without atEnd", {"late": {}}), ("atEnd that is not true", {"atEnd": False})):
        one(f"a fail line behind the abort, {name}", "browser-background", [
            *behind({})[:-1], {**{k: v for k, v in behind({})[-1].items() if k not in ("late", "atEnd")}, **fields}], 1, "'atEnd' is true")

    # --- a trial that holds many rounds, written by another gate than the one it counts for
    AX_COMMON = {"actions": 0, "late": 0, "activations": 0, "keyChanges": 0, "frontChanged": 0, "keyChanged": 0,
                 "mainChanged": 0, "pointerMoved": 0}

    def rounds(gate, case, sub, own, count=1, extra=None, size=50, right=None, meta_gate="ax-live"):
        metrics = {**AX_COMMON, "rounds": size, "right": size if right is None else right, "done": size, **own}
        return lambda: build(gate, [(sub, count, metrics, {"variant": "batch 1", **(extra or {})})], settings={"case": case},
                             meta_gate=meta_gate, preconditions=AX_COVERED)

    def counts(gate, sub, trials, passes):
        return lambda r: (r.gate(gate)["subVerdicts"][sub]["trials"], r.gate(gate)["subVerdicts"][sub]["passes"]) == (trials, passes)

    TEXT = {"wrongText": 0, "keysInTarget": 0}
    AX_ROUNDS = {**AX_COMMON, "lost": 0, "doubled": 0}
    one("ten trials of 50 rounds are 500 trials, and a go", "ax-live-press-500",
        rounds("ax-live-press-500", "press", "press", {"lost": 0, "doubled": 0}, count=10), 0, "ok",
        both(verdict("ax-live-press-500", "go", press="go"), counts("ax-live-press-500", "press", 500, 500)))
    one("a trial with 49 right rounds of 50 is 49 of 50, and a no-go", "ax-live-text",
        rounds("ax-live-text", "text", "text", {"wrongText": 1, "keysInTarget": 0}, right=49,
               extra={"fail": [0], "missed": {"rounds": 50, "right": 49, "wrongText": 1}}), 0, "ok",
        both(verdict("ax-live-text", "no-go", text="no-go"), counts("ax-live-text", "text", 50, 49)))
    one("20 rounds that were all right are untested, below the 50 that a go needs", "ax-live-replaced",
        rounds("ax-live-replaced", "replaced", "replaced", {"pressedOnReplaced": 0, "notStale": 0}, size=20), 0, "ok",
        both(verdict("ax-live-replaced", "untested", replaced="untested"), counts("ax-live-replaced", "replaced", 20, 20)))

    @case("a log that another gate wrote is refused", 1, "does not match the gate")
    def _(r):
        r.log(rounds("ax-live-text", "text", "text", TEXT, meta_gate="ax-live-press-500")(), "ax-live-text-1.jsonl")
        return r.update("ax-live-text")

    one("a trial that says it failed, with every round right and no record of it, is no go", "ax-live-press-500",
        rounds("ax-live-press-500", "press", "press", {"lost": 0, "doubled": 0}, count=2, extra={"pass": False}), 0, "ok",
        both(verdict("ax-live-press-500", "no-go", press="no-go"), counts("ax-live-press-500", "press", 100, 0)))
    one("more right rounds than rounds in one trial do not make up for wrong ones in another", "ax-live-press-500",
        lambda: build("ax-live-press-500", [
            ("press", 1, {**AX_ROUNDS, "rounds": 50, "right": 40, "done": 40}, {"variant": "batch 1", "pass": False}),
            ("press", 1, {**AX_ROUNDS, "rounds": 50, "right": 60, "done": 60}, {"variant": "batch 2"})],
            settings={"case": "press"}, meta_gate="ax-live", preconditions=AX_COVERED), 0, "ok",
        both(verdict("ax-live-press-500", "no-go", press="no-go"), counts("ax-live-press-500", "press", 100, 50)))
    one("a trial that failed by a bound with every round right is a no-go", "ax-live-press-500",
        rounds("ax-live-press-500", "press", "press", {"lost": 0, "doubled": 0, "late": 1}, extra={"pass": False}), 0, "ok",
        verdict("ax-live-press-500", "no-go", press="no-go"))
    one("a variant of a sub with a pattern has to match it", "ax-live-text",
        rounds("ax-live-text", "text", "text", TEXT, extra={"variant": "batch x"}), 1, "must match")
    go("a variant that matches the pattern is accepted", "ax-live-text",
       rounds("ax-live-text", "text", "text", TEXT, count=2, size=20, extra={"variant": "batch 12"}), "untested", text="untested")

    for gate, sub, rule, options in every_sub(checker):
        good, bad = metric_values(rule)
        variant = options.pop("variant")

        @case(f"every way in which a failure can be recorded counts: {gate} {sub}", 0, None, lambda r, gate=gate, sub=sub: all(
            entry["failed"] and entry["trials"] == 1 for entry in r.gate(gate)["logs"].values())
            and {name.split(":")[0] for name in r.gate(gate)["subVerdicts"][sub]["byReason"]} == {"failed"}
            and r.gate(gate)["subVerdicts"][sub]["verdict"] == "no-go")
        def _(r, gate=gate, sub=sub, rule=rule, options=options, good=good, bad=bad, variant=variant):
            logs, two = [], {name: value for one in bad for name, value in one.items()}

            def add_log(*groups, **more):
                logs.append(build(gate, list(groups), number=len(logs) + 1, planned=1, **options, **more))
            for interference in ([], [OUTSIDER]) if rule.get("interference") else ([],):
                for cut in ({}, {"sleep": 600}, {"locked": True}, {"seconds": rule["maxTrialSeconds"] + 1}):
                    for missed in (*bad, two, {}):
                        for final in ({}, two):
                            add_log((sub, 1, {**good, **final}, {
                                **cut, **variant, "pass": False, "interference": interference, "missed": missed}))
            for cause in (*outside, *inside):
                for missed in (*bad, {}):
                    for when in ("before", "late"):
                        add_log(end=cause, cut=(sub, 1, {**variant, "missed": missed, "when": when}))
                add_log(end=cause, cut=(sub, 1, {**variant, "missed": {}, "sleep": 600}))
            return r.update(gate, *logs)

        @case(f"a failure first shown at the end is not excused: {gate} {sub}", 0, None, lambda r, gate=gate, sub=sub: (
            sum(r.gate(gate)["subVerdicts"][sub]["byReason"].values()) == len(r.gate(gate)["logs"])
            and {name.split(":")[0] for name in r.gate(gate)["subVerdicts"][sub]["byReason"]} <= {"failed", "unclear"}
            and r.gate(gate)["subVerdicts"][sub]["verdict"] != "go" and r.gate(gate)["verdict"] != "go"))
        def _(r, gate=gate, sub=sub, options=options, good=good, variant=variant):
            ends = [([(sub, 1, good, {**cut, **variant, "pass": False})], {}) for cut in ({"sleep": 600}, {"locked": True})]
            ends += [([], {"end": cause, "cut": (sub, 1, {**variant, "missed": good, "when": "late", "line": {"atEnd": True}})})
                     for cause in outside]
            return r.update(gate, *[build(gate, groups, number=n, planned=1, **options, **more)
                                    for n, (groups, more) in enumerate(ends, 1)])

        limited = [one for one in bad for name in one if name in rule.get("passRequires", {})
                   or {"min", "sum", "max"} & set(rule["metrics"][name].get("bounds", {}))]
        may_fail = rule["minPassRate"] == 0
        # Every single missed limit, shown by end, by trial.fail or by both, and beside another one reported late.
        shown = [(good | one, {}, None) for one in limited]
        shown += [({name: good[name] for name in good if name in one} | one, {
            "notMeasured": {name: "x" for name in good if name not in one}}, None) for one in limited]
        reported = [(good | final, {"missed": one}, None) for one in limited for final in ({}, one)]
        hidden = [(good | one | other, {}, other) for one in limited for other in limited if one != other]

        def fact(r, gate=gate, sub=sub, clean=len(shown), may_fail=may_fail, weighed="weigh" in rule):
            entry, logs = r.gate(gate)["subVerdicts"][sub], list(r.gate(gate)["logs"].values())
            states = {name.split(":")[0] for name in entry["byReason"]}
            # A weighed sub-verdict counts rounds, not trials, so its trials cannot be added up from the reasons.
            return (weighed or sum(entry["byReason"].values()) + clean == entry["trials"] + entry["invalid"]) \
                and states <= {"failed", "unfinished", *(["unclear"] if may_fail else [])} \
                and sum(log["passes"] for log in logs) == 0 and (may_fail or all(log["failed"] for log in logs))

        def cuts(r, gate=gate, sub=sub, options=options, variant=variant, shown=shown, reported=reported, hidden=hidden):
            logs = []

            def add_log(groups, **more):
                logs.append(build(gate, groups, number=len(logs) + 1, planned=1, **options, **more))
            for cut in ({}, {"sleep": 1}, {"locked": True}):
                add_log([(sub, 1, metrics, {**cut, **variant, **extra, "pass": False, **(
                    {"missed": late, "when": "after"} if late else {})})
                    for metrics, extra, late in [*shown, *reported, *(hidden if cut else [])]])
            for cause in (*outside, *inside):
                for metrics, extra, late in [*shown, *hidden]:
                    add_log([], end=cause, cut=(sub, 1, {**variant, "missed": metrics, "when": "late", "line": {
                        "atEnd": True, **extra, **({"late": late} if late else {})}}))
                for _, extra, _ in reported:
                    add_log([], end=cause, cut=(sub, 1, {**variant, **extra}))
            return r.update(gate, *logs)
        if limited:  # without a limit for a single trial there is nothing to miss
            add(f"no cut improves a trial that missed one limit: {gate} {sub}", cuts, 0, None, fact)

        one(f"a recorded failure cannot end as a pass: {gate} {sub}", gate, build(
            gate, [(sub, 1, good, {**variant, "missed": {}})], **options), 1, "contradicts the fail line")

    known = {"missed": {"keyChanges": 1}}
    refused("a pass after a recorded failure", "contradicts the fail line", ("control", 1, CONTROL, known))
    refused("a fail line with an undeclared metric", "is not declared", ("control", 1, CONTROL, {"missed": {"made_up": 1}}))
    refused("a fail line of another trial", "has not started", ("control", 1, broken, {**known, "pass": False}),
            change=line(-3, index=3))
    refused("a fail line with an extra field", "a fail line has", ("control", 1, broken, {**known, "pass": False}),
            change=line(-3, extra=1))
    refused("a fail line after an abort between two trials", "nothing may follow", end="humanInput", change=lambda lines: [
        *lines, {**lines[-2], "type": "fail", "t": lines[-1]["t"] + 1}])
    refused("an end line after the abort", "nothing may follow", cut=("control", 1), end="humanInput", change=lambda lines: [
        *lines, {**lines[-3], "index": 21, "t": lines[-1]["t"] + 1}])

    # --- keys that the thing under test replays look like the owner's when they lose their tag
    for gate, base, private in (("key-hold", "same-app-focus", {}), ("key-hold-private", "same-app-focus-private", {
            "variants": False})):
        for name, options, want, seen in (
                ("during a trial", {"cut": ("roundTrip", 1), "end": "humanInput"}, "untested", {"unclear:humanInput": 1}),
                ("between two trials", {"end": "humanInput"}, "untested", {}),
                ("during a trial, by the pointer,", {"cut": ("roundTrip", 1), "end": "pointerMoved"}, "go",
                 {"cut:pointerMoved": 1})):
            @case(f"{gate}: input {name} {'blocks' if want != 'go' else 'does not block'} go", 0, None, both(
                verdict(gate, want), tally(gate, "roundTrip", seen)))
            def _(r, gate=gate, base=base, private=private, options=options):
                r.record(base, focus(gate=base, **private))
                return r.record(gate, hold(gate=gate, **options), hold(gate=gate, number=2))

        @case(f"{gate}: input before the first trial is harmless", 0, None, verdict(gate, "go"))
        def _(r, gate=gate, base=base, private=private):
            r.record(base, focus(gate=base, **private))
            return r.record(gate, build(gate, [], end="humanInput"), hold(gate=gate, number=2))
    go("a sleep explains only the state right after it", "selftest", control(
        ("control", 1, CONTROL, {"without": ["aKey"], "sleep": 3600}), ("control", 1, CONTROL, {"without": ["aKey"]})), "no-go")
    go("a pause too short for a sleep excuses nothing", "selftest",
       control(("control", 1, broken, {"sleep": 0.4, "pass": False})), "no-go")
    one("a trial with a pause too short for a sleep is a measurement", "selftest",
        control(("control", 1, CONTROL, {"sleep": 0.4})), 0, None, both(
            tally("selftest", "control", {}), lambda r: r.gate("selftest")["trials"] == 21))
    for cause, state, want in (("heartbeatLost", "cut", "go"), ("driverDied", "unfinished", "no-go")):
        one(f"{cause} after a sleep", "selftest", control(cut=("control", 1, {"sleep": 3600}), end=cause), 0, None,
            both(verdict("selftest", want), tally("selftest", "control", {f"{state}:{cause}": 1})))

    def clock_set(lines):
        for x in lines[7:]:
            x["t"] += 3600
    one("a wall clock that was set forward during a trial", "selftest", lambda: clock_set(lines := control()) or lines, 0, None,
        both(verdict("selftest", "go"), lambda r: r.gate("selftest")["subVerdicts"]["control"]["longestSeconds"] == 0.01))
    one("the longest trial is shown", "selftest", control(("control", 1, CONTROL, {"seconds": 9})), 0, None,
        lambda r: r.gate("selftest")["subVerdicts"]["control"]["longestSeconds"] == 9)
    for change in ({"awake": 1}, {"asleep": 1}, {"awake": "x"}, {"asleep": None}):
        refused(f"clock with {json.dumps(change)}", "must be numbers that never decrease", change=line(-2, **change))
    refused("a lock that is not true", "'locked' is true or left out", change=line(-2, locked=False))
    refused("a lock on a start line", "a start line has", change=line(-3, locked=True))

    moved = both(verdict("mouse-seize", "no-go", seize="no-go"), tally("mouse-seize", "seize", {"unfinished:pointerMoved": 1}))
    one("mouse seize: the cursor moved during the trial", "mouse-seize", seize(cut=("seize", 3), end="pointerMoved")(),
        0, None, moved)

    @case("mouse seize: a good second run does not erase the cursor movement", 0, None,
          both(moved, lambda r: r.gate("mouse-seize")["trials"] == 2))
    def _(r):
        return r.record("mouse-seize", seize(cut=("seize", 3), end="pointerMoved")(), seize(SEIZE)(number=2))

    @case("mouse seize: a trial cut off by other input blocks go", 0, None, both(
        verdict("mouse-seize", "untested"), tally("mouse-seize", "seize", {"unclear:humanInput": 1}),
        lambda r: "caused that itself" in r.gate("mouse-seize")["subVerdicts"]["seize"]["reasons"][0]))
    def _(r):
        return r.record("mouse-seize", seize(cut=("seize", 3), end="humanInput")(), seize(SEIZE)(number=2))

    @case("mouse seize: a trial cut off by another mouse is repeated", 0, None, both(
        verdict("mouse-seize", "go"), tally("mouse-seize", "seize", {"cut:otherPointer": 1})))
    def _(r):
        return r.record("mouse-seize", seize(cut=("seize", 3), end="otherPointer")(), seize(SEIZE)(number=2))

    @case("mouse seize: a second touch needs another clean run", 0, None, both(
        verdict("mouse-seize", "untested"), tally("mouse-seize", "seize", {"cut:otherPointer": 2})))
    def _(r):
        return r.record("mouse-seize", *(seize(cut=("seize", 3), end="otherPointer")(number=n) for n in (1, 2)),
                        seize(SEIZE)(number=3))

    one("mouse seize: another mouse excuses no failure on record", "mouse-seize", seize(cut=(
        "seize", 3, {"missed": {"systemCursorMovement": 5}}), end="otherPointer")(), 0, None, verdict("mouse-seize", "no-go"))
    one("mouse seize: another mouse alone proves nothing", "mouse-seize", seize(cut=("seize", 3), end="otherPointer")(),
        0, None, verdict("mouse-seize", "untested"))

    @case("mouse seize: an abort before the trial is harmless", 0, None, verdict("mouse-seize", "go"))
    def _(r):
        return r.record("mouse-seize", seize(end="pointerMoved")(), seize(SEIZE)(number=2))

    # --- the structure of a log
    refused("malformed line", "not valid JSON", change=lambda lines: [*lines, "{oops"])
    refused("duplicate key in a log line", "repeats a key",
            change=lambda lines: [*lines[:-2], json.dumps(lines[-2])[:-1] + ', "pass": true}', lines[-1]])
    refused("NaN metric", "NaN is not allowed",
            change=lambda lines: [*lines[:-2], json.dumps(lines[-2]).replace("3.5", "NaN"), lines[-1]])
    refused("a line that is not an object", "JSON object with a type", change=before_last([]))
    refused("a line without a type", "JSON object with a type", change=before_last({"t": 5}))
    refused("unknown line type", "unknown line type", change=before_last({"type": "trial"}))
    refused("a second meta line", "unknown line type", change=lambda lines: before_last(lines[0])(lines))

    for value in (True, False):
        refused(f"an attended run, {value}", "proves nothing for a gate", change=line(0, attended=value))
        one(f"an attended mouse seizure, {value}", "mouse-seize", lambda value=value: [
            {**x, "attended": value} if x["type"] == "meta" else x for x in seize(SEIZE)()], 1, "proves nothing for a gate")
    said = {"type": "announced", "kind": "keyDown", "t": 5}
    refused("an announced event between two trials", "which no gate may do", change=before_last(said))
    refused("an announced event during a trial", "which no gate may do", change=lambda lines: [*lines[:-2], said, *lines[-2:]])
    refused("an announced event behind the closing line", "which no gate may do", change=lambda lines: [*lines, said])

    @case("a log that starts with a note", 1, "must be the meta line")
    def _(r):
        r.log([{"type": "note", "text": "x"}, *control()], "selftest-1.jsonl")
        return r.update("selftest")

    refused("repeated trial lines", "must increase", change=lambda lines: [*lines[:-1], *lines[3:]])
    refused("a missing trial", "index is 6, expected 5", change=lambda lines: [*lines[:11], *lines[13:]])
    refused("a trial without its end", "has not ended", change=lambda lines: lines.pop(4) and None)
    refused("a summary while a trial runs", "has not ended", change=lambda lines: lines.pop(-2) and None)
    refused("an end without a start", "has not started", change=lambda lines: lines.pop(-3) and None)
    refused("the end of another trial", "has not started", change=line(-2, index=19))
    refused("the end of another sub-verdict", "has not started", change=line(-2, sub="other"))
    refused("times that do not increase", "must increase", change=line(7, t=START + 0.01))
    refused("a time that is no number", "must increase", change=line(-2, t="x"))
    refused("a summary that contradicts the passes", "summary says 19/20", change=line(-1, passes=19))
    refused("a summary that contradicts the trials", "summary says 20/19", change=line(-1, trials=19))
    refused("a note after the summary", "nothing may follow", change=lambda lines: [*lines, {"type": "note", "text": "x"}])
    refused("a note with extra fields", "a note has only", change=before_last({"type": "note", "text": "x", "failed": 3}))
    refused("an empty note", "a note has only", change=before_last({"type": "note", "text": ""}))
    refused("unknown abort cause", "an abort needs a cause", end="failed")
    refused("a log without a closing line", "has no closing line", end=None)
    for position, kind in ((0, "meta"), (2, "process"), (-3, "start"), (-2, "end"), (-1, "summary")):
        refused(f"a {kind} line with an extra field", f"a {kind} line has", change=line(position, extra=1))
        refused(f"a {kind} line that lacks a field", f"a {kind} line has", change=lambda lines, position=position: lines[
            position].pop({0: "planned", 2: "role", -3: "index", -2: "pass", -1: "passes"}[position]) and None)
    refused("an abort line with an extra field", "a abort line has", change=line(-1, extra=1), end="signal")
    one("the displays of each log are printed", "selftest", before_last(displays(120))(control()), 0,
        "displays: 1800 x 1169 points, scale 2, 120 Hz, main: 1 log (1), 1 counted")
    one("a log without its displays", "selftest", control(), 0, "displays: not recorded: 1 log (1), 1 counted")
    for detail in ({}, {"displays": 5}, {"displays": [{"width": "x"}]}):
        one(f"unreadable displays change no verdict: {json.dumps(detail)}", "selftest", before_last(
            {"type": "note", "text": "displays", "detail": detail})(control()), 0, "displays: unreadable",
            verdict("selftest", "go"))
    one("notes are counted", "selftest", before_last({"type": "note", "text": "x", "detail": {}})(control()), 0, None,
        lambda r: r.gate("selftest")["logs"]["Gates/logs/selftest-1.jsonl"]["notes"] == 1)
    for change in ({"osBuild": " "}, {"build": 5}, {"settings": []}, {"startedAt": "x"}, {"planned": 0}, {"planned": "20"}):
        refused(f"meta with {json.dumps(change)}", "meta field types are wrong", change=line(0, **change))
    refused("build that is not a hash", "16 hex digits", build_id="unknown")
    refused("undeclared setting", "settings must be exactly", settings={"trials": 20})
    one("a setting that is no plain value", "same-app-focus", focus(settings={"recipe": ["r"], "stallMs": 0}), 1, "plain values")
    for change in ({"pid": 0}, {"pid": "51"}, {"role": "other"}):
        refused(f"process with {json.dumps(change)}", "a process line needs", change=line(2, **change))
    for change in ({"sub": "nope"}, {"sub": ["control"]}):
        refused(f"start with {json.dumps(change)}", "is not in the thresholds", change=line(-3, **change))
    refused("an index that is no integer", "index is 20.0", change=line(-3, index=20.0))
    for value in (list(IN_A), {**IN_A, "aKey": 1}):
        refused(f"preconditions {json.dumps(value)[:40]}", "must be exactly", change=line(-3, preconditions=value))
    for change in ({"pass": 1}, {"metrics": []}, {"notMeasured": []}):
        refused(f"end with {json.dumps(change)}", "trial field types are wrong", change=line(-2, **change))
    refused("variant where none is declared", "declares no variants", change=line(-3, variant="x"))

    # --- metrics
    lacking = {k: v for k, v in CONTROL.items() if k != "keyChanges"}
    for name, want_text, metrics, extra in (
            ("a trial that lacks a required metric", "lacks required metric keyChanges", lacking, {}),
            ("an undeclared metric", "is not declared", {**CONTROL, "made_up": 1}, {}),
            ("a metric that is no number", "must be a finite number", {**CONTROL, "keyChanges": "0"}, {}),
            ("a negative count", "outside its declared range", {**CONTROL, "keyChanges": -1}, {"pass": False}),
            ("a value above its range", "outside its declared range", {**CONTROL, "delivered": 2}, {}),
            ("a fractional count", "must be an integer", {**CONTROL, "keyChanges": 0.5}, {"pass": False}),
            ("a pass that contradicts a maximum", "contradicts the metrics: keyChanges = 1", {**CONTROL, "keyChanges": 1}, {}),
            ("a pass that contradicts a minimum", "tapSawGeneratedEvent = 0", {**CONTROL, "tapSawGeneratedEvent": 0}, {}),
            ("a pass with a required metric not measured", "keyChanges not measured", lacking, {"notMeasured": {"keyChanges": "x"}}),
            ("not measured without a reason", "and a reason", lacking, {"notMeasured": {"keyChanges": ""}, "pass": False}),
            ("not measured but undeclared", "a declared, unmeasured metric", CONTROL, {"notMeasured": {"made_up": "x"}}),
            ("measured and not measured", "a declared, unmeasured metric", CONTROL, {"notMeasured": {"keyChanges": "x"}})):
        refused(name, want_text, ("control", 1, metrics, extra))

    # --- how a run ends
    one("a run that stopped short of its plan", "selftest", control(planned=25), 0, None, both(
        verdict("selftest", "untested"), lambda r: r.gate("selftest")["logs"]["Gates/logs/selftest-1.jsonl"]["ending"]
        == "stopped after 20 of 25 planned valid trials"))
    go("failed setups do not fill a gap in the plan", "selftest", build("selftest", [
        ("control", 2, CONTROL, {"without": ["aKey"]}), ("control", 20, CONTROL, {})], planned=22), "untested")
    go("trials with interference do not fill a gap in the plan", "selftest",
       control(("control", 1, CONTROL, {"interference": [OUTSIDER]}), planned=21), "untested")

    @case("a short run stays suspect after a full one", 0, None, verdict("selftest", "untested"))
    def _(r):
        return r.record("selftest", control(planned=25), control(number=2))

    # --- no log left out, replaced or lost
    @case("two batches are summed", 0, None, lambda r: r.gate("selftest")["trials"] == 40)
    def _(r):
        return r.record("selftest", control(), control(number=2))

    def after_two(name, want_text, change, act="check"):
        """Two recorded batches, the second one failed; then something happens to the logs."""
        def fixture(r):
            r.update("selftest", control(), control(failure, number=2))
            change(r)
            return r.check("selftest") if act == "check" else r.update("selftest")
        add(f"{name} ({act})", fixture, 1, want_text)

    second = "selftest-2.jsonl"
    for act, gone, other in (("check", "selftest-2.jsonl: in the gate file but not", "sha256"),
                             ("update", "is listed in the gate file but is gone", "has changed since it was listed")):
        after_two("a failed batch deleted", gone, lambda r: os.remove(r.p("Gates", "logs", second)), act)
        after_two("a failed batch replaced by a good one", other, lambda r: r.log(control(number=2)), act)
        after_two("a failed batch overwritten in the middle", "are missing: numbers [2]", lambda r: (
            r.log(control(number=3)), os.remove(r.p("Gates", "logs", second))), act)
    after_two("a later batch that failed", "selftest-3.jsonl: missing from the gate file",
              lambda r: r.log(control(failure, number=3)))

    @case("--update finds the later batch by itself", 0, None, verdict("selftest", "no-go"))
    def _(r):
        r.update("selftest", control())
        return r.record("selftest", control(failure, number=2))

    @case("a batch that never got a number", 1, "are missing: numbers [1, 2]")
    def _(r):
        return r.record("selftest", control(number=3))

    @case("a renamed or copied log", 1, "was it renamed or copied?")
    def _(r):
        r.log(control(), second)
        return r.record("selftest", control())

    one("a log of another gate under this name", "selftest", lambda: [{**control()[0], "gate": "key-hold"}, *control()[1:]],
        1, "there is no log of selftest")

    @case("a log that names another gate", 1, "was it renamed or copied?")
    def _(r):
        r.log([{**control()[0], "gate": "key-hold"}, *control()[1:]], "selftest-1.jsonl")
        return r.update("selftest")

    @case("overlapping runs", 1, "only one run exists at a time")
    def _(r):
        return r.record("selftest", control(cut=("control", START), end="signal"), control(number=2))

    @case("logs of a gate without a gate file", 1, "there are logs of mouse-seize, but no gate file")
    def _(r):
        r.update("selftest", control())
        r.log(seize(SEIZE)())
        return r.check()

    def beside(name, want_text, put, want_exit=1):
        def fixture(r):
            r.update("selftest", control())
            put(r)
            return r.check("selftest")
        add(name, fixture, want_exit, want_text)

    def elsewhere(r):
        shutil.move(r.p("Gates", "logs"), r.p("elsewhere"))
        os.symlink(r.p("elsewhere"), r.p("Gates", "logs"))

    for name in ("junk.txt", "nope-1.jsonl", "selftest-01.jsonl", "selftest.jsonl"):
        beside(f"a file {name} in Gates/logs", "is not a log of a known gate", lambda r, name=name: r.log([], name))
    beside("a directory in Gates/logs", "is not a log", lambda r: os.mkdir(r.p("Gates", "logs", second)))
    beside("a symlinked log", "is not a log", lambda r: os.symlink(r.log(control(), "../x"), r.p("Gates", "logs", second)))
    beside("a link to a good log", "is not a log", lambda r: os.symlink("selftest-1.jsonl", r.p("Gates", "logs", second)))
    beside("Gates/logs behind a symlink", "Gates/logs is a symlink", elsewhere)
    beside("a log without permission to read", "is unreadable", lambda r: os.chmod(r.p("Gates", "logs", "selftest-1.jsonl"), 0))
    beside("a Finder file in Gates/logs is no log", "ok", lambda r: r.log([], ".DS_Store"), 0)
    beside("no Gates/logs", "there is no log", lambda r: shutil.rmtree(r.p("Gates", "logs")))
    for name, want_text, data in (("a listed log that was emptied", "Restore any that held a result", b""), ("not UTF-8", "not UTF-8", b"\xff\n"),
                                  ("a listed log cut down to half a line", "Restore any", b'{"type": "met'),
                                  ("a log cut off in its last line", "last line is cut off", b'{"type": "meta"}\n{"ty')):
        def raw(r, data=data):
            with open(r.p("Gates", "logs", "selftest-1.jsonl"), "wb") as f:
                f.write(data)
        beside(name, want_text, raw)

    def gate_file(name, want_text, place):
        def fixture(r):
            r.update("selftest", control())
            return r.run(place(r, r.gate_path("selftest")))
        add(name, fixture, 1, want_text)

    def linked(r, path):
        shutil.move(path, r.p("real.json"))
        os.symlink(r.p("real.json"), path)
        return path

    def written(data):
        def place(_, path):
            with open(path, "wb") as f:
                f.write(data)
            return path
        return place

    gate_file("a gate file outside Gates", "must lie in Gates/", lambda r, path: shutil.move(path, r.p("selftest.json")))
    gate_file("a gate file of an unknown gate", "has no thresholds", lambda r, path: shutil.move(path, r.gate_path("nope")))
    gate_file("a symlinked gate file", "is a symlink", linked)
    gate_file("a gate file that is no object", "must be a JSON object", written(b"[]"))
    gate_file("a gate file that is not UTF-8", "not UTF-8", written(b"\xff"))

    # --- a run that could not write its first line
    def raw_log(r, data, number=2):
        with open(r.p("Gates", "logs", f"selftest-{number}.jsonl"), "wb") as f:
            f.write(data)

    for name, data in (("an empty log", b""), ("a log with half a line", b'{"type": "met')):
        @case(f"{name} is named and needs a reason", 1, "why: Gates/logs/selftest-2.jsonl is empty; say why")
        def _(r, data=data):
            raw_log(r, data)
            return r.record("selftest", control())

        @case(f"{name} with a reason does not lock the gate, and stays listed", 0, None, both(
            verdict("selftest", "go"), lambda r: r.gate("selftest")["trials"] == 40,
            lambda r: [r.gate("selftest")["logs"]["Gates/logs/selftest-2.jsonl"][k] for k in ("counted", "acted", "why", "ending")]
            == [False, None, "the disk was full", "aborted: before its first line was written"]))
        def _(r, data=data):
            raw_log(r, data)
            r.update("selftest", control(), why=[(second, "the disk was full")])
            return r.record("selftest", control(number=3))

        @case(f"{name} that is filled later", 1, "has changed since it was listed")
        def _(r, data=data):
            raw_log(r, data)
            r.update("selftest", control(), why=[(second, "the disk was full")])
            return r.update("selftest", control(number=2))

        @case(f"{name} and nothing else", 1, "every log of selftest is empty")
        def _(r, data=data):
            raw_log(r, data, 1)
            return r.update("selftest")

    @case("a measured log emptied after it was listed", 1, "has changed since it was listed")
    def _(r):
        r.update("selftest", control(failure))
        raw_log(r, b"", 1)
        return r.update("selftest", control(number=2))

    # --- a log that the checker refuses
    typo = ("control", 1, {**CONTROL, "keyChange": 0}, {})
    newer, reason = {"build_id": "c" * 16}, "a typo in the metric name"

    def set_aside(name, want, *logs, number=1, **facts):
        """Records logs, the refused one with that number, and gives a reason for it and for every older build."""
        path = f"Gates/logs/selftest-{number}.jsonl"

        def fixture(r):
            for lines in logs:
                r.log(lines)
            why = [(f"selftest-{n}.jsonl", reason) for n, lines in enumerate(logs, 1) if n == number or lines[0].get(
                "build") != logs[-1][0]["build"]]
            return r.record("selftest", why=why)
        add(f"a refused log set aside: {name}", fixture, 0, None, both(verdict("selftest", want), lambda r: all(
            r.gate("selftest")["logs"][path][key] == value for key, value in {
                "counted": False, "acted": None, "failed": None, "why": reason, **facts}.items())
            and r.gate("selftest")["logs"][path]["ending"].startswith("refused: ")
            and r.gate("selftest")["trials"] == sum(
                20 for n, x in enumerate(logs, 1) if n != number and x[0]["build"] == logs[-1][0]["build"])))

    set_aside("a newer build was measured", "go", control(typo), control(number=2, **newer), build="b" * 16)
    set_aside("the same build blocks go", "untested", control(typo), control(number=2))
    set_aside("the same build blocks go, also on a newer OS build", "untested", control(typo), control(number=2, os_build="NEXT"))
    set_aside("a failure in it blocks go for the same build", "untested", control(
        failure, ("control", 1, {**broken, "keyChange": 1}, {"pass": False})), control(number=2))
    set_aside("a refused newer build blocks the go of an older one", "untested", control(), control(typo, number=2, **newer),
              control(number=3), number=2)
    set_aside("a build that returns still blocks", "untested", control(), control(typo, number=2, **newer),
              control(number=3), number=2, build="c" * 16)

    def nameless(number=1):
        return [{"type": "meta", "gate": "selftest", "number": number}, *control()[1:]]
    set_aside("without a build it counts as one of the next build", "untested", nameless(), control(number=2), build="")
    one("a refused log says how to set it aside", "selftest", control(typo), 1, "set it aside with --why")

    @case("a refused log is not set aside with an empty reason", 1, "is not declared")
    def _(r):
        r.log(control(typo))
        return r.update("selftest", control(number=2, **newer), why=[("selftest-1.jsonl", " ")])

    @case("a reason for a refused log covers no other", 1, "selftest-2.jsonl:")
    def _(r):
        r.log(control(typo))
        r.log(control(typo, number=2))
        return r.update("selftest", control(number=3, **newer), why=[("selftest-1.jsonl", reason)])

    @case("two refused logs keep their own reasons", 0, None, both(verdict("selftest", "go"), lambda r: [
          entry["why"] for entry in r.gate("selftest")["logs"].values()] == ["first", "second", ""]))
    def _(r):
        r.log(control(typo))
        r.log(control(typo, number=2))
        return r.record("selftest", control(number=3, **newer), why=[("selftest-1.jsonl", "first"), (second, "second")])

    @case("only refused logs", 1, "every log of selftest is empty or refused")
    def _(r):
        r.log(control(typo))
        return r.update("selftest", why=[("selftest-1.jsonl", reason)])

    @case("a refused log that is repaired after it was set aside", 1, "has changed since it was listed")
    def _(r):
        r.log(control(typo))
        r.update("selftest", control(number=2, **newer), why=[("selftest-1.jsonl", reason)])
        return r.update("selftest", control())

    @case("a set aside log whose reason was removed by hand", 1, "is not declared")
    def _(r):
        r.log(control(typo))
        r.update("selftest", control(number=2, **newer), why=[("selftest-1.jsonl", reason)])
        r.edit("selftest", lambda g: g["logs"]["Gates/logs/selftest-1.jsonl"].update(why=""))
        return r.check("selftest")

    @case("overlapping runs, the later one set aside", 0, None, both(verdict("selftest", "go"), lambda r: "only one run" in
          r.gate("selftest")["logs"]["Gates/logs/selftest-2.jsonl"]["ending"]))
    def _(r):
        r.log(control(cut=("control", START), end="signal", build_id="a" * 16))
        r.log(control(number=2))
        return r.record("selftest", control(number=3, **newer), why=[("selftest-1.jsonl", "old"), (second, reason)])

    for name, want_text, spoil in (
            ("without a closing line", "has no closing line", lambda lines: lines[:-1]),
            ("that was renamed", "was it renamed", lambda lines: [{**lines[0], "number": 9}, *lines[1:]])):
        @case(f"a log {name} is not set aside", 1, want_text)
        def _(r, spoil=spoil):
            r.log(spoil(control()), "selftest-1.jsonl")
            return r.update("selftest", control(number=2, **newer), why=[("selftest-1.jsonl", reason)])

    # --- which logs count
    other_build, other_os = {"build_id": "a" * 16}, {"os_build": "NEXT"}
    slow = {"settings": {"recipe": "slow", "stallMs": 0}}

    @case("an older build is set aside, with its own result visible", 0, None, both(
        verdict("selftest", "go"), lambda r: r.gate("selftest")["trials"] == 20,
        lambda r: [r.gate("selftest")["logs"]["Gates/logs/selftest-1.jsonl"][k] for k in (
            "counted", "why", "failed", "trials", "passes")] == [False, "fixed the sender", True, 21, 20]))
    def _(r):
        return r.record("selftest", control(failure, **other_build), control(number=2),
                        why=[("selftest-1.jsonl", "fixed the sender")])

    @case("one explanation covers all logs of a build and settings, and stays", 0, "ok")
    def _(r):
        r.update("selftest", control(**other_build), control(number=2, **other_build), control(number=3),
                 why=[("Gates/logs/selftest-1.jsonl", "old")])
        return r.record("selftest", control(number=4))

    for name, options in (("a build", other_build), ("an OS build", other_os)):
        @case(f"{name} set aside without an explanation", 1, "why: Gates/logs/selftest-1.jsonl is not counted")
        def _(r, options=options):
            return r.record("selftest", control(**options), control(number=2))

        @case(f"{name} that is newer and failed cannot be set aside", 0, None, verdict("selftest", "no-go"))
        def _(r, options=options):
            r.update("selftest", control())
            return r.record("selftest", control(failure, number=2, **options), why=[("selftest-1.jsonl", "older")])

        @case(f"{name} that is newer but was aborted before its first trial keeps a finished go", 0, None, both(
            verdict("selftest", "go"), lambda r: r.gate("selftest")["logs"]["Gates/logs/selftest-2.jsonl"]["acted"] is False))
        def _(r, options=options):
            return r.record("selftest", control(), build("selftest", [("control", 1, CONTROL, {"without": ["aKey"]})],
                                                        number=2, end="humanInput", **options))

        for cause in inside:
            @case(f"{name} that is newer and ended with {cause} before its first trial needs a reason", 1,
                  "why: Gates/logs/selftest-2.jsonl is not counted")
            def _(r, options=options, cause=cause):
                return r.record("selftest", control(), build("selftest", [], number=2, end=cause, **options))

        for cause in outside:
            @case(f"{name} that is newer and ended with {cause} before its first trial needs no reason", 0, None,
                  verdict("selftest", "go"))
            def _(r, options=options, cause=cause):
                return r.record("selftest", control(), build("selftest", [], number=2, end=cause, **options))

        @case(f"{name} that is newer and gave up without a trial needs a reason", 1,
              "why: Gates/logs/selftest-2.jsonl is not counted")
        def _(r, options=options):
            return r.record("selftest", control(), build("selftest", [], number=2, **options))

        @case(f"{name} that is newer and crashed, with a reason", 0, None, verdict("selftest", "go"))
        def _(r, options=options):
            r.update("selftest", control())
            return r.record("selftest", build("selftest", [], number=2, end="driverDied", **options),
                            why=[(second, "a typo in the launch path")])

        @case(f"{name} that is newer replaces a go as soon as a trial started", 0, None, verdict("selftest", "untested"))
        def _(r, options=options):
            r.update("selftest", control())
            return r.record("selftest", control(first=0, number=2, cut=("control", 1), end="humanInput", **options),
                            why=[("selftest-1.jsonl", "older")])

    for name, order in (("first", (slow, {})), ("last", ({}, slow))):
        chosen = 2 if name == "first" else 1

        @case(f"the rejected recipe measured {name}", 0, None, both(
            verdict("same-app-focus", "go"), lambda r: r.gate("same-app-focus")["settings"]["recipe"] == "r"))
        def _(r, order=order, chosen=chosen):
            return r.record("same-app-focus", focus(count=1000 if chosen == 1 else 5, **order[0]),
                            focus(count=5 if chosen == 1 else 1000, number=2, **order[1]),
                            chosen=f"same-app-focus-{chosen}.jsonl", why=[(f"same-app-focus-{3 - chosen}.jsonl", "slower")])

    @case("the choice of settings stays until --chosen changes it", 0, None,
          lambda r: r.gate("same-app-focus")["settings"]["recipe"] == "r")
    def _(r):
        r.update("same-app-focus", focus())
        return r.update("same-app-focus", focus(count=5, number=2, **slow))

    @case("an explanation goes when its log counts again", 0, None, lambda r: [
          entry["why"] for entry in r.gate("same-app-focus")["logs"].values()] == ["", "", "slower"])
    def _(r):
        r.update("same-app-focus", focus(**slow), focus(number=2), chosen="same-app-focus-2.jsonl",
                 why=[("same-app-focus-1.jsonl", "slower")])
        r.update("same-app-focus", chosen="same-app-focus-1.jsonl")
        return r.update("same-app-focus", focus(count=5, number=3, settings={"recipe": "third", "stallMs": 0}),
                        chosen="same-app-focus-1.jsonl", why=[("same-app-focus-3.jsonl", "slower")])

    @case("a drill recorded by mistake is not chosen", 0, None,
          lambda r: r.gate("same-app-focus")["settings"]["stallMs"] == 0)
    def _(r):
        return r.update("same-app-focus", focus(), focus(count=5, number=2, settings={"recipe": "r", "stallMs": 400}))

    @case("--chosen with an unknown log", 1, "is not a log of selftest")
    def _(r):
        return r.update("selftest", control(), chosen="selftest-9.jsonl")

    # --- verdict rules that express the plan
    go("a clean browser gate", "browser-background", browser(), "go", launch="go", idleOpen="go", minimized="untested")
    go("an optional failure does not decide the browser gate", "browser-background",
       browser(rest=[("minimized", 20, DRAG, {"fail": {1}})]), "go", minimized="no-go")
    go("browser cases are always listed as separate verdicts", "browser-background", browser(drags=()), "untested",
       launch="go", coveredDrag="untested", sameSiteIframe="untested", crossOriginIframe="untested")
    directions = [(sub, 50, DRAG, {"variant": v}) for sub in ("sameSiteIframe", "crossOriginIframe")
                  for v in ("intoFrame", "outOfFrame")]
    front = dict(DRAG, frontmostChanges=1)
    go("launches without a browser that was left alone", "browser-background", browser(idle=()), "untested", launch="untested",
       idleOpen="untested", coveredDrag="go")
    go("a browser that comes forward while it is left alone", "browser-background", browser(rest=[
        ("idleOpen", 1, dict(IDLE, frontmostChanges=1), {"pass": False})]), "no-go", launch="untested", idleOpen="no-go")
    go("a browser that was not left alone for long enough", "browser-background", browser(idle=[
        ("idleOpen", 20, dict(IDLE, openSeconds=4.9), {"pass": False})]), "no-go", launch="untested", idleOpen="no-go")
    go("a front that was lost in the set-up of the drags", "browser-background", browser(rest=[
        ("launch", 1, LAUNCH, {"without": ["otherAppFrontmost"]})]), "no-go", launch="no-go")
    go("an iframe drag that changed the front app", "browser-background", browser(rest=[
        *directions, ("crossOriginIframe", 1, front, {"variant": "intoFrame", "pass": False})]), "go",
       sameSiteIframe="go", crossOriginIframe="no-go")
    go("iframe drags in one direction only", "browser-background",
       browser(rest=[("crossOriginIframe", 100, DRAG, {"variant": "intoFrame"})]), "go", crossOriginIframe="untested")
    for name, want_text, group in (
            ("an iframe drag that changed the front app cannot pass", "frontmostChanges = 1",
             ("crossOriginIframe", 1, front, {"variant": "intoFrame"})),
            ("an iframe drag in an unknown direction", "needs a variant from",
             ("crossOriginIframe", 1, DRAG, {"variant": "sideways"})),
            ("a drop that was not trusted cannot pass", "trustedDrop = 0", ("minimized", 1, dict(DRAG, trustedDrop=0), {}))):
        one(name, "browser-background", browser(rest=[group]), 1, want_text)

    for name, count, why in (("one pointing device", 1, "only one device"), ("no named device", 3, "no device named")):
        one(f"mouse seize, {name}: untested, count recorded, nothing invented", "mouse-seize",
            seize({"deviceCount": count}, notMeasured=dict.fromkeys(NOT_SEIZED, why), **{"pass": False})(), 0, None, both(
                verdict("mouse-seize", "untested"),
                lambda r, count=count: r.gate("mouse-seize")["metrics"]["seize"].keys() == {"deviceCount"}
                and r.gate("mouse-seize")["metrics"]["seize"]["deviceCount"]["max"] == count
                and r.gate("mouse-seize")["subVerdicts"]["seize"]["notMeasured"].keys() == set(NOT_SEIZED)))
    go("mouse seize, one device with measured movement", "mouse-seize", seize(dict(SEIZE, deviceCount=1))(), "untested")
    go("mouse seize without observed movement", "mouse-seize",
       seize(dict(SEIZE, observedMovement=0.0), **{"pass": False})(), "untested")
    go("mouse seize: cursor movement beats a missing observation", "mouse-seize",
       seize(dict(SEIZE, observedMovement=0.0, systemCursorMovement=12.0), **{"pass": False})(), "no-go")
    go("mouse seize: release not measured", "mouse-seize",
       seize({k: v for k, v in SEIZE.items() if k != "releasedAfterSigkill"},
             notMeasured={"releasedAfterSigkill": "helper missing"}, **{"pass": False})(), "no-go")
    go("mouse seize with movement and release", "mouse-seize", seize(SEIZE)(), "go")
    go("mouse seize: a second seizure was not refused", "mouse-seize", seize(dict(SEIZE, refusedWhileHeld=0))(), "untested")
    go("mouse seize: the second seizure was not judged", "mouse-seize",
       seize({k: v for k, v in SEIZE.items() if k != "refusedWhileHeld"},
             notMeasured={"refusedWhileHeld": "no answer in time"}, **{"pass": False})(), "untested")

    go("same-app-focus with too few trials", "same-app-focus", focus(count=500), "no-go")
    go("same-app-focus without a trial that acted", "same-app-focus",
       build("same-app-focus", [("recipe", 3, RECIPE, {"without": ["aKey"]})]), "untested")
    add("same-app-focus go still needs a cause", lambda r: r.record("same-app-focus", focus(), cause=None), 1,
        "cause: empty, but this go verdict needs one")
    go("same-app-focus go with a cause and both variants", "same-app-focus", focus(), "go")
    go("same-app-focus without variants", "same-app-focus", focus(variants=False), "no-go")
    go("a recipe that never met a view that accepts the first click", "same-app-focus", focus(count=0, extra=[
        ("recipe", 1000, RECIPE, {"variant": "refusesFirstMouse"})]), "no-go", recipe="no-go")
    go("variants that differ in two factors do not support the cause", "same-app-focus", focus(variants=False, extra=[
        ("variants", 20, RECIPE, {"variant": "firstMouse"}),
        ("variants", 20, MISSED, {"variant": "globalPoint", "pass": False})]), "no-go")
    go("a losing variant and its counterpart, whichever comes first", "same-app-focus", focus(variants=False, extra=[
        ("variants", 20, RECIPE, {"variant": "baseline"}),
        ("variants", 20, MISSED, {"variant": "noWindow", "pass": False})]), "go")
    again = [("repeatClick", 100, CLICKED, {"variant": name}) for name in ("second", "third")]
    places = [("clickPlaces", 40, CLICKED, {"variant": name}) for name in ("topLeft", "topRight", "bottomLeft", "bottomRight", "button")]
    full = [*again, *places]
    go("200 clicks into another application, the repeated clicks and the clicks at five places", OTHER_APP, other_app(extra=full), "go",
       click="go", repeatClick="go", clickPlaces="go")
    go("199 clicks into another application", OTHER_APP, other_app(199), "untested")
    for name, change in (("a window that passed another application", {"passedWindows": 1}), ("an activation", {"activations": 1}),
                         ("a front that was lost after the click", {"frontLost": 1}),
                         ("a swallowed click", {"deliveries": 0}), ("a click delivered twice", {"deliveries": 2})):
        go(f"clicks into another application, {name}", OTHER_APP, other_app(extra=[
            ("click", 1, {**CLICKED, **change}, {"pass": False})]), "no-go", click="no-go")
    one("a click into another application without the order of the window server", OTHER_APP, other_app(extra=[
        ("click", 1, {"deliveries": 1, "activations": 0, "frontLost": 0, "longestGapMs": 2.0}, {})]), 1, "passedWindows")
    go("clicks into another application, once without a reading of the window server", OTHER_APP, other_app(extra=[
        ("click", 1, {"deliveries": 1, "activations": 0, "frontLost": 0, "longestGapMs": 2.0}, {"notMeasured": {"passedWindows": "not read"}, "pass": False})]),
       "no-go", click="no-go")
    go("clicks into another application, one that shows late, before the next trial", OTHER_APP, other_app(extra=[
        ("click", 1, CLICKED, {"without": ["targetInactive"]})]), "no-go", click="no-go")
    for name, count, blurred, want in (("do not count", 200, 200, "go"), ("do not fill a series", 199, 201, "untested"),
                                       ("beyond twice the planned number", 200, 201, "untested")):
        go(f"passing clicks with a long gap {name}", OTHER_APP, other_app(count, extra=[("click", blurred, BLURRED, {}), *full]),
           want, click=want)
    @case("clicks with a long gap are tallied and make no batch short", 0, None, both(
        verdict(OTHER_APP, "go"), tally(OTHER_APP, "click", {"setAside:longestGapMs": 50})))
    def _(r):
        return r.record(OTHER_APP, other_app(extra=full), build(OTHER_APP, [("click", 50, BLURRED, {})], number=2, planned=50,
                        settings={"series": "count"}))

    go("a failed click with a long gap", OTHER_APP, other_app(extra=[
        ("click", 1, {**BLURRED, "deliveries": 0}, {"pass": False})]), "no-go", click="no-go")
    one("a click that passes without a measured gap", OTHER_APP, other_app(extra=[
        ("click", 1, {k: v for k, v in CLICKED.items() if k != "longestGapMs"}, {"notMeasured": {"longestGapMs": "not read"}})]),
        1, "longestGapMs not measured")
    one("a survey of other applications never counts", OTHER_APP, other_app(series="survey"), 1, "settings.series")
    go("only second clicks were made", OTHER_APP, other_app(extra=[
        ("repeatClick", 200, CLICKED, {"variant": "second"}), *places]), "untested", click="untested", repeatClick="untested")
    go("a window that did not stay the main one", OTHER_APP, other_app(extra=[
        *full, ("repeatClick", 1, CLICKED, {"variant": "third", "without": ["bIsMain"]})]), "no-go",
       click="untested", repeatClick="no-go")
    go("clicks at four of five places", OTHER_APP, other_app(extra=[*again, *places[:4], *places[:1]]), "untested",
       click="untested", clickPlaces="untested")
    go("a click on the button that activated the application", OTHER_APP, other_app(extra=[
        *full, ("clickPlaces", 1, {**CLICKED, "activations": 1}, {"variant": "button", "pass": False})]), "no-go",
       click="untested", clickPlaces="no-go")
    go("a third click that was swallowed", OTHER_APP, other_app(extra=[*full, (
        "repeatClick", 1, {**CLICKED, "deliveries": 0}, {"variant": "third", "pass": False})]), "no-go",
       click="untested", repeatClick="no-go")
    go("a front that was lost after a first click, which shows as a skipped second click", OTHER_APP, other_app(extra=[
        *full, ("repeatClick", 1, CLICKED, {"variant": "second", "without": ["driverInFront"]})]), "no-go",
       click="untested", repeatClick="no-go")
    go("a corner that swallowed the click", OTHER_APP, other_app(extra=[*full, (
        "clickPlaces", 1, {**CLICKED, "deliveries": 0}, {"variant": "topRight", "pass": False})]), "no-go",
       click="untested", clickPlaces="no-go")
    go("a survey that left out the clicks at five places", OTHER_APP, other_app(extra=again), "untested",
       click="untested", clickPlaces="untested")
    go("a survey that left out the repeated clicks", OTHER_APP, other_app(extra=places), "untested",
       click="untested", repeatClick="untested")
    both_controls = [("commandMainB", 50, COMMANDED, {"variant": name}) for name in ("button", "toolbar", "checkBox")]
    go("commands stay in the main window", OTHER_APP, other_app(extra=[*full, *both_controls]), "go", commandMainB="go")
    go("only buttons were tried", OTHER_APP, other_app(extra=[
        *full, ("commandMainB", 150, COMMANDED, {"variant": "button"})]), "go", commandMainB="untested")
    go("a command that went elsewhere does not decide the clicks", OTHER_APP, other_app(extra=[*full, *both_controls, (
        "commandMainB", 1, {**COMMANDED, "commandsInPressedWindow": 0, "commandsInOtherWindow": 1},
        {"variant": "toolbar", "pass": False})]), "go", commandMainB="no-go")
    failed_call = "the accessibility call failed"
    go("a variant that could not be tried does not support the cause", "same-app-focus", focus(variants=False, extra=[
        ("variants", 20, RECIPE, {"variant": "firstMouse"}),
        ("variants", 20, {k: v for k, v in RECIPE.items() if k != "deliveries"},
         {"variant": "baseline", "pass": False, "notMeasured": {"deliveries": failed_call}})]), "untested", variants="untested")
    go("a button that could not be pressed", "same-app-focus", focus(extra=[
        ("untargetedCommand", 20, {"pressed": 0, "keyChanges": 0}, {"pass": False, "notMeasured": {
            "commandsInPressedWindow": failed_call, "commandsInKeyWindow": failed_call}})]), "go", untargetedCommand="untested")
    go("same-app-focus with only passing variants", "same-app-focus", focus(variants=False, extra=[
        ("variants", 20, RECIPE, {"variant": v}) for v in ("one", "two")]), "no-go")
    go("a trial that took too long does not make a passing variant", "same-app-focus", focus(variants=False, extra=[
        ("variants", 20, RECIPE, {"variant": "one", "seconds": 11}),
        ("variants", 20, MISSED, {"variant": "two", "pass": False})]), "no-go", variants="no-go")
    go("a sub-verdict that was only ever lost", "same-app-focus",
       focus(extra=[("scroll", 1, {}, {"without": ["aKey"]})]), "go", scroll="no-go")
    go("a lost state fails a sub-verdict without a pass rate too", "same-app-focus",
       focus(extra=[("variants", 1, RECIPE, {"variant": "firstMouse", "without": ["aKey"]})]), "no-go", variants="no-go")
    one("false is not the required 0", "same-app-focus", focus(settings={"recipe": "r", "stallMs": False}), 1, "settings.stallMs")
    one("a stalled run cannot be counted", "same-app-focus", focus(settings={"recipe": "r", "stallMs": 400}), 1, "settings.stallMs")
    one("a passing variant without a delivery", "same-app-focus", focus(passing=MISSED), 1, "deliveries = 0")
    one("a variant without a name", "same-app-focus", focus(extra=[("variants", 1, RECIPE, {})]), 1, "variants needs a variant")

    def key_hold(name, want, focus_options=None, hold_options=None, gate="key-hold", needs="same-app-focus",
                 change=None, **subs):
        def fixture(r):
            if focus_options is not None:
                r.record(needs, focus(gate=needs, variants=needs == "same-app-focus", **focus_options))
            if change:
                r.edit(needs, change)
            return r.record(gate, hold(gate=gate, **(hold_options or {})))
        add(name, fixture, 0, None, verdict(gate, want, **subs))

    needed = "gate:same-app-focus"
    key_hold("key-hold is go when everything required is go", "go", {})
    key_hold("key-hold is no-go when same-app-focus is, measurements kept", "no-go", {"fail": {7}}, roundTrip="go",
             **{needed: "no-go"})
    key_hold("key-hold without a same-app-focus verdict", "untested", **{needed: "missing"})
    key_hold("key-hold with same-app-focus from another OS build", "untested", other_os, **{needed: "go on another OS build"})
    key_hold("same-app-focus no-go on another OS build still counts", "no-go", {**other_os, "fail": {7}})
    key_hold("a same-app-focus file that differs from its logs", "untested", {}, change=lambda g: g.update(passes=1),
             **{needed: "fails its own check"})
    key_hold("a same-app-focus file that cannot be read", "untested", {}, change=lambda g: g.pop("logs"),
             **{needed: "fails its own check"})
    key_hold("a key-hold failure stays no-go without same-app-focus", "no-go", None, {"autorepeat_fail": {3}})
    key_hold("a failed optional key-hold case makes the gate no-go", "no-go", {}, {"autorepeat_fail": {3}})
    key_hold("Korean control without corruption: Korean untested, gate not no-go", "untested", {}, {"corruptions": 0},
             korean="untested", koreanNegativeControl="untested")
    key_hold("a Korean failure stays no-go without corruption in the control", "no-go", {},
             {"corruptions": 0, "korean_fail": {4}}, korean="no-go")
    key_hold("the accelerated key-hold gate needs the accelerated focus gate", "go", {}, gate="key-hold-private",
             needs="same-app-focus-private")
    key_hold("the public focus gate does not serve the accelerated key-hold gate", "untested", {}, gate="key-hold-private",
             **{"gate:same-app-focus-private": "missing"})
    one("settings the thresholds require", "key-hold", hold(settings={"inject": "none", "keysPerSecond": 10, "recipe": "r"}),
        1, "settings.keysPerSecond")

    @case("a required metric not measured is a missing proof", 0, None, verdict("key-hold", "untested", korean="untested"))
    def _(r):
        r.record("same-app-focus", focus())
        lines = hold()
        next(x for x in lines if x["type"] == "end" and x["sub"] == "koreanNegativeControl").update(
            metrics={}, notMeasured={"corruptions": "the composition check stayed on"})
        return r.record("key-hold", lines)

    # --- the thresholds file: a copy of the checker beside a changed one
    def thresholds(want_text, change):
        def fixture(r):
            for name in ("scripts", "Gates"):
                os.makedirs(r.p("repo", name))
            shutil.copy(checker, r.p("repo", "scripts", "check-gates"))
            with open(os.path.join(os.path.dirname(os.path.dirname(checker)), "Gates", "thresholds.json")) as f:
                data = json.load(f)
            change(data)
            with open(r.p("repo", "Gates", "thresholds.json"), "w") as f:
                json.dump(data, f)
            return subprocess.run([r.p("repo", "scripts", "check-gates")], capture_output=True, text=True)
        add(f"thresholds: {want_text}", fixture, 1, want_text)

    def gate_rule(want_text, gate="selftest", **fields):
        thresholds(want_text, lambda data: data["gates"][gate].update(fields))

    def sub_rule(want_text, **fields):
        thresholds(want_text, lambda data: data["gates"]["selftest"]["subs"]["control"].update(fields))

    def latency(want_text, **declared):
        sub_rule(want_text, interference=[], metrics={"latencyMs": declared})

    thresholds("needs a 'gates' object", lambda data: data.pop("gates"))
    thresholds("selftest: unknown gate keys", lambda data: data["gates"].update(selftest=5))
    gate_rule("unknown gate keys", extra=1)
    for value in ({}, [1]):
        gate_rule("needs a non-empty 'subs' object", subs=value)
    gate_rule("'optionalFailuresDecide' must be", optionalFailuresDecide=None)
    gate_rule("'replaysKeys' must be", replaysKeys=1)
    gate_rule("'settings' must be an object", settings=None)
    for value in ("nope", "key-hold-private", 5):
        gate_rule("'like' must name a gate", like=value)
    for value in ("nope", "selftest"):
        gate_rule("requiresGates names unknown gate", requiresGates=[value])
    gate_rule("which itself requires a gate", gate="same-app-focus", requiresGates=["selftest"])
    gate_rule("causeRequired must be", causeRequired="never")
    for value in ({"sub": "nope", "minTrialsPerVariant": 1}, {"sub": "control"}):
        gate_rule("causeSupport needs a known 'sub'", causeSupport=value)
    gate_rule("control: unknown keys", subs={"control": 5})
    sub_rule("unknown keys", extra=1)
    sub_rule("'required' must be", required=None)
    for value in (0, "5"):
        sub_rule("'minValidTrials' must be", minValidTrials=value)
    sub_rule("'belowMinTrials' must be", belowMinTrials="go")
    for value in (2, "1"):
        sub_rule("'minPassRate' must be", minPassRate=value)
    for value in (0, None):
        sub_rule("'maxTrialSeconds' must be", maxTrialSeconds=value)
    sub_rule("'measuresCursor' must be", measuresCursor=1)
    for value in ({}, [1]):
        sub_rule("a bare pass flag proves nothing", metrics=value)
    sub_rule("needs a 'range'", metrics={"latencyMs": 5})
    for declared in ({"range": 5}, {"range": [0]}, {"range": [0, None], "x": 1}, {"range": ["0", None]},
                     {"range": [0, "1"]}, {"range": [-1, None]}):
        latency("needs a 'range'", **declared)
    latency("bad bound latencyMs.median", range=[0, None], bounds={"median": {"max": 1}})
    latency("bad bound latencyMs.max", range=[0, None], bounds={"max": {}})
    latency("no metric is bounded", range=[0, None])
    sub_rule("a failure could be excused", metrics={"latencyMs": {"range": [0, None], "bounds": {"p95": {"max": 1}}}})
    sub_rule("are lists of names", preconditions=[""])
    sub_rule("unknown interference cause", interference=["humanInput"])
    for value in ({"nope": {"min": 1}}, {"delivered": {}}):
        sub_rule("bad passRequires", passRequires=value)
    for value in ({"a": 0}, {"": 1}, {"a": "1"}):
        sub_rule("bad trialsPerVariant", trialsPerVariant=value)
    for condition in ({"metric": "nope", "stat": "sum", "below": 1}, {"metric": "delivered", "stat": "median", "below": 1},
                      {"metric": "delivered", "stat": "sum", "below": 1, "x": 1}, {"metric": "delivered", "stat": "sum"},
                      {"metric": "delivered", "stat": "sum", "below": "1"}):
        sub_rule("bad untestedWhen", untestedWhen=[condition])
    aside = {"metric": "latencyMs", "above": 8, "maxTrials": 400}
    for bad in ({**aside, "metric": "nope"}, {**aside, "metric": "delivered"}, {**aside, "above": "8"}, {**aside, "maxTrials": 1},
                {**aside, "x": 1}, {"metric": "latencyMs", "above": 8}):
        sub_rule("bad setAside", setAside=bad)
    sub_rule("requires unknown sub-verdict", requires=["nope"])

    @case("messages hold no absolute path", 1, "is missing")
    def _(r):
        result = r.check("selftest")
        if os.path.expanduser("~") in result.stderr or r.path in result.stderr:
            result.returncode = 9
        return result

    return cases


def judge(checker, case):
    _, fixture, want_exit, want_text, fact = case
    r = Root(checker)
    try:
        result = fixture(r)
        output = result.stdout + result.stderr
        ok = result.returncode == want_exit and (want_text is None or want_text in output)
        ok = ok and (fact is None or bool(fact(r)))
        last = output.strip().splitlines()[-1].strip() if output.strip() else ""
        return ok, f"exit {result.returncode}; {last[:150]}"
    except (OSError, LookupError, TypeError, ValueError, StopIteration) as error:
        return False, f"the fixture could not be judged ({type(error).__name__}: {error})"
    finally:
        shutil.rmtree(r.path, ignore_errors=True)


def self_test(checker):
    cases = all_cases(checker)
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        results = list(pool.map(lambda case: judge(checker, case), cases))
    for (name, *_), (ok, detail) in zip(cases, results):
        print(f"{'PASS' if ok else 'FAIL'}  {name}: {detail}")
    passed = sum(ok for ok, _ in results)
    print(f"check-gates self-test: {passed}/{len(cases)} passed")
    return 0 if passed == len(cases) else 1


if __name__ == "__main__":
    sys.exit(self_test(sys.argv[1]))
