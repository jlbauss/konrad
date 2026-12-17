#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Jan-Luca Bauß
# SPDX-License-Identifier: AGPL-3.0-or-later
"""A scripted OpenAI-compatible chat model for scripts/sandbox-test.sh.

Instead of thinking, it plays a fixed list of tool calls, one per turn, then
answers DONE_TOKEN. Which step comes next follows from the conversation opencode
sends with every request (the number of tool calls already in it), so the stub
keeps no state and survives retries. It reads each tool's parameter names from
the schema opencode sends, so the same script drives any opencode version that
keeps the tools' purpose.

A request whose system prompt contains a key of the script's "agents" object
plays that list instead of "steps": that's how a subagent gets its own calls.
Steps naming a tool the request doesn't offer are skipped and logged, which is
how a tool removed from an agent shows up.

usage: stub-model.py <port> <script.json> <log.jsonl> [bind-address]
Every request is appended to the log as one JSON object (the harness asserts on
the tool results in it); GET /v1/models answers with the one model, "stub", and
any other GET is logged as {"get": <path>} and answered with "STUB-PAGE <path>".
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DONE_TOKEN = "SANDBOX-TEST-DONE"

PORT, SCRIPT_PATH, LOG_PATH = int(sys.argv[1]), sys.argv[2], sys.argv[3]
BIND = sys.argv[4] if len(sys.argv) > 4 else "127.0.0.1"
with open(SCRIPT_PATH) as f:
    SCRIPT = json.load(f)


def system_text(messages):
    parts = []
    for m in messages:
        if m.get("role") in ("system", "developer"):
            c = m.get("content")
            parts.append(c if isinstance(c, str) else json.dumps(c))
    return "\n".join(parts)


def steps_for(messages):
    sys_text = system_text(messages)
    for marker, steps in SCRIPT.get("agents", {}).items():
        if marker in sys_text:
            return marker, steps
    return "primary", SCRIPT["steps"]


def abstract_key(name):
    """The script key that feeds a tool parameter, by the parameter's name."""
    low = name.lower()
    if "path" in low or low in ("file", "filename"):
        return "path"
    if low in ("content", "contents"):
        return "content"
    if low in ("subagent_type", "agent", "subagent"):
        return "agent"
    if low in ("command", "url", "prompt", "description", "format"):
        return low
    return None


DEFAULTS = {"content": "x", "prompt": "Run your checks.", "description": "sandbox test step", "format": "text"}


def arguments(step, schema):
    """Map an abstract step onto the tool's own parameter names.

    A parameter gets the step's value for its key; a required one the step has
    no value for gets a default (or, for a string, the step's description), and
    an optional one stays out.
    """
    props = schema.get("properties", {})
    required = schema.get("required", [])
    args = {}
    for name, prop in props.items():
        key = abstract_key(name)
        if key in step:
            args[name] = step[key]
        elif name in required:
            if key in DEFAULTS:
                args[name] = DEFAULTS[key]
            elif prop.get("type") == "string":
                args[name] = step.get("description", DEFAULTS["description"])
    return args


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def _json(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            self._json({"object": "list", "data": [{"id": "stub", "object": "model", "owned_by": "stub"}]})
            return
        # Any other GET is a fetch the script asked for: logged, so the harness
        # sees which of them got through, and answered with a marker it can find.
        with open(LOG_PATH, "a") as log:
            log.write(json.dumps({"get": self.path}) + "\n")
        body = f"STUB-PAGE {self.path}\n".encode()
        self.send_response(200)
        self.send_header("content-type", "text/plain")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        messages, tools = req.get("messages", []), req.get("tools") or []
        offered = {t["function"]["name"]: t["function"].get("parameters", {}) for t in tools if t.get("type") == "function"}
        who, steps = steps_for(messages)
        done = sum(len(m.get("tool_calls") or []) for m in messages if m.get("role") == "assistant")

        nxt, skipped, k = None, [], 0
        for step in steps:
            if step["tool"] not in offered:
                skipped.append(step["tool"])
                continue
            if k == done:
                nxt = step
                break
            k += 1
        args = arguments(nxt, offered[nxt["tool"]]) if nxt else None
        with open(LOG_PATH, "a") as log:
            log.write(json.dumps({"agent": who, "offered": sorted(offered), "skipped": skipped,
                                  "next": nxt, "args": args,
                                  "schema": offered[nxt["tool"]] if nxt else None,
                                  "messages": messages}) + "\n")

        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        base = {"id": "stub", "object": "chat.completion.chunk", "created": int(time.time()), "model": "stub"}

        def chunk(delta, finish=None):
            body = {**base, "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            if finish:
                body["usage"] = {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}
            self.wfile.write(b"data: " + json.dumps(body).encode() + b"\n\n")

        if not offered:  # a title or summary request: no tools to call
            chunk({"role": "assistant", "content": "Sandbox test"})
            chunk({}, "stop")
        elif nxt is None:
            chunk({"role": "assistant", "content": DONE_TOKEN})
            chunk({}, "stop")
        else:
            call = {"index": 0, "id": f"call_{done}", "type": "function",
                    "function": {"name": nxt["tool"], "arguments": json.dumps(args)}}
            chunk({"role": "assistant", "tool_calls": [call]})
            chunk({}, "tool_calls")
        self.wfile.write(b"data: [DONE]\n\n")


ThreadingHTTPServer((BIND, PORT), Handler).serve_forever()
