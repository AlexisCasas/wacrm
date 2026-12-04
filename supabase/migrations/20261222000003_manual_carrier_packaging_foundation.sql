-- WACRM / Otras agencias / manual packaging foundation.
-- Does NOT change existing Shalom logistics, vouchers, dispatches, payment or state SQL.
-- NO WhatsApp send, NO customer-facing status transition in this increment.
-- NO production application without isolated local QA and explicit approval.
BEGIN;

CREATE TABLE IF NOT EXISTS public.order_manual_carrier_packaging (
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  receipt_document_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'packing',
  started_by uuid NOT NULL,
  started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, order_id),
  CONSTRAINT manual_carrier_packaging_order_fk
    FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations(id, account_id) ON DELETE CASCADE,
  CONSTRAINT manual_carrier_packaging_document_fk
    FOREIGN KEY (receipt_document_id)
    REFERENCES public.order_manual_carrier_documents(id),
  CONSTRAINT manual_carrier_packaging_status_check
    CHECK (status = 'packing')
);
COMMENT ON TABLE public.order_manual_carrier_packaging IS
  'Manual agency packaging preparation only. Separate from Shalom order_logistics; no message send or state advance.';
CREATE INDEX IF NOT EXISTS manual_carrier_packaging_account_started_idx
  ON public.order_manual_carrier_packaging(account_id, started_at DESC);

ALTER TABLE public.order_manual_carrier_packaging ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_carrier_packaging FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_manual_carrier_packaging TO authenticated, service_role;
GRANT INSERT ON public.order_manual_carrier_packaging TO service_role;
DROP POLICY IF EXISTS manual_carrier_packaging_read ON public.order_manual_carrier_packaging;
CREATE POLICY manual_carrier_packaging_read ON public.order_manual_carrier_packaging
  FOR SELECT USING(public.order_logistics_access(account_id));

-- The existing configure_order_tracking_mode RPC is unchanged.
-- A database trigger enforces "before packaging" even if that RPC checks
-- only the existing Shalom logistics table.
CREATE OR REPLACE FUNCTION public.prevent_mode_change_after_manual_packaging()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.order_manual_carrier_packaging p
    WHERE p.account_id = OLD.account_id AND p.order_id = OLD.order_id
  ) AND (
    NEW.tracking_mode IS DISTINCT FROM OLD.tracking_mode
    OR NEW.manual_agency_name IS DISTINCT FROM OLD.manual_agency_name
  ) THEN
    RAISE EXCEPTION 'manual_packaging_already_started' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.prevent_mode_change_after_manual_packaging() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.prevent_mode_change_after_manual_packaging() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS trg_prevent_mode_change_after_manual_packaging ON public.order_tracking_modes;
CREATE TRIGGER trg_prevent_mode_change_after_manual_packaging
  BEFORE UPDATE ON public.order_tracking_modes
  FOR EACH ROW EXECUTE FUNCTION public.prevent_mode_change_after_manual_packaging();

-- Uses the same advisory lock as the carrier mode configuration and Shalom
-- shipment registration guard. No row in tracking_modes means Shalom, denied.
CREATE OR REPLACE FUNCTION public.start_manual_carrier_packaging(
  p_account uuid, p_actor uuid, p_order uuid, p_receipt_document uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing public.order_manual_carrier_packaging%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);

  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
    WHERE tm.account_id = p_account AND tm.order_id = p_order
      AND tm.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'manual_mode_required');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_shipments s
    WHERE s.account_id = p_account AND s.order_id = p_order
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'shalom_shipment_exists');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_logistics l
    WHERE l.account_id = p_account AND l.order_id = p_order
      AND (l.packaging_started_at IS NOT NULL OR l.status IN ('packing','ready_for_dispatch'))
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'legacy_packaging_already_started');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_manual_carrier_documents d
    WHERE d.id = p_receipt_document AND d.account_id = p_account AND d.order_id = p_order
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'manual_receipt_required');
  END IF;

  SELECT * INTO v_existing FROM public.order_manual_carrier_packaging
    WHERE account_id = p_account AND order_id = p_order FOR UPDATE;
  IF FOUND THEN
    IF v_existing.receipt_document_id = p_receipt_document THEN
      RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', v_existing.status);
    END IF;
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'packaging_already_started');
  END IF;

  INSERT INTO public.order_manual_carrier_packaging
    (account_id, order_id, receipt_document_id, started_by)
  VALUES (p_account, p_order, p_receipt_document, p_actor);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'packing');
END;
$$;
ALTER FUNCTION public.start_manual_carrier_packaging(uuid, uuid, uuid, uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.start_manual_carrier_packaging(uuid, uuid, uuid, uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.start_manual_carrier_packaging(uuid, uuid, uuid, uuid)
  TO service_role;

COMMIT;
