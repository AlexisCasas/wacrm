-- Historical reconciliation: suppress customer notices for the first known destination episode only.
-- Existing shipments and ordinary voucher validations keep their prior behavior.
ALTER TABLE public.order_shipments ADD COLUMN historical_first_status_pending boolean NOT NULL DEFAULT false;
ALTER TABLE public.order_shipments ADD COLUMN historical_silent_episode integer;

CREATE OR REPLACE FUNCTION public.order_shipments_mark_historical_first_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.historical_first_status_pending AND OLD.logistic_status IS NULL AND NEW.logistic_status IS NOT NULL THEN
    NEW.historical_first_status_pending := false;
    IF NEW.logistic_status = 'at_destination' THEN
      NEW.historical_silent_episode := NEW.destination_episode;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_shipments_mark_historical_first_status() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_mark_historical_first_status() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER order_shipments_historical_first_status BEFORE UPDATE OF logistic_status ON public.order_shipments
FOR EACH ROW EXECUTE FUNCTION public.order_shipments_mark_historical_first_status();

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
    INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_source, next_poll_at, created_by, historical_first_status_pending)
    VALUES (p_order, p_account, v_number, v_code, 'voucher_auto', p_now, p_actor, p_historical);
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

CREATE OR REPLACE FUNCTION public.order_shipments_arrival_message()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  st RECORD;
  v_conversation UUID;
  v_id UUID;
BEGIN
  -- only the transition INTO En destino (belt and braces: the trigger's WHEN clause says the same)
  IF NEW.logistic_status IS DISTINCT FROM 'at_destination' OR OLD.logistic_status IS NOT DISTINCT FROM 'at_destination' THEN RETURN NULL; END IF;
  IF NEW.tracking_state NOT IN ('active', 'requires_attention') OR COALESCE(NEW.destination_episode, 0) < 1 THEN RETURN NULL; END IF;

  -- Initial destination discovered during historical reconciliation is already in the past; suppress its immediate customer notice.
  IF NEW.historical_silent_episode = NEW.destination_episode THEN
    PERFORM public.order_shipments_log(NEW.account_id, NEW.order_id, 'destination_customer_message_skipped', NULL, 'at_destination', NEW.identifier_version, NULL, 'system',
      jsonb_build_object('episode', NEW.destination_episode, 'kind', 'destination_arrival_customer', 'reason', 'historical_initial_destination'));
    RETURN NULL;
  END IF;

  -- INERT unless every switch is ON for this account: nothing is created otherwise (no ledger row, no event).
  SELECT s.arrival_message_template_name AS tname, s.arrival_message_template_language AS tlang, s.arrival_message_template_params AS tparams
    INTO st
    FROM public.order_shipment_settings s
    JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
   WHERE s.account_id = NEW.account_id AND s.shalom_tracking_enabled AND s.destination_customer_message_enabled;
  IF NOT FOUND OR st.tname IS NULL OR st.tlang IS NULL THEN RETURN NULL; END IF;

  SELECT o.conversation_id INTO v_conversation FROM public.order_confirmations o WHERE o.id = NEW.order_id AND o.account_id = NEW.account_id;

  INSERT INTO public.order_shipment_messages (account_id, order_id, destination_episode, kind, status, conversation_id, template_name, template_language, template_params, next_attempt_at)
  VALUES (NEW.account_id, NEW.order_id, NEW.destination_episode, 'destination_arrival_customer', 'pending', v_conversation, st.tname, st.tlang, st.tparams, now())
  ON CONFLICT (order_id, destination_episode, kind) DO NOTHING
  RETURNING id INTO v_id;

  IF v_id IS NOT NULL THEN
    PERFORM public.order_shipments_log(NEW.account_id, NEW.order_id, 'destination_arrival_message_due', NULL, 'at_destination', NEW.identifier_version, NULL, 'system',
      jsonb_build_object('episode', NEW.destination_episode, 'message_id', v_id, 'kind', 'destination_arrival_customer'));
  END IF;
  RETURN NULL;
END;
$$;
ALTER FUNCTION public.order_shipments_arrival_message() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_arrival_message() FROM PUBLIC, anon, authenticated, service_role;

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
       AND s.historical_silent_episode IS DISTINCT FROM s.destination_episode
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

-- Explicit allowlist: the supervisor chooses each order. No implicit account-wide batch.
CREATE OR REPLACE FUNCTION public.reconcile_shalom_historical_selected(
  p_account uuid, p_actor uuid, p_orders uuid[], p_apply boolean DEFAULT false, p_now timestamptz DEFAULT now()
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_order uuid; v_result jsonb; v_items jsonb := '[]'::jsonb; v_error text;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_orders IS NULL OR p_apply IS NULL OR p_now IS NULL
     OR cardinality(p_orders) < 1 OR cardinality(p_orders) > 5
     OR array_position(p_orders, NULL) IS NOT NULL
     OR (SELECT count(DISTINCT id) FROM unnest(p_orders) AS u(id)) <> cardinality(p_orders) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_actor AND p.account_id = p_account
    AND p.operational_role = 'supervisor' AND p.account_role IN ('owner', 'admin', 'agent')) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p_apply THEN
    PERFORM public.order_shipments_actor(p_account, p_actor, TRUE);
    IF NOT public.order_shipments_auto_register_enabled(p_account) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'auto_register_disabled');
    END IF;
  END IF;
  -- Deterministic lock order avoids reverse-order deadlocks across simultaneous batches.
  FOR v_order IN SELECT id FROM unnest(p_orders) AS u(id) ORDER BY id LOOP
    v_error := NULL;
    IF NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.account_id = p_account AND l.order_id = v_order AND l.voucher_document_id IS NOT NULL) THEN
      v_result := jsonb_build_object('outcome', 'not_eligible');
    ELSE
      BEGIN
        IF p_apply THEN
          PERFORM public.order_logistics_lock(v_order);
          v_result := public.order_shipments_apply_voucher(p_account, v_order, p_actor, true, p_now);
        ELSE
          v_result := public.order_shipments_classify_voucher(p_account, v_order, true);
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_error := SQLSTATE;
        v_result := jsonb_build_object('outcome', 'error');
      END;
    END IF;
    v_items := v_items || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'order_id', v_order, 'outcome', v_result ->> 'outcome',
      'number', public.order_shipments_mask(NULLIF(v_result ->> 'number', '')),
      'code', public.order_shipments_mask(NULLIF(v_result ->> 'code', '')),
      'document_id', v_result ->> 'document_id', 'error_sqlstate', v_error)));
  END LOOP;
  RETURN jsonb_build_object('ok', true, 'applied', p_apply, 'items', v_items);
END;
$$;
ALTER FUNCTION public.reconcile_shalom_historical_selected(uuid, uuid, uuid[], boolean, timestamptz) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reconcile_shalom_historical_selected(uuid, uuid, uuid[], boolean, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_shalom_historical_selected(uuid, uuid, uuid[], boolean, timestamptz) TO service_role;
