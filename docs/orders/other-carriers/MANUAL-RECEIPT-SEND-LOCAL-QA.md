# WACRM | Otras agencias — envío de boleta al cliente — QA local

**Estado:** implementación en rama GitHub; NO se han aplicado migraciones ni compilado o ejecutado tests locales. NO se han enviado WhatsApp. Producción intocable.

## Código nuevo (aislado de Shalom)
- Migración `20261222000009_manual_carrier_receipt_dispatch.sql`: ledger de envío de comprobantes exclusivamente manuales, claim + mark-sending + finish. No altera `order_documents`, `order_logistics`, `order_shipments` ni pagos.
- `src/lib/orders/manual-carrier-receipt-send.ts`: verifica modo `manual`, documento asociado, permisos conversacionales, URL firmada corta, registra claim, envía foto o PDF usando infraestructura existente, confirma resultado sin cambiar saldos/estado.
- API `POST /api/orders/logistics/orders/:orderId/manual-carrier-documents/:documentId/send`, deshabilitada salvo con `WACRM_MANUAL_CARRIER_WRITE_ENABLED=true` y `WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED=true`.
- Sin UI ni automatización. Los envíos solo pueden ser voluntarios cuando se habilite el control.

## QA LOCAL mínimo
1. Red aislada, PostgreSQL/Storage/Auth ficticios, WhatsApp simulado: verificar que ninguna credencial, teléfono o endpoint real llegue a tests.
2. Shalom sin modalidad o con modalidad explícita: 409, ningún claim ni envío; vouchers, OCR y pagos sin cambios.
3. Manual con boleta del mismo pedido y cuenta: foto JPEG/PNG/WebP enviada como `image`; PDF como `document` con filename.
4. Imagen de otro pedido, id inexistente, cuenta ajena, falta de rol o sin acceso a conversación: denegar sin enviar.
5. Mismo `request_key` y documento: replay del mismo id, sin segunda llamada al transporte.
6. Nueva `request_key` para documento ya enviado: rechazada (no duplicados).
7. Dos operadores concurrentes / doble click: un único claim y una sola salida mock.
8. Error definitivo pre-Meta: `failed`; timeout, red incierta o persistencia fallida: `uncertain` o `sending`; jamás reenvío automático de envío incierto.
9. Falla la confirmación DB después del envío aceptado: preservar estado `sending` y exigir reconciliación manual antes de enviar otra vez.
10. URL firmada expirada, blob ausente, mime inválido o pérdida de acceso: error antes de reclamar o enviar.
11. Validar envío permitido según política vigente (ventana de atención / permiso WhatsApp / tipo de transporte).
12. El envío no marca el pago, no modifica saldos, no crea voucher ni inicia OCR o poll de Shalom.
13. Flags ausentes: 403 y cero efectos. Revisar rollback y RLS.
14. Verificar compatibilidad con vouchers/cámara recientes y con el ledger real de migraciones.
15. Typecheck/lint/tests y SQL real. No declarar PASS hasta evidencias.

## Bloqueos de liberación
- La resolución supervisada de envíos de boleta `uncertain` aún NO está implementada; requiere consulta humana al chat y auditoría antes de permitir un reintento.
- No existe aún selector ni controles de subida/envío/filtro en la UI de detalle de pedido.
- QA local no ejecutado y Shalom no regresionado.
- Sin GO de producción hasta resolver bloqueos y aprobación explícita.
