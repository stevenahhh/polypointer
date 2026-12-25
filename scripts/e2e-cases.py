"""The cases of `scripts/e2e --self-test`. They need no screen, no installed app and no run: the relay, the targets and
the signals are invented.
usage: e2e-cases.py E2E"""
import contextlib
import importlib.machinery
import importlib.util
import io
import os
import signal
import socket
import sys
import tempfile
import threading

_loader = importlib.machinery.SourceFileLoader("e2e", sys.argv[1])
e = importlib.util.module_from_spec(importlib.util.spec_from_loader("e2e", _loader))
_loader.exec_module(e)

# An invented relay: it answers an MCP client on its input as the real one does, by the mode in its environment.
STAND_IN = """#!{python}
import json, os, sys
mode = os.environ["E2E_STAND_IN"]
for raw in sys.stdin:
    request = json.loads(raw)
    if "id" not in request:
        continue
    if request["method"] == "initialize":
        answer = {{"error": {{"code": -32000, "message": "refused"}}}} if mode == "refuse" else {{"result": {{}}}}
        answer["id"] = None if mode == "refuse" else request["id"]
    elif mode == "no permission":
        answer = {{"id": request["id"], "result": {{"structuredContent": {{"error": "permission_missing"}}}}}}
    elif request["params"]["name"] == "observe":
        elements = [{{"ref": "e1", "role": "AXButton", "label": "Search"}}, {{"ref": "e2", "role": "AXTextField"}}]
        answer = {{"id": request["id"], "result": {{"structuredContent": {{"elements": elements}}}}}}
    else:
        answer = {{"id": request["id"], "result": {{"structuredContent": {{"outcome": "done"}}}}}}
    answer["jsonrpc"] = "2.0"
    print(json.dumps(answer), flush=True)
"""


@contextlib.contextmanager
def stand_in(mode):
    """The relay, and the place where the two steps meet, in a folder of their own."""
    real = e.RELAY, e.MEETING
    with tempfile.TemporaryDirectory(prefix="pp-e2e-", dir="/tmp") as folder:
        e.RELAY, e.MEETING = f"{folder}/relay", f"{folder}/meeting"
        os.mkdir(e.MEETING, 0o700)
        with open(e.RELAY, "w") as file:
            file.write(STAND_IN.format(python=sys.executable))
        os.chmod(e.RELAY, 0o700)
        os.environ["E2E_STAND_IN"] = mode
        try:
            yield folder
        finally:
            e.RELAY, e.MEETING = real


def stop_code(action):
    try:
        action()
    except e.Stop as stop:
        return stop.code
    return None


def the_relay():
    with stand_in("ok"):
        relay = e.Relay("x")
        answer = relay.request("tools/call", {"name": "observe", "arguments": {}})
        yield "an invented relay answers the call of a client", answer["result"]["structuredContent"]["elements"][0]["role"] == "AXButton"
        relay.leave()
    with stand_in("refuse"):
        yield "a refused connection is not run", stop_code(lambda: e.Relay("x")) == 75


def the_connections():
    """Two clients and the measured part, over one connection each, as in the two steps."""
    with stand_in("ok"):
        relays, ended = [e.Relay("agent 1"), e.Relay("agent 2")], threading.Event()
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(f"{e.MEETING}/calls")
            server.listen(4)

            def accept():
                while True:
                    try:
                        connection, _ = server.accept()
                    except OSError:
                        return
                    threading.Thread(target=e.serve, args=(connection, relays, 4242, ended), daemon=True).start()

            threading.Thread(target=accept, daemon=True).start()
            log = e.Log(os.devnull)
            yield "the measured part is told the app and the number of clients", e.Meeting().ask({}) == {"app": 4242, "clients": 2}
            clients = [e.Client(number, log) for number in range(2)]
            yield "each client reads its own elements through its own relay", all(
                client.button()["ref"] == "e1" and client.field()["ref"] == "e2" for client in clients)
            yield "a client says what it did", clients[1].call("click", target={"element": "e1"}) == {"outcome": "done"}
            e.Meeting().send({"quit": True})
            yield "the end of the first step is asked for", ended.wait(10)
        for relay in relays:
            relay.leave()
    with stand_in("no permission"):
        relays = [e.Relay("agent 1")]
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(f"{e.MEETING}/calls")
            server.listen(1)
            threading.Thread(target=lambda: e.serve(server.accept()[0], relays, 4242, threading.Event()), daemon=True).start()
            yield "a missing permission is told as one", stop_code(lambda: e.Client(0, e.Log(os.devnull)).call("observe")) == 77
        relays[0].leave()


def the_command_line():
    def code_of(*arguments):
        real = sys.argv
        sys.argv = ["e2e", *arguments]
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                return e.main()
        except SystemExit as ended:
            return ended.code
        finally:
            sys.argv = real

    real, tag = (e.RELAY, e.TARGET), os.environ.pop("POLY_EVENT_TAG", None)
    try:
        e.RELAY, e.TARGET = os.devnull, os.devnull
        yield "a third client is a usage error", code_of("connect", "--clients", "3") == 64
        yield "an unknown option is a usage error", code_of("run", "--bogus") == 64
        yield "the measured part outside of gui-run is not run", code_of("run") == 75
        e.RELAY = "/nonexistent/SeatRelay"
        yield "an app that is not installed is told as such", code_of("run") == 69
    finally:
        e.RELAY, e.TARGET = real
        if tag is not None:
            os.environ["POLY_EVENT_TAG"] = tag


class Target:
    """An invented ProbeTarget: what its log says about presses."""

    def __init__(self, presses=1, window="A"):
        self.lines = [{"ev": "action", "control": "button", "win": window}] * presses

    def position(self):
        return 0

    def log_after(self, start):
        return list(self.lines)


class StoppedTarget(Target):
    """One that is asked only after the stop, so its log holds what came after it."""

    def __init__(self, late=0):
        super().__init__(presses=late)


class Agent:
    """An invented client: one button, one field, and the receipts that it is told."""

    def __init__(self, name, receipt="done", typed="done", shown=None):
        self.name, self.receipt, self.typed, self.shown, self.text = name, receipt, typed, shown, None

    def button(self):
        return {"ref": "e1"}

    def field(self):
        return {"ref": "e2", "value": self.text if self.shown is None else self.shown}

    def press(self, button, count):
        return {"outcome": self.receipt}

    def call(self, tool, **arguments):
        assert tool == "type_text"
        self.text = arguments["text"]
        return {"outcome": self.typed}


def problems_of(measure, targets, agents):
    problems = []
    measure(targets, agents, problems)
    return problems


def the_happy_part():
    def happy(targets, **agent):
        return problems_of(e.happy, targets, [Agent("agent 1", **agent), Agent("agent 2")])

    def holds(problems, text):
        return any(text in problem for problem in problems)

    yield "one press and one text for each agent is no problem", happy([Target(), Target()]) == []
    yield "a click that is only uncertain is told", holds(happy([Target(), Target()], receipt="uncertain"), "the click ended as")
    yield "a press in another window is told", holds(happy([Target(window="B"), Target()]), "another window was pressed")
    yield "two presses for one receipt are told", holds(happy([Target(presses=2), Target()]), "saw 2 presses")
    yield "a refused typing is told", holds(happy([Target(), Target()], typed="refused"), "the typing ended as")
    yield "another text in the field is told", holds(happy([Target(), Target()], shown="other"), "another text")


class Acting(Agent):
    """It presses until the person stops it, which the invented signal tells."""

    def __init__(self, name, stopped, after="stopped"):
        super().__init__(name)
        self.stopped, self.after = stopped, after

    def press(self, button, count):
        if count == 1:
            return {"outcome": "done"}
        if not self.stopped.wait(10):
            raise e.Stop(1, "the signal never came")
        return {"outcome": "stopped"}

    def call(self, tool, **arguments):
        return {"outcome": self.after}


def the_stop():
    sent, stopped = [], threading.Event()
    marked = e.process_signal
    real = marked._kill, marked._look

    def record(pid, number):
        sent.append((pid, number))
        stopped.set()

    def stop(after="stopped", late=0, program_is=e.PROGRAM):
        sent.clear(), stopped.clear()

        def look(pid):
            # The look comes before any signal; with another program there is none, so the agents are freed here.
            if program_is != e.PROGRAM:
                stopped.set()
            return "Fri Dec 25 11:16:16 2026", program_is

        marked._kill, marked._look = record, look
        problems = []
        e.stop([StoppedTarget(late), StoppedTarget(late)], [Acting("agent 1", stopped, after), Acting("agent 2", stopped, after)], 4242, problems)
        return problems, list(sent)

    try:
        problems, signals = stop()
        yield "two agents that act until stopped, and one stop: no problem", problems == []
        yield "the stop is the one signal of the test hook, to the number of the app", signals == [(4242, signal.SIGUSR1)]
        problems, _ = stop(after="done")
        yield "an action after the stop is told", any("a new action after the stop" in problem for problem in problems)
        problems, _ = stop(late=1)
        yield "a press after the stop is told", any("presses after the stop" in problem for problem in problems)
        problems, signals = stop(program_is="/bin/sleep")
        yield "another program at that number gets no signal, and it is told", signals == [] and any("not at the number" in p for p in problems)
    finally:
        marked._kill, marked._look = real


def main():
    results = [result for group in (the_relay, the_connections, the_command_line, the_happy_part, the_stop) for result in group()]
    for name, holds in results:
        print(f"{'PASS' if holds else 'FAIL'}  {name}")
    passed = sum(bool(holds) for _, holds in results)
    print(f"e2e self-test: {passed}/{len(results)} passed")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
