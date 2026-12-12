# Entrega manual de un pedido anulado — Fase 3 · F3-05B.1 (corrección de R3)

Base `92b40667` (#205). Migración `supabase/migrations/20261215000000_manual_delivery_cancelled_guard.sql`.
**No aplicada en ningún sitio. El SQL no se ha ejecutado hasta que `Migrations` lo pruebe.**

## 1. Causa exacta

`mark_order_delivered_manual` (migración `20261204000021`) solo exigía dos cosas: que la logística del pedido estuviera en `ready_for_dispatch` y que no hubiera
seguimiento de Shalom activo. **No miraba la anulación.**

`cancel_order_confirmation` deja el pedido así: detiene el seguimiento (`stopped`, que la entrega manual acepta) y **no toca** la fila de logística
(sigue en `ready_for_dispatch`). Un pedido empaquetado y anulado cumplía las dos condiciones. El disparador `order_cancelled_guard` solo actúa en `INSERT` sobre
pagos, documentos, envíos y despachos de plantilla; `order_manual_deliveries` no estaba protegida.

Consecuencia observada en PostgreSQL desechable (F3-05A, #205, carreras R3-4 y R3-1/R3-2): la entrega se registraba y, con el pedido pagado por completo,
`order_payments_evaluate_finalization` lo marcaba **finalizado** (`pr06_paid_and_delivered`), con lo que la conversación podía volver a Comercial.

## 2. Solución

Una migración aditiva reemplaza **una sola función**, idéntica carácter por carácter a la de `20261204000021` salvo **una comprobación**, colocada justo después
de la respuesta idempotente:

```
IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account) THEN
  RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
END IF;
```

- **Contrato:** `{"ok": false, "reason": "order_cancelled"}`, la misma razón que ya usan las rutas de pagos; la aplicación la traduce a HTTP 409
  (`src/lib/orders/payments/service.ts`). No hace falta cambiar la aplicación.
- **Efecto de un rechazo:** no registra la entrega, no finaliza el pedido, no mueve ni devuelve conversaciones, no toca pagos, logística, documentos ni
  mensajes, y no borra nada.
- **Candados:** la comprobación se hace **después** de `order_payments_lock(p_order)`, el mismo candado por pedido que `cancel_order_confirmation` toma antes de
  escribir la anulación. Las dos operaciones quedan serializadas: la que confirme primero decide, y una entrega que esperó ve la anulación.
- **Orden inverso sin cambios:** si la entrega va primero, la anulación responde `order_closed` (contrato existente).
- **Respuesta idempotente primero:** una entrega ya registrada sigue respondiendo `changed: false`. Así no cambia el contrato de la repetición y no se toca ninguna fila
  existente; si el defecto dejó algún pedido anulado y entregado, esta migración no lo corrige (ver sección 5).
- **Cuenta y roles:** sin cambios (`order_payments_actor`: Logística o Supervisor, mismo `account_id`, funciones habilitadas).
- **Un pedido anulado y nunca empaquetado** ahora responde `order_cancelled` en vez de `not_ready_for_dispatch`; el resultado sigue siendo un rechazo.

No cambia ninguna regla financiera, de anulación ni de aprobación, ni el comportamiento de pedidos no anulados.

## 3. Pruebas (en el PostgreSQL desechable de GitHub Actions)

- `supabase/ci/manual-delivery-cancelled-test.sql`: anulado → rechazo; anulado con pago completo → rechazo (el dinero y la obligación de devolución no cambian);
  entrega primero y anulación después → `order_closed`; pedido no anulado → entrega válida, repetición con `changed: false` y finalización normal con pago completo;
  `not_ready_for_dispatch` y `shalom_tracking_active` conservados; entrega antigua de un pedido anulado → repetición sin efectos; roles (Comercial, espectador),
  otra cuenta y llamada directa de un usuario → `42501`; permisos de la función; ausencia de cambios en pedidos, pagos, evidencias, mensajes, conversaciones y
  auditoría de la anulación (huella antes y después de cada rechazo).
- `supabase/ci/manual-delivery-cancelled-concurrency.sh`: cuatro carreras con sesiones independientes y solapamiento real (la sesión B debe verse esperando un candado):
  anulación y entrega, entrega y anulación, lo mismo con el pedido pagado por completo, y dos entregas simultáneas.
- `Migrations` reaplica la migración dos veces antes de la prueba.
- `src/lib/orders/payments/manual-delivery-cancelled-contract.test.ts` (estático): la función nueva es la original más esa comprobación, sin nada quitado ni reordenado;
  la comprobación va después del candado y de la respuesta idempotente y antes de escribir; la anulación toma el mismo candado antes de escribir.
- Las pruebas de diagnóstico de F3-05A (`integrity-probe*`) no cambian; seguirán registrando lo que el código hace, ahora con R3 rechazado.

## 4. Lo que esta corrección NO hace

R1 (confirmar un pago tras anular), R4 (anular en agencia o despachado), R6 (operaciones logísticas, aún con dos casos inconclusos) y R8 (carreras con Shalom, sin
inconsistencias observadas) quedan **sin tocar**. Tampoco se cambian reglas de devolución, aprobación ni recuperación de mercancía (D03, D04, D05, D13 de Keyler).

## 5. Pendientes

- Pedidos que, antes de esta corrección, ya quedaron anulados **y** entregados (o finalizados) no se corrigen aquí; si existen en producción habría que revisarlos aparte
  (lectura, sin escritura automática).
- La migración requiere CI verde y aprobación separada antes de cualquier aplicación productiva.
