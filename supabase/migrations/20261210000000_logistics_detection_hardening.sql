-- ============================================================
-- 20261210000000_logistics_detection_hardening
--
-- Fase 3 · F3-01B.1: hardening of the detection engine (20261209000000). No new rule, no business threshold, no change to any rule switch.
--   * read cost: partial indexes on the failed rows; the conditions are evaluated once per run instead of three times;
--   * "not current" no longer means "solved" while a retry, refresh or reprocessing is in progress;
--   * AUD-01 waits out the OCR claim lifetime; AUD-03 skips a failure solved by a later validated voucher; AUD-07 follows the latest activity;
--   * a new or returned instance is written to the history, also on an open incident, and a concurrent resolution cannot swallow it.
-- Additive: only indexes are added to existing tables. NOTE for production: CREATE INDEX blocks writes to that table while it builds.
-- ============================================================

CREATE INDEX IF NOT EXISTS order_documents_detect_ocr_failed_idx ON public.order_documents (account_id)
  WHERE kind = 'voucher' AND status = 'pending_review' AND ocr_status = 'failed';
CREATE INDEX IF NOT EXISTS order_template_dispatches_detect_failed_idx ON public.order_template_dispatches (account_id) WHERE status = 'failed';
CREATE INDEX IF NOT EXISTS order_customer_template_dispatches_detect_failed_idx ON public.order_customer_template_dispatches (account_id) WHERE status = 'failed';
CREATE INDEX IF NOT EXISTS order_shipment_voucher_messages_detect_failed_idx ON public.order_shipment_voucher_messages (account_id) WHERE status = 'failed';
CREATE INDEX IF NOT EXISTS order_shipment_messages_detect_failed_idx ON public.order_shipment_messages (account_id)
  WHERE status = 'failed' AND next_attempt_at IS NULL;

CREATE OR REPLACE FUNCTION public.logistics_detection_candidates(p_account UUID, p_type TEXT)
RETURNS TABLE (subject_kind TEXT, subject_id UUID, cause_key TEXT, fingerprint TEXT, subject_at TIMESTAMPTZ, evidence JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  -- AUD-01: OCR finished, nothing associated it, still waiting for a person.
  SELECT 'document'::text, d.id, ''::text, ''::text, d.created_at,
         jsonb_build_array(jsonb_build_object('kind', 'order_document', 'ref_id', d.id))
    FROM public.order_documents d
   WHERE p_type = 'AUD-01' AND d.account_id = p_account AND d.kind = 'voucher' AND d.status = 'pending_review'
     AND d.association = 'pending' AND d.order_id IS NULL AND d.ocr_status = 'done'
     -- the same request that finishes the OCR associates afterwards: wait out the claim lifetime the application already uses (OCR_STALE_SECONDS)
     AND (d.ocr_claimed_at IS NULL OR d.ocr_claimed_at <= now() - interval '120 seconds')

  UNION ALL
  -- AUD-03: the last OCR attempt failed and the voucher has not been reviewed.
  SELECT 'document'::text, d.id, ''::text, d.ocr_attempts::text, d.created_at,
         jsonb_build_array(jsonb_build_object('kind', 'order_document', 'ref_id', d.id, 'note', 'ocr_error=' || COALESCE(d.ocr_error_code, 'unknown')))
    FROM public.order_documents d
   WHERE p_type = 'AUD-03' AND d.account_id = p_account AND d.kind = 'voucher' AND d.status = 'pending_review' AND d.ocr_status = 'failed'
     -- solved by another voucher: one of the same order was validated after this file was uploaded
     AND NOT EXISTS (SELECT 1 FROM public.order_documents v WHERE v.order_id = d.order_id AND v.account_id = p_account AND v.kind = 'voucher'
                        AND v.status = 'validated' AND v.validated_at >= d.created_at)
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = d.order_id)

  UNION ALL
  -- AUD-07 (a): the latest packaging dispatch of the order failed.
  SELECT 'order'::text, t.order_id, 'packaging'::text, t.id::text || ':' || t.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=packaging error=' || COALESCE(t.error_code, 'unknown')))
    FROM public.order_template_dispatches t
    JOIN public.order_confirmations o ON o.id = t.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND t.account_id = p_account AND t.status = 'failed'
     -- the latest ACTIVITY, not the latest row: an older dispatch can be retried after a newer one
     AND NOT EXISTS (SELECT 1 FROM public.order_template_dispatches n WHERE n.order_id = t.order_id AND n.account_id = p_account
                        AND (GREATEST(n.created_at, n.claimed_at, n.sending_at, n.finished_at, n.resolved_at), n.created_at, n.id)
                          > (GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at), t.created_at, t.id))
     AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = t.order_id AND l.status = 'ready_for_dispatch')
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = t.order_id)

  UNION ALL
  -- AUD-07 (b): the latest manual customer template of each kind failed.
  SELECT 'order'::text, t.order_id, 'customer:' || t.kind, t.id::text || ':' || t.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=customer_' || t.kind || ' error=' || COALESCE(t.error_code, 'unknown')))
    FROM public.order_customer_template_dispatches t
    JOIN public.order_confirmations o ON o.id = t.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND t.account_id = p_account AND t.status = 'failed'
     AND NOT EXISTS (SELECT 1 FROM public.order_customer_template_dispatches n WHERE n.account_id = p_account AND n.order_id = t.order_id AND n.kind = t.kind
                        AND (GREATEST(n.created_at, n.claimed_at, n.sending_at, n.finished_at, n.resolved_at), n.created_at, n.id)
                          > (GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at), t.created_at, t.id))
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = t.order_id)

  UNION ALL
  -- AUD-07 (c): the voucher notice of the CURRENT guide failed (it is only retried by a person).
  SELECT 'order'::text, m.order_id, 'shipment:voucher'::text, m.id::text || ':' || m.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=shipment_voucher error=' || COALESCE(m.error_code, 'unknown')))
    FROM public.order_shipment_voucher_messages m
    JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.identifier_version = m.identifier_version
    JOIN public.order_confirmations o ON o.id = m.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND m.account_id = p_account AND m.status = 'failed' AND s.logistic_status IS DISTINCT FROM 'delivered'
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = m.order_id)

  UNION ALL
  -- AUD-07 (d): an automatic destination message of the CURRENT episode failed for good (no retry scheduled).
  SELECT 'order'::text, m.order_id, 'shipment:' || m.kind, m.id::text || ':' || m.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=' || m.kind || ' error=' || COALESCE(m.error_code, 'unknown')))
    FROM public.order_shipment_messages m
    JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.destination_episode = m.destination_episode
    JOIN public.order_confirmations o ON o.id = m.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND m.account_id = p_account AND m.status = 'failed' AND m.next_attempt_at IS NULL AND s.logistic_status = 'at_destination'
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = m.order_id)

  UNION ALL
  -- AUD-08: exactly the state "Pedidos confirmados" shows as not found (single mapping, never re-implemented).
  SELECT 'order'::text, s.order_id, ''::text, s.identifier_version::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'shalom_error=' || COALESCE(s.last_error_code, 'unknown')))
    FROM public.order_shipments s
    JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
    LEFT JOIN public.order_logistics l ON l.order_id = s.order_id
   WHERE p_type = 'AUD-08' AND s.account_id = p_account
     AND s.tracking_state = 'requires_attention'  -- implied by 'not_found' below; lets the (account_id, tracking_state) index narrow the read
     AND public.order_ui_status(l.status, s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) = 'not_found'
     AND NOT EXISTS (SELECT 1 FROM public.order_manual_deliveries x WHERE x.account_id = p_account AND x.order_id = s.order_id)
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = s.order_id)

  UNION ALL
  -- AUD-14: delivered (Shalom or by hand) and the CONFIRMED payments do not cover it. Only where the WACRM balance is trusted (balance_trusted_since).
  SELECT 'order'::text, o.id, ''::text, ''::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'delivered financial_status=' || f.financial_status))
    FROM public.order_confirmations o
    JOIN public.order_financials f ON f.order_id = o.id AND f.account_id = p_account
    JOIN public.order_payment_settings ps ON ps.account_id = p_account AND ps.order_payments_enabled AND ps.balance_trusted_since IS NOT NULL
   WHERE p_type = 'AUD-14' AND o.account_id = p_account AND o.confirmed_at >= ps.balance_trusted_since
     AND f.financial_status IN ('unpaid', 'partially_paid')
     AND (EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = o.id AND s.account_id = p_account AND s.logistic_status = 'delivered')
          OR EXISTS (SELECT 1 FROM public.order_manual_deliveries x WHERE x.account_id = p_account AND x.order_id = o.id))
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = o.id)
$$;
ALTER FUNCTION public.logistics_detection_candidates(UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_detection_candidates(UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- Is something that is no longer "current" still unsolved? Only asked for detections about to be cleared. Read-only, internal.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.logistics_detection_unsettled(p_account UUID, p_type TEXT, p_subject UUID, p_cause TEXT, p_fingerprint TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(CASE
    -- reprocessing is not "associated or reviewed"
    WHEN p_type = 'AUD-01' THEN EXISTS (
      SELECT 1 FROM public.order_documents d WHERE d.id = p_subject AND d.account_id = p_account AND d.status = 'pending_review' AND d.association = 'pending')
    -- an OCR retry in flight; a later validated voucher or a cancellation does solve it
    WHEN p_type = 'AUD-03' THEN EXISTS (
      SELECT 1 FROM public.order_documents d
       WHERE d.id = p_subject AND d.account_id = p_account AND d.status = 'pending_review' AND d.ocr_status IN ('pending', 'failed')
         AND NOT EXISTS (SELECT 1 FROM public.order_documents v WHERE v.order_id = d.order_id AND v.account_id = p_account AND v.kind = 'voucher'
                            AND v.status = 'validated' AND v.validated_at >= d.created_at)
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = d.order_id))
    -- a manual refresh puts the shipment back to `active` and keeps the error: the same guide needs a good answer
    WHEN p_type = 'AUD-08' THEN EXISTS (
      SELECT 1 FROM public.order_shipments s
       WHERE s.account_id = p_account AND s.order_id = p_subject AND s.identifier_version::text = p_fingerprint
         AND s.tracking_state IN ('active', 'requires_attention') AND s.last_error_kind IS NOT NULL
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = s.order_id))
    -- a send that is claimed, sending, uncertain or waiting for its retry has not been sent
    WHEN p_type = 'AUD-07' THEN
      NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_subject)
      AND (
        (p_cause = 'packaging'
          AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = p_subject AND l.status = 'ready_for_dispatch')
          AND COALESCE((SELECT t.status FROM public.order_template_dispatches t WHERE t.order_id = p_subject AND t.account_id = p_account
                         ORDER BY GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at) DESC, t.created_at DESC, t.id DESC
                         LIMIT 1) <> 'sent', FALSE))
        OR (p_cause LIKE 'customer:%'
          AND COALESCE((SELECT t.status FROM public.order_customer_template_dispatches t
                         WHERE t.account_id = p_account AND t.order_id = p_subject AND t.kind = substr(p_cause, 10)
                         ORDER BY GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at) DESC, t.created_at DESC, t.id DESC
                         LIMIT 1) <> 'sent', FALSE))
        OR (p_cause = 'shipment:voucher' AND EXISTS (
          SELECT 1 FROM public.order_shipment_voucher_messages m
            JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.identifier_version = m.identifier_version
           WHERE m.order_id = p_subject AND m.account_id = p_account AND m.status NOT IN ('sent', 'skipped') AND s.logistic_status IS DISTINCT FROM 'delivered'))
        OR (p_cause LIKE 'shipment:destination%' AND EXISTS (
          SELECT 1 FROM public.order_shipment_messages m
            JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.destination_episode = m.destination_episode
           WHERE m.order_id = p_subject AND m.account_id = p_account AND m.kind = substr(p_cause, 10) AND m.status NOT IN ('sent', 'skipped')
             AND s.logistic_status = 'at_destination'))
      )
    ELSE FALSE
  END, FALSE)
$$;
ALTER FUNCTION public.logistics_detection_unsettled(UUID, TEXT, UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_detection_unsettled(UUID, TEXT, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.run_logistics_detection(p_account UUID, p_type TEXT, p_limit INTEGER DEFAULT 100, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_system CONSTANT UUID := '00000000-0000-0000-0000-000000000000';
  v_type public.logistics_incident_types%ROWTYPE;
  v_incident public.logistics_incidents%ROWTYPE;
  v_from TIMESTAMPTZ;
  v_enabled BOOLEAN;
  v_event UUID;
  v_detail JSONB;
  v_done INTEGER := 0;
  v_created INTEGER := 0;
  v_reopened INTEGER := 0;
  v_linked INTEGER := 0;
  v_cleared INTEGER := 0;
  v_more BOOLEAN := FALSE;
  v_current JSONB;
  c RECORD;
BEGIN
  IF p_account IS NULL OR p_type IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 500 OR p_now IS NULL
     OR p_type NOT IN ('AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14') THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  SELECT s.enabled, s.detect_from INTO v_enabled, v_from
    FROM public.logistics_incident_settings s
    JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
   WHERE s.account_id = p_account;
  IF v_enabled IS NOT TRUE THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF v_from IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'detect_from_required');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.logistics_incident_rules r WHERE r.account_id = p_account AND r.type_code = p_type AND r.enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'rule_disabled');
  END IF;
  -- A switched-off source must not look like "the problem went away".
  IF (p_type = 'AUD-08' AND NOT EXISTS (SELECT 1 FROM public.order_shipment_settings x WHERE x.account_id = p_account AND x.shalom_tracking_enabled))
     OR (p_type = 'AUD-14' AND NOT EXISTS (SELECT 1 FROM public.order_payment_settings x
                                            WHERE x.account_id = p_account AND x.order_payments_enabled AND x.balance_trusted_since IS NOT NULL)) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'source_disabled');
  END IF;

  -- One detector at a time per account and rule.
  PERFORM pg_advisory_xact_lock(hashtextextended('logistics_detect:' || p_account::text || ':' || p_type, 0));
  SELECT * INTO v_type FROM public.logistics_incident_types t WHERE t.code = p_type;

  -- the conditions of this rule are read ONCE per run
  SELECT COALESCE(jsonb_agg(to_jsonb(k)), '[]'::jsonb) INTO v_current FROM public.logistics_detection_candidates(p_account, p_type) k;

  -- 1. conditions that no longer hold: recorded only, the incident is left to people. "Not current" is not enough: something in progress
  -- (a retry, a refresh, a reprocessing) has not been solved.
  UPDATE public.logistics_incident_detections x
     SET present = FALSE, cleared_at = p_now
   WHERE x.account_id = p_account AND x.type_code = p_type AND x.present
     AND (x.subject_kind, x.subject_id, x.cause_key) NOT IN
         (SELECT k.subject_kind, k.subject_id, k.cause_key FROM jsonb_to_recordset(v_current) AS k(subject_kind TEXT, subject_id UUID, cause_key TEXT))
     AND NOT public.logistics_detection_unsettled(p_account, p_type, x.subject_id, x.cause_key, x.fingerprint);
  GET DIAGNOSTICS v_cleared = ROW_COUNT;

  -- 2. new, returned or renewed conditions
  FOR c IN
    SELECT k.subject_kind, k.subject_id, k.cause_key, k.fingerprint, k.evidence, x.incident_id AS known_incident,
           x.present AS known_present, x.fingerprint AS known_fingerprint, x.cleared_at AS known_cleared_at
      FROM jsonb_to_recordset(v_current) AS k(subject_kind TEXT, subject_id UUID, cause_key TEXT, fingerprint TEXT, subject_at TIMESTAMPTZ, evidence JSONB)
      LEFT JOIN public.logistics_incident_detections x
        ON x.account_id = p_account AND x.type_code = p_type AND x.subject_kind = k.subject_kind AND x.subject_id = k.subject_id AND x.cause_key = k.cause_key
     WHERE (x.incident_id IS NULL AND k.subject_at >= v_from)
        OR (x.incident_id IS NOT NULL AND (NOT x.present OR x.fingerprint <> k.fingerprint))
     ORDER BY k.subject_at, k.subject_id, k.cause_key
     LIMIT p_limit + 1
  LOOP
    IF v_done >= p_limit THEN
      v_more := TRUE;
      EXIT;
    END IF;
    v_done := v_done + 1;
    -- same lock as the human create / reopen functions
    PERFORM public.logistics_incidents_cause_lock(p_account, p_type, c.subject_kind, c.subject_id, c.cause_key);
    v_event := NULL;

    SELECT * INTO v_incident FROM public.logistics_incidents i
     WHERE i.account_id = p_account AND i.type_code = p_type AND i.subject_kind = c.subject_kind AND i.subject_id = c.subject_id
       AND i.cause_key = c.cause_key AND i.status <> 'resolved'
       FOR UPDATE;  -- a person resolving it right now: wait, then see it resolved and reopen instead of losing the new instance
    IF FOUND THEN
      v_linked := v_linked + 1;
      IF c.known_incident IS NOT NULL THEN
        -- returned or renewed while still open: it goes to the history, and whoever is looking at the old version must look again
        UPDATE public.logistics_incidents SET updated_at = p_now, row_version = row_version + 1 WHERE id = v_incident.id
        RETURNING * INTO v_incident;
        INSERT INTO public.logistics_incident_events
          (account_id, incident_id, version, event_type, from_status, to_status, actor_user_id, actor_name, actor_role, reason, detail)
        VALUES
          (p_account, v_incident.id, v_incident.row_version, 'evidence_added', v_incident.status, v_incident.status, v_system, 'system', 'system',
           'condition detected again',
           jsonb_build_object('source', 'system', 'trigger', CASE WHEN c.known_present THEN 'new_instance' ELSE 'returned' END,
                              'fingerprint', c.fingerprint, 'previous_fingerprint', c.known_fingerprint, 'cleared_at', c.known_cleared_at))
        RETURNING id INTO v_event;
      END IF;
    ELSIF c.known_incident IS NOT NULL THEN
      SELECT * INTO v_incident FROM public.logistics_incidents i WHERE i.id = c.known_incident AND i.account_id = p_account FOR UPDATE;
      v_detail := jsonb_build_object('source', 'system', 'trigger', CASE WHEN c.known_present THEN 'new_instance' ELSE 'returned' END,
                                     'fingerprint', c.fingerprint, 'previous_fingerprint', c.known_fingerprint, 'cleared_at', c.known_cleared_at,
                                     'previous_resolution', v_incident.resolution,
                                     'previous_resolved_at', v_incident.resolved_at, 'previous_resolved_by', v_incident.resolved_by,
                                     'previous_assignee_user_id', v_incident.assignee_user_id);
      UPDATE public.logistics_incidents
         SET status = 'detected', assignee_user_id = NULL, assignee_name = NULL, action = NULL, resolution = NULL, started_at = NULL,
             resolved_at = NULL, resolved_by = NULL, resolved_by_name = NULL, reopen_count = reopen_count + 1, updated_at = p_now,
             row_version = row_version + 1
       WHERE id = v_incident.id
      RETURNING * INTO v_incident;
      INSERT INTO public.logistics_incident_events
        (account_id, incident_id, version, event_type, from_status, to_status, actor_user_id, actor_name, actor_role, reason, detail)
      VALUES
        (p_account, v_incident.id, v_incident.row_version, 'reopened', 'resolved', 'detected', v_system, 'system', 'system',
         'condition detected again', v_detail)
      RETURNING id INTO v_event;
      v_reopened := v_reopened + 1;
    ELSE
      INSERT INTO public.logistics_incidents
        (account_id, type_code, subject_kind, subject_id, cause_key, order_id, document_id, priority, area, detected_at, created_by, updated_at)
      VALUES
        (p_account, p_type, c.subject_kind, c.subject_id, c.cause_key,
         CASE WHEN c.subject_kind = 'order' THEN c.subject_id
              ELSE (SELECT d.order_id FROM public.order_documents d WHERE d.id = c.subject_id AND d.account_id = p_account) END,
         CASE WHEN c.subject_kind = 'document' THEN c.subject_id END,
         v_type.default_priority, v_type.default_area, p_now, v_system, p_now)
      RETURNING * INTO v_incident;
      INSERT INTO public.logistics_incident_events
        (account_id, incident_id, version, event_type, from_status, to_status, actor_user_id, actor_name, actor_role, detail)
      VALUES
        (p_account, v_incident.id, 1, 'created', NULL, 'detected', v_system, 'system', 'system',
         jsonb_build_object('source', 'system', 'fingerprint', c.fingerprint))
      RETURNING id INTO v_event;
      v_created := v_created + 1;
    END IF;

    IF v_event IS NOT NULL THEN
      PERFORM public.logistics_incidents_add_evidence_rows(p_account, v_incident.id, v_event, v_system, c.evidence);
    END IF;

    INSERT INTO public.logistics_incident_detections AS d
      (account_id, type_code, subject_kind, subject_id, cause_key, fingerprint, present, first_seen_at, last_seen_at, incident_id)
    VALUES
      (p_account, p_type, c.subject_kind, c.subject_id, c.cause_key, c.fingerprint, TRUE, p_now, p_now, v_incident.id)
    ON CONFLICT (account_id, type_code, subject_kind, subject_id, cause_key) DO UPDATE
      SET fingerprint = EXCLUDED.fingerprint, present = TRUE, cleared_at = NULL, last_seen_at = EXCLUDED.last_seen_at,
          incident_id = EXCLUDED.incident_id, occurrences = d.occurrences + 1;
  END LOOP;

  -- 3. unchanged conditions: just seen again
  UPDATE public.logistics_incident_detections x
     SET last_seen_at = p_now
   WHERE x.account_id = p_account AND x.type_code = p_type AND x.present
     AND (x.subject_kind, x.subject_id, x.cause_key, x.fingerprint) IN
         (SELECT k.subject_kind, k.subject_id, k.cause_key, k.fingerprint
            FROM jsonb_to_recordset(v_current) AS k(subject_kind TEXT, subject_id UUID, cause_key TEXT, fingerprint TEXT));

  RETURN jsonb_build_object('ok', TRUE, 'rule', p_type, 'created', v_created, 'reopened', v_reopened, 'linked', v_linked,
                            'cleared', v_cleared, 'has_more', v_more);
END; $$;
ALTER FUNCTION public.run_logistics_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_logistics_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_logistics_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) TO service_role;
