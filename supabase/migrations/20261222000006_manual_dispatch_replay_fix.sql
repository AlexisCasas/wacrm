-- WACRM: fix manual packaging dispatch replay once order is processed.
-- Only replaces MANUAL RPC. No changes to Shalom or its state machines.
BEGIN;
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

  -- IMPORTANT: check the exact request_key BEFORE rejecting processed/finalized.
  -- This returns the prior result and NEVER sends another WhatsApp message.
  SELECT * INTO v_existing FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND order_id=p_order AND request_key=p_request_key FOR UPDATE;
  IF FOUND THEN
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
    SELECT 1 FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND order_id=p_order AND status='sent'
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
COMMIT;
