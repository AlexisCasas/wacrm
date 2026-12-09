-- ============================================================
-- 20270103000000_advance_refund_decisions
--
-- Fase 3 · D03 / D05 (owner of the product, 08/12/2026): an editable decision about the customer's advance — yes, no or pending —
-- for a normal cancellation, a late cancellation and a not-picked-up order; Logistics, Supervisor and Collections may record and
-- correct it; a refund actually made (outside WACRM) is recorded with date, method, amount and proof.
--
-- WACRM moves no money. Nothing here writes order_payments, order_financials, order_cancellations, orders, documents or shipments.
-- A decision is a statement of intent: 'yes' returns nothing, 'no' authorises NO retention (there is no approval mechanism, so the
-- contractual / financial validation stays pending), 'pending' keeps the case open.
--
-- "Collections" is not a technical role. It is a limited, per-account, per-person permission (no new role, no global permission),
-- granted by an account owner/admin, empty by default.
--
-- Additive for production objects. It alters only Phase 3 objects created by 20270101000000 / 20270102000000 (not applied anywhere).
-- Every account is OFF by default.
-- ============================================================

CREATE TABLE public.order_advance_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------- Collections: a limited permission, with its history ----------------
CREATE TABLE public.advance_collections_members (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  user_id UUID NOT NULL,
  granted_by UUID NOT NULL,
  granted_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, user_id)
);
CREATE TABLE public.advance_collections_member_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  user_id UUID NOT NULL,
  allowed BOOLEAN NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

-- ---------------- Decisions: one row per revision, never rewritten ----------------
CREATE TABLE public.order_advance_decisions (
  account_id UUID NOT NULL,
  order_id UUID NOT NULL,
  version INTEGER NOT NULL CHECK (version >= 1),
  context TEXT NOT NULL CHECK (context IN ('cancellation', 'late_cancellation', 'non_pickup')),
  decision TEXT NOT NULL CHECK (decision IN ('yes', 'no', 'pending')),
  planned_amount NUMERIC(12,2),
  reason TEXT NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 500),
  support TEXT CHECK (support IS NULL OR char_length(btrim(support)) BETWEEN 1 AND 1000),
  previous_decision TEXT,
  previous_amount NUMERIC(12,2),
  -- what the money looked like when this revision was written
  paid_confirmed NUMERIC(12,2) NOT NULL,
  refunded NUMERIC(12,2) NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  actor_area TEXT NOT NULL CHECK (actor_area IN ('logistics', 'supervisor', 'collections')),
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  payload_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, order_id, version),
  UNIQUE (account_id, request_key),
  FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id),
  CONSTRAINT order_advance_decisions_amount CHECK ((decision = 'yes') = (planned_amount IS NOT NULL) AND (planned_amount IS NULL OR planned_amount > 0)),
  CONSTRAINT order_advance_decisions_support CHECK (decision <> 'no' OR support IS NOT NULL)
);

CREATE TRIGGER order_advance_decisions_immutable BEFORE UPDATE OR DELETE ON public.order_advance_decisions
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
CREATE TRIGGER advance_collections_member_events_immutable BEFORE UPDATE OR DELETE ON public.advance_collections_member_events
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();

ALTER TABLE public.order_advance_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.advance_collections_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.advance_collections_member_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_advance_decisions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_advance_settings, public.advance_collections_members, public.advance_collections_member_events,
  public.order_advance_decisions FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE ON public.order_advance_settings TO service_role;
GRANT SELECT ON public.advance_collections_members, public.advance_collections_member_events, public.order_advance_decisions TO service_role;
GRANT SELECT ON public.order_advance_decisions TO authenticated;

-- ---------------- Who ----------------
-- The area a person acts in for Phase 3 follow-up and advances, or NULL. Logistics / Supervisor come from operational_role;
-- 'collections' only from the limited permission. Always: member of the account, agent or above, logistics module on.
CREATE FUNCTION public.advance_member_area(p_account UUID, p_user UUID) RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE
           WHEN p.operational_role IN ('logistics', 'supervisor') THEN p.operational_role::text
           WHEN EXISTS (SELECT 1 FROM public.advance_collections_members m WHERE m.account_id = p_account AND m.user_id = p_user)
             THEN 'collections'
         END
    FROM public.profiles p
    JOIN public.order_integration_settings s ON s.account_id = p.account_id AND s.logistics_mvp_enabled
   WHERE p.account_id = p_account AND p.user_id = p_user AND p.account_role IN ('owner', 'admin', 'agent')
$$;
ALTER FUNCTION public.advance_member_area(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.advance_member_area(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.advance_actor(p_account UUID, p_actor UUID, OUT actor_name TEXT, OUT actor_area TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  actor_area := public.advance_member_area(p_account, p_actor);
  IF actor_area IS NULL THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown') INTO actor_name
    FROM public.profiles p WHERE p.account_id = p_account AND p.user_id = p_actor;
  IF NOT COALESCE((SELECT ps.order_payments_enabled FROM public.order_payment_settings ps WHERE ps.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
END $$;
ALTER FUNCTION public.advance_actor(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.advance_actor(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- The caller's own area, for the application gate and for RLS.
CREATE FUNCTION public.advance_my_area(p_account UUID) RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.advance_member_area(p_account, auth.uid())
$$;
ALTER FUNCTION public.advance_my_area(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.advance_my_area(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.advance_my_area(UUID) TO authenticated;

CREATE FUNCTION public.advance_read_access(p_account UUID) RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.advance_my_area(p_account) IS NOT NULL
     AND COALESCE((SELECT ps.order_payments_enabled FROM public.order_payment_settings ps WHERE ps.account_id = p_account), FALSE)
$$;
ALTER FUNCTION public.advance_read_access(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.advance_read_access(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.advance_read_access(UUID) TO authenticated, service_role;

CREATE POLICY order_advance_decisions_select ON public.order_advance_decisions
  FOR SELECT TO authenticated USING (public.advance_read_access(account_id));
DROP POLICY order_cancellation_refunds_select ON public.order_cancellation_refunds;
CREATE POLICY order_cancellation_refunds_select ON public.order_cancellation_refunds
  FOR SELECT TO authenticated USING (public.advance_read_access(account_id));
DROP POLICY order_cancellation_refund_voids_select ON public.order_cancellation_refund_voids;
CREATE POLICY order_cancellation_refund_voids_select ON public.order_cancellation_refund_voids
  FOR SELECT TO authenticated USING (public.advance_read_access(account_id));

CREATE FUNCTION public.set_advance_collections_member(p_account UUID, p_actor UUID, p_member UUID, p_allowed BOOLEAN) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_name TEXT; v_changed BOOLEAN;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_member IS NULL OR p_allowed IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown') INTO v_name FROM public.profiles p
   WHERE p.account_id = p_account AND p.user_id = p_actor AND p.account_role IN ('owner', 'admin');
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.account_id = p_account AND p.user_id = p_member
                  AND p.account_role IN ('owner', 'admin', 'agent')) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p_allowed THEN
    INSERT INTO public.advance_collections_members (account_id, user_id, granted_by) VALUES (p_account, p_member, p_actor)
      ON CONFLICT (account_id, user_id) DO NOTHING;
  ELSE
    DELETE FROM public.advance_collections_members WHERE account_id = p_account AND user_id = p_member;
  END IF;
  v_changed := FOUND;
  IF v_changed THEN
    INSERT INTO public.advance_collections_member_events (account_id, user_id, allowed, actor_user_id, actor_name)
      VALUES (p_account, p_member, p_allowed, p_actor, v_name);
  END IF;
  RETURN jsonb_build_object('ok', TRUE, 'changed', v_changed);
END $$;
ALTER FUNCTION public.set_advance_collections_member(UUID, UUID, UUID, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.set_advance_collections_member(UUID, UUID, UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_advance_collections_member(UUID, UUID, UUID, BOOLEAN) TO service_role;

-- ---------------- Money facts of one order (read only) ----------------
-- context NULL = the order has no cancellation, late-cancellation request or not-picked-up case.
-- paid_confirmed: the snapshot of the cancellation when it exists, otherwise the confirmed payments.
CREATE FUNCTION public.order_advance_money(
  p_account UUID, p_order UUID,
  OUT context TEXT, OUT paid_confirmed NUMERIC, OUT unconfirmed INTEGER, OUT refunded NUMERIC
) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT
    CASE
      WHEN c.order_id IS NOT NULL THEN 'cancellation'
      WHEN EXISTS (SELECT 1 FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.order_id = p_order) THEN 'late_cancellation'
      WHEN EXISTS (SELECT 1 FROM public.non_pickup_cases x WHERE x.account_id = p_account AND x.order_id = p_order) THEN 'non_pickup'
    END,
    COALESCE(c.paid_confirmed,
      (SELECT SUM(p.amount) FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'confirmed'),
      0)::numeric(12,2),
    (SELECT count(*)::integer FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'recorded'),
    COALESCE((SELECT SUM(r.amount) FROM public.order_cancellation_refunds r
               WHERE r.account_id = p_account AND r.order_id = p_order
                 AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refund_voids v WHERE v.refund_id = r.id)), 0)::numeric(12,2)
  FROM (SELECT 1) one
  LEFT JOIN public.order_cancellations c ON c.account_id = p_account AND c.order_id = p_order
$$;
ALTER FUNCTION public.order_advance_money(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_advance_money(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- TRUE while the advance of the order still needs a decision: marked pending, or money confirmed and nothing decided.
CREATE FUNCTION public.order_advance_open(p_account UUID, p_order UUID) RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE((SELECT s.enabled FROM public.order_advance_settings s WHERE s.account_id = p_account), FALSE)
     AND COALESCE(
           (SELECT d.decision = 'pending' FROM public.order_advance_decisions d
             WHERE d.account_id = p_account AND d.order_id = p_order ORDER BY d.version DESC LIMIT 1),
           (SELECT m.paid_confirmed > 0 OR m.unconfirmed > 0 FROM public.order_advance_money(p_account, p_order) m))
$$;
ALTER FUNCTION public.order_advance_open(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_advance_open(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------- Record or correct the decision ----------------
-- p_expected_version = 0 for the first one. Refusals return {"ok": false, "reason": ...} and write nothing.
CREATE FUNCTION public.record_order_advance_decision(
  p_account UUID, p_actor UUID, p_order UUID, p_request_key TEXT, p_expected_version INTEGER,
  p_decision TEXT, p_planned_amount NUMERIC, p_reason TEXT, p_support TEXT
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  m RECORD;
  v_last public.order_advance_decisions%ROWTYPE;
  v_existing public.order_advance_decisions%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_support TEXT := NULLIF(btrim(p_support), '');
  v_hash TEXT;
  v_version INTEGER;
BEGIN
  SELECT * INTO a FROM public.advance_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT s.enabled FROM public.order_advance_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  IF p_order IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$' OR p_expected_version IS NULL OR p_expected_version < 0
     OR p_decision IS NULL OR p_decision NOT IN ('yes', 'no', 'pending') OR v_reason IS NULL OR char_length(v_reason) > 500
     OR char_length(v_support) > 1000
     OR (p_decision = 'no' AND v_support IS NULL)
     OR ((p_decision = 'yes') <> (p_planned_amount IS NOT NULL))
     OR p_planned_amount <= 0 OR p_planned_amount <> round(p_planned_amount, 2) OR p_planned_amount > 99999999 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  v_hash := md5(jsonb_build_array(p_order, p_actor, p_expected_version, p_decision, p_planned_amount::numeric(12,2), v_reason, v_support)::text);
  SELECT * INTO v_existing FROM public.order_advance_decisions WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE, 'version', v_existing.version);
  END IF;

  SELECT * INTO m FROM public.order_advance_money(p_account, p_order);
  IF m.context IS NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'no_advance_case'); END IF;
  SELECT * INTO v_last FROM public.order_advance_decisions WHERE account_id = p_account AND order_id = p_order ORDER BY version DESC LIMIT 1;
  v_version := COALESCE(v_last.version, 0);
  IF v_version <> p_expected_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'version', v_version);
  END IF;
  IF p_decision = 'yes' THEN
    IF m.paid_confirmed <= 0 THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'no_confirmed_payment'); END IF;
    IF p_planned_amount > m.paid_confirmed THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'exceeds_paid', 'limit', m.paid_confirmed);
    END IF;
    IF p_planned_amount < m.refunded THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'below_refunded', 'limit', m.refunded);
    END IF;
  ELSIF m.refunded > 0 THEN
    -- money was already returned: the plan cannot say "no" or "undecided" over a standing refund record
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'refund_already_recorded', 'limit', m.refunded);
  END IF;

  INSERT INTO public.order_advance_decisions
    (account_id, order_id, version, context, decision, planned_amount, reason, support, previous_decision, previous_amount,
     paid_confirmed, refunded, actor_user_id, actor_name, actor_area, request_key, payload_hash)
  VALUES (p_account, p_order, v_version + 1, m.context, p_decision, p_planned_amount, v_reason, v_support, v_last.decision, v_last.planned_amount,
          m.paid_confirmed, m.refunded, p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'version', v_version + 1);
END $$;
ALTER FUNCTION public.record_order_advance_decision(UUID, UUID, UUID, TEXT, INTEGER, TEXT, NUMERIC, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_order_advance_decision(UUID, UUID, UUID, TEXT, INTEGER, TEXT, NUMERIC, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_order_advance_decision(UUID, UUID, UUID, TEXT, INTEGER, TEXT, NUMERIC, TEXT, TEXT) TO service_role;

-- ---------------- Tray: every order with a Phase 3 case, with its money and current decision ----------------
CREATE FUNCTION public.list_order_advances(
  p_account UUID, p_actor UUID, p_filter TEXT, p_order UUID DEFAULT NULL, p_after UUID DEFAULT NULL, p_limit INTEGER DEFAULT 25
) RETURNS TABLE (
  order_id UUID, customer_name TEXT, product TEXT, context TEXT, cancelled BOOLEAN, paid_confirmed NUMERIC, unconfirmed INTEGER,
  refunded NUMERIC, decision TEXT, planned_amount NUMERIC, version INTEGER, decided_by TEXT, decided_at TIMESTAMPTZ
) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
#variable_conflict use_column
BEGIN
  PERFORM public.advance_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT s.enabled FROM public.order_advance_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  IF p_filter IS NULL OR p_filter NOT IN ('open', 'yes', 'no', 'all') OR p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  WITH cases AS (
    SELECT c.order_id FROM public.order_cancellations c WHERE c.account_id = p_account
    UNION SELECT l.order_id FROM public.late_cancellation_requests l WHERE l.account_id = p_account
    UNION SELECT n.order_id FROM public.non_pickup_cases n WHERE n.account_id = p_account
  ), listed AS (
    SELECT o.id AS order_id, o.customer_name::text AS customer_name, o.product::text AS product, m.context,
           EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = p_account AND x.order_id = o.id) AS cancelled,
           m.paid_confirmed, m.unconfirmed, m.refunded, d.decision, d.planned_amount, COALESCE(d.version, 0) AS version,
           d.actor_name AS decided_by, d.created_at AS decided_at
      FROM cases
      JOIN public.order_confirmations o ON o.id = cases.order_id AND o.account_id = p_account
      CROSS JOIN LATERAL public.order_advance_money(p_account, o.id) m
      LEFT JOIN LATERAL (SELECT * FROM public.order_advance_decisions x
                          WHERE x.account_id = p_account AND x.order_id = o.id ORDER BY x.version DESC LIMIT 1) d ON TRUE
  )
  SELECT * FROM listed r
   WHERE (p_order IS NULL OR r.order_id = p_order)
     AND (p_after IS NULL OR r.order_id < p_after)
     AND CASE p_filter
           -- open: needs a decision, or an approved refund is not complete yet
           WHEN 'open' THEN (r.decision IS NULL AND (r.paid_confirmed > 0 OR r.unconfirmed > 0)) OR r.decision = 'pending'
                            OR (r.decision = 'yes' AND r.refunded < r.planned_amount)
           WHEN 'yes' THEN r.decision = 'yes'
           WHEN 'no' THEN r.decision = 'no'
           ELSE TRUE
         END
   ORDER BY r.order_id DESC
   LIMIT p_limit + 1;
END $$;
ALTER FUNCTION public.list_order_advances(UUID, UUID, TEXT, UUID, UUID, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_order_advances(UUID, UUID, TEXT, UUID, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_order_advances(UUID, UUID, TEXT, UUID, UUID, INTEGER) TO service_role;

-- ---------------- Performed refunds: widened to the three areas, tied to the decision ----------------
-- A late cancellation or a not-picked-up order is not cancelled, so the record belongs to the ORDER, not to a cancellation.
ALTER TABLE public.order_cancellation_refunds DROP CONSTRAINT order_cancellation_refunds_account_id_order_id_fkey;
ALTER TABLE public.order_cancellation_refunds ADD CONSTRAINT order_cancellation_refunds_order_fk
  FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id);

CREATE OR REPLACE FUNCTION public.order_cancellation_refund_actor(p_account UUID, p_actor UUID) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE a RECORD;
BEGIN
  SELECT * INTO a FROM public.advance_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT s.recording_enabled FROM public.order_cancellation_refund_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  RETURN a.actor_name;
END $$;

CREATE OR REPLACE FUNCTION public.record_order_cancellation_refund(
  p_account UUID, p_actor UUID, p_order UUID, p_request_key TEXT, p_refund UUID, p_amount NUMERIC, p_method TEXT,
  p_operation_number TEXT, p_refunded_on DATE, p_note TEXT, p_storage_path TEXT, p_sha256 TEXT, p_mime TEXT, p_size INTEGER
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name TEXT;
  m RECORD;
  d public.order_advance_decisions%ROWTYPE;
  v_existing public.order_cancellation_refunds%ROWTYPE;
  v_method TEXT := btrim(p_method);
  v_operation TEXT := btrim(p_operation_number);
  v_note TEXT := btrim(p_note);
  v_hash TEXT;
BEGIN
  v_name := public.order_cancellation_refund_actor(p_account, p_actor);
  IF p_order IS NULL OR p_refund IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$'
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount <> round(p_amount, 2) OR p_amount > 99999999
     OR v_method IS NULL OR char_length(v_method) NOT BETWEEN 1 AND 40
     OR v_operation IS NULL OR char_length(v_operation) NOT BETWEEN 1 AND 60
     OR v_note IS NULL OR char_length(v_note) NOT BETWEEN 1 AND 300
     OR p_refunded_on IS NULL OR p_refunded_on > (now() AT TIME ZONE 'America/Lima')::date
     OR p_sha256 IS NULL OR p_storage_path IS NULL OR p_mime IS NULL OR p_size IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  PERFORM public.order_payments_lock(p_order);
  SELECT * INTO m FROM public.order_advance_money(p_account, p_order);
  IF m.context IS NULL OR NOT EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.id = p_order AND o.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'no_advance_case');
  END IF;

  -- The file is identified by its content, so a retry with a fresh upload path is still the same request.
  v_hash := md5(jsonb_build_array(p_order, p_actor, p_amount::numeric(12,2), v_method, v_operation, p_refunded_on, v_note, p_sha256)::text);
  SELECT * INTO v_existing FROM public.order_cancellation_refunds WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE, 'refund_id', v_existing.id);
  END IF;

  IF m.paid_confirmed <= 0 THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'refund_not_required'); END IF;
  -- Reconcile first: a payment still awaiting confirmation makes the amount ambiguous.
  IF m.unconfirmed > 0 THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'unreconciled_payments'); END IF;
  SELECT * INTO d FROM public.order_advance_decisions WHERE account_id = p_account AND order_id = p_order ORDER BY version DESC LIMIT 1;
  IF d.decision IS DISTINCT FROM 'yes' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'decision_required'); END IF;
  -- The same bank operation or the same proof must not be counted twice for an order while the first record stands.
  IF EXISTS (
    SELECT 1 FROM public.order_cancellation_refunds r
     WHERE r.account_id = p_account AND r.order_id = p_order
       AND (r.sha256 = p_sha256 OR (lower(r.method) = lower(v_method) AND lower(r.operation_number) = lower(v_operation)))
       AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refund_voids v WHERE v.refund_id = r.id)
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'duplicate_refund');
  END IF;
  IF m.refunded + p_amount > m.paid_confirmed THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'exceeds_paid', 'remaining', m.paid_confirmed - m.refunded);
  END IF;
  IF m.refunded + p_amount > d.planned_amount THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'exceeds_planned', 'remaining', d.planned_amount - m.refunded);
  END IF;

  INSERT INTO public.order_cancellation_refunds
    (id, account_id, order_id, amount, method, operation_number, refunded_on, note, storage_path, sha256, mime_type, size_bytes,
     actor_user_id, actor_name, request_key, payload_hash)
  VALUES (p_refund, p_account, p_order, p_amount, v_method, v_operation, p_refunded_on, v_note, p_storage_path, p_sha256, p_mime, p_size,
          p_actor, v_name, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'refund_id', p_refund, 'remaining', d.planned_amount - m.refunded - p_amount);
END $$;

-- Voiding a recorded refund stays with the Supervisor: widening it was not expressly agreed.
CREATE OR REPLACE FUNCTION public.void_order_cancellation_refund(p_account UUID, p_actor UUID, p_order UUID, p_refund UUID, p_reason TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_name TEXT; v_reason TEXT := btrim(p_reason);
BEGIN
  v_name := public.order_cancellation_refund_actor(p_account, p_actor);
  IF public.advance_member_area(p_account, p_actor) <> 'supervisor' THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF p_order IS NULL OR p_refund IS NULL OR v_reason IS NULL OR char_length(v_reason) NOT BETWEEN 1 AND 300 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_payments_lock(p_order);
  IF NOT EXISTS (SELECT 1 FROM public.order_cancellation_refunds WHERE id = p_refund AND account_id = p_account AND order_id = p_order) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.order_cancellation_refund_voids (refund_id, account_id, order_id, reason, actor_user_id, actor_name)
    VALUES (p_refund, p_account, p_order, v_reason, p_actor, v_name)
    ON CONFLICT (refund_id) DO NOTHING;
  RETURN jsonb_build_object('ok', TRUE, 'changed', FOUND);
END $$;

-- ---------------- "Pending keeps the case open" ----------------
-- Same lock as the decision writer, so closing and deciding cannot cross. Nothing happens unless the account enabled decisions.
CREATE FUNCTION public.order_advance_close_guard() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_order UUID := NEW.order_id;
BEGIN
  IF v_order IS NULL THEN RETURN NEW; END IF;
  PERFORM public.order_payments_lock(v_order);
  IF public.order_advance_open(NEW.account_id, v_order) THEN
    RAISE EXCEPTION 'advance_decision_pending' USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END $$;
ALTER FUNCTION public.order_advance_close_guard() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_advance_close_guard() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER non_pickup_cases_advance_guard BEFORE UPDATE OF management_status ON public.non_pickup_cases
  FOR EACH ROW WHEN (NEW.management_status = 'resolved' AND OLD.management_status <> 'resolved')
  EXECUTE FUNCTION public.order_advance_close_guard();
CREATE TRIGGER logistics_incidents_advance_guard BEFORE UPDATE OF status ON public.logistics_incidents
  FOR EACH ROW WHEN (NEW.type_code = 'AUD-12' AND NEW.status = 'resolved' AND OLD.status <> 'resolved')
  EXECUTE FUNCTION public.order_advance_close_guard();

-- ---------------- D05: Collections follows up not-picked-up orders ----------------
-- Physical return stays Logistics-only and reopen Supervisor-only (enforced inside the 20270101000000 functions).
CREATE OR REPLACE FUNCTION public.non_pickup_member_area(p_account UUID, p_user UUID)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$ SELECT public.advance_member_area(p_account, p_user) $$;

CREATE OR REPLACE FUNCTION public.non_pickup_actor(p_account UUID, p_actor UUID, OUT actor_name TEXT, OUT actor_area TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  actor_area := public.advance_member_area(p_account, p_actor);
  IF actor_area IS NULL THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown') INTO actor_name
    FROM public.profiles p WHERE p.account_id = p_account AND p.user_id = p_actor;
  IF NOT COALESCE((SELECT s.enabled FROM public.non_pickup_case_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.non_pickup_read_access(p_account UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT public.advance_my_area(p_account) IS NOT NULL
     AND COALESCE((SELECT s.enabled FROM public.non_pickup_case_settings s WHERE s.account_id = p_account), FALSE)
$$;

ALTER TABLE public.non_pickup_case_events DROP CONSTRAINT non_pickup_case_events_roles;
ALTER TABLE public.non_pickup_case_events ADD CONSTRAINT non_pickup_case_events_roles
  CHECK (actor_area IN ('logistics', 'supervisor', 'collections'));
