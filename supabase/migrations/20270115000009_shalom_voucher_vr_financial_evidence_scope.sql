-- SHALOM VR-12, QA-03 only. Preserve original migrations and historical payment data.
-- New payments cannot cite superseded V1 or replacement V2/V3.
-- Only correction of the exact payment that already cites V1 may retain V1.
CREATE OR REPLACE FUNCTION public.order_payments_check_evidence(p_account UUID,p_order UUID,p_doc UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
 SELECT p_doc IS NULL OR EXISTS (
   SELECT 1 FROM public.order_documents d
   WHERE d.id=p_doc AND d.account_id=p_account AND d.order_id=p_order
     AND ((d.kind='payment_proof' AND d.status='active')
       OR (d.kind='voucher' AND d.status IN ('pending_review','validated')
         AND NOT EXISTS (
           SELECT 1 FROM public.order_voucher_replacement_activations a
           WHERE a.account_id=p_account AND a.order_id=p_order AND a.new_document_id=d.id
         )))
 )
$$;
ALTER FUNCTION public.order_payments_check_evidence(UUID,UUID,UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_payments_check_evidence(UUID,UUID,UUID) FROM PUBLIC,anon,authenticated,service_role;

-- Existing correction RPC, same signature and logic except narrow evidence exception.
CREATE OR REPLACE FUNCTION public.correct_order_payment(
  p_account UUID, p_actor UUID, p_payment UUID, p_expected_version INTEGER, p_reason TEXT, p_request_key TEXT, p_amount TEXT, p_kind TEXT, p_method TEXT,
  p_operation_number TEXT, p_paid_at TIMESTAMPTZ, p_evidence UUID, p_notes TEXT, p_overpayment_reason TEXT DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  old public.order_payments%ROWTYPE;
  nw public.order_payments%ROWTYPE;
  v_amount NUMERIC(12, 2) := public.order_payments_parse_amount(p_amount);
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_over TEXT := NULLIF(btrim(p_overpayment_reason), '');
  f public.order_financials%ROWTYPE;
  v_total NUMERIC(12, 2);
  v_pending NUMERIC(12, 2);
  v_excess NUMERIC(12, 2) := 0;
  v_calc JSONB;
  v_calc2 JSONB;
  v_id UUID;
BEGIN
  SELECT * INTO a FROM public.order_payments_actor(p_account, p_actor);
  IF a.actor_role <> 'supervisor' THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT order_id INTO old.order_id FROM public.order_payments x WHERE x.id = p_payment AND x.account_id = p_account;
  IF old.order_id IS NULL THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF v_reason IS NULL OR char_length(v_reason) > 300 OR p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 100
     OR p_kind IS NULL OR p_kind NOT IN ('advance', 'balance', 'full', 'other') OR p_paid_at IS NULL OR p_paid_at > p_now + interval '1 day' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_payments_lock(old.order_id);

  -- replay of the same correction (double click / retry)
  SELECT * INTO nw FROM public.order_payments x WHERE x.account_id = p_account AND x.request_key = p_request_key;
  IF FOUND THEN
    IF nw.supersedes_payment_id IS DISTINCT FROM p_payment OR nw.amount <> v_amount THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'payment_id', nw.id, 'status', nw.status);
  END IF;

  SELECT * INTO old FROM public.order_payments x WHERE x.id = p_payment AND x.account_id = p_account FOR UPDATE;
  IF p_expected_version IS NOT NULL AND old.row_version <> p_expected_version THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale'); END IF;
  IF old.status <> 'confirmed' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_correctable', 'status', old.status); END IF;
  IF NOT (
    public.order_payments_check_evidence(p_account, old.order_id, p_evidence)
    OR (p_evidence IS NOT NULL AND p_evidence = old.evidence_document_id
      AND EXISTS (
        SELECT 1 FROM public.order_documents d
        JOIN public.order_voucher_replacement_activations a
          ON a.account_id=d.account_id AND a.order_id=d.order_id AND a.previous_document_id=d.id
        WHERE d.id=p_evidence AND d.account_id=p_account AND d.order_id=old.order_id
          AND d.kind='voucher' AND d.status='superseded'
      ))
  ) THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_evidence'); END IF;

  UPDATE public.order_payments SET status = 'voided', voided_by = p_actor, voided_by_name = a.actor_name, voided_at = p_now, voided_reason = v_reason, row_version = row_version + 1 WHERE id = old.id;
  v_calc := public.order_payments_recalc(p_account, old.order_id, p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, old.id, 'payment_voided', p_actor, a.actor_name, old.amount, 'confirmed', 'voided',
    (v_calc->>'paid_before')::NUMERIC, (v_calc->>'paid_after')::NUMERIC, (v_calc->>'balance_before')::NUMERIC, (v_calc->>'balance_after')::NUMERIC,
    v_calc->>'status_before', v_calc->>'status_after', old.evidence_document_id, v_reason, jsonb_build_object('correction', TRUE), p_now);

  SELECT o.price INTO v_total FROM public.order_confirmations o WHERE o.id = old.order_id;
  SELECT * INTO f FROM public.order_financials x WHERE x.order_id = old.order_id;
  v_pending := GREATEST(v_total - f.paid_confirmed, 0);
  IF v_amount > v_pending THEN
    IF v_over IS NULL THEN RAISE EXCEPTION 'overpayment_reason_required' USING ERRCODE = '22023'; END IF;   -- rolls the whole correction back
    v_excess := v_amount - v_pending;
  END IF;

  BEGIN
    INSERT INTO public.order_payments (account_id, order_id, request_key, amount, kind, method, operation_number, paid_at, status, evidence_document_id, notes, source, supersedes_payment_id,
      overpayment_reason, registered_by, registered_by_name, registered_at, confirmed_by, confirmed_by_name, confirmed_at)
    VALUES (p_account, old.order_id, btrim(p_request_key), v_amount, p_kind, NULLIF(btrim(p_method), ''), NULLIF(btrim(p_operation_number), ''), p_paid_at, 'confirmed', p_evidence,
            NULLIF(btrim(p_notes), ''), 'manual', old.id, CASE WHEN v_excess > 0 THEN left(v_over, 300) END, p_actor, a.actor_name, p_now, p_actor, a.actor_name, p_now)
    RETURNING id INTO v_id;
  EXCEPTION WHEN unique_violation THEN
    IF SQLERRM LIKE '%one_live_evidence%' THEN RAISE EXCEPTION 'duplicate_evidence' USING ERRCODE = '22023'; END IF;
    IF SQLERRM LIKE '%one_live_operation%' THEN RAISE EXCEPTION 'duplicate_operation' USING ERRCODE = '22023'; END IF;
    RAISE;
  END;
  v_calc2 := public.order_payments_recalc(p_account, old.order_id, p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'payment_registered', p_actor, a.actor_name, v_amount, NULL, 'confirmed', f.paid_confirmed, f.paid_confirmed,
    v_pending, v_pending, v_calc->>'status_after', v_calc->>'status_after', p_evidence, v_reason, jsonb_build_object('supersedes', old.id), p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'payment_confirmed', p_actor, a.actor_name, v_amount, 'recorded', 'confirmed',
    (v_calc2->>'paid_before')::NUMERIC, (v_calc2->>'paid_after')::NUMERIC, (v_calc2->>'balance_before')::NUMERIC, (v_calc2->>'balance_after')::NUMERIC,
    v_calc2->>'status_before', v_calc2->>'status_after', p_evidence, NULL, jsonb_build_object('kind', p_kind, 'correction', TRUE), p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'payment_corrected', p_actor, a.actor_name, v_amount, 'confirmed', 'confirmed',
    (v_calc->>'paid_before')::NUMERIC, (v_calc2->>'paid_after')::NUMERIC, (v_calc->>'balance_before')::NUMERIC, (v_calc2->>'balance_after')::NUMERIC,
    v_calc->>'status_before', v_calc2->>'status_after', p_evidence, v_reason, jsonb_build_object('voided_payment', old.id, 'amount_before', old.amount, 'amount_after', v_amount), p_now);
  IF v_excess > 0 THEN
    PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'overpayment_exception', p_actor, a.actor_name, v_amount, 'recorded', 'confirmed',
      (v_calc2->>'paid_before')::NUMERIC, (v_calc2->>'paid_after')::NUMERIC, (v_calc2->>'balance_before')::NUMERIC, (v_calc2->>'balance_after')::NUMERIC,
      v_calc2->>'status_before', v_calc2->>'status_after', p_evidence, v_over, jsonb_build_object('excess', v_excess), p_now);
  END IF;
  PERFORM public.order_payments_after_change(p_account, old.order_id, p_actor, a.actor_name, p_now);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'payment_id', v_id, 'voided_payment_id', old.id, 'status', 'confirmed', 'financial_status', v_calc2->>'status_after',
    'paid_confirmed', (v_calc2->>'paid_after')::NUMERIC, 'pending_balance', (v_calc2->>'balance_after')::NUMERIC, 'overpayment', v_excess > 0);
END;
$$;
ALTER FUNCTION public.correct_order_payment(UUID, UUID, UUID, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, TEXT, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.correct_order_payment(UUID, UUID, UUID, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, TEXT, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.correct_order_payment(UUID, UUID, UUID, INTEGER, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID, TEXT, TEXT, TIMESTAMPTZ) TO service_role;
