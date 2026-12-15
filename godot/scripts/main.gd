extends Control

const TcpClientScript = preload("res://scripts/tcp_client.gd")
const MAX_TEXT_BYTES := 200

const COLOR_CONNECTED := Color(0.4, 0.85, 0.45)
const COLOR_CONNECTING := Color(0.95, 0.75, 0.3)
const COLOR_DISCONNECTED := Color(0.9, 0.4, 0.4)

@onready var host_edit: LineEdit = %HostEdit
@onready var port_edit: LineEdit = %PortEdit
@onready var connect_button: Button = %ConnectButton
@onready var status_label: Label = %StatusLabel
@onready var latency_label: Label = %LatencyLabel
@onready var log_view: RichTextLabel = %LogView
@onready var message_edit: LineEdit = %MessageEdit
@onready var send_button: Button = %SendButton

var _client


func _ready() -> void:
	_client = TcpClientScript.new()
	_client.name = "TcpClient"
	_client.process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(_client)

	_client.connected.connect(_on_connected)
	_client.disconnected.connect(_on_disconnected)
	_client.message_received.connect(_on_message_received)
	_client.error_occurred.connect(_on_error_occurred)
	_client.latency_updated.connect(_on_latency_updated)

	connect_button.pressed.connect(_on_connect_pressed)
	send_button.pressed.connect(_on_send_pressed)
	message_edit.text_submitted.connect(_on_message_submitted)
	host_edit.text_submitted.connect(_on_host_submitted)
	port_edit.text_submitted.connect(_on_host_submitted)

	_refresh_ui()
	_log("Listo. Pulsa Conectar para unirte al servidor TCP del ESP32.")


func _refresh_ui() -> void:
	match _client.state:
		TcpClientScript.State.CONNECTED:
			host_edit.editable = false
			port_edit.editable = false
			connect_button.disabled = false
			connect_button.text = "Desconectar"
			message_edit.editable = true
			send_button.disabled = false
			status_label.text = "● Conectado · Cliente #%d de %d" % [_client.client_id, _client.max_clients]
			status_label.add_theme_color_override("font_color", COLOR_CONNECTED)
			latency_label.text = "Latencia: %d ms" % _client.last_latency_ms if _client.last_latency_ms >= 0 else "Latencia: —"
		TcpClientScript.State.CONNECTING:
			host_edit.editable = false
			port_edit.editable = false
			connect_button.disabled = false
			connect_button.text = "Desconectar"
			message_edit.editable = false
			send_button.disabled = true
			status_label.text = "● Conectando..."
			status_label.add_theme_color_override("font_color", COLOR_CONNECTING)
			latency_label.text = "Latencia: —"
		_:
			host_edit.editable = true
			port_edit.editable = true
			connect_button.disabled = false
			connect_button.text = "Conectar"
			message_edit.editable = false
			send_button.disabled = true
			status_label.text = "● Desconectado"
			status_label.add_theme_color_override("font_color", COLOR_DISCONNECTED)
			latency_label.text = "Latencia: —"


func _on_connect_pressed() -> void:
	if _client.state != TcpClientScript.State.DISCONNECTED:
		_client.disconnect_from_server()
		return

	var host := host_edit.text.strip_edges()
	var port_text := port_edit.text.strip_edges()

	if host.is_empty():
		_log("Escribe la dirección del servidor (esp2godot.local o la IP del ESP32).")
		host_edit.grab_focus()
		return
	if not port_text.is_valid_int():
		_log("El puerto debe ser un número entero.")
		port_edit.grab_focus()
		return

	var port := port_text.to_int()
	if port < 1 or port > 65535:
		_log("El puerto debe estar entre 1 y 65535.")
		port_edit.grab_focus()
		return

	_log("Conectando a %s:%d..." % [host, port])
	var err: int = _client.connect_to_server(host, port)
	_refresh_ui()
	if err != OK:
		return


func _on_host_submitted(_text: String) -> void:
	if _client.state == TcpClientScript.State.DISCONNECTED:
		_on_connect_pressed()


func _on_message_submitted(_text: String) -> void:
	_on_send_pressed()


func _on_send_pressed() -> void:
	if _client.state != TcpClientScript.State.CONNECTED:
		return

	var text := message_edit.text.strip_edges()
	if text.is_empty():
		return

	var bytes := text.to_utf8_buffer().size()
	if bytes > MAX_TEXT_BYTES:
		_log("El mensaje ocupa %d bytes UTF-8; el máximo es %d." % [bytes, MAX_TEXT_BYTES])
		return

	var err: int = _client.send_message({"type": "say", "text": text})
	if err == OK:
		message_edit.clear()
		message_edit.grab_focus()


func _on_connected(id: int, max_clients: int) -> void:
	_refresh_ui()
	_log("Conexión TCP establecida como cliente #%d (máximo %d)." % [id, max_clients])


func _on_disconnected(reason: String) -> void:
	_refresh_ui()
	_log(reason)


func _on_error_occurred(message: String) -> void:
	_log("Error: %s" % message)
	_refresh_ui()


func _on_latency_updated(latency_ms: int) -> void:
	latency_label.text = "Latencia: %d ms" % latency_ms


func _on_message_received(message: Dictionary) -> void:
	var message_type := str(message.get("type", ""))

	match message_type:
		"welcome":
			_log("Bienvenido: cliente #%d de %d (protocolo v%s)." % [
				int(message.get("client_id", 0)),
				int(message.get("max_clients", 0)),
				str(message.get("protocol", "?")),
			])
		"join":
			_log("Se unió el cliente #%d." % int(message.get("client_id", 0)))
		"leave":
			_log("Se desconectó el cliente #%d." % int(message.get("client_id", 0)))
		"say":
			var from_id := int(message.get("from", 0))
			var who := "Tú" if from_id == _client.client_id else "Cliente #%d" % from_id
			_log("%s: %s" % [who, str(message.get("text", ""))])
		"pong":
			pass
		"error":
			_log("Error del servidor [%s]: %s" % [
				str(message.get("code", "?")),
				str(message.get("message", "")),
			])
		_:
			_log("Mensaje no reconocido: %s" % JSON.stringify(message))


func _log(text: String) -> void:
	var stamp := Time.get_time_string_from_system()
	log_view.add_text("[%s] %s\n" % [stamp, text])
