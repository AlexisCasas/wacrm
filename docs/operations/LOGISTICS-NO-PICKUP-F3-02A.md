# No recogido en Shalom — Fase 3 · F3-02A

Detección de pedidos que siguen sin recoger en la agencia Shalom (incidencia `AUD-10`). Migración `supabase/migrations/20261211000000_shalom_no_pickup_detection.sql`.

**Estado: BLOQUEADA para activar (ver «Bloqueo») y no aplicada en ningún sitio.** El comportamiento SQL solo quedará probado cuando el workflow `Migrations` esté en verde.
**Nada se ejecuta solo** (sin cron, ruta ni llamada desde la aplicación) **y nada se envía** (ni notificaciones ni mensajes).

## 1. Fuentes

| Dato | Fuente | Observación |
|---|---|---|
| Llegada | `apply_shipment_poll`: al pasar a `at_destination` guarda `order_shipments.destination_entered_at` y `destination_entered_source` | `shalom` = `status.destino.fecha`; `observed` = primera vez que WACRM lo vio en destino (nunca anterior a la llegada real) |
| Primera llegada confirmada | **Nueva** `order_shipment_arrivals` | La fila del envío solo guarda el episodio actual y **corregir la guía la borra** |
| Historial previo | `order_shipment_events` (append-only) | Registra el cambio a destino, pero **no la fecha de llegada**. `order_shipment_polls` se purga a los 30 días |
| Retroceso | `regression_ignored` | El estado nunca retrocede por sí solo; la fecha no cambia |
| Corrección de guía | `correct_order_shipment_identifier` | Estado, fecha y episodio actual se reinician; la guía nueva tiene su propio plazo |
| Recogido | `logistic_status` / `tracking_state` = `delivered`; `order_manual_deliveries` | `status.entregado` con fecha pero sin la bandera de entrega **no** se considera entrega (pendiente de confirmar con Shalom) |
| Anulado | `order_cancellations` (además detiene el seguimiento) | |
| Cerrado | `tracking_state = 'stopped'`; `order_finalizations` sin anular | |
| Comercial | `order_confirmations.seller_user_id` (puede faltar en pedidos antiguos: solo `seller_name`) | |
| Logística | miembros con área `logistics` / `supervisor` | |
| Cliente | `order_confirmations.conversation_id` | |

## 2. La alerta existente del día 15 (sin cambios)

Con `D` = fecha en Lima de `destination_entered_at`, en cada tick del cron de Shalom:

| Cuándo | Función | Efecto |
|---|---|---|
| `D+15` | `evaluate_destination_alerts` | una alerta por episodio y notificación interna a Logística y Supervisor |
| `D+15` | `evaluate_pickup_day15` | condición `alerted_15d`; si el mensaje está activado, deja pendiente el mensaje al cliente |
| `D+20` | `evaluate_pickup_abandonment` | condición «En abandono» |

No exige que Shalom haya respondido después del plazo y no mira la entrega con fecha sin bandera.

## 3. Regla D+16

`D` (D+0) es el día en Lima de la **primera** llegada registrada de la guía. El plazo vence a las 00:00 (America/Lima) de `D+16`, completos
`D+1 … D+15`. `D+15` no es elegible. `due_offset_days` solo admite `16` y no tiene valor por defecto: sin fijarlo no se detecta nada.

Ejemplo con llegada el **2 de julio** (cualquier hora en Lima):

| Fecha en Lima | Detector | Alerta existente |
|---|---|---|
| 2 jul (llegada, día 0) | no | — |
| 10 jul | no | — |
| 17 jul (día 15), hasta 23:59:59 | no | **alerta** |
| 18 jul 00:00 (día 16) | vence; falta una respuesta de Shalom de ese día | ya emitida |
| 18 jul, con respuesta correcta «en destino» | **elegible** | |
| 25 jul | sigue elegible; no se duplica | |

Además:

- **Cambios posteriores y reintentos** de seguimiento no mueven `D`.
- **Confirmación:** solo es elegible con una respuesta correcta de Shalom desde las 00:00 del día de vencimiento. Con error, estado desconocido, guía
  no encontrada o entrega ambigua no se afirma nada.
- **Sin fecha de Shalom:** se usa la primera observación, marcada `observed` (solo puede retrasar la detección).
- **Fecha sin hora:** un valor a las 00:00:00 UTC se toma como el día escrito y se marca `date_without_time`. La alerta existente lo lee un día antes.
- **Sin ninguna llegada registrada** para la guía actual: no elegible (`no_reliable_date`).

## Bloqueo: corrección de guía frente a envío nuevo

Una corrección administrativa **no debe** reiniciar el plazo; un envío nuevo sí tiene el suyo. **El esquema no los distingue:** hay una fila
por pedido, `register_order_shipment` rechaza una segunda guía (`already_registered`) y ambos casos pasan por
`correct_order_shipment_identifier`, que solo recibe número, código y versión (sin motivo). La auditoría guarda valores enmascarados y hash.

**Comportamiento actual (no cumple la regla):** cada guía distinta tiene su propio plazo, así que una corrección con llegada previa lo
reinicia. Sin llegada previa no hay diferencia práctica. La alerta existente del día 15 también reinicia.

| Alternativa | Efecto | Coste |
|---|---|---|
| A. No detectar pedidos con llegada registrada bajo otra guía | nunca reinicia ni arrastra por error; esos pedidos quedan para revisión manual | solo el detector |
| B. Pedir el motivo al corregir («mismo envío» / «envío nuevo») | exacto en adelante; las correcciones anteriores quedan sin clasificar | RPC, API y pantalla de Shalom |
| C. Contar siempre desde la primera llegada del pedido | puede detectar un envío nuevo antes de tiempo | no recomendado |

Recomendación: A ahora y B antes de depender de la detección.

## Fecha de llegada: riesgo abierto

La aplicación interpreta `status.destino.fecha` con `Date.parse` y el formato real de Shalom no está documentado. Con `TZ=UTC`:

| Texto | Día en Lima resultante |
|---|---|
| `2026-07-05T10:00:00-05:00` | 5 jul (correcto) |
| `05/07/2026` (si significa 5 de julio) | **6 may**: dos meses antes, elegible de inmediato |
| `2026-07-05 02:00:00` | 4 jul |
| `13/07/2026` | sin fecha: se usa la observación |

El detector confía hoy en cualquier valor interpretable y también en la observación propia (`observed`). Antes de activar: verificar el formato
con respuestas reales; decidir qué es «fecha confiable» (por ejemplo, solo ISO 8601 con zona, leído del texto crudo que ya está en
`last_raw.destino_fecha` al capturar) y si `observed` cuenta.

## 4. Arquitectura

```
apply_shipment_poll → order_shipments ──(trigger AFTER, solo inserta)──► order_shipment_arrivals
llamada explícita: run_shalom_no_pickup_detection(cuenta, límite)
   shalom_no_pickup_evaluate  → un resultado por envío (solo lectura)
   shalom_no_pickup_detections → una fila por (cuenta, pedido, guía)
   logistics_incidents AUD-10  → solo con open_incidents e incidencias activadas
```

- **Interruptores** (`shalom_no_pickup_settings`, todos apagados o vacíos): `enabled`, `due_offset_days`, `detect_from`, `open_incidents`. Además
  `logistics_mvp_enabled` y `shalom_tracking_enabled`.
- **La captura de la llegada no depende del interruptor:** empieza al aplicar la migración (y rellena lo que aún está en el envío). Si se
  condicionara, una corrección borraría la fecha. Es el único efecto sobre un flujo existente: una inserción más al aplicar una respuesta de Shalom.
- **Idempotencia:** candado por cuenta, unicidad `(cuenta, pedido, guía)`, mismo candado de causa que las funciones humanas de incidencias.
- **Resultados:** `eligible`, `not_due`, `awaiting_confirmation`, `tracking_attention`, `delivery_ambiguous`, `no_reliable_date`,
  `not_at_destination`, `picked_up`, `cancelled`, `closed`.
- **Fin de la condición:** se anota `cleared_reason` (`picked_up`, `cancelled`, `closed`, `guide_changed`, `left_destination`). Un estado dudoso no
  cierra nada. La incidencia la resuelve una persona.
- **Incidencias:** una activa `AUD-10` por pedido (se reutiliza la manual o la de otra guía). Resuelta por una persona, el detector no la reabre.
- No se amplió el motor de F3-01B ni se redefinió ninguna función existente.

## 5. Notificaciones (diseño; **nada implementado ni activado**)

| | A. Logística | B. Asesor comercial | C. Cliente |
|---|---|---|---|
| Destinatario | miembros `logistics` / `supervisor` | vendedor del pedido | comprador |
| Identidad | `profiles` de la cuenta | `seller_user_id`, comprobando que siga en la cuenta; sin él, nadie | `conversation_id` del pedido (nunca crear conversación) |
| Condición | **ya existe** en `D+15` | detección abierta | **ya existe** el mensaje de `D+15` |
| Plantilla | notificación interna `shipment_destination_alert` | interna; requiere un tipo nuevo en `notifications` | `order_shipment_settings.customer_message_template_name` (no se verificó si está configurada ni aprobada en producción) |
| Duplicados | `(pedido, episodio, tipo)` en la alerta | propuesta: una por detección | `(pedido, episodio, kind)` en `order_shipment_messages` |
| Evidencia | alerta, evento `alert_created`, fila en `notifications` | fila de notificación enlazada a la detección | ledger con estado, mensaje y `wamid` |
| Cancelación | alerta resuelta al entregar, salir de destino o detener | no emitir si la detección está cerrada | `skipped` si ya no está en destino, cambió el episodio o se detuvo el seguimiento |
| Aprobación | no para A existente; sí para un segundo aviso | **sí** | **sí** para cualquier mensaje nuevo; la plantilla del día 16 está **pendiente** |
| Interruptor | `shalom_tracking_enabled` | por definir (apagado) | `destination_customer_message_enabled` y `SHALOM_CUSTOMER_MESSAGES_ENABLED` |

Recomendación: no crear un segundo aviso para A ni para C. Falta solo B, y decidir si el asesor debe ver la incidencia: `AUD-10` nace en el área
comercial, pero la bandeja de F3-01C solo admite Logística y Supervisor.

## 6. Pruebas

| # | Caso | Dónde |
|---|---|---|
| 1–4 | antes, día 15, día 16 (límite al segundo), después | `supabase/ci/shalom-no-pickup-test.sql` |
| 5–6 | recogido (Shalom y manual), anulado | idem |
| 7–10 | regresión y corrección, sin fecha, varias actualizaciones, dos guías | idem |
| 11 | idempotencia y carreras | idem y `shalom-no-pickup-concurrency.sh` |
| 12 | cuentas, roles, permisos directos | `shalom-no-pickup-test.sql` |
| 13 | alerta existente: mismas filas antes y después; referencia | idem |
| 14 | huella de mensajes, notificaciones y datos de negocio igual en cada corrida; sin llamadores | idem y `no-pickup-contract.test.ts` |

## 7. Decisiones pendientes

1. **Corrección frente a envío nuevo** (A, B o C) y qué es una fecha confiable.
2. **Desde cuándo** examinar llegadas (`detect_from`).
3. ¿Exigir la confirmación de Shalom del día de vencimiento (implementado así)?
4. ¿Qué significa `status.entregado` con fecha sin la bandera? (consulta a Shalom)
5. **Formato real** de `status.destino.fecha`: no está documentado. Una hora local sin zona se leería como UTC y podría adelantar un día; hay que
   verificarlo con respuestas reales antes de activar.
6. El plazo vence a las 00:00, pero la detección espera la respuesta de Shalom de ese día (consulta cada 12 h en destino).
7. ¿Reabrir una incidencia resuelta si la misma guía vuelve a quedar sin recoger?
8. Aviso al asesor y acceso del área comercial a la incidencia.
9. Cuándo se ejecutará el detector (hoy: solo a mano).

## 8. Límites

- Las llegadas borradas por una corrección anterior a la migración no se recuperan.
- Una entrega que llegue mientras corre el detector puede dejar una incidencia abierta; la detección se cierra en la corrida siguiente.
- Reabrir a mano una incidencia de otra guía justo durante una corrida puede dejar dos activas.
- Si fallara la inserción del historial, fallaría la aplicación de esa respuesta de Shalom (misma transacción).
- Una detección que vuelve conserva la versión de guía y la alerta de la primera vez.
- Aplicar la migración toma candados breves sobre `order_shipments`, `order_confirmations` y `accounts`; usar `lock_timeout`.
- Cada corrida evalúa todos los envíos de la cuenta; rendimiento sin medir.
- `p_limit` acota lo que se abre, no lo que se lee.
- Fuera de alcance: cancelaciones, penalidades, devoluciones y reventa.
