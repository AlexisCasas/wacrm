-- SHALOM-FIX-01 schema rollback: back to the exact pre-fix privileges (which means the recording regression returns). No row is touched.
BEGIN;
DROP FUNCTION IF EXISTS public.reconcile_order_customer_templates(uuid, timestamptz, timestamptz, boolean);
REVOKE EXECUTE ON FUNCTION public.order_logistics_lock(uuid), public.order_logistics_ready_from_voucher_dispatch(uuid, uuid, text, uuid) FROM wacrm_customer_template_owner;
COMMIT;
