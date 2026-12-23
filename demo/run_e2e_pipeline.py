"""Full 3-Stage AI-Native Game Dev Pipeline Demo.

Connects all three stages end-to-end in one automated run:
  1. Stage 1 (AI Modeling):    sculta-3d compiles golden_key.sculta -> .glb (strict + critique)
  2. Stage 2 (Game Runtime):   Godot 4.7.2 headless boots unmodified 3D Escape Room
  3. Stage 3 (AI Transaction): godot-tx MCP stdio saves c0, explores Branch A (key) and
                               Branch B (trap) with compact semantic diffs and zero leakage.
"""

from __future__ import annotations

import json
import socket
import subprocess
import time
from pathlib import Path

PIPELINE_DIR = Path(r"E:\Gemini\workspace\ai-game-pipeline")
SCULTA_SCRIPT = PIPELINE_DIR / "assets" / "golden_key.sculta"
GODOT_EXE = r"E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe"
ESCAPE_GAME_DIR = str(PIPELINE_DIR / "game")
TX_RUNNER = r"E:\Gemini\workspace\godot-tx\addons\godot_tx\tx_headless_runner.gd"
MCP_SCRIPT = r"E:\Gemini\workspace\godot-tx\mcp\godot_tx_mcp.py"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _mcp_call(proc: subprocess.Popen[str], req_id: int, tool: str, arguments: dict) -> dict:
    assert proc.stdin and proc.stdout
    req = {"jsonrpc": "2.0", "id": req_id, "method": "tools/call", "params": {"name": tool, "arguments": arguments}}
    proc.stdin.write(json.dumps(req) + "\n")
    proc.stdin.flush()
    resp = json.loads(proc.stdout.readline())
    return json.loads(resp["result"]["content"][0]["text"])


def main() -> None:
    t_total = time.perf_counter()

    # Stage 1: AI-Native 3D Modeling (Sculta)
    print("[Stage 1] Compiling Sculta 3D asset (golden_key.sculta)...")
    sculta_proc = subprocess.run(
        ["npx", "sculta-3d", "eval", "--strict", "--critique", "--json", "--scene", str(SCULTA_SCRIPT)],
        cwd=str(PIPELINE_DIR),
        capture_output=True,
        text=True,
        shell=True,
        check=True,
    )
    sculta_json = json.loads(sculta_proc.stdout.strip())
    assert sculta_json["ok"] and sculta_json["lint"]["clean"], sculta_json
    print(f"  OK: {sculta_json['elapsed_ms']} ms, watertight=true, lint_findings=0")

    # Stage 2: Launch unmodified Godot 4.7.2 scene with godot-tx runtime server
    port = _free_port()
    print(f"[Stage 2] Booting headless Godot 4.7.2 Escape Room on 127.0.0.1:{port}...")
    godot_proc = subprocess.Popen(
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
    mcp_proc = None
    try:
        assert godot_proc.stdout is not None
        deadline = time.time() + 10.0
        ready = False
        while time.time() < deadline:
            if "GODOT_TX_READY:" in godot_proc.stdout.readline():
                ready = True
                break
        if not ready:
            raise RuntimeError("Godot tx server did not start")
        print("  OK: Godot paused cleanly, waiting for agent commands.")

        # Stage 3: Standard MCP stdio agent branching loop
        print("[Stage 3] Driving godot-tx via standard MCP stdio JSON-RPC...")
        mcp_proc = subprocess.Popen(
            ["python", MCP_SCRIPT, "--stdio", "--port", str(port)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        assert mcp_proc.stdin and mcp_proc.stdout
        mcp_proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}) + "\n")
        mcp_proc.stdin.flush()
        mcp_proc.stdout.readline()

        s0 = _mcp_call(mcp_proc, 2, "tx_save", {"id": "c0"})
        print(f"  save c0: {s0['node_count']} nodes in {s0['elapsed_ms']} ms")

        # Branch A: grab key
        _mcp_call(mcp_proc, 3, "tx_set", {"path": "Player", "prop": "position", "value": [-3.5, 0.9, -3.5]})
        _mcp_call(mcp_proc, 4, "tx_step", {"ticks": 4})
        diff_a = _mcp_call(mcp_proc, 5, "tx_diff", {"id": "c0"})
        print(f"  Branch A (key): has_key->{diff_a['changed']['Player']['has_key']['to']}, diff={len(json.dumps(diff_a))} B")

        # Rollback cleanly
        r0 = _mcp_call(mcp_proc, 6, "tx_restore", {"id": "c0"})
        print(f"  restore c0: {r0['elapsed_ms']} ms")

        # Branch B: hit spike trap
        _mcp_call(mcp_proc, 7, "tx_set", {"path": "Player", "prop": "position", "value": [3.2, 0.5, 0.0]})
        _mcp_call(mcp_proc, 8, "tx_step", {"ticks": 4})
        diff_b = _mcp_call(mcp_proc, 9, "tx_diff", {"id": "c0"})
        assert "has_key" not in diff_b["changed"].get("Player", {}), "Branch A leaked into Branch B!"
        print(f"  Branch B (trap): hp->{diff_b['changed']['Player']['hp']['to']}, zero_leak=True, diff={len(json.dumps(diff_b))} B")

        # Graceful quit
        _mcp_call(mcp_proc, 10, "tx_drop", {"id": "c0"})
        with socket.create_connection(("127.0.0.1", port), timeout=3.0) as sock:
            sock.sendall(b'{"cmd":"tx_quit"}\n')
            sock.recv(1024)

        print(f"\nALL 3 STAGES PASSED in {time.perf_counter() - t_total:.2f}s!")
    finally:
        if mcp_proc is not None and mcp_proc.poll() is None:
            mcp_proc.terminate()
            mcp_proc.wait(timeout=3)
        if godot_proc.poll() is None:
            godot_proc.terminate()
            godot_proc.wait(timeout=5)


if __name__ == "__main__":
    main()
