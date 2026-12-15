# Protocolo ESP2Godot v1

Protocolo propio y mínimo sobre **TCP** entre Godot 4.8 (cliente) y el ESP32 (servidor).

- Servidor: `esp2godot.local` (mDNS) o la IP DHCP que muestre el monitor serie.
- Puerto TCP: `4242`.
- Clientes simultáneos: `4`.
- Codificación del payload: JSON UTF-8, siempre un objeto.

## Frame

TCP es un flujo de bytes sin fronteras de mensaje, así que cada mensaje va precedido por su longitud:

```text
+----------------------------+-------------------------------+
| longitud: uint32 big-endian| payload: JSON UTF-8 (N bytes) |
+----------------------------+-------------------------------+
            4 bytes                     N bytes
```

- `N` debe estar entre `1` y `512` bytes.
- El payload es un objeto JSON; se recomienda compacto para ahorrar bytes.
- Un receptor debe aceptar frames partidos entre varias lecturas TCP y varios frames en una misma lectura.
- Ambos extremos activan `TCP_NODELAY`.

## Ciclo de vida de una conexión

1. El cliente abre TCP contra el servidor.
2. El servidor asigna el **menor ID libre** entre `1` y `4` y envía `welcome`.
3. El servidor envía `join` a los clientes que ya estaban conectados (no al nuevo).
4. Cuando un cliente se desconecta (cierre limpio, error de escritura o timeout), el servidor envía `leave` al resto.
5. Los IDs se reutilizan cuando quedan libres.

## Mensajes del cliente al servidor

| `type` | Campos | Descripción |
|---|---|---|
| `ping` | `seq`: entero sin signo | Solicita un `pong` con el mismo `seq`. |
| `say` | `text`: cadena, 1–200 bytes UTF-8 | El servidor lo reenvía a todos los clientes como broadcast. |

Ejemplos:

```json
{"type":"ping","seq":1}
{"type":"say","text":"hola"}
```

El cliente envía además un `ping` automático cada 5 s. Cualquier frame válido recibido del cliente actualiza su marca de actividad.

## Mensajes del servidor al cliente

| `type` | Campos | Descripción |
|---|---|---|
| `welcome` | `client_id`, `max_clients`, `protocol` | Primer mensaje tras aceptar la conexión. `protocol` es `1`. |
| `join` | `client_id` | Otro cliente se ha conectado. |
| `leave` | `client_id` | Un cliente se ha desconectado. |
| `pong` | `seq`, `client_id`, `uptime_ms` | Respuesta a `ping`; `uptime_ms` es el tiempo encendido del ESP32. |
| `say` | `from`, `text` | Mensaje difundido; `from` es el ID del cliente que lo envió. |
| `error` | `code`, `message` | Error de protocolo o de aplicación. |

Ejemplos:

```json
{"type":"welcome","client_id":1,"max_clients":4,"protocol":1}
{"type":"join","client_id":2}
{"type":"pong","seq":1,"client_id":1,"uptime_ms":12345}
{"type":"say","from":2,"text":"hola"}
{"type":"leave","client_id":2}
{"type":"error","code":"unknown_type","message":"Tipo de mensaje desconocido"}
```

El broadcast `say` se envía también al cliente que originó el mensaje.

## Errores

| `code` | Causa | ¿Cierra la conexión? |
|---|---|---|
| `bad_frame` | Longitud `0` o mayor que `512`. | Sí, después de enviar el error. |
| `bad_json` | JSON inválido o payload que no es un objeto. | Sí, después de enviar el error. |
| `invalid_message` | Falta `type`, `seq` o `text`, o tienen un tipo/valor inválido (texto vacío). | No. |
| `unknown_type` | `type` desconocido. | No. |
| `text_too_long` | `text` supera 200 bytes UTF-8. | No. |
| `server_full` | Llegó una quinta conexión. | Sí; se rechaza al nuevo cliente. |
| `timeout` | El cliente llevaba más de 20 s sin enviar ningún frame válido. | Sí, después de enviar el error. |

## Heartbeat y timeouts

- **Cliente:** envía `ping` cada 5 s tras recibir `welcome`. Si un `ping` registrado no recibe su `pong` en 15 s, se desconecta con un error de heartbeat.
- **Servidor:** cierra un cliente si pasan más de 20 s desde su último frame válido.
- Un `ping` manual del cliente usa el mismo mecanismo y permite medir la latencia.

## Ejemplo de intercambio

```text
A conecta
  ESP32 -> A  welcome {client_id:1, max_clients:4, protocol:1}

B conecta
  ESP32 -> B  welcome {client_id:2, max_clients:4, protocol:1}
  ESP32 -> A  join {client_id:2}

A envía ping
  A -> ESP32  ping {seq:1}
  ESP32 -> A  pong {seq:1, client_id:1, uptime_ms:...}

B envía un mensaje
  B -> ESP32  say {text:"hola"}
  ESP32 -> A  say {from:2, text:"hola"}
  ESP32 -> B  say {from:2, text:"hola"}

B se desconecta
  ESP32 -> A  leave {client_id:2}
```

## Alcance y seguridad

- Diseñado para una red local de confianza. **No hay autenticación, cifrado de aplicación ni limitación de tasa**; la única protección de enlace es la WPA2 del router.
- No exponer el puerto `4242` a Internet.
- El límite de 512 bytes por frame y 200 bytes de texto evita consumos accidentales de memoria, pero no sustituye a una validación de seguridad completa.
- TCP garantiza entrega y orden, pero un mensaje bloqueado puede retrasar a los siguientes (head-of-line blocking). Para estado de juego de baja latencia en el futuro habría que considerar binario compacto o UDP, o mantener TCP si el tipo de juego lo admite.
