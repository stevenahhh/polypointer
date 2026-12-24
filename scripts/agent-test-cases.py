"""The cases of `scripts/agent-test --self-test`. An invented omo speaks its RPC mode here, so no case asks a model.
usage: agent-test-cases.py AGENT-TEST"""
import importlib.machinery
import importlib.util
import json
import os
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


def run_agent(case, seconds=20.0, turns=10):
    with tempfile.TemporaryDirectory() as directory:
        command = [sys.executable, "-I", "-B", os.path.abspath(__file__), sys.argv[1], "--omo", case]
        agent = t.Agent("1", directory, ["/usr/bin/true"], command, {"PATH": "/usr/bin:/bin"})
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


# --- the cases --------------------------------------------------------------------------------


def the_agent():
    good = run_agent("good")
    yield "an agent that works has no trouble", good["troubles"] == [] and not good["overLimit"]
    yield "its calls keep what the server answered", [c["answer"] for c in good["calls"]] == [
        {"elements": []}, {"error": "no_answer", "message": "MCP error -32602: 'target' is required."}]
    yield "its turns, level and last words are kept", (good["turns"], good["level"], good["said"]) == (1, "max", "Done.")
    for case, words in [
        ("otherModel", "another model answered"), ("otherProvider", "another model answered"),
        ("fallback", "changed the model"), ("noAnswer", "did not answer: rate limited"), ("shell", "another tool: bash"),
        ("dies", "ended before the task did: out of memory"),
    ]:
        yield f"a run does not count: {case}", any(words in trouble for trouble in run_agent(case)["troubles"])
    for case, words in [("otherServer", "mail"), ("notConnected", "degraded"), ("neverStarts", "settings cannot be read")]:
        yield f"an agent does not begin: {case}", words in why_it_did_not_begin(case)
    turns, late = run_agent("manyTurns"), run_agent("silent", seconds=0.2)
    yield "too many turns end it", turns["overLimit"] and turns["troubles"] == []
    yield "too much time ends it", late["overLimit"] and late["troubles"] == []


def what_omo_gets():
    command, env = t.omo_command("/x/omo", "/Users/someone"), t.environment("/x/claude", "/Users/someone")
    offered = command[command.index("--tools") + 1].split(",")
    yield "only tools of the server are offered", all(name.startswith(f"mcp_{t.SERVER}_") for name in offered)
    yield "omo gets no thinking level, which it would remember", "--thinking" not in command
    yield "no session is saved", "--no-session" in command
    os.environ["ANTHROPIC_API_KEY"] = "invented"
    yield "nothing of the caller's environment reaches it", "invented" not in t.environment("/x/claude").values()
    yield "neither another model nor another account may step in", (
        env["OMO_NO_FALLBACK"], env["SENPI_CLAUDE_SDK_OAUTH_ACCOUNT_FALLBACK"]) == ("1", "0")


def the_sandbox():
    with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
        for directory in ["sessions", "anthropic-subscription-claude/account", "logs", "cache", "runtime"]:
            os.makedirs(f"{home}/.omo/agent/{directory}")
        os.makedirs(f"{home}/.omo/memory/agents")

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
    groups, results = [the_agent, what_omo_gets, the_sandbox, the_count, rehearsals], {}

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
    else:
        sys.exit(self_test())
