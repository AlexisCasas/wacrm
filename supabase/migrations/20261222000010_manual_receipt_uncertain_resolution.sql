-- WACRM / Otras agencias: human reconciliation for uncertain receipt sends.
-- No Shalom or payment changes. No automatic resend. Unapplied local-QA-only migration.
BEGIN;
CREATE OR REPLACE FUNCTION public.resolve_manual_carrier_receipt_send(
 p_account uuid, p_actor uuid, p_order uuid, p_dispatch uuid,
 p_resolution text, p_reason text, p_wamid text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
 v_reason text := NULLIF(btrim(p_reason),'');
 v_wamid text := NULLIF(btrim(p_wamid),'');
BEGIN
 PERFORM public.order_logistics_actor(p_account,p_actor);
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF p_resolution IS NULL OR p_resolution NOT IN ('confirmed_sent','confirmed_not_sent') THEN
  RETURN jsonb_build_object('ok',false,'reason','invalid_resolution');
 END IF;
 IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
  RETURN jsonb_build_object('ok',false,'reason','reason_required');
 END IF;
 IF p_resolution='confirmed_sent' AND (v_wamid IS NULL OR char_length(v_wamid)>200) THEN
  RETURN jsonb_build_object('ok',false,'reason','wamid_required');
 END IF;
 PERFORM public.order_logistics_lock(p_order);
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE id=p_dispatch AND account_id=p_account AND order_id=p_order FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 IF v_row.resolution=p_resolution THEN
  RETURN jsonb_build_object('ok',true,'changed',false,'status',v_row.status);
 END IF;
 IF v_row.status<>'uncertain' THEN
  RETURN jsonb_build_object('ok',false,'reason','not_uncertain','status',v_row.status);
 END IF;
 UPDATE public.order_manual_carrier_receipt_dispatches
 SET status=CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END,
     resolution=p_resolution, resolved_by=p_actor, resolved_at=clock_timestamp(),
     finished_at=clock_timestamp(),
     wamid=CASE WHEN p_resolution='confirmed_sent' THEN v_wamid ELSE NULL END,
     error_code=CASE WHEN p_resolution='confirmed_not_sent' THEN 'confirmed_not_sent' ELSE NULL END
 WHERE id=v_row.id;
 -- Separate audit record: do not overwrite human resolution reason or include PII.
 INSERT INTO public.order_manual_carrier_receipt_resolution_events
 (account_id,order_id,dispatch_id,actor_user_id,resolution,reason)
 VALUES (p_account,p_order,p_dispatch,p_actor,p_resolution,v_reason);
 RETURN jsonb_build_object('ok',true,'changed',true,
    'status',CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END);
END;
$$;

CREATE TABLE IF NOT EXISTS public.order_manual_carrier_receipt_resolution_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 account_id uuid NOT NULL,
 order_id uuid NOT NULL,
 dispatch_id uuid NOT NULL REFERENCES public.order_manual_carrier_receipt_dispatches(id),
 actor_user_id uuid NOT NULL,
 resolution text NOT NULL CHECK(resolution IN ('confirmed_sent','confirmed_not_sent')),
 reason text NOT NULL CHECK(btrim(reason)<>'' AND char_length(reason)<=500),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 CONSTRAINT manual_receipt_resolution_order_fk FOREIGN KEY(order_id,account_id)
   REFERENCES public.order_confirmations(id,account_id)
);
CREATE INDEX IF NOT EXISTS manual_receipt_resolution_events_dispatch_idx
 ON public.order_manual_carrier_receipt_resolution_events(account_id,dispatch_id,created_at DESC);
ALTER TABLE public.order_manual_carrier_receipt_resolution_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_carrier_receipt_resolution_events FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.order_manual_carrier_receipt_resolution_events TO authenticated,service_role;
CREATE POLICY manual_receipt_resolution_events_read ON public.order_manual_carrier_receipt_resolution_events
 FOR SELECT USING(public.order_logistics_access(account_id));
ALTER FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text)
 TO service_role;
COMMIT;
