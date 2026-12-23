extends SceneTree

# Zero-modification integration check: loads godot-tx on top of the existing 3D Escape Room!
# Proves an AI agent can checkpoint mid-game, try winning path, roll back, try trap path,
# and inspect tiny semantic diffs with ZERO leakage and ZERO code changes to the game.

const GodotTxScript = preload("E:/Gemini/workspace/godot-tx/addons/godot_tx/godot_tx.gd")

func _init() -> void:
	call_deferred("_run")

func _run() -> void:
	print("=== Cross-Game Integration: godot-tx on unmodified 3D Escape Room ===")
	var main_scene: PackedScene = load("res://scenes/main.tscn")
	var game_root: Node3D = main_scene.instantiate()
	root.add_child(game_root)
	await physics_frame

	var tx := GodotTxScript.new()
	var save_res: Dictionary = tx.tx_save(game_root, "escape_start")
	print("save:", save_res)

	var player: CharacterBody3D = game_root.player
	# Branch A: grab key directly (simulate teleporting to key & picking it)
	player.position = Vector3(-3.5, 0.9, -3.5)
	for _i in range(4):
		await physics_frame
	var diff_a: Dictionary = tx.tx_diff(game_root, "escape_start")
	print("branch_a_has_key=", player.has_key, " diff_bytes=", JSON.stringify(diff_a).to_utf8_buffer().size(), " snap_bytes=", tx.tx_snapshot_size_bytes("escape_start"))

	# Roll back cleanly!
	var rest_res: Dictionary = tx.tx_restore(game_root, "escape_start")
	await physics_frame
	print("after_restore: has_key=", player.has_key, " key_visible=", game_root.key_node.visible, " hp=", player.hp, " restore_ms=", rest_res["elapsed_ms"])

	# Branch B: step onto spike trap instead
	player.position = Vector3(3.2, 0.5, 0.0)
	for _i in range(4):
		await physics_frame
	var diff_b: Dictionary = tx.tx_diff(game_root, "escape_start")
	print("branch_b_hp=", player.hp, " branch_b_has_key=", player.has_key, " diff_b_bytes=", JSON.stringify(diff_b).to_utf8_buffer().size())

	var ok: bool = (not diff_a["changed"].is_empty()) and (player.hp == 2) and (not player.has_key)
	print("CROSS_GAME_INTEGRATION:", "PASS" if ok else "FAIL")

	game_root.get_parent().remove_child(game_root)
	game_root.free()
	quit(0 if ok else 1)
