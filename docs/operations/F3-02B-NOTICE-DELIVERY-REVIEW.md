# F3-02B — Criterio de conciliación de avisos a clientes (borrador seguro)

**Estado:** clasificador puro, sin endpoint ni activación. No realiza envíos y no modifica el flujo Shalom.

El ledger `order_shipment_messages.status='sent'` registra aceptación y contabilidad del envío. La entrega puede cambiar posteriormente según `messages.status` por los webhooks de Meta. Por ello, **no** debe mostrarse «entregado» basándose solo en el ledger.

El clasificador `assessShipmentNoticeDelivery` (`src/lib/orders/shalom/notice-delivery-review.ts`) distingue:

- `sent` + `delivered/read` en un mensaje vinculado: evidencia de entregado/leído.
- `sent` + `failed`: fallo posterior a la aceptación; necesita revisión.
- `sent` + `sent`: enviado/aceptado, no entrega confirmada.
- `sent` sin mensaje vinculado o sin estado: falta evidencia de entrega.
- `uncertain`: resolver manualmente, nunca reintentar automáticamente.
- `failed`: revisar reintento según reglas existentes, sin emitir uno aquí.
- `skipped`: no se envió.

**No-go pendiente:** probar la correlación real entre ledger y mensajes, RLS y aislamiento de cuentas, eventos de Meta y plantillas `APPROVED` en QA aislado. Esta clase no certifica entrega efectiva, no implementa notificaciones ni autoriza WhatsApp.
