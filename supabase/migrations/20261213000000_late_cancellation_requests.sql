-- ============================================================
-- 20261213000000_late_cancellation_requests
--
-- Fase 3 · F3-03A: REGISTER a late-cancellation request and open its AUD-12 incident. Nothing else.
-- Phase 3 rule: F3-03A is "detection and request"; authorisation and resolution are F3-03B and wait for D03 (original advance) and D05 (who
-- authorises). So this file does NOT cancel, approve, reject, stop tracking, or touch payments, documents, logistics, shipments or messages.
-- The existing cancel_order_confirmation is not changed.
-- Depends on 20261208000000 (incidents) and 20261206000000 (cancellations). Additive: two new tables and one new function.
--
-- OFF BY DEFAULT: needs late_cancellation_settings.requests_enabled AND the incidents switches; service_role only; no route, UI or cron.
--
-- Which orders take a request (the situations of the Phase 3 document):
--   refused  order_cancelled            already cancelled
--   refused  order_closed               delivered (Shalom or by hand) or finalised: post-sale, not an ordinary cancellation
--   refused  use_existing_cancellation  confirmed without voucher or packing: the existing commercial cancellation applies
--   at_destination | in_transit (any registered guide not yet at destination) | packed (ready_for_dispatch) | voucher
-- ============================================================

CREATE TABLE IF NOT EXISTS public.late_cancellation_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  requests_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID
);

-- Append-only: what was asked, by whom, and what the order looked like at that moment.
CREATE TABLE IF NOT EXISTS public.late_cancellation_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  incident_id UUID NOT NULL,
  request_key TEXT NOT NULL,
  reason TEXT NOT NULL,
  situation TEXT NOT NULL,
  -- states and yes/no only: no amounts, names, phones or guide numbers
  facts JSONB NOT NULL,
  requested_by UUID NOT NULL,
  requested_by_name TEXT NOT NULL,
  requested_by_role TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL,
  CONSTRAINT late_cancellation_requests_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT late_cancellation_requests_incident_fk FOREIGN KEY (incident_id, account_id)
    REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE,
  CONSTRAINT late_cancellation_requests_key UNIQUE (account_id, request_key),
  -- one request per incident: while it is open, a second request for the order is answered with the first
  CONSTRAINT late_cancellation_requests_once UNIQUE (account_id, incident_id),
  CONSTRAINT late_cancellation_requests_reason CHECK (char_length(btrim(reason)) BETWEEN 1 AND 300),
  CONSTRAINT late_cancellation_requests_situation CHECK (situation IN ('voucher', 'packed', 'in_transit', 'at_destination'))
);
CREATE INDEX IF NOT EXISTS late_cancellation_requests_order_idx ON public.late_cancellation_requests (account_id, order_id);

ALTER TABLE public.late_cancellation_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.late_cancellation_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.late_cancellation_settings, public.late_cancellation_requests FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.late_cancellation_settings, public.late_cancellation_requests TO authenticated, service_role;
GRANT INSERT, UPDATE ON public.late_cancellation_settings TO service_role;
DROP POLICY IF EXISTS late_cancellation_settings_select ON public.late_cancellation_settings;
CREATE POLICY late_cancellation_settings_select ON public.late_cancellation_settings FOR SELECT USING (public.order_logistics_access(account_id));
DROP POLICY IF EXISTS late_cancellation_requests_select ON public.late_cancellation_requests;
CREATE POLICY late_cancellation_requests_select ON public.late_cancellation_requests FOR SELECT USING (public.logistics_incidents_access(account_id));

DROP TRIGGER IF EXISTS late_cancellation_requests_guard ON public.late_cancellation_requests;
CREATE TRIGGER late_cancellation_requests_guard BEFORE UPDATE OR DELETE ON public.late_cancellation_requests
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_append_only_guard();

-- ---------------------------------------------------------------
-- p_account and p_actor come from the session in the backend. Allowed: the people who work incidents today (logistics / supervisor, agent+);
-- whether the commercial area may request is part of D05. Refusals return {"ok": false, "reason": ...} and change nothing.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.request_late_cancellation(
  p_account UUID, p_actor UUID, p_request_key TEXT, p_order UUID, p_reason TEXT, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  r public.late_cancellation_requests%ROWTYPE;
  s public.order_shipments%ROWTYPE;
  v_has_shipment BOOLEAN;
  v_logistics TEXT;
  v_voucher BOOLEAN;
  v_situation TEXT;
  v_facts JSONB;
  v_incident JSONB;
  v_id UUID;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT x.requests_enabled FROM public.late_cancellation_settings x WHERE x.account_id = p_account), FALSE) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 85 OR p_order IS NULL
     OR v_reason IS NULL OR char_length(v_reason) > 300 OR p_now IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  -- a retry of the same request answers the same thing
  PERFORM pg_advisory_xact_lock(hashtextextended('late_cancellation_key:' || p_account::text || ':' || p_request_key, 0));
  SELECT * INTO r FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.request_key = p_request_key;
  IF FOUND THEN
    IF r.order_id <> p_order OR r.reason <> v_reason OR r.requested_by <> p_actor THEN
      RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'replayed', TRUE, 'request_id', r.id, 'incident_id', r.incident_id, 'situation', r.situation);
  END IF;

  PERFORM public.order_logistics_require_order(p_account, p_order);
  -- one request at a time per order; then the tracking lock and the order row (conflicts with cancellation and edits), and only then read
  PERFORM pg_advisory_xact_lock(hashtextextended('late_cancellation_order:' || p_order::text, 0));
  PERFORM public.order_shipments_lock(p_order);
  PERFORM 1 FROM public.order_confirmations o WHERE o.id = p_order AND o.account_id = p_account FOR SHARE;

  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_order) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;
  SELECT * INTO s FROM public.order_shipments x WHERE x.account_id = p_account AND x.order_id = p_order;
  v_has_shipment := FOUND;
  IF (v_has_shipment AND (s.logistic_status = 'delivered' OR s.tracking_state = 'delivered'))
     OR EXISTS (SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id = p_account AND d.order_id = p_order)
     OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = p_order AND f.cleared_at IS NULL) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_closed');
  END IF;

  -- already requested and still open
  SELECT x.* INTO r FROM public.late_cancellation_requests x
    JOIN public.logistics_incidents i ON i.id = x.incident_id AND i.account_id = x.account_id AND i.status <> 'resolved'
   WHERE x.account_id = p_account AND x.order_id = p_order;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'replayed', FALSE, 'reason', 'already_open', 'request_id', r.id,
                              'incident_id', r.incident_id, 'situation', r.situation);
  END IF;

  SELECT l.status INTO v_logistics FROM public.order_logistics l WHERE l.account_id = p_account AND l.order_id = p_order;
  v_voucher := EXISTS (SELECT 1 FROM public.order_documents d WHERE d.account_id = p_account AND d.order_id = p_order
                        AND d.kind = 'voucher' AND d.status IN ('pending_review', 'validated'));
  v_situation := CASE
    WHEN v_has_shipment AND s.logistic_status = 'at_destination' THEN 'at_destination'
    WHEN v_has_shipment THEN 'in_transit'
    WHEN v_logistics = 'ready_for_dispatch' THEN 'packed'
    WHEN v_voucher OR v_logistics IN ('voucher_validated', 'packing') THEN 'voucher'
  END;
  IF v_situation IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'use_existing_cancellation');
  END IF;

  v_facts := jsonb_build_object(
    'logistics_status', v_logistics,
    'has_voucher', v_voucher,
    'shipment_status', CASE WHEN v_has_shipment THEN COALESCE(s.logistic_status, 'registered') END,
    'tracking_state', s.tracking_state,
    'pickup_state', s.pickup_state,
    'financial_status', (SELECT f.financial_status FROM public.order_financials f WHERE f.account_id = p_account AND f.order_id = p_order),
    'has_confirmed_payment', EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'confirmed'),
    'has_unconfirmed_payment', EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = p_order AND p.status = 'recorded'));

  -- the existing incident machinery: same permissions, history, one active AUD-12 per order (a manual one is reused)
  v_incident := public.create_logistics_incident(
    p_account, p_actor, 'late_cancel:' || p_request_key, 'AUD-12', 'order', p_order, '', v_reason, NULL, NULL,
    jsonb_build_array(jsonb_build_object('kind', 'note', 'note',
      'late-cancellation request; situation=' || v_situation || ' pickup=' || COALESCE(s.pickup_state, 'none')
      || ' confirmed_payment=' || (v_facts ->> 'has_confirmed_payment') || ' unconfirmed_payment=' || (v_facts ->> 'has_unconfirmed_payment'))),
    p_now);

  INSERT INTO public.late_cancellation_requests
    (account_id, order_id, incident_id, request_key, reason, situation, facts, requested_by, requested_by_name, requested_by_role, created_at)
  VALUES
    (p_account, p_order, (v_incident ->> 'incident_id')::uuid, p_request_key, v_reason, v_situation, v_facts, p_actor, a.actor_name, a.actor_role, p_now)
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'replayed', FALSE, 'request_id', v_id, 'incident_id', v_incident ->> 'incident_id',
                            'incident_created', v_incident -> 'created', 'situation', v_situation);
END; $$;
ALTER FUNCTION public.request_late_cancellation(UUID, UUID, TEXT, UUID, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.request_late_cancellation(UUID, UUID, TEXT, UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.request_late_cancellation(UUID, UUID, TEXT, UUID, TEXT, TIMESTAMPTZ) TO service_role;
