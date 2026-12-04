-- WACRM / Otras agencias: independent transport receipt delivery ledger.
-- Additive; NEVER changes payment vouchers, Shalom, OCR or existing dispatch RPCs.
-- GitHub only. Requires isolated local PostgreSQL QA before ANY deployment.
BEGIN;
CREATE TABLE IF NOT EXISTS public.order_manual_carrier_receipt_dispatches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  document_id uuid NOT NULL REFERENCES public.order_manual_carrier_documents(id),
  request_key text NOT NULL,
  actor_user_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'claimed',
  claimed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  sending_at timestamptz,
  finished_at timestamptz,
  message_row_id uuid REFERENCES public.messages(id) ON DELETE SET NULL,
  wamid text,
  error_code text,
  resolution text,
  resolved_by uuid,
  resolved_at timestamptz,
  CONSTRAINT manual_carrier_receipt_dispatch_order_fk FOREIGN KEY(order_id,account_id)
    REFERENCES public.order_confirmations(id,account_id) ON DELETE CASCADE,
  CONSTRAINT manual_carrier_receipt_dispatch_key_unique UNIQUE(account_id,order_id,request_key),
  CONSTRAINT manual_carrier_receipt_dispatch_status_check CHECK(status IN ('claimed','sending','sent','failed','uncertain')),
  CONSTRAINT manual_carrier_receipt_dispatch_key_check CHECK(request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  CONSTRAINT manual_carrier_receipt_dispatch_error_check CHECK(error_code IS NULL OR error_code ~ '^[a-z0-9_]{1,40}$'),
  CONSTRAINT manual_carrier_receipt_dispatch_sent_check CHECK(status <> 'sent' OR
    (wamid IS NOT NULL AND btrim(wamid) <> '') OR resolution='confirmed_sent'),
  CONSTRAINT manual_carrier_receipt_dispatch_resolution_check CHECK(
    resolution IS NULL OR resolution IN ('confirmed_sent','confirmed_not_sent'))
);
CREATE UNIQUE INDEX IF NOT EXISTS manual_carrier_receipt_one_open
 ON public.order_manual_carrier_receipt_dispatches(account_id,document_id)
 WHERE status IN ('claimed','sending','uncertain');
CREATE UNIQUE INDEX IF NOT EXISTS manual_carrier_receipt_wamid_unique
 ON public.order_manual_carrier_receipt_dispatches(wamid) WHERE wamid IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS manual_carrier_receipt_one_sent
 ON public.order_manual_carrier_receipt_dispatches(account_id,document_id) WHERE status='sent';
ALTER TABLE public.order_manual_carrier_receipt_dispatches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_carrier_receipt_dispatches FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.order_manual_carrier_receipt_dispatches TO authenticated,service_role;
CREATE POLICY manual_carrier_receipt_dispatch_read ON public.order_manual_carrier_receipt_dispatches
 FOR SELECT USING(public.order_logistics_access(account_id));

CREATE OR REPLACE FUNCTION public.claim_manual_carrier_receipt_send(
 p_account uuid,p_actor uuid,p_order uuid,p_document uuid,p_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
  v_id uuid;
BEGIN
 PERFORM public.order_logistics_actor(p_account,p_actor);
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9._:-]{1,100}$' THEN
  RETURN jsonb_build_object('ok',false,'reason','invalid_key');
 END IF;
 PERFORM public.order_logistics_lock(p_order);
 IF NOT EXISTS(SELECT 1 FROM public.order_tracking_modes m
  WHERE m.account_id=p_account AND m.order_id=p_order AND m.tracking_mode='manual') THEN
  RETURN jsonb_build_object('ok',false,'reason','manual_mode_required');
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.order_manual_carrier_documents d
  WHERE d.id=p_document AND d.account_id=p_account AND d.order_id=p_order) THEN
  RETURN jsonb_build_object('ok',false,'reason','document_not_found');
 END IF;
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE account_id=p_account AND order_id=p_order AND request_key=p_key FOR UPDATE;
 IF FOUND THEN
  IF v_row.document_id IS DISTINCT FROM p_document THEN
   RETURN jsonb_build_object('ok',false,'reason','request_key_conflict');
  END IF;
  IF v_row.status='sent' THEN
   RETURN jsonb_build_object('ok',true,'replay',true,'dispatch_id',v_row.id,'status','sent');
  END IF;
  IF v_row.status IN ('claimed','sending','uncertain') THEN
   RETURN jsonb_build_object('ok',false,'reason','dispatch_open','dispatch_id',v_row.id,'status',v_row.status);
  END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_manual_carrier_receipt_dispatches
   WHERE account_id=p_account AND document_id=p_document AND status='sent') THEN
  RETURN jsonb_build_object('ok',false,'reason','document_already_sent');
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_manual_carrier_receipt_dispatches
   WHERE account_id=p_account AND document_id=p_document
    AND status IN ('claimed','sending','uncertain')) THEN
  RETURN jsonb_build_object('ok',false,'reason','dispatch_open');
 END IF;
 IF v_row.id IS NOT NULL THEN
  UPDATE public.order_manual_carrier_receipt_dispatches SET
   status='claimed',claimed_at=clock_timestamp(),sending_at=NULL,
   finished_at=NULL,error_code=NULL,wamid=NULL,message_row_id=NULL,
   resolution=NULL,resolved_by=NULL,resolved_at=NULL WHERE id=v_row.id;
  RETURN jsonb_build_object('ok',true,'replay',false,'dispatch_id',v_row.id);
 END IF;
 INSERT INTO public.order_manual_carrier_receipt_dispatches
  (account_id,order_id,document_id,request_key,actor_user_id)
 VALUES (p_account,p_order,p_document,p_key,p_actor) RETURNING id INTO v_id;
 RETURN jsonb_build_object('ok',true,'replay',false,'dispatch_id',v_id);
END;
$$;
ALTER FUNCTION public.claim_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text) TO service_role;

CREATE OR REPLACE FUNCTION public.mark_manual_carrier_receipt_sending(
 p_account uuid,p_actor uuid,p_dispatch uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
BEGIN
 PERFORM public.order_logistics_actor(p_account,p_actor);
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE account_id=p_account AND id=p_dispatch;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 PERFORM public.order_logistics_lock(v_row.order_id);
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE id=p_dispatch AND account_id=p_account FOR UPDATE;
 IF v_row.status<>'claimed' THEN RETURN jsonb_build_object('ok',false,'reason','not_claimed'); END IF;
 UPDATE public.order_manual_carrier_receipt_dispatches
  SET status='sending',sending_at=clock_timestamp() WHERE id=p_dispatch;
 RETURN jsonb_build_object('ok',true);
END;
$$;
ALTER FUNCTION public.mark_manual_carrier_receipt_sending(uuid,uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.mark_manual_carrier_receipt_sending(uuid,uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.mark_manual_carrier_receipt_sending(uuid,uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.finish_manual_carrier_receipt_send(
 p_account uuid,p_actor uuid,p_dispatch uuid,p_outcome text,
 p_wamid text DEFAULT NULL,p_message_id uuid DEFAULT NULL,p_error_code text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
BEGIN
 PERFORM public.order_logistics_actor(p_account,p_actor);
 IF p_outcome IS NULL OR p_outcome NOT IN ('sent','failed','uncertain') THEN
  RETURN jsonb_build_object('ok',false,'reason','invalid_outcome');
 END IF;
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE id=p_dispatch AND account_id=p_account;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 PERFORM public.order_logistics_lock(v_row.order_id);
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE id=p_dispatch AND account_id=p_account FOR UPDATE;
 IF v_row.status=p_outcome THEN RETURN jsonb_build_object('ok',true,'changed',false,'status',v_row.status); END IF;
 IF v_row.status NOT IN ('claimed','sending') OR
   (p_outcome IN ('sent','uncertain') AND v_row.status<>'sending') THEN
  RETURN jsonb_build_object('ok',false,'reason','invalid_transition');
 END IF;
 IF p_outcome='sent' AND (p_wamid IS NULL OR btrim(p_wamid)='') THEN
  RETURN jsonb_build_object('ok',false,'reason','wamid_required');
 END IF;
 IF p_outcome<>'sent' AND (p_error_code IS NULL OR p_error_code !~ '^[a-z0-9_]{1,40}$') THEN
  RETURN jsonb_build_object('ok',false,'reason','invalid_error_code');
 END IF;
 UPDATE public.order_manual_carrier_receipt_dispatches
  SET status=p_outcome,finished_at=clock_timestamp(),
  wamid=CASE WHEN p_outcome='sent' THEN p_wamid ELSE NULL END,
  message_row_id=CASE WHEN p_outcome='sent' THEN p_message_id ELSE NULL END,
  error_code=CASE WHEN p_outcome='sent' THEN NULL ELSE p_error_code END
 WHERE id=p_dispatch;
 RETURN jsonb_build_object('ok',true,'changed',true,'status',p_outcome);
END;
$$;
ALTER FUNCTION public.finish_manual_carrier_receipt_send(uuid,uuid,uuid,text,text,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.finish_manual_carrier_receipt_send(uuid,uuid,uuid,text,text,uuid,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.finish_manual_carrier_receipt_send(uuid,uuid,uuid,text,text,uuid,text)
 TO service_role;
COMMIT;
