-- ============================================================
-- 20270108000000_late_cancellation_decisions
--
-- Fase 3 · F3-03B (owner's request of 08/12/2026), safe technical part: evaluate a late-cancellation request (observations), and
-- RECORD an approval or a rejection with who, when, why, the evidence and what the order looked like at that moment.
--
-- A decision is a record. It does not cancel the order, stop or change a guide, touch a payment, return money, keep money, move stock or
-- send a message. Executing an approved late cancellation is NOT implemented: its effects have not been defined.
--
-- WHO MAY DECIDE HAS NOT BEEN DEFINED, so recording a decision is OFF twice: the account switch `decisions_enabled` is FALSE and the list
-- of approvers is empty. Both are operator actions (no screen and no route writes them).
--
-- The review observations come from the former drafts in supabase/staged/ (same table, same checks), now readable by the application.
-- Additive. Alters only Phase 3 objects (none applied anywhere). No production table, function or policy is touched.
-- ============================================================

ALTER TABLE public.late_cancellation_settings ADD COLUMN decisions_enabled BOOLEAN NOT NULL DEFAULT FALSE;
CREATE UNIQUE INDEX late_cancellation_requests_id_account ON public.late_cancellation_requests (id, account_id);

-- ---------------- observations of the evaluation (append only) ----------------
CREATE TABLE public.late_cancellation_review_notes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  request_id UUID NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  actor_area TEXT NOT NULL CHECK (actor_area IN ('logistics', 'supervisor')),
  note_kind TEXT NOT NULL CHECK (note_kind IN ('observation', 'financial_followup', 'physical_followup', 'needs_clarification')),
  note TEXT NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 500),
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  FOREIGN KEY (request_id, account_id) REFERENCES public.late_cancellation_requests (id, account_id),
  UNIQUE (account_id, request_id, request_key)
);
CREATE INDEX late_cancellation_review_notes_history ON public.late_cancellation_review_notes (account_id, request_id, created_at DESC);

-- ---------------- who may approve or reject: nobody until an operator adds them, with the written agreement ----------------
CREATE TABLE public.late_cancellation_approvers (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  user_id UUID NOT NULL,
  approval_reference TEXT NOT NULL CHECK (char_length(btrim(approval_reference)) BETWEEN 1 AND 200),
  granted_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, user_id)
);
CREATE TABLE public.late_cancellation_approver_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  user_id UUID NOT NULL,
  allowed BOOLEAN NOT NULL,
  approval_reference TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE FUNCTION public.late_cancellation_approvers_history() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v public.late_cancellation_approvers%ROWTYPE;
BEGIN
  IF TG_OP = 'DELETE' THEN v := OLD; ELSE v := NEW; END IF;
  INSERT INTO public.late_cancellation_approver_events (account_id, user_id, allowed, approval_reference)
    VALUES (v.account_id, v.user_id, TG_OP <> 'DELETE', v.approval_reference);
  RETURN v;
END $$;
ALTER FUNCTION public.late_cancellation_approvers_history() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.late_cancellation_approvers_history() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER late_cancellation_approvers_history AFTER INSERT OR UPDATE OR DELETE ON public.late_cancellation_approvers
  FOR EACH ROW EXECUTE FUNCTION public.late_cancellation_approvers_history();

-- ---------------- decisions: one row per revision, never rewritten ----------------
CREATE TABLE public.late_cancellation_decisions (
  account_id UUID NOT NULL,
  request_id UUID NOT NULL,
  order_id UUID NOT NULL,
  version INTEGER NOT NULL CHECK (version >= 1),
  decision TEXT NOT NULL CHECK (decision IN ('approved', 'rejected')),
  reason TEXT NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 500),
  evidence TEXT NOT NULL CHECK (char_length(btrim(evidence)) BETWEEN 1 AND 1000),
  -- what the order, its money, documents, guide and messages looked like when this revision was written
  facts JSONB NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  approval_reference TEXT NOT NULL,
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  payload_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, request_id, version),
  UNIQUE (account_id, request_key),
  FOREIGN KEY (request_id, account_id) REFERENCES public.late_cancellation_requests (id, account_id),
  FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id)
);

CREATE TRIGGER late_cancellation_review_notes_immutable BEFORE UPDATE OR DELETE ON public.late_cancellation_review_notes
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
CREATE TRIGGER late_cancellation_decisions_immutable BEFORE UPDATE OR DELETE ON public.late_cancellation_decisions
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
CREATE TRIGGER late_cancellation_approver_events_immutable BEFORE UPDATE OR DELETE ON public.late_cancellation_approver_events
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();

ALTER TABLE public.late_cancellation_review_notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.late_cancellation_approvers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.late_cancellation_approver_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.late_cancellation_decisions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.late_cancellation_review_notes, public.late_cancellation_approvers, public.late_cancellation_approver_events,
  public.late_cancellation_decisions FROM PUBLIC, anon, authenticated, service_role;
-- the same people who see the requests (logistics / supervisor of the account)
GRANT SELECT ON public.late_cancellation_review_notes, public.late_cancellation_decisions TO authenticated, service_role;
CREATE POLICY late_cancellation_review_notes_select ON public.late_cancellation_review_notes
  FOR SELECT TO authenticated USING (public.logistics_incidents_access(account_id));
CREATE POLICY late_cancellation_decisions_select ON public.late_cancellation_decisions
  FOR SELECT TO authenticated USING (public.logistics_incidents_access(account_id));
-- operator only
GRANT SELECT, INSERT, DELETE ON public.late_cancellation_approvers TO service_role;
GRANT SELECT ON public.late_cancellation_approver_events TO service_role;

-- ---------------- facts of the order right now (read only) ----------------
CREATE FUNCTION public.late_cancellation_facts(p_account UUID, p_order UUID) RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'cancelled', EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_order),
    'delivered', EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = p_order
                           AND (s.logistic_status = 'delivered' OR s.tracking_state = 'delivered'))
                 OR EXISTS (SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id = p_account AND d.order_id = p_order)
                 OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = p_order AND f.cleared_at IS NULL),
    'logistics_status', (SELECT l.status FROM public.order_logistics l WHERE l.account_id = p_account AND l.order_id = p_order),
    'guide', (SELECT jsonb_build_object('logistic_status', s.logistic_status, 'tracking_state', s.tracking_state, 'pickup_state', s.pickup_state,
                                        'identifier_version', s.identifier_version)
                FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = p_order),
    'documents', (SELECT count(*) FROM public.order_documents d WHERE d.account_id = p_account AND d.order_id = p_order),
    'messages_sent', (SELECT count(*) FROM public.order_template_dispatches t WHERE t.account_id = p_account AND t.order_id = p_order AND t.status = 'sent')
                     + (SELECT count(*) FROM public.order_customer_template_dispatches t WHERE t.account_id = p_account AND t.order_id = p_order AND t.status = 'sent')
                     + (SELECT count(*) FROM public.order_shipment_voucher_messages t WHERE t.account_id = p_account AND t.order_id = p_order AND t.status = 'sent')
                     + (SELECT count(*) FROM public.order_shipment_messages t WHERE t.account_id = p_account AND t.order_id = p_order AND t.status = 'sent'),
    'paid_confirmed', m.paid_confirmed,
    'payments_unconfirmed', m.unconfirmed,
    -- D03: what was DECIDED about the advance and what was actually RETURNED are two different things
    'refunded', m.refunded,
    'advance_decision', d.decision,
    'advance_planned_amount', d.planned_amount,
    'advance_version', COALESCE(d.version, 0))
  FROM public.order_advance_money(p_account, p_order) m
  LEFT JOIN LATERAL (SELECT x.decision, x.planned_amount, x.version FROM public.order_advance_decisions x
                      WHERE x.account_id = p_account AND x.order_id = p_order ORDER BY x.version DESC LIMIT 1) d ON TRUE
$$;
ALTER FUNCTION public.late_cancellation_facts(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.late_cancellation_facts(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- What the screen needs for ONE request: current facts and whether THIS person may decide it. Read only.
CREATE FUNCTION public.get_late_cancellation_review(p_account UUID, p_actor UUID, p_request UUID) RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_actor RECORD;
  r public.late_cancellation_requests%ROWTYPE;
  s public.late_cancellation_settings%ROWTYPE;
BEGIN
  SELECT * INTO v_actor FROM public.logistics_incidents_actor(p_account, p_actor);
  SELECT * INTO s FROM public.late_cancellation_settings x WHERE x.account_id = p_account;
  IF v_actor.actor_role IS NULL OR v_actor.actor_role NOT IN ('logistics', 'supervisor') OR s.requests_enabled IS NOT TRUE THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO r FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.id = p_request;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_found'); END IF;
  RETURN jsonb_build_object(
    'ok', TRUE,
    'facts', public.late_cancellation_facts(p_account, r.order_id),
    'case_open', EXISTS (SELECT 1 FROM public.logistics_incidents i WHERE i.id = r.incident_id AND i.account_id = p_account AND i.status <> 'resolved'),
    'decisions_enabled', s.decisions_enabled,
    'approver', EXISTS (SELECT 1 FROM public.late_cancellation_approvers a WHERE a.account_id = p_account AND a.user_id = p_actor));
END $$;
ALTER FUNCTION public.get_late_cancellation_review(UUID, UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_late_cancellation_review(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_late_cancellation_review(UUID, UUID, UUID) TO service_role;

CREATE FUNCTION public.record_late_cancellation_review_note(
  p_account UUID, p_actor UUID, p_request UUID, p_request_key TEXT, p_kind TEXT, p_note TEXT
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_actor RECORD;
  v_note TEXT := NULLIF(btrim(p_note), '');
  v_existing public.late_cancellation_review_notes%ROWTYPE;
  v_id UUID;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_request IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$'
     OR p_kind IS NULL OR p_kind NOT IN ('observation', 'financial_followup', 'physical_followup', 'needs_clarification')
     OR v_note IS NULL OR char_length(v_note) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  -- refuse before taking a lock or revealing whether the request exists
  SELECT * INTO v_actor FROM public.logistics_incidents_actor(p_account, p_actor);
  IF v_actor.actor_role IS NULL OR v_actor.actor_role NOT IN ('logistics', 'supervisor')
     OR NOT COALESCE((SELECT s.requests_enabled FROM public.late_cancellation_settings s WHERE s.account_id = p_account), FALSE)
     OR NOT EXISTS (SELECT 1 FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.id = p_request) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('late_review_note:' || p_account::text || ':' || p_request::text || ':' || p_request_key, 0));
  SELECT * INTO v_existing FROM public.late_cancellation_review_notes n
   WHERE n.account_id = p_account AND n.request_id = p_request AND n.request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.actor_user_id <> p_actor OR v_existing.note_kind <> p_kind OR v_existing.note <> v_note THEN
      RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE, 'note_id', v_existing.id);
  END IF;
  INSERT INTO public.late_cancellation_review_notes (account_id, request_id, actor_user_id, actor_name, actor_area, note_kind, note, request_key)
    SELECT p_account, p_request, p_actor, COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown'), v_actor.actor_role,
           p_kind, v_note, p_request_key
      FROM public.profiles p WHERE p.account_id = p_account AND p.user_id = p_actor
    RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'note_id', v_id);
END $$;
ALTER FUNCTION public.record_late_cancellation_review_note(UUID, UUID, UUID, TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_late_cancellation_review_note(UUID, UUID, UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_late_cancellation_review_note(UUID, UUID, UUID, TEXT, TEXT, TEXT) TO service_role;

-- ---------------- record (or correct) an approval or a rejection ----------------
-- p_expected_version = 0 for the first one. Refusals return {"ok": false, "reason": ...} and write nothing.
CREATE FUNCTION public.record_late_cancellation_decision(
  p_account UUID, p_actor UUID, p_request UUID, p_request_key TEXT, p_expected_version INTEGER, p_decision TEXT, p_reason TEXT, p_evidence TEXT
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public SET lock_timeout = '5s' AS $$
DECLARE
  p public.profiles%ROWTYPE;
  r public.late_cancellation_requests%ROWTYPE;
  v_existing public.late_cancellation_decisions%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_evidence TEXT := NULLIF(btrim(p_evidence), '');
  v_reference TEXT;
  v_facts JSONB;
  v_hash TEXT;
  v_version INTEGER;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_request IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$'
     OR p_expected_version IS NULL OR p_expected_version < 0 OR p_decision IS NULL OR p_decision NOT IN ('approved', 'rejected')
     OR v_reason IS NULL OR char_length(v_reason) > 500 OR v_evidence IS NULL OR char_length(v_evidence) > 1000 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  -- both switches, then the person: a member of THIS account, not a viewer, named as approver
  IF NOT COALESCE((SELECT s.requests_enabled AND s.decisions_enabled FROM public.late_cancellation_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  SELECT x.* INTO p FROM public.profiles x
    JOIN public.order_integration_settings ois ON ois.account_id = x.account_id AND ois.logistics_mvp_enabled
   WHERE x.account_id = p_account AND x.user_id = p_actor AND x.account_role IN ('owner', 'admin', 'agent');
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT a.approval_reference INTO v_reference FROM public.late_cancellation_approvers a WHERE a.account_id = p_account AND a.user_id = p_actor;
  IF v_reference IS NULL THEN RAISE EXCEPTION 'approver_required' USING ERRCODE = '42501'; END IF;
  SELECT * INTO r FROM public.late_cancellation_requests x WHERE x.account_id = p_account AND x.id = p_request;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;

  -- same order as the rest of WACRM: payments, then tracking. Cancellation, payments, deliveries and the case closure wait here.
  PERFORM public.order_payments_lock(r.order_id);
  PERFORM public.order_shipments_lock(r.order_id);

  v_hash := md5(jsonb_build_array(p_request, p_actor, p_expected_version, p_decision, v_reason, v_evidence)::text);
  SELECT * INTO v_existing FROM public.late_cancellation_decisions WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE, 'version', v_existing.version);
  END IF;
  SELECT COALESCE(max(d.version), 0) INTO v_version FROM public.late_cancellation_decisions d WHERE d.account_id = p_account AND d.request_id = p_request;
  IF v_version <> p_expected_version THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'version', v_version); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.logistics_incidents i WHERE i.id = r.incident_id AND i.account_id = p_account AND i.status <> 'resolved') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'case_closed');
  END IF;

  v_facts := public.late_cancellation_facts(p_account, r.order_id);
  IF (v_facts ->> 'cancelled')::boolean THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled'); END IF;
  IF p_decision = 'approved' THEN
    IF (v_facts ->> 'delivered')::boolean THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_closed'); END IF;
    -- D03: with money involved, the advance question (yes / no / pending) must have been answered first
    IF (v_facts ->> 'paid_confirmed')::numeric > 0 OR (v_facts ->> 'payments_unconfirmed')::integer > 0 THEN
      IF NOT COALESCE((SELECT s.enabled FROM public.order_advance_settings s WHERE s.account_id = p_account), FALSE) THEN
        RETURN jsonb_build_object('ok', FALSE, 'reason', 'advance_module_required');
      END IF;
      IF v_facts ->> 'advance_decision' IS NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'advance_decision_required'); END IF;
    END IF;
  END IF;

  INSERT INTO public.late_cancellation_decisions
    (account_id, request_id, order_id, version, decision, reason, evidence, facts, actor_user_id, actor_name, actor_role, approval_reference,
     request_key, payload_hash)
  VALUES (p_account, p_request, r.order_id, v_version + 1, p_decision, v_reason, v_evidence, v_facts, p_actor,
          COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown'),
          COALESCE(p.operational_role::text, p.account_role::text), v_reference, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'version', v_version + 1);
END $$;
ALTER FUNCTION public.record_late_cancellation_decision(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_late_cancellation_decision(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_late_cancellation_decision(UUID, UUID, UUID, TEXT, INTEGER, TEXT, TEXT, TEXT) TO service_role;

-- ---------------- no closing a late-cancellation case without its decision ----------------
-- Only for accounts that switched decisions on; otherwise the case closes exactly as before.
CREATE FUNCTION public.late_cancellation_close_guard() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r public.late_cancellation_requests%ROWTYPE;
BEGIN
  SELECT * INTO r FROM public.late_cancellation_requests x WHERE x.account_id = NEW.account_id AND x.incident_id = NEW.id;
  IF NOT FOUND OR NOT COALESCE((SELECT s.decisions_enabled FROM public.late_cancellation_settings s WHERE s.account_id = NEW.account_id), FALSE) THEN
    RETURN NEW;
  END IF;
  PERFORM public.order_payments_lock(r.order_id);
  IF NOT EXISTS (SELECT 1 FROM public.late_cancellation_decisions d WHERE d.account_id = NEW.account_id AND d.request_id = r.id) THEN
    RAISE EXCEPTION 'late_decision_pending' USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END $$;
ALTER FUNCTION public.late_cancellation_close_guard() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.late_cancellation_close_guard() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER logistics_incidents_late_decision_guard BEFORE UPDATE OF status ON public.logistics_incidents
  FOR EACH ROW WHEN (NEW.type_code = 'AUD-12' AND NEW.status = 'resolved' AND OLD.status <> 'resolved')
  EXECUTE FUNCTION public.late_cancellation_close_guard();
