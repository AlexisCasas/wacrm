-- OLVA-FIX-02 / B. Manual packaging restart (correction of human errors).
-- ADDITIVE. The packaging row, every photo, every dispatch and every audit row are kept:
-- a restart only moves the SAME packaging row to status 'restarted' (= "before packaging"),
-- records an immutable restart event, and lets start_manual_carrier_packaging open a NEW cycle
-- (new started_at) with a freshly chosen, non-withdrawn receipt.
-- Photos uploaded before the new cycle began are history: the application only offers photos
-- created at or after the current cycle start.
-- Manual mode only. Never touches payments, vouchers, Shalom, DNI search or Flows, and never
-- unsends or edits a WhatsApp message.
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
  from_status text NOT NULL,
  prior_receipt_document_id uuid NOT NULL,
  prior_started_by uuid NOT NULL,
  prior_started_at timestamptz NOT NULL,
  had_sent_message boolean NOT NULL DEFAULT false,
  superseded_dispatch_ids uuid[] NOT NULL DEFAULT '{}',
  historical_evidence_ids uuid[] NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT manual_packaging_restart_packaging_fk FOREIGN KEY (account_id, order_id)
    REFERENCES public.order_manual_carrier_packaging (account_id, order_id),
  CONSTRAINT manual_packaging_restart_key_unique UNIQUE (account_id, request_key),
  CONSTRAINT manual_packaging_restart_key_check CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  CONSTRAINT manual_packaging_restart_role_check CHECK (actor_role IN ('logistics', 'supervisor')),
  CONSTRAINT manual_packaging_restart_status_check CHECK (from_status IN ('packing', 'processed')),
  CONSTRAINT manual_packaging_restart_reason_check CHECK (
    char_length(reason) BETWEEN 1 AND 500 AND btrim(reason) <> '' AND reason !~ '[[:cntrl:]]'),
  CONSTRAINT manual_packaging_restart_sent_review_check CHECK (
    NOT had_sent_message OR actor_role = 'supervisor')
);
CREATE INDEX IF NOT EXISTS manual_packaging_restart_order_idx
  ON public.order_manual_packaging_restarts (account_id, order_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.order_manual_packaging_dispatch_supersessions (
  dispatch_id uuid PRIMARY KEY REFERENCES public.order_manual_packaging_dispatches (id),
  restart_id uuid NOT NULL REFERENCES public.order_manual_packaging_restarts (id),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS manual_packaging_supersession_order_idx
  ON public.order_manual_packaging_dispatch_supersessions (account_id, order_id);

ALTER TABLE public.order_manual_packaging_restarts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_manual_packaging_dispatch_supersessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_packaging_restarts FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON public.order_manual_packaging_dispatch_supersessions FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.order_manual_packaging_restarts TO authenticated, service_role;
GRANT SELECT ON public.order_manual_packaging_dispatch_supersessions TO authenticated, service_role;
DROP POLICY IF EXISTS manual_packaging_restart_read ON public.order_manual_packaging_restarts;
CREATE POLICY manual_packaging_restart_read ON public.order_manual_packaging_restarts
  FOR SELECT USING (public.order_logistics_access(account_id));
DROP POLICY IF EXISTS manual_packaging_supersession_read ON public.order_manual_packaging_dispatch_supersessions;
CREATE POLICY manual_packaging_supersession_read ON public.order_manual_packaging_dispatch_supersessions
  FOR SELECT USING (public.order_logistics_access(account_id));
DROP TRIGGER IF EXISTS trg_manual_packaging_restart_append_only ON public.order_manual_packaging_restarts;
CREATE TRIGGER trg_manual_packaging_restart_append_only
  BEFORE UPDATE OR DELETE ON public.order_manual_packaging_restarts
  FOR EACH ROW EXECUTE FUNCTION public.manual_corrections_append_only();
DROP TRIGGER IF EXISTS trg_manual_packaging_supersession_append_only ON public.order_manual_packaging_dispatch_supersessions;
CREATE TRIGGER trg_manual_packaging_supersession_append_only
  BEFORE UPDATE OR DELETE ON public.order_manual_packaging_dispatch_supersessions
  FOR EACH ROW EXECUTE FUNCTION public.manual_corrections_append_only();

-- Same contract as 20261222000003 plus: (1) a withdrawn receipt is refused, (2) a 'restarted'
-- row opens a new cycle in place (new receipt, new started_at). Everything else is unchanged.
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
  IF EXISTS (
    SELECT 1 FROM public.order_manual_carrier_document_withdrawals w
    WHERE w.account_id = p_account AND w.document_id = p_receipt_document
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'receipt_withdrawn');
  END IF;

  SELECT * INTO v_existing FROM public.order_manual_carrier_packaging
    WHERE account_id = p_account AND order_id = p_order FOR UPDATE;
  IF FOUND THEN
    IF v_existing.status = 'restarted' THEN
      UPDATE public.order_manual_carrier_packaging
         SET status = 'packing', receipt_document_id = p_receipt_document,
             started_by = p_actor, started_at = clock_timestamp(), updated_at = clock_timestamp()
       WHERE account_id = p_account AND order_id = p_order;
      RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'packing');
    END IF;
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

-- Same contract as 20261222000006 plus: (1) a request key used in an earlier cycle is retired
-- (never reusable after a restart), (2) a sent dispatch superseded by a Supervisor restart no
-- longer blocks a deliberate new send. Everything else is unchanged.
CREATE OR REPLACE FUNCTION public.claim_manual_packaging_dispatch(
  p_account uuid, p_actor uuid, p_order uuid, p_request_key text,
  p_template_name text, p_template_language text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_existing public.order_manual_packaging_dispatches%ROWTYPE;
  v_open public.order_manual_packaging_dispatches%ROWTYPE;
  v_packaging_status text;
  v_new uuid;
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$'
     OR p_template_name IS NULL OR btrim(p_template_name)=''
     OR p_template_language IS NULL OR btrim(p_template_language)='' THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_request');
  END IF;
  PERFORM public.order_logistics_lock(p_order);
  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes m WHERE m.account_id=p_account
      AND m.order_id=p_order AND m.tracking_mode='manual'
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','manual_mode_required');
  END IF;
  SELECT p.status INTO v_packaging_status FROM public.order_manual_carrier_packaging p
    WHERE p.account_id=p_account AND p.order_id=p_order FOR UPDATE;
  IF v_packaging_status IS NULL THEN
    RETURN jsonb_build_object('ok',false,'reason','manual_packaging_not_started');
  END IF;

  SELECT * INTO v_existing FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND order_id=p_order AND request_key=p_request_key FOR UPDATE;
  IF FOUND THEN
    IF EXISTS (
      SELECT 1 FROM public.order_manual_packaging_restarts r
       WHERE r.account_id=p_account AND r.order_id=p_order AND r.created_at > v_existing.claimed_at
    ) THEN
      RETURN jsonb_build_object('ok',false,'reason','request_key_retired');
    END IF;
    IF v_existing.template_name<>p_template_name OR v_existing.template_language<>p_template_language THEN
      RETURN jsonb_build_object('ok',false,'reason','request_key_conflict');
    END IF;
    IF v_existing.status='sent' THEN
      RETURN jsonb_build_object('ok',true,'replay',true,'status','sent','dispatch_id',v_existing.id);
    END IF;
    IF v_existing.status IN ('claimed','sending','uncertain') THEN
      RETURN jsonb_build_object('ok',false,'reason','dispatch_open',
        'status',v_existing.status,'dispatch_id',v_existing.id);
    END IF;
  END IF;
  IF v_packaging_status<>'packing' THEN
    RETURN jsonb_build_object('ok',false,'reason','packaging_not_open');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_manual_packaging_dispatches d
    WHERE d.account_id=p_account AND d.order_id=p_order AND d.status='sent'
      AND NOT EXISTS (SELECT 1 FROM public.order_manual_packaging_dispatch_supersessions s WHERE s.dispatch_id=d.id)
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','already_sent');
  END IF;
  SELECT * INTO v_open FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain')
    FOR UPDATE;
  IF FOUND THEN
    RETURN jsonb_build_object('ok',false,'reason','dispatch_open',
      'status',v_open.status,'dispatch_id',v_open.id);
  END IF;
  IF v_existing.id IS NOT NULL THEN
    UPDATE public.order_manual_packaging_dispatches
      SET status='claimed',attempt=attempt+1,claimed_at=clock_timestamp(),
          sending_at=NULL,finished_at=NULL,error_code=NULL,resolution=NULL,
          resolved_by=NULL,resolved_at=NULL,message_row_id=NULL,wamid=NULL
      WHERE id=v_existing.id;
    RETURN jsonb_build_object('ok',true,'replay',false,'dispatch_id',v_existing.id,
      'attempt',v_existing.attempt+1);
  END IF;
  INSERT INTO public.order_manual_packaging_dispatches
    (account_id,order_id,request_key,template_name,template_language,actor_user_id)
  VALUES (p_account,p_order,p_request_key,p_template_name,p_template_language,p_actor)
  RETURNING id INTO v_new;
  RETURN jsonb_build_object('ok',true,'replay',false,'dispatch_id',v_new,'attempt',1);
END;
$$;
ALTER FUNCTION public.claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text)
 TO service_role;

-- Restart rules (all under the per-order advisory lock):
--  * Logistics or Supervisor, mandatory reason, manual mode, existing active cycle.
--  * Any claimed/sending/uncertain template dispatch blocks until reconciled.
--  * No confirmed template send: Logistics or Supervisor may restart.
--  * Procesado (a template WAS sent): Supervisor only, and the Supervisor must acknowledge that
--    the WhatsApp message is not retracted. The sent dispatch stays 'sent' and is only marked
--    superseded, so a new template is a deliberate, separate send.
--  * Finalizado: refused; the Supervisor must first use the existing reopen to Procesado.
--  * Idempotent per request key; keys are never reused across cycles (see claim function).
CREATE OR REPLACE FUNCTION public.restart_manual_carrier_packaging(
  p_account uuid, p_actor uuid, p_order uuid, p_request_key text, p_reason text,
  p_ack_sent boolean DEFAULT false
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
  v_sent uuid[];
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

  SELECT COALESCE(array_agg(d.id), '{}') INTO v_sent
    FROM public.order_manual_packaging_dispatches d
   WHERE d.account_id = p_account AND d.order_id = p_order AND d.status = 'sent'
     AND NOT EXISTS (SELECT 1 FROM public.order_manual_packaging_dispatch_supersessions s WHERE s.dispatch_id = d.id);

  IF v_row.status = 'finalized' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'reopen_required');
  END IF;
  SELECT p.operational_role INTO v_role FROM public.profiles p
   WHERE p.account_id = p_account AND p.user_id = p_actor;
  IF v_row.status = 'processed' OR cardinality(v_sent) > 0 THEN
    IF v_role IS DISTINCT FROM 'supervisor' THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'supervisor_review_required');
    END IF;
    IF p_ack_sent IS NOT TRUE THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'sent_acknowledgement_required');
    END IF;
  END IF;

  SELECT COALESCE(array_agg(e.id), '{}') INTO v_evidence
    FROM public.order_manual_packaging_evidence e
   WHERE e.account_id = p_account AND e.order_id = p_order;

  INSERT INTO public.order_manual_packaging_restarts
    (account_id, order_id, request_key, actor_user_id, actor_role, reason, from_status,
     prior_receipt_document_id, prior_started_by, prior_started_at,
     had_sent_message, superseded_dispatch_ids, historical_evidence_ids)
  VALUES (p_account, p_order, p_request_key, p_actor, v_role::text, v_reason, v_row.status,
     v_row.receipt_document_id, v_row.started_by, v_row.started_at,
     cardinality(v_sent) > 0, v_sent, v_evidence)
  RETURNING id INTO v_id;
  INSERT INTO public.order_manual_packaging_dispatch_supersessions (dispatch_id, restart_id, account_id, order_id)
    SELECT x, v_id, p_account, p_order FROM unnest(v_sent) AS x;
  UPDATE public.order_manual_carrier_packaging
     SET status = 'restarted', updated_at = clock_timestamp()
   WHERE account_id = p_account AND order_id = p_order;
  RETURN jsonb_build_object('ok', true, 'changed', true, 'status', 'restarted', 'restart_id', v_id,
    'had_sent_message', cardinality(v_sent) > 0);
END;
$$;
ALTER FUNCTION public.restart_manual_carrier_packaging(uuid, uuid, uuid, text, text, boolean) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.restart_manual_carrier_packaging(uuid, uuid, uuid, text, text, boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.restart_manual_carrier_packaging(uuid, uuid, uuid, text, text, boolean)
  TO service_role;

COMMENT ON TABLE public.order_manual_packaging_restarts IS
  'FIX-02: immutable audit of every manual packaging restart (who, when, why, prior receipt and photos). Photos and dispatches are kept.';

COMMIT;
