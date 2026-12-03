-- Otras agencias / status progression only. Isolated development migration.
-- No Shalom triggers, no external provider calls, no account flags enabled.
BEGIN;
ALTER TABLE public.order_manual_carrier_packaging
  DROP CONSTRAINT manual_carrier_packaging_status_check;
ALTER TABLE public.order_manual_carrier_packaging
  ADD CONSTRAINT manual_carrier_packaging_status_check
  CHECK (status IN ('packing','processed','in_transit','at_destination','finalized'));

ALTER TABLE public.order_manual_carrier_status_events
  DROP CONSTRAINT manual_carrier_status_events_transition_check;
ALTER TABLE public.order_manual_carrier_status_events
  ADD CONSTRAINT manual_carrier_status_events_transition_check CHECK (
    (from_status='processed' AND to_status='in_transit') OR
    (from_status='in_transit' AND to_status='at_destination') OR
    (from_status='at_destination' AND to_status='finalized') OR
    (from_status='finalized' AND to_status='processed')
  );

-- Keep existing RPC signature and grants; write endpoints remain OFF by default.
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
  IF p_action IS NULL OR p_action NOT IN ('mark_in_transit','mark_at_destination','finalize','reopen') THEN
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
    IF p_action='mark_in_transit' THEN
      v_to := 'in_transit';
      IF v_status<>'processed' AND v_status<>v_to THEN
        RETURN jsonb_build_object('ok',false,'reason','not_processed');
      END IF;
    ELSIF p_action='mark_at_destination' THEN
      v_to := 'at_destination';
      IF v_status<>'in_transit' AND v_status<>v_to THEN
        RETURN jsonb_build_object('ok',false,'reason','not_in_transit');
      END IF;
    ELSE
      v_to := 'finalized';
      IF v_status<>'at_destination' AND v_status<>v_to THEN
        RETURN jsonb_build_object('ok',false,'reason','not_at_destination');
      END IF;
    END IF;
    IF v_status=v_to THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status',v_status);
    END IF;
    -- Protect the entire manual progression with evidence of a confirmed
    -- packaging template, never infer sent from a request/claim.
    IF NOT EXISTS (
      SELECT 1 FROM public.order_manual_packaging_dispatches d
      WHERE d.account_id=p_account AND d.order_id=p_order AND d.status='sent'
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
