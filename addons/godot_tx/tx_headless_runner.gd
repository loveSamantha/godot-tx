extends SceneTree

## Zero-intrusion headless TCP JSON runner for godot-tx.
## Can launch ANY unmodified Godot 4 game scene without editing its project.godot:
##   Godot --headless --fixed-fps 60 --path <game_dir> --script <path>/tx_headless_runner.gd \
##     -- --tx-scene res://scenes/main.tscn --tx-port 19470

const GodotTxScript = preload("godot_tx.gd")

var _server: TCPServer = TCPServer.new()
var _port: int = 19470
var _tx = GodotTxScript.new()
var _target: Node = null
var _client: StreamPeerTCP = null
var _buf: String = ""
var _stepping: bool = false
var _step_remaining: int = 0
var _pending_step_reply: bool = false
var _pending_reply_kind: String = "step"
var _held_keycodes: Array[int] = []
var _held_actions: Array[String] = []
var _until_rules: Array = []
var _until_baselines: Dictionary = {}
var _until_elapsed: int = 0
var _until_checkpoint_id: String = ""

func _init() -> void:
	call_deferred("_boot")

func _parse_arg(key: String, default_val: String) -> String:
	var args := OS.get_cmdline_user_args()
	for i in range(args.size()):
		if args[i] == key and i + 1 < args.size():
			return args[i + 1]
	return default_val

func _boot() -> void:
	_port = int(_parse_arg("--tx-port", "19470"))
	var scene_path := _parse_arg("--tx-scene", "")
	if scene_path == "":
		scene_path = str(ProjectSettings.get_setting("application/run/main_scene", ""))

	if scene_path == "" or not ResourceLoader.exists(scene_path):
		push_error("godot-tx: invalid --tx-scene: " + scene_path)
		quit(2)
		return

	var packed := load(scene_path) as PackedScene
	_target = packed.instantiate()
	_target.process_mode = Node.PROCESS_MODE_PAUSABLE
	root.add_child(_target)

	# Let initial _ready() and one physics settle frame execute, then freeze time for agent control.
	await physics_frame
	paused = true

	var err := _server.listen(_port, "127.0.0.1")
	if err != OK:
		push_error("godot-tx: failed to bind 127.0.0.1:%d (err=%d)" % [_port, err])
		quit(3)
		return
	print("GODOT_TX_READY:127.0.0.1:%d" % _port)

var _quitting: bool = false

func _process(_delta: float) -> bool:
	if _quitting:
		return true
	if not _server.is_listening():
		return false

	if _client == null and _server.is_connection_available():
		_client = _server.take_connection()
		_buf = ""

	if _client == null:
		return false

	_client.poll()
	var st := _client.get_status()
	if st != StreamPeerTCP.STATUS_CONNECTED and st != StreamPeerTCP.STATUS_CONNECTING:
		_client = null
		_buf = ""
		return false

	if _stepping:
		return false

	var avail := _client.get_available_bytes()
	if avail > 0:
		var chunk := _client.get_utf8_string(avail)
		_buf += chunk
		var nl := _buf.find("\n")
		while nl != -1:
			var line := _buf.substr(0, nl).strip_edges()
			_buf = _buf.substr(nl + 1)
			if line != "":
				_handle_line(line)
			if _stepping or _quitting:
				break
			nl = _buf.find("\n")
	return _quitting

func _physics_process(_delta: float) -> bool:
	if _quitting:
		return true
	if not _stepping:
		return false
	_step_remaining -= 1
	_until_elapsed += 1

	var wake_reason: Dictionary = {}
	if _pending_reply_kind == "run_until":
		wake_reason = _evaluate_wake_rules()

	if not wake_reason.is_empty() or _step_remaining <= 0:
		_release_held_inputs()
		_stepping = false
		paused = true
		if _pending_step_reply:
			_pending_step_reply = false
			if _pending_reply_kind == "run_until":
				var reason := wake_reason if not wake_reason.is_empty() else {"type": "max_ticks"}
				var resp := {
					"ok": true,
					"ticks_elapsed": _until_elapsed,
					"wake_reason": reason,
				}
				if _until_checkpoint_id != "":
					resp["diff"] = _tx.tx_diff(_target, _until_checkpoint_id)
					resp["ux_audit"] = _tx.tx_audit_ux(_target, _until_checkpoint_id)
				_until_rules = []
				_until_baselines = {}
				_reply(resp)
			else:
				_reply({"ok": true, "stepped_ticks": _last_step_ticks})
	return false

func _prepare_wake_baselines(rules: Array) -> void:
	_until_baselines = {}
	for i in range(rules.size()):
		var rule: Dictionary = rules[i]
		var rtype := str(rule.get("type", ""))
		if rtype == "prop_changed":
			var n := _get_node_rel(str(rule.get("path", ".")))
			if n != null:
				_until_baselines[str(i)] = n.get(str(rule.get("prop", "")))
		elif rtype == "stuck":
			var n := _get_node_rel(str(rule.get("path", ".")))
			if n is Node3D:
				_until_baselines[str(i)] = {"pos": (n as Node3D).global_position, "still_ticks": 0}
			elif n is Node2D:
				_until_baselines[str(i)] = {"pos": (n as Node2D).global_position, "still_ticks": 0}

func _evaluate_wake_rules() -> Dictionary:
	for i in range(_until_rules.size()):
		var rule: Dictionary = _until_rules[i]
		var rtype := str(rule.get("type", ""))
		var key := str(i)

		if rtype == "prop_changed":
			var p := str(rule.get("path", "."))
			var prop := str(rule.get("prop", ""))
			var n := _get_node_rel(p)
			if n != null and _until_baselines.has(key):
				var cur = n.get(prop)
				if cur != _until_baselines[key]:
					return {
						"type": "prop_changed",
						"path": p,
						"prop": prop,
						"from": _tx._serialize_for_json(_until_baselines[key]),
						"to": _tx._serialize_for_json(cur),
					}
		elif rtype == "near_node":
			var a := _get_node_rel(str(rule.get("path", ".")))
			var b := _get_node_rel(str(rule.get("target", "")))
			var radius := float(rule.get("radius", 1.5))
			var mode := str(rule.get("mode", "xz"))
			if a != null and b != null:
				var dist := 999999.0
				if a is Node3D and b is Node3D:
					var pa := (a as Node3D).global_position
					var pb := (b as Node3D).global_position
					if mode == "3d":
						dist = pa.distance_to(pb)
					else:
						dist = Vector2(pa.x, pa.z).distance_to(Vector2(pb.x, pb.z))
				elif a is Node2D and b is Node2D:
					dist = (a as Node2D).global_position.distance_to((b as Node2D).global_position)
				if dist <= radius:
					return {
						"type": "near_node",
						"path": str(rule.get("path", ".")),
						"target": str(rule.get("target", "")),
						"distance": snappedf(dist, 0.001),
					}
		elif rtype == "stuck":
			var n := _get_node_rel(str(rule.get("path", ".")))
			var min_dist := float(rule.get("min_dist", 0.05))
			var req_ticks := int(rule.get("ticks", 25))
			if n != null and _until_baselines.has(key):
				var st: Dictionary = _until_baselines[key]
				var cur_pos = (n as Node3D).global_position if n is Node3D else (n as Node2D).global_position
				var moved: float = cur_pos.distance_to(st["pos"])
				if moved < min_dist:
					st["still_ticks"] = int(st["still_ticks"]) + 1
					if int(st["still_ticks"]) >= req_ticks:
						return {
							"type": "stuck",
							"path": str(rule.get("path", ".")),
							"still_ticks": int(st["still_ticks"]),
							"pos": _tx._serialize_for_json(cur_pos),
						}
				else:
					st["pos"] = cur_pos
					st["still_ticks"] = 0
	return {}

func _get_node_rel(p: String) -> Node:
	if p == "." or p == "":
		return _target
	return _target.get_node_or_null(NodePath(p))

func _apply_inputs(keys_raw, actions_raw) -> String:
	_release_held_inputs()
	if keys_raw is Array:
		for k in (keys_raw as Array):
			var kc := _resolve_keycode(str(k))
			if kc == 0:
				_release_held_inputs()
				return str(k)
			var ev := InputEventKey.new()
			ev.keycode = kc as Key
			ev.physical_keycode = kc as Key
			ev.pressed = true
			Input.parse_input_event(ev)
			_held_keycodes.append(kc)
	if actions_raw is Array:
		for a in (actions_raw as Array):
			var act := str(a)
			Input.action_press(act)
			_held_actions.append(act)
	Input.flush_buffered_events()
	return ""

func _release_held_inputs() -> void:
	for kc in _held_keycodes:
		var ev := InputEventKey.new()
		ev.keycode = kc as Key
		ev.physical_keycode = kc as Key
		ev.pressed = false
		Input.parse_input_event(ev)
	_held_keycodes.clear()
	for act in _held_actions:
		Input.action_release(act)
	_held_actions.clear()
	Input.flush_buffered_events()

func _resolve_keycode(name: String) -> int:
	var upper := name.strip_edges().to_upper()
	match upper:
		"W": return KEY_W
		"A": return KEY_A
		"S": return KEY_S
		"D": return KEY_D
		"SPACE": return KEY_SPACE
		"UP": return KEY_UP
		"DOWN": return KEY_DOWN
		"LEFT": return KEY_LEFT
		"RIGHT": return KEY_RIGHT
		"ENTER", "RETURN": return KEY_ENTER
		"ESC", "ESCAPE": return KEY_ESCAPE
		"SHIFT": return KEY_SHIFT
		"CTRL": return KEY_CTRL
		_:
			var kc := OS.find_keycode_from_string(name)
			return int(kc) if kc != KEY_NONE else 0

var _last_step_ticks: int = 0

func _reply(obj: Dictionary) -> void:
	if _client == null:
		return
	var msg := (JSON.stringify(obj) + "\n").to_utf8_buffer()
	_client.put_data(msg)
	# Single-request-per-connection: avoid zombie sockets blocking subsequent MCP tool calls.
	_client.disconnect_from_host()
	_client = null
	_buf = ""

func _handle_line(line: String) -> void:
	var parsed = JSON.parse_string(line)
	if not (parsed is Dictionary):
		_reply({"ok": false, "error": "ERR_INVALID_JSON"})
		return
	var req: Dictionary = parsed
	var cmd := str(req.get("cmd", ""))

	match cmd:
		"ping":
			_reply({
				"ok": true,
				"engine": "godot-tx",
				"paused": paused,
				"checkpoints": _tx.tx_list().size(),
			})
		"tx_save":
			var cid := str(req.get("id", ""))
			if cid == "":
				_reply({"ok": false, "error": "ERR_MISSING_ID"})
				return
			_reply(_tx.tx_save(_target, cid))
		"tx_restore":
			var cid := str(req.get("id", ""))
			_reply(_tx.tx_restore(_target, cid))
		"tx_diff":
			var cid := str(req.get("id", ""))
			_reply(_tx.tx_diff(_target, cid))
		"tx_audit_ux":
			var cid := str(req.get("id", ""))
			var keys_raw = req.get("state_keys", null)
			if keys_raw is Array:
				_reply(_tx.tx_audit_ux(_target, cid, keys_raw))
			else:
				_reply(_tx.tx_audit_ux(_target, cid))
		"tx_list":
			_reply({"ok": true, "checkpoints": _tx.tx_list()})
		"tx_drop":
			var cid := str(req.get("id", ""))
			_reply(_tx.tx_drop(cid))
		"tx_set":
			_reply(_handle_set(req))
		"tx_step":
			var ticks: int = max(1, int(req.get("ticks", 1)))
			_last_step_ticks = ticks
			_step_remaining = ticks
			_pending_reply_kind = "step"
			_pending_step_reply = true
			_stepping = true
			paused = false
		"tx_input":
			var keys_raw = req.get("keys", [])
			var actions_raw = req.get("actions", [])
			var has_keys: bool = (keys_raw is Array) and (keys_raw as Array).size() > 0
			var has_actions: bool = (actions_raw is Array) and (actions_raw as Array).size() > 0
			if not has_keys and not has_actions:
				_reply({"ok": false, "error": "ERR_MISSING_KEYS"})
				return
			var err_in := _apply_inputs(keys_raw, actions_raw)
			if err_in != "":
				_reply({"ok": false, "error": "ERR_UNKNOWN_KEY", "key": err_in})
				return
			var ticks_in: int = max(1, int(req.get("ticks", 1)))
			_last_step_ticks = ticks_in
			_step_remaining = ticks_in
			_until_elapsed = 0
			_pending_reply_kind = "input"
			_pending_step_reply = true
			_stepping = true
			paused = false
		"tx_run_until":
			var keys_u = req.get("keys", [])
			var actions_u = req.get("actions", [])
			var err_u := _apply_inputs(keys_u, actions_u)
			if err_u != "":
				_reply({"ok": false, "error": "ERR_UNKNOWN_KEY", "key": err_u})
				return
			var rules_raw = req.get("wake_on", [])
			_until_rules = rules_raw if (rules_raw is Array) else []
			_until_checkpoint_id = str(req.get("checkpoint_id", ""))
			_prepare_wake_baselines(_until_rules)
			var max_t: int = max(1, int(req.get("max_ticks", 120)))
			_last_step_ticks = max_t
			_step_remaining = max_t
			_until_elapsed = 0
			_pending_reply_kind = "run_until"
			_pending_step_reply = true
			_stepping = true
			paused = false
		"tx_quit":
			_reply({"ok": true, "quitting": true})
			_server.stop()
			_quitting = true
			quit(0)
		_:
			_reply({"ok": false, "error": "ERR_UNKNOWN_CMD", "cmd": cmd})

func _handle_set(req: Dictionary) -> Dictionary:
	var p := str(req.get("path", "."))
	var prop := str(req.get("prop", ""))
	if prop == "":
		return {"ok": false, "error": "ERR_MISSING_PROP"}
	var n := _target if p == "." else _target.get_node_or_null(NodePath(p))
	if n == null or not is_instance_valid(n):
		return {"ok": false, "error": "ERR_NODE_NOT_FOUND", "path": p}

	var raw_val = req.get("value")
	var current = n.get(prop)
	var coerced = raw_val
	if current is Vector3 and raw_val is Array and raw_val.size() == 3:
		coerced = Vector3(float(raw_val[0]), float(raw_val[1]), float(raw_val[2]))
	elif current is Vector2 and raw_val is Array and raw_val.size() == 2:
		coerced = Vector2(float(raw_val[0]), float(raw_val[1]))

	n.set(prop, coerced)
	return {"ok": true, "path": p, "prop": prop}
