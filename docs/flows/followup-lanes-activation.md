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

## Resultado de las etapas de la cola: automatizaciones e IA (FLOW-QUEUE-RESULT-01)
Contrato real antes: `runAutomationsForTrigger` y `dispatchInboundToAiReply` devolvían `void` y tragaban todo error; la cola marcaba la etapa «hecha» pasara lo que pasara. Ahora devuelven `ok | skipped | failed_safe | uncertain` (`src/lib/flows/stage-result.ts`):

| Resultado | Cuándo | Qué hace la cola |
|---|---|---|
| ok / skipped | terminó o no había nada que hacer (apagado, bloqueado, humano a cargo, pausa) | siguiente etapa |
| failed_safe | falló **antes de cualquier efecto** (lectura de contacto, de automatizaciones o de conversación; reserva de turno rechazada; fallo del modelo) | reintenta en el siguiente pase, contando intentos; tras 5 → «revisión» |
| uncertain | falló **después** de un posible efecto (una automatización lanzó error; hubo traspaso, reserva de respuesta o envío) | «revisión» (`automations_outcome_unknown` / `ai_outcome_unknown`) con mensaje y evidencia; **nunca se repite solo** |

Si en una etapa de automatizaciones un disparador ya corrió (`ok`) y uno posterior falla antes de efectos, se trata como incierto (repetir la etapa repetiría el primero).

**Límites que siguen:** (1) _Resuelto en FLOW-AUTO-OUTCOME-01:_ `executeAutomation` ahora devuelve su resultado: completada o en espera durable = `ok`; sin fila de log (nada ocurrió) = `failed_safe`; cualquier paso fallido = `uncertain` (queda en `automation_logs` y la cola lo retiene en revisión, nunca lo repite). Con varias automatizaciones en una etapa, una fallida hace incierta toda la etapa; una que no arrancó solo se reintenta si ninguna otra corrió. La IA conserva su comportamiento (ver backlog). (2) La ruta directa del webhook (mensaje que no esperó) conserva su conducta y su libro de despacho. (3) Un fallo de lectura de la configuración de IA se trata como «apagado» (`skipped`). (4) El traspaso con UPDATE fallido se clasifica `uncertain` (conservador).

### ManyChat
El puente `/api/integrations/manychat/inbound` responde 201 antes de procesar y descarta repeticiones: **no puede reintentar ni guardar trabajo en la cola**. Con carriles `on` o configuración desconocida no ejecuta flujos ni IA (bloqueo explícito); el mensaje queda visible en el Inbox y **no se garantiza** su procesamiento. Verificación de solo lectura (2026-12-20): `MANYCHAT_FLOWS_ENABLED=false`, `MANYCHAT_AI_AUTOREPLY_ENABLED=false` y la cuenta de ingesta configurada no es la de Keyler. **No pude consultar la base de la aplicación desde este entorno**: antes de activar hay que contar en esa base los mensajes `manychat:%` de Keyler de los últimos 30 días; si existen, bloqueo hasta decisión.

### Destino diferido (ROS-09A)
Las cuentas sin carriles (`mode='off'`) no cambian: el código de carriles solo actúa con `mode` `on`/`draining`. Para cuentas activadas el destino diferido (SQL) espera mientras exista cualquier ejecución activa del contacto, incluido un recordatorio; Keyler no lo usa. No se cambió.

### Audio del recordatorio interrumpido por un error de base
El libro de despacho marca cada paso como iniciado antes del envío: un audio ya aceptado por Meta no se reenvía; un paso que quedó «iniciado» sin rastro se reconcilia y con rastro no se repite (recuperación existente, ver FLOW-TURN). Con el recordatorio en su carril no hay cambios sobre eso; el límite conocido es que el secuenciador se detiene si no puede leer su configuración.

### Backlog (no se hace ahora)
- **IA:** el manejo de errores de `dispatchInboundToAiReply` (clasificación ok/skipped/failed_safe/uncertain de #382, tratamiento de lectura de configuración y del traspaso) no se activa ni amplía: la IA no se usa hoy. Entrada de backlog: «revisar contrato de errores de la IA antes de usarla con carriles».
- **ManyChat:** ya no se usa; se mantiene el bloqueo, sin compatibilidad nueva ni eliminación de código.
