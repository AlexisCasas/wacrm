-- FIN-03 isolated candidate. Install only after FIN-02 on disposable QA.
BEGIN;
-- New V2 receipts only; legacy administrative closures stay untouched until FIN-07.
-- FIN-06 will replace this predicate with the effective closure generation.
CREATE FUNCTION public.fin03_is_closed(p_account uuid,p_order uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
 SELECT EXISTS(SELECT 1 FROM public.fin02_close_receipts r WHERE r.account_id=p_account AND r.order_id=p_order)
$$;
ALTER FUNCTION public.fin03_is_closed(uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin03_is_closed(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Recheck before each external call. Service-only, fail closed on a lost token.
CREATE FUNCTION public.fin03_poll_permitted(p_account uuid,p_order uuid,p_token uuid,p_version integer)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
 SELECT NOT public.fin03_is_closed(p_account,p_order) AND EXISTS(
  SELECT 1 FROM public.order_shipments s WHERE s.account_id=p_account AND s.order_id=p_order
    AND s.tracking_state='active' AND s.suspended_at IS NULL AND s.claim_token=p_token
    AND s.identifier_version=p_version AND s.lease_until>clock_timestamp())
$$;
ALTER FUNCTION public.fin03_poll_permitted(uuid,uuid,uuid,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin03_poll_permitted(uuid,uuid,uuid,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.fin03_poll_permitted(uuid,uuid,uuid,integer) TO service_role;

-- Defense in depth for manual registration, correction, replacement and refresh.
-- Existing INSERT guard acquires payments and shipment locks before this trigger.
-- Do not acquire a new advisory lock while holding a shipment row lock.
CREATE FUNCTION public.fin03_guard_shipment() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
 IF public.fin03_is_closed(NEW.account_id,NEW.order_id) THEN
   IF TG_OP='INSERT' THEN RAISE EXCEPTION 'formal_order_closed' USING ERRCODE='55000'; END IF;
   IF NEW.tracking_state IN ('active','requires_attention') OR NEW.next_poll_at IS NOT NULL
      OR NEW.claim_token IS NOT NULL OR NEW.lease_until IS NOT NULL
      OR NEW.identifier_version IS DISTINCT FROM OLD.identifier_version
      OR NEW.tracking_number IS DISTINCT FROM OLD.tracking_number OR NEW.tracking_code IS DISTINCT FROM OLD.tracking_code
      OR NEW.logistic_status IS DISTINCT FROM OLD.logistic_status
      OR NEW.refresh_requested_at IS DISTINCT FROM OLD.refresh_requested_at
   THEN RAISE EXCEPTION 'formal_order_closed' USING ERRCODE='55000'; END IF;
 END IF;
 RETURN NEW;
END;
$$;
ALTER FUNCTION public.fin03_guard_shipment() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin03_guard_shipment() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER order_shipments_fin03_closed BEFORE INSERT OR UPDATE ON public.order_shipments
 FOR EACH ROW EXECUTE FUNCTION public.fin03_guard_shipment();

-- Prevent new notices and transitions into sending/claimed, without rewriting sent or uncertain history.
-- A failed result from an already-started send may be recorded but cannot schedule a retry.
CREATE FUNCTION public.fin03_guard_message() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
 IF NOT public.fin03_is_closed(NEW.account_id,NEW.order_id) THEN RETURN NEW; END IF;
 IF TG_OP='INSERT' THEN RAISE EXCEPTION 'formal_order_closed' USING ERRCODE='55000'; END IF;
 IF TG_TABLE_NAME='shalom_pickup_notices' THEN
   IF NEW.status='pending' AND OLD.status='sending' THEN
     NEW.status:='failed'; NEW.reason:='formal_order_closed'; NEW.retryable:=false; NEW.next_attempt_at:=NULL;
   ELSIF NEW.status IN ('pending','claimed','sending') THEN
     RAISE EXCEPTION 'formal_order_closed' USING ERRCODE='55000';
   END IF;
 ELSIF NEW.status IN ('pending','claimed','sending') THEN
   RAISE EXCEPTION 'formal_order_closed' USING ERRCODE='55000';
 ELSIF TG_TABLE_NAME='order_shipment_messages' AND NEW.status='failed' THEN
   NEW.next_attempt_at:=NULL;
 END IF;
 RETURN NEW;
END;
$$;
ALTER FUNCTION public.fin03_guard_message() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin03_guard_message() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER order_shipment_messages_fin03_closed BEFORE INSERT OR UPDATE ON public.order_shipment_messages
 FOR EACH ROW EXECUTE FUNCTION public.fin03_guard_message();
CREATE TRIGGER order_shipment_voucher_messages_fin03_closed BEFORE INSERT OR UPDATE ON public.order_shipment_voucher_messages
 FOR EACH ROW EXECUTE FUNCTION public.fin03_guard_message();
CREATE TRIGGER shalom_pickup_notices_fin03_closed BEFORE INSERT OR UPDATE ON public.shalom_pickup_notices
 FOR EACH ROW EXECUTE FUNCTION public.fin03_guard_message();

-- Receipt insertion is within FIN-02's transaction, after payment and closure.
-- Any failure rolls back payment, closure, tracking and routing together.
CREATE FUNCTION public.fin03_on_close() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE s public.order_shipments%ROWTYPE; c public.order_admin_closures%ROWTYPE; m record; v_now timestamptz:=clock_timestamp();
BEGIN
 SELECT * INTO STRICT c FROM public.order_admin_closures x WHERE x.order_id=NEW.order_id AND x.account_id=NEW.account_id;
 SELECT * INTO s FROM public.order_shipments x WHERE x.order_id=NEW.order_id AND x.account_id=NEW.account_id FOR UPDATE;
 IF FOUND AND s.tracking_state IN ('active','requires_attention') THEN
   UPDATE public.order_shipments SET tracking_state='stopped',stop_reason='formal_close',
     stopped_by=c.closed_by,stopped_at=v_now,next_poll_at=NULL,claim_token=NULL,lease_until=NULL
     WHERE id=s.id;
   PERFORM public.order_shipments_resolve_alerts(NEW.account_id,NEW.order_id,'stopped',c.closed_by,c.closed_by_name,s.identifier_version,v_now);
   PERFORM public.order_shipments_log(NEW.account_id,NEW.order_id,'tracking_stopped',s.logistic_status,NULL,s.identifier_version,c.closed_by,c.closed_by_name,
     jsonb_build_object('reason','formal_close','previous_state',s.tracking_state,'previous_suspended_reason',s.suspended_reason));
 END IF;
 -- Keep in-flight sending rows for honest completion/uncertain resolution.
 FOR m IN UPDATE public.order_shipment_messages SET status='skipped',error_code='formal_order_closed',
     finished_at=v_now,claim_token=NULL,lease_until=NULL,next_attempt_at=NULL
     WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND status IN ('pending','claimed','failed')
     RETURNING id,destination_episode
 LOOP
   PERFORM public.order_shipments_log(NEW.account_id,NEW.order_id,'destination_customer_message_skipped',NULL,NULL,s.identifier_version,c.closed_by,c.closed_by_name,
     jsonb_build_object('reason','formal_order_closed','message_id',m.id,'episode',m.destination_episode));
 END LOOP;
 UPDATE public.order_shipment_voucher_messages SET status='skipped',error_code='formal_order_closed',
   finished_at=v_now,claim_token=NULL,lease_until=NULL
   WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND status IN ('claimed','failed');
 FOR m IN UPDATE public.shalom_pickup_notices SET status='excluded',reason='formal_order_closed',blockers=ARRAY['formal_order_closed'],
     retryable=false,claim_token=NULL,lease_until=NULL,next_attempt_at=NULL,updated_at=v_now
     WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND status IN ('blocked','pending','claimed','failed')
     RETURNING id
 LOOP
   PERFORM public.shalom_pickup_notice_log(m.id,'excluded',c.closed_by,jsonb_build_object('reason','formal_order_closed'));
 END LOOP;
 RETURN NEW;
END;
$$;
ALTER FUNCTION public.fin03_on_close() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin03_on_close() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER fin03_close_effects AFTER INSERT ON public.fin02_close_receipts FOR EACH ROW EXECUTE FUNCTION public.fin03_on_close();

-- Candidate replacements from the existing pinned definitions. No change to priority,
-- circuit, intervals, credentials or open-order behaviour.
CREATE OR REPLACE FUNCTION public.claim_shipment_polls(
  p_limit INTEGER DEFAULT 5, p_lease_seconds INTEGER DEFAULT 600, p_order UUID DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_rows JSONB;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 OR p_lease_seconds IS NULL OR p_lease_seconds < 5 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  WITH picked AS (
    SELECT s.id, s.next_poll_at, s.next_poll_at - CASE WHEN s.logistic_status IN ('in_transit', 'at_destination') THEN interval '2 hours' ELSE interval '0' END AS priority_at
      FROM public.order_shipments s
      JOIN public.order_shipment_settings st ON st.account_id = s.account_id AND st.shalom_tracking_enabled
      JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
     WHERE s.tracking_state = 'active'
       AND s.next_poll_at IS NOT NULL AND s.next_poll_at <= p_now
       AND (s.lease_until IS NULL OR s.lease_until < p_now)
       AND (st.credentials_paused_until IS NULL OR st.credentials_paused_until <= p_now)
       AND (p_order IS NULL OR s.order_id = p_order)
       AND NOT public.fin03_is_closed(s.account_id, s.order_id)
     ORDER BY priority_at, s.next_poll_at, s.id
     LIMIT p_limit
     FOR UPDATE OF s SKIP LOCKED
  ), claimed AS (
    UPDATE public.order_shipments s SET claim_token = gen_random_uuid(), lease_until = p_now + make_interval(secs => p_lease_seconds)
      FROM picked WHERE s.id = picked.id
    RETURNING s.id, s.order_id, s.account_id, s.tracking_number, s.tracking_code, s.identifier_version, s.claim_token, s.first_failure_at,
              s.consecutive_failures, s.logistic_status
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(c) - 'id' ORDER BY p.priority_at, p.next_poll_at, p.id), '[]'::jsonb) INTO v_rows FROM claimed c JOIN picked p ON p.id = c.id;
  RETURN v_rows;
END;
$$;
CREATE OR REPLACE FUNCTION public.order_shipments_classify_voucher(p_account UUID, p_order UUID, p_historical BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  d public.order_documents%ROWTYPE;
  s public.order_shipments%ROWTYPE;
  g RECORD;
  v_status TEXT;
  v_out JSONB;
  v_in_use BOOLEAN;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.id = p_order AND o.account_id = p_account) THEN
    RETURN jsonb_build_object('outcome', 'order_not_found');
  END IF;
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order AND l.account_id = p_account;
  SELECT x.* INTO d FROM public.order_logistics l
    JOIN public.order_documents x ON x.id = l.voucher_document_id AND x.account_id = l.account_id AND x.order_id = l.order_id
   WHERE l.order_id = p_order AND l.account_id = p_account AND x.kind = 'voucher' AND x.status = 'validated';
  IF d.id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'no_validated_voucher', 'logistics_status', v_status);
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
     WHERE tm.account_id = p_account AND tm.order_id = p_order AND tm.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('outcome', 'manual_tracking', 'document_id', d.id, 'logistics_status', v_status);
  END IF;
  SELECT * INTO g FROM public.order_shipments_voucher_guide(d.reviewed_data);
  v_out := jsonb_build_object('document_id', d.id, 'logistics_status', v_status, 'number', g.guide_number, 'code', g.guide_code);

  IF NOT COALESCE((SELECT i.logistics_mvp_enabled FROM public.order_integration_settings i WHERE i.account_id = p_account), FALSE)
     OR NOT COALESCE((SELECT t.shalom_tracking_enabled FROM public.order_shipment_settings t WHERE t.account_id = p_account), FALSE) THEN
    RETURN v_out || jsonb_build_object('outcome', 'account_disabled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'cancelled');
  END IF;
  IF public.fin03_is_closed(p_account,p_order) THEN
    RETURN v_out || jsonb_build_object('outcome','finalized');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.order_id = p_order AND f.account_id = p_account AND f.cleared_at IS NULL) THEN
    RETURN v_out || jsonb_build_object('outcome', 'finalized');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries m WHERE m.order_id = p_order AND m.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'manually_delivered');
  END IF;
  IF p_historical AND EXISTS (SELECT 1 FROM public.confirmed_order_list_exclusions e WHERE e.order_id = p_order AND e.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'list_excluded');
  END IF;
  IF g.guide_state <> 'ok' THEN
    RETURN v_out || jsonb_build_object('outcome', g.guide_state);
  END IF;

  -- the same guide on another live order of the SAME account (tracked, or on its validated voucher): never resolved by picking one
  v_in_use := public.order_shipments_guide_in_use(p_account, p_order, g.guide_number, g.guide_code);

  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order AND x.account_id = p_account;
  IF s.id IS NOT NULL THEN
    v_out := v_out || jsonb_build_object('identifier_version', s.identifier_version, 'suspended', s.suspended_at IS NOT NULL);
    IF s.tracking_state = 'stopped' THEN
      RETURN v_out || jsonb_build_object('outcome', 'tracking_closed');
    END IF;
    IF s.tracking_number = g.guide_number AND s.tracking_code = g.guide_code THEN
      RETURN v_out || jsonb_build_object('outcome', 'already_tracked');
    END IF;
    IF s.tracking_state = 'delivered' THEN
      RETURN v_out || jsonb_build_object('outcome', 'tracking_closed');
    END IF;
    IF v_in_use THEN
      RETURN v_out || jsonb_build_object('outcome', 'guide_in_use');
    END IF;
    -- a guide a PERSON typed is never overwritten by the automation; only a guide that came from a voucher follows its replacement
    IF s.identifier_source <> 'voucher_auto' THEN
      RETURN v_out || jsonb_build_object('outcome', 'identifier_conflict');
    END IF;
  ELSIF v_in_use THEN
    RETURN v_out || jsonb_build_object('outcome', 'guide_in_use');
  END IF;

  IF p_historical AND EXISTS (
      SELECT 1 FROM public.order_documents o
       CROSS JOIN LATERAL public.order_shipments_voucher_guide(o.reviewed_data) og
       WHERE o.account_id = p_account AND o.order_id = p_order AND o.kind = 'voucher' AND o.status = 'pending_review' AND o.id <> d.id
         AND og.guide_state = 'ok' AND (og.guide_number, og.guide_code) IS DISTINCT FROM (g.guide_number, g.guide_code)
    ) THEN
    RETURN v_out || jsonb_build_object('outcome', 'voucher_conflict');
  END IF;

  RETURN v_out || jsonb_build_object('outcome', CASE WHEN s.id IS NULL THEN 'eligible_register' ELSE 'eligible_correct' END);
END;
$$;
CREATE OR REPLACE FUNCTION public.claim_shipment_messages(
  p_limit INTEGER DEFAULT 5, p_lease_seconds INTEGER DEFAULT 600, p_max_attempts INTEGER DEFAULT 3, p_order UUID DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r RECORD;
  v_rows JSONB;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 OR p_lease_seconds IS NULL OR p_lease_seconds < 5 OR p_max_attempts IS NULL OR p_max_attempts < 1 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  -- a send whose process died is NOT retried: it may have reached WhatsApp, so a person confirms it
  FOR r IN
    UPDATE public.order_shipment_messages m SET status = 'uncertain', error_code = 'process_interrupted', finished_at = p_now, claim_token = NULL, lease_until = NULL
     WHERE m.status = 'sending' AND m.lease_until < p_now AND (p_order IS NULL OR m.order_id = p_order)
    RETURNING m.account_id, m.order_id, m.id, m.destination_episode
  LOOP
    PERFORM public.order_shipments_log(r.account_id, r.order_id, 'destination_customer_message_uncertain', NULL, NULL,
      (SELECT s.identifier_version FROM public.order_shipments s WHERE s.order_id = r.order_id), NULL, 'system',
      jsonb_build_object('episode', r.destination_episode, 'message_id', r.id, 'error_code', 'process_interrupted'));
  END LOOP;

  WITH picked AS (
    SELECT m.id
      FROM public.order_shipment_messages m
      JOIN public.order_shipment_settings st ON st.account_id = m.account_id AND st.shalom_tracking_enabled AND st.destination_customer_message_enabled
      JOIN public.order_integration_settings ois ON ois.account_id = m.account_id AND ois.logistics_mvp_enabled
     WHERE ((m.status = 'pending' AND m.next_attempt_at <= p_now)
         OR (m.status = 'failed' AND m.attempt < p_max_attempts AND m.next_attempt_at IS NOT NULL AND m.next_attempt_at <= p_now)
         OR (m.status = 'claimed' AND m.lease_until < p_now))
       AND (p_order IS NULL OR m.order_id = p_order)
       AND NOT public.fin03_is_closed(m.account_id, m.order_id)
       AND NOT EXISTS (SELECT 1 FROM public.order_shipments h WHERE h.order_id = m.order_id AND h.suspended_at IS NOT NULL) -- H1
     ORDER BY m.created_at, m.id
     LIMIT p_limit
     FOR UPDATE OF m SKIP LOCKED
  ), claimed AS (
    UPDATE public.order_shipment_messages m
       SET status = 'claimed', claim_token = gen_random_uuid(), lease_until = p_now + make_interval(secs => p_lease_seconds), claimed_at = p_now,
           attempt = CASE WHEN m.status = 'claimed' THEN m.attempt ELSE m.attempt + 1 END
      FROM picked WHERE m.id = picked.id
    RETURNING m.id, m.account_id, m.order_id, m.destination_episode, m.conversation_id, m.template_name, m.template_language, m.template_params, m.claim_token, m.attempt
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(c)), '[]'::jsonb) INTO v_rows FROM claimed c;
  RETURN v_rows;
END;
$$;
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
     WHERE n.account_id = p_account AND n.status = 'pending'
       AND NOT public.fin03_is_closed(n.account_id, n.order_id) AND (n.next_attempt_at IS NULL OR n.next_attempt_at <= p_now)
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
   WHERE NOT public.fin03_is_closed(p_account,e.order_id)
$$;
COMMIT;
