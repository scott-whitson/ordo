#!/usr/bin/env python3
"""A scripted MCP server for ordo's tests.

Run as: fake-mcp-server.py SCENARIO LOG

It speaks MCP over stdin and stdout, one JSON object per line, and does
only what SCENARIO says, so a test needs no real server.  Every message it
receives is appended to LOG as one JSON object per line.

SCENARIO is a JSON object:

    {
      "tools": [ {"name": "...", "description": "...", "inputSchema": {}} ],
      "initializeExit": 0,        # exit before answering initialize
      "initializeDelay": 0.0,     # seconds before answering initialize
      "toolsListExit": 0,         # exit before answering tools/list
      "toolsListDelay": 0.0,      # seconds before answering tools/list
      "toolsListError": true,     # answer tools/list with a JSON-RPC error
      "stderr": "text",           # write this to stderr at startup
      "defaultCall": {"text": "ok"},
      "calls": {"NAME": {"text": "..."}}
    }

A `calls` entry, or `defaultCall`, is one of

    {"text": "TEXT"}            answer content [{"type":"text","text":TEXT}]
    {"echo": true}              answer with the arguments as JSON text
    {"env": "NAME"}            answer with the value of environment NAME
    {"isError": true}           ... as an error result (with "text" or "echo")
    {"delay": SECONDS}          wait before answering
    {"exit": CODE}              exit instead of answering
    {"stderr": "TEXT"}          write TEXT to stderr, then answer
"""

import json
import os
import sys
import time
from typing import IO, Any


def load_scenario(path: str | None) -> dict[str, Any]:
    """Return the scenario object PATH names, or an empty one."""
    if path is None:
        return {}
    with open(path, encoding="utf-8") as handle:
        scenario: dict[str, Any] = json.load(handle)
    return scenario


def serve(scenario: dict[str, Any], log: IO[str] | None) -> None:
    """Answer the requests on stdin as SCENARIO says, logging each to LOG."""

    def emit(obj: dict[str, Any]) -> None:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

    def note(obj: dict[str, Any]) -> None:
        if log is not None:
            log.write(json.dumps(obj) + "\n")
            log.flush()

    def answer(mid: Any, result: dict[str, Any]) -> None:
        emit({"jsonrpc": "2.0", "id": mid, "result": result})

    def fail(mid: Any, code: int, message: str) -> None:
        emit({"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}})

    def complain(text: str) -> None:
        sys.stderr.write(text + "\n")
        sys.stderr.flush()

    if scenario.get("stderr"):
        complain(str(scenario["stderr"]))

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg: dict[str, Any] = json.loads(line)
        except ValueError:
            note({"junk": line})
            continue
        note(msg)
        method = msg.get("method")
        mid = msg.get("id")
        if mid is None:
            continue                      # a notification: nothing to answer
        if method == "initialize":
            if "initializeExit" in scenario:
                sys.exit(scenario["initializeExit"])
            time.sleep(float(scenario.get("initializeDelay", 0)))
            answer(mid, {"protocolVersion": scenario.get("protocolVersion", "2024-11-05"),
                         "capabilities": {"tools": {}},
                         "serverInfo": {"name": "fake", "version": "0"}})
        elif method == "ping":
            answer(mid, {})
        elif method == "tools/list":
            if "toolsListExit" in scenario:
                sys.exit(scenario["toolsListExit"])
            time.sleep(float(scenario.get("toolsListDelay", 0)))
            if scenario.get("toolsListError"):
                fail(mid, -32603, "no tools for you")
            else:
                answer(mid, {"tools": scenario.get("tools", [])})
        elif method == "tools/call":
            params: dict[str, Any] = msg.get("params") or {}
            spec: Any = (scenario.get("calls") or {}).get(params.get("name"))
            if spec is None:
                spec = scenario.get("defaultCall") or {"text": "ok"}
            if spec.get("stderr"):
                complain(str(spec["stderr"]))
            time.sleep(float(spec.get("delay", 0)))
            if "exit" in spec:
                sys.exit(spec["exit"])
            if spec.get("env"):
                text = os.environ.get(str(spec["env"]), "")
            elif spec.get("echo"):
                text = json.dumps(params.get("arguments"))
            else:
                text = str(spec.get("text", "ok"))
            result: dict[str, Any] = {"content": [{"type": "text", "text": text}]}
            if spec.get("isError"):
                result["isError"] = True
            answer(mid, result)
        else:
            fail(mid, -32601, f"unknown method {method}")


def main() -> None:
    scenario = load_scenario(sys.argv[1] if len(sys.argv) > 1 else None)
    if len(sys.argv) > 2:
        with open(sys.argv[2], "a", encoding="utf-8") as log:
            serve(scenario, log)
    else:
        serve(scenario, None)


if __name__ == "__main__":
    main()
