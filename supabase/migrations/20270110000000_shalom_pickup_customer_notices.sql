-- ============================================================
-- 20270110000000_shalom_pickup_customer_notices
--
-- Fase 3 · F3-02B: the CUSTOMER reminders of an order not picked up at Shalom (D+12 and D+16), end to end and BLOCKED BY DEFAULT.
-- Depends on 20261211000000 (F3-02A). Additive: four new tables and new functions. Nothing existing is altered or redefined.
--
-- It is a SEPARATE ledger on purpose: the production sender claims every pending row of order_shipment_messages, so a new kind there would be
-- sent by the running cron. Nothing here is read by that sender. The arrival notice, the D+15 reminder, the D+15 alert and the D+20 mark are
-- not touched.
--
-- A real send needs ALL of, and every one is off or empty by default:
--   1. the account: enabled, notify_from and send_enabled (shalom_pickup_notice_settings);
--   2. the event: decision 'approved' and a configured template (shalom_pickup_notice_policies);
--   3. that template synced from Meta as APPROVED, category Utility, body-only, with as many variables as configured;
--   4. the server variable F3_PICKUP_NOTICES_SEND_ENABLED=true (application) and a schedule that nobody has created.
-- No screen sets any of 1, 2 or 4.
--
-- Who is excluded is NOT redefined: it is the outcome of shalom_no_pickup_evaluate (cancelled, picked up, closed, ambiguous guide change,
-- left destination, no reliable date, ambiguous delivery, tracking needing attention). Two stricter conditions apply to a customer message:
--   * Shalom must have answered successfully TODAY (Lima) and without a pending error ('tracking_stale' otherwise);
--   * each event has a window: D+12 only before D+15 (the existing reminder), D+16 only before D+20 (offer evaluation, D-NR-01).
-- ============================================================

CREATE TABLE IF NOT EXISTS public.shalom_pickup_notice_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  send_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  -- Arrivals before this never produce a notice (no backlog by accident). NULL = nothing is prepared.
  notify_from TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID
);

CREATE TABLE IF NOT EXISTS public.shalom_pickup_notice_policies (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  kind TEXT NOT NULL,
  decision TEXT NOT NULL DEFAULT 'undecided',
  template_name TEXT,
  template_language TEXT,
  template_params JSONB,
  -- D+16 only: may it follow the D+15 reminder? NULL (undecided) and FALSE both block it when that reminder exists.
  coexist_with_d15 BOOLEAN,
  decided_by UUID,
  decided_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, kind),
  CONSTRAINT shalom_pickup_notice_policies_kind CHECK (kind IN ('d12_customer', 'd16_customer')),
  CONSTRAINT shalom_pickup_notice_policies_decision CHECK (decision IN ('undecided', 'approved', 'rejected'))
);

CREATE TABLE IF NOT EXISTS public.shalom_pickup_notices (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  kind TEXT NOT NULL,
  status TEXT NOT NULL,
  -- Why it is blocked / excluded / failed (first reason); blockers keeps every reason that applies.
  reason TEXT,
  blockers TEXT[] NOT NULL DEFAULT '{}',
  retryable BOOLEAN NOT NULL DEFAULT FALSE,
  attempt INTEGER NOT NULL DEFAULT 0,
  guide_hash TEXT NOT NULL,
  guide_masked TEXT NOT NULL,
  arrival_date DATE,
  due_date DATE,
  window_end DATE,
  -- Recipient: the conversation of the order (never a new chat). Only the last digits of the phone are copied.
  conversation_id UUID,
  contact_id UUID,
  recipient_masked TEXT,
  -- Template as configured, and the exact synced version it was checked against.
  template_name TEXT,
  template_language TEXT,
  template_params JSONB,
  template_id UUID,
  template_meta_id TEXT,
  template_body_hash TEXT,
  -- The values actually handed to WhatsApp (set when an attempt is recorded).
  variables JSONB,
  message_row_id UUID,
  wamid TEXT,
  resolution TEXT,
  claim_token UUID,
  lease_until TIMESTAMPTZ,
  next_attempt_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT shalom_pickup_notices_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  -- ONE notice per order and event, whatever the runs, workers, retries, guide corrections or changes of recipient.
  CONSTRAINT shalom_pickup_notices_once UNIQUE (account_id, order_id, kind),
  CONSTRAINT shalom_pickup_notices_kind CHECK (kind IN ('d12_customer', 'd16_customer')),
  CONSTRAINT shalom_pickup_notices_status CHECK (status IN ('blocked', 'pending', 'claimed', 'sending', 'sent', 'failed', 'uncertain', 'excluded')),
  CONSTRAINT shalom_pickup_notices_resolution CHECK (resolution IS NULL OR resolution IN ('confirmed_sent', 'confirmed_not_sent')),
  CONSTRAINT shalom_pickup_notices_sent_shape CHECK (status <> 'sent' OR wamid IS NOT NULL OR resolution = 'confirmed_sent'),
  CONSTRAINT shalom_pickup_notices_claim_shape CHECK (status NOT IN ('claimed', 'sending') OR (claim_token IS NOT NULL AND lease_until IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS shalom_pickup_notices_list_idx ON public.shalom_pickup_notices (account_id, status, updated_at DESC);

CREATE TABLE IF NOT EXISTS public.shalom_pickup_notice_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  notice_id UUID NOT NULL REFERENCES public.shalom_pickup_notices(id) ON DELETE CASCADE,
  -- the shared append-only guard of the shipment history reads it
  order_id UUID NOT NULL,
  event TEXT NOT NULL,
  status TEXT NOT NULL,
  reason TEXT,
  attempt INTEGER NOT NULL DEFAULT 0,
  actor_user_id UUID,
  detail JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS shalom_pickup_notice_events_notice_idx ON public.shalom_pickup_notice_events (notice_id, created_at);

ALTER TABLE public.shalom_pickup_notice_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shalom_pickup_notice_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shalom_pickup_notices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shalom_pickup_notice_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shalom_pickup_notice_settings, public.shalom_pickup_notice_policies, public.shalom_pickup_notices,
  public.shalom_pickup_notice_events FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.shalom_pickup_notice_settings, public.shalom_pickup_notice_policies, public.shalom_pickup_notices,
  public.shalom_pickup_notice_events TO authenticated, service_role;
-- configuration only; the ledger and its history are written exclusively by the functions below
GRANT INSERT, UPDATE ON public.shalom_pickup_notice_settings, public.shalom_pickup_notice_policies TO service_role;

DROP POLICY IF EXISTS shalom_pickup_notice_settings_select ON public.shalom_pickup_notice_settings;
CREATE POLICY shalom_pickup_notice_settings_select ON public.shalom_pickup_notice_settings FOR SELECT USING (public.order_shipments_access(account_id));
DROP POLICY IF EXISTS shalom_pickup_notice_policies_select ON public.shalom_pickup_notice_policies;
CREATE POLICY shalom_pickup_notice_policies_select ON public.shalom_pickup_notice_policies FOR SELECT USING (public.order_shipments_access(account_id));
DROP POLICY IF EXISTS shalom_pickup_notices_select ON public.shalom_pickup_notices;
CREATE POLICY shalom_pickup_notices_select ON public.shalom_pickup_notices FOR SELECT USING (public.order_shipments_access(account_id));
DROP POLICY IF EXISTS shalom_pickup_notice_events_select ON public.shalom_pickup_notice_events;
CREATE POLICY shalom_pickup_notice_events_select ON public.shalom_pickup_notice_events FOR SELECT USING (public.order_shipments_access(account_id));

DROP TRIGGER IF EXISTS shalom_pickup_notice_events_guard ON public.shalom_pickup_notice_events;
CREATE TRIGGER shalom_pickup_notice_events_guard BEFORE UPDATE OR DELETE ON public.shalom_pickup_notice_events
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_append_only_guard();

-- ---------------------------------------------------------------
-- When each event is due, per order. Read-only.
--   phase: due | blocked (the evidence is doubtful or old) | not_due | excluded (it no longer applies)
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.shalom_pickup_notice_evaluate(p_account UUID, p_now TIMESTAMPTZ DEFAULT now())
RETURNS TABLE (
  order_id UUID, kind TEXT, guide_hash TEXT, guide_masked TEXT, arrival_date DATE, entered_at TIMESTAMPTZ, due_date DATE, window_end DATE,
  phase TEXT, reason TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT e.order_id, k.kind, e.guide_hash, e.guide_masked, e.arrival_date, e.entered_at,
         e.arrival_date + k.due_offset, e.arrival_date + k.end_offset, v.phase, v.reason
    FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) e
   CROSS JOIN (VALUES ('d12_customer', 12, 15), ('d16_customer', 16, 20)) AS k(kind, due_offset, end_offset)
    JOIN public.order_shipments s ON s.order_id = e.order_id AND s.account_id = p_account
   CROSS JOIN LATERAL (SELECT (p_now AT TIME ZONE 'America/Lima')::date AS today) t
   CROSS JOIN LATERAL (
     SELECT x.phase, x.reason FROM (VALUES
       (1, e.outcome IN ('cancelled', 'picked_up', 'closed', 'guide_change_ambiguous', 'not_at_destination'), 'excluded', e.outcome),
       (2, e.outcome = 'no_reliable_date' OR e.arrival_date IS NULL, 'blocked', 'no_reliable_date'),
       (3, t.today < e.arrival_date + k.due_offset, 'not_due', 'not_due'),
       (4, t.today >= e.arrival_date + k.end_offset, 'excluded', 'window_passed'),
       (5, e.outcome IN ('delivery_ambiguous', 'tracking_attention'), 'blocked', e.outcome),
       (6, s.last_error_kind IS NOT NULL OR s.last_success_at IS NULL
           OR (s.last_success_at AT TIME ZONE 'America/Lima')::date < t.today, 'blocked', 'tracking_stale'),
       (7, TRUE, 'due', NULL)
     ) AS x(n, applies, phase, reason)
     WHERE x.applies ORDER BY x.n LIMIT 1
   ) v
$$;

-- ---------------------------------------------------------------
-- The synced template as this account has it. reason NULL = usable. Nothing is assumed to be approved by Meta: only the synced status counts.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.shalom_pickup_notice_template(p_account UUID, p_name TEXT, p_language TEXT, p_params JSONB)
RETURNS TABLE (reason TEXT, template_id UUID, meta_template_id TEXT, body_hash TEXT, status TEXT, category TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  t public.message_templates%ROWTYPE;
  v_not_approved INTEGER;
  v_vars INTEGER;
  v_max INTEGER;
BEGIN
  IF NULLIF(btrim(p_name), '') IS NULL OR NULLIF(btrim(p_language), '') IS NULL OR p_params IS NULL THEN
    reason := 'template_not_configured'; RETURN NEXT; RETURN;
  END IF;
  -- only values this path can fill from the order itself; balances, payment data and identity documents are not allowed here
  IF jsonb_typeof(p_params) <> 'array' OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_params) a
        WHERE jsonb_typeof(a) <> 'string' OR a #>> '{}' NOT IN ('customer_name', 'product', 'quantity', 'total', 'destination', 'seller_name')) THEN
    reason := 'invalid_params_config'; RETURN NEXT; RETURN;
  END IF;
  -- exact name and language. A name may be synced by more than one member: all copies must be approved.
  SELECT count(*) FILTER (WHERE upper(COALESCE(m.status, '')) <> 'APPROVED') INTO v_not_approved
    FROM public.message_templates m WHERE m.account_id = p_account AND m.name = p_name AND m.language = p_language;
  SELECT * INTO t FROM public.message_templates m
   WHERE m.account_id = p_account AND m.name = p_name AND m.language = p_language
   ORDER BY m.updated_at DESC NULLS LAST, m.id LIMIT 1;
  IF NOT FOUND THEN reason := 'template_not_found'; RETURN NEXT; RETURN; END IF;
  template_id := t.id; meta_template_id := t.meta_template_id; body_hash := md5(t.body_text); status := t.status; category := t.category;
  SELECT count(DISTINCT m[1]), COALESCE(max(m[1]::integer), 0) INTO v_vars, v_max FROM regexp_matches(t.body_text, '\{\{(\d{1,3})\}\}', 'g') m;
  reason := CASE
    WHEN v_not_approved > 0 THEN 'template_not_approved'
    WHEN upper(COALESCE(t.category, '')) <> 'UTILITY' THEN 'template_category_not_utility'
    WHEN t.header_type IN ('image', 'video', 'document') OR COALESCE(t.header_content, '') LIKE '%{{%' OR COALESCE(t.buttons::text, '') LIKE '%{{%'
      THEN 'template_unsupported_components'
    WHEN v_vars <> jsonb_array_length(p_params) OR v_max <> v_vars THEN 'template_params_mismatch'
  END;
  RETURN NEXT;
END; $$;

-- Every reason of configuration or data that keeps this notice from being sent, most important first. Empty = nothing blocks it.
CREATE OR REPLACE FUNCTION public.shalom_pickup_notice_blockers(p_account UUID, p_order UUID, p_kind TEXT)
RETURNS TEXT[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  p public.shalom_pickup_notice_policies%ROWTYPE;
  v_out TEXT[] := '{}';
  v_template TEXT;
BEGIN
  SELECT * INTO p FROM public.shalom_pickup_notice_policies x WHERE x.account_id = p_account AND x.kind = p_kind;
  IF p.decision IS DISTINCT FROM 'approved' THEN
    v_out := v_out || CASE WHEN p.decision = 'rejected' THEN 'decision_rejected' ELSE 'decision_pending' END;
  END IF;
  SELECT t.reason INTO v_template FROM public.shalom_pickup_notice_template(p_account, p.template_name, p.template_language, p.template_params) t;
  IF v_template IS NOT NULL THEN v_out := v_out || v_template; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_confirmations o JOIN public.conversations c ON c.id = o.conversation_id AND c.account_id = p_account
                  WHERE o.id = p_order AND o.account_id = p_account) THEN
    v_out := v_out || 'no_conversation'::text;
  END IF;
  IF p_kind = 'd16_customer' AND p.coexist_with_d15 IS NOT TRUE AND EXISTS (
       SELECT 1 FROM public.order_shipment_messages m
        WHERE m.account_id = p_account AND m.order_id = p_order AND m.kind = 'destination_15d_customer' AND m.status <> 'skipped') THEN
    v_out := v_out || 'covered_by_d15_reminder'::text;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.shalom_pickup_notice_settings s WHERE s.account_id = p_account AND s.send_enabled) THEN
    v_out := v_out || 'send_disabled'::text;
  END IF;
  RETURN v_out;
END; $$;

CREATE OR REPLACE FUNCTION public.shalom_pickup_notice_log(p_notice UUID, p_event TEXT, p_actor UUID DEFAULT NULL, p_detail JSONB DEFAULT '{}'::jsonb)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  INSERT INTO public.shalom_pickup_notice_events (account_id, notice_id, order_id, event, status, reason, attempt, actor_user_id, detail)
  SELECT n.account_id, n.id, n.order_id, p_event, n.status, n.reason, n.attempt, p_actor, COALESCE(p_detail, '{}'::jsonb)
    FROM public.shalom_pickup_notices n WHERE n.id = p_notice
$$;

-- ---------------------------------------------------------------
-- Simulation: what a preparation would record now. Reads only; works with every send switch off and creates nothing.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.simulate_shalom_pickup_notices(p_account UUID, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH cfg AS (
    SELECT (SELECT s.notify_from FROM public.shalom_pickup_notice_settings s WHERE s.account_id = p_account) AS notify_from
  ), rows AS (
    SELECT e.*, n.id IS NOT NULL AS recorded,
           CASE WHEN e.phase IN ('due', 'blocked')
                THEN (CASE WHEN e.reason IS NULL THEN '{}'::text[] ELSE ARRAY[e.reason] END)
                     || public.shalom_pickup_notice_blockers(p_account, e.order_id, e.kind)
                ELSE ARRAY[e.reason] END AS blockers
      FROM public.shalom_pickup_notice_evaluate(p_account, p_now) e
     CROSS JOIN cfg
      LEFT JOIN public.shalom_pickup_notices n ON n.account_id = p_account AND n.order_id = e.order_id AND n.kind = e.kind
     WHERE cfg.notify_from IS NULL OR e.entered_at >= cfg.notify_from
  ), shaped AS (
    SELECT r.*, CASE WHEN r.recorded THEN 'recorded'
                     WHEN r.phase IN ('not_due', 'excluded') THEN r.phase
                     WHEN r.arrival_date IS NULL AND r.kind <> 'd16_customer' THEN 'excluded'
                     WHEN cardinality(r.blockers) = 0 THEN 'ready'
                     ELSE 'blocked' END AS result
      FROM rows r
  )
  SELECT jsonb_build_object(
    'notify_from_missing', (SELECT notify_from IS NULL FROM cfg),
    'counts', COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', g.kind, 'result', g.result, 'count', g.n) ORDER BY g.kind, g.result)
                          FROM (SELECT kind, result, count(*) AS n FROM shaped GROUP BY kind, result) g), '[]'::jsonb),
    'sample', COALESCE((SELECT jsonb_agg(jsonb_build_object('order_id', x.order_id, 'kind', x.kind, 'result', x.result, 'blockers', to_jsonb(x.blockers),
                          'customer_name', x.customer_name, 'guide_masked', x.guide_masked, 'arrival_date', x.arrival_date, 'due_date', x.due_date)
                          ORDER BY x.due_date NULLS LAST, x.order_id, x.kind)
                          FROM (SELECT s.*, o.customer_name FROM shaped s JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
                                 WHERE s.result IN ('ready', 'blocked') ORDER BY s.due_date NULLS LAST, s.order_id, s.kind LIMIT 25) x), '[]'::jsonb))
$$;

-- ---------------------------------------------------------------
-- Preparation: records the notices that are due, and refreshes the ones still waiting. It never sends and never claims.
-- p_actor NULL = the runner. A person must be Logistics or Supervisor of the account (checked again here).
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.prepare_shalom_pickup_notices(p_account UUID, p_actor UUID DEFAULT NULL, p_limit INTEGER DEFAULT 100, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cfg public.shalom_pickup_notice_settings%ROWTYPE;
  v_policy public.shalom_pickup_notice_policies%ROWTYPE;
  v_tpl RECORD;
  v_blockers TEXT[];
  v_status TEXT;
  v_id UUID;
  v_created INTEGER := 0;
  v_ready INTEGER := 0;
  v_blocked INTEGER := 0;
  v_excluded INTEGER := 0;
  v_changed INTEGER := 0;
  v_more BOOLEAN := FALSE;
  c RECORD;
BEGIN
  IF p_account IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 500 OR p_now IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF p_actor IS NOT NULL THEN PERFORM public.order_shipments_actor(p_account, p_actor); END IF;
  SELECT * INTO v_cfg FROM public.shalom_pickup_notice_settings x WHERE x.account_id = p_account;
  IF v_cfg.enabled IS NOT TRUE
     OR NOT EXISTS (SELECT 1 FROM public.order_integration_settings o WHERE o.account_id = p_account AND o.logistics_mvp_enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF v_cfg.notify_from IS NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'notify_from_required'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_shipment_settings s WHERE s.account_id = p_account AND s.shalom_tracking_enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'source_disabled');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('shalom_pickup_notices:' || p_account::text, 0));

  -- 1. what is still waiting: it may stop applying, become blocked or become ready. Sent, failed, uncertain and claimed rows are not touched.
  FOR c IN
    SELECT n.id, n.order_id, n.kind, n.status, n.reason, n.blockers, n.guide_hash, n.template_name, n.template_body_hash, e.phase, e.reason AS eval_reason, e.guide_hash AS now_hash
      FROM public.shalom_pickup_notices n
      LEFT JOIN public.shalom_pickup_notice_evaluate(p_account, p_now) e ON e.order_id = n.order_id AND e.kind = n.kind
     WHERE n.account_id = p_account AND n.status IN ('blocked', 'pending')
     ORDER BY n.id
     FOR UPDATE OF n
  LOOP
    IF c.phase IS NULL OR c.now_hash <> c.guide_hash THEN
      v_status := 'excluded'; v_blockers := ARRAY[CASE WHEN c.phase IS NULL THEN 'shipment_missing' ELSE 'guide_changed' END];
    ELSIF c.phase = 'excluded' THEN
      v_status := 'excluded'; v_blockers := ARRAY[c.eval_reason];
    ELSE
      v_blockers := (CASE WHEN c.eval_reason IS NULL THEN '{}'::text[] ELSE ARRAY[c.eval_reason] END)
                    || public.shalom_pickup_notice_blockers(p_account, c.order_id, c.kind);
      v_status := CASE WHEN cardinality(v_blockers) = 0 THEN 'pending' ELSE 'blocked' END;
    END IF;
    SELECT * INTO v_policy FROM public.shalom_pickup_notice_policies x WHERE x.account_id = p_account AND x.kind = c.kind;
    SELECT * INTO v_tpl FROM public.shalom_pickup_notice_template(p_account, v_policy.template_name, v_policy.template_language, v_policy.template_params);
    IF v_status IS DISTINCT FROM c.status OR v_blockers IS DISTINCT FROM c.blockers
       OR (v_status <> 'excluded' AND (v_policy.template_name IS DISTINCT FROM c.template_name OR v_tpl.body_hash IS DISTINCT FROM c.template_body_hash)) THEN
      UPDATE public.shalom_pickup_notices SET
        status = v_status, reason = v_blockers[1], blockers = v_blockers,
        template_name = v_policy.template_name, template_language = v_policy.template_language, template_params = v_policy.template_params,
        template_id = v_tpl.template_id, template_meta_id = v_tpl.meta_template_id, template_body_hash = v_tpl.body_hash, updated_at = p_now
       WHERE id = c.id;
      PERFORM public.shalom_pickup_notice_log(c.id, CASE v_status WHEN 'excluded' THEN 'excluded' WHEN 'pending' THEN 'ready' ELSE 'blocked' END,
                                              p_actor, jsonb_build_object('blockers', to_jsonb(v_blockers)));
      v_changed := v_changed + 1;
      IF v_status = 'excluded' THEN v_excluded := v_excluded + 1; END IF;
    END IF;
  END LOOP;

  -- 2. new notices. A notice that is not due, or that already stopped applying, is not recorded.
  FOR c IN
    SELECT e.*, o.conversation_id, o.phone, cv.contact_id
      FROM public.shalom_pickup_notice_evaluate(p_account, p_now) e
      JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
      LEFT JOIN public.conversations cv ON cv.id = o.conversation_id AND cv.account_id = p_account
     WHERE e.phase IN ('due', 'blocked') AND e.entered_at >= v_cfg.notify_from
       AND (e.arrival_date IS NOT NULL OR e.kind = 'd16_customer')
       AND NOT EXISTS (SELECT 1 FROM public.shalom_pickup_notices n WHERE n.account_id = p_account AND n.order_id = e.order_id AND n.kind = e.kind)
     ORDER BY e.due_date NULLS LAST, e.order_id, e.kind
     LIMIT p_limit + 1
  LOOP
    IF v_created >= p_limit THEN v_more := TRUE; EXIT; END IF;
    v_blockers := (CASE WHEN c.reason IS NULL THEN '{}'::text[] ELSE ARRAY[c.reason] END)
                  || public.shalom_pickup_notice_blockers(p_account, c.order_id, c.kind);
    v_status := CASE WHEN cardinality(v_blockers) = 0 THEN 'pending' ELSE 'blocked' END;
    SELECT * INTO v_policy FROM public.shalom_pickup_notice_policies x WHERE x.account_id = p_account AND x.kind = c.kind;
    SELECT * INTO v_tpl FROM public.shalom_pickup_notice_template(p_account, v_policy.template_name, v_policy.template_language, v_policy.template_params);
    v_id := NULL;
    INSERT INTO public.shalom_pickup_notices
      (account_id, order_id, kind, status, reason, blockers, guide_hash, guide_masked, arrival_date, due_date, window_end, conversation_id,
       contact_id, recipient_masked, template_name, template_language, template_params, template_id, template_meta_id, template_body_hash,
       created_at, updated_at)
    VALUES
      (p_account, c.order_id, c.kind, v_status, v_blockers[1], v_blockers, c.guide_hash, c.guide_masked, c.arrival_date, c.due_date,
       c.window_end, c.conversation_id, c.contact_id, CASE WHEN length(c.phone) >= 4 THEN '*** ' || right(c.phone, 4) END,
       v_policy.template_name, v_policy.template_language, v_policy.template_params, v_tpl.template_id, v_tpl.meta_template_id,
       v_tpl.body_hash, p_now, p_now)
    ON CONFLICT (account_id, order_id, kind) DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NOT NULL THEN
      PERFORM public.shalom_pickup_notice_log(v_id, 'prepared', p_actor,
        jsonb_build_object('blockers', to_jsonb(v_blockers), 'arrival_date', c.arrival_date, 'due_date', c.due_date));
      v_created := v_created + 1;
    END IF;
  END LOOP;

  SELECT count(*) FILTER (WHERE status = 'pending'), count(*) FILTER (WHERE status = 'blocked') INTO v_ready, v_blocked
    FROM public.shalom_pickup_notices WHERE account_id = p_account;
  RETURN jsonb_build_object('ok', TRUE, 'created', v_created, 'changed', v_changed, 'excluded', v_excluded,
                            'ready', v_ready, 'blocked', v_blocked, 'has_more', v_more);
END; $$;

-- ---------------------------------------------------------------
-- Sending, the same steps as the existing customer messages: claim (token + lease, SKIP LOCKED) -> last check -> sending -> finish.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_shalom_pickup_notices(p_account UUID, p_limit INTEGER DEFAULT 20, p_lease_seconds INTEGER DEFAULT 120, p_now TIMESTAMPTZ DEFAULT now())
RETURNS SETOF public.shalom_pickup_notices
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE c RECORD;
BEGIN
  IF p_account IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 100 OR p_lease_seconds IS NULL OR p_lease_seconds < 30 OR p_now IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  -- a worker that died while sending may or may not have sent: a person decides. One that died before is simply released.
  FOR c IN
    SELECT n.id, n.status FROM public.shalom_pickup_notices n
     WHERE n.account_id = p_account AND n.status IN ('claimed', 'sending') AND n.lease_until < p_now
     FOR UPDATE SKIP LOCKED
  LOOP
    UPDATE public.shalom_pickup_notices SET
      status = CASE WHEN c.status = 'sending' THEN 'uncertain' ELSE 'pending' END,
      reason = CASE WHEN c.status = 'sending' THEN 'lease_expired_while_sending' END,
      claim_token = NULL, lease_until = NULL, updated_at = p_now
     WHERE id = c.id;
    PERFORM public.shalom_pickup_notice_log(c.id, CASE WHEN c.status = 'sending' THEN 'uncertain' ELSE 'released' END);
  END LOOP;

  IF NOT EXISTS (SELECT 1 FROM public.shalom_pickup_notice_settings s WHERE s.account_id = p_account AND s.enabled AND s.send_enabled) THEN
    RETURN;
  END IF;
  FOR c IN
    SELECT n.id FROM public.shalom_pickup_notices n
      JOIN public.shalom_pickup_notice_policies p ON p.account_id = n.account_id AND p.kind = n.kind AND p.decision = 'approved'
     WHERE n.account_id = p_account AND n.status = 'pending' AND (n.next_attempt_at IS NULL OR n.next_attempt_at <= p_now)
     ORDER BY n.due_date, n.id
     LIMIT p_limit
     FOR UPDATE OF n SKIP LOCKED
  LOOP
    UPDATE public.shalom_pickup_notices SET status = 'claimed', claim_token = gen_random_uuid(),
      lease_until = p_now + make_interval(secs => p_lease_seconds), attempt = attempt + 1, reason = NULL, updated_at = p_now
     WHERE id = c.id;
    PERFORM public.shalom_pickup_notice_log(c.id, 'claimed');
    RETURN QUERY SELECT * FROM public.shalom_pickup_notices x WHERE x.id = c.id;
  END LOOP;
END; $$;

-- The last check, under the shipment lock that tracking and cancellation also take: nothing that changed meanwhile is sent.
CREATE OR REPLACE FUNCTION public.mark_shalom_pickup_notice_sending(p_account UUID, p_notice UUID, p_token UUID, p_lease_seconds INTEGER DEFAULT 120, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n public.shalom_pickup_notices%ROWTYPE;
  e RECORD;
  v_order UUID;
  v_blockers TEXT[];
  v_status TEXT;
  v_hash TEXT;
BEGIN
  SELECT order_id INTO v_order FROM public.shalom_pickup_notices WHERE id = p_notice AND account_id = p_account;
  IF v_order IS NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_found'); END IF;
  PERFORM public.order_shipments_lock(v_order);
  SELECT * INTO n FROM public.shalom_pickup_notices WHERE id = p_notice AND account_id = p_account FOR UPDATE;
  IF n.status <> 'claimed' OR n.claim_token IS DISTINCT FROM p_token OR n.lease_until < p_now THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'claim_lost');
  END IF;
  SELECT * INTO e FROM public.shalom_pickup_notice_evaluate(p_account, p_now) x WHERE x.order_id = n.order_id AND x.kind = n.kind;
  IF NOT FOUND OR e.guide_hash <> n.guide_hash THEN
    v_status := 'excluded'; v_blockers := ARRAY[CASE WHEN e.order_id IS NULL THEN 'shipment_missing' ELSE 'guide_changed' END];
  ELSIF e.phase = 'excluded' THEN
    v_status := 'excluded'; v_blockers := ARRAY[e.reason];
  ELSE
    v_blockers := (CASE WHEN e.phase = 'due' THEN '{}'::text[] ELSE ARRAY[e.reason] END)
                  || public.shalom_pickup_notice_blockers(p_account, n.order_id, n.kind);
    -- the template that was prepared must still be the one in force, unchanged
    SELECT t.body_hash INTO v_hash FROM public.shalom_pickup_notice_policies p
     CROSS JOIN LATERAL public.shalom_pickup_notice_template(p_account, p.template_name, p.template_language, p.template_params) t
     WHERE p.account_id = p_account AND p.kind = n.kind AND p.template_name = n.template_name AND p.template_language = n.template_language
       AND p.template_params = n.template_params;
    IF cardinality(v_blockers) = 0 AND v_hash IS DISTINCT FROM n.template_body_hash THEN
      v_blockers := ARRAY['template_changed'];
    END IF;
    v_status := CASE WHEN cardinality(v_blockers) = 0 THEN 'sending' ELSE 'blocked' END;
  END IF;
  IF v_status = 'sending' THEN
    UPDATE public.shalom_pickup_notices SET status = 'sending', blockers = '{}', lease_until = p_now + make_interval(secs => p_lease_seconds), updated_at = p_now
     WHERE id = n.id;
    PERFORM public.shalom_pickup_notice_log(n.id, 'sending');
    RETURN jsonb_build_object('ok', TRUE);
  END IF;
  UPDATE public.shalom_pickup_notices SET status = v_status, reason = v_blockers[1], blockers = v_blockers, claim_token = NULL,
    lease_until = NULL, updated_at = p_now WHERE id = n.id;
  PERFORM public.shalom_pickup_notice_log(n.id, v_status, NULL, jsonb_build_object('blockers', to_jsonb(v_blockers)));
  RETURN jsonb_build_object('ok', FALSE, 'reason', v_status, 'blockers', to_jsonb(v_blockers));
END; $$;

-- outcome: sent | failed | uncertain. A failed attempt goes back to the queue only when it is transient, has attempts left and a next time.
CREATE OR REPLACE FUNCTION public.finish_shalom_pickup_notice(
  p_account UUID, p_notice UUID, p_token UUID, p_outcome TEXT, p_error_code TEXT DEFAULT NULL, p_retryable BOOLEAN DEFAULT FALSE,
  p_wamid TEXT DEFAULT NULL, p_message_row UUID DEFAULT NULL, p_variables JSONB DEFAULT NULL, p_next_attempt_at TIMESTAMPTZ DEFAULT NULL,
  p_max_attempts INTEGER DEFAULT 3, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n public.shalom_pickup_notices%ROWTYPE;
  v_status TEXT;
  v_code TEXT := NULLIF(left(regexp_replace(lower(COALESCE(p_error_code, '')), '[^a-z0-9_]+', '_', 'g'), 40), '');
BEGIN
  IF p_outcome IS NULL OR p_outcome NOT IN ('sent', 'failed', 'uncertain') OR (p_outcome = 'sent' AND NULLIF(btrim(p_wamid), '') IS NULL) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO n FROM public.shalom_pickup_notices WHERE id = p_notice AND account_id = p_account FOR UPDATE;
  IF NOT FOUND OR n.claim_token IS DISTINCT FROM p_token OR n.status NOT IN ('claimed', 'sending') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'claim_lost');
  END IF;
  -- only a message that had been marked as sending can be sent or doubtful
  IF p_outcome <> 'failed' AND n.status <> 'sending' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_sending'); END IF;
  v_status := CASE
    WHEN p_outcome = 'failed' AND COALESCE(p_retryable, FALSE) AND n.attempt < p_max_attempts AND p_next_attempt_at IS NOT NULL THEN 'pending'
    ELSE p_outcome END;
  UPDATE public.shalom_pickup_notices SET
    status = v_status, reason = CASE WHEN p_outcome = 'sent' THEN NULL ELSE v_code END, blockers = '{}',
    retryable = p_outcome = 'failed' AND COALESCE(p_retryable, FALSE),
    wamid = CASE WHEN p_outcome = 'sent' THEN p_wamid END, message_row_id = CASE WHEN p_outcome = 'sent' THEN p_message_row END,
    variables = COALESCE(p_variables, variables), claim_token = NULL, lease_until = NULL,
    next_attempt_at = CASE WHEN v_status = 'pending' THEN p_next_attempt_at END, updated_at = p_now
   WHERE id = n.id;
  PERFORM public.shalom_pickup_notice_log(n.id, CASE WHEN v_status = 'pending' THEN 'retry_scheduled' ELSE p_outcome END, NULL,
    jsonb_strip_nulls(jsonb_build_object('error_code', v_code, 'retryable', CASE WHEN p_outcome = 'failed' THEN COALESCE(p_retryable, FALSE) END,
      'next_attempt_at', CASE WHEN v_status = 'pending' THEN p_next_attempt_at END, 'variables', p_variables,
      'template', n.template_name, 'language', n.template_language, 'template_body_hash', n.template_body_hash)));
  RETURN jsonb_build_object('ok', TRUE, 'status', v_status);
END; $$;

-- A person: retry a transient failure, or settle a doubtful send. Neither sends anything; a permanent failure cannot be retried.
CREATE OR REPLACE FUNCTION public.act_on_shalom_pickup_notice(p_account UUID, p_actor UUID, p_notice UUID, p_action TEXT, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n public.shalom_pickup_notices%ROWTYPE;
  e RECORD;
BEGIN
  PERFORM public.order_shipments_actor(p_account, p_actor);
  IF p_action IS NULL OR p_action NOT IN ('retry', 'confirm_sent', 'confirm_not_sent') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_action');
  END IF;
  SELECT * INTO n FROM public.shalom_pickup_notices WHERE id = p_notice AND account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_found'); END IF;
  IF p_action = 'retry' THEN
    IF n.status <> 'failed' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_failed'); END IF;
    IF NOT n.retryable THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'permanent_error'); END IF;
    SELECT * INTO e FROM public.shalom_pickup_notice_evaluate(p_account, p_now) x WHERE x.order_id = n.order_id AND x.kind = n.kind;
    IF NOT FOUND OR e.guide_hash <> n.guide_hash OR e.phase <> 'due' THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'no_longer_eligible');
    END IF;
    UPDATE public.shalom_pickup_notices SET status = 'pending', reason = NULL, retryable = FALSE, next_attempt_at = p_now, resolution = NULL, updated_at = p_now
     WHERE id = n.id;
  ELSE
    IF n.status <> 'uncertain' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_uncertain'); END IF;
    UPDATE public.shalom_pickup_notices SET
      status = CASE WHEN p_action = 'confirm_sent' THEN 'sent' ELSE 'failed' END,
      resolution = CASE WHEN p_action = 'confirm_sent' THEN 'confirmed_sent' ELSE 'confirmed_not_sent' END,
      reason = CASE WHEN p_action = 'confirm_sent' THEN NULL ELSE 'confirmed_not_sent' END,
      retryable = p_action = 'confirm_not_sent', updated_at = p_now
     WHERE id = n.id;
  END IF;
  PERFORM public.shalom_pickup_notice_log(n.id, p_action, p_actor);
  RETURN jsonb_build_object('ok', TRUE, 'status', (SELECT status FROM public.shalom_pickup_notices WHERE id = n.id));
END; $$;

DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'shalom_pickup_notice_evaluate(uuid, timestamptz)',
    'shalom_pickup_notice_template(uuid, text, text, jsonb)',
    'shalom_pickup_notice_blockers(uuid, uuid, text)',
    'simulate_shalom_pickup_notices(uuid, timestamptz)',
    'prepare_shalom_pickup_notices(uuid, uuid, integer, timestamptz)',
    'claim_shalom_pickup_notices(uuid, integer, integer, timestamptz)',
    'mark_shalom_pickup_notice_sending(uuid, uuid, uuid, integer, timestamptz)',
    'finish_shalom_pickup_notice(uuid, uuid, uuid, text, text, boolean, text, uuid, jsonb, timestamptz, integer, timestamptz)',
    'act_on_shalom_pickup_notice(uuid, uuid, uuid, text, timestamptz)'
  ] LOOP
    EXECUTE format('ALTER FUNCTION public.%s OWNER TO postgres', f);
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO service_role', f);
  END LOOP;
  -- internal helper: nobody calls it from outside
  ALTER FUNCTION public.shalom_pickup_notice_log(uuid, text, uuid, jsonb) OWNER TO postgres;
  REVOKE ALL ON FUNCTION public.shalom_pickup_notice_log(uuid, text, uuid, jsonb) FROM PUBLIC, anon, authenticated, service_role;
END $$;
