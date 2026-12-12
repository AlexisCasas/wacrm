-- WACRM / Otras agencias: cancel an abandoned PRE-SEND claim.
-- State 'claimed' means mark_sending never succeeded. This is not a Meta
-- delivery result. No automatic retries, timer, WhatsApp, or Shalom changes.
-- Not for production until local QA and explicit approval.
BEGIN;
CREATE TABLE IF NOT EXISTS public.order_manual_receipt_claim_cancellations (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 account_id uuid NOT NULL,
 order_id uuid NOT NULL,
 dispatch_id uuid NOT NULL REFERENCES public.order_manual_carrier_receipt_dispatches(id),
 actor_user_id uuid NOT NULL,
 reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 500 AND btrim(reason)<>''),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 CONSTRAINT manual_receipt_claim_cancel_order_fk FOREIGN KEY (order_id,account_id)
   REFERENCES public.order_confirmations(id,account_id),
 CONSTRAINT manual_receipt_claim_cancel_once UNIQUE(account_id,dispatch_id)
);
CREATE INDEX IF NOT EXISTS manual_receipt_claim_cancel_by_order
 ON public.order_manual_receipt_claim_cancellations(account_id,order_id,created_at DESC);
ALTER TABLE public.order_manual_receipt_claim_cancellations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_receipt_claim_cancellations FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.order_manual_receipt_claim_cancellations TO authenticated,service_role;
CREATE POLICY manual_receipt_claim_cancel_read ON public.order_manual_receipt_claim_cancellations
 FOR SELECT USING(public.order_logistics_access(account_id));

CREATE OR REPLACE FUNCTION public.cancel_abandoned_manual_receipt_claim(
 p_account uuid,p_actor uuid,p_order uuid,p_dispatch uuid,p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
 v_reason text := NULLIF(btrim(p_reason),'');
BEGIN
 PERFORM public.order_logistics_actor(p_account,p_actor);
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
   RETURN jsonb_build_object('ok',false,'reason','reason_required');
 END IF;
 PERFORM public.order_logistics_lock(p_order);
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE account_id=p_account AND order_id=p_order AND id=p_dispatch FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 IF v_row.status='failed' AND v_row.error_code='abandoned_claim'
   AND EXISTS (SELECT 1 FROM public.order_manual_receipt_claim_cancellations
     WHERE account_id=p_account AND dispatch_id=p_dispatch) THEN
   RETURN jsonb_build_object('ok',true,'changed',false,'status','failed');
 END IF;
 IF v_row.status<>'claimed' THEN
   RETURN jsonb_build_object('ok',false,'reason','not_claimed','status',v_row.status);
 END IF;
 -- A short grace period prevents cancelling a legitimate in-progress
 -- local transition. This does NOT imply delivery or non-delivery.
 IF v_row.claimed_at > clock_timestamp()-interval '5 minutes' THEN
   RETURN jsonb_build_object('ok',false,'reason','not_stale');
 END IF;
 UPDATE public.order_manual_carrier_receipt_dispatches
   SET status='failed',error_code='abandoned_claim',finished_at=clock_timestamp()
 WHERE id=v_row.id AND status='claimed';
 IF NOT FOUND THEN
   RETURN jsonb_build_object('ok',false,'reason','claim_changed');
 END IF;
 INSERT INTO public.order_manual_receipt_claim_cancellations
  (account_id,order_id,dispatch_id,actor_user_id,reason)
 VALUES(p_account,p_order,p_dispatch,p_actor,v_reason);
 RETURN jsonb_build_object('ok',true,'changed',true,'status','failed');
END;
$$;
ALTER FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text)
 TO service_role;
COMMIT;
