# Notificaciones de no recojo en Shalom — Fase 3 · F3-02B

> **Actualización 08/12/2026:** los recordatorios al cliente D+12 y D+16 están implementados y bloqueados (apartado 7). Lo que sigue en los
> apartados 1 a 6 es el estado anterior.

Base `6e75e10b` (F3-02A, sin aplicar). **Implementado solo el aviso interno al asesor comercial** (`20261212000000`, sección 4); no está
aplicado en ningún sitio, no se ejecuta solo y no envía WhatsApp. El SQL solo quedará probado cuando `Migrations` esté en verde. Las
secciones 1 a 3 describen lo que ya existía, leído en el código; no se consultó producción.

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

## 2. Matriz (aprobado e implementado solo C; A, B y D sin cambios)

| | A. Logística | B. Supervisor | C. Comercial | D. Cliente |
|---|---|---|---|---|
| Disparador | alerta `D+15` existente | la misma | pedido `eligible` según `shalom_no_pickup_evaluate` (`D+16`) | recordatorio `D+15` existente |
| Destinatario | área `logistics` | área `supervisor` | `seller_user_id` vigente y miembro de la cuenta | conversación del pedido |
| Canal | interno | interno | interno, **sin enlace** | WhatsApp |
| Contenido | el actual | el actual | «El pedido de {cliente} llegó a la agencia el {fecha} y sigue sin recoger. Coordina con Logística.» | plantilla configurada de la cuenta |
| Momento | sin cambio | sin cambio | primera evaluación elegible | sin cambio |
| Exclusión | la actual | la actual | recogido, anulado, cerrado, guía ambigua, fecha no fiable, entrega dudosa, sin respuesta del día, sin asesor | la actual |
| Idempotencia | `(pedido, episodio, tipo)` | idem | `(cuenta, pedido, guía, destinatario, canal)` | `(pedido, episodio, kind)` |
| Evidencia | alerta + notificación | idem | registro propio + `notification_id` + `read_at` | ledger + `wamid` + estado en `messages` |
| Aprobación | ninguna nueva | ninguna nueva | dada (solo interno) | **sí** para cualquier cambio; sin plantilla `D+16` |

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

## 4. Arquitectura implementada (solo C)

```
select run_shalom_pickup_advisor_notices(cuenta, límite)        -- solo service_role, sin cron ni ruta
  interruptores → candado por cuenta → candidatos `eligible` → candado de envío y fila del pedido → SEGUNDA lectura
  → shalom_pickup_advisor_notices (evidencia, única)  +  notifications (tipo shalom_pickup_advisor)   en la misma transacción
```

- **Interruptores:** `shalom_pickup_advisor_settings.enabled` (apagado) y `notify_from` (sin valor: no se avisa nada, para no volcar el
  histórico), además de `logistics_mvp_enabled` y `shalom_tracking_enabled`. No depende del interruptor del detector F3-02A; sí de su
  migración.
- **Elegibilidad:** exactamente `eligible` de `shalom_no_pickup_evaluate` (fecha Shalom con zona o `AAAA-MM-DD`, desde `D+16`, respuesta
  correcta de ese día, sin guía ambigua, sin recoger, anular ni cerrar, sin entrega dudosa).
- **Destinatario:** `seller_user_id` que sea miembro de la misma cuenta, rol `agent` o superior y **área `commercial`**. Si no, queda
  `skipped` (`no_advisor`, `not_member`, `not_commercial`) y no se avisa a nadie; si luego es válido, se avisa una vez.
- **Contrato reutilizado:** `notifications` (`account_id`, `user_id`, `type`, `title`, `body`, `read_at`), su RLS por destinatario y la
  pantalla existente. Sin `conversation_id`, `contact_id`, `order_id` ni actor (lo exige un `CHECK`): el clic solo marca como leída.
- **Idempotencia:** evento `no_pickup_d16:<pedido>:<hash de guía>`; índice único `(cuenta, evento, destinatario, canal)` para lo enviado
  y `(cuenta, evento, motivo, canal)` para lo omitido. Si falla la escritura, se deshace toda la corrida y se puede repetir.
- **Datos:** nombre del cliente y fecha de llegada. Sin teléfono, DNI, guía ni importes.
- **Permisos:** ninguno nuevo. La evidencia la leen Logística y Supervisor.

## 5. Decisiones y límites

- Un cambio de asesor después del aviso genera uno al nuevo asesor (una vez).
- Un asesor sin área `commercial` no recibe nada: confirmar que los vendedores la tienen asignada.
- La notificación incluye el nombre del cliente y no se borra: seguiría visible para su destinatario aunque deje la cuenta (la lectura de
  `notifications` es solo por usuario) o aunque el pedido se recoja después.
- El área `commercial` no puede abrir el pedido desde el aviso: se coordina con Logística.
- La corrida evalúa todos los envíos de la cuenta dos veces; rendimiento sin medir. Mantiene candados de los pedidos tratados hasta
  terminar (`p_limit`, 100 por defecto).
- Pendiente aparte: el recordatorio `D+15` al cliente se repite con guías corregidas e ignora la fiabilidad de la fecha (riesgos 5 y 6);
  Supervisor en `D+20`; cron.

## 6. Escenarios de prueba

| Escenario | Esperado para C (en `shalom-pickup-advisor-test.sql` o `-concurrency.sh`) | Cobertura existente de A/B/D |
|---|---|---|
| Un aviso por evento y destinatario | una fila y una notificación | `customer-message.qa`, `shipments-db.qa` |
| Reintentos | repetir no crea nada | idem |
| Recogido antes del envío | nada | `customer-message.qa` (`skipped`) |
| Anulado | nada | regla en `mark_shipment_message_sending`; sin prueba específica identificada |
| Cambio ambiguo de guía | nada | **hoy genera un mensaje nuevo** (`customer-message.qa`) |
| Comercial sin asesor | `skipped: no_advisor`, nadie avisado | no aplica |
| Función apagada | ninguna escritura | `customer-message.qa`, `poller-messaging-gate` |
| Fallo de escritura | transacción deshecha; reintento posible | `customer-message.qa` (`failed`, `uncertain`) |
| Aislamiento entre cuentas | un asesor de otra cuenta nunca recibe | `customer-message.qa` (RLS) |
| Sin comunicaciones reales | ninguna fila en `order_shipment_messages` ni `messages` | simulador de Meta |

Las suites `*.qa.test.ts` citadas necesitan un entorno y **están omitidas en la CI actual**.

## 7. Recordatorios al cliente D+12 y D+16 (`20270110000000`) — implementados y bloqueados

Registro propio (`shalom_pickup_notices` + historial). **No usa `order_shipment_messages`**: el envío productivo reclama toda fila pendiente de
esa tabla. No cambia el aviso de llegada, el recordatorio D+15, la alerta D+15, la marca D+20, ni Shalom u Olva.

```
llegada (primera de la guía actual) → evaluar (reutiliza shalom_no_pickup_evaluate) → preparar: bloqueado | preparado
  → reservar (token, plazo, SKIP LOCKED) → última comprobación con el candado del envío → enviar por el núcleo actual de WhatsApp
  → enviado | fallido | dudoso → entregado / leído / fallo posterior desde el estado del mensaje del chat (webhook existente)
```

**Para que salga un envío real hace falta todo esto, y nada está puesto:** `enabled`, `notify_from` y `send_enabled` de la cuenta; decisión
`approved` del aviso con su plantilla; la plantilla sincronizada como `APPROVED`, categoría Utilidad, solo cuerpo y con las variables que
coinciden; `F3_PICKUP_NOTICES_SEND_ENABLED=true`; y programar `/api/orders/pickup-notices/runner` (además `F3_PICKUP_NOTICES_RUNNER_ENABLED=true`).
Ninguna pantalla activa nada de esto.

| Tema | Regla implementada |
|---|---|
| Ventanas | D+12: desde D+12 y antes de D+15. D+16: desde D+16 y antes de D+20 (evaluación de oferta, D-NR-01) |
| Datos al día | Para el cliente se exige una respuesta correcta de Shalom **del mismo día** (Lima) y sin error pendiente |
| Convivencia con D+15 | D+16 queda bloqueado si existe el recordatorio D+15, salvo `coexist_with_d15 = true` (sin decidir) |
| Duplicados | Una fila por cuenta, pedido y aviso, aunque cambie la guía o el destinatario |
| Reintentos | Solo límite de ritmo de Meta o fallo de lectura previo: hasta 3 intentos (5, 15, 60 min). Rechazo de Meta: permanente |
| Envío dudoso | Nunca se reenvía solo; una persona confirma si salió |
| Variables | `customer_name`, `product`, `quantity`, `total`, `destination`, `seller_name`. Sin DNI, saldo ni datos de pago |
| Pantalla | `/logistics-audit/pickup-notices`, Logística y Supervisor: simular, preparar, historial, reintentar, confirmar. Sin botón de envío |

Las ventanas, la exigencia del mismo día y el límite de intentos son **salvaguardas técnicas elegidas al implementar**, no reglas aprobadas.

**Plantillas.** No se ha fijado ningún nombre en el código. La documentación del repositorio prevé `recordatorio_recojo_pedido` (usada por el
recordatorio D+15) y la daba como pendiente en Meta. Su estado actual **no está verificado** (no se consultó producción ni Meta). No hay
plantilla prevista para D+12 ni D+16; reutilizar la del D+15 exige comprobar que su texto sirva para esos días.

**Aviso al asesor.** Sigue como en el apartado 4: existe la función y **nada en la aplicación la ejecuta** (lo exige su prueba de contrato).
La pantalla muestra sus registros. Decidir quién y cuándo la ejecuta queda pendiente.

**Límites.** Una llegada con fecha ilegible que se lea como anterior a `notify_from` no queda registrada para revisión (nunca se envía).
La preparación evalúa todos los envíos de la cuenta; coste sin medir con datos reales. Un estado `delivered`/`read` solo existe si
Meta envía el webhook. La zona horaria de las fechas de Shalom sigue sin confirmación del proveedor.
