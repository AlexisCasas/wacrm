# LOGISTICS-CLOSE-01 (Mejora 4): «Finalizar pedido» (cierre administrativo)

**Auditoría (solo lectura, sobre 72348285):** el estado `Finalizado` visible sale de `order_ui_status()` y solo vale `finalized` con un envío Shalom `delivered` (entrega física). «Completamente finalizado» (`order_finalizations`) = entrega + pago y devuelve la conversación a Comercial a los 10 min (cron). La entrega manual (`order_manual_deliveries`) bloquea registrar guías Shalom, por eso NO se usa.

**Decisión (Opción B aprobada):** marca separada `order_admin_closures` (append-only). `order_ui_status()` y todo lo que depende de `delivered` / `order_finalizations` / Shalom no cambian. Solo tres modelos de lectura (`order_ui_states`, `confirmed_orders_by_ui_status`, `inbox_conversation_order_states`) envuelven la llamada con `order_ui_status_closed()` para mostrar «Finalizado».

- Botón: Inbox → panel derecho → Logística → final absoluto del contenido desplazable (`FinalizeOrderButton`, tras `InboxCarrierShipping`). Deshabilitado sin voucher validado; confirmación antes de ejecutar; oculto si el servidor responde 403/404 (Comercial).
- RPC `close_order_administratively` (service_role): Logística/Supervisor de la cuenta, voucher validado, no cancelado/excluido/entregado, una transacción = cierre + devolución a Comercial (evento `order_admin_closed`), idempotente.
- Si el chat tiene OTRO pedido operativo, el pedido se cierra pero la conversación se queda en Logística (`kept_other_orders`), igual que la regla multi-pedido de PR-06.
- No envía WhatsApp, no toca Shalom/Olva/pagos/vouchers/historial. Sin flag nuevo (la cuenta ya requiere `logistics_mvp_enabled`).
- Riesgo: un cierre no se puede deshacer desde la app (append-only); si luego llega la entrega real, ambos hechos coexisten.
