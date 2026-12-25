"""The cases of `scripts/gui-run --self-test`. They need no screen, no installed app and no run.
usage: gui-run-cases.py GUI-RUN"""
import importlib.machinery
import importlib.util
import os
import signal
import sys
import tempfile
import types

_loader = importlib.machinery.SourceFileLoader("gui_run", sys.argv[1])
g = importlib.util.module_from_spec(importlib.util.spec_from_loader("gui_run", _loader))
_loader.exec_module(g)

STILL_ON = "secure event input is STILL ON: process 1 (x) holds it"


def ended(code=0, took_secure=True, **facts):
    known = dict(secure_left=None, cause=None, human=None, signal=None, timed_out=False, failure=None)
    with tempfile.TemporaryDirectory() as run_dir:
        if took_secure:
            open(os.path.join(run_dir, "secure"), "w").close()
        run = types.SimpleNamespace(**{**known, **facts}, file=lambda name: os.path.join(run_dir, name))
        return g.exit_of(code, run)


ENDINGS = {
    "a normal end": (dict(), 0),
    "the sentinel": (dict(cause="tapLost", human="the tap was lost"), 75),
    "input of the person": (dict(cause="humanInput", human="input"), 75),
    "a signal": (dict(cause="signal", signal=15), 143),
    "a timeout": (dict(cause="timeout", timed_out=True), 124),
    "a failure": (dict(failure="broken"), 70),
    "no exit status": (dict(code=None), 70),
}


def the_exit_code():
    for name, (facts, code) in ENDINGS.items():
        yield f"{name} has its own code while secure input is off", ended(**facts)[0] == code
        yield f"after {name} secure input that is still on is a failure and named", ended(**facts, secure_left=STILL_ON) == (70, STILL_ON)
    aborted = dict(cause="secureInput", human="secure event input is on")
    yield "the run took secure input and it is still on: failed", ended(secure_left=STILL_ON)[0] == 70
    yield "the run took secure input and it ended the run: failed", ended(**aborted) == (70, aborted["human"])
    yield "the run took none and that of another program is on: its own code", ended(took_secure=False, secure_left=STILL_ON) == (0, "completed")
    yield "the run took none and that of another program ended it: not run", ended(took_secure=False, **aborted) == (75, aborted["human"])
    yield "also when a signal or the time limit came after it", (
        ended(cause="secureInput", human="on", signal=15)[0] == 70 and ended(cause="secureInput", human="on", timed_out=True)[0] == 70)


def the_secure_input():
    real = g._carbon, g.secure_input_holder
    try:
        with tempfile.TemporaryDirectory() as run_dir:
            g._carbon, g.secure_input_holder = types.SimpleNamespace(IsSecureEventInputEnabled=lambda: True), lambda: None
            yield "secure input of somebody else does not matter to a run that took none", g.secure_input_left(run_dir, 0) is None
            open(os.path.join(run_dir, "secure"), "w").close()
            yield "after a run that took it, it is told", "STILL ON" in (g.secure_input_left(run_dir, 0) or "")
            g._carbon = types.SimpleNamespace(IsSecureEventInputEnabled=lambda: False)
            yield "unless it is off", g.secure_input_left(run_dir, 0) is None
    finally:
        g._carbon, g.secure_input_holder = real


def the_idle_time():
    def needed(*command):
        return g.required_idle(list(command))
    yield "the case with secure input needs ten minutes", needed("ProbeDriver", "overlay", "--cases", "10s") == 600
    yield "every other command needs one", {needed("ProbeDriver", "overlay", "--cases", "10a,10c"), needed("ProbeDriver", "selftest"), needed("x")} == {60}


def the_programs():
    """A number from a file is signalled only if its process runs the very program that is expected. Also with a recorder."""
    p, sent = g.process_signal, []
    real = p._kill, p._look
    try:
        p._kill, p._look = (lambda pid, sig: sent.append((pid, sig))), (lambda pid: ("Fri Dec 25 11:16:16 2026", "/bin/sleep"))
        for path in ("/", "", "//", "/bin", "/bin/", "bin/sleep", "sleep", "/bin/../bin/sleep", "//bin/sleep", None):
            yield f"{path!r} names no program", not p.send(9, p.known(700, path)) and sent == []
        yield "another program is not the expected one", not p.send(9, p.known(700, "/bin/sh")) and sent == []
        yield "without a program nobody is known", not p.send(9, p.known(700)) and sent == []
        yield "the full path of the program is", p.send(9, p.known(700, "/bin/sh", "/bin/sleep")) and sent == [(700, 9)]
    finally:
        p._kill, p._look = real


def the_signals():
    """With a recorder in place of the calls, so nothing is ever sent."""
    p, sent, looks, members = g.process_signal, [], {}, {}
    real = p._kill, p._killpg, p._look, p._members
    own, probe, start = os.getpid(), g.PROGRAMS[1], "Fri Dec 25 11:16:16 2026"
    try:
        p._kill, p._killpg = (lambda pid, sig: sent.append((pid, sig))), (lambda group, sig: sent.append(("group", group, sig)))
        p._look, p._members = looks.get, (lambda group: members.get(group, []))
        nobody = (-(2 ** 31), -500, -1, 0, 1, own, None, True)
        for pid in nobody:
            looks[pid], members[pid] = (start, probe), [(pid, pid)]
        for pid in nobody:
            yield f"{pid} is no process to signal", p.known(pid, probe) is None and not p.send(15, p.Known(pid, start, probe))
            yield f"{pid} is no group to signal", p.group_of(pid) is None and not p.send_to_group(15, p.Group(pid, start))
        yield "a question about all processes has no answer", [p.is_running(pid) for pid in (-1, 0, 1)] == [None] * 3 and not g.alive(-1)
        with tempfile.TemporaryDirectory() as run_dir:
            for name, text in {"pid": "-1", "target.pid": "0", "target-2.pid": "1", "target-3.pid": str(own), "target-4.pid": "-77"}.items():
                with open(os.path.join(run_dir, name), "w") as f:
                    f.write(text + "\n")
            yield "run files with such numbers name nobody", g.probe_pids(run_dir) == []
        for pid in (-1, 0, 1, own):
            g.stop_harness_process(pid)
            g.DriverApp.deliver(types.SimpleNamespace(pid=pid), signal.SIGTERM)
        yield "nothing was sent to any of them", sent == []

        looks[700] = (start, probe)
        known = p.known(700, probe)
        yield "a process of the harness is signalled", p.send(15, known) and sent == [(700, 15)]
        for change, look in {"started later": ("Fri Dec 25 11:16:17 2026", probe), "is another program": (start, "/Applications/x"), "has ended": None}.items():
            looks[700] = look
            yield f"its number gets no signal once it {change}", not p.send(15, known) and sent == [(700, 15)]
        looks[701] = (start, g.PROBE_DIR + "-other/x")
        yield "a folder with a longer name is another one", p.known(701, *g.PROGRAMS) is None

        sent.clear()
        looks[800], members[800] = (start, "/bin/sh"), [(800, 800), (801, 800)]
        group = p.group_of(800)
        yield "the own, new group is signalled", p.send_to_group(15, group) and sent == [("group", 800, 15)]
        looks[800], members[800] = None, [(801, 800)]
        yield "also when only a child of its leader is left", p.send_to_group(9, group) and sent[1:] == [("group", 800, 9)]
        sent.clear()
        for what, look, who in [("nobody is left", None, []), ("its number began anew", ("Fri Dec 25 12:00:00 2026", "/x"), [(800, 800)]),
                                ("somebody of another session has it", None, [(900, 77)])]:
            looks[800], members[800] = look, who
            yield f"it is not when {what}", not p.send_to_group(9, group) and sent == []
        members[802], looks[802] = [(802, 77)], (start, "/x")
        yield "a group in the session of somebody else is not taken", p.group_of(802) is None
    finally:
        p._kill, p._killpg, p._look, p._members = real


def main():
    results = [result for group in (the_exit_code, the_secure_input, the_idle_time, the_programs, the_signals) for result in group()]
    for name, holds in results:
        print(f"{'PASS' if holds else 'FAIL'}  {name}")
    passed = sum(holds for _, holds in results)
    print(f"gui-run self-test: {passed}/{len(results)} passed")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
