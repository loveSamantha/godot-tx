extends SceneTree

# Real-world benchmark & honest Jolt RigidBody3D drift probe for godot-tx v0.1.
# Measures:
# 1. tx_save / tx_restore latency (ms) on 2D + 3D scenes with 25–100 nodes
# 2. Honest RigidBody3D contact fidelity drift after rollback (Jolt Physics!)
# 3. Token/byte reduction of tx_diff vs full snapshot JSON
# 4. Branching exploration speedup vs cold replay from tick 0

const GodotTxScript = preload("res://addons/godot_tx/godot_tx.gd")

func _init() -> void:
	call_deferred("_run")

func _make_scene(prop_count: int) -> Dictionary:
	var root_node := Node3D.new()
	root_node.name = "BenchWorld"
	root_node.set_script(load("res://tests/fixture_3d.gd"))

	var floor_body := StaticBody3D.new()
	floor_body.name = "Floor"
	floor_body.position = Vector3(0, -0.5, 0)
	var fcol := CollisionShape3D.new()
	var fshape := BoxShape3D.new()
	fshape.size = Vector3(40, 1, 40)
	fcol.shape = fshape
	floor_body.add_child(fcol)
	root_node.add_child(floor_body)

	var actor := CharacterBody3D.new()
	actor.name = "Player"
	actor.position = Vector3(0, 1.0, 0)
	var acol := CollisionShape3D.new()
	var ashape := CapsuleShape3D.new()
	ashape.radius = 0.4
	ashape.height = 1.6
	acol.shape = ashape
	actor.add_child(acol)
	root_node.add_child(actor)

	var rb := RigidBody3D.new()
	rb.name = "Crate"
	rb.position = Vector3(3.0, 2.5, 0.0)
	var rcol := CollisionShape3D.new()
	var rshape := BoxShape3D.new()
	rshape.size = Vector3(1, 1, 1)
	rcol.shape = rshape
	rb.add_child(rcol)
	root_node.add_child(rb)

	for i in range(prop_count):
		var p := Node3D.new()
		p.name = "Prop_%d" % i
		p.position = Vector3(float(i % 10) * 2.0, 0.5, float(i / 10) * 2.0)
		root_node.add_child(p)

	root.add_child(root_node)
	return {"world": root_node, "player": actor, "crate": rb}

func _run() -> void:
	print("=== godot-tx Empirical Benchmark ===")
	var tx := GodotTxScript.new()

	# 1. Scale latency + diff byte savings (100 props + floor + player + crate)
	var s := _make_scene(100)
	var w: Node3D = s["world"]
	var player: CharacterBody3D = s["player"]
	var crate: RigidBody3D = s["crate"]
	await physics_frame

	var save_res: Dictionary = tx.tx_save(w, "cp0")
	var snap_bytes: int = tx.tx_snapshot_size_bytes("cp0")

	# Simulate 1 meaningful AI action mutating only player pos & hp
	player.position = Vector3(4.5, 1.0, -2.0)
	w.hp = 2
	var diff: Dictionary = tx.tx_diff(w, "cp0")
	var diff_bytes: int = JSON.stringify(diff).to_utf8_buffer().size()
	var pct_saved: float = 100.0 * (1.0 - float(diff_bytes) / max(1.0, float(snap_bytes)))

	# Measure 20x restore latency average
	var total_restore_ms := 0.0
	for _i in range(20):
		player.position = Vector3(randf() * 10.0, 1.0, randf() * 10.0)
		var r: Dictionary = tx.tx_restore(w, "cp0")
		total_restore_ms += float(r["elapsed_ms"])
	var avg_restore_ms := total_restore_ms / 20.0

	print("1) SCALE (nodes=%d): save=%.3fms avg_restore=%.3fms" % [save_res["node_count"], save_res["elapsed_ms"], avg_restore_ms])
	print("2) TOKEN/BYTE EFFICIENCY: full_snap=%dB vs tx_diff=%dB (saved %.1f%%)" % [snap_bytes, diff_bytes, pct_saved])

	# 2. Honest RigidBody3D contact/bounce fidelity test under Jolt Physics
	tx.tx_restore(w, "cp0")
	await physics_frame
	tx.tx_save(w, "rb_cp")
	# Baseline: let crate fall and bounce 60 ticks (1s)
	for _i in range(60):
		await physics_frame
	var base_rb_pos := crate.position
	var base_rb_vel := crate.linear_velocity

	# Dirty branch: teleport crate & spin it wildly for 20 ticks
	crate.position = Vector3(-10, 8, -5)
	crate.linear_velocity = Vector3(12, 9, -8)
	crate.angular_velocity = Vector3(4, 3, 2)
	for _i in range(20):
		await physics_frame

	# Restore and run exact same 60 ticks
	tx.tx_restore(w, "rb_cp")
	for _i in range(60):
		await physics_frame
	var rb_pos_drift := crate.position.distance_to(base_rb_pos)
	var rb_vel_drift := crate.linear_velocity.distance_to(base_rb_vel)
	print("3) HONEST JOLT RIGIDBODY DRIFT (60 ticks w/ floor collision): pos_drift=%.6f vel_drift=%.6f" % [rb_pos_drift, rb_vel_drift])

	# 3. Branching exploration: 5 branches from tick 180 — cold replay vs tx_restore
	var t_cold_0 := Time.get_ticks_usec()
	for b in range(5):
		# Cold replay from start: step 180 prefix ticks + 30 branch ticks
		tx.tx_restore(w, "cp0")
		for _t in range(180 + 30):
			player.velocity = Vector3(1.0, 0.0, 0.0)
			player.move_and_slide()
			await physics_frame
	var cold_ms := (Time.get_ticks_usec() - t_cold_0) / 1000.0

	var t_tx_0 := Time.get_ticks_usec()
	tx.tx_restore(w, "cp0")
	for _t in range(180):
		player.velocity = Vector3(1.0, 0.0, 0.0)
		player.move_and_slide()
		await physics_frame
	tx.tx_save(w, "branch_180")
	for b in range(5):
		tx.tx_restore(w, "branch_180")
		for _t in range(30):
			player.velocity = Vector3(cos(b), 0.0, sin(b))
			player.move_and_slide()
			await physics_frame
	var tx_ms := (Time.get_ticks_usec() - t_tx_0) / 1000.0
	print("4) BRANCHING (5 branches at tick 180, +30 ticks each): replay=%.1fms vs godot-tx=%.1fms (%.2fx faster)" % [cold_ms, tx_ms, cold_ms / max(0.01, tx_ms)])

	# Cleanup
	w.get_parent().remove_child(w)
	w.free()
	quit(0)
