-- D+16 (F3-02A), D+20 / D+30 (tray) and the production Shalom day-20 rule over the same arrival dates. Synthetic data, disposable database, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE co_ids (k TEXT PRIMARY KEY, v UUID NOT NULL);
CREATE FUNCTION pg_temp.id(name TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT v FROM co_ids WHERE k = name $$;
CREATE FUNCTION pg_temp.expect(ok BOOLEAN, label TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'CO check failed: %', label; END IF;
END $$;
CREATE FUNCTION pg_temp.names(f TEXT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(k.k, ',' ORDER BY k.k), '')
    FROM public.list_non_pickup_tracking(pg_temp.id('acc'), pg_temp.id('logi'), f) r JOIN co_ids k ON k.v = r.order_id
$$;
CREATE FUNCTION pg_temp.shalom_state() RETURNS TEXT LANGUAGE sql AS $$
  SELECT string_agg(k.k || ':' || s.logistic_status || ':' || s.tracking_state || ':' || s.pickup_state, ',' ORDER BY k.k)
    FROM public.order_shipments s JOIN co_ids k ON k.v = s.order_id
$$;

DO $$
DECLARE k TEXT; u UUID;
BEGIN
  FOREACH k IN ARRAY ARRAY['sup', 'logi'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'co-' || k || '@example.invalid');
    INSERT INTO co_ids VALUES (k, u);
  END LOOP;
  INSERT INTO co_ids SELECT 'acc', account_id FROM public.profiles WHERE user_id = pg_temp.id('sup');
  UPDATE public.profiles SET account_id = pg_temp.id('acc'), account_role = 'agent' WHERE user_id = pg_temp.id('logi');
  UPDATE public.profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.id('logi');
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id = pg_temp.id('sup');
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    VALUES (pg_temp.id('acc'), TRUE, TRUE) ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (pg_temp.id('acc'), TRUE)
    ON CONFLICT (account_id) DO UPDATE SET shalom_tracking_enabled = TRUE;
  INSERT INTO public.non_pickup_case_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE);
END $$;

-- One parcel per age. 'dNN' arrive the way Shalom sends them today (local date and time, stored as Lima). 'legacy19' is a date-only value stored as
-- midnight UTC, the shape of rows written before SHALOM-FIX-A.
DO $$
DECLARE
  v_kind TEXT; v_days INTEGER; v_order UUID; v_contact UUID; v_conv UUID; v_day DATE; v_raw TEXT; v_entered TIMESTAMPTZ; v_poll JSONB; n INTEGER := 0;
BEGIN
  FOR v_kind, v_days IN SELECT * FROM (VALUES ('d15', 15), ('d16', 16), ('d19', 19), ('d20', 20), ('d29', 29), ('d30', 30), ('legacy19', 19)) AS t(kind, age) LOOP
    n := n + 1;
    v_order := gen_random_uuid(); v_contact := gen_random_uuid(); v_conv := gen_random_uuid();
    v_day := (now() AT TIME ZONE 'America/Lima')::date - v_days;
    IF v_kind = 'legacy19' THEN
      v_raw := v_day::text; v_entered := v_day::timestamp AT TIME ZONE 'UTC';
    ELSE
      v_raw := v_day::text || ' 09:00:09'; v_entered := v_raw::timestamp AT TIME ZONE 'America/Lima';
    END IF;
    INSERT INTO public.contacts (id, user_id, account_id, phone, name)
      VALUES (v_contact, pg_temp.id('sup'), pg_temp.id('acc'), '5199955000' || n, 'DAY synthetic');
    INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.id('sup'), pg_temp.id('acc'), v_contact);
    INSERT INTO public.order_confirmations
      (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      VALUES (v_order, pg_temp.id('acc'), v_conv, 'Cliente ' || v_kind, '900000000', 'Producto sintetico', 1, 10, 'Agencia', 'Vendedor', 'Vendedor', 'DAY-' || v_kind, 'held');
    INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
      VALUES (v_order, pg_temp.id('acc'), '8765432' || n, 'EF56', pg_temp.id('sup'));
    v_poll := public.apply_shipment_poll(
      pg_temp.id('acc'), v_order, NULL, 1, now() - interval '2 seconds', now() - interval '2 seconds', 'cron', 'ok', 200, 10,
      'at_destination', jsonb_build_object('destino_fecha', v_raw), 'h', v_entered, NULL, FALSE, NULL, now());
    PERFORM pg_temp.expect(v_poll ->> 'applied' = 'true', 'arrival ' || v_kind);
    INSERT INTO co_ids VALUES (v_kind, v_order);
  END LOOP;
END $$;

CREATE FUNCTION pg_temp.outcome(f_outcome TEXT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(k.k, ',' ORDER BY k.k), '')
    FROM public.shalom_no_pickup_evaluate(pg_temp.id('acc'), 16, now()) e JOIN co_ids k ON k.v = e.order_id WHERE e.outcome = f_outcome
$$;
CREATE FUNCTION pg_temp.abandoned() RETURNS TEXT LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(k.k, ',' ORDER BY k.k), '')
    FROM public.order_shipments s JOIN co_ids k ON k.v = s.order_id WHERE s.pickup_state = 'abandoned'
$$;

-- D+16 (F3-02A) counts Lima calendar days from the arrival date Shalom gave.
SELECT pg_temp.expect(pg_temp.outcome('not_due') = 'd15', 'D+16 not due: ' || pg_temp.outcome('not_due'));
SELECT pg_temp.expect(pg_temp.outcome('eligible') = 'd16,d19,d20,d29,d30,legacy19', 'D+16 eligible: ' || pg_temp.outcome('eligible'));
-- D+20 / D+30 (tray) use that same date.
SELECT pg_temp.expect(pg_temp.names('review_offer') = 'd20,d29', 'D+20: ' || pg_temp.names('review_offer'));
SELECT pg_temp.expect(pg_temp.names('abandonment_review') = 'd30', 'D+30: ' || pg_temp.names('abandonment_review'));

-- The production day-20 rule is not touched; it agrees with D+20 on every parcel dated the current way.
SELECT public.evaluate_pickup_abandonment(now());
-- KNOWN, left as is: a legacy midnight-UTC row falls on the previous Lima day for the production rule, so it says abandoned one day before the tray.
SELECT pg_temp.expect(pg_temp.abandoned() = 'd20,d29,d30,legacy19', 'production day-20 rule: ' || pg_temp.abandoned());

ROLLBACK;
SELECT 'F3_NR_DAY_BOUNDARIES_PASS' AS result;
