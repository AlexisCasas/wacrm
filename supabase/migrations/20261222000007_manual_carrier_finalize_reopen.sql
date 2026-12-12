-- WACRM Otras agencias: processed -> finalized; supervisor-only reopen.
-- Changes only manual packaging table constraint and NEW manual RPCs.
-- No Shalom, voucher, payment, OCR or existing order_logistics changes.
BEGIN;
ALTER TABLE public.order_manual_carrier_packaging
  DROP CONSTRAINT IF EXISTS manual_carrier_packaging_status_check;
ALTER TABLE public.order_manual_carrier_packaging
  ADD CONSTRAINT manual_carrier_packaging_status_check
  CHECK(status IN ('packing','processed','finalized'));

CREATE TABLE IF NOT EXISTS public.order_manual_carrier_status_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  from_status text NOT NULL,
  to_status text NOT NULL,
  actor_user_id uuid NOT NULL,
  reason text,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT manual_carrier_status_events_order_fk FOREIGN KEY(account_id,order_id)
    REFERENCES public.order_manual_carrier_packaging(account_id,order_id),
  CONSTRAINT manual_carrier_status_events_transition_check CHECK (
    (from_status='processed' AND to_status='finalized') OR
    (from_status='finalized' AND to_status='processed')
  ),
  CONSTRAINT manual_carrier_status_events_reason_check CHECK
    (reason IS NULL OR (char_length(reason)<=500 AND btrim(reason) <> ''))
);
CREATE INDEX IF NOT EXISTS manual_carrier_status_events_order_idx
 ON public.order_manual_carrier_status_events(account_id,order_id,created_at DESC);
ALTER TABLE public.order_manual_carrier_status_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_carrier_status_events FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.order_manual_carrier_status_events TO authenticated,service_role;
CREATE POLICY manual_carrier_status_events_read ON public.order_manual_carrier_status_events
 FOR SELECT USING(public.order_logistics_access(account_id));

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
  IF p_action NOT IN ('finalize','reopen') OR p_action IS NULL THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_action');
  END IF;
  PERFORM public.order_logistics_lock(p_order);
  SELECT p.status INTO v_status FROM public.order_manual_carrier_packaging p
    WHERE p.account_id=p_account AND p.order_id=p_order FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
  IF p_action='finalize' THEN
    IF v_status='finalized' THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status','finalized');
    END IF;
    IF v_status<>'processed' THEN
      RETURN jsonb_build_object('ok',false,'reason','not_processed');
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.order_manual_packaging_dispatches d
      WHERE d.account_id=p_account AND d.order_id=p_order AND d.status='sent'
    ) THEN
      RETURN jsonb_build_object('ok',false,'reason','confirmed_template_required');
    END IF;
    v_to := 'finalized';
    v_reason := null;
  ELSE
    SELECT operational_role INTO v_role FROM public.profiles
      WHERE account_id=p_account AND user_id=p_actor;
    IF v_role IS DISTINCT FROM 'supervisor' THEN
      RAISE EXCEPTION 'supervisor_required' USING ERRCODE='42501';
    END IF;
    IF v_status='processed' THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status','processed');
    END IF;
    IF v_status<>'finalized' THEN
      RETURN jsonb_build_object('ok',false,'reason','not_finalized');
    END IF;
    IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
      RETURN jsonb_build_object('ok',false,'reason','reason_required');
    END IF;
    v_to := 'processed';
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
