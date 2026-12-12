-- FIN-02 candidate: apply ONLY to a disposable loopback database in QA.
-- Not a release migration; no application route calls these functions.
BEGIN;

CREATE TABLE public.fin02_close_receipts (
  order_id uuid PRIMARY KEY,
  account_id uuid NOT NULL,
  request_key uuid NOT NULL,
  fingerprint jsonb NOT NULL,
  result jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  UNIQUE(account_id, request_key),
  FOREIGN KEY(order_id, account_id) REFERENCES public.order_confirmations(id, account_id)
);
ALTER TABLE public.fin02_close_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.fin02_close_receipts FROM PUBLIC, anon, authenticated, service_role;

-- Shared read-only eligibility contract. Called by the candidate RPC only.
CREATE OR REPLACE FUNCTION public.fin02_close_snapshot(p_account uuid,p_actor uuid,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  f public.order_financials%ROWTYPE;
  v_total numeric(12,2);
  v_paid numeric;
  v_status text;
  v_reason text;
BEGIN
  PERFORM public.order_payments_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.account_id=p_account AND c.order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','already_closed');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id=p_account AND c.order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','order_cancelled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.confirmed_order_list_exclusions c WHERE c.account_id=p_account AND c.order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','order_excluded');
  END IF;
  -- Retain the existing delivered restriction pending explicit functional ratification.
  IF EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id=p_account AND s.order_id=p_order AND (s.logistic_status='delivered' OR s.tracking_state='delivered'))
    OR EXISTS (SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id=p_account AND d.order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','already_delivered');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_logistics l JOIN public.order_documents d
      ON d.id=l.voucher_document_id AND d.account_id=l.account_id AND d.order_id=l.order_id
    WHERE l.account_id=p_account AND l.order_id=p_order AND l.status IN ('voucher_validated','packing','ready_for_dispatch')
      AND d.kind='voucher' AND d.status='validated'
  ) THEN RETURN jsonb_build_object('ok',false,'reason','voucher_not_validated'); END IF;
  SELECT o.price INTO v_total FROM public.order_confirmations o WHERE o.account_id=p_account AND o.id=p_order;
  SELECT * INTO f FROM public.order_financials x WHERE x.account_id=p_account AND x.order_id=p_order;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_tracked'); END IF;
  IF v_total IS NULL OR v_total <= 0 OR v_total = 'NaN'::numeric THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_total');
  END IF;
  SELECT coalesce(sum(m.amount),0) INTO v_paid FROM public.order_payments m
    WHERE m.account_id=p_account AND m.order_id=p_order AND m.status='confirmed';
  v_status := CASE WHEN v_paid=0 THEN 'unpaid' WHEN v_paid>=v_total THEN 'paid' ELSE 'partially_paid' END;
  IF f.paid_confirmed IS DISTINCT FROM v_paid OR f.financial_status IS DISTINCT FROM v_status THEN
    v_reason := 'financial_inconsistent';
  ELSIF EXISTS (SELECT 1 FROM public.order_payments m WHERE m.account_id=p_account AND m.order_id=p_order AND m.status='recorded') THEN
    v_reason := 'payment_under_review';
  END IF;
  IF v_reason IS NOT NULL THEN RETURN jsonb_build_object('ok',false,'reason',v_reason); END IF;
  RETURN jsonb_build_object('ok',true,'total',v_total::text,'paid',v_paid::numeric(12,2)::text,
    'balance',greatest(v_total-v_paid,0)::numeric(12,2)::text,'currency','PEN','version',f.version);
END;
$$;
ALTER FUNCTION public.fin02_close_snapshot(uuid,uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin02_close_snapshot(uuid,uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fin02_close_snapshot(uuid,uuid,uuid) TO service_role;

-- FIN-02 atomic financial/administrative closure candidate. Not enabled in runtime.
-- Payment lock first (existing correction/cancellation use it); then logistics and shipment.
-- Full cross-worker lock/fencing inventory is a release gate for FIN-03/06/08.
CREATE OR REPLACE FUNCTION public.fin02_close_with_payment(
  p_account uuid,p_actor uuid,p_order uuid,p_request uuid,
  p_expected_total text,p_expected_paid text,p_expected_version integer,
  p_confirm_collected boolean,p_declared_paid_at timestamptz DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_snapshot jsonb;
  v_fingerprint jsonb;
  v_receipt public.fin02_close_receipts%ROWTYPE;
  v_amount numeric(12,2);
  v_paid numeric(12,2);
  v_payment uuid;
  v_register jsonb;
  v_confirm jsonb;
  v_close jsonb;
  v_result jsonb;
  v_now timestamptz;
BEGIN
  PERFORM public.order_payments_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF p_request IS NULL OR p_expected_total IS NULL OR p_expected_paid IS NULL OR p_expected_version IS NULL THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_request');
  END IF;
  v_fingerprint := jsonb_build_object('actor',p_actor,'order',p_order,'total',p_expected_total,'paid',p_expected_paid,
    'version',p_expected_version,'confirmed',p_confirm_collected,'declared_paid_at',p_declared_paid_at);
  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_logistics_lock(p_order);
  PERFORM public.order_shipments_lock(p_order);
  SELECT * INTO v_receipt FROM public.fin02_close_receipts r WHERE r.account_id=p_account AND r.request_key=p_request;
  IF FOUND THEN
    IF v_receipt.fingerprint IS DISTINCT FROM v_fingerprint THEN RETURN jsonb_build_object('ok',false,'reason','request_key_conflict'); END IF;
    RETURN v_receipt.result || jsonb_build_object('replayed',true,'changed',false);
  END IF;
  v_snapshot := public.fin02_close_snapshot(p_account,p_actor,p_order);
  IF (v_snapshot->>'ok') IS DISTINCT FROM 'true' THEN RETURN v_snapshot; END IF;
  IF v_snapshot->>'total' IS DISTINCT FROM p_expected_total OR v_snapshot->>'paid' IS DISTINCT FROM p_expected_paid
     OR (v_snapshot->>'version')::integer IS DISTINCT FROM p_expected_version THEN
    RETURN jsonb_build_object('ok',false,'reason','stale','snapshot',v_snapshot);
  END IF;
  v_amount := (v_snapshot->>'balance')::numeric;
  v_paid := (v_snapshot->>'paid')::numeric;
  v_now := clock_timestamp();
  IF v_amount > 0 THEN
    IF p_confirm_collected IS NOT TRUE THEN RETURN jsonb_build_object('ok',false,'reason','collection_confirmation_required'); END IF;
    -- Existing ledger paid_at is NOT NULL. Require a declared date; do not invent it.
    IF p_declared_paid_at IS NULL OR NOT isfinite(p_declared_paid_at) OR p_declared_paid_at > v_now THEN
      RETURN jsonb_build_object('ok',false,'reason','declared_payment_date_required');
    END IF;
    v_register := public.register_order_payment(p_account,p_actor,p_order,'fin02:'||p_request::text,
      v_amount::text,CASE WHEN v_paid=0 THEN 'full' ELSE 'balance' END,NULL,NULL,p_declared_paid_at,NULL,
      'Cobro total declarado por el operador al finalizar; sin verificación bancaria implícita.','formal_close',v_now);
    IF v_register->>'ok' IS DISTINCT FROM 'true' OR v_register->>'created' IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'fin02_register_failed' USING ERRCODE='P0001';
    END IF;
    v_payment := (v_register->>'payment_id')::uuid;
    v_confirm := public.confirm_order_payment(p_account,p_actor,v_payment,(v_register->>'row_version')::integer,NULL,v_now);
    IF v_confirm->>'ok' IS DISTINCT FROM 'true' OR v_confirm->>'financial_status' IS DISTINCT FROM 'paid'
       OR (v_confirm->>'pending_balance')::numeric IS DISTINCT FROM 0::numeric THEN
      RAISE EXCEPTION 'fin02_confirm_failed' USING ERRCODE='P0001';
    END IF;
  END IF;
  -- The existing close function revalidates eligibility and routing. Business refusals
  -- AFTER financial writes must raise, not return an ok:false that commits the payment.
  v_close := public.close_order_administratively(p_account,p_actor,p_order);
  IF v_close->>'ok' IS DISTINCT FROM 'true' OR v_close->>'changed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'fin02_close_failed' USING ERRCODE='P0001';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_financials f JOIN public.order_confirmations o ON o.id=f.order_id AND o.account_id=f.account_id
      WHERE f.order_id=p_order AND f.account_id=p_account AND f.financial_status='paid' AND f.paid_confirmed>=o.price
  ) THEN RAISE EXCEPTION 'fin02_postcondition_failed' USING ERRCODE='P0001'; END IF;
  v_result := jsonb_build_object('ok',true,'changed',true,'replayed',false,'payment_id',v_payment,
    'amount_registered',v_amount::text,'balance','0.00','routing',v_close->>'routing');
  INSERT INTO public.fin02_close_receipts(order_id,account_id,request_key,fingerprint,result)
    VALUES(p_order,p_account,p_request,v_fingerprint,v_result);
  RETURN v_result;
END;
$$;
ALTER FUNCTION public.fin02_close_with_payment(uuid,uuid,uuid,uuid,text,text,integer,boolean,timestamptz) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin02_close_with_payment(uuid,uuid,uuid,uuid,text,text,integer,boolean,timestamptz) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fin02_close_with_payment(uuid,uuid,uuid,uuid,text,text,integer,boolean,timestamptz) TO service_role;
COMMIT;
