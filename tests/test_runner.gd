extends SceneTree

# Strict TDD RED test suite for godot-tx v0.1.
# Run headlessly:
#   Godot_v4.7.2-stable_win64_console.exe --headless --fixed-fps 60 --path . --script res://tests/test_runner.gd

var _passed: int = 0
var _failed: int = 0
var _results: Array[Dictionary] = []
var _tx_script: Script = null
var _root_holder: Node = null

func _init() -> void:
	call_deferred("_run_all")

func _assert_true(cond: bool, name: String, detail: String = "") -> void:
	if cond:
		_passed += 1
		_results.append({"test": name, "status": "PASS"})
		print("  [PASS] ", name)
	else:
		_failed += 1
		_results.append({"test": name, "status": "FAIL", "detail": detail})
		print("  [FAIL] ", name, " :: ", detail)

func _assert_eq(actual, expected, name: String) -> void:
	_assert_true(actual == expected, name, "expected=%s actual=%s" % [str(expected), str(actual)])

func _assert_near(actual: float, expected: float, eps: float, name: String) -> void:
	_assert_true(abs(actual - expected) <= eps, name, "expected=%s actual=%s diff=%s" % [str(expected), str(actual), str(abs(actual - expected))])

func _load_tx():
	if _tx_script == null:
		var path := "res://addons/godot_tx/godot_tx.gd"
		if ResourceLoader.exists(path):
			_tx_script = load(path)
	if _tx_script == null:
		return null
	return _tx_script.new()

func _make_3d_world() -> Node3D:
	var w := Node3D.new()
	w.name = "World3D"
	w.set_script(load("res://tests/fixture_3d.gd"))

	var floor_body := StaticBody3D.new()
	floor_body.name = "Floor"
	floor_body.position = Vector3(0, -0.5, 0)
	var fcol := CollisionShape3D.new()
	var fshape := BoxShape3D.new()
	fshape.size = Vector3(20, 1, 20)
	fcol.shape = fshape
	floor_body.add_child(fcol)
	w.add_child(floor_body)

	var actor := CharacterBody3D.new()
	actor.name = "Actor"
	actor.position = Vector3(1.0, 1.0, 2.0)
	var acol := CollisionShape3D.new()
	var ashape := CapsuleShape3D.new()
	ashape.radius = 0.4
	ashape.height = 1.6
	acol.shape = ashape
	actor.add_child(acol)
	w.add_child(actor)

	root.add_child(w)
	return w

func _make_2d_world() -> Node2D:
	var w := Node2D.new()
	w.name = "World2D"
	w.set_script(load("res://tests/fixture_2d.gd"))

	var actor := CharacterBody2D.new()
	actor.name = "Runner"
	actor.position = Vector2(10.0, 20.0)
	actor.velocity = Vector2(3.0, -5.0)
	w.add_child(actor)

	root.add_child(w)
	return w

func _free_world(w: Node) -> void:
	if w != null and is_instance_valid(w):
		w.get_parent().remove_child(w)
		w.free()

func _run_all() -> void:
	print("=== godot-tx TDD Test Suite ===")
	_test_module_exists()
	if _load_tx() != null:
		await _test_save_restore_3d_state_and_vars()
		await _test_save_restore_rng_exact()
		await _test_dynamic_spawn_and_free_rollback()
		await _test_fork_isolation_no_leakage()
		await _test_tx_diff_compact_only_changes()
		await _test_2d_world_support()
		await _test_post_restore_physics_fidelity()
		await _test_save_restore_missing_id_error()
		await _test_deleted_scene_node_resurrection()
		await _test_deleted_dynamic_node_reports_unrestorable()
		await _test_stacked_rigidbody_jolt_drift_probe()
		await _test_ui_control_diff_and_restore()
		await _test_ux_silent_state_change_detection()
	else:
		print("  [RED] Skipping behavioral tests: res://addons/godot_tx/godot_tx.gd not implemented yet.")

	print("\nSUMMARY: passed=%d failed=%d" % [_passed, _failed])
	quit(0 if _failed == 0 else 1)

func _test_module_exists() -> void:
	var tx = _load_tx()
	_assert_true(tx != null, "tx_module_loads", "res://addons/godot_tx/godot_tx.gd missing or failed to load")

func _test_save_restore_3d_state_and_vars() -> void:
	var w := _make_3d_world()
	await physics_frame
	var actor := w.get_node("Actor") as CharacterBody3D
	actor.velocity = Vector3(2.5, 1.0, -3.5)
	w.hp = 3
	w.has_key = false
	w.inventory = ["potion"]
	w.stats = {"score": 10, "combo": 2}

	var tx = _load_tx()
	var save_res: Dictionary = tx.tx_save(w, "cp0")
	_assert_true(save_res.get("ok", false), "save_3d_ok", str(save_res))

	# Mutate everything aggressively
	actor.position = Vector3(-9.0, 7.0, -4.0)
	actor.rotation = Vector3(0.1, 1.2, 0.3)
	actor.velocity = Vector3(-10.0, -20.0, 5.0)
	actor.visible = false
	w.hp = 0
	w.has_key = true
	w.inventory.append("gold_key")
	w.stats["score"] = 999
	w.stats["combo"] = 99

	var rest_res: Dictionary = tx.tx_restore(w, "cp0")
	_assert_true(rest_res.get("ok", false), "restore_3d_ok", str(rest_res))

	_assert_near(actor.position.x, 1.0, 0.0001, "restore_3d_pos_x")
	_assert_near(actor.position.z, 2.0, 0.0001, "restore_3d_pos_z")
	_assert_near(actor.velocity.x, 2.5, 0.0001, "restore_3d_vel_x")
	_assert_eq(actor.visible, true, "restore_3d_visible")
	_assert_eq(w.hp, 3, "restore_3d_hp")
	_assert_eq(w.has_key, false, "restore_3d_has_key")
	_assert_eq(w.inventory, ["potion"], "restore_3d_deep_copy_array")
	_assert_eq(w.stats["score"], 10, "restore_3d_deep_copy_dict")
	_free_world(w)

func _test_save_restore_rng_exact() -> void:
	var w := _make_3d_world()
	await physics_frame
	var tx = _load_tx()
	tx.tx_save(w, "rng0")
	var seq_a: Array = [w.rng.randi(), w.rng.randf(), w.rng.randi()]
	# Advance RNG more
	w.rng.randi()
	w.rng.randi()
	tx.tx_restore(w, "rng0")
	var seq_b: Array = [w.rng.randi(), w.rng.randf(), w.rng.randi()]
	_assert_eq(seq_b, seq_a, "restore_rng_exact_sequence")
	_free_world(w)

func _test_dynamic_spawn_and_free_rollback() -> void:
	var w := _make_3d_world()
	await physics_frame
	var keep_me := Node3D.new()
	keep_me.name = "ExistingProp"
	keep_me.position = Vector3(3.0, 0.0, 0.0)
	w.add_child(keep_me)

	var tx = _load_tx()
	tx.tx_save(w, "life0")

	# Spawn a new transient node after checkpoint
	var spawned := Node3D.new()
	spawned.name = "SpawnedBullet"
	w.add_child(spawned)
	# Also hide/remove an existing node? For v0.1 we test spawned removal + keep existing intact
	_assert_true(w.has_node("SpawnedBullet"), "spawn_created_before_restore")

	var res: Dictionary = tx.tx_restore(w, "life0")
	_assert_true(res.get("ok", false), "lifecycle_restore_ok", str(res))
	await process_frame
	_assert_true(not w.has_node("SpawnedBullet"), "restore_removes_spawned_node")
	_assert_true(w.has_node("ExistingProp"), "restore_preserves_existing_node")
	_free_world(w)

func _test_fork_isolation_no_leakage() -> void:
	var w := _make_3d_world()
	await physics_frame
	var actor := w.get_node("Actor") as CharacterBody3D
	var tx = _load_tx()
	tx.tx_save(w, "branch_root")

	# Branch A: win with key
	w.has_key = true
	w.stats["score"] = 500
	actor.position = Vector3(5.0, 1.0, -5.0)
	tx.tx_save(w, "branch_a")

	# Roll back to root before Branch B
	tx.tx_restore(w, "branch_root")
	_assert_eq(w.has_key, false, "fork_root_clean_key")
	_assert_eq(w.stats["score"], 0, "fork_root_clean_score")
	_assert_near(actor.position.x, 1.0, 0.0001, "fork_root_clean_pos")

	# Branch B: take damage
	w.hp = 1
	w.inventory.append("dagger")
	tx.tx_save(w, "branch_b")

	# Re-enter Branch A — must NOT contain Branch B mutations!
	tx.tx_restore(w, "branch_a")
	_assert_eq(w.hp, 3, "fork_a_no_hp_leak_from_b")
	_assert_eq(w.has_key, true, "fork_a_preserved_key")
	_assert_eq(w.inventory, ["potion"], "fork_a_no_inventory_leak_from_b")
	_assert_eq(w.stats["score"], 500, "fork_a_preserved_score")
	_free_world(w)

func _test_tx_diff_compact_only_changes() -> void:
	var w := _make_3d_world()
	await physics_frame
	var tx = _load_tx()
	tx.tx_save(w, "d0")

	w.hp = 1
	var spawned := Node3D.new()
	spawned.name = "TempItem"
	w.add_child(spawned)

	var diff: Dictionary = tx.tx_diff(w, "d0")
	_assert_true(diff.get("ok", false), "tx_diff_ok", str(diff))
	var changed: Dictionary = diff.get("changed", {})
	var added: Array = diff.get("added_nodes", [])
	_assert_true(changed.has("."), "diff_contains_root_changed", str(diff))
	_assert_true(changed.get(".", {}).has("hp"), "diff_reports_hp_change", str(diff))
	_assert_true(not changed.get(".", {}).has("has_key"), "diff_omits_unchanged_has_key", str(diff))
	_assert_true(not changed.has("Floor"), "diff_omits_unchanged_floor_node", str(diff))
	_assert_true(added.has("TempItem"), "diff_reports_added_node", str(diff))
	_free_world(w)

func _test_2d_world_support() -> void:
	var w := _make_2d_world()
	await physics_frame
	var runner := w.get_node("Runner") as CharacterBody2D
	var tx = _load_tx()
	tx.tx_save(w, "cp2d")

	runner.position = Vector2(200.0, 350.0)
	runner.velocity = Vector2(-50.0, 80.0)
	w.coins = 12
	w.alive = false
	w.tags.append("dead")

	tx.tx_restore(w, "cp2d")
	_assert_near(runner.position.x, 10.0, 0.0001, "restore_2d_pos_x")
	_assert_near(runner.velocity.y, -5.0, 0.0001, "restore_2d_vel_y")
	_assert_eq(w.coins, 0, "restore_2d_coins")
	_assert_eq(w.alive, true, "restore_2d_alive")
	_assert_eq(w.tags, ["start"], "restore_2d_tags")
	_free_world(w)

func _test_post_restore_physics_fidelity() -> void:
	# Run 1: Clean baseline from checkpoint, step 30 physics ticks under gravity + horizontal vel
	var w := _make_3d_world()
	await physics_frame
	var actor := w.get_node("Actor") as CharacterBody3D
	actor.position = Vector3(0.0, 3.0, 0.0)
	actor.velocity = Vector3(2.0, 0.0, 1.0)
	var tx = _load_tx()
	tx.tx_save(w, "phys0")

	for i in range(30):
		actor.velocity.y -= 9.8 * (1.0 / 60.0)
		actor.move_and_slide()
		await physics_frame
	var expected_pos := actor.position
	var expected_vel := actor.velocity

	# Dirty branch: bounce somewhere else for 15 ticks
	actor.position = Vector3(-5.0, 8.0, 5.0)
	actor.velocity = Vector3(-9.0, 4.0, -7.0)
	for i in range(15):
		await physics_frame

	# Restore and replay exact same 30 ticks
	tx.tx_restore(w, "phys0")
	for i in range(30):
		actor.velocity.y -= 9.8 * (1.0 / 60.0)
		actor.move_and_slide()
		await physics_frame

	var drift: float = actor.position.distance_to(expected_pos)
	print("  [METRIC] post_restore_30tick_pos_drift=%.6f vel_drift=%.6f" % [drift, actor.velocity.distance_to(expected_vel)])
	_assert_near(drift, 0.0, 0.01, "physics_fidelity_30tick_drift")
	_free_world(w)

func _test_save_restore_missing_id_error() -> void:
	var w := _make_3d_world()
	await physics_frame
	var tx = _load_tx()
	var res: Dictionary = tx.tx_restore(w, "does_not_exist")
	_assert_eq(res.get("ok", true), false, "missing_checkpoint_returns_ok_false")
	_assert_eq(res.get("error", ""), "ERR_CHECKPOINT_NOT_FOUND", "missing_checkpoint_structured_error_code")
	_free_world(w)

func _test_deleted_scene_node_resurrection() -> void:
	var w := _make_3d_world()
	await physics_frame
	var prop_scene: PackedScene = load("res://tests/temp_prop.tscn")
	var prop := prop_scene.instantiate() as Node3D
	prop.name = "ResurrectMe"
	prop.position = Vector3(2.0, 1.5, -3.0)
	w.add_child(prop)

	var tx = _load_tx()
	tx.tx_save(w, "res0")

	# Delete the scene-backed node after checkpoint
	w.remove_child(prop)
	prop.free()
	_assert_true(not w.has_node("ResurrectMe"), "deleted_scene_node_gone_before_restore")

	var res: Dictionary = tx.tx_restore(w, "res0")
	_assert_true(res.get("ok", false), "resurrect_restore_ok", str(res))
	_assert_true(w.has_node("ResurrectMe"), "deleted_scene_node_resurrected", str(res))
	if w.has_node("ResurrectMe"):
		var back := w.get_node("ResurrectMe") as Node3D
		_assert_near(back.position.x, 2.0, 0.0001, "resurrected_node_pos_x")
		_assert_near(back.position.z, -3.0, 0.0001, "resurrected_node_pos_z")
	_free_world(w)

func _test_deleted_dynamic_node_reports_unrestorable() -> void:
	var w := _make_3d_world()
	await physics_frame
	var dyn := Node3D.new()
	dyn.name = "PureDynamicNode"
	w.add_child(dyn)

	var tx = _load_tx()
	tx.tx_save(w, "dyn0")

	w.remove_child(dyn)
	dyn.free()

	var res: Dictionary = tx.tx_restore(w, "dyn0")
	_assert_true(res.get("ok", false), "dynamic_missing_still_ok", str(res))
	var missing: Array = res.get("missing_nodes", [])
	_assert_true(missing.has("PureDynamicNode"), "dynamic_missing_reported", str(res))
	_free_world(w)

func _test_stacked_rigidbody_jolt_drift_probe() -> void:
	var w := _make_3d_world()
	var boxes: Array[RigidBody3D] = []
	for i in range(3):
		var rb := RigidBody3D.new()
		rb.name = "StackBox_%d" % i
		rb.position = Vector3(0.0 + float(i) * 0.04, 0.55 + float(i) * 1.05, 0.0)
		var c := CollisionShape3D.new()
		var s := BoxShape3D.new()
		s.size = Vector3(1, 1, 1)
		c.shape = s
		rb.add_child(c)
		w.add_child(rb)
		boxes.append(rb)
	await physics_frame

	# Let stack settle slightly and checkpoint mid-contact!
	for _i in range(25):
		await physics_frame

	var tx = _load_tx()
	tx.tx_save(w, "stack0")

	for _i in range(60):
		await physics_frame
	var base_positions: Array[Vector3] = []
	for b in boxes:
		base_positions.append(b.position)

	# Dirty branch: scatter all boxes violently
	for i in range(boxes.size()):
		boxes[i].position = Vector3(float(i) * 4.0 - 4.0, 5.0, 3.0)
		boxes[i].linear_velocity = Vector3(6.0, 4.0, -5.0)
		boxes[i].angular_velocity = Vector3(3.0, 2.0, 1.0)
	for _i in range(20):
		await physics_frame

	tx.tx_restore(w, "stack0")
	for _i in range(60):
		await physics_frame

	var max_drift := 0.0
	for i in range(boxes.size()):
		max_drift = max(max_drift, boxes[i].position.distance_to(base_positions[i]))
	print("  [METRIC] jolt_3box_stack_60tick_max_drift=%.6f" % max_drift)
	# Honest tolerance: report exact solver drift (check within 0.05m for pure-GDScript rollback)
	_assert_near(max_drift, 0.0, 0.05, "jolt_3box_stack_drift_within_5cm")
	_free_world(w)

func _test_ui_control_diff_and_restore() -> void:
	var w := _make_3d_world()
	var hud := CanvasLayer.new()
	hud.name = "HUD"
	var lbl := Label.new()
	lbl.name = "StatusLabel"
	lbl.text = "HP: 3/3"
	var banner := Label.new()
	banner.name = "Banner"
	banner.text = ""
	banner.visible = false
	hud.add_child(lbl)
	hud.add_child(banner)
	w.add_child(hud)
	await physics_frame

	var tx = _load_tx()
	tx.tx_save(w, "ui0")

	lbl.text = "HP: 0/3"
	banner.text = "YOU DIED"
	banner.visible = true

	var diff: Dictionary = tx.tx_diff(w, "ui0")
	_assert_true(diff.get("changed", {}).has("HUD/StatusLabel"), "ui_diff_captures_label_node", str(diff))
	_assert_eq(diff.get("changed", {}).get("HUD/StatusLabel", {}).get("text", {}).get("to", ""), "HP: 0/3", "ui_diff_captures_label_text")
	_assert_eq(diff.get("changed", {}).get("HUD/Banner", {}).get("visible", {}).get("to", false), true, "ui_diff_captures_banner_visible")

	tx.tx_restore(w, "ui0")
	_assert_eq(lbl.text, "HP: 3/3", "ui_restore_label_text")
	_assert_eq(banner.visible, false, "ui_restore_banner_visible")
	_free_world(w)

func _test_ux_silent_state_change_detection() -> void:
	var w := _make_3d_world()
	var hud := CanvasLayer.new()
	hud.name = "HUD"
	var lbl := Label.new()
	lbl.name = "HpLabel"
	lbl.text = "HP: 3"
	hud.add_child(lbl)
	w.add_child(hud)
	await physics_frame

	var tx = _load_tx()
	tx.tx_save(w, "ux0")

	# Case 1: Reproduce the real user-caught bug — hp drops, UI stays completely silent!
	w.hp = 0
	var audit_bad: Dictionary = tx.tx_audit_ux(w, "ux0")
	_assert_true(audit_bad.get("ok", false), "ux_audit_returns_ok_dict", str(audit_bad))
	var warns: Array = audit_bad.get("warnings", [])
	_assert_true(warns.size() > 0, "ux_audit_warns_on_silent_hp_change", str(audit_bad))
	if warns.size() > 0:
		_assert_eq(warns[0].get("code", ""), "UX_SILENT_STATE_CHANGE", "ux_audit_warning_code")

	# Case 2: Now update visible UI feedback -> warning must disappear!
	lbl.text = "HP: 0 - YOU DIED"
	var audit_good: Dictionary = tx.tx_audit_ux(w, "ux0")
	_assert_eq(audit_good.get("warnings", []).size(), 0, "ux_audit_clean_when_ui_updates")
	_free_world(w)
