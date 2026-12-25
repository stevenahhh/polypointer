"""The other end of `scripts/agent-test rehearse`: a small MCP server over stdio with tools named like those of
Polypointer and one window that exists only in memory. It appends every call to the file it is given, and that
file decides whether the agent did its task."""
import json
import sys

WINDOW = 7
TARGET = {"type": "object", "properties": {"element": {"type": "string", "description": "A ref from observe."}},
          "required": ["element"], "additionalProperties": False}


def tool(name, description, properties=None, required=()):
    schema = {"type": "object", "properties": properties or {}, "required": list(required), "additionalProperties": False}
    return {"name": name, "description": description, "inputSchema": schema}


TOOLS = [
    tool("windows_list", "Lists the windows you may lease."),
    tool("window_lease", "Reserves one window for you.", {"window_id": {"type": "integer"}}, ["window_id"]),
    tool("observe", "Reads the elements of your leased window. Pass an element's ref as 'element' in a target."),
    tool("click", "Clicks an element of your leased window.", {"target": TARGET}, ["target"]),
    tool("type_text", "Inserts text into an element of your leased window.",
         {"text": {"type": "string"}, "target": TARGET}, ["text", "target"]),
]


class Window:
    def __init__(self):
        self.leased, self.text, self.saved, self.receipts = False, "", None, 0

    def call(self, name, arguments):
        if name == "windows_list":
            return {"windows": [{"window_id": WINDOW, "app": "Notes", "title": "Rehearsal"}]}
        if name == "window_lease":
            self.leased = arguments["window_id"] == WINDOW
            return {"leased_window_id": WINDOW} if self.leased else {"error": "window_gone"}
        if not self.leased:
            return {"error": "lease_lost", "message": "Take a window with window_lease first."}
        if name == "observe":
            return {"elements": [
                {"ref": "e1", "role": "AXTextField", "label": "Name", "value": self.text},
                {"ref": "e2", "role": "AXButton", "label": "Save"},
                {"ref": "e3", "role": "AXStaticText", "value": f"Saved: {self.saved or 'nothing'}"},
            ]}
        self.receipts += 1
        element = arguments["target"]["element"]
        if (name, element) == ("type_text", "e1"):
            self.text += arguments["text"]
        elif (name, element) == ("click", "e2"):
            self.saved = self.text
        else:
            return {"receipt": self.receipts, "outcome": "refused", "reason": "stale_element"}
        return {"receipt": self.receipts, "outcome": "done"}


def main(path):
    window = Window()
    with open(path, "a", buffering=1) as log:
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            method, params, result = message["method"], message.get("params") or {}, None
            if method == "initialize":
                result = {"protocolVersion": params["protocolVersion"], "capabilities": {"tools": {}},
                          "serverInfo": {"name": "polypointer", "version": "0"},
                          "instructions": "Call windows_list, window_lease and observe, then act."}
            elif method == "tools/list":
                result = {"tools": TOOLS}
            elif method == "tools/call":
                found = window.call(params["name"], params.get("arguments") or {})
                log.write(json.dumps({"tool": params["name"], "arguments": params.get("arguments"), "result": found}) + "\n")
                result = {"content": [{"type": "text", "text": json.dumps(found)}], "structuredContent": found}
            answer = {"result": result} if result else {"error": {"code": -32601, "message": "unknown method"}}
            print(json.dumps({"jsonrpc": "2.0", "id": message["id"], **answer}), flush=True)


main(sys.argv[1])
