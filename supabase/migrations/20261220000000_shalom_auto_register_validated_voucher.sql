-- ============================================================
-- 20261220000000_shalom_auto_register_validated_voucher  (WACRM-SHALOM-H1)
--
-- A VALIDATED Shalom voucher with correct identifiers puts its order into the tracking synchronizer by itself: no operator action, and no need to reach
-- `ready_for_dispatch` (voucher_validated and packing qualify too). No existing row is touched; the only existing functions redefined are the four set-based
-- message / alert jobs (one `suspended_at IS NULL` condition each, section 3b). NOTHING changes until order_shipment_settings.shalom_auto_register_from_voucher is turned ON for an account (default FALSE, no UI: deploy gate / kill switch).
--
-- Where: a trigger on order_logistics, the row every voucher validation writes (review_order_document today, any future validation path too). It runs INSIDE
-- the validating transaction, so:
--   * an EXPECTED exclusion (incomplete identifiers, conflict, finalized, ...) never blocks the validation and leaves an `auto_registration_skipped` event;
--   * an UNEXPECTED failure rolls the validation back: a voucher is never left validated with its tracking record silently lost.
-- Nothing here calls Shalom, sends a message or moves the logistics axis: the shipment is left due for the existing poller.
--
-- Lock order (everywhere): order_logistics -> order_payments -> order_shipments -> guide. The payments lock serializes with cancellation, manual delivery
-- and finalization, which all take it.
-- ============================================================

-- 1. Switch -------------------------------------------------------------------------------------------------------------------------------
ALTER TABLE public.order_shipment_settings ADD COLUMN IF NOT EXISTS shalom_auto_register_from_voucher BOOLEAN NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN public.order_shipment_settings.shalom_auto_register_from_voucher IS
  'WACRM-SHALOM-H1: register the Shalom guide automatically when a voucher is validated. FALSE = previous behaviour (manual registration only).';

-- 2. Provenance + audit vocabulary ----------------------------------------------------------------------------------------------------------
ALTER TABLE public.order_shipments DROP CONSTRAINT IF EXISTS order_shipments_source_check;
ALTER TABLE public.order_shipments ADD CONSTRAINT order_shipments_source_check CHECK (identifier_source IN ('manual', 'ocr_prefill', 'voucher_auto'));

-- rebuilt from the CURRENT vocabulary (never a hard-coded list: other lines add their own event types)
DO $$
DECLARE
  v_def TEXT;
  v_types TEXT[];
BEGIN
  SELECT pg_get_constraintdef(c.oid) INTO v_def FROM pg_constraint c
   WHERE c.conname = 'order_shipment_events_type_check' AND c.conrelid = 'public.order_shipment_events'::regclass;
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'order_shipment_events_type_check not found' USING ERRCODE = '55000';
  END IF;
  SELECT array_agg(DISTINCT m[1]) INTO v_types FROM regexp_matches(v_def, '''([a-z_0-9]+)''', 'g') AS m;
  IF v_types IS NULL OR NOT ('shipment_registered' = ANY (v_types)) THEN
    RAISE EXCEPTION 'could not read the current event vocabulary' USING ERRCODE = '55000';
  END IF;
  v_types := ARRAY(SELECT DISTINCT x FROM unnest(v_types || ARRAY['auto_registration_skipped', 'tracking_suspended', 'tracking_resumed']) x);
  ALTER TABLE public.order_shipment_events DROP CONSTRAINT order_shipment_events_type_check;
  EXECUTE format('ALTER TABLE public.order_shipment_events ADD CONSTRAINT order_shipment_events_type_check CHECK (event_type IN (%s))',
                 (SELECT string_agg(quote_literal(x), ', ' ORDER BY x) FROM unnest(v_types) x));
END $$;

-- one skip event per (order, voucher, reason): repeating a reconciliation never repeats the audit
CREATE UNIQUE INDEX IF NOT EXISTS order_shipment_events_auto_skip_once
  ON public.order_shipment_events (order_id, ((detail ->> 'document_id')), ((detail ->> 'reason'))) WHERE event_type = 'auto_registration_skipped';

CREATE INDEX IF NOT EXISTS order_shipments_guide_idx ON public.order_shipments (account_id, tracking_number, tracking_code);
CREATE INDEX IF NOT EXISTS order_documents_validated_guide_idx
  ON public.order_documents (account_id, (btrim(reviewed_data ->> 'shalom_number')), (upper(btrim(reviewed_data ->> 'shalom_code'))))
  WHERE kind = 'voucher' AND status = 'validated';

-- 3. Identifiers of a voucher: ONLY the human-validated data, normalized exactly like register_order_shipment --------------------------------
CREATE OR REPLACE FUNCTION public.order_shipments_voucher_guide(p_data JSONB, OUT guide_number TEXT, OUT guide_code TEXT, OUT guide_state TEXT)
LANGUAGE sql IMMUTABLE AS $$
  SELECT n, c,
         CASE WHEN n = '' OR c = '' THEN 'identifiers_missing'
              WHEN n !~ '^[0-9]{6,12}$' OR c !~ '^[A-Z0-9]{3,6}$' THEN 'identifiers_invalid'
              ELSE 'ok' END
    FROM (SELECT btrim(COALESCE(p_data ->> 'shalom_number', '')) AS n, upper(btrim(COALESCE(p_data ->> 'shalom_code', ''))) AS c) x
$$;
ALTER FUNCTION public.order_shipments_voucher_guide(JSONB) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_voucher_guide(JSONB) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.order_shipments_auto_register_enabled(p_account UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE((SELECT s.shalom_auto_register_from_voucher FROM public.order_shipment_settings s WHERE s.account_id = p_account), FALSE)
$$;
ALTER FUNCTION public.order_shipments_auto_register_enabled(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_auto_register_enabled(UUID) FROM PUBLIC, anon, authenticated, service_role;

-- 3b. Reversible suspension of a QUESTIONED guide (OBS01) -----------------------------------------------------------------------------------
-- Not a tracking_state: the shipment keeps its state, last logistic status, episode and history. While suspended_at is set there is no query, no new alert,
-- no customer notice and no pickup progression for it. It ends by itself when the guide is corrected (new identifier_version) or when a validated voucher
-- agrees with it again; stopping / delivering also clears it.
ALTER TABLE public.order_shipments ADD COLUMN IF NOT EXISTS suspended_at TIMESTAMPTZ;
ALTER TABLE public.order_shipments ADD COLUMN IF NOT EXISTS suspended_reason TEXT;
ALTER TABLE public.order_shipments ADD COLUMN IF NOT EXISTS suspended_document_id UUID;
ALTER TABLE public.order_shipments DROP CONSTRAINT IF EXISTS order_shipments_suspension_check;
ALTER TABLE public.order_shipments ADD CONSTRAINT order_shipments_suspension_check
  CHECK ((suspended_at IS NULL) = (suspended_reason IS NULL) AND (suspended_reason IS NULL OR suspended_reason IN ('voucher_contradiction', 'operator_pause')));

CREATE OR REPLACE FUNCTION public.order_shipments_suspension_guard()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.suspended_at IS NOT NULL AND (NEW.identifier_version IS DISTINCT FROM OLD.identifier_version OR NEW.tracking_state IN ('stopped', 'delivered')) THEN
    NEW.suspended_at := NULL;
    NEW.suspended_reason := NULL;
    NEW.suspended_document_id := NULL;
  END IF;
  IF NEW.suspended_at IS NOT NULL THEN
    IF OLD.suspended_at IS NOT NULL AND NEW.refresh_requested_at IS DISTINCT FROM OLD.refresh_requested_at THEN
      RAISE EXCEPTION 'shipment_suspended' USING ERRCODE = '55000';
    END IF;
    -- not claimable, and an answer already in flight loses its claim (ignored by apply_shipment_poll)
    NEW.next_poll_at := NULL;
    NEW.claim_token := NULL;
    NEW.lease_until := NULL;
  ELSIF OLD.suspended_at IS NOT NULL AND NEW.tracking_state = 'active' AND NEW.next_poll_at IS NULL THEN
    NEW.next_poll_at := now();
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_shipments_suspension_guard() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_suspension_guard() FROM PUBLIC, anon, authenticated, service_role;
-- "zz": after the existing BEFORE UPDATE triggers
DROP TRIGGER IF EXISTS order_shipments_zz_suspension ON public.order_shipments;
CREATE TRIGGER order_shipments_zz_suspension BEFORE UPDATE ON public.order_shipments FOR EACH ROW EXECUTE FUNCTION public.order_shipments_suspension_guard();

CREATE OR REPLACE FUNCTION public.order_shipments_suspension_audit()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.suspended_at IS NOT NULL AND (OLD.suspended_at IS NULL OR OLD.suspended_reason IS DISTINCT FROM NEW.suspended_reason) THEN
    PERFORM public.order_shipments_log(NEW.account_id, NEW.order_id, 'tracking_suspended', NEW.logistic_status, NULL, NEW.identifier_version, NULL, 'system',
      jsonb_strip_nulls(jsonb_build_object('reason', NEW.suspended_reason, 'document_id', NEW.suspended_document_id)));
  ELSIF OLD.suspended_at IS NOT NULL AND NEW.suspended_at IS NULL AND NEW.tracking_state NOT IN ('stopped', 'delivered') THEN
    PERFORM public.order_shipments_log(NEW.account_id, NEW.order_id, 'tracking_resumed', NULL, NEW.logistic_status, NEW.identifier_version, NULL, 'system',
      jsonb_build_object('reason', CASE WHEN NEW.identifier_version IS DISTINCT FROM OLD.identifier_version THEN 'guide_corrected' ELSE 'confirmed' END,
                         'was', OLD.suspended_reason));
  END IF;
  RETURN NULL;
END;
$$;
ALTER FUNCTION public.order_shipments_suspension_audit() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_suspension_audit() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS order_shipments_suspension_audit ON public.order_shipments;
CREATE TRIGGER order_shipments_suspension_audit AFTER UPDATE ON public.order_shipments
  FOR EACH ROW WHEN (OLD.suspended_at IS DISTINCT FROM NEW.suspended_at OR OLD.suspended_reason IS DISTINCT FROM NEW.suspended_reason) EXECUTE FUNCTION public.order_shipments_suspension_audit();

-- a suspended guide never reaches WhatsApp: no new ledger row, no step into sending / no new voucher claim. The existing rows are kept as they are.
CREATE OR REPLACE FUNCTION public.order_shipment_suspended_message_guard()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = NEW.order_id AND s.suspended_at IS NOT NULL) THEN
    IF TG_OP = 'INSERT' OR (NEW.status IS DISTINCT FROM OLD.status AND NEW.status IN ('claimed', 'sending')) THEN
      RAISE EXCEPTION 'shipment_suspended' USING ERRCODE = '55000';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_shipment_suspended_message_guard() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipment_suspended_message_guard() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS order_shipment_messages_zz_suspended ON public.order_shipment_messages;
CREATE TRIGGER order_shipment_messages_zz_suspended BEFORE INSERT OR UPDATE OF status ON public.order_shipment_messages
  FOR EACH ROW EXECUTE FUNCTION public.order_shipment_suspended_message_guard();
DROP TRIGGER IF EXISTS order_shipment_voucher_messages_zz_suspended ON public.order_shipment_voucher_messages;
CREATE TRIGGER order_shipment_voucher_messages_zz_suspended BEFORE INSERT OR UPDATE OF status ON public.order_shipment_voucher_messages
  FOR EACH ROW EXECUTE FUNCTION public.order_shipment_suspended_message_guard();

-- The four set-based jobs skip suspended shipments. Bodies are IDENTICAL to 20261204000013 / 15 / 16 except for the lines marked H1.
CREATE OR REPLACE FUNCTION public.evaluate_destination_alerts(p_now TIMESTAMPTZ DEFAULT now(), p_days INTEGER DEFAULT 15)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r RECORD;
  v_id UUID;
  v_created INTEGER := 0;
  v_notified INTEGER := 0;
  v_ids UUID[] := ARRAY[]::UUID[];
  v_due DATE;
BEGIN
  IF p_days IS NULL OR p_days < 1 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;
  FOR r IN
    SELECT s.id, s.account_id, s.order_id, s.destination_episode, s.destination_entered_at, s.identifier_version
      FROM public.order_shipments s
      JOIN public.order_shipment_settings st ON st.account_id = s.account_id AND st.shalom_tracking_enabled
      JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
     WHERE s.tracking_state IN ('active', 'requires_attention')
       AND s.suspended_at IS NULL -- H1
       AND s.logistic_status = 'at_destination' AND s.destination_entered_at IS NOT NULL
       AND (p_now AT TIME ZONE 'America/Lima')::date >= (s.destination_entered_at AT TIME ZONE 'America/Lima')::date + p_days
  LOOP
    v_due := (r.destination_entered_at AT TIME ZONE 'America/Lima')::date + p_days;
    v_id := NULL;
    INSERT INTO public.order_shipment_alerts (account_id, order_id, destination_episode, due_date, created_at)
    VALUES (r.account_id, r.order_id, r.destination_episode, v_due, p_now)
    ON CONFLICT (order_id, destination_episode, kind) DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NOT NULL THEN
      v_created := v_created + 1;
      v_ids := v_ids || v_id;
      PERFORM public.order_shipments_log(r.account_id, r.order_id, 'alert_created', NULL, 'at_destination', r.identifier_version, NULL, 'system',
        jsonb_build_object('alert_id', v_id, 'episode', r.destination_episode, 'kind', 'destination_15d', 'due_date', v_due));
      v_notified := v_notified + public.order_shipments_notify_alert(r.account_id, r.order_id, p_days);
    END IF;
  END LOOP;
  RETURN jsonb_build_object('created', v_created, 'notified', v_notified, 'alert_ids', to_jsonb(v_ids));
END;
$$;
ALTER FUNCTION public.evaluate_destination_alerts(TIMESTAMPTZ, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.evaluate_destination_alerts(TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.evaluate_destination_alerts(TIMESTAMPTZ, INTEGER) TO service_role;

CREATE OR REPLACE FUNCTION public.evaluate_pickup_day15(p_now TIMESTAMPTZ DEFAULT now(), p_days INTEGER DEFAULT 15)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r RECORD;
  v_alerted INTEGER := 0;
  v_due INTEGER := 0;
  v_id UUID;
BEGIN
  IF p_days IS NULL OR p_days < 1 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;

  -- 1. the pickup condition reaches alerted_15d (independent of the message switch)
  WITH moved AS (
    UPDATE public.order_shipments s SET pickup_state = 'alerted_15d', pickup_state_at = p_now, pickup_alerted_at = p_now
      FROM public.order_shipment_settings st, public.order_integration_settings ois
     WHERE st.account_id = s.account_id AND st.shalom_tracking_enabled AND ois.account_id = s.account_id AND ois.logistics_mvp_enabled
       AND s.tracking_state IN ('active', 'requires_attention') AND s.logistic_status = 'at_destination' AND s.pickup_state = 'waiting_pickup'
       AND s.suspended_at IS NULL -- H1
       AND s.destination_entered_at IS NOT NULL
       AND (p_now AT TIME ZONE 'America/Lima')::date >= (s.destination_entered_at AT TIME ZONE 'America/Lima')::date + p_days
    RETURNING s.id
  )
  SELECT count(*) INTO v_alerted FROM moved;

  -- 2. the customer message becomes DUE (ledger row) when the switch is ON; once per episode
  FOR r IN
    SELECT s.account_id, s.order_id, s.destination_episode, s.identifier_version, o.conversation_id,
           st.customer_message_template_name AS tname, st.customer_message_template_language AS tlang, st.customer_message_template_params AS tparams
      FROM public.order_shipments s
      JOIN public.order_shipment_settings st ON st.account_id = s.account_id AND st.shalom_tracking_enabled AND st.destination_customer_message_enabled
      JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
      JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = s.account_id
     WHERE s.tracking_state IN ('active', 'requires_attention') AND s.logistic_status = 'at_destination' AND s.pickup_state = 'alerted_15d'
       AND s.suspended_at IS NULL -- H1
       AND NOT EXISTS (SELECT 1 FROM public.order_shipment_messages m WHERE m.order_id = s.order_id AND m.destination_episode = s.destination_episode AND m.kind = 'destination_15d_customer')
  LOOP
    v_id := NULL;
    INSERT INTO public.order_shipment_messages (account_id, order_id, destination_episode, conversation_id, template_name, template_language, template_params, next_attempt_at, created_at)
    VALUES (r.account_id, r.order_id, r.destination_episode, r.conversation_id, r.tname, r.tlang, r.tparams, p_now, p_now)
    ON CONFLICT (order_id, destination_episode, kind) DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NOT NULL THEN
      v_due := v_due + 1;
      PERFORM public.order_shipments_log(r.account_id, r.order_id, 'destination_customer_message_due', NULL, 'at_destination', r.identifier_version, NULL, 'system',
        jsonb_build_object('episode', r.destination_episode, 'message_id', v_id, 'kind', 'destination_15d_customer'));
    END IF;
  END LOOP;
  RETURN jsonb_build_object('alerted', v_alerted, 'messages_due', v_due);
END;
$$;
ALTER FUNCTION public.evaluate_pickup_day15(TIMESTAMPTZ, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.evaluate_pickup_day15(TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.evaluate_pickup_day15(TIMESTAMPTZ, INTEGER) TO service_role;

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
ALTER FUNCTION public.claim_shipment_messages(INTEGER, INTEGER, INTEGER, UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_shipment_messages(INTEGER, INTEGER, INTEGER, UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_shipment_messages(INTEGER, INTEGER, INTEGER, UUID, TIMESTAMPTZ) TO service_role;

CREATE OR REPLACE FUNCTION public.evaluate_pickup_abandonment(p_now TIMESTAMPTZ DEFAULT now(), p_days INTEGER DEFAULT 20)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r RECORD;
  v_abandoned INTEGER := 0;
BEGIN
  IF p_days IS NULL OR p_days < 1 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;
  FOR r IN
    SELECT s.id, s.account_id, s.order_id, s.destination_episode, s.identifier_version, s.destination_entered_at
      FROM public.order_shipments s
      JOIN public.order_shipment_settings st ON st.account_id = s.account_id AND st.shalom_tracking_enabled
      JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
     WHERE s.tracking_state IN ('active', 'requires_attention') AND s.logistic_status = 'at_destination' AND s.pickup_state IN ('waiting_pickup', 'alerted_15d')
       AND s.suspended_at IS NULL -- H1
       AND s.destination_entered_at IS NOT NULL
       AND (p_now AT TIME ZONE 'America/Lima')::date >= (s.destination_entered_at AT TIME ZONE 'America/Lima')::date + p_days
     ORDER BY s.destination_entered_at, s.id
       FOR UPDATE OF s SKIP LOCKED
  LOOP
    UPDATE public.order_shipments SET pickup_state = 'abandoned', pickup_state_at = p_now, pickup_abandoned_at = p_now WHERE id = r.id;
    v_abandoned := v_abandoned + 1;
    PERFORM public.order_shipments_log(r.account_id, r.order_id, 'pickup_abandoned', 'at_destination', 'at_destination', r.identifier_version, NULL, 'system',
      jsonb_build_object('episode', r.destination_episode, 'days', p_days, 'entered_at', r.destination_entered_at, 'abandoned_at', p_now));
  END LOOP;
  RETURN jsonb_build_object('abandoned', v_abandoned);
END;
$$;
ALTER FUNCTION public.evaluate_pickup_abandonment(TIMESTAMPTZ, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.evaluate_pickup_abandonment(TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.evaluate_pickup_abandonment(TIMESTAMPTZ, INTEGER) TO service_role;

-- 3c. ONE definition of "this guide belongs to another order", shared by the automatic and the manual registration (OBS03) -------------------
CREATE OR REPLACE FUNCTION public.order_shipments_guide_in_use(p_account UUID, p_order UUID, p_number TEXT, p_code TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
      SELECT 1 FROM public.order_shipments x
       WHERE x.account_id = p_account AND x.tracking_number = p_number AND x.tracking_code = p_code AND x.order_id <> p_order
         AND x.tracking_state <> 'stopped'
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = x.order_id AND c.account_id = p_account)
    ) OR EXISTS (
      SELECT 1 FROM public.order_documents o
        JOIN public.order_logistics l ON l.voucher_document_id = o.id AND l.account_id = o.account_id
       WHERE o.account_id = p_account AND o.kind = 'voucher' AND o.status = 'validated' AND o.order_id <> p_order
         AND btrim(o.reviewed_data ->> 'shalom_number') = p_number AND upper(btrim(o.reviewed_data ->> 'shalom_code')) = p_code
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = o.order_id AND c.account_id = p_account)
    )
$$;
ALTER FUNCTION public.order_shipments_guide_in_use(UUID, UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_guide_in_use(UUID, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.order_shipments_guide_lock(p_account UUID, p_number TEXT, p_code TEXT)
RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT pg_advisory_xact_lock(hashtextextended('order_shipments_guide:' || p_account::text || ':' || p_number || '|' || p_code, 0))
$$;
ALTER FUNCTION public.order_shipments_guide_lock(UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_guide_lock(UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- every writer of a guide (register_order_shipment, correct_order_shipment_identifier, the automation) passes here; only with the account's switch ON
CREATE OR REPLACE FUNCTION public.order_shipments_unique_guide()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.tracking_number, NEW.tracking_code) IS NOT DISTINCT FROM (OLD.tracking_number, OLD.tracking_code) THEN
    RETURN NEW;
  END IF;
  IF NOT public.order_shipments_auto_register_enabled(NEW.account_id) THEN
    RETURN NEW;
  END IF;
  PERFORM public.order_shipments_guide_lock(NEW.account_id, NEW.tracking_number, NEW.tracking_code);
  IF public.order_shipments_guide_in_use(NEW.account_id, NEW.order_id, NEW.tracking_number, NEW.tracking_code) THEN
    RAISE EXCEPTION 'guide_in_use' USING ERRCODE = '23505';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_shipments_unique_guide() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_unique_guide() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS order_shipments_zz_unique_guide ON public.order_shipments;
CREATE TRIGGER order_shipments_zz_unique_guide BEFORE INSERT OR UPDATE OF tracking_number, tracking_code ON public.order_shipments
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_unique_guide();

-- 4. Classification: what would happen to ONE order. Read only (the dry run of the reconciliation is exactly this) ----------------------------
--    p_historical adds the two exclusions that only make sense for old data: hidden by an operator from the list, and a second voucher still waiting for
--    review with a DIFFERENT guide (nobody chooses between two vouchers arbitrarily).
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
  SELECT * INTO g FROM public.order_shipments_voucher_guide(d.reviewed_data);
  v_out := jsonb_build_object('document_id', d.id, 'logistics_status', v_status, 'number', g.guide_number, 'code', g.guide_code);

  IF NOT COALESCE((SELECT i.logistics_mvp_enabled FROM public.order_integration_settings i WHERE i.account_id = p_account), FALSE)
     OR NOT COALESCE((SELECT t.shalom_tracking_enabled FROM public.order_shipment_settings t WHERE t.account_id = p_account), FALSE) THEN
    RETURN v_out || jsonb_build_object('outcome', 'account_disabled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'cancelled');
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
ALTER FUNCTION public.order_shipments_classify_voucher(UUID, UUID, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_classify_voucher(UUID, UUID, BOOLEAN) FROM PUBLIC, anon, authenticated, service_role;

-- 5. THE single idempotent operation that reconciles a validated voucher with the tracking record ---------------------------------------------
CREATE OR REPLACE FUNCTION public.order_shipments_apply_voucher(p_account UUID, p_order UUID, p_actor UUID, p_historical BOOLEAN, p_now TIMESTAMPTZ)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name TEXT;
  v_guide TEXT;
  c JSONB;
  r JSONB;
  v_outcome TEXT;
  v_number TEXT;
  v_code TEXT;
BEGIN
  IF NOT public.order_shipments_auto_register_enabled(p_account) THEN
    RETURN jsonb_build_object('outcome', 'auto_register_disabled');
  END IF;
  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_shipments_lock(p_order);
  -- two orders carrying the same guide are serialized; the classification below runs AFTER the lock, so it sees whatever the other one committed
  c := public.order_shipments_classify_voucher(p_account, p_order, p_historical);
  v_guide := COALESCE(c ->> 'number', '') || '|' || COALESCE(c ->> 'code', '');
  IF v_guide <> '|' THEN
    PERFORM public.order_shipments_guide_lock(p_account, c ->> 'number', c ->> 'code');
    c := public.order_shipments_classify_voucher(p_account, p_order, p_historical);
  END IF;
  v_outcome := c ->> 'outcome';
  v_number := c ->> 'number';
  v_code := c ->> 'code';

  IF v_outcome = 'eligible_register' THEN
    v_name := public.order_shipments_actor(p_account, p_actor, FALSE);
    INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_source, next_poll_at, created_by)
    VALUES (p_order, p_account, v_number, v_code, 'voucher_auto', p_now, p_actor);
    PERFORM public.order_shipments_log(p_account, p_order, 'shipment_registered', NULL, NULL, 1, p_actor, v_name,
      jsonb_build_object('source', 'voucher_auto', 'document_id', c ->> 'document_id', 'reconciliation', p_historical,
                         'number', public.order_shipments_mask(v_number), 'code', public.order_shipments_mask(v_code),
                         'hash', left(md5(v_number || '|' || v_code), 12)));
    v_outcome := 'registered';
  ELSIF v_outcome = 'eligible_correct' THEN
    -- the existing correction: version + 1 (answers in flight for the old guide are ignored), tracking restarts, audited old/new masked
    r := public.correct_order_shipment_identifier(p_account, p_actor, p_order, v_number, v_code, (c ->> 'identifier_version')::integer, p_now);
    IF (r ->> 'ok') IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'shipment_correction_failed:%', r ->> 'reason' USING ERRCODE = '55000';
    END IF;
    UPDATE public.order_shipments SET identifier_source = 'voucher_auto' WHERE order_id = p_order AND account_id = p_account;
    v_outcome := 'corrected';
  ELSIF v_outcome IN ('identifiers_missing', 'identifiers_invalid', 'identifier_conflict', 'guide_in_use', 'tracking_closed', 'finalized',
                      'manually_delivered', 'voucher_conflict') THEN
    SELECT p.full_name INTO v_name FROM public.profiles p WHERE p.user_id = p_actor AND p.account_id = p_account;
    PERFORM public.order_shipments_log(p_account, p_order, 'auto_registration_skipped', NULL, NULL, (c ->> 'identifier_version')::integer, p_actor, v_name,
      jsonb_build_object('reason', v_outcome, 'document_id', c ->> 'document_id', 'reconciliation', p_historical));
  END IF;
  -- OBS01: a LIVE voucher that contradicts the active guide and cannot replace it questions that guide; a voucher that agrees again releases it.
  -- The historical reconciliation only reports: it never suspends what is already running.
  IF NOT p_historical AND v_outcome IN ('identifier_conflict', 'guide_in_use') THEN
    UPDATE public.order_shipments SET suspended_at = p_now, suspended_reason = 'voucher_contradiction', suspended_document_id = (c ->> 'document_id')::uuid
     WHERE order_id = p_order AND account_id = p_account AND tracking_state IN ('active', 'requires_attention')
       AND (suspended_at IS NULL OR suspended_reason <> 'voucher_contradiction');
  ELSIF NOT p_historical AND v_outcome = 'already_tracked' THEN
    UPDATE public.order_shipments SET suspended_at = NULL, suspended_reason = NULL, suspended_document_id = NULL, next_poll_at = CASE WHEN tracking_state = 'active' THEN p_now END
     WHERE order_id = p_order AND account_id = p_account AND suspended_reason = 'voucher_contradiction';
  END IF;
  RETURN c || jsonb_build_object('outcome', v_outcome);
END;
$$;
ALTER FUNCTION public.order_shipments_apply_voucher(UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_apply_voucher(UUID, UUID, UUID, BOOLEAN, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;

-- 6. Every validation path --------------------------------------------------------------------------------------------------------------------
-- BEFORE: take the payments lock ahead of the row / foreign-key locks of the write (cancellation takes payments lock -> order row).
CREATE OR REPLACE FUNCTION public.order_logistics_voucher_tracking_lock()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.voucher_document_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.voucher_document_id IS DISTINCT FROM OLD.voucher_document_id)
     AND public.order_shipments_auto_register_enabled(NEW.account_id) THEN
    PERFORM public.order_payments_lock(NEW.order_id);
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_logistics_voucher_tracking_lock() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_logistics_voucher_tracking_lock() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.order_logistics_voucher_tracking()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.voucher_document_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.voucher_document_id IS DISTINCT FROM OLD.voucher_document_id)
     AND public.order_shipments_auto_register_enabled(NEW.account_id) THEN
    PERFORM public.order_shipments_apply_voucher(NEW.account_id, NEW.order_id, NEW.validated_by, FALSE, now());
  END IF;
  RETURN NULL;
END;
$$;
ALTER FUNCTION public.order_logistics_voucher_tracking() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_logistics_voucher_tracking() FROM PUBLIC, anon, authenticated, service_role;

-- the name sorts BEFORE order_cancelled_guard on purpose (triggers fire alphabetically): the cancellation check then runs after the lock, with a fresh view
DROP TRIGGER IF EXISTS order_aa_voucher_tracking_lock ON public.order_logistics;
CREATE TRIGGER order_aa_voucher_tracking_lock BEFORE INSERT OR UPDATE OF voucher_document_id ON public.order_logistics
  FOR EACH ROW EXECUTE FUNCTION public.order_logistics_voucher_tracking_lock();
DROP TRIGGER IF EXISTS order_logistics_voucher_tracking ON public.order_logistics;
CREATE TRIGGER order_logistics_voucher_tracking AFTER INSERT OR UPDATE OF voucher_document_id ON public.order_logistics
  FOR EACH ROW EXECUTE FUNCTION public.order_logistics_voucher_tracking();

-- 7. Historical reconciliation: dry run by default, batched by order id, supervisor of the account only ---------------------------------------
CREATE OR REPLACE FUNCTION public.reconcile_shalom_voucher_shipments(
  p_account UUID, p_actor UUID, p_apply BOOLEAN DEFAULT FALSE, p_limit INTEGER DEFAULT 25, p_after_order UUID DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r RECORD;
  c JSONB;
  v_items JSONB := '[]'::jsonb;
  v_counts JSONB := '{}'::jsonb;
  v_outcome TEXT;
  v_error TEXT;
  v_last UUID;
  v_seen INTEGER := 0;
  v_cutoff TIMESTAMPTZ;
BEGIN
  IF p_apply IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles p
                  WHERE p.user_id = p_actor AND p.account_id = p_account AND p.operational_role = 'supervisor' AND p.account_role IN ('owner', 'admin', 'agent')) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p_apply THEN
    PERFORM public.order_shipments_actor(p_account, p_actor, TRUE);
    IF NOT public.order_shipments_auto_register_enabled(p_account) THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'auto_register_disabled');
    END IF;
  END IF;
  SELECT i.confirmed_orders_visible_from INTO v_cutoff FROM public.order_integration_settings i WHERE i.account_id = p_account;

  FOR r IN
    SELECT l.order_id, o.confirmed_at FROM public.order_logistics l
      JOIN public.order_confirmations o ON o.id = l.order_id AND o.account_id = l.account_id
     WHERE l.account_id = p_account AND l.voucher_document_id IS NOT NULL AND (p_after_order IS NULL OR l.order_id > p_after_order)
     ORDER BY l.order_id
     LIMIT p_limit
  LOOP
    v_error := NULL;
    BEGIN
      IF p_apply THEN
        PERFORM public.order_logistics_lock(r.order_id);
        c := public.order_shipments_apply_voucher(p_account, r.order_id, p_actor, TRUE, p_now);
      ELSE
        c := public.order_shipments_classify_voucher(p_account, r.order_id, TRUE);
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_error := SQLSTATE;
      c := jsonb_build_object('outcome', 'error');
    END;
    v_outcome := c ->> 'outcome';
    v_counts := jsonb_set(v_counts, ARRAY[v_outcome], to_jsonb(COALESCE((v_counts ->> v_outcome)::integer, 0) + 1), TRUE);
    v_items := v_items || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'order_id', r.order_id, 'outcome', v_outcome, 'document_id', c ->> 'document_id', 'logistics_status', c ->> 'logistics_status',
      'number', public.order_shipments_mask(NULLIF(c ->> 'number', '')), 'code', public.order_shipments_mask(NULLIF(c ->> 'code', '')),
      'before_list_cutoff', CASE WHEN v_cutoff IS NOT NULL AND r.confirmed_at < v_cutoff THEN TRUE END,
      'error_sqlstate', v_error)));
    v_last := r.order_id;
    v_seen := v_seen + 1;
  END LOOP;

  RETURN jsonb_build_object('ok', TRUE, 'applied', p_apply, 'processed', v_seen, 'counts', v_counts, 'items', v_items,
                            'next_after', CASE WHEN v_seen = p_limit THEN v_last END);
END;
$$;
ALTER FUNCTION public.reconcile_shalom_voucher_shipments(UUID, UUID, BOOLEAN, INTEGER, UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reconcile_shalom_voucher_shipments(UUID, UUID, BOOLEAN, INTEGER, UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_shalom_voucher_shipments(UUID, UUID, BOOLEAN, INTEGER, UUID, TIMESTAMPTZ) TO service_role;

-- 8. What the operator sees (OBS02): why a validated voucher is NOT in tracking. Read only, same access rule as the tracking panel --------------
CREATE OR REPLACE FUNCTION public.order_voucher_tracking_pending(p_account_id UUID, p_order UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE c JSONB;
BEGIN
  IF NOT COALESCE(public.order_shipments_access(p_account_id), FALSE) OR NOT public.order_shipments_auto_register_enabled(p_account_id)
     OR EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = p_order AND s.account_id = p_account_id) THEN
    RETURN jsonb_build_object('pending', FALSE);
  END IF;
  c := public.order_shipments_classify_voucher(p_account_id, p_order, FALSE);
  IF (c ->> 'outcome') IN ('identifiers_missing', 'identifiers_invalid', 'guide_in_use', 'eligible_register') THEN
    RETURN jsonb_build_object('pending', TRUE, 'reason', c ->> 'outcome');
  END IF;
  RETURN jsonb_build_object('pending', FALSE);
END;
$$;
ALTER FUNCTION public.order_voucher_tracking_pending(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_voucher_tracking_pending(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.order_voucher_tracking_pending(UUID, UUID) TO authenticated, service_role;
