"""TDD tests for zero-contract event-driven `tx_run_until`.

Verifies that ANY unmodified Godot 4 game can be driven by spatial/state/stuck
interrupts (NO game-specific tx_contract.json required!):
  1. `prop_changed`: wakes immediately when Player.hp drops (e.g. spike trap / axe).
  2. `near_node`: wakes immediately when Player enters radius around PendulumAxe.
  3. `stuck`: wakes immediately when holding a key into a wall with no displacement.
  4. MCP stdio exposes `tx_run_until`.
"""

from __future__ import annotations

import json
import socket
import subprocess
import time
import unittest

GODOT_EXE = r"E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe"
ESCAPE_GAME_DIR = r"E:\Gemini\workspace\ai-game-pipeline\game"
TX_RUNNER = r"E:\Gemini\workspace\godot-tx\addons\godot_tx\tx_headless_runner.gd"
MCP_SCRIPT = r"E:\Gemini\workspace\godot-tx\mcp\godot_tx_mcp.py"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _send(port: int, payload: dict, timeout: float = 8.0) -> dict:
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


class TestTxRunUntil(unittest.TestCase):
    def test_zero_contract_interrupts_and_mcp_tool(self) -> None:
        port = _free_port()
        proc = subprocess.Popen(
            [
                GODOT_EXE,
                "--headless",
                "--fixed-fps",
                "60",
                "--path",
                ESCAPE_GAME_DIR,
                "--script",
                TX_RUNNER,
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
            assert proc.stdout is not None
            ready = False
            deadline = time.time() + 10.0
            while time.time() < deadline:
                if "GODOT_TX_READY:" in proc.stdout.readline():
                    ready = True
                    break
            self.assertTrue(ready, "Godot tx server did not start")

            # 1. `stuck`: spawn at (-4, 4), hold 'A' straight into West wall (x=-6)
            _send(port, {"cmd": "tx_save", "id": "u0"})
            r_stuck = _send(
                port,
                {
                    "cmd": "tx_run_until",
                    "keys": ["A"],
                    "max_ticks": 180,
                    "wake_on": [{"type": "stuck", "path": "Player", "min_dist": 0.05, "ticks": 20}],
                    "checkpoint_id": "u0",
                },
            )
            self.assertTrue(r_stuck.get("ok"), r_stuck)
            self.assertEqual(r_stuck.get("wake_reason", {}).get("type"), "stuck", r_stuck)
            self.assertLess(r_stuck.get("ticks_elapsed", 999), 120, r_stuck)
            self.assertIn("diff", r_stuck)

            # 2. `near_node`: restore spawn, put player north corridor east of axe, walk West until within 2.0m
            _send(port, {"cmd": "tx_restore", "id": "u0"})
            _send(port, {"cmd": "tx_set", "path": "Player", "prop": "position", "value": [4.5, 0.9, -3.6]})
            _send(port, {"cmd": "tx_save", "id": "axe_start"})
            r_near = _send(
                port,
                {
                    "cmd": "tx_run_until",
                    "keys": ["A"],
                    "max_ticks": 180,
                    "wake_on": [{"type": "near_node", "path": "Player", "target": "PendulumAxe", "radius": 2.0}],
                    "checkpoint_id": "axe_start",
                },
            )
            self.assertTrue(r_near.get("ok"), r_near)
            self.assertEqual(r_near.get("wake_reason", {}).get("type"), "near_node", r_near)
            self.assertLess(r_near.get("ticks_elapsed", 999), 120, r_near)

            # 3. `prop_changed`: continue holding 'A' past the swinging axe with hp=3 -> wakes on trap/axe damage or timeout
            _send(port, {"cmd": "tx_set", "path": "Player", "prop": "position", "value": [3.2, 0.5, 1.5]})
            _send(port, {"cmd": "tx_save", "id": "trap_start"})
            r_hp = _send(
                port,
                {
                    "cmd": "tx_run_until",
                    "keys": ["W"],
                    "max_ticks": 120,
                    "wake_on": [{"type": "prop_changed", "path": "Player", "prop": "hp"}],
                    "checkpoint_id": "trap_start",
                },
            )
            self.assertTrue(r_hp.get("ok"), r_hp)
            self.assertEqual(r_hp.get("wake_reason", {}).get("type"), "prop_changed", r_hp)
            self.assertEqual(r_hp.get("wake_reason", {}).get("prop"), "hp", r_hp)
            self.assertLess(r_hp.get("ticks_elapsed", 999), 60, r_hp)

            # 4. MCP stdio advertises tx_run_until
            mcp_proc = subprocess.Popen(
                ["python", MCP_SCRIPT, "--stdio", "--port", str(port)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                assert mcp_proc.stdin and mcp_proc.stdout
                mcp_proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}) + "\n")
                mcp_proc.stdin.flush()
                resp = json.loads(mcp_proc.stdout.readline())
                names = {t["name"] for t in resp["result"]["tools"]}
                self.assertIn("tx_run_until", names)
            finally:
                mcp_proc.terminate()
                mcp_proc.wait(timeout=3)
                for s in (mcp_proc.stdin, mcp_proc.stdout, mcp_proc.stderr):
                    if s:
                        s.close()

            _send(port, {"cmd": "tx_quit"})
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)
            for s in (proc.stdout, proc.stderr):
                if s:
                    s.close()


if __name__ == "__main__":
    unittest.main()
