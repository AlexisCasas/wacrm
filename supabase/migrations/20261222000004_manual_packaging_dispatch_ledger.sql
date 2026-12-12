-- WACRM | Manual carrier packaging dispatch ledger (isolated foundation).
-- Does NOT send WhatsApp, transition states, modify Shalom or touch financials.
-- Isolated local QA ONLY. Must not deploy or enable without full functional checks.
BEGIN;

CREATE TABLE IF NOT EXISTS public.order_manual_packaging_dispatches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  request_key text NOT NULL,
  status text NOT NULL DEFAULT 'claimed',
  attempt integer NOT NULL DEFAULT 1,
  template_name text NOT NULL,
  template_language text NOT NULL,
  actor_user_id uuid NOT NULL,
  claimed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  sending_at timestamptz,
  finished_at timestamptz,
  message_row_id uuid REFERENCES public.messages(id) ON DELETE SET NULL,
  wamid text,
  error_code text,
  resolution text,
  resolved_by uuid,
  resolved_at timestamptz,
  CONSTRAINT manual_packaging_dispatches_packaging_fk
    FOREIGN KEY (account_id, order_id)
      REFERENCES public.order_manual_carrier_packaging(account_id, order_id),
  CONSTRAINT manual_packaging_dispatches_key_unique UNIQUE (account_id, order_id, request_key),
  CONSTRAINT manual_packaging_dispatches_key_check CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  CONSTRAINT manual_packaging_dispatches_status_check CHECK
    (status IN ('claimed','sending','sent','failed','uncertain')),
  CONSTRAINT manual_packaging_dispatches_attempt_check CHECK (attempt >= 1),
  CONSTRAINT manual_packaging_dispatches_template_check CHECK
    (btrim(template_name) <> '' AND btrim(template_language) <> ''),
  CONSTRAINT manual_packaging_dispatches_sent_check CHECK
    (status <> 'sent' OR (wamid IS NOT NULL AND btrim(wamid) <> '') OR resolution = 'confirmed_sent'),
  CONSTRAINT manual_packaging_dispatches_resolution_check CHECK
    (resolution IS NULL OR resolution IN ('confirmed_sent','confirmed_not_sent')),
  CONSTRAINT manual_packaging_dispatches_error_check CHECK
    (error_code IS NULL OR error_code ~ '^[a-z0-9_]{1,40}$')
);
CREATE UNIQUE INDEX IF NOT EXISTS manual_packaging_dispatches_one_open
  ON public.order_manual_packaging_dispatches(order_id)
  WHERE status IN ('claimed','sending','uncertain');
CREATE UNIQUE INDEX IF NOT EXISTS manual_packaging_dispatches_wamid_unique
  ON public.order_manual_packaging_dispatches(wamid) WHERE wamid IS NOT NULL;

ALTER TABLE public.order_manual_packaging_dispatches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_packaging_dispatches FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_manual_packaging_dispatches TO authenticated, service_role;
CREATE POLICY manual_packaging_dispatches_read ON public.order_manual_packaging_dispatches
  FOR SELECT USING (public.order_logistics_access(account_id));

-- Claim only. No external side effects. Actor, order and manual configuration
-- are checked again inside the DB. Same advisory lock used by manual packaging.
CREATE OR REPLACE FUNCTION public.claim_manual_packaging_dispatch(
  p_account uuid, p_actor uuid, p_order uuid, p_request_key text,
  p_template_name text, p_template_language text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_existing public.order_manual_packaging_dispatches%ROWTYPE;
  v_open public.order_manual_packaging_dispatches%ROWTYPE;
  v_new uuid;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  IF p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$'
    OR p_template_name IS NULL OR btrim(p_template_name) = ''
    OR p_template_language IS NULL OR btrim(p_template_language) = '' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_request');
  END IF;
  PERFORM public.order_logistics_lock(p_order);

  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes m
    WHERE m.account_id = p_account AND m.order_id = p_order AND m.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_mode_required');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_manual_carrier_packaging p
    WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'packing'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_packaging_not_started');
  END IF;

  SELECT * INTO v_existing FROM public.order_manual_packaging_dispatches
  WHERE account_id = p_account AND order_id = p_order AND request_key = p_request_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.template_name <> p_template_name OR v_existing.template_language <> p_template_language THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'request_key_conflict');
    END IF;
    IF v_existing.status = 'sent' THEN
      RETURN jsonb_build_object('ok', true, 'replay', true, 'status', 'sent', 'dispatch_id', v_existing.id);
    END IF;
    IF v_existing.status IN ('sending','claimed','uncertain') THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'dispatch_open', 'status', v_existing.status, 'dispatch_id', v_existing.id);
    END IF;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_manual_packaging_dispatches
    WHERE account_id = p_account AND order_id = p_order AND status = 'sent'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'already_sent');
  END IF;
  SELECT * INTO v_open FROM public.order_manual_packaging_dispatches
  WHERE account_id = p_account AND order_id = p_order AND status IN ('claimed','sending','uncertain')
  FOR UPDATE;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'dispatch_open', 'status', v_open.status, 'dispatch_id', v_open.id);
  END IF;
  IF v_existing.id IS NOT NULL THEN
    UPDATE public.order_manual_packaging_dispatches
       SET status='claimed', attempt=attempt+1, claimed_at=clock_timestamp(),
           sending_at=NULL, finished_at=NULL, error_code=NULL, resolution=NULL,
           resolved_by=NULL, resolved_at=NULL, message_row_id=NULL, wamid=NULL
     WHERE id=v_existing.id;
    RETURN jsonb_build_object('ok', true, 'replay', false, 'dispatch_id', v_existing.id, 'attempt', v_existing.attempt+1);
  END IF;
  INSERT INTO public.order_manual_packaging_dispatches
    (account_id, order_id, request_key, template_name, template_language, actor_user_id)
  VALUES (p_account, p_order, p_request_key, p_template_name, p_template_language, p_actor)
  RETURNING id INTO v_new;
  RETURN jsonb_build_object('ok', true, 'replay', false, 'dispatch_id', v_new, 'attempt', 1);
END;
$$;
ALTER FUNCTION public.claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text)
  TO service_role;

-- Subsequent increments must implement mark-sending, finalization, uncertain
-- resolution and *only then* invoke the existing WhatsApp service.
COMMIT;
