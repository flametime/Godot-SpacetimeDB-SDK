extends SceneTree

func _initialize() -> void:
	var writer := BSATNSerializer.new(null)
	var uuid := "00112233445566778899aabbccddeeff"
	var bytes := writer._serialize_arguments([uuid, 42], ["__uuid__", "U8"])
	var ok := bytes.hex_encode() == "ffeeddccbbaa998877665544332211002a"
	for invalid in ["", "abcd", uuid + "00", "x" + uuid.substr(1), "-" + uuid.substr(1), "+" + uuid.substr(1), 123]:
		var rejected := writer._serialize_arguments([invalid, 42], ["__uuid__", "U8"])
		if not writer.has_error() or not rejected.is_empty():
			printerr("Accepted malformed UUID: ", invalid)
			ok = false
	quit(0 if ok else 1)
