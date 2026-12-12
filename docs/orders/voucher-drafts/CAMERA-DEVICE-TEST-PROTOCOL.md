# Protocolo de pruebas físicas de la cámara (Inbox) — PENDIENTE

**Estado actual: NINGUNA de estas pruebas se ha ejecutado. No hay evidencia. No se marca PASS ninguna.** Las pruebas automáticas (unitarias con codificador simulado) no sustituyen este protocolo.

## Precondiciones (obligatorias)
- Dispositivos físicos: Android (Chrome), iPhone (Safari) y un escritorio (Chrome/Edge) para el comportamiento de respaldo.
- Entorno **autorizado**: cuenta y conversación de PRUEBA con un número de WhatsApp de prueba propio. **Prohibido** usar conversaciones de clientes reales sin autorización expresa y escrita.
- Versión desplegada o candidata del PR #220 accesible por HTTPS (la cámara del navegador exige contexto seguro).
- Usuario con permiso de envío en Inbox (rol Comercial y rol Logística: repetir con ambos).

## Casos (por dispositivo y por rol)
| # | Paso | Resultado esperado |
|---|---|---|
| C1 | Abrir una conversación de prueba dentro de la ventana de 24 h; pulsar el botón de cámara («Tomar foto») | Se abre la cámara trasera (móvil) o el selector de archivos (escritorio) solo tras el toque |
| C2 | Tomar una foto normal (JPEG) | Aparece la **vista previa**; no se envía nada hasta pulsar enviar |
| C3 | Pulsar enviar | Un único mensaje de imagen; llega al WhatsApp de prueba; se ve nítida y con la orientación correcta |
| C4 | Foto de alta resolución (>5 MB si el dispositivo lo permite) | Se reduce automáticamente a ≤5 MB (JPEG); la vista previa y la entrega son correctas |
| C5 | iPhone: foto en formato HEIC (cámara «Alta eficiencia») | Se convierte a JPEG o se muestra el aviso «No se pudo preparar la foto»; nunca se envía HEIC |
| C6 | Foto en vertical y en horizontal | Orientación correcta (EXIF aplicado) en vista previa y en WhatsApp |
| C7 | Cancelar la vista previa / cerrar la cámara sin foto | No se sube ni se envía nada |
| C8 | Conversación con ventana de 24 h vencida | El botón aparece deshabilitado |
| C9 | Adjuntar imagen desde la **galería** con el menú de adjuntos; adjuntar un documento; enviar un texto | Funcionan igual que antes (regresión) |
| C10 | Denegar el permiso de cámara en el navegador | Mensaje comprensible o ningún efecto; la app no falla |

## Evidencia a adjuntar por caso (sin datos de clientes)
Dispositivo y versión de SO/navegador · captura de la vista previa · captura del mensaje recibido en WhatsApp · tamaño y tipo del archivo recibido · fecha/hora UTC · quién ejecutó · resultado (PASS/FAIL) y observaciones.

## Registro (rellenar solo con evidencia real)
| Dispositivo | Rol | C1 | C2 | C3 | C4 | C5 | C6 | C7 | C8 | C9 | C10 | Ejecutó / fecha |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Android Chrome | Comercial | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | n/a | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | — |
| Android Chrome | Logística | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | n/a | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | — |
| iPhone Safari | Comercial | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | — |
| iPhone Safari | Logística | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | — |
| Escritorio Chrome/Edge | Ambos | PENDIENTE | PENDIENTE | PENDIENTE | n/a | n/a | n/a | PENDIENTE | PENDIENTE | PENDIENTE | PENDIENTE | — |

**Criterio de cierre:** todos los casos aplicables en PASS con evidencia. Un FAIL bloquea la activación de la cámara (o el despliegue, según decida el responsable); el botón no tiene interruptor propio, así que el rollback es el de la imagen.
