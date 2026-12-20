# Carriles de seguimiento: activación y reversión (plan, no ejecutado)

## Antes de activar
1. Revisar y fusionar en orden: #366, #369, #367, #368, #370, #371, #372, #373, #374.
2. Respaldo verificado de la base.
3. Migraciones, en orden: 20270209, 20270211, 20270212, 20270213, 20270214, 20270215. Todas aditivas; con la cuenta apagada no cambia el envío.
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

## Reversión
1. `mode='draining'`: no nacen seguimientos nuevos; la cola sigue vaciándose.
2. Esperar `pending = 0`. Resolver cada `review` en la conversación (aviso «por revisar»).
3. `supabase/release/flow-lanes-index-restore.sql`: **cierra** los seguimientos que convivan con otra ejecución.
4. Cerrar los seguimientos restantes si se va a apagar, y `mode='off'`.
5. Si además se vuelve a la imagen anterior, hacerlo después del paso 2: una imagen sin cola nunca la vacía.
6. Scripts de rollback, en orden inverso: 20270215, 20270214, 20270213, 20270212, `flow-lanes-01-rollback.sql`, 20270211. Los de la cola se niegan mientras quede algo sin atender; antes, exportar esas filas si hay que conservarlas.

Las ejecuciones cerradas no se reactivan.
