# ESP2Godot

Experimento de comunicación **TCP** entre un **ESP32** que actúa como servidor y un cliente **Godot 4.8**. El ESP32 se conecta al router por Wi-Fi (modo STA) y Godot se comunica con él mediante un protocolo propio de frames JSON con longitud prefijada.

```text
PC con Godot 4.8  ──TCP 4242──▶  ESP32 (servidor TCP)  ──Wi-Fi STA──▶  router OMEGA
esp2godot.local
```

Esta primera fase cubre solo la comunicación básica:

- Conexión y desconexión de hasta 4 clientes con IDs asignados por el servidor.
- Mensaje `welcome`, avisos `join`/`leave` y errores de protocolo.
- `ping`/`pong` con latencia visible en Godot y heartbeat automático.
- Broadcast de mensajes `say` entre todos los clientes.
- Interfaz mínima en Godot y prueba de integración headless con dos clientes.

El protocolo está documentado en [`docs/protocolo.md`](docs/protocolo.md).

## Estructura

```text
.
├── docs/protocolo.md
├── firmware/esp32_server/
│   ├── esp32_server.ino
│   ├── secrets.example.h       # plantilla versionada
│   ├── secrets.h               # credenciales locales (ignorado por Git)
│   └── src/ArduinoJson.h       # ArduinoJson 7.4.3 (MIT), incluida en el repo
└── godot/
    ├── project.godot
    ├── scenes/main.tscn
    ├── scripts/tcp_client.gd   # cliente TCP reutilizable
    ├── scripts/main.gd         # interfaz
    └── tests/smoke_test.gd     # prueba de integración headless
```

## Requisitos

- ESP32 clásico con Wi-Fi de **2,4 GHz** (probado con ESP32-D0WD-V3 y 4 MB de flash).
- `arduino-cli` con el core `esp32:esp32` **4.0.0**.
- Godot **4.8**.
- El PC y el ESP32 en la misma red local. Para usar `esp2godot.local` hace falta resolución mDNS (en Linux, Avahi; comprobable con `getent hosts esp2godot.local`).

No hay que instalar ArduinoJson: el encabezado único de ArduinoJson 7.4.3 está incluido en `firmware/esp32_server/src/`.

## 1. Configurar las credenciales Wi-Fi

`secrets.h` está ignorado por Git. Créalo a partir de la plantilla:

```bash
cp firmware/esp32_server/secrets.example.h firmware/esp32_server/secrets.h
```

Edita `secrets.h` y pon el SSID y la contraseña de tu red de 2,4 GHz:

```cpp
#define WIFI_SSID "TU_SSID"
#define WIFI_PASSWORD "TU_CONTRASENA"
```

No publices `secrets.h` ni pegues credenciales reales en el README.

## 2. Compilar y flashear el ESP32

Conecta la placa por USB y comprueba el puerto (en este equipo es `/dev/ttyUSB0`):

```bash
arduino-cli board list
arduino-cli compile --fqbn esp32:esp32:esp32 firmware/esp32_server
arduino-cli upload -p /dev/ttyUSB0 --fqbn esp32:esp32:esp32 firmware/esp32_server
```

Monitor serie (115200 baudios):

```bash
arduino-cli monitor -p /dev/ttyUSB0 -c baudrate=115200
```

Si no aparecen los mensajes de arranque, abre el monitor y pulsa el botón **EN/RST** de la placa. Salida esperada (la IP puede cambiar):

```text
ESP2Godot - servidor TCP
[sistema] Protocolo v1, puerto 4242, hasta 4 clientes
[wifi] Conectando a "OMEGA"...
[wifi] Conectado a "OMEGA"
[wifi] IP: 192.168.0.134  RSSI: -62 dBm
[tcp] Servidor escuchando en 192.168.0.134:4242 y en esp2godot.local:4242
[tcp] Clientes máximos: 4
[mdns] Nombre publicado: esp2godot.local
```

El firmware reintenta la conexión Wi-Fi cada 5 s. Si se pierde el enlace, cierra los clientes TCP, detiene el servidor y lo vuelve a iniciar cuando recupera la conexión.

Comprobar la resolución mDNS desde el PC:

```bash
getent hosts esp2godot.local
```

Debe devolver la IP del ESP32. Si el router o la red bloquean mDNS, usa directamente esa IP en el campo **Host** de Godot.

## 3. Ejecutar Godot

Abre `godot/project.godot` con Godot 4.8 y pulsa **F5**, o desde terminal:

```bash
godot --path godot
```

En la interfaz:

1. Deja **Host** como `esp2godot.local` (o escribe la IP del monitor serie) y **Puerto** `4242`.
2. Pulsa **Conectar**. El registro mostrará la conexión, `welcome`, la latencia del heartbeat y los avisos `join`/`leave`.
3. Escribe un mensaje y pulsa **Enviar** (o Intro). El servidor lo difunde a todos los clientes, incluido el emisor.
4. Para probar dos clientes, abre una segunda instancia en otra terminal:

   ```bash
   godot --path godot
   ```

   Conecta ambas ventanas y envía mensajes desde cualquiera de ellas. Al cerrar una, la otra recibe `leave`.

## 4. Prueba automática headless

Con el ESP32 conectado y el PC en la misma red:

```bash
godot --headless --path godot --script res://tests/smoke_test.gd -- \
  --host esp2godot.local --port 4242
```

La prueba crea dos clientes lógicos y verifica:

- `welcome` con IDs distintos y `max_clients = 4`.
- `join` del segundo cliente en el primero.
- `ping`/`pong` con medición de latencia.
- Broadcast `say` desde A hacia A y B.
- `leave` de B en A tras desconectar B.

Salida esperada (resumida):

```text
[smoke] Servidor esp2godot.local:4242
[smoke] A conectado con client_id=1
[smoke] B conectado con client_id=2
[smoke] OK    - A recibió 'join' de B.
[smoke] OK    - A recibió 'pong' con el mismo seq y su client_id.
[smoke] OK    - B recibió el mensaje de A por broadcast.
[smoke] OK    - A recibió 'leave' de B.
[smoke] RESULTADO: OK
```

Sale con código `0` si todo pasa y `1` si falla algún check. Si mDNS no funciona, usa `--host 192.168.0.134` (la IP que muestre el ESP32).

## Notas de implementación

- **Godot:** se usa `StreamPeerTCP` en lugar de la API de alto nivel `MultiplayerAPI`/`@rpc`, porque esta última no funciona sobre TCP crudo. `TcpClient` acumula bytes, extrae frames completos (o varios de una lectura), mide latencia, hace heartbeat y valida tamaños/JSON. `TCP_NODELAY` está activado en ambos extremos.
- **ESP32:** bucle no bloqueante con `NetworkServer::accept()`, buffers estáticos por cliente, `ArduinoJson` para parsear y serializar, IDs reutilizables y cierre limpio ante errores de protocolo o inactividad.
- **Límites:** 4 clientes, 512 bytes por frame y 200 bytes de texto UTF-8.

## Limitaciones

- Es un experimento para red local de confianza: no hay autenticación, cifrado a nivel de aplicación ni control de tasa.
- No expongas el puerto `4242` a Internet.
- El router debe permitir tráfico entre dispositivos (sin aislamiento de clientes Wi-Fi). Si hay aislamiento, habría que usar un punto de acceso propio del ESP32 o una conexión por cable.

## Solución de problemas

- **No conecta por `esp2godot.local`:** ejecuta `getent hosts esp2godot.local`; si no resuelve, usa la IP del monitor serie.
- **La IP cambia:** es DHCP; mira la IP actual en el monitor serie o usa mDNS.
- **`No se pudo conectar`:** confirma que el PC está en la misma red que el ESP32, que el firmware muestra `Servidor escuchando` y que el puerto `4242` no está bloqueado.
- **Wi-Fi no conecta:** revisa `secrets.h`, que el SSID sea de 2,4 GHz y que la contraseña sea correcta; el monitor serie reintenta cada 5 s.
- **El mensaje no aparece:** comprueba que el texto no supere 200 bytes UTF-8; el registro de Godot muestra el error del servidor si lo hay.
