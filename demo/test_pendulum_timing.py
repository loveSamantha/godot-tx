"""Demonstrates how godot-tx solves continuous real-time timing hazards for AI agents.

The player stands right east of the swinging pendulum axe (x=1.5, z=-3.6).
Without teleporting, the agent searches wait-timing windows using ONLY:
  - tx_save / tx_restore (exact pendulum phase rollback!)
  - tx_step (wait while the axe swings)
  - tx_input(keys=['A'], ticks=40) (real sustained keyboard hold)
  - tx_diff (compact state change inspection)
"""

from __future__ import annotations

import json
import socket
import subprocess
import time

GODOT_EXE = r"E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe"
ESCAPE_GAME_DIR = r"E:\Gemini\workspace\ai-game-pipeline\game"
TX_RUNNER = r"E:\Gemini\workspace\godot-tx\addons\godot_tx\tx_headless_runner.gd"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _send(port: int, payload: dict) -> dict:
    with socket.create_connection(("127.0.0.1", port), timeout=5.0) as sock:
        sock.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8").strip())


def main() -> None:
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
        deadline = time.time() + 10.0
        ready = False
        while time.time() < deadline:
            if "GODOT_TX_READY:" in proc.stdout.readline():
                ready = True
                break
        if not ready:
            raise RuntimeError("Godot tx server did not start")

        # Set up starting stance just east of the swinging axe (x=1.5, z=-3.6)
        _send(port, {"cmd": "tx_set", "path": "Player", "prop": "position", "value": [1.5, 0.9, -3.6]})
        _send(port, {"cmd": "tx_set", "path": ".", "prop": "pendulum_time", "value": 0.0})
        _send(port, {"cmd": "tx_save", "id": "pre_axe"})

        print("=== Swinging Pendulum Axe — Real Key-Hold Timing Search via godot-tx ===")
        safe_windows = []
        hit_windows = []
        for wait_ticks in range(0, 96, 8):
            _send(port, {"cmd": "tx_restore", "id": "pre_axe"})
            if wait_ticks > 0:
                _send(port, {"cmd": "tx_step", "ticks": wait_ticks})
            # Sustained real keyboard hold: 'A' (west) for 40 ticks (~0.67s, ~3.67m)
            _send(port, {"cmd": "tx_input", "keys": ["A"], "ticks": 40})
            diff = _send(port, {"cmd": "tx_diff", "id": "pre_axe"})
            pdiff = diff["changed"].get("Player", {})
            hp_entry = pdiff.get("hp")
            hp_after = hp_entry["to"] if hp_entry else 3
            pos_after = pdiff.get("position", {}).get("to", [1.5, 0.9, -3.6])
            outcome = "HIT!" if hp_after < 3 else "SAFE"
            if outcome == "SAFE":
                safe_windows.append(wait_ticks)
            else:
                hit_windows.append(wait_ticks)
            print(
                f"  wait={wait_ticks:2d} ticks ({wait_ticks/60:.2f}s) -> hold 'A' 40 ticks "
                f"| outcome={outcome:4s} | hp={hp_after} | final_x={pos_after[0]:+.2f} | diff={len(json.dumps(diff))} B"
            )

        print(f"\nFound {len(safe_windows)} SAFE timing windows {safe_windows} and {len(hit_windows)} HIT windows {hit_windows}!")
        _send(port, {"cmd": "tx_quit"})
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=5)
        for s in (proc.stdout, proc.stderr):
            if s:
                s.close()


if __name__ == "__main__":
    main()
