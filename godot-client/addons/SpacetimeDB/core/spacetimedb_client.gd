#@tool
class_name SpacetimeDBClient extends Node

# --- Configuration ---
@export var base_url: String = "http://127.0.0.1:3000"
@export var database_name: String = "quickstart-chat" # Example
@export var schema_path: String = "res://spacetime_bindings/schema"
@export var auto_connect: bool = false
@export var auto_request_token: bool = true
@export var token_save_path: String = "user://spacetimedb_token.dat" # Use a more specific name
@export var one_time_token: bool = false
@export var save_token: bool = true
@export var compression: SpacetimeDBConnection.CompressionPreference
@export var debug_mode: bool = true
@export var current_subscriptions: Dictionary[int, SpacetimeDBSubscription]
@export var use_threading: bool = true

var deserializer_worker: Thread
var _packet_queue: Array[PackedByteArray] = []
var _packet_semaphore: Semaphore
var _result_queue: Array[Resource] = []
var _result_mutex: Mutex
var _packet_mutex: Mutex
var _thread_should_exit: bool = false

@export var connection_options: SpacetimeDBConnectionOptions


# --- Components ---
var _connection: SpacetimeDBConnection
var _deserializer: BSATNDeserializer
var _serializer: BSATNSerializer
var _local_db: LocalDatabase
var _rest_api: SpacetimeDBRestAPI # Optional, for token/REST calls

# --- State ---
const SESSION_BUSY := 4000

var _session_id: String
var _busy_retries_left := 0
var _connecting := false
var _connection_id: PackedByteArray
var _identity: PackedByteArray
var _token: String
var _is_initialized := false
var _received_initial_subscription := false
var _next_query_id := 0
var _next_request_id := 0
var _pending_reducer_call: Dictionary[int, SpacetimeDBReducerCall] = {}
var _pending_procedure_call: Dictionary[int, SpacetimeDBProcedureCall] = {}
var _pending_subscriptions: Dictionary[int, SpacetimeDBSubscription]
var _pending_one_off_query_callbacks: Dictionary[int,SpacetimeDBPendingOneOffQuery]

# --- Signals ---
signal connected(identity: PackedByteArray, token: String)
signal disconnected
signal connection_error(code: int, reason: String)
signal database_initialized
signal database_update(table_update: TableUpdateData) # Emitted for each table update

# From LocalDatabase
signal row_inserted(table_name: String, row: Resource)
signal row_updated(table_name: String, old_row: Resource, new_row: Resource)
signal row_deleted(table_name: String, row: Resource)
signal row_transactions_completed(table_name: String)

signal reducer_call_response(response: ReducerResultMessage)
signal reducer_call_timeout(request_id: int) # TODO: Implement timeout logic
signal procedure_call_response(response: ProcedureResultMessage)
signal transaction_update_received(update: TransactionUpdateMessage)

func _ready():
	if auto_connect:
		initialize_and_connect()

func _exit_tree():
	_session_id = ""
	_reset_socket()

func _reset_socket() -> void:
	_cancel_token_request()
	_connecting = false
	_connection_id = PackedByteArray()
	# Don't deliver queued packets from this socket on its replacement.
	if deserializer_worker:
		_thread_should_exit = true
		_packet_semaphore.post()
		deserializer_worker.wait_to_finish()
		deserializer_worker = null
		_packet_queue.clear()
		_result_queue.clear()
		_thread_should_exit = false

# virtual func _init_db()
func _init_db(local_db: LocalDatabase) -> void:
	pass

func print_log(log_message: String):
	if debug_mode:
		print(log_message)

func initialize_and_connect():
	if _connection:
		printerr("SpacetimeDBClient: already Initialized. something went wrong.")
		return

	_connecting = true
	if not connection_options:
		connection_options = SpacetimeDBConnectionOptions.new()
	print_log("SpacetimeDBClient: Initializing...")
	# 1. Load Schema
	var module_name: String = get_meta("module_name", "")
	var schema := SpacetimeDBSchema.new(module_name, schema_path, debug_mode)
	# 2. Initialize Parser
	_deserializer = BSATNDeserializer.new(schema, self, debug_mode)
	_serializer = BSATNSerializer.new(schema,debug_mode)

	# 3. Initialize Local Database
	_local_db = LocalDatabase.new(schema, self)
	_init_db(_local_db)

	# Connect to LocalDatabase signals to re-emit them
	_local_db.row_inserted.connect(func(tn, r) -> void: row_inserted.emit(tn, r))
	_local_db.row_updated.connect(func(tn, p, r) -> void: row_updated.emit(tn, p, r))
	_local_db.row_deleted.connect(func(tn, r) -> void: row_deleted.emit(tn, r))
	_local_db.row_transactions_completed.connect(func(tn) -> void: row_transactions_completed.emit(tn))
	_local_db.name = "LocalDatabase"
	add_child(_local_db) # Add as child if it needs signals

	# 4. Initialize Connection Handler
	_connection = SpacetimeDBConnection.new(connection_options, database_name)
	_connection.disconnected.connect(_on_disconnected)
	_connection.connection_error.connect(_on_connection_error)
	_connection.message_received.connect(_on_websocket_message_received)
	_connection.name = "Connection"
	add_child(_connection)

	# 5. wait a frame to make sure everything is ready.
	await get_tree().process_frame
	_is_initialized = true
	print_log("SpacetimeDBClient: Initialization complete.")
	self.database_initialized.emit()

	# A signal handler can cancel or restart the connection.
	if _connecting and not _rest_api and not _connection.is_active():
		_load_token_or_request()

func _load_token_or_request():
	if not _token.is_empty():
		# If token is already set, use it
		_on_token_received(_token)
		return

	if one_time_token == false:
		# Try loading saved token
		if FileAccess.file_exists(token_save_path):
			var file := FileAccess.open(token_save_path, FileAccess.READ)
			if file:
				var saved_token := file.get_as_text().strip_edges()
				file.close()
				if not saved_token.is_empty():
					print_log("SpacetimeDBClient: Using saved token.")
					_on_token_received(saved_token) # Directly use the saved token
					return

	# If no valid saved token, request a new one if auto-request is enabled
	if auto_request_token:
		print_log("SpacetimeDBClient: No valid saved token found, requesting new one.")
		_rest_api = SpacetimeDBRestAPI.new(base_url, debug_mode)
		_rest_api.token_received.connect(_on_token_received)
		_rest_api.token_request_failed.connect(_on_token_request_failed)
		add_child(_rest_api)
		_rest_api.request_new_token()
	else:
		printerr("SpacetimeDBClient: No token available and auto_request_token is false.")
		_on_connection_error(-1, "Authentication token unavailable")

func _cancel_token_request() -> void:
	if _rest_api:
		_rest_api.token_received.disconnect(_on_token_received)
		_rest_api.token_request_failed.disconnect(_on_token_request_failed)
		_rest_api.queue_free()
		_rest_api = null

func _generate_connection_id() -> String:
	return Crypto.new().generate_random_bytes(16).hex_encode()

func _on_token_received(received_token: String):
	_cancel_token_request()
	print_log("SpacetimeDBClient: Token acquired.")
	self._token = received_token
	if save_token and connection_options.save_token:
		_save_token(received_token)
	_connection.set_token(self._token)
	if _session_id.is_empty():
		_identity = PackedByteArray()
		_session_id = _generate_connection_id()
	_busy_retries_left = connection_options.session_busy_max_retries
	_open_socket()

func _on_token_request_failed(error_code: int, response_body: String):
	printerr("SpacetimeDBClient: Failed to acquire token. Cannot connect.")
	_on_connection_error(error_code, "Failed to acquire authentication token")

func _on_disconnected() -> void:
	# An error handler may already be fetching a token for the next connection.
	if _connection.last_close_code == -1 and _connecting:
		return
	# The server may still be retiring the previous socket for this session.
	if _connecting and _connection.last_close_code == SESSION_BUSY and _busy_retries_left > 0:
		_busy_retries_left -= 1
		var session := _session_id
		var delay := connection_options.session_busy_retry_delay
		await get_tree().create_timer(delay, true, false, true).timeout
		if _connecting and _session_id == session and is_inside_tree():
			_open_socket()
		return

	_reset_socket()
	disconnected.emit()

func _on_connection_error(code: int, reason: String) -> void:
	_reset_socket()
	connection_error.emit(code, reason)

func _save_token(token_to_save: String):
	var file := FileAccess.open(token_save_path, FileAccess.WRITE)
	if file:
		file.store_string(token_to_save)
		file.close()
	else:
		printerr("SpacetimeDBClient: Failed to save token to path: ", token_save_path)

func _clear_saved_token():
	var file := FileAccess.open(token_save_path, FileAccess.WRITE)
	if file:
		file.store_string("")
		file.close()
	else:
		printerr("SpacetimeDBClient: Failed to save token to path: ", token_save_path)


# --- WebSocket Message Handling ---
func _process(_delta: float) -> void:
	if deserializer_worker and _connection.is_connected_db():
		_process_results_asynchronously()

func _on_websocket_message_received(raw_bytes: PackedByteArray):
	if not _is_initialized or _session_id.is_empty(): return
	if use_threading:
		_packet_mutex.lock()
		_packet_queue.append(raw_bytes)
		_packet_mutex.unlock()
		_packet_semaphore.post()
	else:
		var messages := _parse_packet_and_get_resource(_decompress_and_parse(raw_bytes))
		for message: Resource in messages:
			if _session_id.is_empty():
				break
			_handle_parsed_message(message)

func _thread_loop() -> void:
	while not _thread_should_exit:
		_packet_semaphore.wait()
		if _thread_should_exit: break

		_packet_mutex.lock()

		if _packet_queue.is_empty():
			_packet_mutex.unlock()
			continue
		if _packet_queue.size() >1:
			print_log("BSATN-Thread: package_queue: " + str(_packet_queue.size()))
		var packet_to_process: PackedByteArray = _packet_queue.pop_front()
		_packet_mutex.unlock()

		var message_resources: Array[Resource]
		var payload := _decompress_and_parse(packet_to_process)
		message_resources = _parse_packet_and_get_resource(payload)

		if message_resources.size() >= 1:
			_result_mutex.lock()
			for message in message_resources:
				_result_queue.append(message)
			_result_mutex.unlock()


func _process_results_asynchronously():
	if use_threading and not _result_mutex:
		printerr("SpacetimeDBClient: Threading setup corrupted: _result_mutex missing")
		return

	if use_threading: _result_mutex.lock()

	if _result_queue.is_empty():
		if use_threading: _result_mutex.unlock()
		return
	# shallow copy the queue to reduce block time.
	var result_queue_copy := _result_queue.duplicate()
	_result_queue.clear()
	if use_threading: _result_mutex.unlock()

	while not result_queue_copy.is_empty() and not _session_id.is_empty():
		_handle_parsed_message(result_queue_copy.pop_front())
		if result_queue_copy.size() >= 1:
			print_log("BSATN-Thread: result_queue: " + str(result_queue_copy.size()))



func _decompress_and_parse(raw_bytes: PackedByteArray) -> PackedByteArray:
	var compression = raw_bytes[0]
	var payload = raw_bytes.slice(1)
	match compression:
		0: pass
		1: printerr("SpacetimeDBClient (Thread) : Brotli compression not supported!")
		2: payload = DataDecompressor.decompress_packet(payload)
	return payload

func _parse_packet_and_get_resource(bsatn_bytes: PackedByteArray) -> Array[Resource]:
	if not _deserializer: return []

	var result := _deserializer.process_bytes_and_extract_messages(bsatn_bytes)

	if _deserializer.has_error() or result.is_empty():
		printerr("SpacetimeDBClient: Failed to parse BSATN packet: ", _deserializer.get_last_error())
		return []
	return result

func _handle_parsed_message(message_resource: Resource):
	if message_resource == null:
		printerr("SpacetimeDBClient: Parser returned null message resource.")
		return

	# Handle known message types

	if message_resource is IdentityTokenMessage:
		var identity_token: IdentityTokenMessage = message_resource
		print_log("SpacetimeDBClient: Received Identity Token Message.")
		if not _connecting:
			return
		if not _identity.is_empty() and _identity != identity_token.identity:
			disconnect_db()
			connection_error.emit(ERR_INVALID_DATA, "Reconnect returned a different identity")
			return
		_identity = identity_token.identity
		if not _token and identity_token.token:
			_token = identity_token.token
		_connection_id = identity_token.connection_id
		_connecting = false
		self.connected.emit(_identity, _token)

	elif message_resource is SubscribeAppliedMessage:
		var message: SubscribeAppliedMessage = message_resource
		_local_db.apply_database_subscription_applied(message)
		var sub : SpacetimeDBSubscription= _pending_subscriptions.get(message.query_id.id)
		sub.applied.emit()
		_pending_subscriptions.erase(sub.query_id)
		current_subscriptions.set(sub.query_id, sub)
		return

	elif message_resource is UnsubscribeAppliedMessage:
		var message : UnsubscribeAppliedMessage = message_resource
		var sub : SpacetimeDBSubscription= current_subscriptions.get(message.query_id.id)
		_local_db.apply_database_unsubscription_applied(message)
		sub.end.emit()
		current_subscriptions.erase(sub.query_id)
		sub.queue_free()
		print_log("SpacetimeDBClient: Received UnsubscribeAppliedMessage")
		return

	elif message_resource is SubscriptionErrorMessage:
		var message : SubscriptionErrorMessage = message_resource
		var sub : SpacetimeDBSubscription= _pending_subscriptions.get(message.query_id.id)
		if sub:
			sub.end.emit()
			_pending_subscriptions.erase(sub.query_id)
			sub.queue_free()
		printerr("SpacetimeDBClient: Received SubscriptionErrorMessage: %s", message.error_message)
		return

	elif message_resource is TransactionUpdateMessage:
		_handle_transaction_update(message_resource)
		return

	elif message_resource is OneOffQueryResponseMessage:
		var message : OneOffQueryResponseMessage = message_resource
		var pending_query: SpacetimeDBPendingOneOffQuery = _pending_one_off_query_callbacks.get(message.request_id,SpacetimeDBPendingOneOffQuery.new())
		var callback: Callable
		callback = pending_query.callback
		_pending_one_off_query_callbacks.erase(message.request_id)
		if callback.is_valid():
			callback.call(message)
		else:
			printerr("Callback for one off query request %s is invalid" % message.request_id)
		if pending_query.save && message.result_ok.size():
			var tx_update : TransactionUpdateMessage = TransactionUpdateMessage.new()
			var db_update := DatabaseUpdateData.new()
			db_update.tables = message.result_ok
			tx_update.query_sets.append(db_update)
			_handle_transaction_update(tx_update)
		print_log("SpacetimeDBClient: Received message resource type: OneOffQueryResponseMessage")
		return

	elif message_resource is ReducerResultMessage:
		#print_log("SpacetimeDBClient: Handle Reducer result message")
		match message_resource.reducer_result.value:
			ReducerOutcomeEnum.Options.ok:
				var ok_payload: ReducerResultOk = message_resource.reducer_result.get_ok()
				if ok_payload:
					_handle_transaction_update(ok_payload.tx_update)
				print_log("SpacetimeDBClient: Reducer returned sucessfully with data: %s" % str(message_resource.reducer_result.get_ok()))
			ReducerOutcomeEnum.Options.okEmpty:
				print_log("SpacetimeDBClient: Reducer returned sucessfully without data")
			ReducerOutcomeEnum.Options.err:
				if debug_mode:
					printerr("SpacetimeDBClient: Reducer returned with error: ", message_resource.reducer_result.get_err())
			ReducerOutcomeEnum.Options.internalError:
				if debug_mode:
					printerr("SpacetimeDBClient: Reducer returned with server internal error: ", message_resource.reducer_result.get_internal_error())
		if _pending_reducer_call.has(message_resource.request_id):
			var reducer_call := _pending_reducer_call[message_resource.request_id]
			_pending_reducer_call.erase(message_resource.request_id)
			reducer_call.on_response(message_resource)
			reducer_call_response.emit(message_resource)
		else:
			printerr("SpacetimeDBClient: Reducer timed out before the response message arrived")
		return
	elif message_resource is ProcedureResultMessage:
		var request_id = message_resource.request_id
		var procedure_call : SpacetimeDBProcedureCall = _pending_procedure_call.get(request_id)
		_pending_procedure_call.erase(request_id)
		if not procedure_call:
			printerr("SpacetimeDBClient: Pending procedure call for request_id %s not found"% request_id)
		procedure_call.on_response(message_resource)
		procedure_call_response.emit(message_resource)
	else:
		print_log("SpacetimeDBClient: Received unhandled message resource type: " + message_resource.get_class())

func _make_committed_status() -> UpdateStatusData:
	var s := UpdateStatusData.new()
	s.status_type = UpdateStatusData.StatusType.COMMITTED
	return s

func _make_failed_status(failure_message: String) -> UpdateStatusData:
	var s := UpdateStatusData.new()
	s.status_type = UpdateStatusData.StatusType.FAILED
	s.failure_message = failure_message
	return s

func _handle_transaction_update(update_sets : TransactionUpdateMessage):
	for tx_update: DatabaseUpdateData in update_sets.query_sets:
		_local_db.apply_database_update(tx_update)
	# Emit the full transaction update signal regardless of status
	self.transaction_update_received.emit(update_sets)


# --- Public API ---

func connect_db(host_url: String, database_name: String, options: SpacetimeDBConnectionOptions = null):
	if _connecting or (_connection and _connection.is_active()):
		return
	host_url = host_url.trim_suffix("/")
	database_name = database_name.to_lower()
	var host_changed := _connection != null and host_url != base_url
	if not options and not host_changed:
		options = connection_options
	if not options:
		options = SpacetimeDBConnectionOptions.new()

	var token_changed := not options.token.is_empty() and options.token != _token
	if host_changed or database_name != self.database_name or token_changed:
		_session_id = ""
	if host_changed:
		_token = ""

	connection_options = options
	self.base_url = host_url
	self.database_name = database_name
	self.compression = options.compression
	self.one_time_token = options.one_time_token or host_changed
	if not options.token.is_empty():
		self._token = options.token
	self.debug_mode = options.debug_mode
	self.use_threading = options.threading

	if use_threading == true and not OS.has_feature("threads"):
		push_error("Threads not supported by this build (non-threaded export). Threading has been disabled.")
		use_threading = false

	_connecting = true
	if not _connection:
		initialize_and_connect()
	elif _is_initialized:
		_load_token_or_request()

func _open_socket() -> void:
	if use_threading and deserializer_worker == null:
		_packet_mutex = Mutex.new()
		_packet_semaphore = Semaphore.new()
		_result_mutex = Mutex.new()
		deserializer_worker = Thread.new()
		deserializer_worker.start(_thread_loop)

	var connection_id := _generate_connection_id()
	_connection.connect_to_database(
		base_url, database_name, connection_id, connection_options.confirmed_reads, _session_id
	)

## Resume the session after transport loss. The caller still restores subscriptions.
## Calling disconnect_db() first starts a new session instead.
func reconnect_db(clear_db: bool = false):
	if not _is_initialized:
		printerr("SpacetimeDBClient: not initialized. connect with connect_db() first")
		return
	if _connecting or _connection.is_active():
		return
	if clear_db:
		_local_db.clear_local_db()
	_connecting = true
	_load_token_or_request()

func disconnect_db(clear_db: bool = false):
	_reset_socket()
	_session_id = ""
	if not _connection:
		return
	if clear_db:
		_local_db.clear_local_db()
	_connection.disconnect_from_server()

func is_connected_db() -> bool:
	return _connection and _connection.is_connected_db() and not _connection_id.is_empty()

## The untyped local database instance, use the generated .Db property for querying
func get_local_database() -> LocalDatabase:
	return _local_db

func get_local_identity() -> PackedByteArray:
	return _identity

func get_token() -> StringName:
	return _token

func subscribe(queries: PackedStringArray) -> SpacetimeDBSubscription:
	if not is_connected_db():
		printerr("SpacetimeDBClient: Cannot subscribe, not connected.")
		return SpacetimeDBSubscription.fail(ERR_CONNECTION_ERROR)

	# 1. Generate a request ID
	var request_id := _next_request_id
	_next_request_id += 1
	var query_id := _next_query_id
	_next_query_id += 1
	# 2. Create the correct payload Resource
	var payload_data := SubscribeMessage.new(_next_request_id, query_id, queries)

	# 3. Serialize the complete ClientMessage using the universal function
	var message_bytes := _serializer.serialize_client_message(
		SpacetimeDBClientMessage.SUBSCRIBE,
		payload_data
	)

	if _serializer.has_error():
		printerr("SpacetimeDBClient: Failed to serialize Subscribe message: %s" % _serializer.get_last_error())
		return SpacetimeDBSubscription.fail(ERR_PARSE_ERROR)

	# 4. Create subscription handle
	var subscription := SpacetimeDBSubscription.create(self, query_id, queries)

	# 5. Send the binary message via WebSocket
	if _connection and _connection._websocket:
		var err := _connection.send_bytes(message_bytes)
		if err != OK:
			printerr("SpacetimeDBClient: Error sending Subscribe BSATN message: %s" % error_string(err))
			subscription.error = err
			subscription._ended = true
		else:
			print_log("SpacetimeDBClient: Subscribe request sent successfully (BSATN), Query ID: %d" % query_id)
			_pending_subscriptions.set(query_id, subscription)
			# Add as child for signals
			subscription.name = "Subscription"
			add_child(subscription)

		return subscription

	printerr("SpacetimeDBClient: Internal error - WebSocket peer not available in connection.")
	subscription.error = ERR_CONNECTION_ERROR
	subscription._ended = true
	return subscription

func unsubscribe(query_id: int, send_deletes: UnsubscribeMessage.UnsubscribeFlags = UnsubscribeMessage.UnsubscribeFlags.Default) -> Error:
	if not is_connected_db():
		printerr("SpacetimeDBClient: Cannot unsubscribe, not connected.")
		return ERR_CONNECTION_ERROR

	var request_id:= _next_request_id
	_next_request_id += 1
	# 1. Create the correct payload Resource
	var payload_data := UnsubscribeMessage.new(request_id, query_id)
	payload_data.flags = send_deletes
	# 2. Serialize the complete ClientMessage using the universal function
	var message_bytes := _serializer.serialize_client_message(
		SpacetimeDBClientMessage.UNSUBSCRIBE,
		payload_data
	)

	if _serializer.has_error():
		printerr("SpacetimeDBClient: Failed to serialize Unsubscribe message: %s" % _serializer.get_last_error())
		return ERR_PARSE_ERROR

	# 3. Send the binary message via WebSocket
	if _connection and _connection._websocket:
		var err := _connection.send_bytes(message_bytes)
		if err != OK:
			printerr("SpacetimeDBClient: Error sending Unsubscribe BSATN message: %s" % error_string(err))
			return err

		print_log("SpacetimeDBClient: Unsubscribe request sent successfully (BSATN), Query ID: %d" % query_id)
		return OK

	printerr("SpacetimeDBClient: Internal error - WebSocket peer not available in connection.")
	return ERR_CONNECTION_ERROR

## parameters:
## query: Sql stirng
## callback: primary way to get the result data
## save: bool. converts the result into a full transaction update if set to true.
## saving is adding "stale" data into the db until another subscription or one off query overwrites it.
func one_off_query(query: String, callback: Callable = func(ctx: OneOffQueryResponseMessage)->void: return, save:bool = false) -> Error:
	if not is_connected_db():
		printerr("SpacetimeDBClient: Cannot call a one off query, not connected.")
		return ERR_CONNECTION_ERROR
	var request_id:= _next_request_id
	_next_request_id += 1
	var payload_data := OneOffQueryMessage.new(request_id, query)
	var message_bytes := _serializer.serialize_client_message(
		SpacetimeDBClientMessage.ONEOFF_QUERY,
		payload_data
	)
	if _connection and _connection._websocket:
		var err := _connection.send_bytes(message_bytes)
		if err != OK:
			printerr("SpacetimeDBClient: Error sending One-off query BSATN message: %s" % error_string(err))
		else:
			var pending: SpacetimeDBPendingOneOffQuery = SpacetimeDBPendingOneOffQuery.new(request_id,callback, save)
			_pending_one_off_query_callbacks.set(request_id, pending)
			print_log("SpacetimeDBClient: One-off query request sent successfully (BSATN), Query: %s" % query)

	return OK

func call_reducer(reducer_name: String, args: Array = [], types: Array = []) -> SpacetimeDBReducerCall:
	if not is_connected_db():
		printerr("SpacetimeDBClient: Cannot call reducer, not connected.")
		return SpacetimeDBReducerCall.fail(ERR_CONNECTION_ERROR)

	var args_bytes := _serializer._serialize_arguments(args, types)

	if _serializer.has_error():
		printerr("Failed to serialize args for %s: %s" % [reducer_name, _serializer.get_last_error()])
		return SpacetimeDBReducerCall.fail(ERR_PARSE_ERROR)

	var request_id := _next_request_id
	_next_request_id += 1

	var call_data := CallReducerMessage.new(reducer_name, args_bytes, request_id, 0)
	var message_bytes := _serializer.serialize_client_message(
		SpacetimeDBClientMessage.CALL_REDUCER,
		call_data
	)

	if _serializer.has_error():
		printerr("SpacetimeDBClient: Failed to serialize CallReducer message: %s" % _serializer.get_last_error())
		return SpacetimeDBReducerCall.fail(ERR_PARSE_ERROR)

	if debug_mode: print("DEBUG: call_reducer: Calling reducer '%s' with request id '%d' and message bytes: %s (argument bytes: %s)" % [reducer_name, request_id, message_bytes, args_bytes])

	# Access the internal _websocket peer directly (might need adjustment if _connection API changes)
	if _connection and _connection._websocket: # Basic check
		var err := _connection.send_bytes(message_bytes)
		if err != OK:
			print("SpacetimeDBClient: Error sending CallReducer JSON message: ", err)
			return SpacetimeDBReducerCall.fail(err)
		var reducer_call = SpacetimeDBReducerCall.create(self, request_id)
		_pending_reducer_call.set(request_id, reducer_call)
		return reducer_call

	print("SpacetimeDBClient: Internal error - WebSocket peer not available in connection.")
	return SpacetimeDBReducerCall.fail(ERR_CONNECTION_ERROR)

func call_procedure(procedure_name: String, args: Array = [], types: Array = [], return_type: StringName = &"") -> SpacetimeDBProcedureCall:
	if not is_connected_db():
		printerr("SpacetimeDBClient: Cannot call procedure, not connected.")
		return SpacetimeDBProcedureCall.fail(ERR_CONNECTION_ERROR)

	var args_bytes := _serializer._serialize_arguments(args, types)

	if _serializer.has_error():
		printerr("Failed to serialize args for %s: %s" % [procedure_name, _serializer.get_last_error()])
		return SpacetimeDBProcedureCall.fail(ERR_PARSE_ERROR)

	var request_id := _next_request_id
	_next_request_id += 1
	var call_data := CallProcedureMessage.new(procedure_name, args_bytes, request_id, 0)
	var message_bytes := _serializer.serialize_client_message(
		SpacetimeDBClientMessage.CALL_PROCEDURE,
		call_data
	)

	if _serializer.has_error():
		printerr("SpacetimeDBClient: Failed to serialize CallProcedure message: %s" % _serializer.get_last_error())
		return SpacetimeDBProcedureCall.fail(ERR_PARSE_ERROR)

	if debug_mode: print("DEBUG: call_procedure: Calling procedure '%s' with request id '%d' and message bytes: %s (argument bytes: %s)" % [procedure_name, request_id, message_bytes, args_bytes])

	# Access the internal _websocket peer directly (might need adjustment if _connection API changes)
	if _connection and _connection._websocket: # Basic check
		var err := _connection.send_bytes(message_bytes)
		if err != OK:
			print("SpacetimeDBClient: Error sending CallProcedure JSON message: ", err)
			return SpacetimeDBProcedureCall.fail(err)
		var procedure_call = SpacetimeDBProcedureCall.create(self, request_id, return_type)
		_pending_procedure_call.set(request_id, procedure_call)
		return procedure_call

	print("SpacetimeDBClient: Internal error - WebSocket peer not available in connection.")
	return SpacetimeDBProcedureCall.fail(ERR_CONNECTION_ERROR)
