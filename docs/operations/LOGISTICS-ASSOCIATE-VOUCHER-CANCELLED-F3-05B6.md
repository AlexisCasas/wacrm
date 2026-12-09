# Asociación de vouchers y pedidos anulados — Fase 3 · F3-05B.6

Base `03e92de7` (#210). Migración `supabase/migrations/20261218000000_associate_voucher_cancelled_guard.sql`.
**No aplicada en ningún sitio. El SQL no se ha ejecutado hasta que `Migrations` lo pruebe.**

## 1. Defecto (observado en PostgreSQL desechable por F3-05B.5, #210)

`associate_order_document` solo tomaba el candado de logística del pedido destino y hacía un `UPDATE` de `order_documents`, que las guardas de anulación (solo `INSERT`) no cubren:

- un voucher suelto se podía asociar a un pedido **anulado** (manual y automático);
- un voucher de un pedido anulado se podía **mover a otro**, dejando el pedido anulado sin voucher.

Ya funcionaban bien: `frozen`, `direct_locked`, `not_pending`, la repetición idempotente, `order_locked`, documentos de evidencia (`frozen`), roles y cuentas.

## 2. Bloqueo entre origen y destino

Los pedidos involucrados son el **destino** y el pedido **actual del documento** (origen). Ambos se identifican **antes de cualquier candado** (lectura del documento por cuenta); después:

1. Se toman los candados de pagos por pedido (`order_payments_lock`, los que `cancel_order_confirmation` toma antes de escribir) en **un único orden global: uuid ascendente**.
   Dos asociaciones cruzadas (A→B y B→A) toman los mismos candados en el mismo orden y no pueden interbloquearse; una asociación y una anulación de cualquiera de los dos pedidos se serializan.
2. Candado de logística del destino (como antes) y fila del documento `FOR UPDATE` (como antes).
3. **Revalidación:** si el pedido del documento ya no es el leído en el paso previo (otra asociación lo movió), la respuesta es `{"ok": false, "reason": "stale"}`: nunca se toma un candado fuera de orden.

Compatibilidad: ninguna función toma un candado de logística y después uno de pagos; las demás (revisión, despachos, anulación) toman pagos primero. Las funciones que solo toman logística (`start_order_packaging`,
`select_order_evidence`, …) no esperan nunca un candado de pagos. No se introduce ningún ciclo.

## 3. Corrección

Una migración aditiva reemplaza **una función**, idéntica a la original salvo líneas `F3-05B.6 BEGIN / END` (un test estático lo comprueba):

- `{"ok": false, "reason": "order_cancelled"}` si el destino **o** el pedido actual del documento están anulados; no se escribe nada.
- La comprobación va **después** de las respuestas idempotentes y de `frozen`, `direct_locked` y `not_pending`, y **antes** de `order_locked`. Un pedido anulado que además estaba en `packing` ahora responde `order_cancelled`
  (sigue siendo un rechazo; documentado).
- Sin cambios: permisos y cuentas, historial (`voucher_associated`), asociaciones entre pedidos activos, revisiones y evidencias. No se elimina nada.
- **Aplicación:** sin cambios. La asociación manual devuelve `409` con la razón (`order_cancelled` o `stale`); la automática deja el voucher pendiente para una persona (`association_refused`).

## 4. Pruebas (en el PostgreSQL desechable de GitHub Actions)

- `supabase/ci/associate-voucher-cancelled-test.sql`: voucher suelto a pedido activo (permitido, idempotente, auditado); a pedido anulado (manual y auto: rechazado); voucher de un pedido que se anula después (no sale; la repetición
  sigue respondiendo); entre dos pedidos activos (se mueve); `direct_locked`, `frozen`, `not_pending` y `order_locked` conservados; evidencia; roles, cuentas y permisos; los rechazos no cambian nada ni escriben auditoría; R3 y R6c siguen corregidos.
- `supabase/ci/associate-voucher-cancelled-concurrency.sh`: siete carreras con solapamiento real: anulación del destino contra asociación (y al revés), anulación del origen contra traslado (y al revés), **dos asociaciones cruzadas**,
  el mismo voucher movido a dos destinos, y un voucher suelto asociado a dos pedidos.
- `src/lib/orders/logistics/associate-cancelled-guard-contract.test.ts` (estático, con el orden de candados).
- Regresión R3 y R6a–R6e: sus pasos siguen en el mismo workflow.

## 5. Riesgos pendientes

R1 y R4 siguen sin tocar (D03, D05, D04 de Keyler). Un voucher ya asociado a un pedido anulado antes de esta corrección no se corrige aquí. La migración no está aplicada y la pila de Fase 3 debe rehacerse sobre #188.
