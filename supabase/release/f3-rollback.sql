-- Phase 3 behaviour rollback WITHOUT any backup. Run in ONE transaction (psql -1), after switching the app back to the previous image.
-- It restores what Phase 3 changed in objects production already had: seven functions, one trigger, one constraint.
-- It DELETES NOTHING: Phase 3 tables and rows stay, unused. It does NOT repair data: whatever people recorded after the deploy remains,
-- and a cancellation or any other operation executed while a switch was on is not undone.
\set ON_ERROR_STOP on

DROP TRIGGER IF EXISTS order_shipments_capture_arrival ON public.order_shipments;

-- Phase 3 switches off, in every account. Only what exists: the deploy may have stopped half way through the migrations.
DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT s.t, s.c FROM (VALUES
      ('late_cancellation_settings', 'decisions_enabled'),
      ('late_cancellation_settings', 'execution_enabled'),
      ('late_cancellation_settings', 'requests_enabled'),
      ('logistics_incident_rules', 'enabled'),
      ('logistics_incident_settings', 'enabled'),
      ('logistics_policy_rules', 'enabled'),
      ('logistics_policy_runner_accounts', 'enabled'),
      ('logistics_policy_runner_accounts', 'engine_rules_enabled'),
      ('non_pickup_case_settings', 'enabled'),
      ('non_pickup_unit_settings', 'enabled'),
      ('order_advance_settings', 'enabled'),
      ('order_cancellation_refund_settings', 'recording_enabled'),
      ('recovery_candidate_settings', 'identification_enabled'),
      ('shalom_no_pickup_settings', 'enabled'),
      ('shalom_pickup_advisor_settings', 'enabled'),
      ('shalom_pickup_notice_settings', 'enabled'),
      ('shalom_pickup_notice_settings', 'send_enabled')
    ) s(t, c)
    JOIN information_schema.columns x ON x.table_schema = 'public' AND x.table_name = s.t AND x.column_name = s.c LOOP
    EXECUTE format('UPDATE public.%I SET %I = FALSE WHERE %I', r.t, r.c, r.c);
  END LOOP;
END $$;

-- a notice of the new type would not fit the old rule: then the wider rule stays, which the previous image tolerates
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.notifications WHERE type = 'shalom_pickup_advisor') THEN
    ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_pickup_advisor_unlinked;
    ALTER TABLE public.notifications DROP CONSTRAINT notifications_type_check;
    ALTER TABLE public.notifications ADD CONSTRAINT notifications_type_check CHECK (type IN ('conversation_assigned', 'shipment_destination_alert'));
  END IF;
END $$;

-- from 20261204000021_order_finalization_pr06.sql
CREATE OR REPLACE FUNCTION public.mark_order_delivered_manual(p_account UUID, p_actor UUID, p_order UUID, p_note TEXT DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  v_status TEXT;
  v_ship TEXT;
  v_existing public.order_manual_deliveries%ROWTYPE;
BEGIN
  SELECT * INTO a FROM public.order_payments_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_payments_lock(p_order);
  SELECT * INTO v_existing FROM public.order_manual_deliveries d WHERE d.order_id = p_order;
  IF FOUND THEN RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'delivered_at', v_existing.delivered_at); END IF;
  SELECT s.tracking_state INTO v_ship FROM public.order_shipments s WHERE s.order_id = p_order AND s.account_id = p_account;
  IF FOUND AND v_ship IN ('active', 'requires_attention', 'delivered') THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'shalom_tracking_active'); END IF;
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order AND l.account_id = p_account;
  IF v_status IS DISTINCT FROM 'ready_for_dispatch' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_ready_for_dispatch'); END IF;

  INSERT INTO public.order_manual_deliveries (order_id, account_id, delivered_at, note, delivered_by, delivered_by_name)
  VALUES (p_order, p_account, p_now, NULLIF(left(btrim(p_note), 300), ''), p_actor, a.actor_name);
  PERFORM public.order_payments_log(p_account, p_order, NULL, 'order_delivered_manual', p_actor, a.actor_name, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULLIF(left(btrim(p_note), 300), ''),
    jsonb_build_object('delivered_at', p_now), p_now);
  IF EXISTS (SELECT 1 FROM public.order_financials f WHERE f.order_id = p_order) THEN
    PERFORM public.order_payments_evaluate_finalization(p_account, p_order, p_actor, a.actor_name, p_now);
  END IF;
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'delivered_at', p_now);
END;
$$;

-- from 20261204000007_order_template_dispatch_rpcs.sql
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
BEGIN
  IF p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 100
     OR p_template_name IS NULL OR btrim(p_template_name) = '' OR p_template_language IS NULL OR btrim(p_template_language) = '' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);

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

  INSERT INTO public.order_template_dispatches
    (account_id, order_id, request_key, attempt, status, evidence_document_id, conversation_id, template_name, template_language, actor_user_id)
  VALUES
    (p_account, p_order, p_request_key, 1, 'claimed', l.evidence_document_id, v_conversation, p_template_name, p_template_language, p_actor)
  RETURNING * INTO d;
  PERFORM public.order_logistics_log(p_account, p_order, d.evidence_document_id, d.id, p_actor, v_name, 'template_send_started', 'ok', 1, NULL, NULL, '{}'::jsonb);
  RETURN jsonb_build_object('ok', TRUE, 'replay', FALSE, 'dispatch_id', d.id, 'attempt', 1, 'evidence_document_id', d.evidence_document_id, 'conversation_id', d.conversation_id);
END;
$$;

-- from 20261204000007_order_template_dispatch_rpcs.sql
CREATE OR REPLACE FUNCTION public.mark_template_dispatch_sending(p_account UUID, p_actor UUID, p_dispatch UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_template_dispatches%ROWTYPE;
BEGIN
  SELECT * INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch AND t.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF d.status <> 'claimed' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_state', 'status', d.status);
  END IF;
  UPDATE public.order_template_dispatches SET status = 'sending', sending_at = now() WHERE id = p_dispatch;
  RETURN jsonb_build_object('ok', TRUE, 'status', 'sending');
END;
$$;

-- from 20261204000004_order_logistics_security_rpcs.sql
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

-- from 20261204000007_order_template_dispatch_rpcs.sql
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
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT t.* INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch FOR UPDATE;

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

-- from 20261204000007_order_template_dispatch_rpcs.sql
CREATE OR REPLACE FUNCTION public.resolve_template_dispatch(p_account UUID, p_actor UUID, p_dispatch UUID, p_resolution TEXT, p_wamid TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_template_dispatches%ROWTYPE;
BEGIN
  IF p_resolution IS NULL OR p_resolution NOT IN ('confirmed_sent', 'confirmed_not_sent') THEN
    RAISE EXCEPTION 'invalid_resolution' USING ERRCODE = '22023';
  END IF;
  SELECT t.* INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch AND t.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT t.* INTO d FROM public.order_template_dispatches t WHERE t.id = p_dispatch FOR UPDATE;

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

-- from 20261204000004_order_logistics_security_rpcs.sql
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
BEGIN
  IF p_method IS NULL OR p_method NOT IN ('auto', 'manual') THEN
    RAISE EXCEPTION 'invalid_method' USING ERRCODE = '22023';
  END IF;
  IF p_signals IS NULL OR jsonb_typeof(p_signals) <> 'array' OR jsonb_array_length(p_signals) > 10
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_signals) e WHERE jsonb_typeof(e) <> 'string' OR char_length(e #>> '{}') > 40) THEN
    RAISE EXCEPTION 'invalid_signals' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);

  SELECT * INTO d FROM public.order_documents x WHERE x.id = p_doc AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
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
