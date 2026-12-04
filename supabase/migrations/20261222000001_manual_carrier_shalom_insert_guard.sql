-- WACRM | Other carriers | additive protection for the existing Shalom shipment table.
-- Missing tracking-mode row (the default) and explicit 'shalom' follow the existing INSERT rules.
-- Only a manual order is refused. NO UPDATE/DELETE trigger, poller or Shalom RPC is changed.
-- Not for production: isolated QA + explicit approval required.
BEGIN;

CREATE OR REPLACE FUNCTION public.reject_shalom_shipment_for_manual_order()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Serialize with configure_order_tracking_mode(), which takes the SAME logistics
  -- advisory lock. Always lock before reading the mode to eliminate the
  -- configure-vs-register race (even if a manual row is not yet visible).
  PERFORM public.order_logistics_lock(NEW.order_id);
  IF EXISTS (
    SELECT 1
      FROM public.order_tracking_modes tm
     WHERE tm.account_id = NEW.account_id
       AND tm.order_id = NEW.order_id
       AND tm.tracking_mode = 'manual'
  ) THEN
    RAISE EXCEPTION 'manual_tracking_disallows_shalom_shipment'
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.reject_shalom_shipment_for_manual_order() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reject_shalom_shipment_for_manual_order()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_reject_shalom_shipment_for_manual_order ON public.order_shipments;
CREATE TRIGGER trg_reject_shalom_shipment_for_manual_order
  BEFORE INSERT ON public.order_shipments
  FOR EACH ROW EXECUTE FUNCTION public.reject_shalom_shipment_for_manual_order();

COMMENT ON FUNCTION public.reject_shalom_shipment_for_manual_order() IS
  'Manual-only Shalom registration guard. No optional row = Shalom unchanged. Locks with configure_order_tracking_mode to prevent races.';

COMMIT;
