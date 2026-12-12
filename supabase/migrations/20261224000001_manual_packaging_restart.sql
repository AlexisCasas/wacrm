-- OLVA-FIX-02 / B. Manual packaging restart (correction of a packaging started by mistake).
-- ADDITIVE and MINIMAL. No existing function is replaced (start_manual_carrier_packaging and
-- claim_manual_packaging_dispatch keep their exact definitions). The packaging row, every photo,
-- every dispatch and every audit row are kept: a restart only moves the SAME packaging row to the
-- status 'restarted' (= "before packaging"), records an immutable restart event, and the new
-- reopen RPC starts a NEW cycle (new started_at) with a freshly chosen, non-withdrawn receipt.
-- Photos created before the new cycle began are history: the application only offers photos
-- created at or after the current cycle start.
-- Only while NO template was sent. Manual mode only. Never touches payments, vouchers, Shalom,
-- DNI search or Flows, and never unsends or edits a WhatsApp message.
BEGIN;

ALTER TABLE public.order_manual_carrier_packaging
  DROP CONSTRAINT IF EXISTS manual_carrier_packaging_status_check;
ALTER TABLE public.order_manual_carrier_packaging
  ADD CONSTRAINT manual_carrier_packaging_status_check
  CHECK (status IN ('packing', 'processed', 'finalized', 'restarted'));

CREATE TABLE IF NOT EXISTS public.order_manual_packaging_restarts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  request_key text NOT NULL,
  actor_user_id uuid NOT NULL,
  actor_role text NOT NULL,
  reason text NOT NULL,
  prior_receipt_document_id uuid NOT NULL,
  prior_started_by uuid NOT NULL,
  prior_started_at timestamptz NOT NULL,
  historical_evidence_ids uuid[] NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT manual_packaging_restart_packaging_fk FOREIGN KEY (account_id, order_id)
    REFERENCES public.order_manual_carrier_packaging (account_id, order_id),
  CONSTRAINT manual_packaging_restart_key_unique UNIQUE (account_id, request_key),
  CONSTRAINT manual_packaging_restart_key_check CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  CONSTRAINT manual_packaging_restart_role_check CHECK (actor_role IN ('logistics', 'supervisor')),
  CONSTRAINT manual_packaging_restart_reason_check CHECK (
    char_length(reason) BETWEEN 1 AND 500 AND btrim(reason) <> '' AND reason !~ '[[:cntrl:]]')
);
CREATE INDEX IF NOT EXISTS manual_packaging_restart_order_idx
  ON public.order_manual_packaging_restarts (account_id, order_id, created_at DESC);

ALTER TABLE public.order_manual_packaging_restarts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_packaging_restarts FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.order_manual_packaging_restarts TO authenticated, service_role;
DROP POLICY IF EXISTS manual_packaging_restart_read ON public.order_manual_packaging_restarts;
CREATE POLICY manual_packaging_restart_read ON public.order_manual_packaging_restarts
  FOR SELECT USING (public.order_logistics_access(account_id));
DROP TRIGGER IF EXISTS trg_manual_packaging_restart_append_only ON public.order_manual_packaging_restarts;
CREATE TRIGGER trg_manual_packaging_restart_append_only
  BEFORE UPDATE OR DELETE ON public.order_manual_packaging_restarts
  FOR EACH ROW EXECUTE FUNCTION public.manual_corrections_append_only();

-- Restart rules (all under the per-order advisory lock):
--  * Logistics or Supervisor, mandatory reason, manual mode, an ACTIVE cycle (status 'packing').
--  * Any claimed/sending/uncertain template dispatch blocks until reconciled.
--  * Any confirmed template send (Procesado or later) refuses: a sent message is never reverted.
--  * Idempotent per request key.
CREATE OR REPLACE FUNCTION public.restart_manual_carrier_packaging(
  p_account uuid, p_actor uuid, p_order uuid, p_request_key text, p_reason text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_reason text := NULLIF(btrim(p_reason), '');
  v_role public.operational_role_enum;
  v_row public.order_manual_carrier_packaging%ROWTYPE;
  v_prior public.order_manual_packaging_restarts%ROWTYPE;
  v_evidence uuid[];
  v_id uuid;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  IF p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_request');
  END IF;
  IF v_reason IS NULL OR char_length(v_reason) > 500 OR v_reason ~ '[[:cntrl:]]' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'reason_required');
  END IF;
  PERFORM public.order_logistics_lock(p_order);

  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes m
     WHERE m.account_id = p_account AND m.order_id = p_order AND m.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_mode_required');
  END IF;

  SELECT * INTO v_prior FROM public.order_manual_packaging_restarts r
   WHERE r.account_id = p_account AND r.request_key = p_request_key;
  IF FOUND THEN
    IF v_prior.order_id = p_order THEN
      RETURN jsonb_build_object('ok', true, 'changed', false, 'status', 'restarted', 'restart_id', v_prior.id);
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'request_key_conflict');
  END IF;

  SELECT * INTO v_row FROM public.order_manual_carrier_packaging k
   WHERE k.account_id = p_account AND k.order_id = p_order FOR UPDATE;
  IF NOT FOUND OR v_row.status = 'restarted' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_packaging_not_started');
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_manual_packaging_dispatches d
     WHERE d.account_id = p_account AND d.order_id = p_order
       AND d.status IN ('claimed', 'sending', 'uncertain')
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'dispatch_unreconciled');
  END IF;
  IF v_row.status <> 'packing' OR EXISTS (
    SELECT 1 FROM public.order_manual_packaging_dispatches d
     WHERE d.account_id = p_account AND d.order_id = p_order AND d.status = 'sent'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'template_already_sent');
  END IF;

  SELECT p.operational_role INTO v_role FROM public.profiles p
   WHERE p.account_id = p_account AND p.user_id = p_actor;
  SELECT COALESCE(array_agg(e.id), '{}') INTO v_evidence
    FROM public.order_manual_packaging_evidence e
   WHERE e.account_id = p_account AND e.order_id = p_order;

  INSERT INTO public.order_manual_packaging_restarts
    (account_id, order_id, request_key, actor_user_id, actor_role, reason,
     prior_receipt_document_id, prior_started_by, prior_started_at, historical_evidence_ids)
  VALUES (p_account, p_order, p_request_key, p_actor, v_role::text, v_reason,
     v_row.receipt_document_id, v_row.started_by, v_row.started_at, v_evidence)
  RETURNING id INTO v_id;
  UPDATE public.order_manual_carrier_packaging
     SET status = 'restarted', updated_at = clock_timestamp()
   WHERE account_id = p_account AND order_id = p_order;
  RETURN jsonb_build_object('ok', true, 'changed', true, 'status', 'restarted', 'restart_id', v_id);
END;
$$;
ALTER FUNCTION public.restart_manual_carrier_packaging(uuid, uuid, uuid, text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.restart_manual_carrier_packaging(uuid, uuid, uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.restart_manual_carrier_packaging(uuid, uuid, uuid, text, text)
  TO service_role;

-- Opens a NEW cycle on a 'restarted' row with a new receipt (same checks as the existing start
-- function). Any other row state is answered with 'not_restarted' and nothing changes, so the
-- application can call it only after the existing start answered "already started / restarted".
CREATE OR REPLACE FUNCTION public.reopen_manual_carrier_packaging(
  p_account uuid, p_actor uuid, p_order uuid, p_receipt_document uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_row public.order_manual_carrier_packaging%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);

  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
     WHERE tm.account_id = p_account AND tm.order_id = p_order AND tm.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_mode_required');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = p_order) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'shalom_shipment_exists');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_manual_carrier_documents d
     WHERE d.id = p_receipt_document AND d.account_id = p_account AND d.order_id = p_order
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_receipt_required');
  END IF;
  SELECT * INTO v_row FROM public.order_manual_carrier_packaging k
   WHERE k.account_id = p_account AND k.order_id = p_order FOR UPDATE;
  IF NOT FOUND OR v_row.status <> 'restarted' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_restarted');
  END IF;
  -- a withdrawn receipt is refused by trg_manual_packaging_receipt_withdrawn_guard (SQLSTATE 23514)
  UPDATE public.order_manual_carrier_packaging
     SET receipt_document_id = p_receipt_document, status = 'packing', started_by = p_actor,
         started_at = clock_timestamp(), updated_at = clock_timestamp()
   WHERE account_id = p_account AND order_id = p_order;
  RETURN jsonb_build_object('ok', true, 'changed', true, 'status', 'packing');
END;
$$;
ALTER FUNCTION public.reopen_manual_carrier_packaging(uuid, uuid, uuid, uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reopen_manual_carrier_packaging(uuid, uuid, uuid, uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reopen_manual_carrier_packaging(uuid, uuid, uuid, uuid)
  TO service_role;

COMMENT ON TABLE public.order_manual_packaging_restarts IS
  'FIX-02: immutable audit of every manual packaging restart (who, when, why, prior receipt and photos). Photos and dispatches are kept.';

COMMIT;
