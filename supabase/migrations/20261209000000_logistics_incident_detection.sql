-- ============================================================
-- 20261209000000_logistics_incident_detection
--
-- Fase 3 · F3-01B: automatic detection of logistics incidents on top of F3-01A (20261208000000). Purely additive: two new tables and new
-- functions. No existing table, column, function or trigger is altered. The sources (orders, documents, templates, messages, shipments,
-- payments) are only READ; the only writes are to logistics_incident* tables.
--
-- NOTHING RUNS BY ITSELF: there is no cron, trigger or application call. A run is one explicit call to run_logistics_detection(account, rule).
-- A run needs ALL of: logistics_mvp_enabled, incidents enabled, detect_from set (which historical cases to examine is not decided for anyone),
-- the rule enabled for the account (default: no row = off) and the source of that rule enabled.
--
-- Implemented rules rest only on states the system already records, with no new deadline:
--   AUD-01  processed voucher still without order        AUD-08  order_ui_status() = 'not_found'
--   AUD-03  voucher OCR failed and not reviewed          AUD-14  delivered with pending balance (trusted balance only)
--   AUD-07  a template send finally failed
-- The other codes cannot be enabled (CHECK on logistics_incident_rules).
--
-- The engine NEVER resolves an incident. When the condition disappears it only records it. A resolved incident is reopened by the engine only if
-- its condition disappeared and came back, or a NEW instance of it appeared (another OCR attempt, send attempt or guide).
-- ============================================================

CREATE TABLE IF NOT EXISTS public.logistics_incident_rules (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  type_code TEXT NOT NULL REFERENCES public.logistics_incident_types(code),
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID,
  PRIMARY KEY (account_id, type_code),
  CONSTRAINT logistics_incident_rules_implemented CHECK (type_code IN ('AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14'))
);

-- What the engine has seen, one row per (rule, subject, cause). `present` = the condition held in the last run of that rule.
CREATE TABLE IF NOT EXISTS public.logistics_incident_detections (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  type_code TEXT NOT NULL REFERENCES public.logistics_incident_types(code),
  subject_kind TEXT NOT NULL,
  subject_id UUID NOT NULL,
  cause_key TEXT NOT NULL,
  -- Identifies the instance of the condition (OCR attempt, send attempt, guide version). A change means it happened again.
  fingerprint TEXT NOT NULL DEFAULT '',
  present BOOLEAN NOT NULL DEFAULT TRUE,
  occurrences INTEGER NOT NULL DEFAULT 1,
  first_seen_at TIMESTAMPTZ NOT NULL,
  last_seen_at TIMESTAMPTZ NOT NULL,
  cleared_at TIMESTAMPTZ,
  incident_id UUID NOT NULL,
  PRIMARY KEY (account_id, type_code, subject_kind, subject_id, cause_key),
  CONSTRAINT logistics_incident_detections_incident_fk FOREIGN KEY (incident_id, account_id)
    REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE,
  CONSTRAINT logistics_incident_detections_shape CHECK (present = (cleared_at IS NULL) AND occurrences >= 1)
);
CREATE INDEX IF NOT EXISTS logistics_incident_detections_incident_idx ON public.logistics_incident_detections (incident_id);

ALTER TABLE public.logistics_incident_rules ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_incident_detections ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.logistics_incident_rules, public.logistics_incident_detections FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.logistics_incident_rules, public.logistics_incident_detections TO authenticated, service_role;
GRANT INSERT, UPDATE ON public.logistics_incident_rules TO service_role;

DROP POLICY IF EXISTS logistics_incident_rules_select ON public.logistics_incident_rules;
CREATE POLICY logistics_incident_rules_select ON public.logistics_incident_rules FOR SELECT USING (public.order_logistics_access(account_id));
DROP POLICY IF EXISTS logistics_incident_detections_select ON public.logistics_incident_detections;
CREATE POLICY logistics_incident_detections_select ON public.logistics_incident_detections FOR SELECT USING (public.logistics_incidents_access(account_id));

-- ---------------------------------------------------------------
-- The conditions that hold NOW for one account and one rule. Read-only (STABLE). Internal: no role may call it directly.
-- subject_at is what detect_from is compared with: order confirmation time, or upload time for a document without order.
-- Evidence carries ids, codes and fixed words only: never a name, phone, DNI or message content.
-- ---------------------------------------------------------------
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

  UNION ALL
  -- AUD-03: the last OCR attempt failed and the voucher has not been reviewed.
  SELECT 'document'::text, d.id, ''::text, d.ocr_attempts::text, d.created_at,
         jsonb_build_array(jsonb_build_object('kind', 'order_document', 'ref_id', d.id, 'note', 'ocr_error=' || COALESCE(d.ocr_error_code, 'unknown')))
    FROM public.order_documents d
   WHERE p_type = 'AUD-03' AND d.account_id = p_account AND d.kind = 'voucher' AND d.status = 'pending_review' AND d.ocr_status = 'failed'
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = d.order_id)

  UNION ALL
  -- AUD-07 (a): the latest packaging dispatch of the order failed.
  SELECT 'order'::text, t.order_id, 'packaging'::text, t.id::text || ':' || t.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=packaging error=' || COALESCE(t.error_code, 'unknown')))
    FROM (SELECT DISTINCT ON (x.order_id) x.* FROM public.order_template_dispatches x
           WHERE x.account_id = p_account ORDER BY x.order_id, x.created_at DESC, x.id DESC) t
    JOIN public.order_confirmations o ON o.id = t.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND t.status = 'failed'
     AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = t.order_id AND l.status = 'ready_for_dispatch')
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = t.order_id)

  UNION ALL
  -- AUD-07 (b): the latest manual customer template of each kind failed.
  SELECT 'order'::text, t.order_id, 'customer:' || t.kind, t.id::text || ':' || t.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=customer_' || t.kind || ' error=' || COALESCE(t.error_code, 'unknown')))
    FROM (SELECT DISTINCT ON (x.order_id, x.kind) x.* FROM public.order_customer_template_dispatches x
           WHERE x.account_id = p_account ORDER BY x.order_id, x.kind, x.created_at DESC, x.id DESC) t
    JOIN public.order_confirmations o ON o.id = t.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND t.status = 'failed'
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
-- One run of one rule for one account. SYSTEM path: it takes no actor, so it can never act in a person's name; its history rows carry the nil
-- user id and actor_role 'system' (no profile can have that id, so the human functions refuse it).
-- p_limit bounds how many incidents a run opens / reopens / links; has_more says there is more to do.
-- ---------------------------------------------------------------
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

  -- 1. conditions that no longer hold: recorded only, the incident is left to people
  UPDATE public.logistics_incident_detections x
     SET present = FALSE, cleared_at = p_now
   WHERE x.account_id = p_account AND x.type_code = p_type AND x.present
     AND (x.subject_kind, x.subject_id, x.cause_key) NOT IN
         (SELECT k.subject_kind, k.subject_id, k.cause_key FROM public.logistics_detection_candidates(p_account, p_type) k)
     -- AUD-08: a manual refresh puts the shipment back to `active` and keeps the error; that is "being checked", not "found". The same guide
     -- is only cleared by a good answer, a correction (new version) or the end of its tracking.
     AND NOT (p_type = 'AUD-08' AND EXISTS (
           SELECT 1 FROM public.order_shipments s
            WHERE s.account_id = p_account AND s.order_id = x.subject_id AND s.identifier_version::text = x.fingerprint
              AND s.tracking_state IN ('active', 'requires_attention') AND s.last_error_kind IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.order_cancellations oc WHERE oc.account_id = p_account AND oc.order_id = s.order_id)));
  GET DIAGNOSTICS v_cleared = ROW_COUNT;

  -- 2. new, returned or renewed conditions
  FOR c IN
    SELECT k.subject_kind, k.subject_id, k.cause_key, k.fingerprint, k.evidence, x.incident_id AS known_incident
      FROM public.logistics_detection_candidates(p_account, p_type) k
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
       AND i.cause_key = c.cause_key AND i.status <> 'resolved';
    IF FOUND THEN
      v_linked := v_linked + 1;
    ELSIF c.known_incident IS NOT NULL THEN
      SELECT * INTO v_incident FROM public.logistics_incidents i WHERE i.id = c.known_incident AND i.account_id = p_account FOR UPDATE;
      v_detail := jsonb_build_object('source', 'system', 'fingerprint', c.fingerprint, 'previous_resolution', v_incident.resolution,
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
         (SELECT k.subject_kind, k.subject_id, k.cause_key, k.fingerprint FROM public.logistics_detection_candidates(p_account, p_type) k);

  RETURN jsonb_build_object('ok', TRUE, 'rule', p_type, 'created', v_created, 'reopened', v_reopened, 'linked', v_linked,
                            'cleared', v_cleared, 'has_more', v_more);
END; $$;
ALTER FUNCTION public.run_logistics_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_logistics_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_logistics_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) TO service_role;
