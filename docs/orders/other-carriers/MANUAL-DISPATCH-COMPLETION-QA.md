# Otras agencias — confirmación de envío / estado Procesado

**Estado:** migración de desarrollo publicada en GitHub. NO ejecutada en PostgreSQL, sin pruebas locales, sin UI, sin WhatsApp real.

## Nuevo código
- `20261222000005_manual_dispatch_completion.sql` amplía SOLO la tabla de embalaje manual (`packing` / `processed`) y añade tres RPC separadas de Shalom:
  1. `mark_manual_packaging_dispatch_sending` (claimed -> sending).
  2. `finish_manual_packaging_dispatch` (sending -> sent | failed | uncertain; sent -> processed en la misma transacción).
  3. `resolve_manual_packaging_dispatch` (uncertain -> confirmed_sent o confirmed_not_sent; solo un confirmado habilita Procesado).
- Se conserva sin modificaciones el ledger `order_template_dispatches`, el estado `order_logistics`, vouchers, OCR, plantillas existentes y el poller de Shalom.
- Esta migración no envía mensajes; las RPC solo contabilizan resultados suministrados por el backend confiable.

## QA local obligatorio, sin clientes reales
- Sin modalidad o con Shalom -> manual claim/start denegado.
- Marcado sending exige claim existente; repetir o usar otro estado -> denegado.
- Confirmar sent sin wamid -> denegado. Envío sent con wamid -> registro sent y packing=processed atómicamente.
- Fallo antes de WhatsApp -> failed sin pasar a Procesado; una nueva tentativa solo bajo las reglas del claim.
- Respuesta dudosa -> uncertain, no se reenvía automáticamente; se confirma manualmente tras revisar evidencia.
- confirmed_sent -> processed, confirmed_not_sent -> failed sin cambiar estado de embalaje.
- Doble invocación de finish y resolve: idempotencia; pruebas de carreras y advisory locks.
- RLS y permisos: comercial, viewer, otras cuentas, `anon` y `authenticated` no tienen ejecución de RPC.
- Impedir `processed` por cambios directos a tablas fuera de RPC; comprobar que el servicio confiable no puede exponer estas operaciones al navegador.
- Las variantes de plantillas por saldo y autorización de conversación deben conservarse.
- Antes de vincular la UI: asegurar que `claim_manual_packaging_dispatch` tenga replay idempotente aun cuando el embalaje ya esté `processed`; hoy el claim puede rechazar el replay por comprobar `packing` antes de la misma request_key.
- Verificar que el código de envío real reutilice la infraestructura existente y gestione caídas después de Meta, sin duplicar WhatsApp.

## NO-GO declarado
Aún faltan conexión a WhatsApp, corrección de replays tras procesado, pruebas locales de PostgreSQL, finalización/reapertura, filtro e interfaz. Los flags de escritura permanecen apagados. No aplicar migraciones a producción ni abrir un PR de integración sin QA y aprobación.
