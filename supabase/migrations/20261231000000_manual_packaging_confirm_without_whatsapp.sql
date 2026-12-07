-- OLVA / Other agencies: manual packaging confirmation WITHOUT any WhatsApp send.
-- New, separate RPC and append-only ledger. Existing Shalom / dispatch RPCs untouched.
-- No duplicate photo upload: confirmation records operator attestation for chat photo.
BEGIN;

CREATE TABLE public.order_manual_packaging_confirmations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  evidence_id uuid,
  receipt_document_id uuid NOT NULL,
  cycle_started_at timestamptz NOT NULL,
  actor_user_id uuid NOT NULL,
  confirmed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  confirmation_method text NOT NULL DEFAULT 'chat_photo_attested'
    CHECK (confirmation_method = 'chat_photo_attested'),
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
-- service_role keeps SELECT only: rows are written exclusively by the SECURITY DEFINER RPC below,
-- so a confirmation row is proof that every check ran (finalize relies on it).
REVOKE ALL ON public.order_manual_packaging_confirmations FROM PUBLIC, anon, authenticated, service_role;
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
  IF p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}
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
    IF v_prior.order_id=p_order AND v_prior.evidence_id IS NULL THEN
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
  -- Photo sent separately via chat: this is the operator's attestation only.
  -- No automatic WhatsApp call, media upload, or delivery verification.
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
-- Finalize accepts the internal confirmation. Same signature as 20261222000016; everything else is unchanged.
CREATE OR REPLACE FUNCTION public.transition_manual_carrier_status(
  p_account uuid,p_actor uuid,p_order uuid,p_action text,p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_status text;
  v_role public.operational_role_enum;
  v_to text;
  v_reason text := nullif(btrim(p_reason),'');
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF p_action IS NULL OR p_action NOT IN ('finalize','reopen') THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_action');
  END IF;
  PERFORM public.order_logistics_lock(p_order);
  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
    WHERE tm.account_id=p_account AND tm.order_id=p_order AND tm.tracking_mode='manual'
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','manual_mode_required');
  END IF;
  SELECT p.status INTO v_status FROM public.order_manual_carrier_packaging p
    WHERE p.account_id=p_account AND p.order_id=p_order FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;

  IF p_action='reopen' THEN
    SELECT operational_role INTO v_role FROM public.profiles
      WHERE account_id=p_account AND user_id=p_actor;
    IF v_role IS DISTINCT FROM 'supervisor' THEN
      RAISE EXCEPTION 'supervisor_required' USING ERRCODE='42501';
    END IF;
    IF v_status='processed' THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status',v_status);
    END IF;
    IF v_status<>'finalized' THEN RETURN jsonb_build_object('ok',false,'reason','not_finalized'); END IF;
    IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
      RETURN jsonb_build_object('ok',false,'reason','reason_required');
    END IF;
    v_to := 'processed';
  ELSE
    v_to := 'finalized';
    IF v_status<>'processed' AND v_status<>v_to THEN
      RETURN jsonb_build_object('ok',false,'reason','not_processed');
    END IF;
    IF v_status=v_to THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status',v_status);
    END IF;
    -- Evidence that packaging was really completed: a confirmed template (as before,
    -- never inferred from a request/claim) OR the internal confirmation of the
    -- CURRENT packaging cycle. A confirmation of an earlier cycle does not count.
    IF NOT EXISTS (
      SELECT 1 FROM public.order_manual_packaging_dispatches d
      WHERE d.account_id=p_account AND d.order_id=p_order AND d.status='sent'
    ) AND NOT EXISTS (
      SELECT 1 FROM public.order_manual_packaging_confirmations c
      JOIN public.order_manual_carrier_packaging p
        ON p.account_id=c.account_id AND p.order_id=c.order_id AND p.started_at=c.cycle_started_at
      WHERE c.account_id=p_account AND c.order_id=p_order
    ) THEN
      RETURN jsonb_build_object('ok',false,'reason','confirmed_template_required');
    END IF;
    v_reason := null;
  END IF;

  UPDATE public.order_manual_carrier_packaging
    SET status=v_to,updated_at=clock_timestamp()
    WHERE account_id=p_account AND order_id=p_order;
  INSERT INTO public.order_manual_carrier_status_events
    (account_id,order_id,from_status,to_status,actor_user_id,reason)
  VALUES (p_account,p_order,v_status,v_to,p_actor,v_reason);
  RETURN jsonb_build_object('ok',true,'changed',true,'status',v_to);
END;
$$;
ALTER FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)
 TO service_role;
COMMIT;

     OR p_evidence IS NOT NULL THEN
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
-- Finalize accepts the internal confirmation. Same signature as 20261222000016; everything else is unchanged.
CREATE OR REPLACE FUNCTION public.transition_manual_carrier_status(
  p_account uuid,p_actor uuid,p_order uuid,p_action text,p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_status text;
  v_role public.operational_role_enum;
  v_to text;
  v_reason text := nullif(btrim(p_reason),'');
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF p_action IS NULL OR p_action NOT IN ('finalize','reopen') THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_action');
  END IF;
  PERFORM public.order_logistics_lock(p_order);
  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
    WHERE tm.account_id=p_account AND tm.order_id=p_order AND tm.tracking_mode='manual'
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','manual_mode_required');
  END IF;
  SELECT p.status INTO v_status FROM public.order_manual_carrier_packaging p
    WHERE p.account_id=p_account AND p.order_id=p_order FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;

  IF p_action='reopen' THEN
    SELECT operational_role INTO v_role FROM public.profiles
      WHERE account_id=p_account AND user_id=p_actor;
    IF v_role IS DISTINCT FROM 'supervisor' THEN
      RAISE EXCEPTION 'supervisor_required' USING ERRCODE='42501';
    END IF;
    IF v_status='processed' THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status',v_status);
    END IF;
    IF v_status<>'finalized' THEN RETURN jsonb_build_object('ok',false,'reason','not_finalized'); END IF;
    IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
      RETURN jsonb_build_object('ok',false,'reason','reason_required');
    END IF;
    v_to := 'processed';
  ELSE
    v_to := 'finalized';
    IF v_status<>'processed' AND v_status<>v_to THEN
      RETURN jsonb_build_object('ok',false,'reason','not_processed');
    END IF;
    IF v_status=v_to THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status',v_status);
    END IF;
    -- Evidence that packaging was really completed: a confirmed template (as before,
    -- never inferred from a request/claim) OR the internal confirmation of the
    -- CURRENT packaging cycle. A confirmation of an earlier cycle does not count.
    IF NOT EXISTS (
      SELECT 1 FROM public.order_manual_packaging_dispatches d
      WHERE d.account_id=p_account AND d.order_id=p_order AND d.status='sent'
    ) AND NOT EXISTS (
      SELECT 1 FROM public.order_manual_packaging_confirmations c
      JOIN public.order_manual_carrier_packaging p
        ON p.account_id=c.account_id AND p.order_id=c.order_id AND p.started_at=c.cycle_started_at
      WHERE c.account_id=p_account AND c.order_id=p_order
    ) THEN
      RETURN jsonb_build_object('ok',false,'reason','confirmed_template_required');
    END IF;
    v_reason := null;
  END IF;

  UPDATE public.order_manual_carrier_packaging
    SET status=v_to,updated_at=clock_timestamp()
    WHERE account_id=p_account AND order_id=p_order;
  INSERT INTO public.order_manual_carrier_status_events
    (account_id,order_id,from_status,to_status,actor_user_id,reason)
  VALUES (p_account,p_order,v_status,v_to,p_actor,v_reason);
  RETURN jsonb_build_object('ok',true,'changed',true,'status',v_to);
END;
$$;
ALTER FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)
 TO service_role;
COMMIT;
