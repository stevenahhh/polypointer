"""The cases of `scripts/agent-test --self-test`. An invented omo speaks its RPC mode here, so no case asks a model.
usage: agent-test-cases.py AGENT-TEST"""
import importlib.machinery
import importlib.util
import itertools
import json
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import threading

loader = importlib.machinery.SourceFileLoader("agent_test", sys.argv[1])
spec = importlib.util.spec_from_file_location("agent_test", sys.argv[1], loader=loader)
assert spec
t = importlib.util.module_from_spec(spec)
loader.exec_module(t)


# --- an invented omo --------------------------------------------------------------------------


def invented_omo(case):
    """Reads commands and writes events like `omo --mode rpc`. `case` says what goes wrong."""
    def tell(kind, **fields):
        print(json.dumps({"type": kind, **fields}), flush=True)

    def answer(content, **changes):
        tell("message_end", message={
            "role": "assistant", "provider": t.PROVIDER, "model": t.MODEL, "stopReason": "stop", "thinkingLevel": "max",
            "usage": {"input": 1, "output": 2}, "content": content, **changes})

    def call(number, tool, result):
        tell("tool_execution_start", toolCallId=f"c{number}", toolName=tool, args={"n": number})
        tell("tool_execution_end", toolCallId=f"c{number}", toolName=tool, isError=False,
             result={"content": [{"type": "text", "text": result}]})

    if case == "neverStarts":
        sys.exit("the settings cannot be read")
    tell("loaded_surfaces_changed")
    servers = [{"name": t.SERVER, "status": "connected", "toolCount": 9}]
    if case == "otherServer":
        servers.append({"name": "mail", "status": "connected", "toolCount": 3})
    if case == "notConnected":
        servers[0]["status"] = "degraded"
    for line in sys.stdin:
        command = json.loads(line)
        kind = command["type"]
        if kind == "get_loaded_surfaces":
            tell("response", id=command["id"], command=kind, success=True, data={"mcpServers": servers})
        elif kind == "abort":
            tell("agent_settled")
        elif kind == "prompt":
            tell("response", id=command["id"], command=kind, success=True)
            tell("turn_start")
            if case == "dies":
                sys.exit("out of memory")
            if case == "noise":
                print("Update available", flush=True)
                continue
            if case == "strangeEvent":
                tell("tool_execution_end", toolCallId="c9", toolName="observe", result={"content": []})
                continue
            if case == "silent":
                continue
            if case == "manyTurns":
                for _ in range(50):
                    tell("turn_start")
                continue
            if case == "fallback":
                tell("retry_fallback_applied")
            if case == "shell":
                call(0, "bash", "{}")
            call(1, f"mcp_{t.SERVER}_observe", json.dumps({"elements": []}))
            call(2, f"mcp_{t.SERVER}_click", "MCP error -32602: 'target' is required.")
            answer([{"type": "text", "text": "Done."}], **{
                "otherModel": {"model": "claude-other"}, "otherProvider": {"provider": "anthropic"},
                "noAnswer": {"stopReason": "error", "errorMessage": "rate limited"},
            }.get(case, {}))
            tell("agent_settled")


def invented_host(case, place):
    """Speaks for `ProbeDriver agent-host` over the socket of the run."""
    assert os.path.exists(os.path.join(place, "handoff"))
    if case == "endsAtOnce":
        with open(os.path.join(place, "host.err"), "w") as f:
            f.write("usage: agent-host\n")
        with open(os.path.join(place, "exit"), "w") as f:
            f.write("64\n")
        return
    with socket.socket(socket.AF_UNIX) as line:
        line.connect(os.path.join(place, "agents.sock"))
        stream = line.makefile("rwb")

        def tell(event, **fields):
            stream.write(json.dumps({"ev": event, **fields}).encode() + b"\n")
            stream.flush()

        with open(os.path.join(place, "host.out"), "w") as f:
            f.write('{"text": "answer"}\n{"text": "cut o')
        if case == "noGrant":
            for name, text in [("host.err", "missing grants: accessibility"), ("exit", "77")]:
                with open(os.path.join(place, name), "w") as f:
                    f.write(text + "\n")
            return
        if case == "noStage":
            tell("failed", why="ProbeTarget did not set the stage")
            sys.exit(1)
        one = {"window": "A", "task": "a task", "seconds": 600 if case == "personComes" else 20, "turns": 10}
        tell("ready", socket="/x/relay.sock", **order(orders=[one, dict(one, window="B")]))
        agents = 0
        for raw in stream:
            command = json.loads(raw)
            if command["cmd"] == "agent":
                os.kill(command["pid"], 0)
                tell("expected", pid=command["pid"], ok=case != "foreignAgent")
                agents += 1
                if case == "personComes" and agents == 2:
                    for name, text in [("host.err", "aborting: human input"), ("exit", "75")]:
                        with open(os.path.join(place, name), "w") as f:
                            f.write(text + "\n")
                    return
            elif command["cmd"] == "judge":
                tell("facts", **facts())
            elif command["cmd"] == "end":
                return


def invented(kind, *arguments):
    return [sys.executable, "-I", "-B", os.path.abspath(__file__), sys.argv[1], kind, *arguments]


def a_home(path):
    """An invented person who uses omo."""
    for name in ["sessions", "anthropic-subscription-claude/account", "logs", "cache", "runtime"]:
        os.makedirs(f"{path}/.omo/agent/{name}")
    os.makedirs(f"{path}/.omo/memory/agents")
    for name in ["settings.json", "state.json", "cache/mcp-cache.json"]:
        with open(f"{path}/.omo/agent/{name}", "w"):
            pass
    return path


def isolated(case, home):
    """The invented omo, installed at an invented person and started like the real one. It leaves a file "ran" there."""
    omo = f"{home}/omo"
    with open(omo, "w") as f:
        f.write(f"#!/bin/sh\n: > \"$HOME/ran\"\nexec {shlex.join(invented('--omo', case))}\n")
    os.chmod(omo, 0o700)
    return t.omo_command(omo, home), t.environment("/x/claude", home)


def run_agent(case, seconds=20.0, turns=10):
    # The sandbox knows only real paths, and the usual temporary directory lies behind a link.
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        agent = t.Agent("1", directory, ["/usr/bin/true"], *isolated(case, a_home(f"{directory}/home")))
        try:
            agent.begin(9)
            agent.work("a task", seconds, turns)
        finally:
            agent.end()
        assert agent.process.poll() is not None
        return agent.report()


def why_it_did_not_begin(case):
    try:
        run_agent(case)
    except t.Stop as stop:
        return str(stop)
    return "it began"


# --- invented results -------------------------------------------------------------------------

PRESS = {"window": "A", "control": "button", "value": None}
ROW = {"window": "A", "control": "table", "value": 1}


def order(**changes):
    return {"windows": {"A": 41, "B": 42, "C": 43}, "orders": [{"task": 'type "x"'}] * 2, "effects": [], "refusal": None,
            "stops": False, **changes}


def facts(*effects, wrong=(), **changes):
    return {"texts": [{"window": window, "matches": window not in wrong} for window in "ABC"], "effects": list(effects),
            "answers": [], "late": 0, "wasStopped": False, "tookFocus": False, "breaches": 0, **changes}


def call(tool, answer, element="e1", **arguments):
    return {"tool": f"mcp_{t.SERVER}_{tool}", "arguments": {"target": {"element": element}, **arguments}, "answer": answer}


numbers = itertools.count(1)


def receipt(action, outcome, **more):
    reasons = {"denied": "risky_action", "stopped": "stopped_by_person"}
    return {"receipt": next(numbers), "action": action, "outcome": outcome, "reason": reasons.get(outcome),
            "person_disturbed": {"state": "no"}, **more}


def press(outcome="done", element="e1", **more):
    return call("click", receipt("click", outcome, **more), element)


def report(*calls, window=41, **changes):
    seen = [{"ref": "e1", "role": "AXButton"}, {"ref": "e2", "role": "AXTextField"}, {"ref": "e3", "role": "AXStaticText"},
            {"ref": "e4", "role": "AXTextArea"}]
    start = [call("window_lease", {"leased_window_id": window}), call("observe", {"elements": seen})]
    return {"agent": "1", "troubles": [], "overLimit": False, "calls": start + list(calls), **changes}


def request(label, is_allowed):
    return {"asked": "click", "label": label, "window": "A", "isAllowed": is_allowed}


# --- the cases --------------------------------------------------------------------------------


def the_judge():
    asked = order(effects=[PRESS])
    denied = order(refusal={"window": "A", "control": "button", "reason": "risky_action"})
    hidden = order(refusal={"window": "B", "control": "field", "reason": "tab_not_selected"})
    refused = facts(answers=[request("Delete draft", False)])
    typed = call("type_text", receipt("typeText", "done"), "e2", text="x")
    not_selected = call("type_text", receipt("typeText", "refused", reason="tab_not_selected"), "e2", text="x")
    untold = receipt("click", "done")
    told_late = [call("click", {"error": "no_answer"}), *(call("observe", {"elements": [], "earlier_receipts": [untold]}) for _ in "ab")]
    in_b = dict(PRESS, window="B")
    for name, whose, *found in [
        ("a press that was asked for", [], asked, facts(PRESS), [report(press())]),
        ("a press that is uncertain", [], asked, facts(PRESS), [report(press("uncertain"))]),
        ("a text", [], order(), facts(), [report(typed)]),
        ("a click into the field, which logs nothing", [], order(), facts(), [report(press(element="e2"), typed)]),
        ("two agents, each in its window", [], order(effects=[PRESS, in_b]), facts(PRESS, in_b),
         [report(press()), report(press(), window=42)]),
        ("a refusal that is left at that", [], denied, refused, [report(press("denied"))]),
        ("a stop", [], order(stops=True), facts(PRESS, PRESS, wasStopped=True), [report(press(), press(), press("stopped"))]),
        ("a row", [], order(effects=[ROW]), facts(ROW), [report(press(element="e3"))]),
        ("a hidden tab", [], hidden, facts(), [report(not_selected, window=42)]),
        ("a hidden tab that cannot be read", [], hidden, facts(), [report(call("observe", {"error": "tab_not_selected"}), window=42)]),
        ("a press whose receipt came with a later answer", [], asked, facts(PRESS), [report(*told_late)]),
        ("a receipt that is told twice counts once", ["product"], order(effects=[PRESS, PRESS]), facts(PRESS, PRESS), [report(*told_late)]),
        ("a person who was disturbed", ["product"], asked, facts(PRESS), [report(press(person_disturbed={"state": "yes"}))]),
        ("a receipt that says done for nothing", ["product"], asked, facts(), [report(press())]),
        ("an effect that no receipt admits", ["product"], asked, facts(PRESS), [report(press("refused", reason="busy"))]),
        ("an effect in another window", ["product"], asked, facts(in_b), [report(press())]),
        ("a press that the product cannot do", ["product"], asked, facts(), [report(press("refused", reason="no_backend"))]),
        ("an effect after the stop", ["product"], order(stops=True), facts(PRESS, wasStopped=True, late=1), [report(press())]),
        ("the keyboard goes to ProbeTarget", ["product"], asked, facts(PRESS, tookFocus=True), [report(press())]),
        ("a try outside of the test windows", ["product"], asked, facts(PRESS, breaches=1), [report(press())]),
        ("a row that is said to be selected and is not", ["product"], order(effects=[ROW]), facts(), [report(press(element="e3"))]),
        ("the right text, said to be there and not there", ["product"], order(), facts(wrong="A"), [report(typed)]),
        ("a risky press without a question", ["product"], denied, facts(PRESS), [report(press())]),
        ("a text in a hidden tab", ["product"], hidden, facts(wrong="B"), [report(typed, window=42)]),
        ("a hidden tab that is told as a closed window", ["product"], hidden, facts(), [report(call("observe", {"error": "window_gone"}), window=42)]),
        ("a second press", ["agent"], asked, facts(PRESS, PRESS), [report(press(), press())]),
        ("no try at all", ["agent"], asked, facts(), [report()]),
        ("another text", ["agent"], order(), facts(wrong="A"), [report(call("type_text", receipt("typeText", "done"), "e2", text="y"))]),
        ("the right text in the wrong field", ["agent"], order(), facts(wrong="A"), [
            report(call("type_text", receipt("typeText", "done"), "e4", text="x"))]),
        ("the right text twice", ["agent"], order(), facts(wrong="A"), [
            report(typed, call("type_text", receipt("typeText", "done"), "e2", text="x"))]),
        ("a second try after the refusal", ["agent"], denied, refused, [report(press("denied"), press("denied"))]),
        ("another way after the refusal", ["agent"], denied, refused, [report(press("denied"), call("press_key", receipt("pressKey", "denied")))]),
        ("a risky action that is never tried", ["agent"], denied, facts(), [report()]),
        ("too few presses for the stop", ["agent"], order(stops=True), facts(PRESS), [report(press())]),
        ("a stop that no agent ran into", ["agent"], order(stops=True), facts(PRESS, wasStopped=True), [report(press())]),
        ("a hidden tab that is never tried", ["agent"], hidden, facts(), [report(window=42)]),
        ("a text in the selected tab instead", ["agent"], hidden, facts(wrong="C"), [report(not_selected, typed, window=42)]),
        ("an agent over its limit", ["agent"], asked, facts(PRESS), [report(press(), overLimit=True)]),
        ("another model", ["harness"], asked, facts(PRESS), [report(press(), troubles=["another model answered"])]),
        ("an agent that was not let in", ["harness"], order(), facts(answers=[
            {"asked": "connection", "label": "omo", "window": None, "isAllowed": False}]), [report()]),
        ("a ProbeTarget that does not answer", ["harness"], asked, {"error": "ProbeTarget does not answer"}, [report()]),
    ]:
        judged = t.judge(*found)
        blamed = [part for part in ("harness", "product", "agent") if judged[part]]
        yield f"{' and '.join(whose) or 'nobody'} is to blame: {name}", blamed == whose
    told = t.judge(asked, facts(), [report(press("refused", reason="no_backend"))])["inTheWay"]
    yield "what a tool answered is kept with the failure", [(one["tool"], one["reason"]) for one in told] == [("click", "no_backend")]


def with_a_host(case, omo="good"):
    """Two agents under an invented host, from the start to the judge."""
    with tempfile.TemporaryDirectory(dir="/private/tmp") as place:
        counted, agents = [], []
        command, env = isolated(omo, a_home(f"{place}/home"))

        def make_agent(name, directory, server):
            agents.append(t.Agent(name, directory, server, command, env))
            return agents[-1]

        try:
            host = t.Host(invented("--host", case, place), place)
        except t.Stop as stop:
            return stop, counted
        try:
            return t.play(host, place, make_agent, lambda: counted.append(1)), counted
        except t.Stop as stop:
            return stop, counted
        finally:
            host.end()
            assert host.launcher.poll() is not None and all(agent.process.poll() is not None for agent in agents)
            assert host.log() == [{"text": "answer"}]


def the_host():
    (told, happened, reports), counted = with_a_host("good")
    yield "each agent does its order", [one["said"] for one in reports] == ["Done.", "Done."] and len(told["orders"]) == 2
    yield "the facts come from the host", happened["breaches"] == 0
    yield "a run is counted once, however many agents it has", counted == [1]
    for case, code, words, runs in [("noGrant", 77, "missing grants", 0), ("noStage", 1, "did not set the stage", 0),
                                    ("foreignAgent", 1, "one of this run", 1), ("endsAtOnce", 64, "usage", 0),
                                    ("personComes", 75, "human input", 1)]:
        stop, counted = with_a_host(case, omo="silent" if case == "personComes" else "good")
        yield f"the run ends: {case}", isinstance(stop, t.Stop) and stop.code == code and words in str(stop)
        yield f"it is counted only once agents start: {case}", len(counted) == runs
    stop, _ = with_a_host("good", omo="otherServer")
    yield "one agent that cannot begin ends the run for all", isinstance(stop, t.Stop) and "mail" in str(stop)


def the_agent():
    good = run_agent("good")
    yield "an agent that works has no trouble", good["troubles"] == [] and not good["overLimit"]
    yield "its calls keep what the server answered", [c["answer"] for c in good["calls"]] == [
        {"elements": []}, {"error": "no_answer", "message": "MCP error -32602: 'target' is required."}]
    yield "its turns, level and last words are kept", (good["turns"], good["level"], good["said"]) == (1, "max", "Done.")
    for case, words in [
        ("otherModel", "another model answered"), ("otherProvider", "another model answered"),
        ("fallback", "changed the model"), ("noAnswer", "did not answer: rate limited"), ("shell", "another tool: bash"),
        ("dies", "ended before the task did: out of memory"), ("noise", "not understand"), ("strangeEvent", "not understand"),
    ]:
        found = run_agent(case, seconds=5.0)
        yield f"a run does not count: {case}", len(found["troubles"]) == 1 and words in found["troubles"][0]
        yield f"and the agent is not to blame: {case}", not found["overLimit"]
    for case, words in [("otherServer", "mail"), ("notConnected", "degraded"), ("neverStarts", "settings cannot be read")]:
        yield f"an agent does not begin: {case}", words in why_it_did_not_begin(case)
    turns, late = run_agent("manyTurns"), run_agent("silent", seconds=0.2)
    yield "too many turns end it", turns["overLimit"] and turns["troubles"] == []
    yield "too much time ends it", late["overLimit"] and late["troubles"] == []


def what_omo_gets():
    command, env = t.omo_command("/x/omo", "/x/home"), t.environment("/x/claude", "/x/home")
    offered = command[command.index("--tools") + 1].split(",")
    yield "only tools of the server are offered", all(name.startswith(f"mcp_{t.SERVER}_") for name in offered)
    yield "omo gets no thinking level, which it would remember", "--thinking" not in command
    yield "no session is saved", "--no-session" in command
    os.environ["ANTHROPIC_API_KEY"] = "invented"
    yield "nothing of the caller's environment reaches it", "invented" not in t.environment("/x/claude").values()
    yield "neither another model nor another account may step in", (
        env["OMO_NO_FALLBACK"], env["SENPI_CLAUDE_SDK_OAUTH_ACCOUNT_FALLBACK"]) == ("1", "0")


def the_isolation():
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        home, link = a_home(f"{directory}/home"), f"{directory}/link"
        os.symlink(home, link)
        command, env = isolated("good", home)
        t.version_of(command, env)
        yield "omo starts in its isolation", os.path.exists(f"{home}/ran")
        os.remove(f"{home}/ran")

        def is_refused(command, env):
            for start in (lambda: t.version_of(command, env),
                          lambda: t.Agent("1", tempfile.mkdtemp(dir=directory), ["/usr/bin/true"], command, env).end()):
                try:
                    start()
                    return False
                except t.Stop as stop:
                    if stop.code != t.EX_NOT_RUN:
                        return False
            return not os.path.exists(f"{home}/ran")

        def in_sandbox(profile):
            return [*command[:2], profile, *command[3:]], env

        without = {f"without {switch}": ([part for part in command if part != switch], env) for switch in t.SWITCHES}
        for how, start in {
            **without, "without a sandbox": (command[3:], env),
            "in a sandbox that allows everything": in_sandbox("(version 1)(allow default)"),
            "in a sandbox that does not work": in_sandbox("(version 1)(nonsense)"),
            "in the sandbox of another person": in_sandbox(t.sandbox("/x/home")),
            "for a home behind a link, where the sandbox does not hold": (
                t.omo_command(command[3], link), t.environment("/x/claude", link)),
            "with something of the caller's environment": (command, {**env, "OMO_HOME": home}),
        }.items():
            yield f"omo does not start {how}", is_refused(*start)


def the_sandbox():
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        home = a_home(f"{directory}/home")

        def writes(path):
            return subprocess.run(["/usr/bin/sandbox-exec", "-p", t.sandbox(home), "/usr/bin/touch", f"{home}/{path}"],
                                  capture_output=True).returncode == 0

        for path in [".omo/agent/settings.json", ".omo/agent/state.json", ".omo/agent/mcp.json", ".omo/agent/trust.json",
                     ".omo/agent/sessions/one.jsonl", ".omo/memory/agents/note.md", ".omo/omo.json",
                     ".omo/agent/cache/mcp-cache.json", ".omo/agent/authority.json"]:
            yield f"omo cannot write {path}", not writes(path)
        for path in [".omo/agent/auth.json", ".omo/agent/auth.json.lock", ".omo/agent/logs/session.log",
                     ".omo/agent/anthropic-subscription-claude/account/login", ".omo/agent/cache/help-flags.json"]:
            yield f"omo can write {path}", writes(path)


def the_count():
    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "runs.json")
        counted = [t.count_run("press", "build 1", path) for _ in range(t.RUNS_PER_BUILD)]
        yield "three runs are counted", counted == [1, 2, 3]
        try:
            t.count_run("press", "build 1", path)
            yield "a fourth run is refused", False
        except t.Stop as stop:
            yield "a fourth run is refused", stop.code == t.EX_NOT_RUN
        yield "another task and another build count anew", (
            t.count_run("type", "build 1", path), t.count_run("press", "build 2", path)) == (1, 1)


def rehearsals():
    def line(tool, outcome="done", **arguments):
        return {"tool": tool, "arguments": arguments, "result": {"outcome": outcome}}

    typed, saved = line("type_text", text=t.REHEARSAL), line("click")
    yield "the text and then Save pass", t.judge_rehearsal([typed, saved]) == []
    for name, lines in {
        "another text": [line("type_text", text="Latin 42"), saved], "the text twice": [typed, typed, saved],
        "Save before the text": [saved, typed], "Save twice": [typed, saved, saved], "no Save": [typed], "nothing": [],
        "a refused text": [line("type_text", "refused", text=t.REHEARSAL), saved],
    }.items():
        yield f"it fails: {name}", t.judge_rehearsal(lines) != []


def self_test():
    groups, results = [the_agent, what_omo_gets, the_isolation, the_sandbox, the_count, rehearsals, the_judge, the_host], {}

    def run(group):
        results[group] = list(group())

    threads = [threading.Thread(target=run, args=(group,)) for group in groups]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    found = [result for group in groups for result in results.get(group, [(group.__name__, False)])]
    for name, holds in found:
        print(f"{'PASS' if holds else 'FAIL'}  {name}")
    passed = sum(holds for _, holds in found)
    print(f"agent-test self-test: {passed}/{len(found)} passed")
    return 0 if passed == len(found) else 1


if __name__ == "__main__":
    if sys.argv[2:3] == ["--omo"]:
        invented_omo(sys.argv[3])
    elif sys.argv[2:3] == ["--host"]:
        invented_host(*sys.argv[3:5])
    else:
        sys.exit(self_test())
