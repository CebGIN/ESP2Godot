/*
 * ESP2Godot - servidor TCP para ESP32 (Arduino core 4.x)
 *
 * El ESP32 se conecta al router por Wi-Fi (modo STA), publica el nombre
 * mDNS "esp2godot.local" y escucha conexiones TCP en el puerto 4242.
 *
 * Protocolo: frame = [longitud uint32 big-endian][payload JSON UTF-8]
 * El payload mide entre 1 y MAX_PAYLOAD bytes. Ver docs/protocolo.md.
 */

#include <Arduino.h>
#include <WiFi.h>
#include <NetworkServer.h>
#include <ESPmDNS.h>

#include "src/ArduinoJson.h"

#if __has_include("secrets.h")
#include "secrets.h"
#else
#error "Falta firmware/esp32_server/secrets.h. Copia secrets.example.h y rellena tus credenciales."
#endif

#ifndef WIFI_SSID
#error "WIFI_SSID no está definido en secrets.h"
#endif
#ifndef WIFI_PASSWORD
#error "WIFI_PASSWORD no está definido en secrets.h"
#endif

namespace {

constexpr char HOSTNAME[] = "esp2godot";
constexpr char MDNS_HOST[] = "esp2godot";
constexpr uint16_t TCP_PORT = 4242;
constexpr size_t MAX_CLIENTS = 4;
constexpr size_t MAX_PAYLOAD = 512;
constexpr size_t MAX_TEXT_BYTES = 200;
constexpr size_t HEADER_SIZE = 4;
constexpr uint32_t WIFI_RETRY_MS = 5000;
constexpr uint32_t HEARTBEAT_TIMEOUT_MS = 20000;
constexpr int PROTOCOL_VERSION = 1;

struct ClientSlot {
  NetworkClient client;
  bool active = false;
  uint8_t id = 0;
  uint8_t rx[HEADER_SIZE + MAX_PAYLOAD + 1];
  size_t rxLen = 0;
  uint32_t lastRxMs = 0;
};

NetworkServer server(TCP_PORT, static_cast<uint8_t>(MAX_CLIENTS));
ClientSlot slots[MAX_CLIENTS];

bool serverStarted = false;
bool mdnsStarted = false;
uint32_t lastWifiAttemptMs = 0;

void disconnectSlot(size_t index, const char *reason);
void broadcastDocument(JsonDocument &doc, int exceptSlot = -1);

void fillError(JsonDocument &doc, const char *code, const char *message) {
  JsonObject obj = doc.to<JsonObject>();
  obj["type"] = "error";
  obj["code"] = code;
  obj["message"] = message;
}

bool encodeFrame(JsonDocument &doc, uint8_t *frame, size_t &frameLen) {
  size_t len = serializeJson(doc, reinterpret_cast<char *>(frame + HEADER_SIZE), MAX_PAYLOAD + 1);
  if (len == 0 || len > MAX_PAYLOAD) {
    return false;
  }

  frame[0] = static_cast<uint8_t>((len >> 24) & 0xFF);
  frame[1] = static_cast<uint8_t>((len >> 16) & 0xFF);
  frame[2] = static_cast<uint8_t>((len >> 8) & 0xFF);
  frame[3] = static_cast<uint8_t>(len & 0xFF);
  frameLen = HEADER_SIZE + len;
  return true;
}

bool sendRaw(NetworkClient &client, const uint8_t *frame, size_t frameLen) {
  if (!client.connected()) {
    return false;
  }
  size_t written = client.write(frame, frameLen);
  return written == frameLen;
}

bool sendDocument(NetworkClient &client, JsonDocument &doc) {
  uint8_t frame[HEADER_SIZE + MAX_PAYLOAD];
  size_t frameLen = 0;
  if (!encodeFrame(doc, frame, frameLen)) {
    Serial.println("[tx] ERROR: el documento JSON supera el tamaño máximo");
    return false;
  }
  return sendRaw(client, frame, frameLen);
}

void sendErrorToClient(NetworkClient &client, const char *code, const char *message) {
  JsonDocument doc;
  fillError(doc, code, message);
  sendDocument(client, doc);
}

void rejectClient(NetworkClient &client, const char *code, const char *message) {
  sendErrorToClient(client, code, message);
  client.stop();
}

void closeAllClients(const char *reason) {
  for (size_t i = 0; i < MAX_CLIENTS; ++i) {
    if (!slots[i].active) {
      continue;
    }
    Serial.printf("[tcp] Cerrando cliente %u (%s)\n", slots[i].id, reason);
    slots[i].client.stop();
    slots[i].active = false;
    slots[i].id = 0;
    slots[i].rxLen = 0;
  }
}

void disconnectSlot(size_t index, const char *reason) {
  if (index >= MAX_CLIENTS || !slots[index].active) {
    return;
  }

  uint8_t id = slots[index].id;
  Serial.printf("[tcp] Cliente %u desconectado (%s)\n", id, reason);
  slots[index].client.stop();
  slots[index].active = false;
  slots[index].id = 0;
  slots[index].rxLen = 0;

  JsonDocument leaveDoc;
  JsonObject leave = leaveDoc.to<JsonObject>();
  leave["type"] = "leave";
  leave["client_id"] = id;
  broadcastDocument(leaveDoc);
}

void broadcastDocument(JsonDocument &doc, int exceptSlot) {
  uint8_t frame[HEADER_SIZE + MAX_PAYLOAD];
  size_t frameLen = 0;
  if (!encodeFrame(doc, frame, frameLen)) {
    Serial.println("[tx] ERROR: no se pudo codificar el frame de broadcast");
    return;
  }

  for (size_t i = 0; i < MAX_CLIENTS; ++i) {
    if (!slots[i].active || static_cast<int>(i) == exceptSlot) {
      continue;
    }
    if (!sendRaw(slots[i].client, frame, frameLen)) {
      disconnectSlot(i, "error de escritura");
    }
  }
}

void sendError(size_t index, const char *code, const char *message) {
  if (!slots[index].active) {
    return;
  }
  JsonDocument doc;
  fillError(doc, code, message);
  if (!sendDocument(slots[index].client, doc)) {
    disconnectSlot(index, "error de escritura");
  }
}

void sendErrorAndDisconnect(size_t index, const char *code, const char *message, const char *reason) {
  if (!slots[index].active) {
    return;
  }
  JsonDocument doc;
  fillError(doc, code, message);
  sendDocument(slots[index].client, doc);
  disconnectSlot(index, reason);
}

int findFreeSlot() {
  for (size_t i = 0; i < MAX_CLIENTS; ++i) {
    if (!slots[i].active) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

uint8_t lowestFreeId() {
  bool used[MAX_CLIENTS + 1] = {false};
  for (size_t i = 0; i < MAX_CLIENTS; ++i) {
    if (slots[i].active && slots[i].id >= 1 && slots[i].id <= MAX_CLIENTS) {
      used[slots[i].id] = true;
    }
  }
  for (size_t id = 1; id <= MAX_CLIENTS; ++id) {
    if (!used[id]) {
      return static_cast<uint8_t>(id);
    }
  }
  return 0;
}

void handleMessage(size_t index, JsonDocument &doc) {
  JsonObjectConst obj = doc.as<JsonObjectConst>();
  if (!obj["type"].is<const char *>()) {
    sendError(index, "invalid_message", "Falta el campo 'type' o no es una cadena");
    return;
  }

  const char *type = obj["type"].as<const char *>();
  uint8_t clientId = slots[index].id;

  if (strcmp(type, "ping") == 0) {
    if (!obj["seq"].is<uint32_t>()) {
      sendError(index, "invalid_message", "El campo 'seq' debe ser un entero positivo");
      return;
    }

    JsonDocument reply;
    JsonObject out = reply.to<JsonObject>();
    out["type"] = "pong";
    out["seq"] = obj["seq"].as<uint32_t>();
    out["client_id"] = clientId;
    out["uptime_ms"] = millis();
    if (!sendDocument(slots[index].client, reply)) {
      disconnectSlot(index, "error de escritura");
    }
    return;
  }

  if (strcmp(type, "say") == 0) {
    if (!obj["text"].is<const char *>()) {
      sendError(index, "invalid_message", "El campo 'text' debe ser una cadena");
      return;
    }
    const char *text = obj["text"].as<const char *>();
    size_t textLen = strlen(text);
    if (textLen == 0) {
      sendError(index, "invalid_message", "El campo 'text' no puede estar vacío");
      return;
    }
    if (textLen > MAX_TEXT_BYTES) {
      sendError(index, "text_too_long", "El texto supera los 200 bytes UTF-8");
      return;
    }

    Serial.printf("[tcp] say de cliente %u (%u bytes)\n", clientId, static_cast<unsigned>(textLen));
    JsonDocument broadcastDoc;
    JsonObject out = broadcastDoc.to<JsonObject>();
    out["type"] = "say";
    out["from"] = clientId;
    out["text"] = text;
    broadcastDocument(broadcastDoc);
    return;
  }

  sendError(index, "unknown_type", "Tipo de mensaje desconocido");
}

void processBuffer(size_t index) {
  while (slots[index].active && slots[index].rxLen >= HEADER_SIZE) {
    ClientSlot &slot = slots[index];
    uint32_t payloadLen = (static_cast<uint32_t>(slot.rx[0]) << 24) |
                          (static_cast<uint32_t>(slot.rx[1]) << 16) |
                          (static_cast<uint32_t>(slot.rx[2]) << 8) |
                          static_cast<uint32_t>(slot.rx[3]);

    if (payloadLen == 0 || payloadLen > MAX_PAYLOAD) {
      sendErrorAndDisconnect(index, "bad_frame", "Longitud de frame inválida", "bad_frame");
      return;
    }
    if (slot.rxLen < HEADER_SIZE + payloadLen) {
      return;  // El frame aún está incompleto.
    }

    slot.rx[HEADER_SIZE + payloadLen] = '\0';
    JsonDocument doc;
    DeserializationError err = deserializeJson(
        doc, reinterpret_cast<const char *>(slot.rx + HEADER_SIZE), payloadLen);
    if (err) {
      Serial.printf("[tcp] JSON inválido del cliente %u: %s\n", slot.id, err.c_str());
      sendErrorAndDisconnect(index, "bad_json", "Payload JSON inválido", "bad_json");
      return;
    }
    if (!doc.is<JsonObject>()) {
      sendErrorAndDisconnect(index, "bad_json", "El payload debe ser un objeto JSON", "bad_json");
      return;
    }

    handleMessage(index, doc);

    // handleMessage pudo haber desconectado al cliente (fallo de escritura).
    if (!slots[index].active) {
      return;
    }

    ClientSlot &sameSlot = slots[index];
    size_t frameLen = HEADER_SIZE + payloadLen;
    size_t remaining = sameSlot.rxLen - frameLen;
    if (remaining > 0) {
      memmove(sameSlot.rx, sameSlot.rx + frameLen, remaining);
    }
    sameSlot.rxLen = remaining;
    sameSlot.lastRxMs = millis();
  }
}

void readClient(size_t index) {
  ClientSlot &slot = slots[index];
  int available = slot.client.available();
  if (available <= 0) {
    return;
  }

  size_t space = sizeof(slot.rx) - slot.rxLen;
  if (space == 0) {
    sendErrorAndDisconnect(index, "bad_frame", "Frame demasiado grande", "rx_overflow");
    return;
  }

  size_t toRead = static_cast<size_t>(available);
  if (toRead > space) {
    toRead = space;
  }

  int readBytes = slot.client.read(slot.rx + slot.rxLen, toRead);
  if (readBytes > 0) {
    slot.rxLen += static_cast<size_t>(readBytes);
    processBuffer(index);
  }
}

void serviceClient(size_t index) {
  if (!slots[index].active) {
    return;
  }

  while (slots[index].active && slots[index].client.available() > 0) {
    readClient(index);
  }
  if (!slots[index].active) {
    return;
  }

  if (!slots[index].client.connected()) {
    disconnectSlot(index, "conexión cerrada por el cliente");
    return;
  }

  if (millis() - slots[index].lastRxMs > HEARTBEAT_TIMEOUT_MS) {
    Serial.printf("[tcp] Timeout de heartbeat para cliente %u\n", slots[index].id);
    sendError(index, "timeout", "Sin actividad durante 20 s");
    disconnectSlot(index, "timeout de heartbeat");
  }
}

void acceptNewClients() {
  while (true) {
    NetworkClient incoming = server.accept();
    if (!incoming) {
      break;
    }

    int freeIndex = findFreeSlot();
    if (freeIndex < 0) {
      Serial.println("[tcp] Conexión rechazada: servidor lleno");
      rejectClient(incoming, "server_full", "El servidor ya tiene 4 clientes");
      continue;
    }

    uint8_t id = lowestFreeId();
    if (id == 0) {
      rejectClient(incoming, "server_full", "No hay identificadores libres");
      continue;
    }

    ClientSlot &slot = slots[freeIndex];
    slot.client = incoming;
    slot.active = true;
    slot.id = id;
    slot.rxLen = 0;
    slot.lastRxMs = millis();
    slot.client.setNoDelay(true);
    slot.client.setTimeout(1);

    IPAddress remoteIp = slot.client.remoteIP();
    Serial.printf("[tcp] Cliente %u conectado desde %s\n", id, remoteIp.toString().c_str());

    JsonDocument welcome;
    JsonObject w = welcome.to<JsonObject>();
    w["type"] = "welcome";
    w["client_id"] = id;
    w["max_clients"] = static_cast<int>(MAX_CLIENTS);
    w["protocol"] = PROTOCOL_VERSION;
    if (!sendDocument(slot.client, welcome)) {
      disconnectSlot(static_cast<size_t>(freeIndex), "error de escritura en welcome");
      continue;
    }

    JsonDocument joinDoc;
    JsonObject join = joinDoc.to<JsonObject>();
    join["type"] = "join";
    join["client_id"] = id;
    broadcastDocument(joinDoc, freeIndex);
  }
}

void startServer() {
  server.setNoDelay(true);
  server.begin();
  serverStarted = true;

  IPAddress ip = WiFi.localIP();
  Serial.println();
  Serial.println("==================================================");
  Serial.printf("[wifi] Conectado a \"%s\"\n", WIFI_SSID);
  Serial.printf("[wifi] IP: %s  RSSI: %d dBm\n", ip.toString().c_str(), WiFi.RSSI());
  Serial.printf("[tcp] Servidor escuchando en %s:%u y en %s.local:%u\n",
                ip.toString().c_str(), TCP_PORT, MDNS_HOST, TCP_PORT);
  Serial.printf("[tcp] Clientes máximos: %u\n", static_cast<unsigned>(MAX_CLIENTS));

  if (MDNS.begin(MDNS_HOST)) {
    MDNS.addService("esp2godot", "tcp", TCP_PORT);
    mdnsStarted = true;
    Serial.printf("[mdns] Nombre publicado: %s.local\n", MDNS_HOST);
  } else {
    mdnsStarted = false;
    Serial.println("[mdns] ERROR: no se pudo iniciar mDNS; usa la IP de arriba");
  }
  Serial.println("==================================================");
  Serial.println();
}

void stopServer(const char *reason) {
  closeAllClients(reason);
  if (serverStarted) {
    server.end();
    serverStarted = false;
  }
  if (mdnsStarted) {
    MDNS.end();
    mdnsStarted = false;
  }
  Serial.println("[tcp] Servidor detenido hasta recuperar Wi-Fi");
}

void maintainWifi() {
  if (WiFi.status() == WL_CONNECTED) {
    if (!serverStarted) {
      startServer();
    }
    return;
  }

  if (serverStarted || mdnsStarted) {
    stopServer("pérdida de Wi-Fi");
  }

  uint32_t now = millis();
  if (now - lastWifiAttemptMs >= WIFI_RETRY_MS) {
    lastWifiAttemptMs = now;
    Serial.printf("[wifi] Conectando a \"%s\"...\n", WIFI_SSID);
    WiFi.disconnect();
    WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  }
}

}  // namespace

void setup() {
  Serial.begin(115200);
  delay(300);

  Serial.println();
  Serial.println("ESP2Godot - servidor TCP");
  Serial.printf("[sistema] Protocolo v%d, puerto %u, hasta %u clientes\n",
                PROTOCOL_VERSION, TCP_PORT, static_cast<unsigned>(MAX_CLIENTS));

  WiFi.mode(WIFI_STA);
  WiFi.setHostname(HOSTNAME);
  WiFi.setSleep(false);
  WiFi.setAutoReconnect(false);

  Serial.printf("[wifi] Conectando a \"%s\"...\n", WIFI_SSID);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  lastWifiAttemptMs = millis();
}

void loop() {
  maintainWifi();
  if (!serverStarted) {
    delay(20);
    return;
  }

  acceptNewClients();
  for (size_t i = 0; i < MAX_CLIENTS; ++i) {
    serviceClient(i);
  }
  delay(1);
}
