class_name TcpClient
extends Node
## Cliente TCP no bloqueante para el servidor ESP32.
##
## Protocolo: [longitud uint32 big-endian][payload JSON UTF-8].
## Usa StreamPeerTCP porque MultiplayerAPI no funciona sobre TCP crudo.

signal connected(client_id: int, max_clients: int)
signal disconnected(reason: String)
signal message_received(message: Dictionary)
signal error_occurred(message: String)
signal latency_updated(latency_ms: int)

const HEADER_SIZE := 4
const MAX_PAYLOAD := 512
const CONNECT_TIMEOUT_MSEC := 5000
const HEARTBEAT_INTERVAL_MSEC := 5000
const PONG_TIMEOUT_MSEC := 15000

enum State { DISCONNECTED, CONNECTING, CONNECTED }

var state: int = State.DISCONNECTED
var client_id: int = 0
var max_clients: int = 0
var last_latency_ms: int = -1

var _peer: StreamPeerTCP = null
var _host: String = ""
var _port: int = 0
var _rx_buffer: PackedByteArray = PackedByteArray()
var _connect_started_ms: int = 0
var _last_heartbeat_ms: int = 0
var _next_ping_seq: int = 1
var _pending_pings: Dictionary = {}
var _welcome_received: bool = false


func _exit_tree() -> void:
	if _peer != null:
		var status := _peer.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED or status == StreamPeerTCP.STATUS_CONNECTING:
			_peer.disconnect_from_host()
		_peer = null


func _process(_delta: float) -> void:
	if state == State.DISCONNECTED or _peer == null:
		return

	_peer.poll()
	var status := _peer.get_status()

	if state == State.CONNECTING:
		if status == StreamPeerTCP.STATUS_CONNECTED:
			_enter_connected()
		elif status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE:
			_handle_disconnect("No se pudo conectar con %s:%d." % [_host, _port])
		elif Time.get_ticks_msec() - _connect_started_ms >= CONNECT_TIMEOUT_MSEC:
			_handle_disconnect("Tiempo de conexión agotado (%s:%d)." % [_host, _port])
		return

	# Leer primero permite procesar los últimos bytes aunque el servidor ya haya cerrado.
	_read_available()
	if state != State.CONNECTED:
		return

	if _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_handle_disconnect("El servidor cerró la conexión.")
		return

	_check_heartbeat()


## Inicia una conexión TCP. El resultado real llega por las señales connected/disconnected.
func connect_to_server(host: String, port: int) -> Error:
	if state != State.DISCONNECTED:
		error_occurred.emit("Ya hay una conexión en curso.")
		return ERR_ALREADY_IN_USE

	var clean_host := host.strip_edges()
	if clean_host.is_empty():
		error_occurred.emit("La dirección del servidor está vacía.")
		return ERR_INVALID_PARAMETER
	if port < 1 or port > 65535:
		error_occurred.emit("El puerto debe estar entre 1 y 65535.")
		return ERR_INVALID_PARAMETER

	var peer := StreamPeerTCP.new()
	var err := peer.connect_to_host(clean_host, port)
	if err != OK:
		error_occurred.emit("No se pudo iniciar la conexión a %s:%d (%s)." % [clean_host, port, error_string(err)])
		return err

	_host = clean_host
	_port = port
	_peer = peer
	_peer.set_no_delay(true)
	_rx_buffer = PackedByteArray()
	_pending_pings.clear()
	_welcome_received = false
	_next_ping_seq = 1
	_connect_started_ms = Time.get_ticks_msec()
	state = State.CONNECTING
	return OK


## Cierra la conexión de forma ordenada.
func disconnect_from_server(reason: String = "Cierre solicitado.") -> void:
	if state == State.DISCONNECTED:
		return

	if _peer != null:
		var status := _peer.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED or status == StreamPeerTCP.STATUS_CONNECTING:
			_peer.disconnect_from_host()

	_reset_state()
	disconnected.emit(reason)


## Envía un objeto JSON como frame. Devuelve OK si se entregó al socket.
func send_message(message: Dictionary) -> Error:
	if state != State.CONNECTED or _peer == null:
		error_occurred.emit("No hay conexión con el servidor.")
		return ERR_UNCONFIGURED

	var payload := JSON.stringify(message).to_utf8_buffer()
	var size := payload.size()
	if size == 0 or size > MAX_PAYLOAD:
		error_occurred.emit("El mensaje ocupa %d bytes; el máximo es %d." % [size, MAX_PAYLOAD])
		return ERR_INVALID_PARAMETER

	var frame := PackedByteArray()
	frame.resize(HEADER_SIZE + size)
	frame[0] = (size >> 24) & 0xFF
	frame[1] = (size >> 16) & 0xFF
	frame[2] = (size >> 8) & 0xFF
	frame[3] = size & 0xFF
	for i in range(size):
		frame[HEADER_SIZE + i] = payload[i]

	var err := _peer.put_data(frame)
	if err != OK:
		_handle_disconnect("Error de envío TCP: %s." % error_string(err))
	return err


## Envía un ping y lo registra para medir la latencia cuando llegue el pong.
## Devuelve el número de secuencia, o 0 si no se pudo enviar.
func send_ping() -> int:
	if state != State.CONNECTED:
		return 0

	var seq := _next_ping_seq
	_next_ping_seq = (_next_ping_seq % 1_000_000_000) + 1
	var sent_ms := Time.get_ticks_msec()
	var err := send_message({"type": "ping", "seq": seq})
	if err != OK:
		return 0
	_pending_pings[seq] = sent_ms
	return seq


func _enter_connected() -> void:
	state = State.CONNECTED
	_peer.set_no_delay(true)
	_last_heartbeat_ms = Time.get_ticks_msec()


func _read_available() -> void:
	while state == State.CONNECTED and _peer != null:
		var available := _peer.get_available_bytes()
		if available <= 0:
			break

		var to_read := mini(available, 2048)
		var result: Array = _peer.get_partial_data(to_read)
		var err := int(result[0])
		if err != OK:
			_handle_disconnect("Error de lectura TCP: %s." % error_string(err))
			return

		var chunk: PackedByteArray = result[1]
		if chunk.is_empty():
			break

		_rx_buffer.append_array(chunk)
		if not _process_frames():
			return


func _process_frames() -> bool:
	while _rx_buffer.size() >= HEADER_SIZE:
		var payload_len := (int(_rx_buffer[0]) << 24) \
			| (int(_rx_buffer[1]) << 16) \
			| (int(_rx_buffer[2]) << 8) \
			| int(_rx_buffer[3])

		if payload_len <= 0 or payload_len > MAX_PAYLOAD:
			_protocol_error("longitud de frame inválida (%d)." % payload_len)
			return false
		if _rx_buffer.size() < HEADER_SIZE + payload_len:
			break

		var payload := _rx_buffer.slice(HEADER_SIZE, HEADER_SIZE + payload_len)
		_rx_buffer = _rx_buffer.slice(HEADER_SIZE + payload_len)

		var text := payload.get_string_from_utf8()
		var json := JSON.new()
		var parse_err := json.parse(text)
		if parse_err != OK:
			_protocol_error("JSON inválido del servidor (%s)." % json.get_error_message())
			return false

		var data: Variant = json.data
		if typeof(data) != TYPE_DICTIONARY:
			_protocol_error("el mensaje del servidor no es un objeto JSON.")
			return false

		var message: Dictionary = data
		if not message.has("type") or typeof(message["type"]) != TYPE_STRING:
			_protocol_error("mensaje del servidor sin campo 'type'.")
			return false

		_handle_message(message)
		if state != State.CONNECTED:
			return false
	return true


func _handle_message(message: Dictionary) -> void:
	var message_type: String = message["type"]

	match message_type:
		"welcome":
			var new_id := int(message.get("client_id", 0))
			var new_max := int(message.get("max_clients", 0))
			if new_id <= 0 or new_max <= 0:
				_protocol_error("mensaje 'welcome' inválido.")
				return
			client_id = new_id
			max_clients = new_max
			if not _welcome_received:
				_welcome_received = true
				connected.emit(client_id, max_clients)
		"pong":
			_handle_pong(message)

	message_received.emit(message)


func _handle_pong(message: Dictionary) -> void:
	var seq := int(message.get("seq", -1))
	if _pending_pings.has(seq):
		var sent_ms := int(_pending_pings[seq])
		_pending_pings.erase(seq)
		last_latency_ms = maxi(0, Time.get_ticks_msec() - sent_ms)
		latency_updated.emit(last_latency_ms)


func _check_heartbeat() -> void:
	if not _welcome_received:
		return

	var now := Time.get_ticks_msec()

	for seq in _pending_pings.keys():
		if now - int(_pending_pings[seq]) >= PONG_TIMEOUT_MSEC:
			_handle_disconnect("El servidor no responde (timeout de heartbeat).")
			return

	if now - _last_heartbeat_ms >= HEARTBEAT_INTERVAL_MSEC:
		_last_heartbeat_ms = now
		if send_ping() == 0 and state == State.CONNECTED:
			_handle_disconnect("No se pudo enviar el heartbeat.")


func _protocol_error(detail: String) -> void:
	_handle_disconnect("Protocolo inválido: %s" % detail)


func _handle_disconnect(reason: String) -> void:
	if state == State.DISCONNECTED:
		return

	if _peer != null:
		var status := _peer.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED or status == StreamPeerTCP.STATUS_CONNECTING:
			_peer.disconnect_from_host()

	_reset_state()
	disconnected.emit(reason)


func _reset_state() -> void:
	state = State.DISCONNECTED
	_peer = null
	_rx_buffer = PackedByteArray()
	_pending_pings.clear()
	client_id = 0
	max_clients = 0
	_welcome_received = false
	last_latency_ms = -1
