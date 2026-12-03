-- WACRM-SHALOM-H1 rollback (manual, never run by the migration runner). First choice needs NO schema change:
--     UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher = FALSE;
-- This script additionally removes the H1 code. It deliberately KEEPS: the shipments already registered and their audit events (history), the column, the widened
-- CHECK vocabularies (rows may use them) and the indexes. Shipments with identifier_source = 'voucher_auto' keep being polled; stopping them is a separate,
-- supervised decision (stop_order_shipment).
BEGIN;
UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher = FALSE WHERE shalom_auto_register_from_voucher;
DROP TRIGGER IF EXISTS order_logistics_voucher_tracking ON public.order_logistics;
DROP TRIGGER IF EXISTS order_aa_voucher_tracking_lock ON public.order_logistics;
DROP FUNCTION IF EXISTS public.reconcile_shalom_voucher_shipments(UUID, UUID, BOOLEAN, INTEGER, UUID, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.order_logistics_voucher_tracking();
DROP FUNCTION IF EXISTS public.order_logistics_voucher_tracking_lock();
DROP FUNCTION IF EXISTS public.order_shipments_apply_voucher(UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.order_shipments_classify_voucher(UUID, UUID, BOOLEAN);
DROP FUNCTION IF EXISTS public.order_shipments_auto_register_enabled(UUID);
DROP FUNCTION IF EXISTS public.order_shipments_voucher_guide(JSONB);
COMMIT;
