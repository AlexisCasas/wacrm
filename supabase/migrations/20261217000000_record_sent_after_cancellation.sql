-- ============================================================
-- 20261217000000_record_sent_after_cancellation
--
-- Fase 3 · F3-05B.4: R6e. A template that WAS sent to Meta is recorded even if the order was cancelled in the meantime.
--
-- FLOW (packaging.ts): begin_template_dispatch (claimed) -> checks that can still end as `failed` -> mark_template_dispatch_sending (committed `sending`: from here Meta may be
-- called) -> the send (network; NO database lock is held, each step is its own transaction) -> finish_template_dispatch(sent | failed | uncertain).
-- CAUSE: F3-05B.3 stops the go-ahead after a cancellation (mark) but a cancellation that commits AFTER `sending` is not prevented (and cannot be: no lock is held during the
-- network call). finish_template_dispatch(sent) then completed the packaging with an UPDATE of order_logistics, which the cancellation guard rejects (23514): the whole finish rolled
-- back, the dispatch stayed `sending` although the message left and was saved in the chat, and resolve_template_dispatch(confirmed_sent) failed the same way.
--
-- FIX (alternative A of the F3-05B.3 document): TWO functions are replaced, each byte for byte as 20261204000007 defines it plus lines delimited by "F3-05B.4 BEGIN / END":
--   * the per-order lock order_payments_lock (the one cancel_order_confirmation takes before it writes), taken BEFORE the logistics lock, and the cancellation read after it:
--     the finish and the cancellation are serialised, whichever commits first decides, and a finish that waited sees the cancellation;
--   * when the order is cancelled, the `sent` outcome is RECORDED exactly as before (dispatch `sent`, wamid, message id, history) and the packaging is NOT completed:
--     {"ok": true, "status": "sent", "order_status": <the unchanged logistics status>, "order_cancelled": true}. Nothing else moves.
-- Unchanged: the wamid requirement for `sent` (no wamid, no `sent`), the state checks (sent only from `sending`; confirmed_sent only from `uncertain`), the idempotent
-- repetitions (the same outcome again answers "changed": false BEFORE anything else), failed and uncertain, permissions and accounts, begin/mark (no new send after a
-- cancellation: R6a/R6b), the cancellation, payments, shipments and conversations. The order is never reactivated and an uncertain send is never retried.
-- ============================================================

CREATE OR REPLACE FUNCTION public.finish_template_dispatch(
  p_account UUID, p_actor UUID, p_dispatch UUID, p_outcome TEXT,
  p_message_row_id UUID DEFAULT NULL, p_wamid TEXT DEFAULT NULL, p_error_code TEXT DEFAULT NULL, p_error_detail TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_template_dispatches%ROWTYPE;
  -- F3-05B.4 BEGIN
  v_cancelled BOOLEAN;
  v_order_status TEXT;
  -- F3-05B.4 END
BEGIN
  IF p_outcome IS NULL OR p_outcome NOT IN ('sent', 'failed', 'uncertain') THEN
    RAISE EXCEPTION 'invalid_outcome' USING ERRCODE = '22023';
  END IF;
  IF p_outcome <> 'sent' AND (p_error_code IS NULL OR p_error_code !~ '^[a-z0-9_]{1,40}$') THEN
    RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
  END IF;
  IF p_outcome = 'sent' AND (p_wamid IS NULL OR btrim(p_wamid) = '') THEN
    RAISE EXCEPTION 'wamid_required' USING ERRCODE = '22023';
  END IF;

  -- Lock order first, then dispatch (same order everywhere).
  SELECT t.* INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch AND t.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  -- F3-05B.4 BEGIN
  -- the per-order lock the cancellation takes before it writes (payments -> logistics, as in F3-05B.3). Nothing here waits for the network: the send already happened.
  PERFORM public.order_payments_lock(d.order_id);
  -- F3-05B.4 END
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT t.* INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch FOR UPDATE;
  -- F3-05B.4 BEGIN
  v_cancelled := EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = d.order_id AND c.account_id = p_account);
  -- F3-05B.4 END

  -- Idempotent: the same final outcome again changes nothing.
  IF d.status = p_outcome THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', d.status);
  END IF;
  IF d.status NOT IN ('claimed', 'sending') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_state', 'status', d.status);
  END IF;
  IF p_outcome IN ('sent', 'uncertain') AND d.status <> 'sending' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_state', 'status', d.status);
  END IF;

  IF p_outcome = 'sent' THEN
    UPDATE public.order_template_dispatches
       SET status = 'sent', finished_at = now(), message_row_id = p_message_row_id, wamid = p_wamid, error_code = NULL, error_detail = NULL
     WHERE id = p_dispatch;
    PERFORM public.order_logistics_log(p_account, d.order_id, d.evidence_document_id, p_dispatch, p_actor, v_name, 'template_sent', 'ok', d.attempt, NULL, NULL, '{}'::jsonb);
  -- F3-05B.4 BEGIN
    -- R6e: the message WAS sent and is now recorded (dispatch `sent`, wamid, message id, history above). A cancelled order does not advance: the packaging is not completed,
    -- the logistics row is not touched, nothing is reactivated and nothing is sent again.
    IF v_cancelled THEN
      SELECT l.status INTO v_order_status FROM public.order_logistics l WHERE l.order_id = d.order_id;
      RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'sent', 'order_status', COALESCE(v_order_status, 'packing'), 'order_cancelled', TRUE);
    END IF;
  -- F3-05B.4 END
    PERFORM public.order_logistics_complete_packaging(p_account, p_actor, v_name, p_dispatch, d.order_id);
    RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'sent', 'order_status', 'ready_for_dispatch');
  END IF;

  UPDATE public.order_template_dispatches
     SET status = p_outcome, finished_at = now(), error_code = p_error_code, error_detail = left(p_error_detail, 300)
   WHERE id = p_dispatch;
  PERFORM public.order_logistics_log(p_account, d.order_id, d.evidence_document_id, p_dispatch, p_actor, v_name,
    CASE p_outcome WHEN 'failed' THEN 'template_failed' ELSE 'template_uncertain' END, 'error', d.attempt, p_error_code, NULL, '{}'::jsonb);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', p_outcome, 'order_status', 'packing');
END;
$$;
ALTER FUNCTION public.finish_template_dispatch(UUID, UUID, UUID, TEXT, UUID, TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.finish_template_dispatch(UUID, UUID, UUID, TEXT, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.finish_template_dispatch(UUID, UUID, UUID, TEXT, UUID, TEXT, TEXT, TEXT) TO service_role;

CREATE OR REPLACE FUNCTION public.resolve_template_dispatch(p_account UUID, p_actor UUID, p_dispatch UUID, p_resolution TEXT, p_wamid TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_template_dispatches%ROWTYPE;
  -- F3-05B.4 BEGIN
  v_cancelled BOOLEAN;
  v_order_status TEXT;
  -- F3-05B.4 END
BEGIN
  IF p_resolution IS NULL OR p_resolution NOT IN ('confirmed_sent', 'confirmed_not_sent') THEN
    RAISE EXCEPTION 'invalid_resolution' USING ERRCODE = '22023';
  END IF;
  SELECT t.* INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch AND t.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  -- F3-05B.4 BEGIN
  -- the per-order lock the cancellation takes before it writes (payments -> logistics)
  PERFORM public.order_payments_lock(d.order_id);
  -- F3-05B.4 END
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT t.* INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch FOR UPDATE;
  -- F3-05B.4 BEGIN
  v_cancelled := EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = d.order_id AND c.account_id = p_account);
  -- F3-05B.4 END

  IF d.resolution = p_resolution THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', d.status);
  END IF;
  IF d.status <> 'uncertain' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_uncertain', 'status', d.status);
  END IF;

  IF p_resolution = 'confirmed_sent' THEN
    UPDATE public.order_template_dispatches
       SET status = 'sent', resolution = p_resolution, resolved_by = p_actor, resolved_at = now(), wamid = COALESCE(NULLIF(btrim(p_wamid), ''), wamid), finished_at = now()
     WHERE id = p_dispatch;
    PERFORM public.order_logistics_log(p_account, d.order_id, d.evidence_document_id, p_dispatch, p_actor, v_name, 'template_resolved', 'ok', d.attempt, NULL, NULL,
      jsonb_build_object('resolution', p_resolution));
  -- F3-05B.4 BEGIN
    -- R6e: a person confirmed that the message was sent: the fact is recorded, a cancelled order does not advance
    IF v_cancelled THEN
      SELECT l.status INTO v_order_status FROM public.order_logistics l WHERE l.order_id = d.order_id;
      RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'sent', 'order_status', COALESCE(v_order_status, 'packing'), 'order_cancelled', TRUE);
    END IF;
  -- F3-05B.4 END
    PERFORM public.order_logistics_complete_packaging(p_account, p_actor, v_name, p_dispatch, d.order_id);
    RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'sent', 'order_status', 'ready_for_dispatch');
  END IF;

  UPDATE public.order_template_dispatches
     SET status = 'failed', resolution = p_resolution, resolved_by = p_actor, resolved_at = now(), finished_at = now()
   WHERE id = p_dispatch;
  PERFORM public.order_logistics_log(p_account, d.order_id, d.evidence_document_id, p_dispatch, p_actor, v_name, 'template_resolved', 'ok', d.attempt, NULL, NULL,
    jsonb_build_object('resolution', p_resolution));
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'failed', 'order_status', 'packing');
END;
$$;
ALTER FUNCTION public.resolve_template_dispatch(UUID, UUID, UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.resolve_template_dispatch(UUID, UUID, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_template_dispatch(UUID, UUID, UUID, TEXT, TEXT) TO service_role;
