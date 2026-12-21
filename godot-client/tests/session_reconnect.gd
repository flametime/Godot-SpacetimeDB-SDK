extends SceneTree

class Client extends SpacetimeDBClient:
	var attempts := 0

	func _open_socket() -> void:
		attempts += 1

var disconnects := 0
var errors := 0
var failed := false

func check(ok: bool, label: String) -> void:
	if not ok:
		printerr(label)
		failed = true

func _initialize() -> void:
	await process_frame
	var client := Client.new()
	client.save_token = false
	root.add_child(client)
	client.disconnected.connect(func(): disconnects += 1)
	var options := SpacetimeDBConnectionOptions.new()
	check(options.session_busy_max_retries == 8, "Default retry count changed")
	check(options.session_busy_retry_delay == 0.25, "Default retry delay changed")
	options.token = "test"
	options.session_busy_max_retries = 1
	options.session_busy_retry_delay = 0.05
	client.connection_options = options
	client.connect_db("http://localhost", "test")
	await client.database_initialized
	check(client._is_initialized, "Initialization signal fired too early")
	await process_frame
	var session := client._session_id
	check(session.length() == 32 and client.attempts == 1, "Expected one new session")
	var socket := client._connection
	socket._is_connected = true
	check(not client.is_connected_db(), "Socket opened before admission")
	socket._is_connected = false

	socket.last_close_code = client.SESSION_BUSY
	socket.disconnected.emit()
	client.reconnect_db()
	await create_timer(0.15).timeout
	check(client.attempts == 2 and disconnects == 0, "Busy socket should retry once internally")
	check(client._session_id == session, "Retry changed session")

	socket.disconnected.emit()
	check(disconnects == 1, "Exhaustion should notify the caller")
	client.reconnect_db()
	socket.disconnected.emit()
	client.disconnect_db()
	await create_timer(0.15).timeout
	check(client.attempts == 3 and client._session_id.is_empty(), "Logout did not cancel retry")
	client.reconnect_db()
	check(client._session_id != session and client.attempts == 4, "Logout reused the old session")

	# An error callback can begin a new attempt before the old close is delivered.
	client.connection_error.connect(func(_code, _reason): client.reconnect_db(), CONNECT_ONE_SHOT)
	socket.last_close_code = -1
	socket.connection_error.emit(-1, "Abnormal closure")
	socket.disconnected.emit()
	check(client._connecting and disconnects == 1, "Stale close cancelled reconnect")

	var admission := IdentityTokenMessage.new()
	admission.identity = PackedByteArray([1])
	admission.connection_id = PackedByteArray([2])
	client._handle_parsed_message(admission)
	socket.last_close_code = 1000
	socket.disconnected.emit()
	client.reconnect_db()
	client.connection_error.connect(func(_code, _reason): errors += 1)
	admission.identity = PackedByteArray([3])
	client._handle_parsed_message(admission)
	check(errors == 1 and client._session_id.is_empty(), "Session changed identity")

	options.session_busy_max_retries = 0
	client.connect_db("http://localhost", "test", options)
	socket.last_close_code = client.SESSION_BUSY
	socket.disconnected.emit()
	check(not client._connecting and disconnects == 3, "Zero retries should disconnect immediately")
	client.free()
	quit(1 if failed else 0)
