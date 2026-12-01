# Notificaciones de no recojo en Shalom — Fase 3 · F3-02B (auditoría y diseño)

Base `6e75e10b` (F3-02A, sin aplicar). **Solo documento: no hay código, migración, envío ni activación.** Lo marcado «confirmado» se leyó en el código;
no se consultó producción, así que no se sabe qué interruptores, plantillas o cron están activos allí.

## 1. Capacidades existentes (confirmado)

Un tick del cron de Shalom (`/api/orders/shalom/cron`, script cada 15 min) ejecuta, **con o sin F3-02A**:

| Momento (`D` = llegada del episodio, Lima) | Qué | Destinatario | Canal | Interruptores |
|---|---|---|---|---|
| al llegar | aviso de llegada | cliente | plantilla WhatsApp | cuenta: `destination_customer_message_enabled` + plantilla de llegada; para enviar, además `SHALOM_CUSTOMER_MESSAGES_ENABLED=true` |
| `D+15` | alerta `destination_15d` | miembros `logistics` y `supervisor` (rol owner/admin/agent) | notificación interna `shipment_destination_alert` | `logistics_mvp_enabled`, `shalom_tracking_enabled` |
| `D+15` | recordatorio | cliente | plantilla WhatsApp | además `destination_customer_message_enabled` y `SHALOM_CUSTOMER_MESSAGES_ENABLED=true` |
| `D+20` | «En abandono» | **nadie** | etiqueta y evento, sin aviso | `logistics_mvp_enabled`, `shalom_tracking_enabled` |

- La alerta se evalúa aunque Shalom no responda. `SHALOM_TRACKING_ENABLED` frena consultas y mensajes, no la alerta.
- El aviso de llegada y el recordatorio comparten un solo interruptor de cuenta.
- **El asesor comercial no recibe ningún aviso hoy.**

**Plantillas.** Nombre, idioma y variables son configuración de la cuenta (`order_shipment_settings`, sin pantalla). La documentación prevé
`recordatorio_recojo_pedido` (día 15) y `pedido_llegada_destino[_saldo]`, y a su fecha figuraban como **PENDIENTES en Meta**. No existe
plantilla de `D+16`. El envío exige `APPROVED`.

**Envío y reintentos.** `order_shipment_messages`: una fila por `(pedido, episodio, kind)`; `pending → claimed → sending → sent | failed |
uncertain | skipped`; `SKIP LOCKED`, token y lease. `failed`: hasta 3 intentos automáticos con espera; errores de configuración esperan a una
persona. `uncertain`: nunca se reenvía solo; lo resuelve Logística o Supervisor.

**Evidencia.** Alerta: `order_shipment_alerts` (abierta → atendida → resuelta), evento `alert_created`, filas en `notifications` (`read_at`).
Cliente: fila del ledger con `wamid` y mensaje en la conversación; los estados posteriores de Meta actualizan `messages`, **no el ledger** (un
`sent` puede haber fallado después).

**Cuando cambia la condición.**

| Cambio | Alerta | Mensaje al cliente pendiente | Notificación ya creada |
|---|---|---|---|
| Entregado | resuelta | `skipped` al intentar enviar | permanece |
| Anulado | se detiene el seguimiento y se resuelve | `skipped` (`tracking_not_active`) | permanece |
| Guía corregida | resuelta; **la guía nueva genera otra** | `skipped`; **el episodio nuevo genera otro mensaje** | permanece |

La entrega manual no es posible mientras el seguimiento está activo (`shalom_tracking_active`).

**Identidad y permisos del asesor.** `order_confirmations.seller_user_id` (puede ser nulo; editable; pedidos antiguos solo `seller_name`).
Cualquier miembro `agent+` puede leer la fila del pedido por RLS, pero «Pedidos confirmados» y el seguimiento Shalom son de `logistics` /
`supervisor`, y con el pedido confirmado la conversación pasa a etapa `logistics`, que el área `commercial` **no puede abrir** mientras no vuelva a
`commercial` o `shared`.

**Notificaciones internas.** `notifications` admite solo `conversation_assigned` y `shipment_destination_alert`, **no tiene clave única** y la
pantalla navega a la conversación o al pedido si la fila los trae.

**AUD-10 (F3-02A).** Incidencia del área comercial, visible solo para Logística y Supervisor. `shalom_no_pickup_evaluate` es de solo lectura,
no depende del interruptor del detector y excluye fechas no fiables, cambios de guía tras una llegada y entregas dudosas.

## 2. Matriz propuesta (**nada aprobado**)

| | A. Logística | B. Supervisor | C. Comercial | D. Cliente |
|---|---|---|---|---|
| Disparador | alerta `D+15` existente | la misma | pedido `eligible` según `shalom_no_pickup_evaluate` (`D+16`) | recordatorio `D+15` existente |
| Destinatario | área `logistics` | área `supervisor` | `seller_user_id` vigente y miembro de la cuenta | conversación del pedido |
| Canal | interno | interno | interno, **sin enlace** | WhatsApp |
| Contenido | el actual | el actual | «El pedido de {cliente} sigue sin recoger en la agencia Shalom. Coordina con Logística.» Sin teléfono ni DNI | plantilla configurada de la cuenta |
| Momento | sin cambio | sin cambio | primera evaluación elegible | sin cambio |
| Exclusión | la actual | la actual | recogido, anulado, cerrado, guía ambigua, fecha no fiable, entrega dudosa, sin respuesta del día, sin asesor | la actual |
| Idempotencia | `(pedido, episodio, tipo)` | idem | `(cuenta, pedido, guía, destinatario, canal)` | `(pedido, episodio, kind)` |
| Evidencia | alerta + notificación | idem | registro propio + `notification_id` + `read_at` | ledger + `wamid` + estado en `messages` |
| Aprobación | ninguna nueva | ninguna nueva | **sí** | **sí** para cualquier cambio; sin plantilla `D+16` |

A y B: **reutilizar**; un segundo aviso en `D+16` duplicaría. Si Supervisor necesita escalar, el candidato sería `D+20`, hoy sin aviso.

## 3. Riesgos de duplicación y de envío indebido

1. Un aviso `D+16` a Logística o Supervisor repetiría el de `D+15` (y la incidencia `AUD-10` en su bandeja).
2. Un mensaje `D+16` al cliente repetiría el recordatorio `D+15`.
3. `notifications` no deduplica: todo productor nuevo necesita su propio registro único.
4. La alerta y el mensaje usan `(pedido, episodio)`; F3-02A usa `(pedido, guía)`. Mezclar claves duplica o pierde avisos.
5. **Existente:** corregir la guía tras una llegada permite una segunda alerta y un segundo recordatorio al cliente.
6. **Existente:** el recordatorio no mira la entrega con fecha sin bandera ni la fiabilidad de la fecha (`05/07/2026` se lee como 6 de mayo): se
   puede pedir recoger antes de tiempo o un pedido ya recogido.
7. Convivencia con InkaClick: no verificado si envía avisos equivalentes sobre las mismas guías.

## 4. Arquitectura propuesta (para C; sin implementar)

```
llamada explícita (service_role) ──► shalom_no_pickup_evaluate (solo lectura) ──► eligible
   └─ una transacción por pedido: vuelve a comprobar, resuelve el asesor,
      INSERT en shalom_pickup_notices (ON CONFLICT DO NOTHING) + INSERT en notifications
```

- **Interruptor propio por cuenta**, apagado por defecto; sin cron, ruta ni llamada desde la aplicación.
- **Funciona con el detector F3-02A apagado**, pero **requiere su migración aplicada** (historial de llegadas).
- **Registro** `shalom_pickup_notices`: evento, guía (hash), destinatario, canal, `sent | skipped`, motivo (`no_advisor`, `not_member`…),
  `notification_id`. Único por `(cuenta, pedido, evento, guía, destinatario, canal)`. Un cambio de asesor genera aviso al nuevo, una vez.
- **Sin cola para el canal interno:** registro y notificación se escriben juntos, así no hay pendientes que cancelar ni envíos dudosos. Si la
  inserción falla, no queda nada y la siguiente ejecución reintenta. `skipped` por falta de asesor puede pasar a `sent` más tarde.
- Una notificación ya entregada no se borra cuando cambia la condición.
- Un canal externo futuro reutilizaría el patrón de `order_shipment_messages` (claim, lease, `uncertain`).
- Cambios necesarios: migración (dos tablas, función, nuevo tipo en `notifications`), tipo en `src/types` e icono en la pantalla.

## 5. Decisiones pendientes

| # | Decisión | Alternativas | Recomendación |
|---|---|---|---|
| 1 | ¿Hay aviso al asesor comercial? | sí / no | sí, solo interno |
| 2 | ¿Cuándo? | (a) junto a la alerta `D+15`: independiente de F3-02A, hereda fechas y guías ambiguas · (b) elegibilidad `D+16`: estricta · (c) `D+20` | (b) |
| 3 | Sin asesor válido | nadie y queda registrado · avisar al Supervisor | nadie y registrado |
| 4 | Contenido | con nombre del cliente · sin datos del cliente | con nombre, como la alerta actual |
| 5 | Acceso del asesor | sin enlace · acceso de lectura al pedido | sin enlace |
| 6 | Supervisor en `D+20` | nuevo aviso · nada | nada por ahora |
| 7 | Cliente: guías corregidas y fechas dudosas en `D+15` (riesgos 5 y 6) | mantener · aplicar las exclusiones de F3-02A | tratarlo como cambio aparte y prioritario |
| 8 | Quién ejecuta y cuándo | manual · cron (etapa posterior) | manual |

## 6. Escenarios de prueba (preparados, sin implementar para C)

| Escenario | Esperado para C | Cobertura actual de A/B/D |
|---|---|---|
| Un aviso por evento y destinatario | una fila y una notificación | `customer-message.qa`, `shipments-db.qa` |
| Reintentos | repetir no crea nada | idem |
| Recogido antes del envío | nada | `customer-message.qa` (`skipped`) |
| Anulado | nada | regla en `mark_shipment_message_sending`; sin prueba específica identificada |
| Cambio ambiguo de guía | nada | **hoy genera un mensaje nuevo** (`customer-message.qa`) |
| Comercial sin asesor | `skipped: no_advisor`, nadie avisado | no aplica |
| Función apagada | ninguna escritura | `customer-message.qa`, `poller-messaging-gate` |
| Fallo de envío | transacción deshecha; reintento posible | `customer-message.qa` (`failed`, `uncertain`) |
| Aislamiento entre cuentas | un asesor de otra cuenta nunca recibe | `customer-message.qa` (RLS) |
| Sin comunicaciones reales | ninguna fila en `order_shipment_messages` ni `messages` | simulador de Meta |

Las suites `*.qa.test.ts` citadas necesitan un entorno y **están omitidas en la CI actual**.
