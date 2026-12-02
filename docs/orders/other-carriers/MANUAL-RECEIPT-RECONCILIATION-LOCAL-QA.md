# Otras agencias — resolución de envío incierto de boleta — QA local

**Estado:** GitHub solamente; no hay SQL ejecutado, CI ni QA local PASS; la API permanece OFF.

## Cambios
- RPC `resolve_manual_carrier_receipt_send`: recibe solo un dispatch de la cuenta/pedido y estado `uncertain`, exige causa de auditoría y permite `confirmed_sent` (con wamid verificado) o `confirmed_not_sent`.
- Registro append-only de auditoría en `order_manual_carrier_receipt_resolution_events`, con usuario, motivo, resolución y hora.
- API `POST /api/orders/logistics/orders/:orderId/manual-carrier-documents/:documentId/resolve`. El documento se comprueba contra el dispatch usando la sesión/RLS. Flag OFF por defecto: `WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED` y flag global de escritura.
- No llama a WhatsApp; no toca Shalom, pedidos confirmados, pagos, OCR ni vouchers.

## QA local obligatorio
1. Base PostgreSQL local y datos sintéticos; sin integraciones externas ni mensajes reales. Ejecutar migraciones en orden y verificar SQL/roles/RLS.
2. Sin flags -> HTTP 403 y ninguna mutación.
3. Commercial/viewer/usuario de otra cuenta -> denegar. Logística y supervisor de la cuenta -> solo con feature logístico vigente.
4. Envío `uncertain` + prueba real mock de recepción + wamid -> `sent`, auditoría una vez.
5. Envío `uncertain` + prueba de NO envío -> `failed`, auditoría una vez, se puede volver a reclamar manualmente bajo protección de duplicados.
6. Sin motivo, wamid ausente para `confirmed_sent`, motivo con controles -> denegar.
7. Confirmación repetida igual -> idempotente; contradicción posterior -> denegada.
8. Dispatch/documento de otro pedido -> 404/denegado. SQL restringe por cuenta y pedido; API comprueba también documento.
9. Los estados `sent`, `failed`, `claimed`, `sending` no pueden resolverse mediante esta función.
10. Concurrencia: dos resoluciones sobre mismo dispatch solo producen una transición y un evento.
11. La operación NO modifica estado de embalaje, saldos, documento original ni registra pagos.
12. Verificar que el error incierto no causa reenvío automático: intervención humana previa obligatoria.
13. Bloqueo conocido: un proceso interrumpido puede dejar `sending` indefinidamente; desarrollar y probar reconciliación explícita de abandonados antes de habilitar, nunca reintentar a ciegas.
14. Compatibilidad con la base productiva vigente y regresión Shalom: completar antes del GO.

## NO-GO
No activar flags ni conectar a UI/producción antes de QA local, pruebas SQL reales, revisión de seguridad y cierre de `sending` huérfano. No declarar PASS por commits.
