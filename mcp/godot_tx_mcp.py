"""Zero-dependency Python CLI + standard MCP stdio server for godot-tx.

Connects to a running Godot 4 instance executing `addons/godot_tx/tx_headless_runner.gd`
over localhost TCP JSON and exposes clean runtime transaction tools to any AI agent:
  - tx_save(id)
  - tx_restore(id)
  - tx_diff(id)
  - tx_list()
  - tx_drop(id)
  - tx_step(ticks)
  - tx_set(path, prop, value)

Usage:
  MCP stdio mode:  python godot_tx_mcp.py --stdio --port 19470
  CLI mode:        python godot_tx_mcp.py --port 19470 save cp0
"""

from __future__ import annotations

import argparse
import json
import socket
import sys
from typing import Any

TOOLS: list[dict[str, Any]] = [
    {
        "name": "tx_save",
        "description": "Save a runtime checkpoint of the running Godot scene tree, physics velocities, script vars, and RNG state.",
        "inputSchema": {
            "type": "object",
            "properties": {"id": {"type": "string", "description": "Checkpoint identifier"}},
            "required": ["id"],
        },
    },
    {
        "name": "tx_restore",
        "description": "Roll the running Godot scene back to a saved checkpoint, removing newly spawned nodes and resurrecting deleted scene nodes.",
        "inputSchema": {
            "type": "object",
            "properties": {"id": {"type": "string", "description": "Checkpoint identifier"}},
            "required": ["id"],
        },
    },
    {
        "name": "tx_diff",
        "description": "Return a compact JSON diff containing only mutated properties, added nodes, and removed nodes since the checkpoint.",
        "inputSchema": {
            "type": "object",
            "properties": {"id": {"type": "string", "description": "Checkpoint identifier"}},
            "required": ["id"],
        },
    },
    {
        "name": "tx_audit_ux",
        "description": "Compare current state vs checkpoint and emit UX_SILENT_STATE_CHANGE warnings if gameplay state changed with zero visible UI/Control feedback.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "string", "description": "Checkpoint identifier"},
                "state_keys": {"type": "array", "items": {"type": "string"}, "description": "Optional list of gameplay state field names to monitor"},
            },
            "required": ["id"],
        },
    },
    {
        "name": "tx_list",
        "description": "List all active checkpoint identifiers.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "tx_drop",
        "description": "Delete a saved checkpoint to free memory.",
        "inputSchema": {
            "type": "object",
            "properties": {"id": {"type": "string"}},
            "required": ["id"],
        },
    },
    {
        "name": "tx_step",
        "description": "Advance the frozen Godot simulation by an exact number of fixed physics ticks, then freeze again.",
        "inputSchema": {
            "type": "object",
            "properties": {"ticks": {"type": "integer", "minimum": 1}},
            "required": ["ticks"],
        },
    },
    {
        "name": "tx_set",
        "description": "Set a property on a node (supports Vector2/Vector3 JSON arrays) for scenario setup or intervention.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "prop": {"type": "string"},
                "value": {},
            },
            "required": ["path", "prop", "value"],
        },
    },
    {
        "name": "tx_run_until",
        "description": "Zero-contract event-driven execution: hold optional keys/actions at 60Hz until any wake_on interrupt fires (prop_changed, near_node, stuck) or max_ticks is reached, then freeze and return wake_reason + compact tx_diff + tx_audit_ux.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "keys": {"type": "array", "items": {"type": "string"}},
                "actions": {"type": "array", "items": {"type": "string"}},
                "max_ticks": {"type": "integer", "minimum": 1},
                "checkpoint_id": {"type": "string", "description": "Optional checkpoint id to attach diff and ux_audit on wake"},
                "wake_on": {
                    "type": "array",
                    "items": {"type": "object"},
                    "description": "Interrupt rules: {type:'prop_changed',path,prop} | {type:'near_node',path,target,radius,mode} | {type:'stuck',path,min_dist,ticks}",
                },
            },
            "required": ["max_ticks", "wake_on"],
        },
    },
    {
        "name": "tx_input",
        "description": "Hold real keyboard keys (e.g. ['D'], ['W','SPACE']) and/or Godot InputMap actions for N fixed physics ticks, then release cleanly and freeze again.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "keys": {"type": "array", "items": {"type": "string"}, "description": "Key names such as W, A, S, D, SPACE, UP, DOWN, LEFT, RIGHT"},
                "actions": {"type": "array", "items": {"type": "string"}, "description": "Optional Godot InputMap action names"},
                "ticks": {"type": "integer", "minimum": 1, "description": "Physics ticks to hold the input(s)"},
            },
            "required": ["ticks"],
        },
    },
]


def send_tx(host: str, port: int, payload: dict[str, Any], timeout: float = 10.0) -> dict[str, Any]:
    with socket.create_connection((host, port), timeout=timeout) as sock:
        sock.settimeout(timeout)
        sock.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                break
            buf += chunk
        if not buf:
            return {"ok": False, "error": "ERR_EMPTY_RESPONSE"}
        return json.loads(buf.decode("utf-8").strip())


def run_mcp_stdio(host: str, port: int) -> None:
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue

        req_id = req.get("id")
        method = req.get("method", "")
        params = req.get("params") or {}

        if method == "notifications/initialized":
            continue
        if method == "initialize":
            resp = {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "godot-tx", "version": "0.3.0"},
                },
            }
        elif method == "tools/list":
            resp = {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}
        elif method == "tools/call":
            name = params.get("name", "")
            args = params.get("arguments") or {}
            payload = {"cmd": name, **args}
            try:
                result = send_tx(host, port, payload)
                resp = {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": json.dumps(result)}],
                        "isError": not bool(result.get("ok", False)),
                    },
                }
            except OSError as exc:
                resp = {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": json.dumps({"ok": False, "error": "ERR_CONNECTION", "detail": str(exc)})}],
                        "isError": True,
                    },
                }
        else:
            resp = {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            }

        sys.stdout.write(json.dumps(resp) + "\n")
        sys.stdout.flush()


def main() -> None:
    parser = argparse.ArgumentParser(description="godot-tx CLI & MCP stdio server")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=19470)
    parser.add_argument("--stdio", action="store_true", help="Run as MCP JSON-RPC 2.0 stdio server")
    parser.add_argument("action", nargs="?", help="CLI action: ping|save|restore|diff|list|drop|step|quit")
    parser.add_argument("arg", nargs="?", help="Checkpoint id or tick count")
    args = parser.parse_args()

    if args.stdio:
        run_mcp_stdio(args.host, args.port)
        return

    cmd_map = {
        "ping": {"cmd": "ping"},
        "list": {"cmd": "tx_list"},
        "quit": {"cmd": "tx_quit"},
        "save": {"cmd": "tx_save", "id": args.arg or "cp0"},
        "restore": {"cmd": "tx_restore", "id": args.arg or "cp0"},
        "diff": {"cmd": "tx_diff", "id": args.arg or "cp0"},
        "drop": {"cmd": "tx_drop", "id": args.arg or "cp0"},
        "step": {"cmd": "tx_step", "ticks": int(args.arg or "1")},
    }
    if args.action not in cmd_map:
        parser.error("Provide --stdio or a valid CLI action")
    print(json.dumps(send_tx(args.host, args.port, cmd_map[args.action]), indent=2))


if __name__ == "__main__":
    main()
