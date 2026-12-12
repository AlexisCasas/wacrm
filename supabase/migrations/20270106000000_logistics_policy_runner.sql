-- ============================================================
-- 20270106000000_logistics_policy_runner
--
-- Fase 3 · F3-01B: what is needed to CONFIGURE, SIMULATE and RUN PERIODICALLY the six rules of 20270105000000.
-- It decides nothing and switches nothing on: no account has a runner row, no rule row is created, and no cron or trigger starts a
-- detection. (The only trigger records who changed a criterion.)
--
-- Purely additive. The detection engine of 20270105000000 and the older engine are not redefined.
-- ============================================================

-- ---------------- history of the criteria: every change, whoever writes it ----------------
CREATE TABLE IF NOT EXISTS public.logistics_policy_rule_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  type_code TEXT NOT NULL,
  changed_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  changed_by UUID,
  enabled BOOLEAN NOT NULL,
  threshold_hours INTEGER,
  required_from JSONB,
  signals TEXT[],
  approved_by_name TEXT,
  approval_reference TEXT
);
CREATE INDEX IF NOT EXISTS logistics_policy_rule_history_idx ON public.logistics_policy_rule_history (account_id, type_code, changed_at DESC);

CREATE OR REPLACE FUNCTION public.logistics_policy_rules_record_history()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'UPDATE'
     AND (OLD.enabled, OLD.threshold_hours, OLD.required_from, OLD.signals, OLD.approved_by_name, OLD.approval_reference)
         IS NOT DISTINCT FROM
         (NEW.enabled, NEW.threshold_hours, NEW.required_from, NEW.signals, NEW.approved_by_name, NEW.approval_reference) THEN
    RETURN NEW;
  END IF;
  INSERT INTO public.logistics_policy_rule_history
    (account_id, type_code, changed_by, enabled, threshold_hours, required_from, signals, approved_by_name, approval_reference)
  VALUES
    (NEW.account_id, NEW.type_code, NEW.updated_by, NEW.enabled, NEW.threshold_hours, NEW.required_from, NEW.signals,
     NEW.approved_by_name, NEW.approval_reference);
  RETURN NEW;
END; $$;
ALTER FUNCTION public.logistics_policy_rules_record_history() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_policy_rules_record_history() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS logistics_policy_rules_history ON public.logistics_policy_rules;
CREATE TRIGGER logistics_policy_rules_history AFTER INSERT OR UPDATE ON public.logistics_policy_rules
  FOR EACH ROW EXECUTE FUNCTION public.logistics_policy_rules_record_history();

-- ---------------- the periodic runner: per account switch (default off), state per rule, short log ----------------
-- The three numbers are technical limits of the runner. None of them is a business deadline (those live in logistics_policy_rules).
CREATE TABLE IF NOT EXISTS public.logistics_policy_runner_accounts (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  per_rule_limit INTEGER NOT NULL DEFAULT 100 CHECK (per_rule_limit BETWEEN 1 AND 500),
  min_interval_minutes INTEGER NOT NULL DEFAULT 60 CHECK (min_interval_minutes BETWEEN 5 AND 10080),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.logistics_policy_runner_state (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  type_code TEXT NOT NULL,
  last_started_at TIMESTAMPTZ,
  last_outcome TEXT,
  last_result JSONB,
  last_duration_ms INTEGER,
  consecutive_failures INTEGER NOT NULL DEFAULT 0,
  next_attempt_at TIMESTAMPTZ,
  PRIMARY KEY (account_id, type_code)
);

-- Only runs that changed something or failed leave a row, and rows older than 90 days are removed by the runner itself.
CREATE TABLE IF NOT EXISTS public.logistics_policy_runs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  type_code TEXT NOT NULL,
  finished_at TIMESTAMPTZ NOT NULL,
  outcome TEXT NOT NULL CHECK (outcome IN ('changed', 'failed')),
  result JSONB,
  error_code TEXT,
  duration_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS logistics_policy_runs_idx ON public.logistics_policy_runs (account_id, type_code, finished_at DESC);

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['logistics_policy_rule_history', 'logistics_policy_runner_accounts', 'logistics_policy_runner_state',
                           'logistics_policy_runs'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated, service_role', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT USING (public.order_logistics_access(account_id))', t || '_select', t);
  END LOOP;
END $$;
-- Switching an account's runner on is an operator action (no screen and no route writes this table).
GRANT INSERT, UPDATE ON public.logistics_policy_runner_accounts TO service_role;

-- ---------------- save a criterion ----------------
-- The only write path of the configuration screen. The actor is re-validated here: owner or admin of THIS account, in a logistics or
-- supervisor area. Optimistic concurrency by updated_at (NULL = "there is no row yet").
CREATE OR REPLACE FUNCTION public.set_logistics_policy_rule(
  p_account UUID, p_actor UUID, p_type TEXT, p_enabled BOOLEAN, p_hours INTEGER, p_required JSONB, p_signals TEXT[],
  p_approved_by TEXT, p_reference TEXT, p_expected_updated_at TIMESTAMPTZ
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
SET lock_timeout = '3s'
AS $$
DECLARE
  v_row public.logistics_policy_rules%ROWTYPE;
  v_by TEXT := NULLIF(btrim(COALESCE(p_approved_by, '')), '');
  v_ref TEXT := NULLIF(btrim(COALESCE(p_reference, '')), '');
  v_at TIMESTAMPTZ := clock_timestamp();
  v_found BOOLEAN;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_enabled IS NULL OR p_type IS NULL
     OR p_type NOT IN ('AUD-04', 'AUD-05', 'AUD-06', 'AUD-09', 'AUD-11', 'AUD-13')
     OR length(v_by) > 120 OR length(v_ref) > 200 THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_request');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles p
                  WHERE p.user_id = p_actor AND p.account_id = p_account AND p.account_role::text IN ('owner', 'admin')
                    AND p.operational_role::text IN ('logistics', 'supervisor'))
     OR NOT EXISTS (SELECT 1 FROM public.order_integration_settings s WHERE s.account_id = p_account AND s.logistics_mvp_enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'forbidden');
  END IF;
  IF p_enabled AND (v_by IS NULL OR v_ref IS NULL
                    OR CASE p_type WHEN 'AUD-04' THEN p_required IS NULL WHEN 'AUD-13' THEN p_signals IS NULL ELSE p_hours IS NULL END) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'approval_required');
  END IF;

  SELECT * INTO v_row FROM public.logistics_policy_rules r WHERE r.account_id = p_account AND r.type_code = p_type FOR UPDATE;
  v_found := FOUND;
  IF v_found AND v_row.updated_at IS DISTINCT FROM p_expected_updated_at OR NOT v_found AND p_expected_updated_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale');
  END IF;

  BEGIN
    IF v_found THEN
      UPDATE public.logistics_policy_rules
         SET enabled = p_enabled, threshold_hours = p_hours, required_from = p_required, signals = p_signals,
             approved_by_name = v_by, approval_reference = v_ref, updated_by = p_actor, updated_at = v_at
       WHERE account_id = p_account AND type_code = p_type;
    ELSE
      INSERT INTO public.logistics_policy_rules
        (account_id, type_code, enabled, threshold_hours, required_from, signals, approved_by_name, approval_reference, updated_by, updated_at)
      VALUES (p_account, p_type, p_enabled, p_hours, p_required, p_signals, v_by, v_ref, p_actor, v_at);
    END IF;
  EXCEPTION
    WHEN check_violation THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'criterion_invalid');
    WHEN unique_violation THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale');
  END;
  RETURN jsonb_build_object('ok', TRUE, 'updated_at', v_at);
END; $$;
ALTER FUNCTION public.set_logistics_policy_rule(UUID, UUID, TEXT, BOOLEAN, INTEGER, JSONB, TEXT[], TEXT, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.set_logistics_policy_rule(UUID, UUID, TEXT, BOOLEAN, INTEGER, JSONB, TEXT[], TEXT, TEXT, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_logistics_policy_rule(UUID, UUID, TEXT, BOOLEAN, INTEGER, JSONB, TEXT[], TEXT, TEXT, TIMESTAMPTZ)
  TO service_role;

-- ---------------- simulate ----------------
-- What ONE run (without a batch limit) would do with a PROPOSED criterion. STABLE: PostgreSQL itself refuses any write in here.
-- The classification mirrors run_logistics_policy_detection; the SQL test compares both on the same data.
CREATE OR REPLACE FUNCTION public.simulate_logistics_policy_detection(
  p_account UUID, p_type TEXT, p_hours INTEGER, p_required JSONB, p_signals TEXT[], p_sample INTEGER DEFAULT 20,
  p_now TIMESTAMPTZ DEFAULT now()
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
     OR p_type NOT IN ('AUD-04', 'AUD-05', 'AUD-06', 'AUD-09', 'AUD-11', 'AUD-13') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_request');
  END IF;
  -- parentheses are required: PL/pgSQL would end an unwrapped IF condition at the first THEN of the CASE
  IF (CASE p_type
       WHEN 'AUD-04' THEN NOT public.logistics_policy_required_from_valid(p_required)
       WHEN 'AUD-13' THEN p_signals IS NULL OR cardinality(p_signals) < 1 OR array_position(p_signals, NULL) IS NOT NULL
                          OR NOT p_signals <@ ARRAY['voucher_contradiction', 'shared_guide']::text[]
       ELSE p_hours IS NULL OR p_hours < 1 OR p_hours > 2160
     END) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'criterion_invalid');
  END IF;

  SELECT s.enabled, s.detect_from INTO v_enabled, v_from
    FROM public.logistics_incident_settings s
    JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
   WHERE s.account_id = p_account;
  IF v_enabled IS NOT TRUE THEN v_blockers := array_append(v_blockers, 'disabled'); END IF;
  IF v_from IS NULL THEN v_blockers := array_append(v_blockers, 'detect_from_required'); END IF;
  IF (p_type IN ('AUD-09', 'AUD-13')
        AND NOT EXISTS (SELECT 1 FROM public.order_shipment_settings x WHERE x.account_id = p_account AND x.shalom_tracking_enabled))
     OR (p_type = 'AUD-11' AND NOT EXISTS (SELECT 1 FROM public.order_payment_settings x
                                            WHERE x.account_id = p_account AND x.order_payments_enabled AND x.balance_trusted_since IS NOT NULL)) THEN
    v_blockers := array_append(v_blockers, 'source_disabled');
  END IF;
  IF p_type = 'AUD-09' AND EXISTS (SELECT 1 FROM public.shalom_provider_circuit x WHERE x.id = 1 AND x.mode <> 'normal') THEN
    v_blockers := array_append(v_blockers, 'source_unavailable');
  END IF;

  WITH k AS MATERIALIZED (
    SELECT * FROM public.logistics_policy_candidates(p_account, p_type, p_hours, p_required, p_signals)
  ), classified AS (
    SELECT k.subject_id, k.cause_key, k.subject_at, k.due_at, k.evidence -> 0 ->> 'note' AS note,
           CASE
             WHEN k.due_at > p_now THEN 'not_due'
             WHEN x.incident_id IS NULL AND k.subject_at < v_from THEN 'before_detect_from'
             WHEN x.incident_id IS NOT NULL AND x.present AND x.fingerprint = k.fingerprint THEN 'already_tracked'
             WHEN EXISTS (SELECT 1 FROM public.logistics_incidents i
                           WHERE i.account_id = p_account AND i.type_code = p_type AND i.subject_kind = 'order'
                             AND i.subject_id = k.subject_id AND i.cause_key = k.cause_key AND i.status <> 'resolved') THEN 'link'
             WHEN x.incident_id IS NOT NULL THEN 'reopen'
             ELSE 'create'
           END AS outcome
      FROM k
      LEFT JOIN public.logistics_incident_detections x
        ON x.account_id = p_account AND x.type_code = p_type AND x.subject_kind = 'order'
       AND x.subject_id = k.subject_id AND x.cause_key = k.cause_key
  ), gone AS (
    SELECT count(*) AS n FROM public.logistics_incident_detections x
     WHERE x.account_id = p_account AND x.type_code = p_type AND x.present
       AND (x.subject_id, x.cause_key) NOT IN
           (SELECT k.subject_id, k.cause_key FROM k WHERE p_type <> 'AUD-09' OR k.due_at <= p_now)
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
           'not_due', count(*) FILTER (WHERE outcome = 'not_due'),
           'before_detect_from', count(*) FILTER (WHERE outcome = 'before_detect_from'),
           'sample', COALESCE((SELECT jsonb_agg(jsonb_build_object('order_id', s.subject_id, 'cause_key', s.cause_key,
                                 'outcome', s.outcome, 'due_at', s.due_at, 'note', s.note)
                                 ORDER BY s.subject_at, s.subject_id, s.cause_key) FROM sample s), '[]'::jsonb))
    INTO v_result
    FROM classified;

  RETURN v_result || jsonb_build_object('ok', TRUE, 'rule', p_type, 'blockers', to_jsonb(v_blockers),
                                        'duration_ms', (extract(epoch FROM clock_timestamp() - v_started) * 1000)::integer);
END; $$;
ALTER FUNCTION public.simulate_logistics_policy_detection(UUID, TEXT, INTEGER, JSONB, TEXT[], INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.simulate_logistics_policy_detection(UUID, TEXT, INTEGER, JSONB, TEXT[], INTEGER, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.simulate_logistics_policy_detection(UUID, TEXT, INTEGER, JSONB, TEXT[], INTEGER, TIMESTAMPTZ)
  TO service_role;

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
    JOIN public.logistics_policy_rules r ON r.account_id = a.account_id AND r.enabled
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
BEGIN
  IF p_account IS NULL OR p_now IS NULL OR p_type IS NULL
     OR p_type NOT IN ('AUD-04', 'AUD-05', 'AUD-06', 'AUD-09', 'AUD-11', 'AUD-13') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_request');
  END IF;
  SELECT * INTO v_runner FROM public.logistics_policy_runner_accounts a WHERE a.account_id = p_account AND a.enabled;
  IF NOT FOUND THEN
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
    v_result := public.run_logistics_policy_detection(p_account, p_type, v_runner.per_rule_limit, p_now);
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
