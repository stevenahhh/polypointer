#!/usr/bin/python3 -I
"""Cases for scripts/gui-run that need no screen, no installed app and no run. Exit 0 when all hold."""
import importlib.machinery
import importlib.util
import os
import sys
import tempfile
import types

sys.dont_write_bytecode = True
_loader = importlib.machinery.SourceFileLoader("gui_run", os.path.join(os.path.dirname(os.path.abspath(__file__)), "gui-run"))
g = importlib.util.module_from_spec(importlib.util.spec_from_loader("gui_run", _loader))
_loader.exec_module(g)

STILL_ON = "secure event input is STILL ON: process 1 (x) holds it"


def ended(code=0, **facts):
    known = dict(secure_left=None, cause=None, human=None, signal=None, timed_out=False, failure=None)
    return g.exit_of(code, types.SimpleNamespace(**{**known, **facts}))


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
    yield "an abort because of secure input is a failure and no invitation to repeat", (
        ended(cause="secureInput", human="secure event input is on") == (70, "secure event input is on"))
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


def main():
    results = [result for group in (the_exit_code, the_secure_input, the_idle_time) for result in group()]
    for name, holds in results:
        print(f"{'ok' if holds else 'FAILED'}: {name}")
    return 0 if all(holds for _, holds in results) else 1


if __name__ == "__main__":
    sys.exit(main())
