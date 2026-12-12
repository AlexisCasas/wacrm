-- ============================================================
-- 20270104000000_non_pickup_recovered_units
--
-- Fase 3 · D04 (owner of the product, 08/12/2026), safe parts of F3-04B / F3-04C: after the physical return recorded by
-- 20270101000000, Logistics verifies the product; a verified unit is available and can be held by ONE reservation; for a held unit a
-- sale PROPOSAL can be prepared (original price, negotiated price, expenses, optionally an existing new order linked to the original).
--
-- Stages: in review / in return / returned live on the case (non_pickup_cases); available / reserved / resold live here.
-- THERE IS NO SALE: no function writes 'resold' and a trigger refuses it, because nobody has defined who authorises a resale.
-- Nothing here creates or changes an order, payment, document, shipment, stock figure or message. The original order keeps everything.
--
-- Additive: five new tables and new functions. Every account is OFF by default.
-- ============================================================

CREATE TABLE public.non_pickup_unit_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.non_pickup_recovered_units (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  case_id UUID NOT NULL,
  order_id UUID NOT NULL,
  receipt_id UUID NOT NULL REFERENCES public.non_pickup_return_receipts(id),
  status TEXT NOT NULL CHECK (status IN ('available', 'not_available', 'reserved', 'resold')),
  product_matches BOOLEAN NOT NULL,
  unit_condition TEXT NOT NULL CHECK (unit_condition IN ('intact', 'damaged', 'incomplete')),
  row_version INTEGER NOT NULL DEFAULT 1 CHECK (row_version >= 1),
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (account_id, case_id),
  UNIQUE (id, account_id),
  FOREIGN KEY (case_id, account_id) REFERENCES public.non_pickup_cases (id, account_id),
  FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id),
  CONSTRAINT non_pickup_recovered_units_saleable CHECK (status IN ('not_available') OR (product_matches AND unit_condition = 'intact'))
);

-- One row per change of a unit: who, in which area, when and why. Also the idempotency record of every write.
CREATE TABLE public.non_pickup_unit_events (
  account_id UUID NOT NULL,
  unit_id UUID NOT NULL,
  version INTEGER NOT NULL,
  action TEXT NOT NULL CHECK (action IN ('verified', 'reserved', 'released', 'expired', 'proposal')),
  from_status TEXT,
  to_status TEXT NOT NULL,
  reason TEXT NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 500),
  detail JSONB NOT NULL DEFAULT '{}'::jsonb,
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  actor_area TEXT NOT NULL CHECK (actor_area IN ('logistics', 'supervisor', 'collections')),
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_:-]{8,100}$'),
  payload_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, unit_id, version),
  UNIQUE (account_id, request_key),
  FOREIGN KEY (unit_id, account_id) REFERENCES public.non_pickup_recovered_units (id, account_id)
);

CREATE TABLE public.non_pickup_unit_reservations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  unit_id UUID NOT NULL,
  status TEXT NOT NULL DEFAULT 'held' CHECK (status IN ('held', 'released', 'expired')),
  held_for TEXT NOT NULL CHECK (char_length(btrim(held_for)) BETWEEN 1 AND 120),
  requested_by UUID NOT NULL,
  requested_by_name TEXT NOT NULL,
  requested_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  expires_at TIMESTAMPTZ NOT NULL,
  released_at TIMESTAMPTZ,
  FOREIGN KEY (unit_id, account_id) REFERENCES public.non_pickup_recovered_units (id, account_id),
  CHECK ((status = 'held') = (released_at IS NULL))
);
-- Exclusive: whatever happens, two live holds of one unit cannot both commit.
CREATE UNIQUE INDEX non_pickup_unit_one_hold ON public.non_pickup_unit_reservations (account_id, unit_id) WHERE status = 'held';

CREATE TABLE public.non_pickup_resale_proposals (
  account_id UUID NOT NULL,
  unit_id UUID NOT NULL,
  version INTEGER NOT NULL CHECK (version >= 1),
  reservation_id UUID NOT NULL REFERENCES public.non_pickup_unit_reservations(id),
  original_order_id UUID NOT NULL,
  new_order_id UUID,
  original_price NUMERIC(12,2) NOT NULL,
  negotiated_price NUMERIC(12,2) NOT NULL CHECK (negotiated_price > 0),
  expenses JSONB NOT NULL CHECK (jsonb_typeof(expenses) = 'array'),
  expenses_total NUMERIC(12,2) NOT NULL CHECK (expenses_total >= 0),
  note TEXT NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 500),
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  actor_area TEXT NOT NULL CHECK (actor_area IN ('logistics', 'supervisor', 'collections')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, unit_id, version),
  FOREIGN KEY (unit_id, account_id) REFERENCES public.non_pickup_recovered_units (id, account_id),
  FOREIGN KEY (new_order_id, account_id) REFERENCES public.order_confirmations (id, account_id),
  CHECK (new_order_id IS NULL OR new_order_id <> original_order_id)
);

CREATE TRIGGER non_pickup_unit_events_immutable BEFORE UPDATE OR DELETE ON public.non_pickup_unit_events
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
CREATE TRIGGER non_pickup_resale_proposals_immutable BEFORE UPDATE OR DELETE ON public.non_pickup_resale_proposals
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();

CREATE FUNCTION public.non_pickup_unit_no_sale() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF NEW.status = 'resold' THEN RAISE EXCEPTION 'sale_authorization_not_defined' USING ERRCODE = '42501'; END IF;
  RETURN NEW;
END $$;
ALTER FUNCTION public.non_pickup_unit_no_sale() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_unit_no_sale() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER non_pickup_recovered_units_no_sale BEFORE INSERT OR UPDATE ON public.non_pickup_recovered_units
  FOR EACH ROW EXECUTE FUNCTION public.non_pickup_unit_no_sale();

ALTER TABLE public.non_pickup_unit_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_recovered_units ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_unit_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_unit_reservations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_resale_proposals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.non_pickup_unit_settings, public.non_pickup_recovered_units, public.non_pickup_unit_events,
  public.non_pickup_unit_reservations, public.non_pickup_resale_proposals FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE ON public.non_pickup_unit_settings TO service_role;
GRANT SELECT ON public.non_pickup_recovered_units, public.non_pickup_unit_events, public.non_pickup_unit_reservations,
  public.non_pickup_resale_proposals TO authenticated, service_role;
CREATE POLICY non_pickup_recovered_units_select ON public.non_pickup_recovered_units
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));
CREATE POLICY non_pickup_unit_events_select ON public.non_pickup_unit_events
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));
CREATE POLICY non_pickup_unit_reservations_select ON public.non_pickup_unit_reservations
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));
CREATE POLICY non_pickup_resale_proposals_select ON public.non_pickup_resale_proposals
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));

CREATE FUNCTION public.non_pickup_unit_actor(p_account UUID, p_actor UUID, OUT actor_name TEXT, OUT actor_area TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  SELECT a.actor_name, a.actor_area INTO actor_name, actor_area FROM public.non_pickup_actor(p_account, p_actor) a;
  IF NOT COALESCE((SELECT s.enabled FROM public.non_pickup_unit_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
END $$;
ALTER FUNCTION public.non_pickup_unit_actor(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_unit_actor(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- What stands between this unit and a sale RIGHT NOW. 'authorization_pending' is always there: no approval exists.
CREATE FUNCTION public.non_pickup_unit_blockers(p_account UUID, p_unit UUID) RETURNS TEXT[]
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT array_remove(ARRAY[
    CASE WHEN EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = u.order_id
                        AND (s.logistic_status = 'delivered' OR s.tracking_state = 'delivered'))
           OR EXISTS (SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id = p_account AND d.order_id = u.order_id)
           OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = u.order_id AND f.cleared_at IS NULL)
         THEN 'original_pickup' END,
    CASE WHEN EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = u.order_id AND p.status = 'recorded')
         THEN 'ambiguous_payment' END,
    CASE WHEN u.status = 'not_available' THEN 'not_available' END,
    CASE WHEN c.management_status NOT IN ('returned', 'resolved') THEN 'case_not_returned' END,
    CASE WHEN public.order_advance_open(p_account, u.order_id) THEN 'advance_decision_open' END,
    'authorization_pending'
  ]::text[], NULL)
  FROM public.non_pickup_recovered_units u
  JOIN public.non_pickup_cases c ON c.id = u.case_id AND c.account_id = u.account_id
  WHERE u.account_id = p_account AND u.id = p_unit
$$;
ALTER FUNCTION public.non_pickup_unit_blockers(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_unit_blockers(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- Internal: one event per version.
CREATE FUNCTION public.non_pickup_unit_log(
  p_account UUID, p_unit UUID, p_version INTEGER, p_action TEXT, p_from TEXT, p_to TEXT, p_reason TEXT, p_detail JSONB,
  p_actor UUID, p_name TEXT, p_area TEXT, p_key TEXT, p_hash TEXT
) RETURNS VOID LANGUAGE sql SET search_path = public AS $$
  INSERT INTO public.non_pickup_unit_events
    (account_id, unit_id, version, action, from_status, to_status, reason, detail, actor_user_id, actor_name, actor_area, request_key, payload_hash)
  VALUES (p_account, p_unit, p_version, p_action, p_from, p_to, p_reason, p_detail, p_actor, p_name, p_area, p_key, p_hash)
$$;
ALTER FUNCTION public.non_pickup_unit_log(UUID, UUID, INTEGER, TEXT, TEXT, TEXT, TEXT, JSONB, UUID, TEXT, TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_unit_log(UUID, UUID, INTEGER, TEXT, TEXT, TEXT, TEXT, JSONB, UUID, TEXT, TEXT, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;

-- Internal: answers a retry, or NULL for a new request. The caller holds the request lock.
CREATE FUNCTION public.non_pickup_unit_replay(p_account UUID, p_key TEXT, p_hash TEXT) RETURNS JSONB
LANGUAGE plpgsql SET search_path = public AS $$
DECLARE e public.non_pickup_unit_events%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_unit_request:' || p_account::text || ':' || p_key, 0));
  SELECT * INTO e FROM public.non_pickup_unit_events WHERE account_id = p_account AND request_key = p_key;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF e.payload_hash <> p_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
  RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE, 'unit_id', e.unit_id, 'row_version', e.version, 'status', e.to_status);
END $$;
ALTER FUNCTION public.non_pickup_unit_replay(UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_unit_replay(UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- Logistics verifies the returned product against the order. p_expected_version = 0 for the first verification.
-- Available only when it matches the order and is intact. The evidence is the return receipt already on file.
CREATE FUNCTION public.verify_non_pickup_unit(
  p_account UUID, p_actor UUID, p_case UUID, p_request_key TEXT, p_expected_version INTEGER, p_product_matches BOOLEAN,
  p_condition TEXT, p_reason TEXT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  c public.non_pickup_cases%ROWTYPE;
  u public.non_pickup_recovered_units%ROWTYPE;
  v_receipt UUID;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_hash TEXT;
  v_status TEXT;
  v_replay JSONB;
  v_version INTEGER;
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_case IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$' OR p_expected_version IS NULL OR p_expected_version < 0
     OR p_product_matches IS NULL OR p_condition IS NULL OR p_condition NOT IN ('intact', 'damaged', 'incomplete')
     OR v_reason IS NULL OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF a.actor_area <> 'logistics' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'logistics_verifier_required'); END IF;
  v_hash := md5(jsonb_build_array('verify', p_actor, p_case, p_expected_version, p_product_matches, p_condition, v_reason)::text);
  v_replay := public.non_pickup_unit_replay(p_account, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT * INTO c FROM public.non_pickup_cases WHERE account_id = p_account AND id = p_case FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT r.id INTO v_receipt FROM public.non_pickup_return_receipts r
   WHERE r.account_id = p_account AND r.case_id = p_case ORDER BY r.created_at DESC, r.id DESC LIMIT 1;
  IF v_receipt IS NULL OR c.management_status NOT IN ('returned', 'resolved') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'return_not_confirmed');
  END IF;
  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND case_id = p_case FOR UPDATE;
  v_version := COALESCE(u.row_version, 0);
  IF v_version <> p_expected_version THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', v_version); END IF;
  IF u.status = 'reserved' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'unit_reserved', 'row_version', v_version); END IF;

  v_status := CASE WHEN p_product_matches AND p_condition = 'intact' THEN 'available' ELSE 'not_available' END;
  IF v_version = 0 THEN
    INSERT INTO public.non_pickup_recovered_units (account_id, case_id, order_id, receipt_id, status, product_matches, unit_condition)
      VALUES (p_account, p_case, c.order_id, v_receipt, v_status, p_product_matches, p_condition) RETURNING * INTO u;
  ELSE
    UPDATE public.non_pickup_recovered_units SET status = v_status, product_matches = p_product_matches, unit_condition = p_condition,
      receipt_id = v_receipt, row_version = v_version + 1, updated_at = clock_timestamp() WHERE id = u.id;
  END IF;
  PERFORM public.non_pickup_unit_log(p_account, u.id, v_version + 1, 'verified', CASE WHEN v_version > 0 THEN u.status END, v_status, v_reason,
    jsonb_build_object('product_matches', p_product_matches, 'condition', p_condition, 'receipt_id', v_receipt),
    p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'unit_id', u.id, 'row_version', v_version + 1, 'status', v_status);
END $$;

-- Hold or release a unit. Logistics and Supervisor only: holding goods was not agreed for Collections.
-- p_hours is a technical limit (1..168) so a forgotten hold cannot block a unit for ever; it is not a business rule.
CREATE FUNCTION public.set_non_pickup_unit_reservation(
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
  IF v_blockers && ARRAY['original_pickup', 'ambiguous_payment', 'not_available', 'case_not_returned'] THEN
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

-- Prepare (or correct) the sale proposal of a held unit. A proposal is paperwork: it sells nothing and approves nothing.
-- p_expenses: [{"concept": text, "amount": number}], at most 20. p_new_order: an order already created by the usual commercial flow.
CREATE FUNCTION public.save_non_pickup_resale_proposal(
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

  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND id = p_unit FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF u.row_version <> p_expected_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', u.row_version);
  END IF;
  SELECT * INTO v_hold FROM public.non_pickup_unit_reservations WHERE account_id = p_account AND unit_id = p_unit AND status = 'held';
  IF u.status <> 'reserved' OR v_hold.id IS NULL OR v_hold.expires_at <= clock_timestamp() THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_reserved', 'row_version', u.row_version);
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

-- Every returned parcel: waiting for verification, or a unit with its hold, latest proposal and what blocks a sale.
CREATE FUNCTION public.list_non_pickup_units(p_account UUID, p_actor UUID, p_after UUID DEFAULT NULL, p_limit INTEGER DEFAULT 25)
RETURNS TABLE (
  case_id UUID, order_id UUID, unit_id UUID, row_version INTEGER, stage TEXT, customer_name TEXT, product TEXT, original_price NUMERIC,
  unit_condition TEXT, product_matches BOOLEAN, held_for TEXT, expires_at TIMESTAMPTZ, proposal JSONB, blockers TEXT[]
) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
#variable_conflict use_column
BEGIN
  PERFORM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;
  RETURN QUERY
  SELECT c.id, c.order_id, u.id, COALESCE(u.row_version, 0),
         CASE WHEN u.id IS NULL THEN 'returned'
              WHEN u.status = 'reserved' AND h.expires_at <= clock_timestamp() THEN 'available'
              ELSE u.status END,
         o.customer_name::text, o.product::text, o.price,
         u.unit_condition, u.product_matches,
         CASE WHEN h.expires_at > clock_timestamp() THEN h.held_for END,
         CASE WHEN h.expires_at > clock_timestamp() THEN h.expires_at END,
         CASE WHEN p.version IS NOT NULL THEN jsonb_build_object('version', p.version, 'negotiated_price', p.negotiated_price,
           'original_price', p.original_price, 'expenses', p.expenses, 'expenses_total', p.expenses_total, 'new_order_id', p.new_order_id,
           'note', p.note, 'actor_name', p.actor_name, 'created_at', p.created_at) END,
         CASE WHEN u.id IS NOT NULL THEN public.non_pickup_unit_blockers(p_account, u.id) ELSE ARRAY['not_verified', 'authorization_pending'] END
    FROM public.non_pickup_cases c
    JOIN public.order_confirmations o ON o.account_id = p_account AND o.id = c.order_id
    LEFT JOIN public.non_pickup_recovered_units u ON u.account_id = p_account AND u.case_id = c.id
    LEFT JOIN public.non_pickup_unit_reservations h ON h.account_id = p_account AND h.unit_id = u.id AND h.status = 'held'
    LEFT JOIN LATERAL (SELECT * FROM public.non_pickup_resale_proposals x WHERE x.account_id = p_account AND x.unit_id = u.id
                        ORDER BY x.version DESC LIMIT 1) p ON TRUE
   WHERE c.account_id = p_account
     AND EXISTS (SELECT 1 FROM public.non_pickup_return_receipts r WHERE r.account_id = p_account AND r.case_id = c.id)
     AND (p_after IS NULL OR c.id < p_after)
   ORDER BY c.id DESC
   LIMIT p_limit + 1;
END $$;

ALTER FUNCTION public.verify_non_pickup_unit(UUID, UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT, TEXT) OWNER TO postgres;
ALTER FUNCTION public.set_non_pickup_unit_reservation(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, TEXT, INTEGER) OWNER TO postgres;
ALTER FUNCTION public.save_non_pickup_resale_proposal(UUID, UUID, UUID, TEXT, INTEGER, NUMERIC, JSONB, UUID, TEXT) OWNER TO postgres;
ALTER FUNCTION public.list_non_pickup_units(UUID, UUID, UUID, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.verify_non_pickup_unit(UUID, UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_non_pickup_unit_reservation(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.save_non_pickup_resale_proposal(UUID, UUID, UUID, TEXT, INTEGER, NUMERIC, JSONB, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.list_non_pickup_units(UUID, UUID, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_non_pickup_unit(UUID, UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_non_pickup_unit_reservation(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, TEXT, INTEGER) TO service_role;
GRANT EXECUTE ON FUNCTION public.save_non_pickup_resale_proposal(UUID, UUID, UUID, TEXT, INTEGER, NUMERIC, JSONB, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.list_non_pickup_units(UUID, UUID, UUID, INTEGER) TO service_role;
