extends SceneTree

class Client extends SpacetimeDBClient:
	var attempts := 0

	func _open_socket() -> void:
		attempts += 1

var disconnects := 0
var failed := false

func check(ok: bool, label: String) -> void:
	if not ok:
		printerr(label)
		failed = true

func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	var client := Client.new()
	client.save_token = false
	root.add_child(client)
	client.disconnected.connect(func(): disconnects += 1)
	var options := SpacetimeDBConnectionOptions.new()
	options.token = "test"
	client.connect_db("http://localhost", "test", options)
	await client.database_initialized
	await process_frame
	var session := client._session_id
	check(session.length() == 32 and client.attempts == 1, "Expected one new session")
	client._connection._is_connected = true
	check(not client.is_connected_db(), "Socket opened before admission")
	client._connection._is_connected = false

	client._connection.last_close_code = client.SESSION_BUSY
	client._connection.disconnected.emit()
	client.reconnect_db()
	await create_timer(0.35).timeout
	check(client.attempts == 2 and disconnects == 0, "Busy socket should retry once internally")
	check(client._session_id == session, "Retry changed session")

	client._busy_retries = client.MAX_BUSY_RETRIES
	client._connection.disconnected.emit()
	check(disconnects == 1, "Exhaustion should notify the caller")
	client.reconnect_db()
	client._connection.disconnected.emit()
	client.disconnect_db()
	await create_timer(0.35).timeout
	check(client.attempts == 3 and client._session_id.is_empty(), "Logout did not cancel retry")
	client.reconnect_db()
	check(client._session_id != session and client.attempts == 4, "Logout reused the old session")
	client.queue_free()
	await process_frame
	quit(1 if failed else 0)
