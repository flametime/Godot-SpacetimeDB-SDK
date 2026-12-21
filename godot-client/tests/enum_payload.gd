extends SceneTree

class Payload extends RustEnum:
	const enum_options: Array[StringName] = [&"I16", &"F64", &"Bool", &"String", &"vec_I16", &"", &"opt_Bool", &"opt_Bool"]

func _initialize() -> void:
	var schema := SpacetimeDBSchema.new("")
	var reader := BSATNDeserializer.new(schema, null)
	var writer := BSATNSerializer.new(schema)
	var values := [-2, 1.0, false, "", [1, -2], null, Option.some(false), Option.none()]
	var expected: Array[String] = ["00feff", "01000000000000f03f", "0200", "0300000000", "04020000000100feff", "05", "060000", "0701"]
	var ok := true
	for tag in values.size():
		var payload := Payload.new()
		payload.value = tag
		payload.data = values[tag]
		var bytes := writer._serialize_arguments([payload, 42], ["Payload", "U8"])
		var stream := StreamPeerBuffer.new()
		stream.data_array = expected[tag].hex_decode()
		var decoded := Payload.new()
		reader._populate_enum_from_bytes(stream, decoded)
		var encoded_ok := bytes.hex_encode() == expected[tag] + "2a"
		var data_ok: bool = decoded.data == payload.data
		if payload.data is Option:
			data_ok = decoded.data is Option and decoded.data.data == payload.data.data
		if not encoded_ok or reader.has_error() or decoded.value != tag or not data_ok:
			printerr("Incorrect enum payload for ", Payload.enum_options[tag])
			ok = false

	var invalid_vector := Payload.new()
	invalid_vector.value = 4
	invalid_vector.data = 42
	var rejected := writer._serialize_arguments([invalid_vector], ["Payload"])
	if not writer.has_error() or not rejected.is_empty():
		printerr("Accepted a scalar for vec_I16")
		ok = false

	for invalid in ["ff", "00ff"]:
		var stream := StreamPeerBuffer.new()
		stream.data_array = invalid.hex_decode()
		reader.clear_error()
		reader._populate_enum_from_bytes(stream, Payload.new())
		if not reader.has_error():
			printerr("Accepted invalid enum bytes: ", invalid)
			ok = false
	quit(0 if ok else 1)
