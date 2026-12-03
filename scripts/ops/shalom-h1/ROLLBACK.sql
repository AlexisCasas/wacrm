-- WACRM-SHALOM-H1 rollback (manual, never run by the migration runner). First choice needs NO schema change:
--     UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher = FALSE;
-- This script additionally removes the H1 registration code. It deliberately KEEPS: the shipments already registered and their audit events (history), the columns,
-- the widened CHECK vocabularies (rows may use them), the indexes and the SUSPENSION protections (triggers + the `suspended_at IS NULL` job conditions), so a
-- questioned guide never starts being queried or notified again because of a rollback.
-- NEITHER the switch NOR this script stops shipments already registered: they keep being polled. To pause them reversibly run PAUSE.sql (undo: RESUME.sql);
-- ending them is a separate, supervised decision (stop_order_shipment, terminal).
BEGIN;
UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher = FALSE WHERE shalom_auto_register_from_voucher;
DROP TRIGGER IF EXISTS order_logistics_voucher_tracking ON public.order_logistics;
DROP TRIGGER IF EXISTS order_aa_voucher_tracking_lock ON public.order_logistics;
DROP TRIGGER IF EXISTS order_shipments_zz_unique_guide ON public.order_shipments;
DROP FUNCTION IF EXISTS public.order_voucher_tracking_pending(UUID, UUID);
DROP FUNCTION IF EXISTS public.order_shipments_unique_guide();
DROP FUNCTION IF EXISTS public.reconcile_shalom_voucher_shipments(UUID, UUID, BOOLEAN, INTEGER, UUID, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.order_logistics_voucher_tracking();
DROP FUNCTION IF EXISTS public.order_logistics_voucher_tracking_lock();
DROP FUNCTION IF EXISTS public.order_shipments_apply_voucher(UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.order_shipments_classify_voucher(UUID, UUID, BOOLEAN);
DROP FUNCTION IF EXISTS public.order_shipments_auto_register_enabled(UUID);
DROP FUNCTION IF EXISTS public.order_shipments_voucher_guide(JSONB);
DROP FUNCTION IF EXISTS public.order_shipments_guide_in_use(UUID, UUID, TEXT, TEXT);
DROP FUNCTION IF EXISTS public.order_shipments_guide_lock(UUID, TEXT, TEXT);
COMMIT;
