"""End-to-end TDD tests for godot-tx TCP server and stdio MCP server.

Boots a real headless Godot 4.7.2 process running the Escape Room scene,
then verifies:
1. Direct TCP JSON protocol (ping, tx_save, tx_set, tx_step, tx_diff, tx_restore, tx_list, tx_drop)
2. Standard MCP JSON-RPC 2.0 over stdio (initialize, tools/list, tools/call)
"""

from __future__ import annotations

import json
import socket
import subprocess
import time
import unittest
from pathlib import Path

GODOT_EXE = r"E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe"
ESCAPE_GAME_DIR = r"E:\Gemini\workspace\ai-game-pipeline\game"
TX_SERVER_RUNNER = r"E:\Gemini\workspace\godot-tx\addons\godot_tx\tx_headless_runner.gd"
MCP_SCRIPT = r"E:\Gemini\workspace\godot-tx\mcp\godot_tx_mcp.py"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _send_cmd(port: int, payload: dict, timeout: float = 5.0) -> dict:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as sock:
        sock.settimeout(timeout)
        sock.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8").strip())


class TestGodotTxMcpE2E(unittest.TestCase):
    def test_files_exist(self) -> None:
        self.assertTrue(Path(TX_SERVER_RUNNER).exists(), "tx_headless_runner.gd missing")
        self.assertTrue(Path(MCP_SCRIPT).exists(), "godot_tx_mcp.py missing")

    def test_live_tcp_and_mcp_stdio(self) -> None:
        if not Path(TX_SERVER_RUNNER).exists() or not Path(MCP_SCRIPT).exists():
            self.fail("Server/MCP files not implemented yet (RED)")

        port = _free_port()
        godot_proc = subprocess.Popen(
            [
                GODOT_EXE,
                "--headless",
                "--fixed-fps",
                "60",
                "--path",
                ESCAPE_GAME_DIR,
                "--script",
                TX_SERVER_RUNNER,
                "--",
                "--tx-scene",
                "res://scenes/main.tscn",
                "--tx-port",
                str(port),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            # Wait for Godot to print GODOT_TX_READY (deterministic, zero wasted retries)
            ready = False
            assert godot_proc.stdout is not None
            deadline = time.time() + 10.0
            while time.time() < deadline:
                line = godot_proc.stdout.readline()
                if "GODOT_TX_READY:" in line:
                    ready = True
                    break
                if godot_proc.poll() is not None:
                    break
            if not ready:
                err_txt = godot_proc.stderr.read() if godot_proc.stderr else ""
                self.fail(f"Godot tx TCP server did not become ready. stderr={err_txt}")

            pong = _send_cmd(port, {"cmd": "ping"}, timeout=3.0)
            self.assertTrue(pong.get("ok"), pong)

            # 1. Direct TCP: save -> mutate (pick key via teleport + step) -> diff -> restore
            r_save = _send_cmd(port, {"cmd": "tx_save", "id": "mcp_cp0"})
            self.assertTrue(r_save.get("ok"), r_save)

            r_set = _send_cmd(port, {"cmd": "tx_set", "path": "Player", "prop": "position", "value": [-3.5, 0.9, -3.5]})
            self.assertTrue(r_set.get("ok"), r_set)

            r_step = _send_cmd(port, {"cmd": "tx_step", "ticks": 4})
            self.assertTrue(r_step.get("ok"), r_step)

            r_diff = _send_cmd(port, {"cmd": "tx_diff", "id": "mcp_cp0"})
            self.assertTrue(r_diff.get("ok"), r_diff)
            self.assertIn("Player", r_diff["changed"], r_diff)
            self.assertTrue(r_diff["changed"]["Player"].get("has_key", {}).get("to") is True, r_diff)

            r_restore = _send_cmd(port, {"cmd": "tx_restore", "id": "mcp_cp0"})
            self.assertTrue(r_restore.get("ok"), r_restore)

            r_diff_clean = _send_cmd(port, {"cmd": "tx_diff", "id": "mcp_cp0"})
            self.assertFalse(r_diff_clean["changed"].get("Player", {}).get("has_key"), r_diff_clean)

            r_bad = _send_cmd(port, {"cmd": "tx_restore", "id": "nonexistent"})
            self.assertFalse(r_bad.get("ok"))
            self.assertEqual(r_bad.get("error"), "ERR_CHECKPOINT_NOT_FOUND")

            # 2. Standard MCP JSON-RPC 2.0 over stdio
            mcp_proc = subprocess.Popen(
                ["python", MCP_SCRIPT, "--stdio", "--port", str(port)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                assert mcp_proc.stdin and mcp_proc.stdout
                reqs = [
                    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
                    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "tx_list", "arguments": {}}},
                    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "tx_drop", "arguments": {"id": "mcp_cp0"}}},
                ]
                responses = []
                for req in reqs:
                    mcp_proc.stdin.write(json.dumps(req) + "\n")
                    mcp_proc.stdin.flush()
                    line = mcp_proc.stdout.readline()
                    responses.append(json.loads(line))

                self.assertEqual(responses[0]["result"]["serverInfo"]["name"], "godot-tx")
                tool_names = {t["name"] for t in responses[1]["result"]["tools"]}
                self.assertTrue({"tx_save", "tx_restore", "tx_diff", "tx_list", "tx_drop", "tx_step", "tx_set"}.issubset(tool_names))

                list_payload = json.loads(responses[2]["result"]["content"][0]["text"])
                self.assertIn("mcp_cp0", list_payload["checkpoints"])

                drop_payload = json.loads(responses[3]["result"]["content"][0]["text"])
                self.assertTrue(drop_payload["ok"])
            finally:
                mcp_proc.terminate()
                mcp_proc.wait(timeout=3)

            _send_cmd(port, {"cmd": "tx_quit"})
        finally:
            if godot_proc.poll() is None:
                godot_proc.terminate()
                godot_proc.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
