# Other carriers — Shalom shipment registration guard (increment 03)

**Status:** SQL committed in a feature branch only. **NOT applied, NOT QA-tested, NOT deployed.**

## Why this gate exists
`configure_order_tracking_mode` prevents choosing manual when a Shalom guide already exists. The reciprocal safety check is also required: once a manual mode exists, a Shalom guide must never be registered. The existing `register_order_shipment` pathway is retained.

## SQL introduced
- Migration `20261222000001_manual_carrier_shalom_insert_guard.sql` adds one `BEFORE INSERT` trigger on `public.order_shipments`.
- It takes the same `order_logistics_lock(order_id)` advisory lock as the mode-configuration RPC **before** checking the configured modality, preventing races between configuration and registration.
- Only an explicitly configured `manual` order is refused.
- An order without a mode row or with `shalom` mode proceeds through the original registration flow.
- The trigger never changes shipment polling, statuses, voucher/OCR, packaging, payments, financials, templates or existing UPDATE/DELETE behavior.

## Mandatory isolated QA tests before enabling a write endpoint
1. Baseline existing Shalom order with no mode row: valid registration still passes, unchanged idempotency.
2. Explicit Shalom: valid registration still passes.
3. Manual order: direct insert fails; `register_order_shipment` must be rejected and must not leave a shipment/event.
4. Attempt to set manual after a shipment already exists: refuse (foundation RPC).
5. Concurrent transactions (one sets manual, one registers Shalom): one path wins; neither final state may contain manual mode + Shalom shipment.
6. Cross-account and unauthorized actors: refuse via existing RPC and RLS.
7. Existing Shalom poller update, refresh, stop and correction: regression unchanged.
8. Verify row-level guards, grants and no new PII or outbound WhatsApp.
9. Check lock ordering against all other shipment/logistics mutations under real PostgreSQL concurrency; prevent deadlocks and verify performance.
10. Confirm migration application order from current production ledger, even if unrelated voucher/Fase 3 migrations are later merged.

## Rollback (QA-only plan; execute only after approval)
Before application, capture checksum/DDL/backups. To reverse ONLY this guard in the isolated test environment, run as migration owner in one transaction:

```sql
BEGIN;
DROP TRIGGER IF EXISTS trg_reject_shalom_shipment_for_manual_order ON public.order_shipments;
DROP FUNCTION IF EXISTS public.reject_shalom_shipment_for_manual_order();
COMMIT;
```

This removes only the new insert guard. It does **not** roll back the tracking-mode foundation, does not remove any orders, and is not a production rollback authorization.

## Release gate
The write endpoint and selector must remain unavailable until manual packaging and carrier isolation are integrated and tested. Never treat committed SQL as a passed QA run or a live change.
