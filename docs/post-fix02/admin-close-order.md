# LOGISTICS-CLOSE-01 (Mejora 4): «Finalizar pedido» (cierre administrativo)

**Auditoría (solo lectura, sobre 72348285):** el estado `Finalizado` visible sale de `order_ui_status()` y solo vale `finalized` con un envío Shalom `delivered` (entrega física). «Completamente finalizado» (`order_finalizations`) = entrega + pago y devuelve la conversación a Comercial a los 10 min (cron). La entrega manual (`order_manual_deliveries`) bloquea registrar guías Shalom, por eso NO se usa.

**Decisión (Opción B aprobada):** marca separada `order_admin_closures` (append-only). `order_ui_status()` y todo lo que depende de `delivered` / `order_finalizations` / Shalom no cambian. Solo tres modelos de lectura (`order_ui_states`, `confirmed_orders_by_ui_status`, `inbox_conversation_order_states`) envuelven la llamada con `order_ui_status_closed()` para mostrar «Finalizado».

- Botón: Inbox → panel derecho → Logística → final absoluto del contenido desplazable (`FinalizeOrderButton`, tras `InboxCarrierShipping`). Habilitado según `can_close` del servidor (FIN-FIX-03: el voucher ya no es requisito); confirmación antes de ejecutar; oculto si el servidor responde 403/404 (Comercial).
- RPC `close_order_administratively` (service_role): Logística/Supervisor de la cuenta, sin requisito de voucher (FIN-FIX-03, migración `20270206000000`), no cancelado/entregado (la exclusión de lista es solo presentación), una transacción = cierre + devolución a Comercial (evento `order_admin_closed`), idempotente.
- Si el chat tiene OTRO pedido operativo, el pedido se cierra pero la conversación se queda en Logística (`kept_other_orders`), igual que la regla multi-pedido de PR-06.
- No envía WhatsApp, no toca Shalom/Olva/pagos/vouchers/historial. Sin flag nuevo (la cuenta ya requiere `logistics_mvp_enabled`).
- Riesgo: un cierre no se puede deshacer desde la app (append-only); si luego llega la entrega real, ambos hechos coexisten.

## FIN-FIX-03 — cierre sin voucher

- Migración aditiva `20270206000000_admin_close_without_voucher.sql`: `order_admin_close_eligibility` deja de devolver `voucher_not_validated`; `close_order_administratively` ya delega en ella. `voucher_validated` sigue en el JSON solo como dato informativo.
- Se conserva: rol Logística/Supervisor, cuenta, bloqueo del pedido, idempotencia, rechazo de cancelados/entregados, auditoría (`order_admin_closures` + evento de ruteo), parada del seguimiento Shalom (trigger SHALOM-LOAD-01) y confirmación del operador. No se registran pagos ni entregas, no se tocan importes ni vouchers, no se envía mensaje. Los cierres históricos no cambian.
- Rollback: `supabase/release/fin-fix-03-rollback.sql` (restaura el criterio con voucher; los cierres hechos sin voucher permanecen, son append-only). Prueba SQL: `supabase/ci/fin-fix-03-close-without-voucher-test.sql`.
