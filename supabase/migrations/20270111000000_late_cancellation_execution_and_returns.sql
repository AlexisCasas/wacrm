-- ============================================================
-- 20270111000000_late_cancellation_execution_and_returns
--
-- Fase 3 · F3-03B steps 5-9 and F3-04B (returns that come from a late cancellation). Owner's request of 09/12/2026.
--
-- 1. EXECUTE an approved late cancellation. It reuses cancel_order_confirmation, the cancellation WACRM already runs in production, and
--    only adds conditions in front of it. WHO may execute has not been defined, so it is OFF: `execution_enabled` is FALSE for every
--    account, no screen or route writes it, and the person must also be on the operator-maintained approver list. Nothing is refunded,
--    retained or sent; vouchers, payments, guides and messages are kept.
-- 2. RETURN of a parcel of an order cancelled late: a case of the existing return flow (evidence, verification, hold, proposal, expenses),
--    with no arrival date and therefore no D+20 / D+30 age.
--
-- Additive for every production object: only Phase 3 objects (none applied anywhere) are altered.
-- ============================================================

-- ---------------- 1. execution ----------------
ALTER TABLE public.late_cancellation_settings ADD COLUMN execution_enabled BOOLEAN NOT NULL DEFAULT FALSE;

CREATE TABLE public.late_cancellation_executions (
  account_id UUID NOT NULL,
  request_id UUID NOT NULL,
  order_id UUID NOT NULL,
  decision_version INTEGER NOT NULL,
  reason TEXT NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 300),
  facts JSONB NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  approval_reference TEXT NOT NULL,
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  payload_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, request_id),
  UNIQUE (account_id, request_key),
  FOREIGN KEY (account_id, request_id, decision_version) REFERENCES public.late_cancellation_decisions (account_id, request_id, version),
  FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id)
);
CREATE TRIGGER late_cancellation_executions_immutable BEFORE UPDATE OR DELETE ON public.late_cancellation_executions
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
ALTER TABLE public.late_cancellation_executions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.late_cancellation_executions FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.late_cancellation_executions TO authenticated, service_role;
CREATE POLICY late_cancellation_executions_select ON public.late_cancellation_executions
  FOR SELECT TO authenticated USING (public.logistics_incidents_access(account_id));

-- What stands between this request and executing it RIGHT NOW. Read only.
CREATE FUNCTION public.late_cancellation_execution_blockers(p_account UUID, p_request UUID) RETURNS TEXT[]
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r public.late_cancellation_requests%ROWTYPE;
  d public.late_cancellation_decisions%ROWTYPE;
  f JSONB;
  v TEXT[] := '{}';
BEGIN
  SELECT * INTO r FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.id = p_request;
  IF NOT FOUND THEN RETURN ARRAY['not_found']; END IF;
  IF NOT COALESCE((SELECT s.requests_enabled AND s.decisions_enabled AND s.execution_enabled FROM public.late_cancellation_settings s
                    WHERE s.account_id = p_account), FALSE) THEN v := v || 'execution_disabled'::text; END IF;
  SELECT * INTO d FROM public.late_cancellation_decisions x WHERE x.account_id = p_account AND x.request_id = p_request
   ORDER BY x.version DESC LIMIT 1;
  IF d.version IS NULL OR d.decision <> 'approved' THEN v := v || 'no_approval'::text; END IF;
  f := public.late_cancellation_facts(p_account, r.order_id);
  IF (f ->> 'cancelled')::boolean THEN v := v || 'order_cancelled'::text; END IF;
  IF (f ->> 'delivered')::boolean THEN v := v || 'order_closed'::text; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.logistics_incidents i WHERE i.id = r.incident_id AND i.account_id = p_account AND i.status <> 'resolved') THEN
    v := v || 'case_closed'::text;
  END IF;
  IF (f ->> 'payments_unconfirmed')::integer > 0 THEN v := v || 'unconfirmed_payments'::text; END IF;
  IF (f ->> 'paid_confirmed')::numeric > 0 AND f ->> 'advance_decision' IS NULL THEN v := v || 'advance_decision_required'::text; END IF;
  -- the approval was given on what the order looked like then: money, guide or advance decision changing sends it back to review
  IF d.version IS NOT NULL AND d.decision = 'approved' AND (
       (d.facts ->> 'paid_confirmed')::numeric IS DISTINCT FROM (f ->> 'paid_confirmed')::numeric
       OR d.facts ->> 'advance_version' IS DISTINCT FROM f ->> 'advance_version'
       OR d.facts ->> 'logistics_status' IS DISTINCT FROM f ->> 'logistics_status'
       OR d.facts #>> '{guide,identifier_version}' IS DISTINCT FROM f #>> '{guide,identifier_version}'
       OR d.facts #>> '{guide,logistic_status}' IS DISTINCT FROM f #>> '{guide,logistic_status}') THEN
    v := v || 'facts_changed'::text;
  END IF;
  RETURN v;
END $$;
ALTER FUNCTION public.late_cancellation_execution_blockers(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.late_cancellation_execution_blockers(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.late_cancellation_execution_blockers(UUID, UUID) TO service_role;

-- Refusals return {"ok": false, "reason": ...} and write nothing. p_expected_version is the approval the person is looking at.
CREATE FUNCTION public.execute_late_cancellation(
  p_account UUID, p_actor UUID, p_request UUID, p_request_key TEXT, p_expected_version INTEGER, p_reason TEXT, p_ack_paid BOOLEAN DEFAULT FALSE
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public SET lock_timeout = '5s' AS $$
DECLARE
  r public.late_cancellation_requests%ROWTYPE;
  e public.late_cancellation_executions%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_reference TEXT;
  v_hash TEXT;
  v_blockers TEXT[];
  v_version INTEGER;
  v_facts JSONB;
  v_result JSONB;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_request IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$'
     OR p_expected_version IS NULL OR p_expected_version < 1 OR v_reason IS NULL OR char_length(v_reason) > 300 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF NOT COALESCE((SELECT s.requests_enabled AND s.decisions_enabled AND s.execution_enabled FROM public.late_cancellation_settings s
                    WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  SELECT a.approval_reference INTO v_reference FROM public.late_cancellation_approvers a
    JOIN public.profiles p ON p.account_id = a.account_id AND p.user_id = a.user_id AND p.account_role IN ('owner', 'admin', 'agent')
   WHERE a.account_id = p_account AND a.user_id = p_actor;
  IF v_reference IS NULL THEN RAISE EXCEPTION 'approver_required' USING ERRCODE = '42501'; END IF;
  SELECT * INTO r FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.id = p_request;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;

  -- same order as the decision: payments, then tracking
  PERFORM public.order_payments_lock(r.order_id);
  PERFORM public.order_shipments_lock(r.order_id);

  v_hash := md5(jsonb_build_array(p_request, p_actor, p_expected_version, v_reason, p_ack_paid)::text);
  SELECT * INTO e FROM public.late_cancellation_executions x WHERE x.account_id = p_account AND x.request_key = p_request_key;
  IF FOUND THEN
    IF e.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE);
  END IF;
  SELECT COALESCE(max(d.version), 0) INTO v_version FROM public.late_cancellation_decisions d WHERE d.account_id = p_account AND d.request_id = p_request;
  IF v_version <> p_expected_version THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'version', v_version); END IF;
  v_blockers := public.late_cancellation_execution_blockers(p_account, p_request);
  IF cardinality(v_blockers) > 0 THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', v_blockers[1], 'blockers', to_jsonb(v_blockers));
  END IF;
  v_facts := public.late_cancellation_facts(p_account, r.order_id);

  -- the existing cancellation: its own permissions (Supervisor and acknowledgement when money was confirmed) still apply
  v_result := public.cancel_order_confirmation(p_account, p_actor, r.order_id, v_reason, p_ack_paid, now());
  IF NOT (v_result ->> 'ok')::boolean THEN RETURN jsonb_build_object('ok', FALSE, 'reason', v_result ->> 'reason'); END IF;

  INSERT INTO public.late_cancellation_executions
    (account_id, request_id, order_id, decision_version, reason, facts, actor_user_id, actor_name, approval_reference, request_key, payload_hash)
  SELECT p_account, p_request, r.order_id, v_version, v_reason, v_facts, p_actor,
         COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown'), v_reference, p_request_key, v_hash
    FROM public.profiles p WHERE p.account_id = p_account AND p.user_id = p_actor;
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'refund_required', v_result -> 'refund_required',
                            'shipment_stopped', v_result -> 'shipment_stopped');
END $$;
ALTER FUNCTION public.execute_late_cancellation(UUID, UUID, UUID, TEXT, INTEGER, TEXT, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.execute_late_cancellation(UUID, UUID, UUID, TEXT, INTEGER, TEXT, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.execute_late_cancellation(UUID, UUID, UUID, TEXT, INTEGER, TEXT, BOOLEAN) TO service_role;

-- ---------------- 2. parcels that come back because the order was cancelled late ----------------
ALTER TABLE public.non_pickup_cases ADD COLUMN origin TEXT NOT NULL DEFAULT 'non_pickup' CHECK (origin IN ('non_pickup', 'cancellation'));
ALTER TABLE public.non_pickup_cases ALTER COLUMN arrival_date DROP NOT NULL, ALTER COLUMN arrival_basis DROP NOT NULL;
ALTER TABLE public.non_pickup_cases ADD CONSTRAINT non_pickup_cases_arrival_by_origin CHECK (
  CASE WHEN origin = 'non_pickup' THEN arrival_date IS NOT NULL AND arrival_basis IS NOT NULL
       ELSE arrival_date IS NULL AND arrival_basis IS NULL END);

CREATE FUNCTION public.open_cancellation_return_case(p_account UUID, p_actor UUID, p_order UUID, p_reason TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  c public.non_pickup_cases%ROWTYPE;
  s public.order_shipments%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_hash TEXT;
  v_masked TEXT;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_order IS NULL OR v_reason IS NULL OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO a FROM public.non_pickup_actor(p_account, p_actor);
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_open:' || p_account::text || ':' || p_order::text, 0));
  PERFORM public.order_logistics_require_order(p_account, p_order);

  IF NOT EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = p_account AND x.order_id = p_order)
     OR NOT EXISTS (SELECT 1 FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.order_id = p_order) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_a_late_cancellation');
  END IF;
  -- an open case of this order (for instance a non-pickup one) already follows the parcel
  SELECT * INTO c FROM public.non_pickup_cases x WHERE x.account_id = p_account AND x.order_id = p_order AND x.management_status <> 'resolved';
  IF FOUND THEN RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'case_id', c.id, 'row_version', c.row_version); END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id = p_account AND d.order_id = p_order) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_closed');
  END IF;
  SELECT * INTO s FROM public.order_shipments x WHERE x.account_id = p_account AND x.order_id = p_order;
  IF FOUND THEN
    IF s.logistic_status = 'delivered' OR s.tracking_state = 'delivered' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_closed'); END IF;
    v_hash := left(md5(s.tracking_number || '|' || s.tracking_code), 12);
    v_masked := public.order_shipments_mask(s.tracking_number);
  ELSIF EXISTS (SELECT 1 FROM public.order_manual_carrier_packaging p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'processed') THEN
    v_hash := 'manual';
    v_masked := '';
  ELSE
    -- the parcel never left the warehouse
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'nothing_to_return');
  END IF;
  SELECT * INTO c FROM public.non_pickup_cases x WHERE x.account_id = p_account AND x.order_id = p_order AND x.guide_hash = v_hash;
  IF FOUND THEN RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'case_id', c.id, 'row_version', c.row_version); END IF;

  INSERT INTO public.non_pickup_cases (account_id, order_id, guide_hash, guide_masked, origin)
    VALUES (p_account, p_order, v_hash, v_masked, 'cancellation') RETURNING * INTO c;
  INSERT INTO public.non_pickup_case_events
    (account_id, case_id, order_id, version, action, from_status, to_status, actor_user_id, actor_name, actor_area, reason)
  VALUES (p_account, c.id, p_order, 1, 'opened', NULL, 'in_review', p_actor, a.actor_name, a.actor_area, v_reason);
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'case_id', c.id, 'row_version', 1);
END $$;
ALTER FUNCTION public.open_cancellation_return_case(UUID, UUID, UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.open_cancellation_return_case(UUID, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.open_cancellation_return_case(UUID, UUID, UUID, TEXT) TO service_role;

-- Same list as 20270101000000; only the two expressions for a case without an arrival date differ.
CREATE OR REPLACE FUNCTION public.list_non_pickup_tracking(
  p_account UUID, p_actor UUID, p_filter TEXT, p_status TEXT DEFAULT NULL, p_assignee UUID DEFAULT NULL, p_carrier TEXT DEFAULT NULL,
  p_search TEXT DEFAULT NULL, p_arrived_from DATE DEFAULT NULL, p_arrived_to DATE DEFAULT NULL, p_after UUID DEFAULT NULL,
  p_limit INTEGER DEFAULT 25, p_now TIMESTAMPTZ DEFAULT now()
)
RETURNS TABLE (
  row_id UUID, order_id UUID, case_id UUID, row_version INTEGER, management_status TEXT, assigned_user_id UUID, assigned_name TEXT,
  carrier TEXT, customer_name TEXT, product TEXT, destination TEXT, guide_masked TEXT, arrival_date DATE, days_since_arrival INTEGER,
  age_bucket TEXT, situation TEXT
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_today DATE := (p_now AT TIME ZONE 'America/Lima')::date;
  v_search TEXT := NULLIF(btrim(p_search), '');
BEGIN
  PERFORM public.non_pickup_actor(p_account, p_actor);
  IF p_filter IS NULL OR p_filter NOT IN ('active', 'review_offer', 'abandonment_review', 'requires_review', 'resolved')
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  WITH ev AS MATERIALIZED (
    SELECT e.order_id, e.guide_hash, e.guide_masked, e.arrival_date, e.date_basis, e.outcome
      FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) e
  ), from_cases AS (
    SELECT c.id AS row_id, c.order_id, c.id AS case_id, c.row_version, c.management_status, c.assigned_user_id, c.assigned_name,
           CASE WHEN c.guide_hash = 'manual' THEN 'other' ELSE 'shalom' END::text AS carrier, c.guide_masked, c.arrival_date,
           (v_today - c.arrival_date) AS days_since_arrival,
           CASE WHEN c.arrival_date IS NULL THEN 'not_applicable'
                WHEN v_today - c.arrival_date >= 30 THEN 'abandonment_review'
                WHEN v_today - c.arrival_date >= 20 THEN 'review_offer' ELSE 'not_due' END AS age_bucket,
           CASE WHEN ev.order_id IS NULL THEN 'tracking_unavailable'
                WHEN ev.guide_hash <> c.guide_hash THEN 'guide_changed' ELSE ev.outcome END AS situation
      FROM public.non_pickup_cases c
      LEFT JOIN ev ON ev.order_id = c.order_id
     WHERE c.account_id = p_account
  ), shalom_candidates AS (
    SELECT ev.order_id AS row_id, ev.order_id, NULL::uuid AS case_id, NULL::integer AS row_version, NULL::text AS management_status,
           NULL::uuid AS assigned_user_id, NULL::text AS assigned_name, 'shalom'::text AS carrier, ev.guide_masked,
           CASE WHEN ev.date_basis IN ('calendar_date', 'zoned_timestamp', 'local_timestamp') THEN ev.arrival_date END AS arrival_date,
           CASE WHEN ev.outcome IN ('eligible', 'not_due') AND ev.date_basis IN ('calendar_date', 'zoned_timestamp', 'local_timestamp')
                     AND ev.arrival_date <= v_today THEN v_today - ev.arrival_date END AS days_since_arrival,
           CASE
             WHEN ev.outcome IN ('picked_up', 'cancelled', 'closed', 'not_at_destination') THEN 'not_applicable'
             WHEN ev.outcome IN ('eligible', 'not_due') AND ev.date_basis IN ('calendar_date', 'zoned_timestamp', 'local_timestamp') AND ev.arrival_date <= v_today
               THEN CASE WHEN v_today - ev.arrival_date >= 30 THEN 'abandonment_review'
                         WHEN v_today - ev.arrival_date >= 20 THEN 'review_offer' ELSE 'not_due' END
             ELSE 'requires_review'
           END AS age_bucket,
           ev.outcome AS situation
      FROM ev
     WHERE NOT EXISTS (SELECT 1 FROM public.non_pickup_cases c
                        WHERE c.account_id = p_account AND c.order_id = ev.order_id
                          AND (c.guide_hash = ev.guide_hash OR c.management_status <> 'resolved'))
  ), manual_candidates AS (
    SELECT p.order_id AS row_id, p.order_id, NULL::uuid, NULL::integer, NULL::text, NULL::uuid, NULL::text, 'other'::text, NULL::text,
           NULL::date, NULL::integer, 'requires_review'::text, 'no_arrival_source'::text
      FROM public.order_manual_carrier_packaging p
      JOIN public.order_tracking_modes tm ON tm.account_id = p.account_id AND tm.order_id = p.order_id AND tm.tracking_mode = 'manual'
     WHERE p.account_id = p_account AND p.status = 'processed'
       AND NOT EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = p_account AND x.order_id = p.order_id)
       AND NOT EXISTS (SELECT 1 FROM public.order_manual_deliveries x WHERE x.account_id = p_account AND x.order_id = p.order_id)
       AND NOT EXISTS (SELECT 1 FROM public.order_finalizations x WHERE x.account_id = p_account AND x.order_id = p.order_id AND x.cleared_at IS NULL)
       AND NOT EXISTS (SELECT 1 FROM ev WHERE ev.order_id = p.order_id)
       AND NOT EXISTS (SELECT 1 FROM public.non_pickup_cases c WHERE c.account_id = p_account AND c.order_id = p.order_id)
  ), listed AS (
    SELECT * FROM from_cases
    UNION ALL SELECT * FROM shalom_candidates
    UNION ALL SELECT * FROM manual_candidates
  )
  SELECT r.row_id, r.order_id, r.case_id, r.row_version, r.management_status, r.assigned_user_id, r.assigned_name, r.carrier,
         o.customer_name::text, o.product::text, o.destination::text, r.guide_masked, r.arrival_date, r.days_since_arrival, r.age_bucket, r.situation
    FROM listed r
    JOIN public.order_confirmations o ON o.account_id = p_account AND o.id = r.order_id
   WHERE CASE p_filter
           WHEN 'resolved' THEN r.management_status IS NOT DISTINCT FROM 'resolved'
           WHEN 'active' THEN r.management_status IS DISTINCT FROM 'resolved'
                              AND (r.case_id IS NOT NULL OR r.age_bucket IN ('review_offer', 'abandonment_review'))
           ELSE r.management_status IS DISTINCT FROM 'resolved' AND r.age_bucket = p_filter
         END
     AND (p_status IS NULL OR r.management_status = p_status OR (p_status = 'none' AND r.case_id IS NULL))
     AND (p_assignee IS NULL OR r.assigned_user_id = p_assignee)
     AND (p_carrier IS NULL OR r.carrier = p_carrier)
     AND (v_search IS NULL OR strpos(lower(o.customer_name), lower(v_search)) > 0 OR strpos(lower(o.destination), lower(v_search)) > 0)
     AND (p_arrived_from IS NULL OR r.arrival_date >= p_arrived_from)
     AND (p_arrived_to IS NULL OR r.arrival_date <= p_arrived_to)
     AND (p_after IS NULL OR r.row_id < p_after)
   ORDER BY r.row_id DESC
   LIMIT p_limit + 1;
END;
$$;

-- Same ledger as 20270109000000; a case without an arrival date says so instead of reporting an age milestone.
CREATE OR REPLACE FUNCTION public.get_non_pickup_case_ledger(p_account UUID, p_actor UUID, p_case UUID)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE c public.non_pickup_cases%ROWTYPE; v_days INTEGER;
BEGIN
  PERFORM public.non_pickup_unit_actor(p_account, p_actor);
  SELECT * INTO c FROM public.non_pickup_cases WHERE account_id = p_account AND id = p_case;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_found'); END IF;
  v_days := (now() AT TIME ZONE 'America/Lima')::date - c.arrival_date;
  RETURN jsonb_build_object(
    'ok', TRUE,
    'arrival_date', c.arrival_date,
    'days_since_arrival', v_days,
    'milestone', CASE WHEN c.arrival_date IS NULL THEN 'cancellation_return' WHEN v_days >= 30 THEN 'abandonment_review' WHEN v_days >= 20 THEN 'review_offer' ELSE 'before_review' END,
    'paid_confirmed', (SELECT COALESCE(sum(p.amount), 0) FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = c.order_id AND p.status = 'confirmed'),
    'payments_unconfirmed', (SELECT count(*) FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = c.order_id AND p.status = 'recorded'),
    'advance', (SELECT jsonb_build_object('decision', d.decision, 'planned_amount', d.planned_amount) FROM public.order_advance_decisions d
                 WHERE d.account_id = p_account AND d.order_id = c.order_id ORDER BY d.version DESC LIMIT 1),
    'refunded', (SELECT m.refunded FROM public.order_advance_money(p_account, c.order_id) m),
    'customer_waiting', public.non_pickup_customer_waiting(p_account, c.order_id),
    'customer_history', (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', r.kind, 'note', r.note, 'actor_name', r.actor_name, 'created_at', r.created_at)
                                                   ORDER BY r.version DESC), '[]'::jsonb)
                           FROM public.non_pickup_customer_returns r WHERE r.account_id = p_account AND r.order_id = c.order_id),
    'expenses', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', x.id, 'concept', x.concept, 'amount', x.amount, 'spent_on', x.spent_on,
                                             'reference', x.reference, 'actor_name', x.actor_name, 'void_reason', v.reason) ORDER BY x.created_at), '[]'::jsonb)
                   FROM public.non_pickup_expenses x LEFT JOIN public.non_pickup_expense_voids v ON v.expense_id = x.id
                  WHERE x.account_id = p_account AND x.case_id = c.id),
    'expenses_total', (SELECT COALESCE(sum(x.amount), 0) FROM public.non_pickup_expenses x WHERE x.account_id = p_account AND x.case_id = c.id
                        AND NOT EXISTS (SELECT 1 FROM public.non_pickup_expense_voids v WHERE v.expense_id = x.id)));
END $$;

-- ---------------- 3. which orders are worth evaluating as recovery candidates ----------------
-- Read only. The application then calls identify_recovery_candidates once per order, each in its own transaction, when a person asks.
-- Orders without a live candidate come first; those with one follow, so that a basis that no longer holds is closed.
CREATE FUNCTION public.list_recovery_identification_targets(p_account UUID, p_actor UUID, p_limit INTEGER DEFAULT 50, p_now TIMESTAMPTZ DEFAULT now())
RETURNS TABLE (order_id UUID) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
#variable_conflict use_column
BEGIN
  PERFORM public.logistics_incidents_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT x.identification_enabled FROM public.recovery_candidate_settings x WHERE x.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 OR p_now IS NULL THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;
  RETURN QUERY
  WITH bases AS (
    SELECT e.order_id FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) e WHERE e.outcome = 'eligible'
    UNION
    SELECT r.order_id FROM public.late_cancellation_requests r
      JOIN public.logistics_incidents i ON i.id = r.incident_id AND i.account_id = r.account_id AND i.status <> 'resolved'
     WHERE r.account_id = p_account
    UNION
    SELECT c.order_id FROM public.recovery_candidates c WHERE c.account_id = p_account AND c.status = 'identified'
  )
  SELECT b.order_id FROM bases b
   ORDER BY EXISTS (SELECT 1 FROM public.recovery_candidates c WHERE c.account_id = p_account AND c.order_id = b.order_id), b.order_id
   LIMIT p_limit;
END $$;
ALTER FUNCTION public.list_recovery_identification_targets(UUID, UUID, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_recovery_identification_targets(UUID, UUID, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_recovery_identification_targets(UUID, UUID, INTEGER, TIMESTAMPTZ) TO service_role;
