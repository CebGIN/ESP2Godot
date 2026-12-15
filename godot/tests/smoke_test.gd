extends SceneTree
## Prueba de integración headless contra el servidor TCP del ESP32.
##
## Uso:
##   godot --headless --path godot --script res://tests/smoke_test.gd -- \
##       --host esp2godot.local --port 4242

const TcpClientScript = preload("res://scripts/tcp_client.gd")
const DEFAULT_HOST := "esp2godot.local"
const DEFAULT_PORT := 4242
const CONNECT_TIMEOUT_SEC := 8.0
const RESPONSE_TIMEOUT_SEC := 5.0

var _messages_a: Array = []
var _messages_b: Array = []
var _errors_a: Array = []
var _errors_b: Array = []
var _reasons_a: Array = []
var _reasons_b: Array = []
var _failures: int = 0


func _initialize() -> void:
	_run()


func _run() -> void:
	var args := _parse_args(OS.get_cmdline_user_args())
	var host := str(args.get("host", DEFAULT_HOST))
	var port := int(str(args.get("port", DEFAULT_PORT)))

	print("[smoke] Servidor %s:%d" % [host, port])

	var a = TcpClientScript.new()
	var b = TcpClientScript.new()
	a.name = "ClienteA"
	b.name = "ClienteB"
	root.add_child(a)
	root.add_child(b)

	a.message_received.connect(func(message: Dictionary) -> void: _messages_a.append(message))
	b.message_received.connect(func(message: Dictionary) -> void: _messages_b.append(message))
	a.error_occurred.connect(func(message: String) -> void: _errors_a.append(message))
	b.error_occurred.connect(func(message: String) -> void: _errors_b.append(message))
	a.disconnected.connect(func(reason: String) -> void: _reasons_a.append(reason))
	b.disconnected.connect(func(reason: String) -> void: _reasons_b.append(reason))

	await create_timer(0.1).timeout

	if not await _connect_client(a, host, port, "A", _errors_a, _reasons_a):
		_finish(a, b, 1)
		return
	if not await _connect_client(b, host, port, "B", _errors_b, _reasons_b):
		_finish(a, b, 1)
		return

	var id_a: int = a.client_id
	var id_b: int = b.client_id
	_check(id_a != id_b, "Los dos clientes recibieron IDs distintos (A=%d, B=%d)." % [id_a, id_b])

	var join_expected := {"type": "join", "client_id": id_b}
	var join_ok: bool = await _wait_until(
		func() -> bool: return _has_message(_messages_a, join_expected), RESPONSE_TIMEOUT_SEC)
	_check(join_ok, "A recibió 'join' de B.")

	# Ping medido por el propio cliente (registra la latencia al recibir el pong).
	var ping_seq: int = a.send_ping()
	_check(ping_seq > 0, "A envió un ping (seq=%d)." % ping_seq)
	var pong_expected := {"type": "pong", "seq": ping_seq, "client_id": id_a}
	var pong_ok: bool = await _wait_until(
		func() -> bool: return _has_message(_messages_a, pong_expected), RESPONSE_TIMEOUT_SEC)
	_check(pong_ok, "A recibió 'pong' con el mismo seq y su client_id.")
	_check(a.last_latency_ms >= 0, "La latencia se registró en el cliente (%d ms)." % a.last_latency_ms)

	# Broadcast: un say de A debe llegar a A y a B con el campo from correcto.
	var text := "hola desde A #%d" % Time.get_ticks_msec()
	var send_err: int = a.send_message({"type": "say", "text": text})
	_check(send_err == OK, "A envió un mensaje 'say'.")

	var say_expected := {"type": "say", "from": id_a, "text": text}
	var say_a_ok: bool = await _wait_until(
		func() -> bool: return _has_message(_messages_a, say_expected), RESPONSE_TIMEOUT_SEC)
	var say_b_ok: bool = await _wait_until(
		func() -> bool: return _has_message(_messages_b, say_expected), RESPONSE_TIMEOUT_SEC)
	_check(say_a_ok, "A recibió su propio mensaje por broadcast.")
	_check(say_b_ok, "B recibió el mensaje de A por broadcast.")

	# Baja limpia: A debe recibir 'leave' con el ID de B.
	b.disconnect_from_server()
	_check(b.state == TcpClientScript.State.DISCONNECTED, "B quedó desconectado tras solicitar el cierre.")
	var leave_expected := {"type": "leave", "client_id": id_b}
	var leave_ok: bool = await _wait_until(
		func() -> bool: return _has_message(_messages_a, leave_expected), RESPONSE_TIMEOUT_SEC)
	_check(leave_ok, "A recibió 'leave' de B.")

	if _failures == 0:
		print("[smoke] RESULTADO: OK")
		_finish(a, b, 0)
	else:
		printerr("[smoke] RESULTADO: %d fallo(s)" % _failures)
		print("         errores A=%s B=%s" % [str(_errors_a), str(_errors_b)])
		print("         motivos A=%s B=%s" % [str(_reasons_a), str(_reasons_b)])
		_finish(a, b, 1)


func _connect_client(client, host: String, port: int, label: String, errors: Array, reasons: Array) -> bool:
	var err: int = client.connect_to_server(host, port)
	if err != OK:
		_fail("No se pudo iniciar la conexión de %s (error %d)." % [label, err])
		return false

	var connected_ok: bool = await _wait_until(
		func() -> bool: return client.state == TcpClientScript.State.CONNECTED and client.client_id > 0,
		CONNECT_TIMEOUT_SEC)
	if not connected_ok:
		_fail("Tiempo agotado conectando %s (estado=%d, errores=%s, motivos=%s)." % [
			label, client.state, str(errors), str(reasons)])
		return false

	_check(client.client_id >= 1 and client.client_id <= 4,
		"%s recibió un client_id válido (%d)." % [label, client.client_id])
	_check(client.max_clients == 4, "%s recibió max_clients=4." % label)
	print("[smoke] %s conectado con client_id=%d" % [label, client.client_id])
	return true


func _wait_until(condition: Callable, timeout_sec: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if condition.call():
			return true
		await create_timer(0.05).timeout
	return bool(condition.call())


func _has_message(messages: Array, expected: Dictionary) -> bool:
	for message in messages:
		if typeof(message) != TYPE_DICTIONARY:
			continue
		var matches := true
		for key in expected.keys():
			if not message.has(key) or not _value_matches(message[key], expected[key]):
				matches = false
				break
		if matches:
			return true
	return false


func _value_matches(actual: Variant, expected: Variant) -> bool:
	var actual_is_number := typeof(actual) == TYPE_INT or typeof(actual) == TYPE_FLOAT
	var expected_is_number := typeof(expected) == TYPE_INT or typeof(expected) == TYPE_FLOAT
	if actual_is_number and expected_is_number:
		return is_equal_approx(float(actual), float(expected))
	return actual == expected


func _check(condition: bool, description: String) -> void:
	if condition:
		print("[smoke] OK    - %s" % description)
	else:
		_fail(description)


func _fail(description: String) -> void:
	_failures += 1
	printerr("[smoke] FALLO - %s" % description)


func _parse_args(raw: PackedStringArray) -> Dictionary:
	var result: Dictionary = {}
	var i := 0
	while i < raw.size():
		var arg := raw[i]
		if arg == "--host" and i + 1 < raw.size():
			result["host"] = raw[i + 1]
			i += 2
		elif arg == "--port" and i + 1 < raw.size():
			result["port"] = raw[i + 1]
			i += 2
		else:
			i += 1
	return result


func _finish(a, b, exit_code: int) -> void:
	if is_instance_valid(a):
		a.queue_free()
	if is_instance_valid(b):
		b.queue_free()
	quit(exit_code)
