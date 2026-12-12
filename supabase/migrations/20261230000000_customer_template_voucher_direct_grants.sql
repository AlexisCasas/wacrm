-- ============================================================
-- 20261230000000_customer_template_voucher_direct_grants   (SHALOM-FIX-01)
--
-- Regression of 2026-12-06: 20261227000000 made finish_order_customer_template / resolve_order_customer_template call
--   public.order_logistics_lock(uuid)  and  public.order_logistics_ready_from_voucher_dispatch(uuid,uuid,text,uuid)
-- but since 20261225000000 those two RPCs run (SECURITY DEFINER) as wacrm_customer_template_owner, which had EXECUTE on neither. Every
-- successful WhatsApp send of the summary / voucher template was then left as 'sending' (SQLSTATE 42501 when recording it).
--
-- Minimal repair: EXECUTE on exactly those two functions, only to that role (NOLOGIN, NOINHERIT, no RLS bypass). No body, owner, table
-- privilege, policy or row is touched; anon / authenticated / service_role gain nothing. Idempotent.
-- ============================================================
BEGIN;
GRANT EXECUTE ON FUNCTION
  public.order_logistics_lock(uuid),
  public.order_logistics_ready_from_voucher_dispatch(uuid, uuid, text, uuid)
  TO wacrm_customer_template_owner;
COMMIT;
