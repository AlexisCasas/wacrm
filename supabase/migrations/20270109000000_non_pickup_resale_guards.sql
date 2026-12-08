-- ============================================================
-- 20270109000000_non_pickup_resale_guards
--
-- Fase 3 · F3-04B / F3-04C, preparation of a resale (owner's request of 08/12/2026):
--   * the ORIGINAL CUSTOMER REAPPEARS: it is recorded and blocks holding and proposing; only the Supervisor lifts it, with a reason;
--   * a proposal now checks the same blockers as a hold (it did not: a unit held before the original customer picked up, or before an
--     unconfirmed payment appeared, could still receive a proposal);
--   * EXPENSES actually incurred are recorded apart from advances and refunds, with date and reference, and can only be voided, not edited;
--   * one read that shows, separately, the advance, the refund decision, the money returned, the expenses, and the days since the verified
--     arrival (D+20 offer evaluation, D+30 abandonment). Those milestones inform; they authorise nothing.
--
-- STILL NO SALE: nothing writes 'resold' (the trigger of 20270104000000 stays) and 'authorization_pending' and 'legal_conditions_pending'
-- are always among the blockers. Nothing here charges, returns, retains, debits an expense to anyone, transfers ownership or messages.
-- Additive. Redefines only Phase 3 functions of 20270104000000 (not applied anywhere).
-- ============================================================

CREATE TABLE public.non_pickup_customer_returns (
  account_id UUID NOT NULL,
  order_id UUID NOT NULL,
  case_id UUID NOT NULL,
  version INTEGER NOT NULL CHECK (version >= 1),
  kind TEXT NOT NULL CHECK (kind IN ('reappeared', 'dismissed')),
  note TEXT NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 500),
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  actor_area TEXT NOT NULL CHECK (actor_area IN ('logistics', 'supervisor', 'collections')),
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  payload_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, order_id, version),
  UNIQUE (account_id, request_key),
  FOREIGN KEY (case_id, account_id) REFERENCES public.non_pickup_cases (id, account_id),
  FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id)
);

CREATE TABLE public.non_pickup_expenses (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  case_id UUID NOT NULL,
  order_id UUID NOT NULL,
  concept TEXT NOT NULL CHECK (concept IN ('outbound_freight', 'return_freight', 'storage', 'other')),
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  spent_on DATE NOT NULL,
  reference TEXT NOT NULL CHECK (char_length(btrim(reference)) BETWEEN 1 AND 200),
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  payload_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (account_id, request_key),
  FOREIGN KEY (case_id, account_id) REFERENCES public.non_pickup_cases (id, account_id),
  FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id)
);
CREATE INDEX non_pickup_expenses_case ON public.non_pickup_expenses (account_id, case_id, created_at);
CREATE TABLE public.non_pickup_expense_voids (
  expense_id UUID PRIMARY KEY REFERENCES public.non_pickup_expenses(id),
  account_id UUID NOT NULL,
  reason TEXT NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 500),
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TRIGGER non_pickup_customer_returns_immutable BEFORE UPDATE OR DELETE ON public.non_pickup_customer_returns
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
CREATE TRIGGER non_pickup_expenses_immutable BEFORE UPDATE OR DELETE ON public.non_pickup_expenses
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
CREATE TRIGGER non_pickup_expense_voids_immutable BEFORE UPDATE OR DELETE ON public.non_pickup_expense_voids
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['non_pickup_customer_returns', 'non_pickup_expenses', 'non_pickup_expense_voids'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated, service_role', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id))', t || '_select', t);
  END LOOP;
END $$;

-- TRUE while the latest word about the original customer is that they came back.
CREATE FUNCTION public.non_pickup_customer_waiting(p_account UUID, p_order UUID) RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE((SELECT r.kind = 'reappeared' FROM public.non_pickup_customer_returns r
                    WHERE r.account_id = p_account AND r.order_id = p_order ORDER BY r.version DESC LIMIT 1), FALSE)
$$;
ALTER FUNCTION public.non_pickup_customer_waiting(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_customer_waiting(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- Logistics, Supervisor and Collections report it; lifting it is the Supervisor's.
CREATE FUNCTION public.record_non_pickup_customer_return(
  p_account UUID, p_actor UUID, p_case UUID, p_request_key TEXT, p_kind TEXT, p_note TEXT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  c public.non_pickup_cases%ROWTYPE;
  e public.non_pickup_customer_returns%ROWTYPE;
  v_note TEXT := NULLIF(btrim(p_note), '');
  v_hash TEXT;
  v_version INTEGER;
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_case IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$' OR p_kind IS NULL
     OR p_kind NOT IN ('reappeared', 'dismissed') OR v_note IS NULL OR char_length(v_note) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF p_kind = 'dismissed' AND a.actor_area <> 'supervisor' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'supervisor_required'); END IF;
  SELECT * INTO c FROM public.non_pickup_cases WHERE account_id = p_account AND id = p_case;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  PERFORM public.order_shipments_lock(c.order_id);
  v_hash := md5(jsonb_build_array(p_actor, p_case, p_kind, v_note)::text);
  SELECT * INTO e FROM public.non_pickup_customer_returns WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF e.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE);
  END IF;
  IF (p_kind = 'reappeared') = public.non_pickup_customer_waiting(p_account, c.order_id) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', CASE WHEN p_kind = 'reappeared' THEN 'already_recorded' ELSE 'nothing_to_dismiss' END);
  END IF;
  SELECT COALESCE(max(r.version), 0) + 1 INTO v_version FROM public.non_pickup_customer_returns r WHERE r.account_id = p_account AND r.order_id = c.order_id;
  INSERT INTO public.non_pickup_customer_returns
    (account_id, order_id, case_id, version, kind, note, actor_user_id, actor_name, actor_area, request_key, payload_hash)
  VALUES (p_account, c.order_id, p_case, v_version, p_kind, v_note, p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE);
END $$;

-- An expense that happened. It is debited to nobody: who bears it has not been decided.
CREATE FUNCTION public.record_non_pickup_expense(
  p_account UUID, p_actor UUID, p_case UUID, p_request_key TEXT, p_concept TEXT, p_amount NUMERIC, p_spent_on DATE, p_reference TEXT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  c public.non_pickup_cases%ROWTYPE;
  e public.non_pickup_expenses%ROWTYPE;
  v_reference TEXT := NULLIF(btrim(p_reference), '');
  v_hash TEXT;
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_case IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$'
     OR p_concept IS NULL OR p_concept NOT IN ('outbound_freight', 'return_freight', 'storage', 'other')
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount <> round(p_amount, 2) OR p_amount > 99999999
     OR p_spent_on IS NULL OR p_spent_on > (now() AT TIME ZONE 'America/Lima')::date
     OR v_reference IS NULL OR char_length(v_reference) > 200 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO c FROM public.non_pickup_cases WHERE account_id = p_account AND id = p_case;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_expense:' || p_case::text, 0));
  v_hash := md5(jsonb_build_array(p_actor, p_case, p_concept, p_amount::numeric(12,2), p_spent_on, v_reference)::text);
  SELECT * INTO e FROM public.non_pickup_expenses WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF e.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE);
  END IF;
  -- the same receipt for the same concept is counted once while the first record stands
  IF EXISTS (SELECT 1 FROM public.non_pickup_expenses x WHERE x.account_id = p_account AND x.case_id = p_case AND x.concept = p_concept
              AND lower(x.reference) = lower(v_reference)
              AND NOT EXISTS (SELECT 1 FROM public.non_pickup_expense_voids v WHERE v.expense_id = x.id)) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'duplicate_expense');
  END IF;
  INSERT INTO public.non_pickup_expenses
    (account_id, case_id, order_id, concept, amount, spent_on, reference, actor_user_id, actor_name, request_key, payload_hash)
  VALUES (p_account, p_case, c.order_id, p_concept, p_amount, p_spent_on, v_reference, p_actor, a.actor_name, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE);
END $$;

CREATE FUNCTION public.void_non_pickup_expense(p_account UUID, p_actor UUID, p_expense UUID, p_reason TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE a RECORD; v_reason TEXT := NULLIF(btrim(p_reason), '');
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_expense IS NULL OR v_reason IS NULL OR char_length(v_reason) > 500 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;
  IF a.actor_area <> 'supervisor' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'supervisor_required'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.non_pickup_expenses x WHERE x.account_id = p_account AND x.id = p_expense) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.non_pickup_expense_voids (expense_id, account_id, reason, actor_user_id, actor_name)
    VALUES (p_expense, p_account, v_reason, p_actor, a.actor_name) ON CONFLICT (expense_id) DO NOTHING;
  RETURN jsonb_build_object('ok', TRUE, 'replayed', NOT FOUND);
END $$;

-- One returned case, with every kind of money kept apart. Read only.
CREATE FUNCTION public.get_non_pickup_case_ledger(p_account UUID, p_actor UUID, p_case UUID)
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
    'milestone', CASE WHEN v_days >= 30 THEN 'abandonment_review' WHEN v_days >= 20 THEN 'review_offer' ELSE 'before_review' END,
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

ALTER FUNCTION public.record_non_pickup_customer_return(UUID, UUID, UUID, TEXT, TEXT, TEXT) OWNER TO postgres;
ALTER FUNCTION public.record_non_pickup_expense(UUID, UUID, UUID, TEXT, TEXT, NUMERIC, DATE, TEXT) OWNER TO postgres;
ALTER FUNCTION public.void_non_pickup_expense(UUID, UUID, UUID, TEXT) OWNER TO postgres;
ALTER FUNCTION public.get_non_pickup_case_ledger(UUID, UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_non_pickup_customer_return(UUID, UUID, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_non_pickup_expense(UUID, UUID, UUID, TEXT, TEXT, NUMERIC, DATE, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.void_non_pickup_expense(UUID, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_non_pickup_case_ledger(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_non_pickup_customer_return(UUID, UUID, UUID, TEXT, TEXT, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_non_pickup_expense(UUID, UUID, UUID, TEXT, TEXT, NUMERIC, DATE, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.void_non_pickup_expense(UUID, UUID, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_non_pickup_case_ledger(UUID, UUID, UUID) TO service_role;

-- ---------------- the same blockers for holding and for proposing ----------------
CREATE OR REPLACE FUNCTION public.non_pickup_unit_blockers(p_account UUID, p_unit UUID) RETURNS TEXT[]
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT array_remove(ARRAY[
    CASE WHEN EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = u.order_id
                        AND (s.logistic_status = 'delivered' OR s.tracking_state = 'delivered'))
           OR EXISTS (SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id = p_account AND d.order_id = u.order_id)
           OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = u.order_id AND f.cleared_at IS NULL)
         THEN 'original_pickup' END,
    CASE WHEN public.non_pickup_customer_waiting(p_account, u.order_id) THEN 'original_customer_returned' END,
    CASE WHEN EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = u.order_id AND p.status = 'recorded')
         THEN 'ambiguous_payment' END,
    CASE WHEN u.status = 'not_available' THEN 'not_available' END,
    CASE WHEN c.management_status NOT IN ('returned', 'resolved') THEN 'case_not_returned' END,
    CASE WHEN public.order_advance_open(p_account, u.order_id) THEN 'advance_decision_open' END,
    'authorization_pending',
    'legal_conditions_pending'
  ]::text[], NULL)
  FROM public.non_pickup_recovered_units u
  JOIN public.non_pickup_cases c ON c.id = u.case_id AND c.account_id = u.account_id
  WHERE u.account_id = p_account AND u.id = p_unit
$$;

CREATE OR REPLACE FUNCTION public.set_non_pickup_unit_reservation(
  p_account UUID, p_actor UUID, p_unit UUID, p_request_key TEXT, p_expected_version INTEGER, p_action TEXT, p_reason TEXT,
  p_held_for TEXT DEFAULT NULL, p_hours INTEGER DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  u public.non_pickup_recovered_units%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_for TEXT := NULLIF(btrim(p_held_for), '');
  v_hash TEXT;
  v_replay JSONB;
  v_blockers TEXT[];
  v_hold public.non_pickup_unit_reservations%ROWTYPE;
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_unit IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$' OR p_expected_version IS NULL
     OR p_action IS NULL OR p_action NOT IN ('reserve', 'release') OR v_reason IS NULL OR char_length(v_reason) > 500
     OR (p_action = 'reserve' AND (v_for IS NULL OR char_length(v_for) > 120 OR p_hours IS NULL OR p_hours NOT BETWEEN 1 AND 168)) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF a.actor_area NOT IN ('logistics', 'supervisor') THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'logistics_or_supervisor_required'); END IF;
  v_hash := md5(jsonb_build_array(p_action, p_actor, p_unit, p_expected_version, v_reason, v_for, p_hours)::text);
  v_replay := public.non_pickup_unit_replay(p_account, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND id = p_unit;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  -- the tracking lock: a pickup arriving from the carrier cannot cross with this hold
  PERFORM public.order_shipments_lock(u.order_id);
  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND id = p_unit FOR UPDATE;
  IF u.row_version <> p_expected_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', u.row_version);
  END IF;
  SELECT * INTO v_hold FROM public.non_pickup_unit_reservations WHERE account_id = p_account AND unit_id = p_unit AND status = 'held';

  IF p_action = 'release' THEN
    IF u.status <> 'reserved' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_reserved', 'row_version', u.row_version); END IF;
    UPDATE public.non_pickup_unit_reservations SET status = 'released', released_at = clock_timestamp() WHERE id = v_hold.id;
    UPDATE public.non_pickup_recovered_units SET status = 'available', row_version = row_version + 1, updated_at = clock_timestamp() WHERE id = u.id;
    PERFORM public.non_pickup_unit_log(p_account, u.id, u.row_version + 1, 'released', 'reserved', 'available', v_reason,
      jsonb_build_object('reservation_id', v_hold.id), p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
    RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'unit_id', u.id, 'row_version', u.row_version + 1, 'status', 'available');
  END IF;

  IF u.status = 'reserved' AND v_hold.expires_at > clock_timestamp() THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_reserved', 'row_version', u.row_version);
  END IF;
  v_blockers := public.non_pickup_unit_blockers(p_account, u.id);
  IF v_blockers && ARRAY['original_pickup', 'original_customer_returned', 'ambiguous_payment', 'not_available', 'case_not_returned'] THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'blocked', 'blockers', to_jsonb(v_blockers), 'row_version', u.row_version);
  END IF;
  IF v_hold.id IS NOT NULL THEN
    UPDATE public.non_pickup_unit_reservations SET status = 'expired', released_at = clock_timestamp() WHERE id = v_hold.id;
  END IF;
  INSERT INTO public.non_pickup_unit_reservations (account_id, unit_id, held_for, requested_by, requested_by_name, expires_at)
    VALUES (p_account, u.id, v_for, p_actor, a.actor_name, clock_timestamp() + make_interval(hours => p_hours)) RETURNING * INTO v_hold;
  UPDATE public.non_pickup_recovered_units SET status = 'reserved', row_version = row_version + 1, updated_at = clock_timestamp() WHERE id = u.id;
  PERFORM public.non_pickup_unit_log(p_account, u.id, u.row_version + 1, 'reserved', u.status, 'reserved', v_reason,
    jsonb_build_object('reservation_id', v_hold.id, 'held_for', v_for, 'expires_at', v_hold.expires_at),
    p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'unit_id', u.id, 'row_version', u.row_version + 1, 'status', 'reserved');
END $$;

CREATE OR REPLACE FUNCTION public.save_non_pickup_resale_proposal(
  p_account UUID, p_actor UUID, p_unit UUID, p_request_key TEXT, p_expected_version INTEGER, p_negotiated_price NUMERIC,
  p_expenses JSONB, p_new_order UUID, p_note TEXT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  u public.non_pickup_recovered_units%ROWTYPE;
  v_hold public.non_pickup_unit_reservations%ROWTYPE;
  v_note TEXT := NULLIF(btrim(p_note), '');
  v_hash TEXT;
  v_replay JSONB;
  v_total NUMERIC(12,2);
  v_price NUMERIC(12,2);
  v_version INTEGER;
  v_blockers TEXT[];
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_unit IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$' OR p_expected_version IS NULL
     OR p_negotiated_price IS NULL OR p_negotiated_price <= 0 OR p_negotiated_price <> round(p_negotiated_price, 2) OR p_negotiated_price > 99999999
     OR v_note IS NULL OR char_length(v_note) > 500 OR p_expenses IS NULL OR jsonb_typeof(p_expenses) <> 'array' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_expenses) > 20 OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_expenses) e
        WHERE jsonb_typeof(e) <> 'object' OR jsonb_typeof(e -> 'concept') IS DISTINCT FROM 'string'
           OR char_length(btrim(e ->> 'concept')) NOT BETWEEN 1 AND 80 OR jsonb_typeof(e -> 'amount') IS DISTINCT FROM 'number'
           OR (e ->> 'amount')::numeric <= 0 OR (e ->> 'amount')::numeric > 99999999) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  v_hash := md5(jsonb_build_array('proposal', p_actor, p_unit, p_expected_version, p_negotiated_price::numeric(12,2), p_expenses, p_new_order, v_note)::text);
  v_replay := public.non_pickup_unit_replay(p_account, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND id = p_unit;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  -- the tracking lock first (as the hold does): a pickup or a reappearance cannot cross with this proposal
  PERFORM public.order_shipments_lock(u.order_id);
  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND id = p_unit FOR UPDATE;
  IF u.row_version <> p_expected_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', u.row_version);
  END IF;
  SELECT * INTO v_hold FROM public.non_pickup_unit_reservations WHERE account_id = p_account AND unit_id = p_unit AND status = 'held';
  IF u.status <> 'reserved' OR v_hold.id IS NULL OR v_hold.expires_at <= clock_timestamp() THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_reserved', 'row_version', u.row_version);
  END IF;
  -- a hold made yesterday does not allow a proposal if something changed since
  v_blockers := public.non_pickup_unit_blockers(p_account, u.id);
  IF v_blockers && ARRAY['original_pickup', 'original_customer_returned', 'ambiguous_payment', 'case_not_returned'] THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'blocked', 'blockers', to_jsonb(v_blockers), 'row_version', u.row_version);
  END IF;
  IF p_new_order IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_resale_order:' || p_new_order::text, 0));
    IF p_new_order = u.order_id
       OR NOT EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.account_id = p_account AND o.id = p_new_order)
       OR EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = p_account AND x.order_id = p_new_order)
       -- one new order carries one recovered unit: only the latest proposal of each other unit counts
       OR EXISTS (SELECT 1 FROM public.non_pickup_resale_proposals p WHERE p.account_id = p_account AND p.new_order_id = p_new_order AND p.unit_id <> p_unit
                    AND p.version = (SELECT max(q.version) FROM public.non_pickup_resale_proposals q WHERE q.account_id = p_account AND q.unit_id = p.unit_id)) THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_new_order', 'row_version', u.row_version);
    END IF;
  END IF;
  SELECT o.price INTO v_price FROM public.order_confirmations o WHERE o.account_id = p_account AND o.id = u.order_id;
  SELECT COALESCE(sum((e ->> 'amount')::numeric), 0) INTO v_total FROM jsonb_array_elements(p_expenses) e;
  SELECT COALESCE(max(p.version), 0) + 1 INTO v_version FROM public.non_pickup_resale_proposals p WHERE p.account_id = p_account AND p.unit_id = p_unit;

  INSERT INTO public.non_pickup_resale_proposals
    (account_id, unit_id, version, reservation_id, original_order_id, new_order_id, original_price, negotiated_price, expenses, expenses_total,
     note, actor_user_id, actor_name, actor_area)
  VALUES (p_account, p_unit, v_version, v_hold.id, u.order_id, p_new_order, v_price, p_negotiated_price, p_expenses, v_total,
          v_note, p_actor, a.actor_name, a.actor_area);
  UPDATE public.non_pickup_recovered_units SET row_version = row_version + 1, updated_at = clock_timestamp() WHERE id = u.id;
  PERFORM public.non_pickup_unit_log(p_account, u.id, u.row_version + 1, 'proposal', 'reserved', 'reserved', v_note,
    jsonb_build_object('proposal_version', v_version), p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'unit_id', u.id, 'row_version', u.row_version + 1, 'status', 'reserved');
END $$;
