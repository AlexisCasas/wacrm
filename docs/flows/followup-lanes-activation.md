# Carriles de seguimiento: activación y reversión (plan, no ejecutado)

## Antes de activar
1. Revisar y fusionar en orden: #366, #369, #367, #368, #370, #371, #372, #373, #374, #375, #376, #377, #378.
2. Respaldo verificado de la base.
3. Migraciones, en orden: 20270209, 20270211, 20270212, 20270213, 20270214, 20270215, 20270216, 20270217. Todas aditivas; con la cuenta apagada no cambia el envío.
4. Desplegar el código con **todas** las cuentas apagadas. No solapar el contenedor anterior con el nuevo. Observar al menos un día.
5. Cron de esperas activo (cada minuto) y `FLOW_RECOVERY_ACTIVE` con la cuenta incluida: la cola y la continuación tras un fallo dependen de ellos.
6. Decidido (2026-12-20): en la primera activación se acepta la demora de la cola; destino y precio se responden cuando la secuencia termina o pausa (medido en 7 días: producto, mediana 34 s, p90 42 s). No se atiende entre mensajes.
   Decisión abierta: si una palabra clave puede reemplazar un recordatorio de pago en espera.
7. Marcar los flujos de recordatorio de pago (editor del flujo) después de crear la fila de la cuenta con `mode='off'`.

## Activación de una cuenta
1. Fila en `account_flow_followup_settings` con `product_field_id`, `destination_field_id`, `mode='off'`.
2. `supabase/release/flow-lanes-index-drop.sql`.
3. `mode='on'`. Probar primero con contactos propios.

Vigilar: filas `review` en `flow_inbound_queue`, filas `pending` de más de unos minutos, eventos `turn_unconfirmed` / `turn_lost` / `followup_replacement_not_served`.

## Reversión (no cierra, borra ni reactiva nada por sí sola)
1. `mode='draining'`: no nacen seguimientos ni recordatorios, y no empieza ningún flujo para un contacto que ya tiene uno activo (ese mensaje pasa a automatizaciones / IA / vendedor). La cola sigue vaciándose.
2. `supabase/release/flow-lanes-reversal-check.sql` (solo lectura): contactos con más de una ejecución (teléfono enmascarado), seguimientos y recordatorios activos, pendientes y resultados inciertos.
3. Resolver cada caso con una de las alternativas de abajo.
4. `supabase/release/flow-lanes-index-restore.sql`: **se niega** mientras quede una cuenta `on`, un contacto con dos ejecuciones, un mensaje pendiente o un resultado sin revisar.
5. Antes de volver a la imagen anterior o retirar migraciones: `supabase/release/flow-lanes-old-image-check.sql` otra vez (también exige cero seguimientos y recordatorios activos). Entre esta comprobación y el cambio de imagen la cuenta debe seguir sin poder crear: `mode='off'`.
6. Rollbacks en orden inverso: 20270217, 20270216, 20270215, 20270214, 20270213, 20270212, `flow-lanes-01-rollback.sql`, 20270211. Los que perderían datos se niegan; exportar antes.

### Alternativas para cada caso
| Alternativa | Efecto comercial |
|---|---|
| Esperar a que termine (mantener `draining`) | Ninguno sobre el cliente; la reversión se demora. No hay plazo garantizado. |
| Esperar el barrido de inactividad de 24 h ya existente | Las ejecuciones sin actividad se cierran como hoy; no salen sus recordatorios pendientes. |
| El vendedor pulsa «Detener seguimiento» | Ese cliente no recibe más seguimiento del producto. No se reanuda. |
| El vendedor pulsa «Detener recordatorio» | Ese cliente no recibe más recordatorio de pago; cobrar a mano. |
| No revertir el índice | El código puede quedarse con todas las cuentas apagadas; el índice por carril mantiene una sola ejecución por contacto. |

Un resultado incierto se revisa en la conversación y se marca como visto en el Inbox; la fila conserva mensaje, etapa, motivo y quién la vio.

## Mejora futura (no implementada)
Atender destino o precio en las pausas propias de la secuencia del producto, nunca dentro de un audio ni entre un archivo y su texto. Exige reentrada bajo el mismo turno y pruebas propias.

## Recordatorio de pago después de «Confirmar pedido» (FLOW-REMINDER-02, migración 20270218)
Opción por cuenta `account_flow_followup_settings.reminder_after_confirm` (apagada por defecto; exige carriles `on`/`draining` y `order_payments_enabled`). Con la opción apagada todas las funciones responden como antes: la protección que detiene automatizaciones al confirmar se mantiene intacta para el resto de cuentas y flujos.

**Pago completo** = `order_financials.financial_status = 'paid'`, es decir, los pagos **confirmados** (`order_payments.status='confirmed'`) suman al menos el precio del pedido. Un voucher solo registrado, rechazado o anulado no cuenta. Fuente única: `order_payments_recalc`.

**Asociación pedido ↔ recordatorio** (`flow_runs.order_id`): un recordatorio (carril `reminder`) se vincula solo si el contacto tiene **exactamente un** pedido abierto (confirmado, sin cancelar, con saldo y con fila financiera), al crearse o al confirmarse ese pedido. Con varios candidatos queda sin vínculo y la confirmación lo detiene como hoy. Nunca se continúa o detiene un recordatorio por el solo contacto: si el contacto tiene el pedido A (con su recordatorio) y se confirma el B, el recordatorio sigue siendo de A.

| Evento | Efecto |
|---|---|
| Confirmar pedido con saldo | Se detiene el seguimiento y lo demás; sobrevive solo el recordatorio vinculado |
| Pago parcial confirmado | Continúa |
| Voucher solo registrado | Sin efecto |
| Pago completo | Se detiene en la misma transacción (`reminder_paid`); el cerco de envío lo rechaza antes de cualquier envío posterior |
| Anular un pago después de pagado / corregir | No reactiva nada; hace falta iniciar un recordatorio nuevo (decisión de negocio pendiente si se desea otra cosa) |
| Pedido cancelado | Se detiene (`reminder_order_cancelled`) |
| «Detener recordatorio» | Se detiene y guarda quién (`ended_by_user_id`) y cuándo (`ended_at`) |
| Contacto bloqueado | Detiene todo y el guardián de envío rechaza (sin cambios) |

**Carreras:** confirmación, pago y vendedor serializan sobre las filas de `flow_runs`/`order_financials`. El cerco `flow_run_stopped_by_order` se evalúa justo antes de cada envío con el estado vigente. Un envío que ya pasó el cerco y está en vuelo puede completarse: es la única ventana, y el envío siguiente ya se rechaza. El resultado incierto de un envío no se reintenta a ciegas (libro de despacho existente). Si no se puede leer el estado el cerco falla cerrado (el envío falla y se registra), nunca asume saldo.

**Límites:** un solo recordatorio por contacto (carril único); si la cuenta tiene pedidos históricos sin fila financiera no hay recordatorio posible para ellos; un cambio de precio del pedido lo evalúa el cerco en vivo pero no detiene el recorrido hasta el siguiente envío.
