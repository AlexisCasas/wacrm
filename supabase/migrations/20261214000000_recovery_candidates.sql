-- ============================================================
-- 20261214000000_recovery_candidates
--
-- Fase 3 · F3-04A: IDENTIFY orders that may deserve an internal REVIEW as "potentially recoverable or resellable". Nothing else.
--
-- A candidate is NOT: a resellable product, an authorisation to recover, resell, refund or cancel, or a reservation. There is no inventory or stock
-- control in the system, no physical check of the goods at the destination, and no approved business rule for money (D03), recovery/resale (D04),
-- who authorises (D05) or freight/storage (D13). So this file only RECORDS why an order was flagged and what blocks any later operation.
-- It never changes an order, payment, shipment, incident, alert, notification or message, and it creates none of them.
--
-- Depends on 20261208000000 (incidents), 20261211000000 (F3-02A arrivals and eligibility) and 20261213000000 (F3-03A requests). Additive: two new
-- tables and four new functions. No existing object is altered.
--
-- OFF BY DEFAULT: needs recovery_candidate_settings.identification_enabled AND the incidents switch (the actor check). service_role only; no route,
-- UI, cron or automatic caller. Nobody gets new access: the rows are readable by the same people who read incidents (logistics / supervisor).
--
-- Two reasons, both for REVIEW:
--   no_pickup           the shipment is at the Shalom destination and F3-02A's day criterion says "eligible" (arrival reliable, guide not ambiguously
--                       changed, tracking active, Shalom answered on or after D+16). Reuses shalom_no_pickup_evaluate(account, 16); D+16 is a TECHNICAL
--                       review threshold, not a commercial authorisation.
--   cancellation_review an OPEN F3-03A late-cancellation request. location = in_transit while the guide has not reached the destination: it is a
--                       cancellation review and the goods are NOT available at the destination. location = at_destination only when Shalom says so
--                       AND the arrival is reliable (same exclusions as above).
--
-- Never a candidate: cancelled, delivered, picked up (also by hand) or finalised orders; stopped tracking; no shipment; a carrier that is not Shalom;
-- an ambiguous or missing arrival date; a guide changed ambiguously after arriving.
--
-- BLOCKERS are stored with every candidate, as a snapshot: business_rules_pending (always: D03/D04/D05/D13), unreconciled_payment (a payment still
-- 'recorded'), cancellation_unapproved (an open request: nobody approves it yet, F3-03B), refund_possible (confirmed money AND an open request). "Refund
-- pending" itself cannot be modelled: the only refund marker, order_cancellations.refund_required, exists after a cancellation, and those orders are
-- excluded. The snapshot is never an authorisation: any later operation must read recovery_candidate_blockers() again.
--
-- States: identified -> dismissed (a reviewer says "not relevant"; says nothing about the order) or superseded (the basis stopped holding: new guide,
-- new destination episode, left destination, request closed, order cancelled/closed...). Both are terminal. Nothing else in a row ever changes.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.recovery_candidate_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  identification_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID
);

CREATE TABLE IF NOT EXISTS public.recovery_candidates (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  -- identity of the basis: shipment, guide version and destination episode at the moment of identification
  shipment_id UUID NOT NULL,
  identifier_version INTEGER NOT NULL,
  destination_episode INTEGER NOT NULL,
  guide_hash TEXT NOT NULL,
  guide_masked TEXT NOT NULL,
  reason TEXT NOT NULL,
  location TEXT NOT NULL,
  late_cancellation_request_id UUID,
  rules_version INTEGER NOT NULL,
  -- categories, dates and yes/no only: no amounts, names, phones, DNI or full guide numbers
  evidence JSONB NOT NULL,
  blockers TEXT[] NOT NULL,
  status TEXT NOT NULL DEFAULT 'identified',
  identified_by UUID NOT NULL,
  identified_by_name TEXT NOT NULL,
  identified_by_role TEXT NOT NULL,
  identified_at TIMESTAMPTZ NOT NULL,
  closed_at TIMESTAMPTZ,
  closed_by UUID,
  closed_reason TEXT,
  CONSTRAINT recovery_candidates_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT recovery_candidates_reason CHECK (reason IN ('no_pickup', 'cancellation_review')),
  CONSTRAINT recovery_candidates_location CHECK (location IN ('at_destination', 'in_transit')),
  -- a not-picked-up shipment is at the destination by definition; a cancellation review always names its request
  CONSTRAINT recovery_candidates_shape CHECK (
    (reason = 'no_pickup' AND location = 'at_destination' AND late_cancellation_request_id IS NULL)
    OR (reason = 'cancellation_review' AND late_cancellation_request_id IS NOT NULL)),
  CONSTRAINT recovery_candidates_rules CHECK (rules_version >= 1),
  CONSTRAINT recovery_candidates_evidence CHECK (jsonb_typeof(evidence) = 'object'),
  CONSTRAINT recovery_candidates_blockers CHECK (
    'business_rules_pending' = ANY (blockers)
    AND blockers <@ ARRAY['business_rules_pending', 'unreconciled_payment', 'cancellation_unapproved', 'refund_possible']::text[]),
  CONSTRAINT recovery_candidates_status CHECK (status IN ('identified', 'dismissed', 'superseded')),
  CONSTRAINT recovery_candidates_closed_shape CHECK (
    (status = 'identified') = (closed_at IS NULL AND closed_by IS NULL AND closed_reason IS NULL)),
  CONSTRAINT recovery_candidates_closed_reason CHECK (
    status = 'identified'
    OR (status = 'dismissed' AND char_length(btrim(closed_reason)) BETWEEN 1 AND 300)
    OR (status = 'superseded' AND closed_reason IN ('cancelled', 'closed', 'picked_up', 'tracking_stopped', 'guide_changed', 'left_destination',
                                                    'new_episode', 'location_changed', 'request_closed', 'basis_changed')))
);
CREATE INDEX IF NOT EXISTS recovery_candidates_order_idx ON public.recovery_candidates (account_id, order_id, status);
-- ONE live row per basis. A dismissed row keeps blocking its own basis (the reviewer's answer stands); a superseded one does not, so a basis that
-- comes back later (new episode, tracking resumed) is identified again.
CREATE UNIQUE INDEX IF NOT EXISTS recovery_candidates_basis_once ON public.recovery_candidates (
  account_id, order_id, reason, identifier_version, destination_episode, location,
  (COALESCE(late_cancellation_request_id, '00000000-0000-0000-0000-000000000000'::uuid)))
  WHERE status IN ('identified', 'dismissed');

ALTER TABLE public.recovery_candidate_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.recovery_candidates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.recovery_candidate_settings, public.recovery_candidates FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.recovery_candidate_settings, public.recovery_candidates TO authenticated, service_role;
GRANT INSERT, UPDATE ON public.recovery_candidate_settings TO service_role;
DROP POLICY IF EXISTS recovery_candidate_settings_select ON public.recovery_candidate_settings;
CREATE POLICY recovery_candidate_settings_select ON public.recovery_candidate_settings FOR SELECT USING (public.order_logistics_access(account_id));
DROP POLICY IF EXISTS recovery_candidates_select ON public.recovery_candidates;
CREATE POLICY recovery_candidates_select ON public.recovery_candidates FOR SELECT USING (public.logistics_incidents_access(account_id));

-- A row is evidence: it is never rewritten. The ONLY change allowed is the one-way close of an identified row (status + closed_*).
CREATE OR REPLACE FUNCTION public.recovery_candidates_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.status <> 'identified' OR NEW.status NOT IN ('dismissed', 'superseded')
       OR (to_jsonb(NEW) - ARRAY['status', 'closed_at', 'closed_by', 'closed_reason'])
          IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'closed_at', 'closed_by', 'closed_reason']) THEN
      RAISE EXCEPTION '% rows only change by closing an identified row', TG_TABLE_NAME USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF public.order_logistics_history_protected(OLD.account_id, OLD.order_id) THEN
    RAISE EXCEPTION '% rows cannot be deleted', TG_TABLE_NAME USING ERRCODE = '42501';
  END IF;
  RETURN OLD;
END; $$;
ALTER FUNCTION public.recovery_candidates_guard() OWNER TO postgres;
DROP TRIGGER IF EXISTS recovery_candidates_guard ON public.recovery_candidates;
CREATE TRIGGER recovery_candidates_guard BEFORE UPDATE OR DELETE ON public.recovery_candidates
  FOR EACH ROW EXECUTE FUNCTION public.recovery_candidates_guard();

-- ---------------------------------------------------------------
-- What blocks any later operation on the order RIGHT NOW (read-only). Later increments must call this again; the stored snapshot is history.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.recovery_candidate_blockers(p_account UUID, p_order UUID)
RETURNS TEXT[]
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT array_remove(ARRAY[
    'business_rules_pending',
    CASE WHEN EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'recorded')
         THEN 'unreconciled_payment' END,
    CASE WHEN o.is_open AND EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'confirmed')
         THEN 'refund_possible' END,
    CASE WHEN o.is_open THEN 'cancellation_unapproved' END
  ]::text[], NULL)
  FROM (SELECT EXISTS (
          SELECT 1 FROM public.late_cancellation_requests x
            JOIN public.logistics_incidents i ON i.id = x.incident_id AND i.account_id = x.account_id AND i.status <> 'resolved'
           WHERE x.account_id = p_account AND x.order_id = p_order) AS is_open) o
$$;
ALTER FUNCTION public.recovery_candidate_blockers(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.recovery_candidate_blockers(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recovery_candidate_blockers(UUID, UUID) TO service_role;

-- Internal: records one basis, or answers the live row that already has it. The caller holds the locks. Nobody can call it directly.
CREATE OR REPLACE FUNCTION public.recovery_candidates_add(
  p_account UUID, p_actor UUID, p_actor_name TEXT, p_actor_role TEXT, p_order UUID, p_shipment public.order_shipments, p_reason TEXT, p_location TEXT,
  p_request UUID, p_evidence JSONB, p_blockers TEXT[], p_now TIMESTAMPTZ
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c public.recovery_candidates%ROWTYPE;
  v_id UUID;
  v_zero CONSTANT UUID := '00000000-0000-0000-0000-000000000000';
BEGIN
  SELECT * INTO c FROM public.recovery_candidates x
   WHERE x.account_id = p_account AND x.order_id = p_order AND x.reason = p_reason AND x.identifier_version = p_shipment.identifier_version
     AND x.destination_episode = p_shipment.destination_episode AND x.location = p_location
     AND COALESCE(x.late_cancellation_request_id, v_zero) = COALESCE(p_request, v_zero) AND x.status IN ('identified', 'dismissed');
  IF FOUND THEN
    RETURN jsonb_build_object('id', c.id, 'reason', c.reason, 'location', c.location, 'created', FALSE, 'status', c.status, 'blockers', to_jsonb(c.blockers));
  END IF;
  INSERT INTO public.recovery_candidates
    (account_id, order_id, shipment_id, identifier_version, destination_episode, guide_hash, guide_masked, reason, location, late_cancellation_request_id,
     rules_version, evidence, blockers, identified_by, identified_by_name, identified_by_role, identified_at)
  VALUES
    (p_account, p_order, p_shipment.id, p_shipment.identifier_version, p_shipment.destination_episode,
     left(md5(p_shipment.tracking_number || '|' || p_shipment.tracking_code), 12), public.order_shipments_mask(p_shipment.tracking_number),
     p_reason, p_location, p_request, 1, p_evidence, p_blockers, p_actor, p_actor_name, p_actor_role, p_now)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('id', v_id, 'reason', p_reason, 'location', p_location, 'created', TRUE, 'status', 'identified', 'blockers', to_jsonb(p_blockers));
END; $$;
ALTER FUNCTION public.recovery_candidates_add(UUID, UUID, TEXT, TEXT, UUID, public.order_shipments, TEXT, TEXT, UUID, JSONB, TEXT[], TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.recovery_candidates_add(UUID, UUID, TEXT, TEXT, UUID, public.order_shipments, TEXT, TEXT, UUID, JSONB, TEXT[], TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- One order, one explicit call. p_account and p_actor come from the session in the backend. Allowed: logistics / supervisor (the incidents actor
-- check, which also needs the incidents switch). Refusals return {"ok": false, "reason": ...} and change nothing.
-- It (1) closes as superseded the live candidates of the order whose basis no longer holds, then (2) records the bases that hold now. Re-running it
-- with nothing changed changes nothing. p_now makes the day criterion testable.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.identify_recovery_candidates(p_account UUID, p_actor UUID, p_order UUID, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  s public.order_shipments%ROWTYPE;
  e RECORD;
  q RECORD;
  c public.recovery_candidates%ROWTYPE;
  v_has_shipment BOOLEAN;
  v_hard TEXT;
  v_a_ok BOOLEAN := FALSE;
  v_b_ok BOOLEAN := FALSE;
  v_has_request BOOLEAN;
  v_location TEXT;
  v_keep BOOLEAN;
  v_code TEXT;
  v_blockers TEXT[];
  v_common JSONB;
  v_out JSONB := '[]'::jsonb;
  v_excluded JSONB := '{}'::jsonb;
  v_superseded INTEGER := 0;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT x.identification_enabled FROM public.recovery_candidate_settings x WHERE x.account_id = p_account), FALSE) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF p_order IS NULL OR p_now IS NULL THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;

  PERFORM public.order_logistics_require_order(p_account, p_order);
  -- one identification at a time per order; then the tracking lock and the order row (conflicts with cancellation and edits), and only then read
  PERFORM pg_advisory_xact_lock(hashtextextended('recovery_candidates_order:' || p_order::text, 0));
  PERFORM public.order_shipments_lock(p_order);
  PERFORM 1 FROM public.order_confirmations o WHERE o.id = p_order AND o.account_id = p_account FOR SHARE;

  SELECT * INTO s FROM public.order_shipments x WHERE x.account_id = p_account AND x.order_id = p_order;
  v_has_shipment := FOUND;
  v_hard := CASE
    WHEN EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = p_account AND x.order_id = p_order) THEN 'cancelled'
    WHEN NOT v_has_shipment THEN 'no_shipment'
    WHEN s.carrier IS DISTINCT FROM 'shalom' THEN 'not_shalom'
    WHEN s.logistic_status = 'delivered' OR s.tracking_state = 'delivered'
         OR EXISTS (SELECT 1 FROM public.order_manual_deliveries x WHERE x.account_id = p_account AND x.order_id = p_order) THEN 'picked_up'
    WHEN EXISTS (SELECT 1 FROM public.order_finalizations x WHERE x.account_id = p_account AND x.order_id = p_order AND x.cleared_at IS NULL) THEN 'closed'
    WHEN s.tracking_state = 'stopped' THEN 'tracking_stopped'
  END;

  -- F3-02A's own answer for this shipment (read-only). Absent when there is no shipment.
  SELECT * INTO e FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) x WHERE x.order_id = p_order;

  -- A. not picked up
  IF v_hard IS NULL AND e.outcome = 'eligible' THEN v_a_ok := TRUE; END IF;
  v_excluded := v_excluded || jsonb_build_object('no_pickup', CASE WHEN v_a_ok THEN NULL ELSE COALESCE(v_hard, e.outcome, 'no_evaluation') END);

  -- B. an open late-cancellation request (its incident is not resolved)
  SELECT x.id, x.situation, x.created_at INTO q
    FROM public.late_cancellation_requests x
    JOIN public.logistics_incidents i ON i.id = x.incident_id AND i.account_id = x.account_id AND i.status <> 'resolved'
   WHERE x.account_id = p_account AND x.order_id = p_order
   ORDER BY x.created_at DESC, x.id DESC LIMIT 1;
  v_has_request := FOUND;
  v_location := CASE WHEN v_has_shipment AND s.logistic_status = 'at_destination' THEN 'at_destination' ELSE 'in_transit' END;
  IF v_hard IS NULL AND v_has_request
     AND (v_location = 'in_transit' OR e.outcome IN ('eligible', 'not_due', 'awaiting_confirmation')) THEN
    v_b_ok := TRUE;
  END IF;
  v_excluded := v_excluded || jsonb_build_object('cancellation_review', CASE
    WHEN v_b_ok THEN NULL WHEN v_hard IS NOT NULL THEN v_hard WHEN NOT v_has_request THEN 'no_open_request' ELSE COALESCE(e.outcome, 'no_evaluation') END);

  -- (1) close what no longer holds
  FOR c IN SELECT * FROM public.recovery_candidates x WHERE x.account_id = p_account AND x.order_id = p_order AND x.status = 'identified'
           ORDER BY x.identified_at, x.id FOR UPDATE LOOP
    v_keep := COALESCE(CASE c.reason
      WHEN 'no_pickup' THEN v_a_ok AND c.identifier_version = s.identifier_version AND c.destination_episode = s.destination_episode
      ELSE v_b_ok AND c.late_cancellation_request_id = q.id AND c.identifier_version = s.identifier_version
           AND c.destination_episode = s.destination_episode AND c.location = v_location
    END, FALSE);
    CONTINUE WHEN v_keep;
    v_code := CASE
      WHEN v_hard IN ('cancelled', 'picked_up', 'closed', 'tracking_stopped') THEN v_hard
      WHEN v_hard IS NOT NULL THEN 'basis_changed'
      WHEN c.identifier_version <> s.identifier_version THEN 'guide_changed'
      WHEN c.reason = 'cancellation_review' AND NOT v_has_request THEN 'request_closed'
      WHEN c.location = 'at_destination' AND s.logistic_status IS DISTINCT FROM 'at_destination' THEN 'left_destination'
      WHEN c.reason = 'cancellation_review' AND c.location <> v_location THEN 'location_changed'
      WHEN c.destination_episode <> s.destination_episode THEN 'new_episode'
      ELSE 'basis_changed'
    END;
    UPDATE public.recovery_candidates SET status = 'superseded', closed_at = p_now, closed_by = p_actor, closed_reason = v_code WHERE id = c.id;
    v_superseded := v_superseded + 1;
  END LOOP;

  -- (2) record what holds now
  IF v_a_ok OR v_b_ok THEN
    v_blockers := public.recovery_candidate_blockers(p_account, p_order);
    v_common := jsonb_build_object(
      'tracking_state', s.tracking_state, 'pickup_state', s.pickup_state, 'shipment_status', COALESCE(s.logistic_status, 'registered'),
      'financial_status', (SELECT f.financial_status FROM public.order_financials f WHERE f.account_id = p_account AND f.order_id = p_order),
      'has_confirmed_payment', EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'confirmed'),
      'has_unconfirmed_payment', EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'recorded'));
    IF v_a_ok THEN
      v_out := v_out || jsonb_build_array(public.recovery_candidates_add(p_account, p_actor, a.actor_name, a.actor_role, p_order, s, 'no_pickup', 'at_destination', NULL,
        v_common || jsonb_build_object('arrival_id', e.arrival_id, 'arrival_date', e.arrival_date, 'date_basis', e.date_basis, 'entered_source', e.entered_source,
          'due_date', e.due_date, 'days_since_arrival', (p_now AT TIME ZONE 'America/Lima')::date - e.arrival_date),
        v_blockers, p_now));
    END IF;
    IF v_b_ok THEN
      v_out := v_out || jsonb_build_array(public.recovery_candidates_add(p_account, p_actor, a.actor_name, a.actor_role, p_order, s, 'cancellation_review', v_location, q.id,
        v_common || jsonb_build_object('request_id', q.id, 'request_situation', q.situation, 'request_created_at', q.created_at),
        v_blockers, p_now));
    END IF;
  END IF;

  RETURN jsonb_build_object('ok', TRUE, 'candidates', v_out, 'superseded', v_superseded, 'excluded', v_excluded);
END; $$;
ALTER FUNCTION public.identify_recovery_candidates(UUID, UUID, UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.identify_recovery_candidates(UUID, UUID, UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.identify_recovery_candidates(UUID, UUID, UUID, TIMESTAMPTZ) TO service_role;

-- ---------------------------------------------------------------
-- A reviewer sets a candidate aside ("not relevant"). It says nothing about the order and changes nothing else; the same basis is not identified again.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.dismiss_recovery_candidate(p_account UUID, p_actor UUID, p_candidate UUID, p_reason TEXT, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  c public.recovery_candidates%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT x.identification_enabled FROM public.recovery_candidate_settings x WHERE x.account_id = p_account), FALSE) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF p_candidate IS NULL OR v_reason IS NULL OR char_length(v_reason) > 300 OR p_now IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO c FROM public.recovery_candidates x WHERE x.id = p_candidate AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_found'); END IF;
  IF c.status = 'dismissed' AND c.closed_by = p_actor AND c.closed_reason = v_reason THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', c.status);
  END IF;
  IF c.status <> 'identified' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_identified', 'status', c.status); END IF;
  UPDATE public.recovery_candidates SET status = 'dismissed', closed_at = p_now, closed_by = p_actor, closed_reason = v_reason WHERE id = c.id;
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'dismissed');
END; $$;
ALTER FUNCTION public.dismiss_recovery_candidate(UUID, UUID, UUID, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.dismiss_recovery_candidate(UUID, UUID, UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.dismiss_recovery_candidate(UUID, UUID, UUID, TEXT, TIMESTAMPTZ) TO service_role;
