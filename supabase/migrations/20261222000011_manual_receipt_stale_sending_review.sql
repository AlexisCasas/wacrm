-- WACRM / Otras agencias: safely flag interrupted media delivery for HUMAN review.
-- No timer, no cron, no auto resend. Only an explicitly invoked logistics RPC.
-- Existing Shalom, OCR, voucher and financial paths are untouched.
-- Unapplied migration: isolated PostgreSQL QA required.
BEGIN;

CREATE TABLE IF NOT EXISTS public.order_manual_receipt_interruption_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  dispatch_id uuid NOT NULL REFERENCES public.order_manual_carrier_receipt_dispatches(id),
  actor_user_id uuid NOT NULL,
  prior_status text NOT NULL CHECK(prior_status='sending'),
  new_status text NOT NULL CHECK(new_status='uncertain'),
  reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 500 AND btrim(reason)<>''),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT manual_receipt_interruption_order_fk FOREIGN KEY(order_id,account_id)
    REFERENCES public.order_confirmations(id,account_id)
);
CREATE INDEX IF NOT EXISTS manual_receipt_interruption_by_dispatch
  ON public.order_manual_receipt_interruption_events(account_id,dispatch_id,created_at DESC);
ALTER TABLE public.order_manual_receipt_interruption_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_receipt_interruption_events FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.order_manual_receipt_interruption_events TO authenticated,service_role;
CREATE POLICY manual_receipt_interruption_read ON public.order_manual_receipt_interruption_events
  FOR SELECT USING(public.order_logistics_access(account_id));

CREATE OR REPLACE FUNCTION public.flag_stale_manual_receipt_for_review(
  p_account uuid,
  p_actor uuid,
  p_order uuid,
  p_dispatch uuid,
  p_reason text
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
  SELECT * INTO v_row
    FROM public.order_manual_carrier_receipt_dispatches
   WHERE account_id=p_account AND order_id=p_order AND id=p_dispatch
   FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
  IF v_row.status='uncertain' AND EXISTS (
    SELECT 1 FROM public.order_manual_receipt_interruption_events e
     WHERE e.account_id=p_account AND e.order_id=p_order AND e.dispatch_id=p_dispatch
  ) THEN
    RETURN jsonb_build_object('ok',true,'changed',false,'status','uncertain');
  END IF;
  IF v_row.status<>'sending' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_sending','status',v_row.status);
  END IF;
  -- Five minutes is only a review eligibility threshold, NOT proof of delivery.
  -- If the sender or provider is still active, review must NOT assert non-delivery.
  IF v_row.sending_at IS NULL OR v_row.sending_at > clock_timestamp()-interval '5 minutes' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_stale');
  END IF;
  UPDATE public.order_manual_carrier_receipt_dispatches
     SET status='uncertain', error_code='interrupted_send',
         finished_at=clock_timestamp()
   WHERE id=v_row.id;
  INSERT INTO public.order_manual_receipt_interruption_events
    (account_id,order_id,dispatch_id,actor_user_id,prior_status,new_status,reason)
  VALUES (p_account,p_order,p_dispatch,p_actor,'sending','uncertain',v_reason);
  RETURN jsonb_build_object('ok',true,'changed',true,'status','uncertain');
END;
$$;
ALTER FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text)
  TO service_role;

COMMIT;
