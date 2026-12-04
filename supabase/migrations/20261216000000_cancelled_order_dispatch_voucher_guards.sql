-- ============================================================
-- 20261216000000_cancelled_order_dispatch_voucher_guards
--
-- Fase 3 · F3-05B.3: R6a-R6d. A cancelled order no longer advances through the template dispatch or the review of its voucher.
--
-- CAUSE (reproduced in disposable PostgreSQL by F3-05B.2, PR #207): the cancellation guards only cover INSERTs (payments, documents, shipments, template dispatches)
-- and the status changes of order_logistics. Four operations that are UPDATEs of a dispatch or of a document were never checked:
--   R6a  mark_template_dispatch_sending   gave the go-ahead to call Meta (claimed -> sending) after the cancellation
--   R6b  begin_template_dispatch          re-claimed a FAILED dispatch with the same key (attempt + 1) after the cancellation
--   R6c  review_order_document validate   superseded the validated voucher with a new one after the cancellation
--   R6d  review_order_document correct / reject  changed the data or the status of a pending voucher after the cancellation
--
-- FIX: THREE functions are replaced, each byte for byte as its original migration defines it plus lines delimited by "F3-05B.3 BEGIN / END":
--   * the per-order lock order_payments_lock(order), the one cancel_order_confirmation takes before it writes the cancellation. The check is read AFTER it, so a
--     cancellation and these operations are serialised: whichever commits first decides, and the one that waited sees the other. Lock order payments -> logistics
--     (cancel_order_confirmation never takes the logistics lock; no function takes the logistics lock and then the payments lock), so no cycle is introduced.
--   * {"ok": false, "reason": "order_cancelled"} (the reason the payment routes already use; the application maps it to HTTP 409). A refusal writes NOTHING.
-- Not changed: replays (a dispatch already sent, a voucher already validated or rejected, "frozen" answers), the other preconditions and their reasons, the
-- permissions, finish_template_dispatch and resolve_template_dispatch (R6e: see docs/operations/LOGISTICS-CANCELLED-DISPATCH-VOUCHER-F3-05B3.md).
-- Nothing is deleted. No payment, cancellation or approval rule changes. Additive and re-appliable.
-- ============================================================

CREATE OR REPLACE FUNCTION public.begin_template_dispatch(
  p_account UUID, p_actor UUID, p_order UUID, p_request_key TEXT, p_template_name TEXT, p_template_language TEXT
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  l public.order_logistics%ROWTYPE;
  d public.order_template_dispatches%ROWTYPE;
  o public.order_template_dispatches%ROWTYPE;
  v_conversation UUID;
  -- F3-05B.3 BEGIN
  v_cancelled BOOLEAN;
  -- F3-05B.3 END
BEGIN
  IF p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 100
     OR p_template_name IS NULL OR btrim(p_template_name) = '' OR p_template_language IS NULL OR btrim(p_template_language) = '' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_logistics_require_order(p_account, p_order);
  -- F3-05B.3 BEGIN
  -- the per-order lock the cancellation takes before it writes (payments -> logistics: the same order as cancel_order_confirmation, which never takes the logistics lock)
  PERFORM public.order_payments_lock(p_order);
  -- F3-05B.3 END
  PERFORM public.order_logistics_lock(p_order);
  -- F3-05B.3 BEGIN
  v_cancelled := EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account);
  -- F3-05B.3 END

  SELECT * INTO l FROM public.order_logistics x WHERE x.order_id = p_order FOR UPDATE;
  IF NOT FOUND OR l.status IN ('pending_voucher', 'voucher_validated') THEN
    -- A replay of a send that already completed the packaging is still answered below, but it needs the row: none means nothing was ever sent.
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_packing');
  END IF;

  -- Same operation again?
  SELECT * INTO d FROM public.order_template_dispatches t WHERE t.order_id = p_order AND t.request_key = p_request_key FOR UPDATE;
  IF FOUND THEN
    IF d.status = 'sent' THEN
      RETURN jsonb_build_object('ok', TRUE, 'replay', TRUE, 'status', 'sent', 'dispatch_id', d.id, 'message_row_id', d.message_row_id, 'wamid', d.wamid);
    ELSIF d.status = 'uncertain' THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'uncertain', 'dispatch_id', d.id);
    ELSIF d.status = 'sending' THEN
      IF d.sending_at < now() - interval '5 minutes' THEN
        UPDATE public.order_template_dispatches SET status = 'uncertain', finished_at = now(), error_code = 'send_interrupted' WHERE id = d.id;
        PERFORM public.order_logistics_log(p_account, p_order, NULL, d.id, p_actor, v_name, 'template_uncertain', 'error', d.attempt, 'send_interrupted', NULL, '{}'::jsonb);
        RETURN jsonb_build_object('ok', FALSE, 'reason', 'uncertain', 'dispatch_id', d.id);
      END IF;
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'in_progress', 'dispatch_id', d.id);
    ELSIF d.status = 'claimed' THEN
      IF d.claimed_at >= now() - interval '5 minutes' THEN
        RETURN jsonb_build_object('ok', FALSE, 'reason', 'in_progress', 'dispatch_id', d.id);
      END IF;
      -- Claimed long ago and never sent (the process died before the Meta call): safe to retake.
      UPDATE public.order_template_dispatches SET status = 'failed', finished_at = now(), error_code = 'claim_expired' WHERE id = d.id;
    END IF;
    IF l.status = 'ready_for_dispatch' THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_ready');
    END IF;
  -- F3-05B.3 BEGIN
    -- a cancelled order authorises no new attempt of a failed dispatch (the retry is an UPDATE, outside the INSERT guard of the cancellation)
    IF v_cancelled THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
    END IF;
  -- F3-05B.3 END
    -- failed (now or before): the same operation is retried as a new attempt.
    UPDATE public.order_template_dispatches
       SET status = 'claimed', attempt = attempt + 1, claimed_at = now(), sending_at = NULL, finished_at = NULL, error_code = NULL, error_detail = NULL,
           resolution = NULL, resolved_by = NULL, resolved_at = NULL
     WHERE id = d.id
     RETURNING * INTO d;
    PERFORM public.order_logistics_log(p_account, p_order, d.evidence_document_id, d.id, p_actor, v_name, 'template_send_started', 'ok', d.attempt, NULL, NULL,
      jsonb_build_object('retry', TRUE));
    RETURN jsonb_build_object('ok', TRUE, 'replay', FALSE, 'dispatch_id', d.id, 'attempt', d.attempt, 'evidence_document_id', d.evidence_document_id, 'conversation_id', d.conversation_id);
  END IF;

  IF l.status = 'ready_for_dispatch' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_ready');
  END IF;
  IF l.evidence_document_id IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'evidence_required');
  END IF;
  SELECT c.conversation_id INTO v_conversation FROM public.order_confirmations c WHERE c.id = p_order AND c.account_id = p_account;
  IF v_conversation IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_without_conversation');
  END IF;

  -- Another, unresolved dispatch (different key) blocks a new one; an interrupted `sending` is turned into `uncertain` first.
  SELECT * INTO o FROM public.order_template_dispatches t WHERE t.order_id = p_order AND t.status IN ('claimed', 'sending', 'uncertain') FOR UPDATE;
  IF FOUND THEN
    IF o.status = 'sending' AND o.sending_at < now() - interval '5 minutes' THEN
      UPDATE public.order_template_dispatches SET status = 'uncertain', finished_at = now(), error_code = 'send_interrupted' WHERE id = o.id;
      PERFORM public.order_logistics_log(p_account, p_order, NULL, o.id, p_actor, v_name, 'template_uncertain', 'error', o.attempt, 'send_interrupted', NULL, '{}'::jsonb);
      o.status := 'uncertain';
    ELSIF o.status = 'claimed' AND o.claimed_at < now() - interval '5 minutes' THEN
      UPDATE public.order_template_dispatches SET status = 'failed', finished_at = now(), error_code = 'claim_expired' WHERE id = o.id;
      o.status := 'failed';
    END IF;
    IF o.status IN ('claimed', 'sending', 'uncertain') THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'dispatch_open', 'dispatch_id', o.id, 'status', o.status);
    END IF;
  END IF;

  -- F3-05B.3 BEGIN
  IF v_cancelled THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;
  -- F3-05B.3 END
  INSERT INTO public.order_template_dispatches
    (account_id, order_id, request_key, attempt, status, evidence_document_id, conversation_id, template_name, template_language, actor_user_id)
  VALUES
    (p_account, p_order, p_request_key, 1, 'claimed', l.evidence_document_id, v_conversation, p_template_name, p_template_language, p_actor)
  RETURNING * INTO d;
  PERFORM public.order_logistics_log(p_account, p_order, d.evidence_document_id, d.id, p_actor, v_name, 'template_send_started', 'ok', 1, NULL, NULL, '{}'::jsonb);
  RETURN jsonb_build_object('ok', TRUE, 'replay', FALSE, 'dispatch_id', d.id, 'attempt', 1, 'evidence_document_id', d.evidence_document_id, 'conversation_id', d.conversation_id);
END;
$$;
ALTER FUNCTION public.begin_template_dispatch(UUID, UUID, UUID, TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.begin_template_dispatch(UUID, UUID, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.begin_template_dispatch(UUID, UUID, UUID, TEXT, TEXT, TEXT) TO service_role;

CREATE OR REPLACE FUNCTION public.mark_template_dispatch_sending(p_account UUID, p_actor UUID, p_dispatch UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_template_dispatches%ROWTYPE;
  -- F3-05B.3 BEGIN
  v_order UUID;
  -- F3-05B.3 END
BEGIN
  -- F3-05B.3 BEGIN
  -- the order first, then its per-order lock (the one the cancellation takes before it writes), then the dispatch row
  SELECT t.order_id INTO v_order FROM public.order_template_dispatches t WHERE t.id = p_dispatch AND t.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  PERFORM public.order_payments_lock(v_order);
  -- F3-05B.3 END
  SELECT * INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch AND t.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF d.status <> 'claimed' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_state', 'status', d.status);
  END IF;
  -- F3-05B.3 BEGIN
  -- the go-ahead to call Meta is never given for a cancelled order; nothing is written (the dispatch stays claimed and the caller closes it as failed)
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = d.order_id AND c.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;
  -- F3-05B.3 END
  UPDATE public.order_template_dispatches SET status = 'sending', sending_at = now() WHERE id = p_dispatch;
  RETURN jsonb_build_object('ok', TRUE, 'status', 'sending');
END;
$$;
ALTER FUNCTION public.mark_template_dispatch_sending(UUID, UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.mark_template_dispatch_sending(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_template_dispatch_sending(UUID, UUID, UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.review_order_document(
  p_account UUID, p_actor UUID, p_doc UUID, p_action TEXT, p_expected_row_version INTEGER DEFAULT NULL, p_reviewed_data JSONB DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_documents%ROWTYPE;
  v_prev public.order_documents%ROWTYPE;
  v_final JSONB;
  v_keys JSONB;
  v_status TEXT;
  v_version INTEGER;
BEGIN
  IF p_action IS NULL OR p_action NOT IN ('correct', 'validate', 'reject') THEN
    RAISE EXCEPTION 'invalid_action' USING ERRCODE = '22023';
  END IF;
  IF p_reviewed_data IS NOT NULL AND (jsonb_typeof(p_reviewed_data) <> 'object' OR octet_length(p_reviewed_data::text) > 20000) THEN
    RAISE EXCEPTION 'invalid_reviewed_data' USING ERRCODE = '22023';
  END IF;

  -- Resolve the order first (lock order -> document: the same order everywhere, no deadlock between operators).
  SELECT x.order_id INTO v_prev.order_id FROM public.order_documents x WHERE x.id = p_doc AND x.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF v_prev.order_id IS NOT NULL THEN
  -- F3-05B.3 BEGIN
    -- the per-order lock the cancellation takes before it writes (payments -> logistics)
    PERFORM public.order_payments_lock(v_prev.order_id);
  -- F3-05B.3 END
    PERFORM public.order_logistics_lock(v_prev.order_id);
  END IF;

  SELECT * INTO d FROM public.order_documents x WHERE x.id = p_doc AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF d.kind <> 'voucher' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_a_voucher');
  END IF;

  -- Idempotent replays.
  IF p_action = 'validate' AND d.status = 'validated' THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', d.status, 'row_version', d.row_version);
  END IF;
  IF p_action = 'reject' AND d.status = 'rejected' THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', d.status, 'row_version', d.row_version);
  END IF;
  IF d.status <> 'pending_review' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'frozen');
  END IF;
  -- F3-05B.3 BEGIN
  -- a cancelled order's voucher is evidence: it is not validated, superseded, corrected or rejected any more (replays and frozen answers above are unchanged)
  IF d.order_id IS NOT NULL AND EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = d.order_id AND c.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;
  -- F3-05B.3 END
  IF p_expected_row_version IS NOT NULL AND p_expected_row_version <> d.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale', 'row_version', d.row_version);
  END IF;

  IF p_action = 'correct' THEN
    IF p_reviewed_data IS NULL OR p_reviewed_data = '{}'::jsonb THEN
      RAISE EXCEPTION 'invalid_reviewed_data' USING ERRCODE = '22023';
    END IF;
    SELECT COALESCE(jsonb_agg(k.key ORDER BY k.key), '[]'::jsonb) INTO v_keys
      FROM jsonb_each(p_reviewed_data) k
     WHERE d.reviewed_data IS NULL OR (d.reviewed_data -> k.key) IS DISTINCT FROM k.value;
    UPDATE public.order_documents SET reviewed_data = p_reviewed_data, reviewed_by = p_actor, reviewed_at = now() WHERE id = p_doc;
    PERFORM public.order_logistics_log(p_account, d.order_id, p_doc, NULL, p_actor, v_name, 'voucher_corrected', 'ok', NULL, NULL, NULL,
      jsonb_build_object('fields', v_keys));
    RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'pending_review', 'row_version', d.row_version + 1);
  END IF;

  IF p_action = 'reject' THEN
    UPDATE public.order_documents SET status = 'rejected', reviewed_by = p_actor, reviewed_at = now() WHERE id = p_doc;
    PERFORM public.order_logistics_log(p_account, d.order_id, p_doc, NULL, p_actor, v_name, 'voucher_rejected', 'ok', NULL, NULL, NULL, '{}'::jsonb);
    RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'rejected', 'row_version', d.row_version + 1);
  END IF;

  -- validate ---------------------------------------------------
  IF d.order_id IS NULL OR d.association = 'pending' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'association_required');
  END IF;
  v_final := COALESCE(p_reviewed_data, d.reviewed_data);
  IF v_final IS NULL OR v_final = '{}'::jsonb THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'reviewed_data_required');
  END IF;
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = d.order_id FOR UPDATE;
  IF v_status IN ('packing', 'ready_for_dispatch') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_locked');
  END IF;

  SELECT * INTO v_prev FROM public.order_documents x WHERE x.order_id = d.order_id AND x.kind = 'voucher' AND x.status = 'validated' FOR UPDATE;
  IF FOUND THEN
    UPDATE public.order_documents SET status = 'superseded' WHERE id = v_prev.id;
    PERFORM public.order_logistics_log(p_account, d.order_id, v_prev.id, NULL, p_actor, v_name, 'voucher_superseded', 'ok', NULL, NULL, NULL,
      jsonb_build_object('version', v_prev.version, 'replaced_by', d.id));
  END IF;
  SELECT COALESCE(MAX(x.version), 0) + 1 INTO v_version FROM public.order_documents x WHERE x.order_id = d.order_id AND x.kind = 'voucher';

  UPDATE public.order_documents
     SET status = 'validated', version = v_version, reviewed_data = v_final,
         reviewed_by = p_actor, reviewed_at = now(), validated_by = p_actor, validated_at = now()
   WHERE id = p_doc;

  IF v_status IS NULL THEN
    INSERT INTO public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, validated_by)
    VALUES (d.order_id, p_account, 'voucher_validated', p_doc, now(), p_actor);
  ELSE
    UPDATE public.order_logistics
       SET status = 'voucher_validated', voucher_document_id = p_doc, validated_at = now(), validated_by = p_actor, version = version + 1
     WHERE order_id = d.order_id;
  END IF;

  PERFORM public.order_logistics_log(p_account, d.order_id, p_doc, NULL, p_actor, v_name, 'voucher_validated', 'ok', NULL, NULL, d.ocr_provider,
    jsonb_build_object('version', v_version, 'association', d.association, 'ocr_status', d.ocr_status));
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'validated', 'version', v_version, 'row_version', d.row_version + 1);
END;
$$;
ALTER FUNCTION public.review_order_document(UUID, UUID, UUID, TEXT, INTEGER, JSONB) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.review_order_document(UUID, UUID, UUID, TEXT, INTEGER, JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.review_order_document(UUID, UUID, UUID, TEXT, INTEGER, JSONB) TO service_role;
