-- ============================================================
-- 20270101000000_non_pickup_tracking
--
-- Fase 3 · F3-02 «Seguimiento de no recogidos» (D+20 / D+30). Business rules D-NR-01..04, confirmed 05/12/2026.
--
-- ADDITIVE: five new tables and new functions. No existing table, column, function, trigger, alert or message is altered.
-- OFF BY DEFAULT: no account has a row in non_pickup_case_settings, so every function refuses and RLS returns nothing.
-- It never changes an order, payment, voucher, shipment, tracking state, incident or stock, and creates no notification or message.
--
--   D = Lima calendar date of the FIRST reliable arrival of the current guide (F3-02A evaluator). D+20 review_offer, D+30 abandonment_review.
--   A case is one (account, order, guide). Polls and resyncs never restart it. Only 'resolved' leaves the active list.
--   Olva / other carriers have no reliable arrival date: listed as requires_review, never aged.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.non_pickup_case_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.non_pickup_cases (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  -- Same short hash as order_shipment_arrivals: identifies the guide without storing it.
  guide_hash TEXT NOT NULL,
  guide_masked TEXT NOT NULL,
  arrival_date DATE NOT NULL,
  arrival_basis TEXT NOT NULL,
  management_status TEXT NOT NULL DEFAULT 'in_review',
  assigned_user_id UUID,
  assigned_name TEXT,
  row_version INTEGER NOT NULL DEFAULT 1,
  opened_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  resolved_at TIMESTAMPTZ,
  CONSTRAINT non_pickup_cases_account_id_id UNIQUE (id, account_id),
  CONSTRAINT non_pickup_cases_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT non_pickup_cases_episode UNIQUE (account_id, order_id, guide_hash),
  CONSTRAINT non_pickup_cases_arrival_basis CHECK (arrival_basis IN ('calendar_date', 'zoned_timestamp', 'local_timestamp')),
  CONSTRAINT non_pickup_cases_status CHECK (management_status IN ('in_review', 'offered', 'referred', 'in_return', 'returned', 'resolved')),
  CONSTRAINT non_pickup_cases_version CHECK (row_version >= 1),
  CONSTRAINT non_pickup_cases_resolved_at CHECK ((management_status = 'resolved') = (resolved_at IS NOT NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS non_pickup_cases_one_open_order
  ON public.non_pickup_cases (account_id, order_id) WHERE management_status <> 'resolved';
CREATE INDEX IF NOT EXISTS non_pickup_cases_queue
  ON public.non_pickup_cases (account_id, management_status, arrival_date DESC, id DESC);

-- Evidence that the parcel physically came back. The file lives in the PRIVATE order-docs bucket. Being received is NOT being available for sale.
CREATE TABLE IF NOT EXISTS public.non_pickup_return_receipts (
  id UUID PRIMARY KEY,
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  case_id UUID NOT NULL,
  order_id UUID NOT NULL,
  storage_path TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  mime_type TEXT NOT NULL,
  size_bytes INTEGER NOT NULL,
  parcel_condition TEXT NOT NULL,
  received_by UUID NOT NULL,
  received_by_name TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT non_pickup_return_receipts_case FOREIGN KEY (case_id, account_id)
    REFERENCES public.non_pickup_cases (id, account_id) ON DELETE CASCADE,
  CONSTRAINT non_pickup_return_receipts_path CHECK (
    starts_with(storage_path, 'account-' || account_id::text || '/orders/' || order_id::text || '/return-receipts/' || id::text || '/')),
  CONSTRAINT non_pickup_return_receipts_hash CHECK (sha256 ~ '^[a-f0-9]{64}$'),
  CONSTRAINT non_pickup_return_receipts_mime CHECK (mime_type IN ('application/pdf', 'image/jpeg', 'image/png', 'image/webp')),
  CONSTRAINT non_pickup_return_receipts_size CHECK (size_bytes BETWEEN 1 AND 10485760),
  CONSTRAINT non_pickup_return_receipts_condition CHECK (parcel_condition IN ('intact', 'damaged', 'incomplete'))
);
CREATE INDEX IF NOT EXISTS non_pickup_return_receipts_case_idx ON public.non_pickup_return_receipts (account_id, case_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.non_pickup_case_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  case_id UUID NOT NULL,
  order_id UUID NOT NULL,
  version INTEGER NOT NULL,
  action TEXT NOT NULL,
  from_status TEXT,
  to_status TEXT NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  actor_area TEXT NOT NULL,
  assigned_name TEXT,
  reason TEXT NOT NULL,
  physical_receipt_id UUID REFERENCES public.non_pickup_return_receipts(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT non_pickup_case_events_case FOREIGN KEY (case_id, account_id)
    REFERENCES public.non_pickup_cases (id, account_id) ON DELETE CASCADE,
  CONSTRAINT non_pickup_case_events_version UNIQUE (case_id, version),
  CONSTRAINT non_pickup_case_events_version_positive CHECK (version >= 1),
  CONSTRAINT non_pickup_case_events_action CHECK (action IN ('opened', 'mark_offered', 'refer', 'start_return', 'confirm_return', 'resolve', 'reopen')),
  CONSTRAINT non_pickup_case_events_roles CHECK (actor_area IN ('logistics', 'supervisor')),
  CONSTRAINT non_pickup_case_events_reason CHECK (char_length(btrim(reason)) BETWEEN 1 AND 500),
  CONSTRAINT non_pickup_case_events_receipt CHECK ((action = 'confirm_return') = (physical_receipt_id IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS non_pickup_case_events_history ON public.non_pickup_case_events (account_id, case_id, version DESC);

CREATE TABLE IF NOT EXISTS public.non_pickup_case_requests (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  request_key TEXT NOT NULL,
  case_id UUID NOT NULL,
  action TEXT NOT NULL,
  actor_user_id UUID NOT NULL,
  expected_version INTEGER NOT NULL,
  payload_hash TEXT NOT NULL,
  result_version INTEGER NOT NULL,
  receipt_id UUID,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, request_key),
  CONSTRAINT non_pickup_case_requests_case FOREIGN KEY (case_id, account_id)
    REFERENCES public.non_pickup_cases (id, account_id) ON DELETE CASCADE,
  CONSTRAINT non_pickup_case_requests_request_key CHECK (char_length(request_key) BETWEEN 8 AND 100),
  CONSTRAINT non_pickup_case_requests_versions CHECK (expected_version >= 1 AND result_version >= expected_version),
  CONSTRAINT non_pickup_case_requests_hash CHECK (payload_hash ~ '^[a-f0-9]{64}$')
);

-- History is append-only (same guard as the other order history tables).
DROP TRIGGER IF EXISTS non_pickup_case_events_guard ON public.non_pickup_case_events;
CREATE TRIGGER non_pickup_case_events_guard BEFORE UPDATE OR DELETE ON public.non_pickup_case_events
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_append_only_guard();
DROP TRIGGER IF EXISTS non_pickup_return_receipts_guard ON public.non_pickup_return_receipts;
CREATE TRIGGER non_pickup_return_receipts_guard BEFORE UPDATE OR DELETE ON public.non_pickup_return_receipts
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_append_only_guard();

ALTER TABLE public.non_pickup_case_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_return_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_case_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_case_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.non_pickup_case_settings, public.non_pickup_cases, public.non_pickup_return_receipts,
  public.non_pickup_case_events, public.non_pickup_case_requests FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE ON public.non_pickup_case_settings TO service_role;
GRANT SELECT ON public.non_pickup_cases, public.non_pickup_return_receipts, public.non_pickup_case_events TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.non_pickup_read_access(p_account UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT public.order_logistics_access(p_account)
     AND COALESCE((SELECT s.enabled FROM public.non_pickup_case_settings s WHERE s.account_id = p_account), FALSE)
$$;
ALTER FUNCTION public.non_pickup_read_access(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_read_access(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.non_pickup_read_access(UUID) TO authenticated, service_role;

DROP POLICY IF EXISTS non_pickup_cases_select ON public.non_pickup_cases;
CREATE POLICY non_pickup_cases_select ON public.non_pickup_cases
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));
DROP POLICY IF EXISTS non_pickup_case_events_select ON public.non_pickup_case_events;
CREATE POLICY non_pickup_case_events_select ON public.non_pickup_case_events
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));
DROP POLICY IF EXISTS non_pickup_return_receipts_select ON public.non_pickup_return_receipts;
CREATE POLICY non_pickup_return_receipts_select ON public.non_pickup_return_receipts
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));

-- Actor of every operation: logistics / supervisor member (agent or above) of an account with the logistics flag AND this switch ON.
CREATE OR REPLACE FUNCTION public.non_pickup_actor(p_account UUID, p_actor UUID, OUT actor_name TEXT, OUT actor_area TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  actor_name := public.order_logistics_actor(p_account, p_actor);
  SELECT p.operational_role::text INTO actor_area FROM public.profiles p WHERE p.account_id = p_account AND p.user_id = p_actor;
  IF NOT COALESCE((SELECT s.enabled FROM public.non_pickup_case_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
END;
$$;
ALTER FUNCTION public.non_pickup_actor(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_actor(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- Shared list. Every existing case is listed from the CASE itself, so a later change of guide, status or tracking can never make an open case
-- disappear: it stays until someone marks it resolved. Shipments without a case are added as candidates.
-- Keyset on row_id (case id, or order id for a candidate). Returns p_limit + 1 rows to signal another page.
-- ---------------------------------------------------------------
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
           'shalom'::text AS carrier, c.guide_masked, c.arrival_date, (v_today - c.arrival_date) AS days_since_arrival,
           CASE WHEN v_today - c.arrival_date >= 30 THEN 'abandonment_review'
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
ALTER FUNCTION public.list_non_pickup_tracking(UUID, UUID, TEXT, TEXT, UUID, TEXT, TEXT, DATE, DATE, UUID, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_non_pickup_tracking(UUID, UUID, TEXT, TEXT, UUID, TEXT, TEXT, DATE, DATE, UUID, INTEGER, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_non_pickup_tracking(UUID, UUID, TEXT, TEXT, UUID, TEXT, TEXT, DATE, DATE, UUID, INTEGER, TIMESTAMPTZ)
  TO service_role;

-- ---------------------------------------------------------------
-- Open a case: only with a reliable arrival of the current guide at least 20 Lima days old.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.open_non_pickup_case(p_account UUID, p_actor UUID, p_order UUID, p_reason TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_actor RECORD;
  v_eval RECORD;
  v_existing public.non_pickup_cases%ROWTYPE;
  v_case UUID;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_today DATE := (now() AT TIME ZONE 'America/Lima')::date;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_order IS NULL OR v_reason IS NULL OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_actor FROM public.non_pickup_actor(p_account, p_actor);
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_open:' || p_account::text || ':' || p_order::text, 0));

  SELECT e.guide_hash, e.guide_masked, e.arrival_date, e.date_basis, e.outcome INTO v_eval
    FROM public.shalom_no_pickup_evaluate(p_account, 16, now()) e WHERE e.order_id = p_order LIMIT 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_eligible'); END IF;

  -- The same guide is the same episode, including an already resolved one.
  SELECT * INTO v_existing FROM public.non_pickup_cases
   WHERE account_id = p_account AND order_id = p_order AND guide_hash = v_eval.guide_hash;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'case_id', v_existing.id, 'row_version', v_existing.row_version);
  END IF;
  IF v_eval.outcome <> 'eligible' OR v_eval.date_basis NOT IN ('calendar_date', 'zoned_timestamp', 'local_timestamp')
     OR v_eval.arrival_date IS NULL OR v_today - v_eval.arrival_date < 20 THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_eligible');
  END IF;
  IF EXISTS (SELECT 1 FROM public.non_pickup_cases
              WHERE account_id = p_account AND order_id = p_order AND management_status <> 'resolved') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'older_open_episode');
  END IF;

  INSERT INTO public.non_pickup_cases (account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis)
  VALUES (p_account, p_order, v_eval.guide_hash, v_eval.guide_masked, v_eval.arrival_date, v_eval.date_basis)
  RETURNING id INTO v_case;
  INSERT INTO public.non_pickup_case_events
    (account_id, case_id, order_id, version, action, from_status, to_status, actor_user_id, actor_name, actor_area, reason)
  VALUES (p_account, v_case, p_order, 1, 'opened', NULL, 'in_review', p_actor, v_actor.actor_name, v_actor.actor_area, v_reason);
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'case_id', v_case, 'row_version', 1);
END;
$$;
ALTER FUNCTION public.open_non_pickup_case(UUID, UUID, UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.open_non_pickup_case(UUID, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.open_non_pickup_case(UUID, UUID, UUID, TEXT) TO service_role;

-- Who a case may be referred to. 20270103000000 widens it to the limited collections permission.
CREATE OR REPLACE FUNCTION public.non_pickup_member_area(p_account UUID, p_user UUID)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT p.operational_role::text FROM public.profiles p
   WHERE p.account_id = p_account AND p.user_id = p_user
     AND p.operational_role IN ('logistics', 'supervisor') AND p.account_role IN ('owner', 'admin', 'agent')
$$;
ALTER FUNCTION public.non_pickup_member_area(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_member_area(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- Management actions (all but confirm_return, which needs a file). Version fenced and idempotent by request key.
--   resolve of a return still in transit is a Supervisor exception; reopen is Supervisor only.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.apply_non_pickup_case_action(
  p_account UUID, p_actor UUID, p_case UUID, p_request_key TEXT, p_expected_version INTEGER, p_action TEXT, p_reason TEXT,
  p_assignee UUID DEFAULT NULL
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_actor RECORD;
  v_case public.non_pickup_cases%ROWTYPE;
  v_request public.non_pickup_case_requests%ROWTYPE;
  v_hash TEXT;
  v_to TEXT;
  v_assignee_name TEXT;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_next INTEGER;
  v_allowed BOOLEAN;
  v_order UUID;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_case IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[a-zA-Z0-9_-]{8,100}$'
     OR p_expected_version IS NULL OR p_expected_version < 1 OR v_reason IS NULL OR char_length(v_reason) > 500
     OR p_action IS NULL OR p_action NOT IN ('mark_offered', 'refer', 'start_return', 'resolve', 'reopen')
     OR ((p_action = 'refer') <> (p_assignee IS NOT NULL)) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_actor FROM public.non_pickup_actor(p_account, p_actor);

  v_hash := encode(sha256(convert_to(
    jsonb_build_array(p_account, p_actor, p_case, p_expected_version, p_action, v_reason, p_assignee)::text, 'UTF8')), 'hex');
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_request:' || p_account::text || ':' || p_request_key, 0));
  SELECT * INTO v_request FROM public.non_pickup_case_requests WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_request.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'replayed', TRUE, 'case_id', v_request.case_id, 'row_version', v_request.result_version);
  END IF;

  -- Same lock as the opener, taken before the row lock: a reopen and a new episode can not both leave an open case.
  SELECT c.order_id INTO v_order FROM public.non_pickup_cases c WHERE c.account_id = p_account AND c.id = p_case;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_open:' || p_account::text || ':' || v_order::text, 0));
  SELECT * INTO v_case FROM public.non_pickup_cases WHERE account_id = p_account AND id = p_case FOR UPDATE;
  IF p_expected_version <> v_case.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', v_case.row_version);
  END IF;

  IF p_action = 'reopen' AND v_actor.actor_area <> 'supervisor' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'supervisor_required', 'row_version', v_case.row_version);
  END IF;
  v_allowed := CASE p_action
    WHEN 'mark_offered' THEN v_case.management_status IN ('in_review', 'referred')
    WHEN 'refer' THEN v_case.management_status IN ('in_review', 'offered', 'referred')
    WHEN 'start_return' THEN v_case.management_status IN ('in_review', 'offered', 'referred')
    WHEN 'resolve' THEN v_case.management_status IN ('in_review', 'offered', 'referred', 'returned')
                        OR (v_case.management_status = 'in_return' AND v_actor.actor_area = 'supervisor')
    WHEN 'reopen' THEN v_case.management_status = 'resolved'
  END;
  IF NOT v_allowed THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_transition', 'row_version', v_case.row_version);
  END IF;
  IF p_action = 'reopen' AND EXISTS (SELECT 1 FROM public.non_pickup_cases
       WHERE account_id = p_account AND order_id = v_order AND id <> p_case AND management_status <> 'resolved') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'newer_open_episode', 'row_version', v_case.row_version);
  END IF;
  IF p_action = 'refer' THEN
    SELECT COALESCE(NULLIF(btrim(p.full_name), ''), left(p.user_id::text, 8)) INTO v_assignee_name FROM public.profiles p
     WHERE p.account_id = p_account AND p.user_id = p_assignee AND public.non_pickup_member_area(p_account, p.user_id) IS NOT NULL;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_assignee', 'row_version', v_case.row_version);
    END IF;
    IF v_case.management_status = 'referred' AND v_case.assigned_user_id = p_assignee THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_transition', 'row_version', v_case.row_version);
    END IF;
  END IF;

  v_to := CASE p_action WHEN 'mark_offered' THEN 'offered' WHEN 'refer' THEN 'referred' WHEN 'start_return' THEN 'in_return'
                        WHEN 'resolve' THEN 'resolved' ELSE 'in_review' END;
  v_next := v_case.row_version + 1;
  UPDATE public.non_pickup_cases SET
    management_status = v_to, row_version = v_next, updated_at = clock_timestamp(),
    assigned_user_id = CASE WHEN p_action = 'refer' THEN p_assignee ELSE assigned_user_id END,
    assigned_name = CASE WHEN p_action = 'refer' THEN v_assignee_name ELSE assigned_name END,
    resolved_at = CASE WHEN v_to = 'resolved' THEN clock_timestamp() END
   WHERE id = p_case AND account_id = p_account;
  INSERT INTO public.non_pickup_case_events
    (account_id, case_id, order_id, version, action, from_status, to_status, actor_user_id, actor_name, actor_area, assigned_name, reason)
  VALUES (p_account, p_case, v_order, v_next, p_action, v_case.management_status, v_to, p_actor, v_actor.actor_name, v_actor.actor_area,
          v_assignee_name, v_reason);
  INSERT INTO public.non_pickup_case_requests
    (account_id, request_key, case_id, action, actor_user_id, expected_version, payload_hash, result_version)
  VALUES (p_account, p_request_key, p_case, p_action, p_actor, p_expected_version, v_hash, v_next);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'replayed', FALSE, 'case_id', p_case, 'status', v_to, 'row_version', v_next);
END;
$$;
ALTER FUNCTION public.apply_non_pickup_case_action(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.apply_non_pickup_case_action(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_non_pickup_case_action(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, UUID) TO service_role;

-- ---------------------------------------------------------------
-- Physical return: Logistics only, with the evidence file already stored by the server. Receipt, state change and event in one transaction.
-- The idempotency fingerprint uses the FILE hash, not the receipt id (a retry uploads again under a new id).
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.confirm_non_pickup_return(
  p_account UUID, p_actor UUID, p_case UUID, p_request_key TEXT, p_expected_version INTEGER, p_reason TEXT,
  p_receipt UUID, p_storage_path TEXT, p_sha256 TEXT, p_mime TEXT, p_size INTEGER, p_condition TEXT
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_actor RECORD;
  v_case public.non_pickup_cases%ROWTYPE;
  v_request public.non_pickup_case_requests%ROWTYPE;
  v_hash TEXT;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_next INTEGER;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_case IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[a-zA-Z0-9_-]{8,100}$'
     OR p_expected_version IS NULL OR p_expected_version < 1 OR v_reason IS NULL OR char_length(v_reason) > 500
     OR p_receipt IS NULL OR p_storage_path IS NULL OR p_sha256 IS NULL OR p_mime IS NULL OR p_size IS NULL
     OR p_condition IS NULL OR p_condition NOT IN ('intact', 'damaged', 'incomplete') THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_actor FROM public.non_pickup_actor(p_account, p_actor);
  IF v_actor.actor_area <> 'logistics' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'logistics_verifier_required');
  END IF;

  v_hash := encode(sha256(convert_to(
    jsonb_build_array(p_account, p_actor, p_case, p_expected_version, 'confirm_return', v_reason, p_sha256, p_condition)::text, 'UTF8')), 'hex');
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_request:' || p_account::text || ':' || p_request_key, 0));
  SELECT * INTO v_request FROM public.non_pickup_case_requests WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_request.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'replayed', TRUE, 'case_id', v_request.case_id,
                              'row_version', v_request.result_version, 'receipt_id', v_request.receipt_id);
  END IF;

  SELECT * INTO v_case FROM public.non_pickup_cases WHERE account_id = p_account AND id = p_case FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF p_expected_version <> v_case.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', v_case.row_version);
  END IF;
  IF v_case.management_status <> 'in_return' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_transition', 'row_version', v_case.row_version);
  END IF;

  v_next := v_case.row_version + 1;
  INSERT INTO public.non_pickup_return_receipts
    (id, account_id, case_id, order_id, storage_path, sha256, mime_type, size_bytes, parcel_condition, received_by, received_by_name)
  VALUES (p_receipt, p_account, p_case, v_case.order_id, p_storage_path, p_sha256, p_mime, p_size, p_condition, p_actor, v_actor.actor_name);
  UPDATE public.non_pickup_cases SET management_status = 'returned', row_version = v_next, updated_at = clock_timestamp()
   WHERE id = p_case AND account_id = p_account;
  INSERT INTO public.non_pickup_case_events
    (account_id, case_id, order_id, version, action, from_status, to_status, actor_user_id, actor_name, actor_area, reason, physical_receipt_id)
  VALUES (p_account, p_case, v_case.order_id, v_next, 'confirm_return', 'in_return', 'returned', p_actor, v_actor.actor_name,
          v_actor.actor_area, v_reason, p_receipt);
  INSERT INTO public.non_pickup_case_requests
    (account_id, request_key, case_id, action, actor_user_id, expected_version, payload_hash, result_version, receipt_id)
  VALUES (p_account, p_request_key, p_case, 'confirm_return', p_actor, p_expected_version, v_hash, v_next, p_receipt);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'replayed', FALSE, 'case_id', p_case, 'status', 'returned',
                            'row_version', v_next, 'receipt_id', p_receipt);
END;
$$;
ALTER FUNCTION public.confirm_non_pickup_return(UUID, UUID, UUID, TEXT, INTEGER, TEXT, UUID, TEXT, TEXT, TEXT, INTEGER, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.confirm_non_pickup_return(UUID, UUID, UUID, TEXT, INTEGER, TEXT, UUID, TEXT, TEXT, TEXT, INTEGER, TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_non_pickup_return(UUID, UUID, UUID, TEXT, INTEGER, TEXT, UUID, TEXT, TEXT, TEXT, INTEGER, TEXT)
  TO service_role;
