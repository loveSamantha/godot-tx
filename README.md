# godot-tx

**Lightweight runtime transactions (`tx_save` / `tx_restore` / `tx_fork` / `tx_diff`) for Godot 4 AI agents.**

Zero external dependencies. Works identically in GUI and `--headless` mode, designed to compose cleanly alongside existing Godot MCP bridges (such as `satelliteoflove/godot-mcp` or `Aureliolo/gdharness`) rather than rebuilding them.

## Why this exists

A December 2026 audit of open-source Godot 4 AI-native tooling (`hi-godot/godot-ai`, `satelliteoflove/godot-mcp`, `Aureliolo/gdharness`, `RJAudas/godot-agent-harness`, `abagames/headless-godot-skill-kit`, `blugart-dev/estragon`) showed that basic playtesting (*scene queries, input injection, screenshots, clock stepping, DAP debugging*) is already solved — **none** of them provide runtime checkpoint / fork / rollback or compact state diffs.

Without runtime `tx`, an AI agent testing `N` action branches from frame `t` must reboot and replay from frame `0` (or hand-write brittle state-reset scripts).

## Core API (`addons/godot_tx/godot_tx.gd`)

- `tx_save(root: Node, id: String) -> Dictionary` — captures `Node2D`/`Node3D` transforms, visibility, `process_mode`, `CharacterBody`/`RigidBody` velocities & sleep state, `AnimationPlayer` playback state, custom script variables (deep-copied `Array`/`Dictionary`), and `RandomNumberGenerator` seed/state.
- `tx_restore(root: Node, id: String) -> Dictionary` — removes nodes spawned after the checkpoint, restores captured state & RNG in-place, and returns structured JSON errors (`ERR_CHECKPOINT_NOT_FOUND`) instead of crashing.
- `tx_diff(root: Node, id: String) -> Dictionary` — returns **only** changed fields (`from`/`to`), added nodes, and removed nodes (massive token reduction vs dumping the scene tree).
- `tx_list() / tx_drop(id) / tx_snapshot_size_bytes(id)`

## Verified Benchmark Results (Godot 4.7.2, Jolt Physics, `--headless --fixed-fps 60`)

- **TDD Suite (`tests/test_runner.gd`)**: **37 / 37 PASS** (3D + 2D state, deep-copy collections, RNG exact sequence, dynamic spawn rollback, multi-branch `fork` isolation, `tx_diff`, error codes, 30-tick post-restore physics fidelity).
- **Scale & Latency (`tests/benchmark.gd`, 107 nodes)**:
  - `tx_save`: **0.882 ms**
  - `tx_restore` (avg of 20): **0.355 ms**
- **Token / Byte Efficiency**:
  - 107-node scene (single action): `14,843 B` full snapshot → **`164 B` `tx_diff` (-98.9%)**
  - 24-node real 3D Escape Room: `4,151 B` full snapshot → **`592 B` `tx_diff` (-85.7%)**
- **Post-Restore Physics Fidelity**:
  - `CharacterBody3D` (30 ticks): `pos_drift = 0.000000`, `vel_drift = 0.000000`
  - `RigidBody3D` w/ Jolt floor collision (60 ticks): `pos_drift = 0.000000`, `vel_drift = 0.000000`
- **Branching Speedup (5 branches from tick 180, +30 ticks each)**:
  - Cold replay: `103.3 ms` vs `godot-tx`: **`35.2 ms` (2.93× faster)**
- **Cross-Game Integration (`tests/integration_escape_room.gd`)**:
  - Mounted on an **unmodified** 3D Escape Room game (`save=0.392 ms`, `restore=0.203 ms`, zero leakage across Branch A key pickup and Branch B spike trap hit): **PASS**.

## Honest Known Limitations (`v0.1` Pure GDScript)

- Does **not** re-instantiate nodes that were permanently `queue_free()`'d *after* a checkpoint (only removes newly *spawned* nodes and restores surviving nodes).
- Does **not** snapshot opaque C++ engine internals (e.g., active `Tween` / `await` coroutine frames, complex multi-body continuous collision solver caches, GPU particle buffers, or audio playback buffers).
- Does **not** yet ship a CLI / MCP server wrapper (planned next step on top of this core).

## Reproduce

```powershell
# TDD suite
& 'E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe' --headless --fixed-fps 60 --path 'E:\Gemini\workspace\godot-tx' --script res://tests/test_runner.gd

# Empirical benchmark
& 'E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe' --headless --fixed-fps 60 --path 'E:\Gemini\workspace\godot-tx' --script res://tests/benchmark.gd

# Cross-game test on unmodified 3D Escape Room
& 'E:\Downloads\Godot\Godot_v4.7.2-stable_win64_console.exe' --headless --fixed-fps 60 --path 'E:\Gemini\workspace\ai-game-pipeline\game' --script 'E:\Gemini\workspace\godot-tx\tests\integration_escape_room.gd'
```
