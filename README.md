# godot-tx

**Lightweight runtime transactions (`tx_save` / `tx_restore` / `tx_fork` / `tx_diff`) + MCP stdio server for Godot 4 AI agents.**

Zero external dependencies (pure GDScript + Python stdlib). Works identically in GUI and `--headless` mode, designed to compose cleanly alongside existing Godot MCP bridges (`satelliteoflove/godot-mcp`, `Aureliolo/gdharness`, `hi-godot/godot-ai`) rather than rebuilding them.

## Architecture

- **`addons/godot_tx/godot_tx.gd`** — Core transaction engine:
  - Captures `Node2D`/`Node3D` transforms, visibility, `process_mode`, `CharacterBody`/`RigidBody` velocities & sleep state, `AnimationPlayer` playback state, **UI/Control feedback state** (`Control.visible`/`modulate`, `Label.text`, `RichTextLabel.text`, `Button.text`/`disabled`, `Range.value`), custom script variables (deep-copied `Array`/`Dictionary`), and `RandomNumberGenerator` seed/state.
  - On `tx_restore`, removes newly spawned nodes, **resurrects deleted `.tscn`-backed scene nodes** (`scene_file_path`), restores surviving nodes in-place, and reports pure-dynamic deleted nodes cleanly in `missing_nodes`.
  - Returns compact semantic diffs (`tx_diff`: only mutated fields + added/removed nodes).
  - **`tx_audit_ux`**: emits `UX_SILENT_STATE_CHANGE` warnings when gameplay state changes (`hp`, `has_key`, `game_state`, etc.) with zero visible UI/Control feedback changes.
- **`addons/godot_tx/tx_headless_runner.gd`** — Zero-intrusion TCP JSON runner (`127.0.0.1:<port>`). Launches **any unmodified Godot 4 scene** via `--script` without editing its `project.godot`. Freezes time between commands; advances exact physics ticks via `tx_step`.
- **`mcp/godot_tx_mcp.py`** — Zero-dependency Python CLI **and** standard **MCP JSON-RPC 2.0 stdio server** exposing `tx_save`, `tx_restore`, `tx_diff`, `tx_audit_ux`, `tx_list`, `tx_drop`, `tx_step`, `tx_set`, `tx_input`, and **`tx_run_until`** (zero-contract event-driven execution: runs 60Hz real inputs until `prop_changed`, `near_node`, `stuck`, or `max_ticks`, then freezes and returns `wake_reason` + `tx_diff` + `tx_audit_ux`).
- **`demo/run_e2e_pipeline.py`** — Full 3-stage AI-native demo: `sculta-3d` → Godot 4.7.2 headless → `godot-tx` MCP branching loop.

## Verified Results (Godot 4.7.2, Jolt Physics, `--headless --fixed-fps 60`)

- **GDScript TDD Suite (`tests/test_runner.gd`)**: **54 / 54 PASS**
  - Includes 2D + 3D, RNG exact sequence, deep-copied collections, spawn rollback, **deleted `.tscn` node resurrection**, unrestorable dynamic node reporting, multi-branch `fork` isolation, `tx_diff`, **UI Control diff/restore**, **`UX_SILENT_STATE_CHANGE` audit**, and structured error codes.
- **Honest Physics Fidelity**:
  - `CharacterBody3D` (30 ticks): `pos_drift = 0.000000`, `vel_drift = 0.000000`
  - Single `RigidBody3D` floor bounce (60 ticks): `pos_drift = 0.000000`, `vel_drift = 0.000000`
  - **3-box stacked `RigidBody3D` mid-contact (60 ticks)**: `max_drift = 0.000475 m` (0.475 mm Jolt solver warm-start drift)
- **Latency & Token Efficiency (`tests/benchmark.gd`, 107 nodes)**:
  - `tx_save`: **0.882 ms**, `tx_restore` (avg of 20): **0.355 ms**
  - Full snapshot `14,843 B` → `tx_diff` **`164 B` (-98.9%)**
  - 5-branch exploration at tick 180 (+30 ticks each): cold replay `103.3 ms` vs `godot-tx` **`35.2 ms` (2.93× faster)**
- **Live TCP + MCP Stdio E2E (`tests/test_mcp_e2e.py`, `tests/test_run_until.py`)**: **3 / 3 PASS in 0.947s** (covers real keyboard walking `D`/`W`, rollback, MCP JSON-RPC 2.0, and zero-contract interrupts: `stuck`, `near_node` [xz plane], and `prop_changed`)
- **Swinging Pendulum Axe Timing Demo (`demo/test_pendulum_timing.py`)**:
  - 12 real-time timing trials from a single checkpoint (`wait = 0..88 ticks` → real sustained `tx_input(['A'], 40 ticks)` with **zero teleport** and exact pendulum phase rollback): mapped **7 SAFE windows `[8, 16, 24, 32, 40, 48, 88]`** and **5 HIT windows `[0, 56, 64, 72, 80]`** (`diff = 655–950 B`).
- **3-Stage Pipeline Demo (`demo/run_e2e_pipeline.py`)**: **PASS in 5.09s**
  - Stage 1 (`sculta-3d`): `71.67 ms`, watertight, `lint_findings = 0`
  - Stage 2 (Godot 4.7.2): paused cleanly on localhost TCP
  - Stage 3 (`godot-tx` MCP stdio): `save c0 = 0.642 ms` → Branch A key (`diff = 644 B`) → `restore c0 = 0.258 ms` → Branch B trap (`zero_leak = True`, `diff = 568 B`)

## Known Limitations (Pure GDScript)

- Pure dynamic nodes created via `Node.new()` (no `scene_file_path`) and freed after a checkpoint cannot be resurrected (reported explicitly in `missing_nodes`).
- Opaque C++ engine internals (active `Tween` / `await` coroutine frames, GPU particle buffers, audio playback buffers, and sub-millimeter Jolt warm-start caches) are not serialized.

## Quick Commands

```powershell
# 1. GDScript TDD suite (45 assertions)
& 'E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe' --headless --fixed-fps 60 --path 'E:\Gemini\workspace\godot-tx' --script res://tests/test_runner.gd

# 2. Live Godot TCP + standard MCP stdio E2E test
Set-Location 'E:\Gemini\workspace\godot-tx'
python -m unittest discover -s tests -p "test_*.py" -v

# 3. Full 3-stage pipeline demo (Sculta -> Godot 4 -> godot-tx MCP)
python 'E:\Gemini\workspace\godot-tx\demo\run_e2e_pipeline.py'

# 4. Connect an MCP client (e.g. Claude Code / Cursor / Codex)
#    command: python
#    args:    ["E:/Gemini/workspace/godot-tx/mcp/godot_tx_mcp.py", "--stdio", "--port", "19470"]
```
