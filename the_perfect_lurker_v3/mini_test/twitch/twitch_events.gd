extends Gift
class_name TwitchEvents

@export var text_commands_enabled: bool

@onready var event_stream: EventStream = $'../event_stream'
@onready var lurker_gang: LurkerGang = $'../lurker_gang'
#custom_id for channel points
var perfect_lurker_channel_id = "a374b031-d275-4660-9755-9a9977e7f3ae"
var talking_lurker_id = "d229fa01-0b61-46e7-9c3c-a1110a7d03d4"
var yellow_channel_point = "bb5f96f3-714d-4b09-9203-9b698a97aa7f"
var red_channel_point = "c72d18f9-4bbf-4b9d-8839-55c49042c22d"
var blue_channel_point = "6faf803c-b051-4533-b86a-95a5955eace3"
var shield_channel_point = "67313597-0928-46e8-97d3-f7241ec778ed"
var pit_channel_point = "ae1ee0c8-7e80-4ed5-bead-d083d0f64022"


var join_reward: String  #replace this with actual channel points
var trap_reward: String
var missile_reward: String
var leave_pit_reward: String
var score_board: String
@export_range(5.0, 300.0, 1.0, "suffix:sec") var chat_sync_interval_seconds: float = 30.0
const RECONNECT_DELAY_SEC := 5.0
const HEALTHCHECK_INTERVAL_SEC := 30.0
const REWARD_PRESENCE_GRACE_SEC := 60.0
const MAX_RECONNECT_ATTEMPTS := 12
const MAX_RECONNECT_DELAY_SEC := 300.0  # 5 minutes cap for exponential backoff
const PERIODIC_RETRY_DELAY_SEC := 600.0  # 10 minutes for periodic retries

var login_client_id: String = ""
var login_client_secret: String = ""
var login_channel: String = ""
var reconnect_in_progress: bool = false
var reconnect_attempt_count: int = 0
var reconnect_exhausted: bool = false
var periodic_retry: bool = false
var current_reconnect_delay: float = RECONNECT_DELAY_SEC
var reconnect_timer: Timer
var irc_reconnect_in_progress: bool = false
var irc_reconnect_attempt_count: int = 0
var irc_reconnect_exhausted: bool = false
var irc_periodic_retry: bool = false
var irc_current_reconnect_delay: float = RECONNECT_DELAY_SEC
var irc_reconnect_timer: Timer
var eventsub_reconnect_in_progress: bool = false
var eventsub_reconnect_attempt_count: int = 0
var eventsub_reconnect_exhausted: bool = false
var eventsub_periodic_retry: bool = false
var eventsub_current_reconnect_delay: float = RECONNECT_DELAY_SEC
var eventsub_reconnect_timer: Timer
var health_timer: Timer
var chat_sync_timer: Timer
var status_layer: CanvasLayer
var status_label: Label
const CHAT_NAMES_SNAPSHOT_PATH := "user://results/chat_names.txt"
var active_chat_users: Dictionary = {}
var reward_presence_grace_until: Dictionary = {}
var names_snapshot_users: Dictionary = {}
var names_refresh_in_progress: bool = false
var names_command_supported: bool = true

func _ready() -> void:
	event_stream.send_chat.connect(chat)
	event_stream.system_message.connect(chat)
	chat_message.connect(on_chat)
	event.connect(on_event)
	unhandled_message.connect(_on_unhandled_irc_message)
	twitch_connected.connect(_on_twitch_connected)
	twitch_disconnected.connect(_on_twitch_disconnected)
	twitch_unavailable.connect(_on_twitch_unavailable)
	events_connected.connect(_on_events_connected)
	events_disconnected.connect(_on_events_disconnected)
	events_unavailable.connect(_on_events_unavailable)
	user_token_invalid.connect(_on_user_token_invalid)
	_setup_status_label()
	_update_status_label("Disconnected")

	reconnect_timer = Timer.new()
	reconnect_timer.one_shot = true
	reconnect_timer.wait_time = RECONNECT_DELAY_SEC
	reconnect_timer.timeout.connect(_on_reconnect_timer_timeout)
	add_child(reconnect_timer)

	irc_reconnect_timer = Timer.new()
	irc_reconnect_timer.one_shot = true
	irc_reconnect_timer.wait_time = RECONNECT_DELAY_SEC
	irc_reconnect_timer.timeout.connect(_on_irc_reconnect_timer_timeout)
	add_child(irc_reconnect_timer)

	eventsub_reconnect_timer = Timer.new()
	eventsub_reconnect_timer.one_shot = true
	eventsub_reconnect_timer.wait_time = RECONNECT_DELAY_SEC
	eventsub_reconnect_timer.timeout.connect(_on_eventsub_reconnect_timer_timeout)
	add_child(eventsub_reconnect_timer)

	health_timer = Timer.new()
	health_timer.one_shot = false
	health_timer.wait_time = HEALTHCHECK_INTERVAL_SEC
	health_timer.timeout.connect(_healthcheck_connection)
	add_child(health_timer)
	health_timer.start()

	chat_sync_timer = Timer.new()
	chat_sync_timer.one_shot = false
	chat_sync_timer.wait_time = chat_sync_interval_seconds
	chat_sync_timer.timeout.connect(_on_chat_sync_timer_timeout)
	add_child(chat_sync_timer)
	chat_sync_timer.start()
	_write_chat_names_snapshot_file()


func try_login(
	client_id_edit: String,
	client_secret_edit: String,
	channel_edit: String,
):
	# Seed runtime credentials from UI and start connect workflow.
	login_client_id = client_id_edit
	login_client_secret = client_secret_edit
	login_channel = channel_edit.to_lower()
	reconnect_in_progress = false
	reconnect_attempt_count = 0
	reconnect_exhausted = false
	periodic_retry = false
	current_reconnect_delay = RECONNECT_DELAY_SEC
	irc_reconnect_in_progress = false
	irc_reconnect_attempt_count = 0
	irc_reconnect_exhausted = false
	irc_periodic_retry = false
	irc_current_reconnect_delay = RECONNECT_DELAY_SEC
	eventsub_reconnect_in_progress = false
	eventsub_reconnect_attempt_count = 0
	eventsub_reconnect_exhausted = false
	eventsub_periodic_retry = false
	eventsub_current_reconnect_delay = RECONNECT_DELAY_SEC
	await _connect_and_subscribe()

func _emit_connection_confirmation() -> void:
	if login_channel == "":
		return
	if connected and channels.has(login_channel):
		chat("Twitch connection restored.", login_channel)
		return
	if connected and channels.size() == 1:
		chat("Twitch connection restored.", channels.keys()[0])
		return
	event_stream.system_message.emit("Twitch connection restored.")

func _connect_and_subscribe() -> void:
	# Unified path used for first login and all reconnect attempts.
	_load_login_from_settings_if_needed()
	if login_client_id == "" or login_client_secret == "" or login_channel == "":
		_update_status_label("Missing Login Settings")
		return
	_update_status_label("Connecting...")
	await(authenticate(login_client_id, login_client_secret))
	await _connect_irc_only()
	await _connect_eventsub_only()
	await _subscribe_core_events()
	reconnect_in_progress = false
	reconnect_attempt_count = 0
	reconnect_exhausted = false
	periodic_retry = false
	current_reconnect_delay = RECONNECT_DELAY_SEC
	_update_status_label("Connected")
	# Restore session state saved during token-invalid or prior crash
	if lurker_gang != null:
		lurker_gang._load_session_state()
	if login_channel != "":
		_emit_connection_confirmation()

func _connect_irc_only() -> void:
	var success = await(connect_to_irc())
	if not success:
		irc_reconnect_in_progress = true
		return
	request_caps()
	# Always rejoin the configured channel after reconnecting.
	# Channels may still be tracked locally from before the disconnect,
	# but the IRC session itself may no longer be in that channel.
	join_channel(login_channel)
	await(channel_data_received)
	_request_chat_names_refresh()
	irc_reconnect_in_progress = false
	irc_reconnect_attempt_count = 0
	irc_reconnect_exhausted = false
	irc_periodic_retry = false
	irc_current_reconnect_delay = RECONNECT_DELAY_SEC
	print("[TWITCH] IRC connected successfully.")

func _connect_eventsub_only() -> void:
	var eventsub_ok = await(connect_to_eventsub())
	if not eventsub_ok:
		eventsub_reconnect_in_progress = true
		return
	eventsub_reconnect_in_progress = false
	eventsub_reconnect_attempt_count = 0
	eventsub_reconnect_exhausted = false
	eventsub_periodic_retry = false
	eventsub_current_reconnect_delay = RECONNECT_DELAY_SEC
	print("[TWITCH] EventSub connected successfully.")

func _subscribe_core_events() -> void:
	# Refer to https://dev.twitch.tv/docs/eventsub/eventsub-subscription-types/ for details on
	# what events exist, which API versions are available and which conditions are required.
	# Make sure your token has all required scopes for the event.
	await (subscribe_event(
		"channel.channel_points_custom_reward_redemption.add",
		1, { "broadcaster_user_id": user_id },
	)
	)

func _schedule_reconnect(reason: String) -> void:
	# Debounced reconnect scheduling: only one reconnect timer at a time.
	_load_login_from_settings_if_needed()
	if login_client_id == "" or login_client_secret == "" or login_channel == "":
		return
	if reconnect_exhausted:
		return
	if reconnect_in_progress:
		return
	reconnect_in_progress = true
	reconnect_attempt_count = 0
	periodic_retry = false
	current_reconnect_delay = RECONNECT_DELAY_SEC
	reconnect_timer.wait_time = current_reconnect_delay
	_update_status_label("Reconnecting...")
	print("[TWITCH] Scheduling reconnect: ", reason)
	if reconnect_timer.is_stopped():
		reconnect_timer.start()

func _schedule_irc_reconnect(reason: String) -> void:
	# Separate IRC reconnect scheduling.
	_load_login_from_settings_if_needed()
	if login_client_id == "" or login_client_secret == "" or login_channel == "":
		return
	if irc_reconnect_exhausted:
		return
	if irc_reconnect_in_progress:
		return
	irc_reconnect_in_progress = true
	irc_reconnect_attempt_count = 0
	irc_periodic_retry = false
	irc_current_reconnect_delay = RECONNECT_DELAY_SEC
	irc_reconnect_timer.wait_time = irc_current_reconnect_delay
	print("[TWITCH] Scheduling IRC reconnect: ", reason)
	if irc_reconnect_timer.is_stopped():
		irc_reconnect_timer.start()

func _schedule_eventsub_reconnect(reason: String) -> void:
	# Separate EventSub reconnect scheduling.
	_load_login_from_settings_if_needed()
	if login_client_id == "" or login_client_secret == "" or login_channel == "":
		return
	if eventsub_reconnect_exhausted:
		return
	if eventsub_reconnect_in_progress:
		return
	eventsub_reconnect_in_progress = true
	eventsub_reconnect_attempt_count = 0
	eventsub_periodic_retry = false
	eventsub_current_reconnect_delay = RECONNECT_DELAY_SEC
	eventsub_reconnect_timer.wait_time = eventsub_current_reconnect_delay
	print("[TWITCH] Scheduling EventSub reconnect: ", reason)
	if eventsub_reconnect_timer.is_stopped():
		eventsub_reconnect_timer.start()

func _on_reconnect_timer_timeout() -> void:
	if reconnect_attempt_count >= MAX_RECONNECT_ATTEMPTS:
		if not periodic_retry:
			# Switch to periodic retry mode
			periodic_retry = true
			reconnect_attempt_count = 0
			current_reconnect_delay = PERIODIC_RETRY_DELAY_SEC
			reconnect_timer.wait_time = current_reconnect_delay
			reconnect_timer.start()
			_update_status_label("Disconnected (Periodic Retry)")
			print("[TWITCH] Switching to periodic retry every ", PERIODIC_RETRY_DELAY_SEC, " seconds.")
			if login_channel != "":
				event_stream.system_message.emit("Twitch reconnect switched to periodic retry. Will try again in " + str(PERIODIC_RETRY_DELAY_SEC) + " seconds.")
		else:
			# In periodic mode, reset attempt count and try again
			reconnect_attempt_count = 0
			print("[TWITCH] Periodic retry attempt...")
			_update_status_label("Reconnecting...")
			await _connect_and_subscribe()
		return

	reconnect_attempt_count += 1
	print("[TWITCH] Attempting reconnect (", reconnect_attempt_count, "/", MAX_RECONNECT_ATTEMPTS, ") with delay ", current_reconnect_delay, "s...")
	_update_status_label("Reconnecting...")
	await _connect_and_subscribe()
	# If reconnect flag is still set (partial failure), keep retrying.
	if reconnect_in_progress:
		current_reconnect_delay = min(current_reconnect_delay * 2.0, MAX_RECONNECT_DELAY_SEC)
		reconnect_timer.wait_time = current_reconnect_delay
		reconnect_timer.start()
	if reconnect_in_progress:
		reconnect_timer.start()

func _on_irc_reconnect_timer_timeout() -> void:
	if irc_reconnect_attempt_count >= MAX_RECONNECT_ATTEMPTS:
		if not irc_periodic_retry:
			irc_periodic_retry = true
			irc_reconnect_attempt_count = 0
			irc_current_reconnect_delay = PERIODIC_RETRY_DELAY_SEC
			irc_reconnect_timer.wait_time = irc_current_reconnect_delay
			irc_reconnect_timer.start()
			print("[TWITCH] IRC switching to periodic retry every ", PERIODIC_RETRY_DELAY_SEC, " seconds.")
		else:
			irc_reconnect_attempt_count = 0
			print("[TWITCH] IRC periodic retry attempt...")
			await _connect_irc_only()
		return

	irc_reconnect_attempt_count += 1
	print("[TWITCH] Attempting IRC reconnect (", irc_reconnect_attempt_count, "/", MAX_RECONNECT_ATTEMPTS, ") with delay ", irc_current_reconnect_delay, "s...")
	await _connect_irc_only()
	if irc_reconnect_in_progress:
		irc_current_reconnect_delay = min(irc_current_reconnect_delay * 2.0, MAX_RECONNECT_DELAY_SEC)
		irc_reconnect_timer.wait_time = irc_current_reconnect_delay
		irc_reconnect_timer.start()

func _on_eventsub_reconnect_timer_timeout() -> void:
	if eventsub_reconnect_attempt_count >= MAX_RECONNECT_ATTEMPTS:
		if not eventsub_periodic_retry:
			eventsub_periodic_retry = true
			eventsub_reconnect_attempt_count = 0
			eventsub_current_reconnect_delay = PERIODIC_RETRY_DELAY_SEC
			eventsub_reconnect_timer.wait_time = eventsub_current_reconnect_delay
			eventsub_reconnect_timer.start()
			print("[TWITCH] EventSub switching to periodic retry every ", PERIODIC_RETRY_DELAY_SEC, " seconds.")
		else:
			eventsub_reconnect_attempt_count = 0
			print("[TWITCH] EventSub periodic retry attempt...")
			await _connect_eventsub_only()
		return

	eventsub_reconnect_attempt_count += 1
	print("[TWITCH] Attempting EventSub reconnect (", eventsub_reconnect_attempt_count, "/", MAX_RECONNECT_ATTEMPTS, ") with delay ", eventsub_current_reconnect_delay, "s...")
	await _connect_eventsub_only()
	if eventsub_reconnect_in_progress:
		eventsub_current_reconnect_delay = min(eventsub_current_reconnect_delay * 2.0, MAX_RECONNECT_DELAY_SEC)
		eventsub_reconnect_timer.wait_time = eventsub_current_reconnect_delay
		eventsub_reconnect_timer.start()

func _healthcheck_connection() -> void:
	# Periodic watchdog for both IRC and EventSub sockets.
	_load_login_from_settings_if_needed()
	if login_client_id == "" or login_channel == "":
		return
	if websocket == null or websocket.get_ready_state() != WebSocketPeer.STATE_OPEN or not connected:
		_schedule_irc_reconnect("IRC not connected")
	if eventsub == null or eventsub.get_ready_state() != WebSocketPeer.STATE_OPEN or not eventsub_connected:
		_schedule_eventsub_reconnect("EventSub not connected")

func _on_twitch_disconnected() -> void:
	_update_status_label("IRC Disconnected")
	_schedule_irc_reconnect("IRC disconnected")

func _on_twitch_unavailable() -> void:
	_update_status_label("IRC Disconnected")
	_schedule_irc_reconnect("IRC unavailable")

func _on_events_disconnected() -> void:
	_update_status_label("EventSub Disconnected")
	_schedule_eventsub_reconnect("EventSub disconnected")

func _on_events_unavailable() -> void:
	_update_status_label("EventSub Disconnected")
	_schedule_eventsub_reconnect("EventSub unavailable")

func _on_user_token_invalid() -> void:
	# Token loop can raise this after repeated refresh failures.
	_update_status_label("Token Invalid")
	# Persist minimal session state before forcing interactive re-auth so we can resume afterward.
	if lurker_gang != null:
		lurker_gang.save_session_state()
	_schedule_reconnect("Token invalid")

func _on_chat_sync_timer_timeout() -> void:
	_request_chat_names_refresh()

func _on_twitch_connected() -> void:
	if eventsub_connected:
		_update_status_label("Connected")
	else:
		_update_status_label("Connecting...")

func _on_events_connected() -> void:
	if connected:
		_update_status_label("Connected")
	else:
		_update_status_label("Connecting...")

func _load_login_from_settings_if_needed() -> void:
	if login_client_id != "" and login_client_secret != "" and login_channel != "":
		return
	var settings_path := "user://settings.dat"
	if not FileAccess.file_exists(settings_path):
		return
	var f := FileAccess.open(settings_path, FileAccess.READ)
	if f == null:
		return
	var parsed = JSON.parse_string(f.get_as_text())
	if typeof(parsed) != TYPE_DICTIONARY:
		return
	if login_client_id == "":
		login_client_id = str(parsed.get("client_id", "")).strip_edges()
	if login_client_secret == "":
		login_client_secret = str(parsed.get("client_secret", "")).strip_edges()
	if login_channel == "":
		login_channel = str(parsed.get("channel", "")).strip_edges().to_lower()

func _setup_status_label() -> void:
	status_layer = CanvasLayer.new()
	status_layer.layer = 100
	status_layer.name = "twitch_status_layer"
	call_deferred("add_child", status_layer)

	status_label = Label.new()
	status_label.name = "twitch_status_label"
	status_label.text = "Twitch: Disconnected"
	status_label.position = Vector2(12, 12)
	status_layer.call_deferred("add_child", status_label)

func _update_status_label(status_text: String) -> void:
	if status_label == null:
		return
	status_label.text = "Twitch: " + status_text

func _apply_chat_source_of_truth(snapshot_users: Dictionary, reason: String) -> void:
	active_chat_users = snapshot_users.duplicate()
	_write_chat_names_snapshot_file()
	_sync_lurkers_with_chat_presence()
	if OS.is_debug_build():
		print("[CHAT_SOT] ", reason, " users=", active_chat_users.size())

func _set_chat_user_presence(user_name: String, is_present: bool, reason: String) -> void:
	if user_name == "":
		return
	var user_key = user_name.to_lower()
	if is_present:
		active_chat_users[user_key] = true
		reward_presence_grace_until.erase(user_key)
	else:
		active_chat_users.erase(user_key)
	_write_chat_names_snapshot_file()
	_sync_lurkers_with_chat_presence()
	if OS.is_debug_build():
		print("[CHAT_SOT] ", reason, " user=", user_key, " present=", is_present)

func _grant_reward_presence_grace(user_name: String, reason: String) -> void:
	if user_name == "":
		return
	var user_key = user_name.to_lower()
	reward_presence_grace_until[user_key] = Time.get_unix_time_from_system() + REWARD_PRESENCE_GRACE_SEC
	if OS.is_debug_build():
		print("[CHAT_SOT] grace user=", user_key, " until=", reward_presence_grace_until[user_key], " reason=", reason)

func _write_chat_names_snapshot_file() -> void:
	var ensure_dir_err = DirAccess.make_dir_recursive_absolute("user://results")
	if ensure_dir_err != OK and ensure_dir_err != ERR_ALREADY_EXISTS:
		push_warning("Failed creating results dir for chat snapshot: " + str(ensure_dir_err))
		return

	var chat_names: Array[String] = []
	for user_name in active_chat_users.keys():
		chat_names.append(str(user_name))
	chat_names.sort()

	var output = FileAccess.open(CHAT_NAMES_SNAPSHOT_PATH, FileAccess.WRITE)
	if output == null:
		push_warning("Failed writing chat snapshot to " + CHAT_NAMES_SNAPSHOT_PATH)
		return

	for user_name in chat_names:
		output.store_line(user_name)

func _request_chat_names_refresh() -> void:
	if login_channel == "":
		return
	if not names_command_supported:
		return
	if websocket == null or websocket.get_ready_state() != WebSocketPeer.STATE_OPEN or not connected:
		_schedule_reconnect("IRC not connected for NAMES refresh")
		return
	names_refresh_in_progress = true
	names_snapshot_users.clear()
	send("NAMES #" + login_channel)

func _on_unhandled_irc_message(message: String, _tags: Dictionary) -> void:
	# Track real-time JOIN/PART updates
	if " JOIN #" in message:
		var join_name = _extract_irc_user_name(message)
		_set_chat_user_presence(join_name, true, "JOIN")
		return
	if " PART #" in message:
		var part_name = _extract_irc_user_name(message)
		_set_chat_user_presence(part_name, false, "PART")
		return

	# NAMES payload chunks
	if " 353 " in message:
		var target_users = names_snapshot_users if names_refresh_in_progress else active_chat_users
		for user_name in _extract_names_users(message):
			target_users[user_name] = true
		return

	# Some Twitch IRC setups reject NAMES with 421 Unknown command.
	# If that happens, disable periodic NAMES refresh and rely on JOIN/PART + chat activity.
	if " 421 " in message and " NAMES " in message:
		names_command_supported = false
		names_refresh_in_progress = false
		if OS.is_debug_build():
			print("[CHAT_SOT] NAMES unsupported by server; using JOIN/PART presence fallback")
		return

	# End of NAMES list
	if " 366 " in message and names_refresh_in_progress:
		_apply_chat_source_of_truth(names_snapshot_users, "NAMES_366")
		names_refresh_in_progress = false

func _extract_irc_user_name(message: String) -> String:
	if not message.begins_with(":"):
		return ""
	var bang_idx = message.find("!")
	if bang_idx <= 1:
		return ""
	return message.substr(1, bang_idx - 1).to_lower()

func _extract_names_users(message: String) -> Array[String]:
	var names_list: Array[String] = []
	var colon_idx = message.find(" :")
	if colon_idx == -1:
		return names_list
	var payload = message.substr(colon_idx + 2)
	for raw_name in payload.split(" ", false):
		var cleaned = raw_name.strip_edges()
		while cleaned.begins_with("@") or cleaned.begins_with("+") or cleaned.begins_with("%") or cleaned.begins_with("&") or cleaned.begins_with("~"):
			cleaned = cleaned.substr(1)
		cleaned = cleaned.to_lower()
		if cleaned != "":
			names_list.append(cleaned)
	return names_list

func _sync_lurkers_with_chat_presence() -> void:
	var now_unix = Time.get_unix_time_from_system()
	for user_name in lurker_gang.lurkers.keys():
		var lurker = lurker_gang.lurkers[user_name]
		var user_key = user_name.to_lower()
		var in_chat = active_chat_users.has(user_key)
		var grace_until = float(reward_presence_grace_until.get(user_key, 0.0))
		var grace_active = grace_until > now_unix
		if in_chat:
			reward_presence_grace_until.erase(user_key)
			if lurker.state == Lurker.RaceState.InThePit:
				event_stream.leave_the_pit.emit(user_name)
		else:
			if grace_active:
				if OS.is_debug_build():
					print("[CHAT_SOT] grace skip pit user=", user_key, " state=", lurker.state, " now=", now_unix, " until=", grace_until)
				continue
			reward_presence_grace_until.erase(user_key)
			if lurker.state == Lurker.RaceState.Racing or lurker.state == Lurker.RaceState.LeavingThePit or lurker.state == Lurker.RaceState.Stunned:
				event_stream.send_to_pit.emit(user_name)
	
func on_chat(sender_data: SenderData, msg: String) -> void:
	var user_key = sender_data.user.to_lower()
	# Chat activity is authoritative evidence user is present in channel.
	_set_chat_user_presence(user_key, true, "CHAT")
	if _is_channel_point_message(sender_data):
		if OS.is_debug_build():
			var reward_id = str(sender_data.tags.get("custom-reward-id", ""))
			print("[REWARD CHAT SKIP] ", user_key, " reward_id=", reward_id, " msg=", msg)
		return
	var is_command = msg.begins_with("!")
	var is_host_command = is_command and _is_broadcaster_user(user_key)
	if !text_commands_enabled:
		if is_host_command:
			print("[HOST_CMD_AUDIT] user=", user_key, " command=", msg.to_lower(), " chat=NOT_SENT reason=text_commands_disabled")
		elif is_command:
			print("[VIEWER_CMD_AUDIT] user=", user_key, " command=", msg.to_lower(), " chat=NOT_SENT reason=text_commands_disabled")
		event_stream.lurker_chat.emit(user_key)
		return

	if msg.begins_with("!"):
		print("[COMMAND] ", sender_data.user, ": ", msg)

	var parts = msg.split(" ", false)
	var command = msg
	if parts.size() > 0:
		command = parts[0].to_lower()
	var command_chat_queue_before = chat_queue.size()

	match command:
		"!join":
			var user_data = await user_data_by_name(sender_data.user)
			var profile_image_url = str(user_data.get("profile_image_url", ""))
			event_stream.join_race_attempted.emit(user_key, profile_image_url)
		"!trap":
			event_stream.trap_drop_attempted.emit(user_key)
		"!missile", "!missle":
			event_stream.missle_launch_attempted.emit(user_key)
		"!leave":
			event_stream.leave_race_attempted.emit(user_key)
		"!kick":
			if _is_broadcaster_user(user_key):
				if parts.size() > 1:
					var target_user = parts[1].strip_edges().to_lower()
					if target_user != _get_broadcaster_login():
						event_stream.kick_user.emit(target_user)
			event_stream.lurker_chat.emit(user_key)
		"!unban":
			if _is_broadcaster_user(user_key):
				if parts.size() > 1:
					var target_user = parts[1].strip_edges().to_lower()
					event_stream.unban_user.emit(target_user)
			event_stream.lurker_chat.emit(user_key)
		"!place":
			_handle_place_command(user_key)
		"!defense":
			_handle_defense_command(user_key)
		"!rival", "!rivial":
			_handle_faaa_command(user_key)
		"!snapshot":
			if _is_broadcaster_user(user_key):
				lurker_gang.create_snapshot()
			else:
				chat("Only the broadcaster can use !snapshot")
		"!result":
			if _is_broadcaster_user(user_key):
				lurker_gang.create_result()
			else:
				chat("Only the broadcaster can use !result")
		"!lurkerhelp":
			_handle_lurker_help_command()
		_:
			# Any non-command chat message - emit lurker_chat to reset idle timer
			event_stream.lurker_chat.emit(user_key)

	if is_command:
		var command_chat_queue_after = chat_queue.size()
		var queued_delta = command_chat_queue_after - command_chat_queue_before
		if is_host_command:
			if queued_delta > 0:
				print("[HOST_CMD_AUDIT] user=", user_key, " command=", command, " chat=SENT queued=", queued_delta)
			else:
				print("[HOST_CMD_AUDIT] user=", user_key, " command=", command, " chat=NOT_SENT")
		else:
			if queued_delta > 0:
				print("[VIEWER_CMD_AUDIT] user=", user_key, " command=", command, " chat=SENT queued=", queued_delta)
			else:
				print("[VIEWER_CMD_AUDIT] user=", user_key, " command=", command, " chat=NOT_SENT")
		
		


func on_event(type: String, data: Dictionary) -> void:
	print(type,data)
	match type:
		"channel.channel_points_custom_reward_redemption.add":
			var user_login = data["user_login"].to_lower()
			# Reward redemptions are strong evidence user is present even if chat/NAMES lags.
			_set_chat_user_presence(user_login, true, "REWARD")
			_grant_reward_presence_grace(user_login, "REWARD_REDEMPTION")
			match data["reward"]["id"]:
				join_reward:
					var user_data = await user_data_by_name(data["user_name"])
					var profile_image_url = str(user_data.get("profile_image_url", ""))
					event_stream.join_race_attempted.emit(user_login, profile_image_url)
				trap_reward:
					event_stream.trap_drop_attempted.emit(user_login)
				missile_reward:
					event_stream.missle_launch_attempted.emit(user_login)
				leave_pit_reward:
					event_stream.leave_the_pit.emit(user_login)
				shield_channel_point:
					event_stream.grant_shield.emit(user_login)
func _is_channel_point_message(sender_data: SenderData) -> bool:
	if not sender_data.tags.has("custom-reward-id"):
		return false
	var reward_id = str(sender_data.tags.get("custom-reward-id", "")).strip_edges()
	return reward_id != ""

func _handle_lurker_help_command() -> void:
	chat("Lurker Help | Anyone: !join !trap !missile(!missle) !leave !place !defense !rival(!rivial) !lurkerhelp")
	chat("Broadcaster only: !kick <user> !unban <user> !snapshot !result")
	chat("Tip: channel point rewards also support join/trap/missile/leave pit/shield")

func _get_broadcaster_login() -> String:
	if login_channel != "":
		return login_channel.to_lower()
	return "codingwithstrangers"

func _is_broadcaster_user(user_key: String) -> bool:
	return user_key.to_lower() == _get_broadcaster_login()

func _handle_place_command(user_name: String) -> void:
	if not lurker_gang.lurkers.has(user_name):
		chat(user_name + " is not in the race!")
		return
	
	if lurker_gang.rankings.is_empty():
		chat("Rankings are empty - no one has data yet!")
		return
	
	var rank_index = lurker_gang.rankings.find(user_name)
	if rank_index == -1:
		chat(user_name + " not found in rankings!")
		return
	
	var current_place = rank_index + 1
	var chasing = ""
	var chased_by = ""
	
	if current_place > 1 and rank_index > 0:
		chasing = lurker_gang.rankings[rank_index - 1]
	
	if current_place < lurker_gang.rankings.size():
		chased_by = lurker_gang.rankings[rank_index + 1]
	
	var message = user_name + " is in place #" + str(current_place)
	if chasing:
		message += " - Chasing: " + chasing
	if chased_by:
		message += " - Chased by: " + chased_by
	
	print("!place command output: ", message)
	chat(message)

func _handle_defense_command(user_name: String) -> void:
	if not lurker_gang.attacker_details.has(user_name):
		chat(user_name + " has not been hit by any traps!")
		return
	
	var attacker_data = lurker_gang.attacker_details[user_name]
	var yellow_attackers = attacker_data.get("yellow_attack", {})
	var red_attackers = attacker_data.get("red_shell", {})
	
	# Find top attacker for each trap type
	var top_yellow_attacker = ""
	var top_yellow_count = 0
	var top_red_attacker = ""
	var top_red_count = 0
	
	for attacker in yellow_attackers.keys():
		var count = yellow_attackers[attacker]
		if count > top_yellow_count:
			top_yellow_attacker = attacker
			top_yellow_count = count
	
	for attacker in red_attackers.keys():
		var count = red_attackers[attacker]
		if count > top_red_count:
			top_red_attacker = attacker
			top_red_count = count
	
	var yellow_total = yellow_attackers.values().reduce(func(a, b): return a + b, 0) if yellow_attackers else 0
	var red_total = red_attackers.values().reduce(func(a, b): return a + b, 0) if red_attackers else 0
	
	# Calculate shield hits
	var shield_attackers = lurker_gang.shield_hits_on_user.get(user_name, {}) if lurker_gang.shield_hits_on_user.has(user_name) else {}
	var shield_hits_received = shield_attackers.values().reduce(func(a, b): return a + b, 0) if shield_attackers else 0
	var top_shield_attacker = ""
	var top_shield_count = 0
	for attacker in shield_attackers.keys():
		var count = shield_attackers[attacker]
		if count > top_shield_count:
			top_shield_attacker = attacker
			top_shield_count = count
	
	var message = user_name + " hit by: Yellow=" + str(yellow_total)
	if top_yellow_attacker and top_yellow_count > 0:
		message += " (mostly by " + top_yellow_attacker + ": " + str(top_yellow_count) + ")"
	message += " Red=" + str(red_total)
	if top_red_attacker and top_red_count > 0:
		message += " (mostly by " + top_red_attacker + ": " + str(top_red_count) + ")"
	message += " | Shield Hit: " + str(shield_hits_received)
	if top_shield_attacker and top_shield_count > 0:
		message += " (mostly by " + top_shield_attacker + ": " + str(top_shield_count) + ")"
	
	chat(message)

func _handle_faaa_command(user_name: String) -> void:
	if not lurker_gang.victim_details.has(user_name):
		chat(user_name + " has not thrown any traps!")
		return
	
	var victim_data = lurker_gang.victim_details[user_name]
	var yellow_victims = victim_data.get("yellow_attack", {})
	var red_victims = victim_data.get("red_shell", {})
	
	# Find top victim for each trap type
	var top_yellow_victim = ""
	var top_yellow_count = 0
	var top_red_victim = ""
	var top_red_count = 0
	
	for victim in yellow_victims.keys():
		var count = yellow_victims[victim]
		if count > top_yellow_count:
			top_yellow_victim = victim
			top_yellow_count = count
	
	for victim in red_victims.keys():
		var count = red_victims[victim]
		if count > top_red_count:
			top_red_victim = victim
			top_red_count = count
	
	var yellow_total = yellow_victims.values().reduce(func(a, b): return a + b, 0) if yellow_victims else 0
	var red_total = red_victims.values().reduce(func(a, b): return a + b, 0) if red_victims else 0
	
	# Calculate shield breakers and shield hits
	var shield_breakers = lurker_gang.shield_breaker_details.get(user_name, {}).values().reduce(func(a, b): return a + b, 0) if lurker_gang.shield_breaker_details.has(user_name) else 0
	var shield_hits_total = 0
	if lurker_gang.shield_hit_details.has(user_name):
		for trap_type in lurker_gang.shield_hit_details[user_name].values():
			shield_hits_total += trap_type.values().reduce(func(a, b): return a + b, 0)
	
	var message = user_name + " threw: Yellow=" + str(yellow_total)
	if top_yellow_victim and top_yellow_count > 0:
		message += " (mostly at " + top_yellow_victim + ": " + str(top_yellow_count) + ")"
	message += " Red=" + str(red_total)
	if top_red_victim and top_red_count > 0:
		message += " (mostly at " + top_red_victim + ": " + str(top_red_count) + ")"
	message += " | Shield Breaker: " + str(shield_breakers) + " Shield Hits: " + str(shield_hits_total)
	
	chat(message)
