-- OLVA / Other agencies: manual packaging confirmation WITHOUT any WhatsApp send.
-- New, separate RPC and append-only ledger. Existing Shalom / dispatch RPCs untouched.
BEGIN;

CREATE TABLE public.order_manual_packaging_confirmations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  evidence_id uuid NOT NULL,
  receipt_document_id uuid NOT NULL,
  cycle_started_at timestamptz NOT NULL,
  actor_user_id uuid NOT NULL,
  confirmed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT manual_packaging_confirmation_packaging_fk
    FOREIGN KEY (account_id, order_id)
    REFERENCES public.order_manual_carrier_packaging(account_id, order_id),
  CONSTRAINT manual_packaging_confirmation_evidence_fk
    FOREIGN KEY (evidence_id)
    REFERENCES public.order_manual_packaging_evidence(id),
  CONSTRAINT manual_packaging_confirmation_request_key_unique UNIQUE (account_id, request_key),
  CONSTRAINT manual_packaging_confirmation_cycle_unique UNIQUE (account_id, order_id, cycle_started_at)
);

ALTER TABLE public.order_manual_packaging_confirmations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_packaging_confirmations FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_manual_packaging_confirmations TO authenticated, service_role;
CREATE POLICY manual_packaging_confirmations_read ON public.order_manual_packaging_confirmations
  FOR SELECT USING (public.order_logistics_access(account_id));

CREATE OR REPLACE FUNCTION public.manual_packaging_confirmations_append_only()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  RAISE EXCEPTION 'manual_confirmation_immutable' USING ERRCODE='42501';
END;
$$;
ALTER FUNCTION public.manual_packaging_confirmations_append_only() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.manual_packaging_confirmations_append_only() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_manual_packaging_confirmations_immutable
  BEFORE UPDATE OR DELETE ON public.order_manual_packaging_confirmations
  FOR EACH ROW EXECUTE FUNCTION public.manual_packaging_confirmations_append_only();

CREATE OR REPLACE FUNCTION public.confirm_manual_carrier_packaging(
  p_account uuid, p_actor uuid, p_order uuid, p_evidence uuid, p_request_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_pack public.order_manual_carrier_packaging%ROWTYPE;
  v_prior public.order_manual_packaging_confirmations%ROWTYPE;
  v_id uuid;
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$'
     OR p_evidence IS NULL THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_request');
  END IF;
  -- Same advisory lock as start/restart/send: atomic status transition.
  PERFORM public.order_logistics_lock(p_order);
  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes m
    WHERE m.account_id=p_account AND m.order_id=p_order AND m.tracking_mode='manual'
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','manual_mode_required');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_shipments s
    WHERE s.account_id=p_account AND s.order_id=p_order
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','shalom_shipment_exists');
  END IF;

  SELECT * INTO v_prior FROM public.order_manual_packaging_confirmations c
    WHERE c.account_id=p_account AND c.request_key=p_request_key;
  IF FOUND THEN
    IF v_prior.order_id=p_order AND v_prior.evidence_id=p_evidence THEN
      RETURN jsonb_build_object('ok',true,'replay',true,'confirmation_id',v_prior.id);
    END IF;
    RETURN jsonb_build_object('ok',false,'reason','request_key_conflict');
  END IF;

  SELECT * INTO v_pack FROM public.order_manual_carrier_packaging p
    WHERE p.account_id=p_account AND p.order_id=p_order FOR UPDATE;
  IF NOT FOUND OR v_pack.status <> 'packing' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_packing');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_manual_carrier_documents d
    WHERE d.account_id=p_account AND d.order_id=p_order
      AND d.id=v_pack.receipt_document_id
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','manual_receipt_required');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_manual_packaging_evidence e
    WHERE e.id=p_evidence AND e.account_id=p_account AND e.order_id=p_order
      AND e.created_at >= v_pack.started_at
      AND e.mime_type IN ('image/jpeg','image/png')
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','current_cycle_photo_required');
  END IF;
  -- A previously uncertain WhatsApp send must be reconciled first; a confirmed
  -- send must never be silently relabelled as an internal-only confirmation.
  IF EXISTS (
    SELECT 1 FROM public.order_manual_packaging_dispatches d
    WHERE d.account_id=p_account AND d.order_id=p_order
      AND d.status IN ('claimed','sending','uncertain','sent')
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','dispatch_exists_or_unreconciled');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_manual_packaging_confirmations c
    WHERE c.account_id=p_account AND c.order_id=p_order
      AND c.cycle_started_at=v_pack.started_at
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','already_confirmed');
  END IF;

  INSERT INTO public.order_manual_packaging_confirmations
    (account_id,order_id,request_key,evidence_id,receipt_document_id,cycle_started_at,actor_user_id)
  VALUES
    (p_account,p_order,p_request_key,p_evidence,v_pack.receipt_document_id,v_pack.started_at,p_actor)
  RETURNING id INTO v_id;

  UPDATE public.order_manual_carrier_packaging
    SET status='processed', updated_at=clock_timestamp()
    WHERE account_id=p_account AND order_id=p_order AND status='packing';
  IF NOT FOUND THEN RAISE EXCEPTION 'manual_packaging_transition_failed' USING ERRCODE='22023'; END IF;

  RETURN jsonb_build_object('ok',true,'replay',false,'confirmation_id',v_id,'status','processed');
END;
$$;
ALTER FUNCTION public.confirm_manual_carrier_packaging(uuid,uuid,uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.confirm_manual_carrier_packaging(uuid,uuid,uuid,uuid,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_manual_carrier_packaging(uuid,uuid,uuid,uuid,text)
  TO service_role;
COMMIT;
