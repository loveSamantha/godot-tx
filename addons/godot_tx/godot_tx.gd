extends RefCounted
class_name GodotTx

## godot-tx: Lightweight runtime transaction (checkpoint / fork / rollback / semantic diff)
## engine for Godot 4 AI agents. Zero external dependencies, works identically in GUI and --headless.

const ERR_CHECKPOINT_NOT_FOUND := "ERR_CHECKPOINT_NOT_FOUND"
const ERR_INVALID_ROOT := "ERR_INVALID_ROOT"

const _SKIP_PROP_PREFIXES := ["_"]

var _checkpoints: Dictionary = {} # id -> { "nodes": { rel_path: { "props": Dict, "rng": Dict } }, "order": Array[String], "tick_us": int }

func tx_save(root: Node, id: String) -> Dictionary:
	if root == null or not is_instance_valid(root):
		return {"ok": false, "error": ERR_INVALID_ROOT}
	var t0 := Time.get_ticks_usec()
	var nodes_snap: Dictionary = {}
	var order: Array[String] = []
	_capture_recursive(root, root, nodes_snap, order)
	var elapsed_us := Time.get_ticks_usec() - t0
	_checkpoints[id] = {
		"nodes": nodes_snap,
		"order": order,
		"captured_at_us": Time.get_ticks_usec(),
	}
	return {
		"ok": true,
		"id": id,
		"node_count": order.size(),
		"elapsed_ms": snappedf(elapsed_us / 1000.0, 0.001),
	}

func tx_restore(root: Node, id: String) -> Dictionary:
	if root == null or not is_instance_valid(root):
		return {"ok": false, "error": ERR_INVALID_ROOT}
	if not _checkpoints.has(id):
		return {"ok": false, "error": ERR_CHECKPOINT_NOT_FOUND, "id": id}

	var t0 := Time.get_ticks_usec()
	var snap: Dictionary = _checkpoints[id]
	var saved_nodes: Dictionary = snap["nodes"]

	# 1. Remove nodes spawned after the checkpoint (deepest first).
	var current_paths: Array[String] = []
	_collect_paths(root, root, current_paths)
	var removed_spawned: Array[String] = []
	for i in range(current_paths.size() - 1, -1, -1):
		var p: String = current_paths[i]
		if not saved_nodes.has(p):
			var n := root.get_node_or_null(NodePath(p))
			if n != null and n != root and is_instance_valid(n):
				var parent := n.get_parent()
				if parent != null:
					parent.remove_child(n)
				n.queue_free()
				removed_spawned.append(p)

	# 2. Restore captured properties, deep-copied collections, and RNG states.
	# Re-instantiate deleted scene-backed nodes (in parent-before-child order) when possible.
	var restored_count := 0
	var resurrected_nodes: Array[String] = []
	var missing_nodes: Array[String] = []
	for p in snap["order"]:
		var n := root if p == "." else root.get_node_or_null(NodePath(p))
		if n == null or not is_instance_valid(n):
			var entry: Dictionary = saved_nodes[p]
			var spath: String = str(entry.get("scene_file_path", ""))
			if spath != "" and ResourceLoader.exists(spath):
				var parent_rel: String = str(entry.get("parent_path", "."))
				var parent_node := root if parent_rel == "." else root.get_node_or_null(NodePath(parent_rel))
				if parent_node != null and is_instance_valid(parent_node):
					var packed := load(spath) as PackedScene
					if packed != null:
						var inst := packed.instantiate()
						inst.name = str(entry.get("node_name", inst.name))
						parent_node.add_child(inst)
						var idx: int = int(entry.get("child_index", -1))
						if idx >= 0 and idx < parent_node.get_child_count():
							parent_node.move_child(inst, idx)
						n = inst
						resurrected_nodes.append(p)
		if n == null or not is_instance_valid(n):
			missing_nodes.append(p)
			continue
		_restore_node_state(n, saved_nodes[p])
		restored_count += 1

	var elapsed_us := Time.get_ticks_usec() - t0
	return {
		"ok": true,
		"id": id,
		"restored_nodes": restored_count,
		"removed_spawned": removed_spawned.size(),
		"resurrected_nodes": resurrected_nodes,
		"missing_nodes": missing_nodes,
		"elapsed_ms": snappedf(elapsed_us / 1000.0, 0.001),
	}

func tx_diff(root: Node, id: String) -> Dictionary:
	if root == null or not is_instance_valid(root):
		return {"ok": false, "error": ERR_INVALID_ROOT}
	if not _checkpoints.has(id):
		return {"ok": false, "error": ERR_CHECKPOINT_NOT_FOUND, "id": id}

	var saved_nodes: Dictionary = _checkpoints[id]["nodes"]
	var current_nodes: Dictionary = {}
	var current_order: Array[String] = []
	_capture_recursive(root, root, current_nodes, current_order)

	var added: Array[String] = []
	var removed: Array[String] = []
	var changed: Dictionary = {}

	for p in current_order:
		if not saved_nodes.has(p):
			added.append(p)
			continue
		var diff_props := _diff_node_entry(saved_nodes[p], current_nodes[p])
		if not diff_props.is_empty():
			changed[p] = diff_props

	for p in _checkpoints[id]["order"]:
		if not current_nodes.has(p):
			removed.append(p)

	var diff_payload := {
		"ok": true,
		"id": id,
		"changed": changed,
		"added_nodes": added,
		"removed_nodes": removed,
	}
	return diff_payload

func tx_list() -> Array:
	return _checkpoints.keys()

func tx_drop(id: String) -> Dictionary:
	if not _checkpoints.has(id):
		return {"ok": false, "error": ERR_CHECKPOINT_NOT_FOUND, "id": id}
	_checkpoints.erase(id)
	return {"ok": true, "id": id}

func tx_snapshot_size_bytes(id: String) -> int:
	if not _checkpoints.has(id):
		return -1
	return JSON.stringify(_serialize_for_json(_checkpoints[id]["nodes"])).to_utf8_buffer().size()

# --- Internals ---

func _collect_paths(root: Node, node: Node, out_paths: Array[String]) -> void:
	out_paths.append("." if node == root else str(root.get_path_to(node)))
	for child in node.get_children():
		_collect_paths(root, child, out_paths)

func _capture_recursive(root: Node, node: Node, out_nodes: Dictionary, out_order: Array[String]) -> void:
	var rel := "." if node == root else str(root.get_path_to(node))
	var entry := _capture_node_state(node)
	entry["node_name"] = str(node.name)
	entry["scene_file_path"] = node.scene_file_path
	if node == root or node.get_parent() == null:
		entry["parent_path"] = ""
		entry["child_index"] = -1
	else:
		var parent := node.get_parent()
		entry["parent_path"] = "." if parent == root else str(root.get_path_to(parent))
		entry["child_index"] = node.get_index()
	out_nodes[rel] = entry
	out_order.append(rel)
	for child in node.get_children():
		_capture_recursive(root, child, out_nodes, out_order)

func _capture_node_state(node: Node) -> Dictionary:
	var props: Dictionary = {}
	var rng_states: Dictionary = {}

	props["process_mode"] = node.process_mode

	if node is Node3D:
		var n3 := node as Node3D
		props["position"] = n3.position
		props["rotation"] = n3.rotation
		props["scale"] = n3.scale
		props["visible"] = n3.visible
	elif node is Node2D:
		var n2 := node as Node2D
		props["position"] = n2.position
		props["rotation"] = n2.rotation
		props["scale"] = n2.scale
		props["visible"] = n2.visible

	if node is CharacterBody3D:
		props["velocity"] = (node as CharacterBody3D).velocity
	elif node is CharacterBody2D:
		props["velocity"] = (node as CharacterBody2D).velocity
	elif node is RigidBody3D:
		var rb3 := node as RigidBody3D
		props["linear_velocity"] = rb3.linear_velocity
		props["angular_velocity"] = rb3.angular_velocity
		props["sleeping"] = rb3.sleeping
	elif node is RigidBody2D:
		var rb2 := node as RigidBody2D
		props["linear_velocity"] = rb2.linear_velocity
		props["angular_velocity"] = rb2.angular_velocity
		props["sleeping"] = rb2.sleeping

	if node is Control:
		var ctrl := node as Control
		props["visible"] = ctrl.visible
		props["modulate"] = ctrl.modulate
		entry_tag_ui(props, true)
	elif node is CanvasLayer:
		props["visible"] = (node as CanvasLayer).visible

	if node is Label:
		props["text"] = (node as Label).text
	elif node is RichTextLabel:
		props["text"] = (node as RichTextLabel).text
	elif node is Button:
		var btn := node as Button
		props["text"] = btn.text
		props["disabled"] = btn.disabled
	elif node is Range:
		props["value"] = (node as Range).value

	if node is AnimationPlayer:
		var ap := node as AnimationPlayer
		props["anim_current"] = ap.current_animation
		props["anim_pos"] = ap.current_animation_position if ap.current_animation != "" else 0.0
		props["anim_playing"] = ap.is_playing()

	# Capture script-defined properties safely (deep copy mutable containers; save RNG state).
	if node.get_script() != null:
		for prop_info in node.get_property_list():
			var usage: int = int(prop_info.get("usage", 0))
			if (usage & PROPERTY_USAGE_SCRIPT_VARIABLE) == 0:
				continue
			var pname: String = str(prop_info.get("name", ""))
			if pname == "" or _is_private(pname):
				continue
			var val = node.get(pname)
			if val is RandomNumberGenerator:
				rng_states[pname] = {
					"seed": (val as RandomNumberGenerator).seed,
					"state": (val as RandomNumberGenerator).state,
				}
			elif _is_value_safe(val):
				props["script:" + pname] = _clone_value(val)

	return {"props": props, "rng": rng_states}

func _restore_node_state(node: Node, entry: Dictionary) -> void:
	var props: Dictionary = entry["props"]
	var rng_states: Dictionary = entry["rng"]

	if props.has("process_mode"):
		node.process_mode = props["process_mode"]

	if node is Node3D:
		var n3 := node as Node3D
		if props.has("position"):
			n3.position = props["position"]
		if props.has("rotation"):
			n3.rotation = props["rotation"]
		if props.has("scale"):
			n3.scale = props["scale"]
		if props.has("visible"):
			n3.visible = props["visible"]
	elif node is Node2D:
		var n2 := node as Node2D
		if props.has("position"):
			n2.position = props["position"]
		if props.has("rotation"):
			n2.rotation = props["rotation"]
		if props.has("scale"):
			n2.scale = props["scale"]
		if props.has("visible"):
			n2.visible = props["visible"]

	if node is CharacterBody3D and props.has("velocity"):
		(node as CharacterBody3D).velocity = props["velocity"]
	elif node is CharacterBody2D and props.has("velocity"):
		(node as CharacterBody2D).velocity = props["velocity"]
	elif node is RigidBody3D:
		var rb3 := node as RigidBody3D
		if props.has("linear_velocity"):
			rb3.linear_velocity = props["linear_velocity"]
		if props.has("angular_velocity"):
			rb3.angular_velocity = props["angular_velocity"]
		if props.has("sleeping"):
			rb3.sleeping = props["sleeping"]
	elif node is RigidBody2D:
		var rb2 := node as RigidBody2D
		if props.has("linear_velocity"):
			rb2.linear_velocity = props["linear_velocity"]
		if props.has("angular_velocity"):
			rb2.angular_velocity = props["angular_velocity"]
		if props.has("sleeping"):
			rb2.sleeping = props["sleeping"]

	if node is Control:
		var ctrl := node as Control
		if props.has("visible"):
			ctrl.visible = props["visible"]
		if props.has("modulate"):
			ctrl.modulate = props["modulate"]
	elif node is CanvasLayer:
		if props.has("visible"):
			(node as CanvasLayer).visible = props["visible"]

	if node is Label and props.has("text"):
		(node as Label).text = props["text"]
	elif node is RichTextLabel and props.has("text"):
		(node as RichTextLabel).text = props["text"]
	elif node is Button:
		var btn := node as Button
		if props.has("text"):
			btn.text = props["text"]
		if props.has("disabled"):
			btn.disabled = props["disabled"]
	elif node is Range and props.has("value"):
		(node as Range).value = props["value"]

	if node is AnimationPlayer and props.has("anim_current"):
		var ap := node as AnimationPlayer
		var anim_name: String = props["anim_current"]
		if anim_name != "" and ap.has_animation(anim_name):
			ap.play(anim_name)
			ap.seek(float(props.get("anim_pos", 0.0)), true)
			if not bool(props.get("anim_playing", false)):
				ap.pause()
		else:
			ap.stop()

	# Restore script vars (deep-cloned so later mutations don't corrupt checkpoint).
	for key in props.keys():
		if str(key).begins_with("script:"):
			var pname: String = str(key).substr(7)
			node.set(pname, _clone_value(props[key]))

	# Restore RandomNumberGenerator state in-place so references stay intact.
	for rname in rng_states.keys():
		var rng_obj = node.get(rname)
		if rng_obj is RandomNumberGenerator:
			var rs: Dictionary = rng_states[rname]
			(rng_obj as RandomNumberGenerator).seed = int(rs["seed"])
			(rng_obj as RandomNumberGenerator).state = int(rs["state"])

func entry_tag_ui(props: Dictionary, is_ui: bool) -> void:
	props["ui_node"] = is_ui

func tx_audit_ux(root: Node, id: String, state_keys: Array = ["hp", "has_key", "game_state", "state", "score", "coins"]) -> Dictionary:
	var diff := tx_diff(root, id)
	if not bool(diff.get("ok", false)):
		return diff

	var changed: Dictionary = diff.get("changed", {})
	var state_changes: Array[Dictionary] = []
	var ui_changes: Array[String] = []
	var saved_nodes: Dictionary = _checkpoints[id]["nodes"]

	for p in changed.keys():
		var fields: Dictionary = changed[p]
		var saved_props: Dictionary = saved_nodes.get(p, {}).get("props", {})
		var is_ui: bool = bool(saved_props.get("ui_node", false)) or fields.has("text") or (fields.has("visible") and str(p).begins_with("HUD"))
		if is_ui:
			ui_changes.append(str(p))
		for fname in fields.keys():
			if state_keys.has(str(fname)):
				state_changes.append({
					"node": str(p),
					"field": str(fname),
					"from": fields[fname].get("from"),
					"to": fields[fname].get("to"),
				})

	var warnings: Array[Dictionary] = []
	if not state_changes.is_empty() and ui_changes.is_empty():
		warnings.append({
			"code": "UX_SILENT_STATE_CHANGE",
			"message": "Gameplay state changed with zero UI/Control feedback changes.",
			"state_changes": state_changes,
		})

	return {
		"ok": true,
		"id": id,
		"state_changes": state_changes,
		"ui_changes": ui_changes,
		"warnings": warnings,
	}

func _diff_node_entry(old_entry: Dictionary, new_entry: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	var op: Dictionary = old_entry["props"]
	var np: Dictionary = new_entry["props"]
	for k in np.keys():
		var label := str(k).substr(7) if str(k).begins_with("script:") else str(k)
		if not op.has(k) or op[k] != np[k]:
			out[label] = {"from": _serialize_for_json(op.get(k)), "to": _serialize_for_json(np[k])}
	var orng: Dictionary = old_entry["rng"]
	var nrng: Dictionary = new_entry["rng"]
	for rk in nrng.keys():
		if not orng.has(rk) or orng[rk] != nrng[rk]:
			out["rng:" + str(rk)] = {"from": orng.get(rk), "to": nrng[rk]}
	return out

func _is_private(pname: String) -> bool:
	for pfx in _SKIP_PROP_PREFIXES:
		if pname.begins_with(pfx):
			return true
	return false

func _is_value_safe(val) -> bool:
	var t := typeof(val)
	return t in [
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING, TYPE_STRING_NAME,
		TYPE_VECTOR2, TYPE_VECTOR2I, TYPE_VECTOR3, TYPE_VECTOR3I, TYPE_VECTOR4,
		TYPE_RECT2, TYPE_TRANSFORM2D, TYPE_TRANSFORM3D, TYPE_QUATERNION,
		TYPE_COLOR, TYPE_NODE_PATH, TYPE_ARRAY, TYPE_DICTIONARY,
		TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_STRING_ARRAY,
		TYPE_PACKED_VECTOR2_ARRAY, TYPE_PACKED_VECTOR3_ARRAY,
	]

func _clone_value(val):
	if val is Array:
		return (val as Array).duplicate(true)
	if val is Dictionary:
		return (val as Dictionary).duplicate(true)
	return val

func _serialize_for_json(val):
	if val is Vector2:
		return [snappedf(val.x, 0.0001), snappedf(val.y, 0.0001)]
	if val is Vector3:
		return [snappedf(val.x, 0.0001), snappedf(val.y, 0.0001), snappedf(val.z, 0.0001)]
	if val is Color:
		return [snappedf(val.r, 0.001), snappedf(val.g, 0.001), snappedf(val.b, 0.001), snappedf(val.a, 0.001)]
	if val is Array:
		var res := []
		for item in val:
			res.append(_serialize_for_json(item))
		return res
	if val is Dictionary:
		var res := {}
		for k in val.keys():
			res[str(k)] = _serialize_for_json(val[k])
		return res
	if val is NodePath:
		return str(val)
	return val
