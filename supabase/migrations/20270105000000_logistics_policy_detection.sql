-- ============================================================
-- 20270105000000_logistics_policy_detection
--
-- Fase 3 · F3-01B: the six rules that depend on a business decision (AUD-04, 05, 06, 09, 11, 13).
-- This file prepares their configuration and detection; it DECIDES NOTHING. There is no default deadline, required field or signal, no
-- account has a row, and a rule cannot be switched on without its criterion AND the reference of who approved it.
--
-- Purely additive: one new table and new functions. The engine of 20261209000000 / 20261210000000 (AUD-01/03/07/08/14) is not touched.
-- Orders, logistics, packaging, shipments, documents and payments are only READ; the only writes are to logistics_incident* tables.
-- NOTHING RUNS BY ITSELF: no cron, trigger, route or notification. The engine never resolves an incident.
--
-- The same file serves the production line, where two objects exist that this branch does not have (order_logistics.packaging_mode and
-- order_admin_closures): both are read only when present.
-- ============================================================

-- AUD-04 criterion: {"<field>": "<stage from which it is required>"}. DNI and the guide can never be required to confirm a sale.
CREATE OR REPLACE FUNCTION public.logistics_policy_required_from_valid(p JSONB)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN p IS NULL OR jsonb_typeof(p) <> 'object' OR p = '{}'::jsonb THEN FALSE
              ELSE NOT EXISTS (
                SELECT 1 FROM jsonb_each(p) e
                 WHERE e.key NOT IN ('dni', 'department', 'order_description', 'shalom_guide')
                    OR jsonb_typeof(e.value) <> 'string'
                    OR (e.value #>> '{}') NOT IN ('confirmed', 'voucher_validated', 'packing', 'ready_for_dispatch')
                    OR (e.key IN ('dni', 'shalom_guide') AND (e.value #>> '{}') = 'confirmed'))
         END
$$;

CREATE TABLE IF NOT EXISTS public.logistics_policy_rules (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  type_code TEXT NOT NULL REFERENCES public.logistics_incident_types(code),
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  -- AUD-05 / 06 / 09 / 11: hours before the situation is an incident. No default on purpose.
  threshold_hours INTEGER,
  -- AUD-04
  required_from JSONB,
  -- AUD-13
  signals TEXT[],
  approved_by_name TEXT,
  approval_reference TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID,
  PRIMARY KEY (account_id, type_code),
  CONSTRAINT logistics_policy_rules_codes CHECK (type_code IN ('AUD-04', 'AUD-05', 'AUD-06', 'AUD-09', 'AUD-11', 'AUD-13')),
  CONSTRAINT logistics_policy_rules_threshold CHECK (
    threshold_hours IS NULL OR (type_code IN ('AUD-05', 'AUD-06', 'AUD-09', 'AUD-11') AND threshold_hours BETWEEN 1 AND 2160)),
  CONSTRAINT logistics_policy_rules_required_from CHECK (
    required_from IS NULL OR (type_code = 'AUD-04' AND public.logistics_policy_required_from_valid(required_from))),
  CONSTRAINT logistics_policy_rules_signals CHECK (
    signals IS NULL OR (type_code = 'AUD-13' AND cardinality(signals) >= 1 AND array_position(signals, NULL) IS NULL
                        AND signals <@ ARRAY['voucher_contradiction', 'shared_guide']::text[])),
  CONSTRAINT logistics_policy_rules_enabled_needs_approval CHECK (
    NOT enabled OR (
      COALESCE(btrim(approved_by_name), '') <> '' AND COALESCE(btrim(approval_reference), '') <> ''
      AND CASE type_code WHEN 'AUD-04' THEN required_from IS NOT NULL WHEN 'AUD-13' THEN signals IS NOT NULL ELSE threshold_hours IS NOT NULL END))
);

ALTER TABLE public.logistics_policy_rules ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.logistics_policy_rules FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.logistics_policy_rules TO authenticated, service_role;
GRANT INSERT, UPDATE ON public.logistics_policy_rules TO service_role;
DROP POLICY IF EXISTS logistics_policy_rules_select ON public.logistics_policy_rules;
CREATE POLICY logistics_policy_rules_select ON public.logistics_policy_rules FOR SELECT USING (public.order_logistics_access(account_id));

-- Orders nobody has to work on any more. `p_payments` (AUD-11): money still has to be reconciled after a delivery or a closure.
CREATE OR REPLACE FUNCTION public.logistics_policy_order_out(p_account UUID, p_order UUID, p_payments BOOLEAN DEFAULT FALSE)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_order)
     OR EXISTS (SELECT 1 FROM public.confirmed_order_list_exclusions e WHERE e.account_id = p_account AND e.order_id = p_order) THEN
    RETURN TRUE;
  END IF;
  IF p_payments THEN
    RETURN FALSE;
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries m WHERE m.account_id = p_account AND m.order_id = p_order)
     OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = p_order AND f.cleared_at IS NULL)
     OR EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = p_order AND s.logistic_status = 'delivered') THEN
    RETURN TRUE;
  END IF;
  IF to_regclass('public.order_admin_closures') IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM public.order_admin_closures a WHERE a.account_id = p_account AND a.order_id = p_order) THEN
      RETURN TRUE;
    END IF;
  END IF;
  RETURN FALSE;
END; $$;
ALTER FUNCTION public.logistics_policy_order_out(UUID, UUID, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_policy_order_out(UUID, UUID, BOOLEAN) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- The situations of one rule NOW. due_at = from when it counts as an incident (threshold applied). Rows not yet due are returned too:
-- a situation that is still there is not "gone" because someone changed the deadline. Read-only, internal. Subject is always an order.
-- Evidence carries ids, codes and fixed words only.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.logistics_policy_candidates(
  p_account UUID, p_type TEXT, p_hours INTEGER, p_required JSONB, p_signals TEXT[]
) RETURNS TABLE (subject_id UUID, cause_key TEXT, fingerprint TEXT, subject_at TIMESTAMPTZ, due_at TIMESTAMPTZ, evidence JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  -- AUD-04: a field the approved criterion requires at the stage the order has reached is empty. One incident per field.
  SELECT o.id, r.key, ''::text, o.confirmed_at, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'missing=' || r.key || ' stage=' || COALESCE(l.status, 'pending_voucher')))
    FROM public.order_confirmations o
    LEFT JOIN public.order_logistics l ON l.order_id = o.id AND l.account_id = p_account
    CROSS JOIN LATERAL jsonb_each_text(p_required) r
   WHERE p_type = 'AUD-04' AND o.account_id = p_account
     AND array_position(ARRAY['pending_voucher', 'voucher_validated', 'packing', 'ready_for_dispatch'], COALESCE(l.status, 'pending_voucher'))
         >= array_position(ARRAY['confirmed', 'voucher_validated', 'packing', 'ready_for_dispatch'], r.value)
     AND CASE r.key
           WHEN 'dni' THEN COALESCE(btrim(o.dni), '') = ''
           WHEN 'department' THEN COALESCE(btrim(o.department), '') = ''
           WHEN 'order_description' THEN COALESCE(btrim(o.order_description), '') = ''
           -- only Shalom orders have a guide of this kind; a registered shipment or a readable voucher guide is enough
           WHEN 'shalom_guide' THEN
             NOT EXISTS (SELECT 1 FROM public.order_tracking_modes t WHERE t.account_id = p_account AND t.order_id = o.id AND t.tracking_mode = 'manual')
             AND NOT EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = o.id)
             AND NOT EXISTS (SELECT 1 FROM public.order_documents d CROSS JOIN LATERAL public.order_shipments_voucher_guide(d.reviewed_data) g
                              WHERE d.id = l.voucher_document_id AND d.account_id = p_account AND g.guide_state = 'ok')
           ELSE FALSE
         END
     AND NOT public.logistics_policy_order_out(p_account, o.id)

  UNION ALL
  -- AUD-05: confirmed and NOTHING has happened: no logistics step, live document, shipment, agency choice or payment.
  SELECT o.id, ''::text, ''::text, o.confirmed_at, o.confirmed_at + make_interval(hours => p_hours),
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'confirmed_without_progress'))
    FROM public.order_confirmations o
   WHERE p_type = 'AUD-05' AND o.account_id = p_account
     AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = o.id AND l.account_id = p_account AND l.status <> 'pending_voucher')
     AND NOT EXISTS (SELECT 1 FROM public.order_documents d WHERE d.order_id = o.id AND d.account_id = p_account
                        AND d.status NOT IN ('rejected', 'superseded', 'discarded'))
     AND NOT EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = o.id AND s.account_id = p_account)
     AND NOT EXISTS (SELECT 1 FROM public.order_tracking_modes t WHERE t.order_id = o.id AND t.account_id = p_account)
     AND NOT EXISTS (SELECT 1 FROM public.order_payments p WHERE p.order_id = o.id AND p.account_id = p_account AND p.status IN ('recorded', 'confirmed'))
     AND NOT public.logistics_policy_order_out(p_account, o.id)

  UNION ALL
  -- AUD-06: voucher validated, packaging not started. Not for orders that do not go through this step: the simplified Shalom mode
  -- (packaging_mode = 'voucher_direct', production line), other agencies, or a parcel the carrier already moves.
  SELECT o.id, ''::text, l.voucher_document_id::text, o.confirmed_at, l.validated_at + make_interval(hours => p_hours),
         jsonb_build_array(jsonb_build_object('kind', 'order_document', 'ref_id', l.voucher_document_id, 'note', 'voucher_validated_without_packaging'))
    FROM public.order_logistics l
    JOIN public.order_confirmations o ON o.id = l.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-06' AND l.account_id = p_account AND l.status = 'voucher_validated'
     AND (to_jsonb(l) ->> 'packaging_mode') IS DISTINCT FROM 'voucher_direct'
     AND NOT EXISTS (SELECT 1 FROM public.order_tracking_modes t WHERE t.order_id = o.id AND t.account_id = p_account AND t.tracking_mode = 'manual')
     AND NOT EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = o.id AND s.account_id = p_account
                        AND s.logistic_status IN ('in_transit', 'at_destination', 'delivered'))
     AND NOT public.logistics_policy_order_out(p_account, o.id)

  UNION ALL
  -- AUD-09: Shalom only (other agencies have no automatic tracking). Age of the last GOOD answer, not of the last status change.
  -- Excluded: stopped by a person, suspended by a voucher contradiction (AUD-13) and "not found" (AUD-08).
  SELECT o.id, ''::text, s.identifier_version::text, o.confirmed_at,
         COALESCE(s.last_success_at, GREATEST(s.created_at, (SELECT max(ev.created_at) FROM public.order_shipment_events ev
                                                              WHERE ev.account_id = p_account AND ev.order_id = s.order_id
                                                                AND ev.event_type = 'identifier_corrected')))
           + make_interval(hours => p_hours),
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note',
           'shalom_stale last_error=' || COALESCE(s.last_error_code, 'none') || CASE WHEN s.last_success_at IS NULL THEN ' never_answered' ELSE '' END))
    FROM public.order_shipments s
    JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
    LEFT JOIN public.order_logistics l ON l.order_id = s.order_id AND l.account_id = p_account
   WHERE p_type = 'AUD-09' AND s.account_id = p_account AND s.tracking_state IN ('active', 'requires_attention') AND s.suspended_at IS NULL
     AND public.order_ui_status(l.status, s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) IS DISTINCT FROM 'not_found'
     AND NOT EXISTS (SELECT 1 FROM public.order_tracking_modes t WHERE t.order_id = o.id AND t.account_id = p_account AND t.tracking_mode = 'manual')
     AND NOT public.logistics_policy_order_out(p_account, o.id)

  UNION ALL
  -- AUD-11: a registered payment nobody has confirmed or rejected. One incident per payment. Same trust cut-off as AUD-14.
  SELECT o.id, p.id::text, ''::text, o.confirmed_at, p.registered_at + make_interval(hours => p_hours),
         jsonb_build_array(jsonb_build_object('kind', 'payment', 'ref_id', p.id, 'note', 'payment_recorded_not_confirmed'))
    FROM public.order_payments p
    JOIN public.order_confirmations o ON o.id = p.order_id AND o.account_id = p_account
    JOIN public.order_payment_settings ps ON ps.account_id = p_account AND ps.order_payments_enabled AND ps.balance_trusted_since IS NOT NULL
   WHERE p_type = 'AUD-11' AND p.account_id = p_account AND p.status = 'recorded' AND o.confirmed_at >= ps.balance_trusted_since
     AND NOT public.logistics_policy_order_out(p_account, o.id, TRUE)

  UNION ALL
  -- AUD-13 (a): WACRM itself suspended the tracking because the validated voucher contradicts the guide of the order.
  SELECT o.id, 'voucher_contradiction'::text, COALESCE(s.suspended_document_id::text, ''), o.confirmed_at, s.suspended_at,
         jsonb_build_array(CASE WHEN s.suspended_document_id IS NULL THEN jsonb_build_object('kind', 'note', 'note', 'voucher_contradiction')
                                ELSE jsonb_build_object('kind', 'order_document', 'ref_id', s.suspended_document_id, 'note', 'voucher_contradiction') END)
    FROM public.order_shipments s
    JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-13' AND 'voucher_contradiction' = ANY (p_signals) AND s.account_id = p_account
     AND s.suspended_reason = 'voucher_contradiction' AND s.suspended_at IS NOT NULL
     AND NOT public.logistics_policy_order_out(p_account, o.id)

  UNION ALL
  -- AUD-13 (b): the same guide tracked on two live orders of the account. A repeated FILE is never a signal: an operator may allow it.
  SELECT o.id, 'shared_guide'::text, s.identifier_version::text, o.confirmed_at, s.created_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'shared_guide with_order=' || x.order_id))
    FROM public.order_shipments s
    JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
    JOIN LATERAL (
      SELECT y.order_id FROM public.order_shipments y
       WHERE y.account_id = p_account AND y.tracking_number = s.tracking_number AND y.tracking_code = s.tracking_code
         AND y.order_id <> s.order_id AND y.tracking_state <> 'stopped'
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = y.order_id)
       ORDER BY y.order_id LIMIT 1
    ) x ON TRUE
   WHERE p_type = 'AUD-13' AND 'shared_guide' = ANY (p_signals) AND s.account_id = p_account AND s.tracking_state <> 'stopped'
     AND NOT public.logistics_policy_order_out(p_account, o.id)
$$;
ALTER FUNCTION public.logistics_policy_candidates(UUID, TEXT, INTEGER, JSONB, TEXT[]) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_policy_candidates(UUID, TEXT, INTEGER, JSONB, TEXT[]) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- One run of one of these rules for one account. Same incident lifecycle, history, locks and detection ledger as run_logistics_detection:
-- never resolves, never duplicates an active incident, reopens only a condition that went away and came back (or a new instance).
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.run_logistics_policy_detection(p_account UUID, p_type TEXT, p_limit INTEGER DEFAULT 100, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_system CONSTANT UUID := '00000000-0000-0000-0000-000000000000';
  v_rule public.logistics_policy_rules%ROWTYPE;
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
     OR p_type NOT IN ('AUD-04', 'AUD-05', 'AUD-06', 'AUD-09', 'AUD-11', 'AUD-13') THEN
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
  SELECT * INTO v_rule FROM public.logistics_policy_rules r WHERE r.account_id = p_account AND r.type_code = p_type AND r.enabled;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'rule_disabled');
  END IF;
  -- A switched-off source must not look like "the problem went away".
  IF (p_type IN ('AUD-09', 'AUD-13')
        AND NOT EXISTS (SELECT 1 FROM public.order_shipment_settings x WHERE x.account_id = p_account AND x.shalom_tracking_enabled))
     OR (p_type = 'AUD-11' AND NOT EXISTS (SELECT 1 FROM public.order_payment_settings x
                                            WHERE x.account_id = p_account AND x.order_payments_enabled AND x.balance_trusted_since IS NOT NULL)) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'source_disabled');
  END IF;
  -- While WACRM holds back its Shalom queries every guide ages: that is the provider, not the orders.
  IF p_type = 'AUD-09' AND EXISTS (SELECT 1 FROM public.shalom_provider_circuit x WHERE x.id = 1 AND x.mode <> 'normal') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'source_unavailable');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('logistics_detect:' || p_account::text || ':' || p_type, 0));
  SELECT * INTO v_type FROM public.logistics_incident_types t WHERE t.code = p_type;

  SELECT COALESCE(jsonb_agg(to_jsonb(k)), '[]'::jsonb) INTO v_current
    FROM public.logistics_policy_candidates(p_account, p_type, v_rule.threshold_hours, v_rule.required_from, v_rule.signals) k;

  -- 1. gone: recorded only. For AUD-09 "gone" is a fresh answer; for the rest, the situation itself no longer exists.
  UPDATE public.logistics_incident_detections x
     SET present = FALSE, cleared_at = p_now
   WHERE x.account_id = p_account AND x.type_code = p_type AND x.present
     AND (x.subject_id, x.cause_key) NOT IN
         (SELECT k.subject_id, k.cause_key FROM jsonb_to_recordset(v_current) AS k(subject_id UUID, cause_key TEXT, due_at TIMESTAMPTZ)
           WHERE p_type <> 'AUD-09' OR k.due_at <= p_now);
  GET DIAGNOSTICS v_cleared = ROW_COUNT;

  -- 2. new, returned or renewed conditions that are due
  FOR c IN
    SELECT k.subject_id, k.cause_key, k.fingerprint, k.evidence, x.incident_id AS known_incident,
           x.present AS known_present, x.fingerprint AS known_fingerprint, x.cleared_at AS known_cleared_at
      FROM jsonb_to_recordset(v_current) AS k(subject_id UUID, cause_key TEXT, fingerprint TEXT, subject_at TIMESTAMPTZ, due_at TIMESTAMPTZ, evidence JSONB)
      LEFT JOIN public.logistics_incident_detections x
        ON x.account_id = p_account AND x.type_code = p_type AND x.subject_kind = 'order' AND x.subject_id = k.subject_id AND x.cause_key = k.cause_key
     WHERE k.due_at <= p_now
       AND ((x.incident_id IS NULL AND k.subject_at >= v_from)
            OR (x.incident_id IS NOT NULL AND (NOT x.present OR x.fingerprint <> k.fingerprint)))
     ORDER BY k.subject_at, k.subject_id, k.cause_key
     LIMIT p_limit + 1
  LOOP
    IF v_done >= p_limit THEN
      v_more := TRUE;
      EXIT;
    END IF;
    v_done := v_done + 1;
    PERFORM public.logistics_incidents_cause_lock(p_account, p_type, 'order', c.subject_id, c.cause_key);
    v_event := NULL;

    SELECT * INTO v_incident FROM public.logistics_incidents i
     WHERE i.account_id = p_account AND i.type_code = p_type AND i.subject_kind = 'order' AND i.subject_id = c.subject_id
       AND i.cause_key = c.cause_key AND i.status <> 'resolved'
       FOR UPDATE;
    IF FOUND THEN
      v_linked := v_linked + 1;
      IF c.known_incident IS NOT NULL THEN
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
                                     'previous_resolution', v_incident.resolution, 'previous_resolved_at', v_incident.resolved_at,
                                     'previous_resolved_by', v_incident.resolved_by, 'previous_assignee_user_id', v_incident.assignee_user_id);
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
        (account_id, type_code, subject_kind, subject_id, cause_key, order_id, priority, area, detected_at, created_by, updated_at)
      VALUES
        (p_account, p_type, 'order', c.subject_id, c.cause_key, c.subject_id, v_type.default_priority, v_type.default_area, p_now, v_system, p_now)
      RETURNING * INTO v_incident;
      INSERT INTO public.logistics_incident_events
        (account_id, incident_id, version, event_type, from_status, to_status, actor_user_id, actor_name, actor_role, detail)
      VALUES
        (p_account, v_incident.id, 1, 'created', NULL, 'detected', v_system, 'system', 'system',
         jsonb_build_object('source', 'system', 'fingerprint', c.fingerprint,
                            'approval_reference', v_rule.approval_reference, 'threshold_hours', v_rule.threshold_hours))
      RETURNING id INTO v_event;
      v_created := v_created + 1;
    END IF;

    IF v_event IS NOT NULL THEN
      PERFORM public.logistics_incidents_add_evidence_rows(p_account, v_incident.id, v_event, v_system, c.evidence);
    END IF;

    INSERT INTO public.logistics_incident_detections AS d
      (account_id, type_code, subject_kind, subject_id, cause_key, fingerprint, present, first_seen_at, last_seen_at, incident_id)
    VALUES
      (p_account, p_type, 'order', c.subject_id, c.cause_key, c.fingerprint, TRUE, p_now, p_now, v_incident.id)
    ON CONFLICT (account_id, type_code, subject_kind, subject_id, cause_key) DO UPDATE
      SET fingerprint = EXCLUDED.fingerprint, present = TRUE, cleared_at = NULL, last_seen_at = EXCLUDED.last_seen_at,
          incident_id = EXCLUDED.incident_id, occurrences = d.occurrences + 1;
  END LOOP;

  -- 3. unchanged conditions: just seen again. Refreshed at most once a day: rewriting the whole ledger on every run only bloats it.
  UPDATE public.logistics_incident_detections x
     SET last_seen_at = p_now
   WHERE x.account_id = p_account AND x.type_code = p_type AND x.present AND x.last_seen_at <= p_now - interval '24 hours'
     AND (x.subject_id, x.cause_key, x.fingerprint) IN
         (SELECT k.subject_id, k.cause_key, k.fingerprint
            FROM jsonb_to_recordset(v_current) AS k(subject_id UUID, cause_key TEXT, fingerprint TEXT));

  RETURN jsonb_build_object('ok', TRUE, 'rule', p_type, 'created', v_created, 'reopened', v_reopened, 'linked', v_linked,
                            'cleared', v_cleared, 'has_more', v_more);
END; $$;
ALTER FUNCTION public.run_logistics_policy_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_logistics_policy_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_logistics_policy_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) TO service_role;
