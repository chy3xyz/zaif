#!/usr/bin/env python3
"""A tiny stdio MCP server for the offline smoke suite.

It speaks newline-delimited JSON-RPC 2.0 on stdin/stdout: the initialize
handshake, tools/list (echo, fail and env) and tools/call. "fail" answers
with isError, "env" returns the MCP_FAKE_GREETING the client passed in its
env, and an unknown tool is a JSON-RPC error. No network, no third-party
modules.
"""
import json
import os
import sys

PROTOCOL = "2025-06-18"


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def result(request_id, value):
    send({"jsonrpc": "2.0", "id": request_id, "result": value})


def error(request_id, code, message):
    send({"jsonrpc": "2.0", "id": request_id, "error": {"code": code, "message": message}})


def tools():
    return [
        {
            "name": "echo",
            "description": "Echo the text argument back.",
            "inputSchema": {
                "type": "object",
                "properties": {"text": {"type": "string"}},
                "required": ["text"],
            },
        },
        {
            "name": "fail",
            "description": "Return a tool result with isError true.",
            "inputSchema": {"type": "object", "properties": {}},
        },
        {
            "name": "env",
            "description": "Return the MCP_FAKE_GREETING from the server environment.",
            "inputSchema": {"type": "object", "properties": {}},
        },
    ]


def tool_result(text, is_error=False):
    return {"content": [{"type": "text", "text": text}], "isError": is_error}


def main():
    greeting = os.environ.get("MCP_FAKE_GREETING", "")
    initialized = False
    for line in sys.stdin:
        if not line.strip():
            continue
        try:
            message = json.loads(line)
        except ValueError:
            continue
        method = message.get("method")
        request_id = message.get("id")
        params = message.get("params") or {}
        if method == "initialize":
            if not params.get("protocolVersion") or not isinstance(params.get("clientInfo"), dict):
                error(request_id, -32602, "initialize needs protocolVersion and clientInfo")
                continue
            result(request_id, {
                "protocolVersion": PROTOCOL,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake-mcp", "version": "1.0"},
            })
        elif method == "notifications/initialized":
            initialized = True
        elif method == "tools/list":
            if not initialized:
                error(request_id, -32600, "tools/list before notifications/initialized")
                continue
            result(request_id, {"tools": tools()})
        elif method == "tools/call":
            name = params.get("name")
            arguments = params.get("arguments") or {}
            if name == "echo":
                result(request_id, tool_result("echo: " + str(arguments.get("text", ""))))
            elif name == "fail":
                result(request_id, tool_result("boom from fake_mcp", True))
            elif name == "env":
                result(request_id, tool_result("greeting: " + greeting))
            else:
                error(request_id, -32602, "Unknown tool: %s" % name)
        elif method == "ping":
            result(request_id, {})
        elif request_id is not None:
            error(request_id, -32601, "Method not found: %s" % method)


if __name__ == "__main__":
    main()
