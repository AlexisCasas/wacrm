# Mensajes programados desde un pedido o un chat (ORDER-SCHEDULED-MSG-01, CHAT-SCHEDULED-MSG-01)

Texto o audio que se envía a una hora elegida (hora de Lima). Apagado por defecto en todas las cuentas.

## Desde un chat sin pedido
Pestaña **Comercial** del chat → Mensajes programados. Lista todo lo pendiente del chat, incluido lo creado desde sus pedidos. Mismo interruptor por cuenta.
Instalar: aplicar `20270224000000_chat_scheduled_messages.sql` antes de la imagen. Rollback: `supabase/release/chat-scheduled-messages-rollback.sql` (borra los creados desde un chat); con la imagen anterior, lo programado desde un chat se sigue enviando pero no se ve ni se puede cancelar en pantalla.

## Reglas
- Programa, ve, edita y cancela quien tenga hoy acceso al chat del pedido.
- Pago, confirmación o respuesta del cliente **no** cancelan nada.
- Justo antes de enviar se comprueba la ventana de 24 h (margen de 5 min). Cerrada: `No enviado`, sin plantilla y sin reintento.
- Reintento solo ante límite de velocidad de Meta (80007, 130429, 131056, 133016) o fallo antes de llamar a Meta: máximo 3 intentos (2 y 5 min), nunca más de 15 min después de la hora.
- Resultado desconocido (red, 5xx, códigos 1/2/131000, envío sin guardar, proceso interrumpido): `Por confirmar`, no se reenvía.
- El envío no marca el chat como leído ni pausa flujos.
- Audio: privado mientras está pendiente; al enviar se copia a `chat-media` (público, como el resto del historial). El original se borra: 1 día si se envió, 7 si se canceló o no se envió, 30 si quedó por confirmar; de inmediato al borrar el contacto.

## Ejecución
El cron por minuto existente (`/api/flows/waits/cron`). Sin cambios en el servidor.

## Instalar (requiere autorización)
1. Aplicar `supabase/migrations/20270223000000_order_scheduled_messages.sql` (`psql -1`) **antes** de la imagen.
2. Desplegar la imagen.
3. Activar una cuenta: `INSERT INTO order_scheduled_message_settings (account_id, enabled) VALUES ('<cuenta>', true) ON CONFLICT (account_id) DO UPDATE SET enabled = true, updated_at = now();`

Pausar: `enabled = false` (los que lleguen a su hora más 15 min quedan `No enviado`).
Soporte: `SELECT id, status, reason, attempts, send_at FROM order_scheduled_messages WHERE status <> 'sent';`
Rollback: `supabase/release/order-scheduled-messages-rollback.sql` (borra los programados).
