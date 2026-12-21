extends SceneTree

func _initialize() -> void:
	var client := SpacetimeDBClient.new()
	var reader := BSATNDeserializer.new(SpacetimeDBSchema.new(""), client)
	client._deserializer = reader
	var stream := StreamPeerBuffer.new()
	stream.put_u8(0) # Returned
	stream.put_u32(2)
	stream.put_u16(0x1234)
	stream.put_64(0) # Timestamp
	stream.put_64(0) # Duration
	stream.put_u32(7) # Request ID
	stream.seek(0)
	var reply := reader._read_procedure_result_message(stream)
	if reply == null or reader.has_error():
		client.free()
		quit(1)
		return
	client._handle_parsed_message(reply)
	var pending := SpacetimeDBProcedureCall.create(client, 7, &"U16")
	client._pending_procedure_call[7] = pending
	stream.seek(0)
	client._handle_parsed_message(reader._read_procedure_result_message(stream))
	var ok: bool = pending.result != null and pending.result.result_ok == 0x1234
	client.free()
	quit(0 if ok else 1)
