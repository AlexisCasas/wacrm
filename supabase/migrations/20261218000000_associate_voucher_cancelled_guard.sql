-- ============================================================
-- 20261218000000_associate_voucher_cancelled_guard
--
-- Fase 3 · F3-05B.6: associate_order_document no longer attaches a voucher to a cancelled order, nor moves one OUT of a cancelled order.
--
-- CAUSE (observed in disposable PostgreSQL by F3-05B.5, PR #210): the function only took the logistics lock of the target and did an UPDATE of order_documents, which the
-- cancellation guards (INSERT only) do not cover. A loose voucher could be attached (manual and auto) to a cancelled order, and a voucher on a cancelled order could be
-- reassigned to another one, leaving the cancelled order with no voucher.
--
-- FIX: ONE function is replaced, byte for byte as 20261204000004 defines it plus lines delimited by "F3-05B.6 BEGIN / END":
--   * LOCKS: the target and the document's current order (the source) are identified BEFORE any lock; their per-order payments locks (the cancellation's own) are taken in ascending
--     uuid order, then the target's logistics lock, then the document row. Two crossed associations (A->B and B->A) take the same locks in the same order, so they cannot deadlock;
--     nothing takes a logistics lock and then a payments lock. After the locks the document is re-read: if its order is no longer the one the locks were taken for the answer is
--     {"ok": false, "reason": "stale"} (never a lock out of order).
--   * REFUSAL: {"ok": false, "reason": "order_cancelled"} when the target OR the source order is cancelled; nothing is written. It sits AFTER the idempotent answer and the
--     frozen / direct_locked / not_pending answers, and BEFORE order_locked (a cancelled order that is also packing now answers order_cancelled).
-- Unchanged: permissions and accounts, the other answers, the history row, valid associations between active orders, reviews, evidence. Nothing is deleted. The application
-- already passes the reason through (manual: HTTP 409 with the reason; automatic: the voucher stays pending for a person). Additive and re-appliable.
-- ============================================================

CREATE OR REPLACE FUNCTION public.associate_order_document(p_account UUID, p_actor UUID, p_doc UUID, p_order UUID, p_method TEXT, p_signals JSONB DEFAULT '[]'::jsonb)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_documents%ROWTYPE;
  v_status TEXT;
  -- F3-05B.6 BEGIN
  v_src UUID;
  -- F3-05B.6 END
BEGIN
  IF p_method IS NULL OR p_method NOT IN ('auto', 'manual') THEN
    RAISE EXCEPTION 'invalid_method' USING ERRCODE = '22023';
  END IF;
  IF p_signals IS NULL OR jsonb_typeof(p_signals) <> 'array' OR jsonb_array_length(p_signals) > 10
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_signals) e WHERE jsonb_typeof(e) <> 'string' OR char_length(e #>> '{}') > 40) THEN
    RAISE EXCEPTION 'invalid_signals' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_logistics_require_order(p_account, p_order);
  -- F3-05B.6 BEGIN
  -- The orders involved are the TARGET and the one the document is on NOW (its source). Both are identified before any lock, so both per-order payments locks (the ones
  -- cancel_order_confirmation takes before it writes) are taken in ONE global order (ascending uuid): two crossed associations, or an association and a cancellation of either
  -- order, serialise and cannot deadlock. Payments before logistics, as in the other cancelled-order guards. The document is re-read under the locks below.
  SELECT x.order_id INTO v_src FROM public.order_documents x WHERE x.id = p_doc AND x.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF v_src IS NULL OR v_src = p_order THEN
    PERFORM public.order_payments_lock(p_order);
  ELSIF p_order < v_src THEN
    PERFORM public.order_payments_lock(p_order);
    PERFORM public.order_payments_lock(v_src);
  ELSE
    PERFORM public.order_payments_lock(v_src);
    PERFORM public.order_payments_lock(p_order);
  END IF;
  -- F3-05B.6 END
  PERFORM public.order_logistics_lock(p_order);

  SELECT * INTO d FROM public.order_documents x WHERE x.id = p_doc AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  -- F3-05B.6 BEGIN
  -- the document may have been moved by another association between the first read and the locks: the locks held are then not the ones its order needs. Never guess
  -- (taking a lock out of order could deadlock): the caller repeats the request.
  IF d.order_id IS DISTINCT FROM v_src THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale');
  END IF;
  -- F3-05B.6 END
  IF d.kind <> 'voucher' OR d.status <> 'pending_review' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'frozen');
  END IF;
  IF d.association = 'direct' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'direct_locked');
  END IF;
  IF p_method = 'auto' AND d.association <> 'pending' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_pending');
  END IF;
  IF d.order_id = p_order AND d.association = p_method THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'order_id', p_order);
  END IF;
  -- F3-05B.6 BEGIN
  -- a cancelled order neither receives a voucher nor loses one: the evidence of a cancelled order stays as it is (the idempotent answer above is unchanged)
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_order)
     OR (d.order_id IS NOT NULL AND EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = d.order_id)) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;
  -- F3-05B.6 END
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order;
  IF v_status IN ('packing', 'ready_for_dispatch') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_locked');
  END IF;

  UPDATE public.order_documents SET order_id = p_order, association = p_method WHERE id = p_doc;
  PERFORM public.order_logistics_log(p_account, p_order, p_doc, NULL, p_actor, v_name, 'voucher_associated', 'ok', NULL, NULL, NULL,
    jsonb_build_object('method', p_method, 'signals', p_signals, 'reassigned', d.order_id IS NOT NULL));
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'order_id', p_order);
END;
$$;
ALTER FUNCTION public.associate_order_document(UUID, UUID, UUID, UUID, TEXT, JSONB) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.associate_order_document(UUID, UUID, UUID, UUID, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.associate_order_document(UUID, UUID, UUID, UUID, TEXT, JSONB) TO service_role;
