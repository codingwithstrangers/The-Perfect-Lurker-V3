extends Node
class_name Gift

# The underlying websocket sucessfully connected to Twitch IRC.
signal twitch_connected
# The connection has been closed. Not emitted if Twitch IRC announced a reconnect.
signal twitch_disconnected
# The connection to Twitch IRC failed.
signal twitch_unavailable
# Twitch IRC requested the client to reconnect. (Will be unavailable until next connect)
signal twitch_reconnect
# User token from Twitch has been fetched.
signal user_token_received(token_data)
# User token is valid.
signal user_token_valid
# User token is no longer valid.
signal user_token_invalid
signal token_refresh_status(status, details)
# The client tried to login to Twitch IRC. Returns true if successful, else false.
signal login_attempt(success)
# User sent a message in chat.
signal chat_message(sender_data, message)
# User sent a whisper message.
signal whisper_message(sender_data, message)
# Initial channel data received
signal channel_data_received(channel_name)
# Unhandled data passed through
signal unhandled_message(message, tags)
# A command has been called with invalid arg count
signal cmd_invalid_argcount(cmd_name, sender_data, cmd_data, arg_ary)
# A command has been called with insufficient permissions
signal cmd_no_permission(cmd_name, sender_data, cmd_data, arg_ary)
# Twitch IRC ping is about to be answered with a pong.
signal pong


# The underlying websocket sucessfully connected to Twitch EventSub.
signal events_connected
# The connection to Twitch EventSub failed.
signal events_unavailable
# The underlying websocket disconnected from Twitch EventSub.
signal events_disconnected
# The id has been received from the welcome message.
signal events_id(id)
# Twitch directed the bot to reconnect to a different URL
signal events_reconnect
# Twitch revoked a event subscription
signal events_revoked(event, reason)

# Refer to https://dev.twitch.tv/docs/eventsub/eventsub-reference/ data contained in the data dictionary.
signal event(type, data)

@export_category("IRC")

## Messages starting with one of these symbols are handled as commands. '/' will be ignored, reserved by Twitch.
@export var command_prefixes : Array[String] = ["!"]

## Time to wait in msec after each sent chat message. Values below ~310 might lead to a disconnect after 100 messages.
@export var chat_timeout_ms : int = 320

## Scopes to request for the token. Look at https://dev.twitch.tv/docs/authentication/scopes/ for a list of all available scopes.
@export var scopes : Array[String] = ["chat:edit", "chat:read", "channel:read:redemptions"]

@export_category("Emotes/Badges")

## If true, caches emotes/badges to disk, so that they don't have to be redownloaded on every restart.
## This however means that they might not be updated if they change until you clear the cache.
@export var disk_cache : bool = false

## Disk Cache has to be enbaled for this to work
@export_file var disk_cache_path : String = "user://gift/cache"

var client_id : String = ""
var client_secret : String = ""
var username : String = ""
var user_id : String = ""
var token : Dictionary = {}

# Twitch disconnects connected clients if too many chat messages are being sent. (At about 100 messages/30s).
# This queue makes sure messages aren't sent too quickly.
var chat_queue : Array[String] = []
var last_msg : int = Time.get_ticks_msec()
# Mapping of channels to their channel info, like available badges.
var channels : Dictionary = {}
# Last Userstate of the bot for channels. Contains <channel_name> -> <userstate_dictionary> entries.
var last_state : Dictionary = {}
# Dictionary of commands, contains <command key> -> <Callable> entries.
var commands : Dictionary = {}

var eventsub : WebSocketPeer
var eventsub_messages : Dictionary = {}
var eventsub_connected : bool = false
var eventsub_connection_in_progress : bool = false
var eventsub_close_in_progress : bool = false
var eventsub_restarting : bool = false
var eventsub_reconnect_url : String = ""
var eventsub_subscriptions : Array[Dictionary] = []
var eventsub_reconnect_timer : Timer
var session_id : String = ""
var keepalive_timeout : int = 0
var last_keepalive : int = 0

var websocket : WebSocketPeer
var server : TCPServer = TCPServer.new()
var peer : StreamPeerTCP
var connected : bool = false
var user_regex : RegEx = RegEx.new()
var twitch_restarting : bool = false
var twitch_reconnect_attempts : int = 0
var irc_login_state : int = 0

# Token-loop state:
# - token_expires_at_unix tracks absolute expiry time from Twitch data.
# - token_refresh_retry_count/next_unix control backoff when refresh fails.
var token_refresh_timer : Timer
var refresh_in_progress : bool = false
var token_expires_at_unix : int = 0
var token_refresh_retry_count : int = 0
var token_refresh_retry_next_unix : int = 0
var token_loop_started_unix : int = 0
var token_force_refresh_test_done : bool = false
var last_token_validate_unix : int = 0
var last_forced_refresh_unix : int = 0

const USER_AGENT : String = "User-Agent: GIFT/4.1.5 (Godot Engine)"
const TWITCH_RECONNECT_MAX_ATTEMPTS : int = 3
const TOKEN_CHECK_INTERVAL_SEC : float = 30.0
const TOKEN_REFRESH_MARGIN_SEC : int = 300
const TOKEN_FORCE_TEST_REFRESH_AFTER_SEC : int = 180
const TOKEN_REFRESH_RETRY_BASE_SEC : float = 15.0
const TOKEN_REFRESH_RETRY_MAX_SEC : float = 300.0
const TOKEN_REFRESH_MAX_RETRIES : int = 6
const TOKEN_VALIDATE_INTERVAL_SEC : int = 3300 # 55 minutes
const TOKEN_PERIODIC_FORCE_REFRESH_SEC : int = 2700 # 45 minutes
const IRC_CONNECT_TIMEOUT_SEC : float = 15.0
const EVENTSUB_CONNECT_TIMEOUT_SEC : float = 20.0
const EVENTSUB_CLOSE_TIMEOUT_SEC : float = 5.0

enum RequestType {
	EMOTE,
	BADGE,
	BADGE_MAPPING
}

var caches := {
	RequestType.EMOTE: {},
	RequestType.BADGE: {},
	RequestType.BADGE_MAPPING: {}
}

# Required permission to execute the command
enum PermissionFlag {
	EVERYONE = 0,
	VIP = 1,
	SUB = 2,
	MOD = 4,
	STREAMER = 8,
	# Mods and the streamer
	MOD_STREAMER = 12,
	# Everyone but regular viewers
	NON_REGULAR = 15
}

# Where the command should be accepted
enum WhereFlag {
	CHAT = 1,
	WHISPER = 2
}

func _init():
	user_regex.compile("(?<=!)[\\w]*(?=@)")
	if (disk_cache):
		for key in RequestType.keys():
			if (!DirAccess.dir_exists_absolute(disk_cache_path + "/" + key)):
				DirAccess.make_dir_recursive_absolute(disk_cache_path + "/" + key)

func _ready() -> void:
	# Ensure this node always processes so WebSocketPeer.poll() is called even
	# if the tree is paused. Required in Godot 4 to keep EventSub alive.
	process_mode = Node.PROCESS_MODE_ALWAYS
	# Load any persisted EventSub subscription bookkeeping.
	_load_eventsub_subscriptions()

# Authenticate to authorize GIFT to use your account to process events and messages.
func authenticate(client_id, client_secret) -> void:
	self.client_id = client_id
	self.client_secret = client_secret
	print("Checking token...")
	# 1) Prefer cached token from disk.
	token = _load_token_from_disk()
	# 2) If missing/invalid scopes, require fresh interactive OAuth.
	if token.is_empty() or not _token_has_required_scopes(token):
		var fetched = await(_fetch_new_token_interactive())
		if fetched.is_empty():
			print("Token fetch failed.")
			user_token_invalid.emit()
			return

	# 3) Apply token to runtime state (expiry timestamp + persistence format).
	if not _apply_token_state(token, false):
		print("Token state invalid after load.")
		user_token_invalid.emit()
		return

	# 4) Validate access token with Twitch. If invalid, try refresh, then re-login fallback.
	username = await(is_token_valid(token["access_token"]))
	if (username == ""):
		print("Token invalid.")
		var refreshed_ok = await(_attempt_token_refresh("authenticate_invalid"))
		if not refreshed_ok:
			var fetched = await(_fetch_new_token_interactive())
			if fetched.is_empty():
				print("Token fetch failed.")
				user_token_invalid.emit()
				return
			username = await(is_token_valid(token["access_token"]))
			if username == "":
				print("Token validation failed after re-login.")
				user_token_invalid.emit()
				return
	print("Token verified.")
	token_refresh_retry_count = 0
	token_refresh_retry_next_unix = 0
	user_token_valid.emit()
	# 5) Start the background refresh loop.
	_start_token_loop("authenticate")

# Exchange a refresh token for a new access token using Twitch's
# application/x-www-form-urlencoded token endpoint contract.
# Returns {} on any failure; otherwise returns Twitch token payload.
func refresh_access_token(refresh : String) -> Dictionary:
	print("Refreshing access token.")
	var request : HTTPRequest = HTTPRequest.new()
	add_child(request)
	var normalized_refresh := refresh.uri_decode()
	var refresh_body := _build_form_urlencoded({
		"grant_type": "refresh_token",
		"refresh_token": normalized_refresh,
		"client_id": client_id,
		"client_secret": client_secret,
	})
	var req_err := request.request("https://id.twitch.tv/oauth2/token", [USER_AGENT, "Content-Type: application/x-www-form-urlencoded"], HTTPClient.METHOD_POST, refresh_body)
	if req_err != OK:
		request.queue_free()
		print("[TOKEN] Refresh request failed to start. err=", req_err)
		return {}
	var reply : Array = await(request.request_completed)
	request.queue_free()
	var response_code := int(reply[1])
	var raw_body: String = reply[3].get_string_from_utf8()
	var parsed_body = JSON.parse_string(raw_body)
	var response : Dictionary = parsed_body if typeof(parsed_body) == TYPE_DICTIONARY else {}
	if response_code < 200 or response_code >= 300:
		if response.has("error"):
			print("[TOKEN] Refresh failed (HTTP ", response_code, "): ", response.get("message", response.get("error", "unknown_error")))
		else:
			print("[TOKEN] Refresh failed (HTTP ", response_code, ") raw=", raw_body)
		return {}
	if (response.has("error")):
		print("[TOKEN] Refresh failed: ", response.get("message", response.get("error", "unknown_error")))
		return {}
	else:
		var old_refresh : String = token.get("refresh_token", "")
		if old_refresh != "" and not response.has("refresh_token"):
			response["refresh_token"] = old_refresh
		print("[TOKEN] Refresh success. New access token saved.")
		return response

# Gets a new auth token from Twitch.
func get_token() -> void:
	print("Fetching new token.")
	var scope = ""
	for i in scopes.size() - 1:
		scope += scopes[i]
		scope += " "
	if (scopes.size() > 0):
		scope += scopes[scopes.size() - 1]
	scope = scope.uri_encode()
	OS.shell_open("https://id.twitch.tv/oauth2/authorize?response_type=code&client_id=" + client_id +"&redirect_uri=http://localhost:18297&scope=" + scope)
	if server.is_listening():
		server.stop()
	var listen_err := server.listen(18297)
	if listen_err != OK:
		print("Could not start local OAuth callback server on port 18297: ", listen_err)
		user_token_received.emit({})
		return
	print("Waiting for user to login.")
	peer = null
	var started_wait := Time.get_ticks_msec()
	while(!peer):
		peer = server.take_connection()
		if Time.get_ticks_msec() - started_wait > 180000:
			print("Timed out waiting for OAuth redirect.")
			server.stop()
			user_token_received.emit({})
			return
		await(get_tree().create_timer(0.1).timeout)
	while(peer.get_status() == peer.STATUS_CONNECTED):
		peer.poll()
		if (peer.get_available_bytes() > 0):
			var response = peer.get_utf8_string(peer.get_available_bytes())
			if (response == ""):
				print("Empty response. Check if your redirect URL is set to http://localhost:18297.")
				server.stop()
				user_token_received.emit({})
				return
			var start : int = response.find("?")
			response = response.substr(start + 1, response.find(" ", start) - start)
			var data : Dictionary = {}
			for entry in response.split("&"):
				var pair = entry.split("=")
				data[pair[0]] = pair[1] if pair.size() > 1 else ""
			if (data.has("error")):
				var msg = "Error %s: %s" % [data["error"], data["error_description"]]
				print(msg)
				send_response(peer, "400 BAD REQUEST",  msg.to_utf8_buffer())
				peer.disconnect_from_host()
				server.stop()
				user_token_received.emit({})
				break
			else:
				print("Success.")
				send_response(peer, "200 OK", "Success!".to_utf8_buffer())
				peer.disconnect_from_host()
				var request : HTTPRequest = HTTPRequest.new()
				add_child(request)
				var auth_code := str(data.get("code", "")).uri_decode()
				var code_body := _build_form_urlencoded({
					"client_id": client_id,
					"client_secret": client_secret,
					"code": auth_code,
					"grant_type": "authorization_code",
					"redirect_uri": "http://localhost:18297",
				})
				var code_req_err := request.request("https://id.twitch.tv/oauth2/token", [USER_AGENT, "Content-Type: application/x-www-form-urlencoded"], HTTPClient.METHOD_POST, code_body)
				if code_req_err != OK:
					print("[TOKEN] Auth code exchange request failed to start. err=", code_req_err)
					request.queue_free()
					server.stop()
					user_token_received.emit({})
					break
				var answer = await(request.request_completed)
				if (!DirAccess.dir_exists_absolute("user://gift/auth")):
					DirAccess.make_dir_recursive_absolute("user://gift/auth")
				var file : FileAccess = FileAccess.open_encrypted_with_pass("user://gift/auth/user_token", FileAccess.WRITE, client_secret)
				var token_data: String = answer[3].get_string_from_utf8()
				if int(answer[1]) < 200 or int(answer[1]) >= 300:
					print("[TOKEN] Auth code exchange failed (HTTP ", int(answer[1]), ") raw=", token_data)
					request.queue_free()
					server.stop()
					user_token_received.emit({})
					break
				file.store_string(token_data)
				request.queue_free()
				server.stop()
				user_token_received.emit(JSON.parse_string(token_data))
				break
		await(get_tree().create_timer(0.1).timeout)

func _build_form_urlencoded(params: Dictionary) -> String:
	var parts: Array[String] = []
	for key in params.keys():
		var encoded_key := str(key).uri_encode()
		var encoded_value := str(params[key]).uri_encode()
		parts.append(encoded_key + "=" + encoded_value)
	return "&".join(parts)

func send_response(peer : StreamPeer, response : String, body : PackedByteArray) -> void:
	peer.put_data(("HTTP/1.1 %s\r\n" % response).to_utf8_buffer())
	peer.put_data("Server: GIFT (Godot Engine)\r\n".to_utf8_buffer())
	peer.put_data(("Content-Length: %d\r\n"% body.size()).to_utf8_buffer())
	peer.put_data("Connection: close\r\n".to_utf8_buffer())
	peer.put_data("Content-Type: text/plain; charset=UTF-8\r\n".to_utf8_buffer())
	peer.put_data("\r\n".to_utf8_buffer())
	peer.put_data(body)

# If the token is valid, returns the username of the token bearer. Returns an empty String if the token was invalid.
func is_token_valid(token : String) -> String:
	var request : HTTPRequest = HTTPRequest.new()
	add_child(request)
	request.request("https://id.twitch.tv/oauth2/validate", [USER_AGENT, "Authorization: OAuth " + token])
	var data = await(request.request_completed)
	request.queue_free()
	if (data[1] == 200):
		var payload : Dictionary = JSON.parse_string(data[3].get_string_from_utf8())
		user_id = payload["user_id"]
		return payload["login"]
	return ""

func _load_token_from_disk() -> Dictionary:
	if not FileAccess.file_exists("user://gift/auth/user_token"):
		return {}
	var file : FileAccess = FileAccess.open_encrypted_with_pass("user://gift/auth/user_token", FileAccess.READ, client_secret)
	if file == null:
		return {}
	var parsed = JSON.parse_string(file.get_as_text())
	if typeof(parsed) != TYPE_DICTIONARY:
		return {}
	return parsed

func _token_has_required_scopes(token_data: Dictionary) -> bool:
	if scopes.is_empty():
		return true
	if not token_data.has("scope"):
		return false
	var token_scopes = token_data["scope"]
	if typeof(token_scopes) != TYPE_ARRAY:
		return false
	for scope in scopes:
		if not token_scopes.has(scope):
			return false
	return true

func _save_token_to_disk(token_data: Dictionary) -> void:
	if not DirAccess.dir_exists_absolute("user://gift/auth"):
		DirAccess.make_dir_recursive_absolute("user://gift/auth")
	var file : FileAccess = FileAccess.open_encrypted_with_pass("user://gift/auth/user_token", FileAccess.WRITE, client_secret)
	if file == null:
		return
	file.store_string(JSON.stringify(token_data))

# Normalizes token payload into runtime state:
# - stores access/refresh fields in `token`
# - computes/stores absolute expiry `expires_at_unix`
# - optionally persists to encrypted disk cache
func _apply_token_state(token_data: Dictionary, persist: bool = true) -> bool:
	if typeof(token_data) != TYPE_DICTIONARY:
		return false
	if token_data.is_empty() or not token_data.has("access_token"):
		return false

	token = token_data.duplicate(true)
	var now := int(Time.get_unix_time_from_system())
	# Accept either absolute expiry (preferred) or expires_in from Twitch.
	if token.has("expires_at_unix"):
		token_expires_at_unix = int(token.get("expires_at_unix", 0))
	elif token.has("expires_in"):
		token_expires_at_unix = now + int(token.get("expires_in", 0))
	else:
		token_expires_at_unix = 0

	token["expires_at_unix"] = token_expires_at_unix

	if persist:
		_save_token_to_disk(token)
	return true

func _fetch_new_token_interactive() -> Dictionary:
	get_token()
	var fetched = await(user_token_received)
	if typeof(fetched) != TYPE_DICTIONARY or fetched.is_empty() or not fetched.has("access_token"):
		return {}
	if not _apply_token_state(fetched, true):
		return {}
	return token

func _ensure_token_refresh_timer() -> void:
	if token_refresh_timer != null:
		return
	token_refresh_timer = Timer.new()
	token_refresh_timer.one_shot = false
	token_refresh_timer.wait_time = TOKEN_CHECK_INTERVAL_SEC
	token_refresh_timer.timeout.connect(_on_token_refresh_tick)
	add_child(token_refresh_timer)

func _ensure_eventsub_reconnect_timer() -> void:
	if eventsub_reconnect_timer != null:
		return
	eventsub_reconnect_timer = Timer.new()
	eventsub_reconnect_timer.one_shot = true
	eventsub_reconnect_timer.timeout.connect(_on_eventsub_reconnect_timeout)
	add_child(eventsub_reconnect_timer)

func _schedule_eventsub_reconnect() -> void:
	_ensure_eventsub_reconnect_timer()
	eventsub_reconnect_timer.wait_time = 5.0
	if eventsub_reconnect_timer.is_stopped():
		print("[TWITCH] Scheduling EventSub reconnect in 5.0s...")
		eventsub_reconnect_timer.start()

func _on_eventsub_reconnect_timeout() -> void:
	if eventsub != null and eventsub.get_ready_state() == WebSocketPeer.STATE_OPEN:
		if eventsub_connected and session_id != "":
			return
	print("[TWITCH] Attempting EventSub reconnect...")
	var connected_ok: bool
	if eventsub_reconnect_url == "":
		connected_ok = await(connect_to_eventsub())
	else:
		connected_ok = await(connect_to_eventsub(eventsub_reconnect_url))
	if not connected_ok:
		_schedule_eventsub_reconnect()

func _start_token_loop(source: String) -> void:
	_ensure_token_refresh_timer()
	token_loop_started_unix = int(Time.get_unix_time_from_system())
	token_force_refresh_test_done = false
	if token_refresh_timer.is_stopped():
		token_refresh_timer.start()
	_emit_token_refresh_status("loop_started", {"source": source, "interval_sec": TOKEN_CHECK_INTERVAL_SEC})

func _calc_refresh_retry_delay_sec() -> float:
	var exp = max(0, token_refresh_retry_count - 1)
	var base = min(TOKEN_REFRESH_RETRY_MAX_SEC, TOKEN_REFRESH_RETRY_BASE_SEC * pow(2.0, exp))
	var jitter = randf_range(0.0, 2.0)
	return min(TOKEN_REFRESH_RETRY_MAX_SEC, base + jitter)

func _emit_token_refresh_status(status: String, details: Dictionary = {}) -> void:
	token_refresh_status.emit(status, details)

# Single refresh attempt pipeline:
# 1) Guard against duplicate parallel refresh attempts.
# 2) Refresh via Twitch OAuth endpoint.
# 3) Apply + persist rotated token data.
# 4) Validate fresh access token with /oauth2/validate.
	# 5) Keep active IRC/EventSub sockets online after refresh.
	#    Reconnect is only needed if Twitch later reports auth/session issues.
func _attempt_token_refresh(reason: String) -> bool:
	if refresh_in_progress:
		print("[TOKEN] Refresh already in progress; skipping duplicate request (", reason, ").")
		_emit_token_refresh_status("attempt_skipped", {"reason": reason, "cause": "in_progress"})
		return false

	var refresh : String = token.get("refresh_token", "")
	if refresh == "":
		print("[TOKEN] No refresh token available (", reason, ").")
		_emit_token_refresh_status("attempt_failed", {"reason": reason, "cause": "missing_refresh_token"})
		return false

	refresh_in_progress = true
	var token_hint := refresh.left(6) + "..."
	print("[TOKEN] Attempting refresh (", reason, ") using refresh token: ", token_hint)
	_emit_token_refresh_status("attempting", {"reason": reason, "refresh_hint": token_hint})
	var refreshed = await(refresh_access_token(refresh))
	refresh_in_progress = false

	if typeof(refreshed) != TYPE_DICTIONARY or refreshed.is_empty() or not refreshed.has("access_token"):
		print("[TOKEN] Refresh attempt failed (", reason, ").")
		_emit_token_refresh_status("attempt_failed", {"reason": reason, "cause": "empty_or_invalid_response"})
		return false

	if not _apply_token_state(refreshed, true):
		_emit_token_refresh_status("attempt_failed", {"reason": reason, "cause": "apply_token_state_failed"})
		return false
	var validated_username = await(is_token_valid(token["access_token"]))
	if validated_username == "":
		print("[TOKEN] Refreshed token failed validation (", reason, ").")
		_emit_token_refresh_status("attempt_failed", {"reason": reason, "cause": "post_refresh_validation_failed"})
		return false

	username = validated_username
	print("[TOKEN] Refresh validated successfully for user: ", username)
	_emit_token_refresh_status("success", {"reason": reason, "username": username})
	user_token_valid.emit()
	# After a successful token refresh, re-sync our EventSub subscriptions with Helix
	# so any subscriptions that couldn't be re-registered due to auth issues get fixed.
	if eventsub_connected:
		await(_sync_eventsub_subscriptions())
	return true

# Periodic token loop:
# - runs every TOKEN_CHECK_INTERVAL_SEC
# - waits until token is inside TOKEN_REFRESH_MARGIN_SEC window
# - retries refresh with backoff before emitting fatal invalid state
func _on_token_refresh_tick() -> void:
	# Housekeeping for EventSub de-dup cache.
	var to_remove : Array[String] = []
	for entry in eventsub_messages.keys():
		if (Time.get_ticks_msec() - eventsub_messages[entry] > 600000):
			to_remove.append(entry)
	for n in to_remove:
		eventsub_messages.erase(n)

	if refresh_in_progress:
		return
	if token.is_empty() or not token.has("access_token"):
		return

	var now := int(Time.get_unix_time_from_system())

	# Test hook: force exactly one refresh attempt 3 minutes after app token loop starts.
	if not token_force_refresh_test_done and token_loop_started_unix > 0 and (now - token_loop_started_unix) >= TOKEN_FORCE_TEST_REFRESH_AFTER_SEC:
		token_force_refresh_test_done = true
		var forced_ok = await(_attempt_token_refresh("startup_3min_test"))
		if forced_ok:
			token_refresh_retry_count = 0
			token_refresh_retry_next_unix = 0
			return

	# Periodic forced refresh: proactively rotate the token every TOKEN_PERIODIC_FORCE_REFRESH_SEC
	if last_forced_refresh_unix == 0 or (now - last_forced_refresh_unix) >= TOKEN_PERIODIC_FORCE_REFRESH_SEC:
		last_forced_refresh_unix = now
		if token.has("refresh_token") and token.get("refresh_token", "") != "":
			print("[TOKEN] Periodic forced refresh due; attempting refresh.")
			var forced_ok2 = await(_attempt_token_refresh("periodic_forced"))
			if forced_ok2:
				token_refresh_retry_count = 0
				token_refresh_retry_next_unix = 0
				return
			else:
				print("[TOKEN] Periodic forced refresh failed; will retry via normal loop.")
		else:
			print("[TOKEN] No refresh token available; skipping periodic forced refresh.")

	# Periodic explicit validation: validate token every TOKEN_VALIDATE_INTERVAL_SEC.
	if last_token_validate_unix == 0 or (now - last_token_validate_unix) >= TOKEN_VALIDATE_INTERVAL_SEC:
		last_token_validate_unix = now
		var valid_name = await(is_token_valid(token["access_token"]))
		if valid_name == "":
			print("[TOKEN] Periodic validation failed; attempting refresh.")
			var refreshed = await(_attempt_token_refresh("validate_timer"))
			if not refreshed:
				print("[TOKEN] Validate+refresh failed; token invalid. Emitting user_token_invalid.")
				user_token_invalid.emit()
				return
			else:
				# successful refresh/validation
				token_refresh_retry_count = 0
				token_refresh_retry_next_unix = 0
				last_token_validate_unix = now
				return
	if token_refresh_retry_next_unix > 0 and now < token_refresh_retry_next_unix:
		return

	if token_expires_at_unix <= 0 and token.has("expires_in"):
		token_expires_at_unix = now + int(token.get("expires_in", 0))

	if token_expires_at_unix <= 0:
		return

	# Refresh once token enters safety margin window.
	var remaining := token_expires_at_unix - now
	_emit_token_refresh_status("tick", {"remaining_sec": remaining})
	if remaining > TOKEN_REFRESH_MARGIN_SEC:
		return

	var refreshed_ok = await(_attempt_token_refresh("timer"))
	if refreshed_ok:
		token_refresh_retry_count = 0
		token_refresh_retry_next_unix = 0
		return

	token_refresh_retry_count += 1
	if token_refresh_retry_count >= TOKEN_REFRESH_MAX_RETRIES:
		# Hard failure: caller should re-authenticate interactively.
		print("[TOKEN] Refresh failed too many times; token considered invalid.")
		_emit_token_refresh_status("fatal", {"retries": token_refresh_retry_count})
		user_token_invalid.emit()
		return

	var retry_delay = _calc_refresh_retry_delay_sec()
	token_refresh_retry_next_unix = now + int(retry_delay)
	print("[TOKEN] Refresh failed; retry #", token_refresh_retry_count, " in ", retry_delay, "s.")
	_emit_token_refresh_status("retry_scheduled", {"retry": token_refresh_retry_count, "delay_sec": retry_delay})

func _process(delta : float) -> void:
	if (websocket):
		websocket.poll()
		var state := websocket.get_ready_state()
		match state:
			WebSocketPeer.STATE_OPEN:
				if (!connected):
					twitch_connected.emit()
					connected = true
					twitch_reconnect_attempts = 0
					print_debug("Connected to Twitch.")
				else:
					while (websocket.get_available_packet_count()):
						data_received(websocket.get_packet())
					if (!chat_queue.is_empty() && (last_msg + chat_timeout_ms) <= Time.get_ticks_msec()):
						send(chat_queue.pop_front())
						last_msg = Time.get_ticks_msec()
			WebSocketPeer.STATE_CLOSED:
				if (!connected):
					twitch_reconnect_attempts = 0
					twitch_unavailable.emit()
					print_debug("Could not connect to Twitch.")
					websocket = null
				elif(twitch_restarting):
					print_debug("Reconnect requested; deferring to TwitchEvents scheduler.")
					connected = false
					channels.clear()
					twitch_disconnected.emit()
					websocket = null
					twitch_restarting = false
					twitch_reconnect_attempts = 0
				else:
					print_debug("Disconnected from Twitch.")
					channels.clear()
					twitch_disconnected.emit()
					connected = false
					twitch_reconnect_attempts = 0
					print_debug("Connection closed! [%s]: %s"%[websocket.get_close_code(), websocket.get_close_reason()])
	if (eventsub):
		eventsub.poll()
		var state := eventsub.get_ready_state()
		match state:
			WebSocketPeer.STATE_OPEN:
				if (!eventsub_connected):
					events_connected.emit()
					eventsub_connected = true
					print_debug("Connected to EventSub.")
				else:
					while (eventsub.get_available_packet_count()):
						process_event(eventsub.get_packet())
			WebSocketPeer.STATE_CLOSED:
				if eventsub_close_in_progress or eventsub_connection_in_progress:
					eventsub_connected = false
					eventsub = null
				elif(!eventsub_connected):
					print_debug("Could not connect to EventSub.")
					events_unavailable.emit()
					eventsub = null
					_schedule_eventsub_reconnect()

			# EventSub watchdog: ensure we receive keepalives within the expected window.
			if eventsub_connected:
				if keepalive_timeout > 0 and last_keepalive > 0:
					var elapsed = (Time.get_ticks_msec() - last_keepalive) / 1000
					# If we've missed two keepalive intervals, reconnect and re-register subs.
					if elapsed > (keepalive_timeout * 2):
						print("[EVENTSUB] Keepalive missed (elapsed=", elapsed, ") — scheduling reconnect.")
						eventsub_connected = false
						_schedule_eventsub_reconnect()
				elif(eventsub_restarting):
					print_debug("EventSub reconnecting after server request. Close code: %s, reason: %s" % [eventsub.get_close_code(), eventsub.get_close_reason()])
					eventsub_restarting = false
					eventsub_connected = false
					eventsub = null
					_schedule_eventsub_reconnect()
				else:
					print_debug("Disconnected from EventSub.")
					events_disconnected.emit()
					eventsub_connected = false
					print_debug("Connection closed! [%s]: %s"%[eventsub.get_close_code(), eventsub.get_close_reason()])
					_schedule_eventsub_reconnect()

func process_event(data : PackedByteArray) -> void:
	var msg : Dictionary = JSON.parse_string(data.get_string_from_utf8())
	print("[EVENTSUB] recv type=%s id=%s" % [msg.get("metadata", {}).get("message_type", "?"), msg.get("metadata", {}).get("message_id", "?")])
	if (eventsub_messages.has(msg["metadata"]["message_id"])):
		return
	eventsub_messages[msg["metadata"]["message_id"]] = Time.get_ticks_msec()
	var payload : Dictionary = msg["payload"]
	last_keepalive = Time.get_ticks_msec()
	match msg["metadata"]["message_type"]:
		"session_welcome":
			session_id = payload["session"]["id"]
			keepalive_timeout = payload["session"]["keepalive_timeout_seconds"]
			events_id.emit(session_id)
			print("[EVENTSUB] session_welcome payload: %s" % JSON.stringify(payload))
			# Attempt to register subscriptions immediately to satisfy Twitch's welcome window.
			for sub in eventsub_subscriptions:
				await(_register_eventsub_subscription(sub["type"], int(sub["version"]), sub["condition"]))
				await(get_tree().create_timer(0.25).timeout)
			# Follow-up sync to ensure Helix and local bookkeeping match.
			await(_sync_eventsub_subscriptions())
		"session_keepalive":
			if (payload.has("session")):
				keepalive_timeout = payload["session"]["keepalive_timeout_seconds"]
		"session_reconnect":
			eventsub_restarting = true
			eventsub_reconnect_url = payload["session"]["reconnect_url"]
			events_reconnect.emit()
		"revocation":
			events_revoked.emit(payload["subscription"]["type"], payload["subscription"]["status"])
		"notification":
			var event_data : Dictionary = payload["event"]
			event.emit(payload["subscription"]["type"], event_data)

# Connect to Twitch IRC. Make sure to authenticate first.
func connect_to_irc() -> bool:
	websocket = WebSocketPeer.new()
	websocket.connect_to_url("wss://irc-ws.chat.twitch.tv:443")
	print("Connecting to Twitch IRC.")
	var open_start_ms := Time.get_ticks_msec()
	while websocket != null and websocket.get_ready_state() != WebSocketPeer.STATE_OPEN:
		await(get_tree().process_frame)
		if websocket == null or websocket.get_ready_state() == WebSocketPeer.STATE_CLOSED:
			print("[TWITCH] IRC socket closed before connection opened.")
			return false
		var open_elapsed_sec = float(Time.get_ticks_msec() - open_start_ms) / 1000.0
		if open_elapsed_sec >= IRC_CONNECT_TIMEOUT_SEC:
			print("[TWITCH] IRC connect timed out waiting for socket open.")
			return false
	irc_login_state = 0
	send("PASS oauth:%s" % [token["access_token"]], true)
	send("NICK " + username.to_lower())
	var timeout_sec := 20.0
	var start_ms := Time.get_ticks_msec()
	while irc_login_state == 0:
		await(get_tree().process_frame)
		if websocket == null or websocket.get_ready_state() == WebSocketPeer.STATE_CLOSED:
			irc_login_state = -1
			break
		var elapsed_sec = float(Time.get_ticks_msec() - start_ms) / 1000.0
		if elapsed_sec >= timeout_sec:
			print("[TWITCH] IRC login timed out waiting for login_attempt.")
			irc_login_state = -1
			break
	var success = irc_login_state > 0
	if (success):
		connected = true
	return success

func _close_eventsub_socket() -> bool:
	if eventsub == null:
		eventsub_connected = false
		session_id = ""
		return true

	var old_eventsub := eventsub
	eventsub_close_in_progress = true
	eventsub_connected = false
	old_eventsub.close()

	var close_start_ms := Time.get_ticks_msec()
	while old_eventsub.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		var elapsed_sec := float(Time.get_ticks_msec() - close_start_ms) / 1000.0
		if elapsed_sec >= EVENTSUB_CLOSE_TIMEOUT_SEC:
			eventsub_close_in_progress = false
			print("[EVENTSUB] Timed out waiting for the old socket to close; reconnect deferred.")
			return false
		await get_tree().process_frame

	if eventsub == old_eventsub:
		eventsub = null
	eventsub_close_in_progress = false
	eventsub_restarting = false
	session_id = ""
	return true

# Connect to Twitch EventSub. Make sure to authenticate first.
func connect_to_eventsub(url : String = "wss://eventsub.wss.twitch.tv/ws") -> bool:
	if eventsub != null and eventsub.get_ready_state() == WebSocketPeer.STATE_OPEN:
		if eventsub_connected and session_id != "":
			return true
	if eventsub_connection_in_progress:
		print("[EVENTSUB] Connection transition already in progress; skipping duplicate attempt.")
		return false
	eventsub_connection_in_progress = true
	if not await _close_eventsub_socket():
		eventsub_connection_in_progress = false
		return false

	session_id = ""
	eventsub = WebSocketPeer.new()
	eventsub.connect_to_url(url)
	print("Connecting to Twitch EventSub.")
	var start_ms := Time.get_ticks_msec()
	while session_id == "":
		await(get_tree().process_frame)
		if eventsub == null or eventsub.get_ready_state() == WebSocketPeer.STATE_CLOSED:
			print("[TWITCH] EventSub socket closed before welcome message.")
			eventsub_connection_in_progress = false
			return false
		var elapsed_sec = float(Time.get_ticks_msec() - start_ms) / 1000.0
		if elapsed_sec >= EVENTSUB_CONNECT_TIMEOUT_SEC:
			print("[TWITCH] EventSub connect timed out waiting for session welcome.")
			await _close_eventsub_socket()
			eventsub_connection_in_progress = false
			return false
	print("[TWITCH] Reconnected EventSub session. Re-registering %d subscriptions..." % eventsub_subscriptions.size())
	for sub in eventsub_subscriptions:
		print("[TWITCH] Re-registering EventSub subscription: %s" % sub["type"])
		await(_register_eventsub_subscription(sub["type"], int(sub["version"]), sub["condition"]))
		# Small pause between registration requests to avoid hitting Helix rate limits.
		await(get_tree().create_timer(0.35).timeout)
	# Start a lightweight keepalive watchdog (process loop will check last_keepalive)
	last_keepalive = Time.get_ticks_msec()
	eventsub_connection_in_progress = false
	# Run a immediate diagnostic check against Helix to confirm subscriptions.
	await(debug_eventsub_status())
	return true

func debug_eventsub_status() -> void:
	print("[EVENTSUB-DEBUG] ready_state=%s connected=%s session_id=%s keepalive_timeout=%s last_keepalive=%s local_sub_count=%d" % [eventsub.get_ready_state() if eventsub else "none", str(eventsub_connected), session_id, keepalive_timeout, last_keepalive, eventsub_subscriptions.size()])
	# Query Helix subscriptions and report whether each local subscription exists on Helix.
	var request : HTTPRequest = HTTPRequest.new()
	add_child(request)
	request.request("https://api.twitch.tv/helix/eventsub/subscriptions", [USER_AGENT, "Authorization: Bearer " + token["access_token"], "Client-Id:" + client_id, "Content-Type: application/json"], HTTPClient.METHOD_GET)
	var reply : Array = await(request.request_completed)
	request.queue_free()
	var code := int(reply[1])
	var body := reply[3].get_string_from_utf8()
	if code < 200 or code >= 300:
		print("[EVENTSUB-DEBUG] Helix GET subscriptions failed (HTTP %d): %s" % [code, body])
		return
	var parsed = JSON.parse_string(body)
	var response : Dictionary = parsed if typeof(parsed) == TYPE_DICTIONARY else {}
	var existing := {}
	if response.has("data"):
		for item in response["data"]:
			var cond_key := JSON.stringify(item.get("condition", {}))
			existing[item["type"] + "|" + item.get("version", "") + "|" + cond_key] = true
	# Report missing subscriptions
	for sub in eventsub_subscriptions:
		var key := sub["type"] + "|" + sub.get("version", "") + "|" + sub.get("condition_key", "")
		if not existing.has(key):
			print("[EVENTSUB-DEBUG] Local subscription MISSING on Helix: %s" % sub["type"])
		else:
			print("[EVENTSUB-DEBUG] Local subscription present on Helix: %s" % sub["type"])
	print("[EVENTSUB-DEBUG] Helix subscriptions body size=%d" % body.length())

# Refer to https://dev.twitch.tv/docs/eventsub/eventsub-subscription-types/ for details on
# which API versions are available and which conditions are required.
func subscribe_event(event_name : String, version : int, conditions : Dictionary) -> void:
	var condition_key := JSON.stringify(conditions)
	for existing in eventsub_subscriptions:
		if existing["type"] == event_name and existing["version"] == str(version) and existing.get("condition_key", "") == condition_key:
			return
	var subscription := {
		"type": event_name,
		"version": str(version),
		"condition": conditions.duplicate(true),
		"condition_key": condition_key
	}
	eventsub_subscriptions.append(subscription)
	# Persist bookkeeping immediately so restarts/refreshes know what to sync.
	_save_eventsub_subscriptions()
	# If we don't currently have a valid EventSub session id, defer the
	# HTTP registration until we receive `session_welcome` (or reconnect).
	if session_id == "":
		print("[EVENTSUB] Deferring registration for %s until session welcome." % event_name)
		return
	await(_register_eventsub_subscription(event_name, version, conditions))

func _register_eventsub_subscription(event_name : String, version : int, conditions : Dictionary) -> void:
	var data : Dictionary = {}
	data["type"] = event_name
	data["version"] = str(version)
	data["condition"] = conditions
	data["transport"] = {
		"method":"websocket",
		"session_id":session_id
	}
	print("[TWITCH] Registering EventSub subscription: %s" % event_name)
	var max_retries := 5
	var attempt := 0
	while attempt <= max_retries:
		var request : HTTPRequest = HTTPRequest.new()
		add_child(request)
		request.request("https://api.twitch.tv/helix/eventsub/subscriptions", [USER_AGENT, "Authorization: Bearer " + token["access_token"], "Client-Id:" + client_id, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(data))
		var reply : Array = await(request.request_completed)
		request.queue_free()
		var response_code := int(reply[1])
		var raw_body := reply[3].get_string_from_utf8()
		var parsed = JSON.parse_string(raw_body)
		var response : Dictionary = parsed if typeof(parsed) == TYPE_DICTIONARY else {}
		if response_code == 429:
			# Rate limited; backoff and retry
			var backoff := pow(2, attempt) * 1.0
			print("[EVENTSUB] Rate limited when registering '%s' (429). Backing off %.1f s (attempt %d)." % [event_name, backoff, attempt])
			await(get_tree().create_timer(backoff).timeout)
			attempt += 1
			continue
		if response_code == 401:
			# Authorization failed; try refreshing token then retry once.
			print("[EVENTSUB] Received 401 when registering '%s'. Attempting token refresh..." % event_name)
			var refreshed_ok = await(_attempt_token_refresh("register_401"))
			if refreshed_ok:
				print("[EVENTSUB] Token refreshed; retrying registration for '%s'" % event_name)
				attempt += 1
				continue
			else:
				print("[EVENTSUB] Token refresh failed during registration for '%s'." % event_name)
				return
		if response_code < 200 or response_code >= 300:
			print("Subscription HTTP error (code=%d) for '%s'. Body: %s" % [response_code, event_name, raw_body])
			return
		if (response.has("error")):
			print("Subscription failed for event '%s'. Error %s (%s): %s" % [event_name, response.get("status", "?"), response.get("error", "?"), response.get("message", "?")])
			return
		print("Now listening to '%s' events." % event_name)
		return
	# If we exhausted retries, log and give up for now
	print("[EVENTSUB] Failed to register '%s' after %d attempts." % [event_name, max_retries])

# Sync local subscription bookkeeping with what Helix currently lists. Registers any missing local subscriptions.
func _sync_eventsub_subscriptions() -> void:
	if eventsub_subscriptions.empty():
		return
	var request : HTTPRequest = HTTPRequest.new()
	add_child(request)
	request.request("https://api.twitch.tv/helix/eventsub/subscriptions", [USER_AGENT, "Authorization: Bearer " + token["access_token"], "Client-Id:" + client_id, "Content-Type: application/json"], HTTPClient.METHOD_GET)
	var reply : Array = await(request.request_completed)
	request.queue_free()
	var response_code := int(reply[1])
	var raw_body := reply[3].get_string_from_utf8()
	if response_code < 200 or response_code >= 300:
		print("Failed to fetch Helix subscriptions (HTTP %d): %s" % [response_code, raw_body])
		return
	var parsed = JSON.parse_string(raw_body)
	var response : Dictionary = parsed if typeof(parsed) == TYPE_DICTIONARY else {}
	var existing := {}
	if response.has("data"):
		for item in response["data"]:
			# Build a simple key of type+version+condition JSON to match our bookkeeping
			var cond_key := JSON.stringify(item.get("condition", {}))
			existing[item["type"] + "|" + item.get("version", "") + "|" + cond_key] = true
	# Register any local subscription not present in Helix
	for sub in eventsub_subscriptions:
		var key := sub["type"] + "|" + sub.get("version", "") + "|" + sub.get("condition_key", "")
		if not existing.has(key):
			print("[EVENTSUB] Local subscription missing on Helix, registering: %s" % sub["type"])
			await(_register_eventsub_subscription(sub["type"], int(sub["version"]), sub["condition"]))
	# Persist in case the sync caused any state changes (defensive)
	_save_eventsub_subscriptions()
	return

func _save_eventsub_subscriptions() -> void:
	if not DirAccess.dir_exists_absolute("user://gift"):
		DirAccess.make_dir_recursive_absolute("user://gift")
	var filename := "user://gift/eventsub_subscriptions.json"
	var file := FileAccess.open(filename, FileAccess.WRITE)
	if file == null:
		print("[EVENTSUB] Failed to open subscription save file: %s" % filename)
		return
	file.store_string(JSON.stringify(eventsub_subscriptions))
	file.close()

func _load_eventsub_subscriptions() -> void:
	var filename := "user://gift/eventsub_subscriptions.json"
	if not FileAccess.file_exists(filename):
		return
	var text := FileAccess.get_file_as_string(filename)
	var parsed = JSON.parse_string(text)
	if typeof(parsed) == TYPE_ARRAY:
		eventsub_subscriptions = parsed.duplicate(true)
		print("[EVENTSUB] Loaded %d persisted subscriptions." % eventsub_subscriptions.size())
	else:
		print("[EVENTSUB] Could not parse persisted subscriptions file.")

# Request capabilities from twitch.
func request_caps(caps : String = "twitch.tv/commands twitch.tv/tags twitch.tv/membership") -> void:
	send("CAP REQ :" + caps)

# Sends a String to Twitch.
func send(text : String, token : bool = false) -> void:
	websocket.send_text(text)
	if(OS.is_debug_build()):
		if(!token):
			print("< " + text.strip_edges(false))
		else:
			print("< PASS oauth:******************************")

# Sends a chat message to a channel. Defaults to the only connected channel.
func chat(message : String, channel : String = ""):
	var keys : Array = channels.keys()
	if(channel != ""):
		if (channel.begins_with("#")):
			channel = channel.right(-1)
		chat_queue.append("PRIVMSG #" + channel + " :" + message + "\r\n")
		chat_message.emit(SenderData.new(last_state[channels.keys()[0]]["display-name"], channel, last_state[channels.keys()[0]]), message)
	elif(keys.size() == 1):
		chat_queue.append("PRIVMSG #" + channels.keys()[0] + " :" + message + "\r\n")
		chat_message.emit(SenderData.new(last_state[channels.keys()[0]]["display-name"], channels.keys()[0], last_state[channels.keys()[0]]), message)
	else:
		print_debug("No channel specified.")

# Send a whisper message to a user by username. Returns a empty dictionary on success. If it failed, "status" will be present in the Dictionary.
func whisper(message : String, target : String) -> Dictionary:
	var user_data : Dictionary = await(user_data_by_name(target))
	if (user_data.has("status")):
		return user_data
	var response : int = await(whisper_by_uid(message, user_data["id"]))
	if (response != HTTPClient.RESPONSE_NO_CONTENT):
		return {"status": response}
	return {}

# Send a whisper message to a user by UID. Returns the response code.
func whisper_by_uid(message : String, target_id : String) -> int:
	var request : HTTPRequest = HTTPRequest.new()
	add_child(request)
	request.request("https://api.twitch.tv/helix/whispers", [USER_AGENT, "Authorization: Bearer " + token["access_token"], "Client-Id:" + client_id, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify({"from_user_id": user_id, "to_user_id": target_id, "message": message}))
	var reply : Array = await(request.request_completed)
	request.queue_free()
	if (reply[1] != HTTPClient.RESPONSE_NO_CONTENT):
		print("Error sending the whisper: " + reply[3].get_string_from_utf8())
	return reply[0]

# Returns the response as Dictionary. If it failed, "error" will be present in the Dictionary.
func user_data_by_name(username : String) -> Dictionary:
	var request : HTTPRequest = HTTPRequest.new()
	add_child(request)
	request.request("https://api.twitch.tv/helix/users?login=" + username, [USER_AGENT, "Authorization: Bearer " + token["access_token"], "Client-Id:" + client_id, "Content-Type: application/json"], HTTPClient.METHOD_GET)
	var reply : Array = await(request.request_completed)
	var response : Dictionary = JSON.parse_string(reply[3].get_string_from_utf8())
	request.queue_free()
	if (response.has("error")):
		print("Error fetching user data: " + reply[3].get_string_from_utf8())
		return response
	else:
		return response["data"][0]

func get_emote(emote_id : String, scale : String = "1.0") -> Texture2D:
	var texture : Texture2D
	var cachename : String = emote_id + "_" + scale
	var filename : String = disk_cache_path + "/" + RequestType.keys()[RequestType.EMOTE] + "/" + cachename + ".png"
	if !caches[RequestType.EMOTE].has(cachename):
		if (disk_cache && FileAccess.file_exists(filename)):
			texture = ImageTexture.new()
			var img : Image = Image.new()
			img.load_png_from_buffer(FileAccess.get_file_as_bytes(filename))
			texture.create_from_image(img)
		else:
			var request : HTTPRequest = HTTPRequest.new()
			add_child(request)
			request.request("https://static-cdn.jtvnw.net/emoticons/v1/" + emote_id + "/" + scale, [USER_AGENT,"Accept: */*"])
			var data = await(request.request_completed)
			request.queue_free()
			var img : Image = Image.new()
			img.load_png_from_buffer(data[3])
			texture = ImageTexture.create_from_image(img)
			texture.take_over_path(filename)
			if (disk_cache):
				DirAccess.make_dir_recursive_absolute(filename.get_base_dir())
				texture.get_image().save_png(filename)
		caches[RequestType.EMOTE][cachename] = texture
	return caches[RequestType.EMOTE][cachename]

func get_badge(badge_name : String, channel_id : String = "_global", scale : String = "1") -> Texture2D:
	var badge_data : PackedStringArray = badge_name.split("/", true, 1)
	var texture : Texture2D
	var cachename = badge_data[0] + "_" + badge_data[1] + "_" + scale
	var filename : String = disk_cache_path + "/" + RequestType.keys()[RequestType.BADGE] + "/" + channel_id + "/" + cachename + ".png"
	if (!caches[RequestType.BADGE].has(channel_id)):
		caches[RequestType.BADGE][channel_id] = {}
	if (!caches[RequestType.BADGE][channel_id].has(cachename)):
		if (disk_cache && FileAccess.file_exists(filename)):
			var img : Image = Image.new()
			img.load_png_from_buffer(FileAccess.get_file_as_bytes(filename))
			texture = ImageTexture.create_from_image(img)
			texture.take_over_path(filename)
		else:
			var map : Dictionary = caches[RequestType.BADGE_MAPPING].get(channel_id, await(get_badge_mapping(channel_id)))
			if (!map.is_empty()):
				if(map.has(badge_data[0])):
					var request : HTTPRequest = HTTPRequest.new()
					add_child(request)
					request.request(map[badge_data[0]]["versions"][badge_data[1]]["image_url_" + scale + "x"], [USER_AGENT,"Accept: */*"])
					var data = await(request.request_completed)
					var img : Image = Image.new()
					img.load_png_from_buffer(data[3])
					texture = ImageTexture.create_from_image(img)
					texture.take_over_path(filename)
					request.queue_free()
				elif channel_id != "_global":
					return await(get_badge(badge_name, "_global", scale))
			elif (channel_id != "_global"):
				return await(get_badge(badge_name, "_global", scale))
			if (disk_cache):
				DirAccess.make_dir_recursive_absolute(filename.get_base_dir())
				texture.get_image().save_png(filename)
		texture.take_over_path(filename)
		caches[RequestType.BADGE][channel_id][cachename] = texture
	return caches[RequestType.BADGE][channel_id][cachename]

func get_badge_mapping(channel_id : String = "_global") -> Dictionary:
	if caches[RequestType.BADGE_MAPPING].has(channel_id):
		return caches[RequestType.BADGE_MAPPING][channel_id]

	var filename : String = disk_cache_path + "/" + RequestType.keys()[RequestType.BADGE_MAPPING] + "/" + channel_id + ".json"
	if (disk_cache && FileAccess.file_exists(filename)):
		var cache = JSON.parse_string(FileAccess.get_file_as_string(filename))
		if "badge_sets" in cache:
			return cache["badge_sets"]

	var request : HTTPRequest = HTTPRequest.new()
	add_child(request)
	request.request("https://api.twitch.tv/helix/chat/badges" + ("/global" if channel_id == "_global" else "?broadcaster_id=" + channel_id), [USER_AGENT, "Authorization: Bearer " + token["access_token"], "Client-Id:" + client_id, "Content-Type: application/json"], HTTPClient.METHOD_GET)
	var reply : Array = await(request.request_completed)
	var response : Dictionary = JSON.parse_string(reply[3].get_string_from_utf8())
	var mappings : Dictionary = {}
	for entry in response["data"]:
		if (!mappings.has(entry["set_id"])):
			mappings[entry["set_id"]] = {"versions": {}}
		for version in entry["versions"]:
			mappings[entry["set_id"]]["versions"][version["id"]] = version
	request.queue_free()
	if (reply[1] == HTTPClient.RESPONSE_OK):
		caches[RequestType.BADGE_MAPPING][channel_id] = mappings
		if (disk_cache):
			DirAccess.make_dir_recursive_absolute(filename.get_base_dir())
			var file : FileAccess = FileAccess.open(filename, FileAccess.WRITE)
			file.store_string(JSON.stringify(mappings))
	else:
		print("Could not retrieve badge mapping for channel_id " + channel_id + ".")
		return {}
	return caches[RequestType.BADGE_MAPPING][channel_id]

func data_received(data : PackedByteArray) -> void:
	var messages : PackedStringArray = data.get_string_from_utf8().strip_edges(false).split("\r\n")
	var tags = {}
	for message in messages:
		if(message.begins_with("@")):
			var msg : PackedStringArray = message.split(" ", false, 1)
			message = msg[1]
			for tag in msg[0].split(";"):
				var pair = tag.split("=")
				tags[pair[0]] = pair[1]
		if (OS.is_debug_build()):
			print("> " + message)
		handle_message(message, tags)

# Registers a command on an object with a func to call, similar to connect(signal, instance, func).
func add_command(cmd_name : String, callable : Callable, max_args : int = 0, min_args : int = 0, permission_level : int = PermissionFlag.EVERYONE, where : int = WhereFlag.CHAT) -> void:
	commands[cmd_name] = CommandData.new(callable, permission_level, max_args, min_args, where)

# Removes a single command or alias.
func remove_command(cmd_name : String) -> void:
	commands.erase(cmd_name)

# Removes a command and all associated aliases.
func purge_command(cmd_name : String) -> void:
	var to_remove = commands.get(cmd_name)
	if(to_remove):
		var remove_queue = []
		for command in commands.keys():
			if(commands[command].func_ref == to_remove.func_ref):
				remove_queue.append(command)
		for queued in remove_queue:
			commands.erase(queued)

func add_alias(cmd_name : String, alias : String) -> void:
	if(commands.has(cmd_name)):
		commands[alias] = commands.get(cmd_name)

func add_aliases(cmd_name : String, aliases : PackedStringArray) -> void:
	for alias in aliases:
		add_alias(cmd_name, alias)

func handle_message(message : String, tags : Dictionary) -> void:
	if(message == "PING :tmi.twitch.tv"):
		send("PONG :tmi.twitch.tv")
		pong.emit()
		return
	var msg : PackedStringArray = message.split(" ", true, 3)
	match msg[1]:
		"NOTICE":
			var info : String = msg[3].right(-1)
			if (info == "Login authentication failed" || info == "Login unsuccessful"):
				print_debug("Authentication failed.")
				irc_login_state = -1
				login_attempt.emit(false)
			elif (info == "You don't have permission to perform that action"):
				print_debug("No permission for IRC action. Keeping IRC alive and ignoring this notice.")
				# Do not kill IRC or treat this as a full token invalidation. IRC should remain connected
				# and keep processing commands even if a single message failed due to permission.
				return
			else:
				unhandled_message.emit(message, tags)
		"001":
			print_debug("Authentication successful.")
			irc_login_state = 1
			login_attempt.emit(true)
		"PRIVMSG":
			var sender_data : SenderData = SenderData.new(user_regex.search(msg[0]).get_string(), msg[2], tags)
			handle_command(sender_data, msg[3].split(" ", true, 1))
			chat_message.emit(sender_data, msg[3].right(-1))
		"WHISPER":
			var sender_data : SenderData = SenderData.new(user_regex.search(msg[0]).get_string(), msg[2], tags)
			handle_command(sender_data, msg[3].split(" ", true, 1), true)
			whisper_message.emit(sender_data, msg[3].right(-1))
		"RECONNECT":
			# Let app-level reconnect workflow own reconnect attempts.
			twitch_restarting = false
			twitch_reconnect_attempts = 0
			if websocket != null:
				websocket.close()
		"USERSTATE", "ROOMSTATE":
			var room = msg[2].right(-1)
			if (!last_state.has(room)):
				last_state[room] = tags
				channel_data_received.emit(room)
			else:
				for key in tags:
					last_state[room][key] = tags[key]
		_:
			unhandled_message.emit(message, tags)

func handle_command(sender_data : SenderData, msg : PackedStringArray, whisper : bool = false) -> void:
	if(command_prefixes.has(msg[0].substr(1, 1))):
		var command : String  = msg[0].right(-2)
		var cmd_data : CommandData = commands.get(command)
		if(cmd_data):
			if(whisper == true && cmd_data.where & WhereFlag.WHISPER != WhereFlag.WHISPER):
				return
			elif(whisper == false && cmd_data.where & WhereFlag.CHAT != WhereFlag.CHAT):
				return
			var args = "" if msg.size() == 1 else msg[1]
			var arg_ary : PackedStringArray = PackedStringArray() if args == "" else args.split(" ")
			if(arg_ary.size() > cmd_data.max_args && cmd_data.max_args != -1 || arg_ary.size() < cmd_data.min_args):
				cmd_invalid_argcount.emit(command, sender_data, cmd_data, arg_ary)
				print_debug("Invalid argcount!")
				return
			if(cmd_data.permission_level != 0):
				var user_perm_flags = get_perm_flag_from_tags(sender_data.tags)
				if(user_perm_flags & cmd_data.permission_level == 0):
					cmd_no_permission.emit(command, sender_data, cmd_data, arg_ary)
					print_debug("No Permission for command!")
					return
			if(arg_ary.size() == 0):
				cmd_data.func_ref.call(CommandInfo.new(sender_data, command, whisper))
			else:
				cmd_data.func_ref.call(CommandInfo.new(sender_data, command, whisper), arg_ary)

func get_perm_flag_from_tags(tags : Dictionary) -> int:
	var flag = 0
	var entry = tags.get("badges")
	if(entry):
		for badge in entry.split(","):
			if(badge.begins_with("vip")):
				flag += PermissionFlag.VIP
			if(badge.begins_with("broadcaster")):
				flag += PermissionFlag.STREAMER
	entry = tags.get("mod")
	if(entry):
		if(entry == "1"):
			flag += PermissionFlag.MOD
	entry = tags.get("subscriber")
	if(entry):
		if(entry == "1"):
			flag += PermissionFlag.SUB
	return flag

func join_channel(channel : String) -> void:
	var lower_channel : String = channel.to_lower()
	channels[lower_channel] = {}
	send("JOIN #" + lower_channel)

func leave_channel(channel : String) -> void:
	var lower_channel : String = channel.to_lower()
	send("PART #" + lower_channel)
	channels.erase(lower_channel)
