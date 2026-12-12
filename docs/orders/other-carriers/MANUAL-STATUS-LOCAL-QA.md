# Otras agencias — finalización/reapertura y replay de plantilla — QA LOCAL

Estado: archivos publicados en rama aislada. NO hay migraciones ejecutadas, CI, compilación ni pruebas PostgreSQL PASS. Flags de escritura OFF por defecto.

## Nuevo alcance
- Migración 00006: la RPC manual de claim recupera una solicitud previamente marcada sent aun después de Procesado, sin reservar otro envío; conserva la restricción de modalidad explícita Manual.
- Migración 00007: Procesado -> Finalizado para logística/supervisor; Finalizado -> Procesado solo para supervisor, exigiendo motivo y guardando auditoría. No se modifica order_logistics ni tablas Shalom.
- API POST /api/orders/logistics/orders/:orderId/manual-status, acciones finalize / reopen; bloqueada con dos flags: WACRM_MANUAL_CARRIER_WRITE_ENABLED=true y WACRM_MANUAL_CARRIER_STATUS_ENABLED=true.

## Escenarios QA local de aceptación
1. Shalom implícito o explícito: no tiene entrada de embalaje manual, no se permite transición manual; los flujos Shalom permanecen idénticos.
2. Pedido Manual sin boleta o sin confirmación de plantilla: no puede finalizar.
3. Empaquetado Manual con mensaje confirmado sent: estado Procesado, luego Finalizado; no cambia la contabilidad, vouchers ni estados Shalom.
4. Pedido ya Finalizado: repetir finalize es idempotente; no duplica evento.
5. Reopen con usuario de logística o comercial: prohibido aun con llamada directa a RPC.
6. Reopen por supervisor con motivo válido: vuelve a Procesado, queda auditable y reaparece en filtro de pendientes manuales (filtro aún pendiente).
7. Reopen con motivo vacío, largo, controles: denegado; reabrir dos veces no duplica evento.
8. Replay con request_key ya sent después de Procesado o Finalizado: devuelve el mismo dispatch_id y no genera nuevo envío.
9. Request_key diferente después de sent: denegado; uncertain bloquea nuevo envío hasta resolución, confirmado_not_sent admite nuevo intento.
10. Operadores de otra cuenta, anon, viewer, flag inactivo: no pueden modificar estados.
11. Pruebas de concurrencia de cambios de estado, confirmación de envío y reintentos; sin deadlocks.
12. Flag ausente: HTTP 403 sin llamar a service role ni mutar DB.
13. QA local completamente aislado; no datos, teléfonos, tokens, webhooks, Shalom, Meta, cobros o InkaClick reales.

## Puertas pendientes
- Integrar send real de plantilla con dispatch seguro e idempotencia, utilizando mocks en QA.
- Integrar envío de boleta al cliente, finalización visible, filtro y selector en UI.
- Comparar rama contra la base productiva vigente y correr migraciones en QA local con backup/rollback.
- Ningún GO productivo sin resultados de regresión Shalom y aprobación expresa.
