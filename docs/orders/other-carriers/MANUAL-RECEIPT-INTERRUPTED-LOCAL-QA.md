# Otras agencias — recuperación segura de envíos interrumpidos

Estado: código en GitHub únicamente. NO ejecutado en QA local. Sin cambios en producción.

## Comportamiento
Cuando el registro de envío de la boleta continúa en `sending` por más de cinco minutos, una acción humana explícita podrá convertirlo a `uncertain`. Esto NO prueba que WhatsApp entregó o rechazó la boleta, NO libera un reenvío y NO cambia estados de pedidos ni pagos. Solo habilita la investigación manual y la resolución existente `confirmed_sent` / `confirmed_not_sent` con evidencia verificable.

El RPC `flag_stale_manual_receipt_for_review` comprueba permisos, cuenta, pedido, estado, umbral temporal y serialización; registra usuario, motivo y fecha en `order_manual_receipt_interruption_events`. API de resolución nueva: `POST /api/orders/logistics/orders/:orderId/manual-carrier-documents/:documentId/flag-interrupted`, default OFF mediante `WACRM_MANUAL_CARRIER_WRITE_ENABLED` + `WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED`.

## Pruebas QA local que DEBEN ejecutarse
1. Flags OFF: HTTP 403, sin SQL ni mensajes.
2. `sending` con antigüedad menor que cinco minutos: rechazo sin cambios.
3. `sending` mayor que cinco minutos: `uncertain` + exactamente un evento auditado.
4. Repetición de la misma acción tras quedar `uncertain`: idempotente, cero eventos extra.
5. Estados `claimed`, `failed`, `sent`: rechazar.
6. Sin rol logístico, sin flag logístico, viewer, comercial, cuenta ajena: rechazo incluso por RPC.
7. Dispatch y documento de otro pedido: rechazo sin filtración de metadatos.
8. Dos operadores simultáneos: una única transición y un único evento.
9. Ninguna acción ejecuta reenvíos, OCR, seguimiento Shalom, cambio de estado, pago o borrado.
10. Verificar resolución posterior `confirmed_sent` únicamente con WAMID comprobado o `confirmed_not_sent` con evidencia y motivo; sin verificación, mantener `uncertain`.
11. Importante: los cinco minutos no aseguran que el proveedor haya terminado la llamada. Antes de marcar una no-entrega, validar la conversación y el proveedor.
12. Preparar casos de fallo SQL, rollback, RLS, cron ausente y ausencia de integraciones externas.
13. Ejecutar migraciones 00000..00011 en PostgreSQL real local antes de declarar PASS.
14. Comparar compatibilidad con rama productiva autorizada y regresión de Shalom.

## Bloqueos conocidos
- Un registro `claimed` abandonado antes de marcar `sending` aún requiere un mecanismo explícito de cancelación segura (sin enviar automáticamente).
- SQL y API no se han compilado ni probado en local.
- Selector visual, filtro visual y pruebas integrales aún pendientes.
- No habilitar flags productivos.
