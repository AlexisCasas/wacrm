-- ============================================================
-- 20270107000000_logistics_engine_runner
--
-- Fase 3 · F3-01B: the five rules that already exist in the detection engine (AUD-01, 03, 07, 08, 14) get what the other six already have:
-- a SIMULATION that writes nothing and a CONTROLLED periodic execution through the same runner (per-account switch, batch limit, minimum
-- interval, no overlap, recorded failures with backoff).
--
-- It switches nothing on: the new account switch is FALSE, no rule row is created, no cron or trigger is added, and the engine itself
-- (run_logistics_detection and its candidates) is not redefined. Turning the older rules on stays an operator action.
-- ============================================================

-- Separate from `enabled`: switching the runner on for the policy rules must not start the older ones.
ALTER TABLE public.logistics_policy_runner_accounts ADD COLUMN IF NOT EXISTS engine_rules_enabled BOOLEAN NOT NULL DEFAULT FALSE;

-- ---------------- simulate ----------------
-- What ONE run (without a batch limit) of run_logistics_detection would do. STABLE: PostgreSQL itself refuses any write in here.
-- The classification mirrors the engine; the SQL test compares both on the same data. Works with the rule off.
CREATE OR REPLACE FUNCTION public.simulate_logistics_engine_detection(
  p_account UUID, p_type TEXT, p_sample INTEGER DEFAULT 20, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
SET statement_timeout = '20s'
AS $$
DECLARE
  v_started TIMESTAMPTZ := clock_timestamp();
  v_from TIMESTAMPTZ;
  v_enabled BOOLEAN;
  v_blockers TEXT[] := ARRAY[]::TEXT[];
  v_result JSONB;
BEGIN
  IF p_account IS NULL OR p_type IS NULL OR p_now IS NULL OR p_sample IS NULL OR p_sample < 0 OR p_sample > 100
     OR p_type NOT IN ('AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_request');
  END IF;

  SELECT s.enabled, s.detect_from INTO v_enabled, v_from
    FROM public.logistics_incident_settings s
    JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
   WHERE s.account_id = p_account;
  IF v_enabled IS NOT TRUE THEN v_blockers := array_append(v_blockers, 'disabled'); END IF;
  IF v_from IS NULL THEN v_blockers := array_append(v_blockers, 'detect_from_required'); END IF;
  IF (p_type = 'AUD-08' AND NOT EXISTS (SELECT 1 FROM public.order_shipment_settings x WHERE x.account_id = p_account AND x.shalom_tracking_enabled))
     OR (p_type = 'AUD-14' AND NOT EXISTS (SELECT 1 FROM public.order_payment_settings x
                                            WHERE x.account_id = p_account AND x.order_payments_enabled AND x.balance_trusted_since IS NOT NULL)) THEN
    v_blockers := array_append(v_blockers, 'source_disabled');
  END IF;

  WITH k AS MATERIALIZED (
    SELECT * FROM public.logistics_detection_candidates(p_account, p_type)
  ), classified AS (
    SELECT k.subject_kind, k.subject_id, k.cause_key, k.subject_at, k.evidence -> 0 ->> 'note' AS note,
           CASE
             -- without a starting date nothing new is eligible
             WHEN x.incident_id IS NULL AND (v_from IS NULL OR k.subject_at < v_from) THEN 'before_detect_from'
             WHEN x.incident_id IS NOT NULL AND x.present AND x.fingerprint = k.fingerprint THEN 'already_tracked'
             WHEN EXISTS (SELECT 1 FROM public.logistics_incidents i
                           WHERE i.account_id = p_account AND i.type_code = p_type AND i.subject_kind = k.subject_kind
                             AND i.subject_id = k.subject_id AND i.cause_key = k.cause_key AND i.status <> 'resolved') THEN 'link'
             WHEN x.incident_id IS NOT NULL THEN 'reopen'
             ELSE 'create'
           END AS outcome
      FROM k
      LEFT JOIN public.logistics_incident_detections x
        ON x.account_id = p_account AND x.type_code = p_type AND x.subject_kind = k.subject_kind
       AND x.subject_id = k.subject_id AND x.cause_key = k.cause_key
  ), gone AS (
    SELECT count(*) AS n FROM public.logistics_incident_detections x
     WHERE x.account_id = p_account AND x.type_code = p_type AND x.present
       AND (x.subject_kind, x.subject_id, x.cause_key) NOT IN (SELECT k.subject_kind, k.subject_id, k.cause_key FROM k)
       AND NOT public.logistics_detection_unsettled(p_account, p_type, x.subject_id, x.cause_key, x.fingerprint)
  ), sample AS (
    SELECT c.* FROM classified c WHERE c.outcome IN ('create', 'reopen', 'link')
     ORDER BY c.subject_at, c.subject_id, c.cause_key LIMIT p_sample
  )
  SELECT jsonb_build_object(
           'would_create', count(*) FILTER (WHERE outcome = 'create'),
           'would_reopen', count(*) FILTER (WHERE outcome = 'reopen'),
           'would_link', count(*) FILTER (WHERE outcome = 'link'),
           'would_clear', (SELECT n FROM gone),
           'already_tracked', count(*) FILTER (WHERE outcome = 'already_tracked'),
           'not_due', 0,
           'before_detect_from', count(*) FILTER (WHERE outcome = 'before_detect_from'),
           'sample', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                 'subject_id', s.subject_id,
                                 'order_id', CASE WHEN s.subject_kind = 'order' THEN s.subject_id
                                                  ELSE (SELECT d.order_id FROM public.order_documents d
                                                         WHERE d.id = s.subject_id AND d.account_id = p_account) END,
                                 'cause_key', s.cause_key, 'outcome', s.outcome, 'note', s.note)
                                 ORDER BY s.subject_at, s.subject_id, s.cause_key) FROM sample s), '[]'::jsonb))
    INTO v_result
    FROM classified;

  RETURN v_result || jsonb_build_object('ok', TRUE, 'rule', p_type, 'blockers', to_jsonb(v_blockers),
                                        'duration_ms', (extract(epoch FROM clock_timestamp() - v_started) * 1000)::integer);
END; $$;
ALTER FUNCTION public.simulate_logistics_engine_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.simulate_logistics_engine_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.simulate_logistics_engine_detection(UUID, TEXT, INTEGER, TIMESTAMPTZ) TO service_role;

-- ---------------- what the periodic runner has to do now ----------------
CREATE OR REPLACE FUNCTION public.logistics_policy_due_runs(p_limit INTEGER DEFAULT 20, p_now TIMESTAMPTZ DEFAULT now())
RETURNS TABLE (account_id UUID, type_code TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT r.account_id, r.type_code
    FROM public.logistics_policy_runner_accounts a
    JOIN LATERAL (
      SELECT p.account_id, p.type_code FROM public.logistics_policy_rules p WHERE p.account_id = a.account_id AND p.enabled
      UNION ALL
      SELECT e.account_id, e.type_code FROM public.logistics_incident_rules e
       WHERE e.account_id = a.account_id AND e.enabled AND a.engine_rules_enabled
    ) r ON TRUE
    LEFT JOIN public.logistics_policy_runner_state s ON s.account_id = r.account_id AND s.type_code = r.type_code
   WHERE a.enabled AND (s.next_attempt_at IS NULL OR s.next_attempt_at <= p_now)
   ORDER BY s.last_started_at NULLS FIRST, r.account_id, r.type_code
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100)
$$;
ALTER FUNCTION public.logistics_policy_due_runs(INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_policy_due_runs(INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.logistics_policy_due_runs(INTEGER, TIMESTAMPTZ) TO service_role;

-- ---------------- one scheduled run of one rule of one account (one transaction per call) ----------------
-- Never waits for another run of the same rule: it answers 'already_running'. A failure undoes its partial writes, is recorded and
-- retried later with a doubling delay (5 minutes, up to 24 hours).
CREATE OR REPLACE FUNCTION public.run_logistics_policy_rule_scheduled(p_account UUID, p_type TEXT, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
SET lock_timeout = '3s'
SET statement_timeout = '20s'
AS $$
DECLARE
  v_runner public.logistics_policy_runner_accounts%ROWTYPE;
  v_state public.logistics_policy_runner_state%ROWTYPE;
  v_started TIMESTAMPTZ := clock_timestamp();
  v_result JSONB;
  v_error TEXT;
  v_failures INTEGER := 0;
  v_next TIMESTAMPTZ;
  v_ms INTEGER;
  v_outcome TEXT;
  v_engine BOOLEAN;
BEGIN
  IF p_account IS NULL OR p_now IS NULL OR p_type IS NULL
     OR p_type NOT IN ('AUD-01', 'AUD-03', 'AUD-04', 'AUD-05', 'AUD-06', 'AUD-07', 'AUD-08', 'AUD-09', 'AUD-11', 'AUD-13', 'AUD-14') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_request');
  END IF;
  SELECT * INTO v_runner FROM public.logistics_policy_runner_accounts a WHERE a.account_id = p_account AND a.enabled;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'runner_disabled');
  END IF;
  v_engine := p_type IN ('AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14');
  IF v_engine AND NOT v_runner.engine_rules_enabled THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'runner_disabled');
  END IF;
  -- the same key the engine locks, so a manual run counts too
  IF NOT pg_try_advisory_xact_lock(hashtextextended('logistics_detect:' || p_account::text || ':' || p_type, 0)) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_running');
  END IF;
  SELECT * INTO v_state FROM public.logistics_policy_runner_state s WHERE s.account_id = p_account AND s.type_code = p_type;
  IF v_state.next_attempt_at > p_now THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_due');
  END IF;

  BEGIN
    IF v_engine THEN
      v_result := public.run_logistics_detection(p_account, p_type, v_runner.per_rule_limit, p_now);
    ELSE
      v_result := public.run_logistics_policy_detection(p_account, p_type, v_runner.per_rule_limit, p_now);
    END IF;
  EXCEPTION WHEN query_canceled OR OTHERS THEN
    v_error := SQLSTATE;
  END;
  v_ms := (extract(epoch FROM clock_timestamp() - v_started) * 1000)::integer;

  IF v_error IS NOT NULL THEN
    v_failures := COALESCE(v_state.consecutive_failures, 0) + 1;
    v_next := p_now + LEAST(make_interval(mins => 5 * (2 ^ LEAST(v_failures - 1, 10))::integer), interval '24 hours');
    v_outcome := 'failed';
    v_result := jsonb_build_object('ok', FALSE, 'reason', 'failed', 'error', v_error);
  ELSE
    -- a full batch leaves work behind: due again at once
    v_next := CASE WHEN (v_result ->> 'has_more')::boolean THEN p_now ELSE p_now + make_interval(mins => v_runner.min_interval_minutes) END;
    v_outcome := CASE WHEN (v_result ->> 'ok')::boolean THEN 'ok' ELSE v_result ->> 'reason' END;
  END IF;

  INSERT INTO public.logistics_policy_runner_state
    (account_id, type_code, last_started_at, last_outcome, last_result, last_duration_ms, consecutive_failures, next_attempt_at)
  VALUES (p_account, p_type, p_now, v_outcome, v_result, v_ms, v_failures, v_next)
  ON CONFLICT (account_id, type_code) DO UPDATE
    SET last_started_at = EXCLUDED.last_started_at, last_outcome = EXCLUDED.last_outcome, last_result = EXCLUDED.last_result,
        last_duration_ms = EXCLUDED.last_duration_ms, consecutive_failures = EXCLUDED.consecutive_failures,
        next_attempt_at = EXCLUDED.next_attempt_at;

  IF v_error IS NOT NULL
     OR COALESCE((v_result ->> 'created')::integer, 0) + COALESCE((v_result ->> 'reopened')::integer, 0)
        + COALESCE((v_result ->> 'linked')::integer, 0) + COALESCE((v_result ->> 'cleared')::integer, 0) > 0 THEN
    INSERT INTO public.logistics_policy_runs (account_id, type_code, finished_at, outcome, result, error_code, duration_ms)
    VALUES (p_account, p_type, p_now, CASE WHEN v_error IS NULL THEN 'changed' ELSE 'failed' END, v_result, v_error, v_ms);
  END IF;
  DELETE FROM public.logistics_policy_runs r
   WHERE r.account_id = p_account AND r.type_code = p_type AND r.finished_at < p_now - interval '90 days';

  RETURN v_result;
END; $$;
ALTER FUNCTION public.run_logistics_policy_rule_scheduled(UUID, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_logistics_policy_rule_scheduled(UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_logistics_policy_rule_scheduled(UUID, TEXT, TIMESTAMPTZ) TO service_role;
