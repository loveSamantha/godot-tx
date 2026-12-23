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
	if _step_remaining <= 0:
		_stepping = false
		paused = true
		if _pending_step_reply:
			_pending_step_reply = false
			_reply({"ok": true, "stepped_ticks": _last_step_ticks})
	return false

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
