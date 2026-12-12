-- F3-02 tray next to what the production line already does: the Shalom day-20 condition (pickup_state = 'abandoned', shown as
-- "En abandono") and the administrative closure (LOGISTICS-CLOSE-01). Neither is changed by the tray, and neither removes a case:
-- only a case resolved in the tray ("Atendido/Solucionado") leaves the active list. Synthetic data, disposable database, ROLLBACK.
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

-- Two parcels at destination (D+20 and D+30), each with a voucher validated through the real review function.
DO $$
DECLARE
  v_kind TEXT; v_days INTEGER; v_order UUID; v_contact UUID; v_conv UUID; v_doc UUID; v_raw TEXT; v_poll JSONB; n INTEGER := 0;
BEGIN
  FOR v_kind, v_days IN SELECT * FROM (VALUES ('d20', 20), ('d30', 30)) AS t(kind, age) LOOP
    n := n + 1;
    v_order := gen_random_uuid(); v_contact := gen_random_uuid(); v_conv := gen_random_uuid(); v_doc := gen_random_uuid();
    v_raw := ((now() AT TIME ZONE 'America/Lima')::date - v_days)::text || ' 09:00:09';
    INSERT INTO public.contacts (id, user_id, account_id, phone, name)
      VALUES (v_contact, pg_temp.id('sup'), pg_temp.id('acc'), '5199966000' || n, 'CO synthetic');
    INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.id('sup'), pg_temp.id('acc'), v_contact);
    INSERT INTO public.order_confirmations
      (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      VALUES (v_order, pg_temp.id('acc'), v_conv, 'Cliente ' || v_kind, '900000000', 'Producto sintetico', 1, 10, 'Agencia ' || v_kind,
              'Vendedor', 'Vendedor', 'CO-' || v_kind, 'held');
    INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
      VALUES (v_doc, pg_temp.id('acc'), v_order, 'voucher', 'pending_review', 'direct', 'CO-v-' || v_kind,
              'account-' || pg_temp.id('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10,
              encode(sha256(convert_to('co-' || v_kind, 'UTF8')), 'hex'), 'upload', pg_temp.id('sup'));
    PERFORM public.review_order_document(pg_temp.id('acc'), pg_temp.id('sup'), v_doc, 'validate', NULL,
      jsonb_build_object('amount', '10.00', 'operation', 'CO-OP-' || n));
    INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
      VALUES (v_order, pg_temp.id('acc'), '7654321' || n, 'CD34', pg_temp.id('sup'))
      ON CONFLICT DO NOTHING;
    v_poll := public.apply_shipment_poll(
      pg_temp.id('acc'), v_order, NULL, 1, now() - interval '2 seconds', now() - interval '2 seconds', 'cron', 'ok', 200, 10,
      'at_destination', jsonb_build_object('destino_fecha', v_raw), 'h', v_raw::timestamp AT TIME ZONE 'America/Lima',
      NULL, FALSE, NULL, now());
    PERFORM pg_temp.expect(v_poll ->> 'applied' = 'true', 'arrival ' || v_kind);
    INSERT INTO co_ids VALUES (v_kind, v_order);
  END LOOP;
END $$;

-- The production day-20 rule marks BOTH as Shalom 'abandoned'; the tray keeps its own commercial stages over the same parcels.
SELECT pg_temp.expect((public.evaluate_pickup_abandonment(now()) ->> 'abandoned')::int = 2, 'shalom day-20 rule');
CREATE TEMP TABLE co_before AS SELECT pg_temp.shalom_state() AS shalom;
SELECT pg_temp.expect((SELECT shalom = 'd20:at_destination:active:abandoned,d30:at_destination:active:abandoned' FROM co_before), 'shalom state: ' || pg_temp.shalom_state());
SELECT pg_temp.expect(pg_temp.names('review_offer') = 'd20', 'D+20 is En evaluacion de oferta while Shalom says abandoned: ' || pg_temp.names('review_offer'));
SELECT pg_temp.expect(pg_temp.names('abandonment_review') = 'd30', 'D+30: ' || pg_temp.names('abandonment_review'));

-- This file also runs on a production-line database WITHOUT the SHALOM-LOAD-01 migration, so every expectation that depends on the closure stopping tracking is conditional.
CREATE FUNCTION pg_temp.stops() RETURNS boolean LANGUAGE sql AS $$ SELECT to_regprocedure('public.order_admin_closure_stop_tracking()') IS NOT NULL $$;
-- d30 gets a case BEFORE the closure. SHALOM-LOAD-01: closing an order stops its tracking, and a stopped guide leaves the day-20/30 detection (outcome 'closed'),
-- so d20 (no case) leaves the tray at the closure while d30 stays through its own case.
SELECT pg_temp.expect((public.open_non_pickup_case(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('d30'), 'seguimiento') ->> 'ok')::boolean, 'open d30');
SELECT pg_temp.expect((public.close_order_administratively(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id(k)) ->> 'changed')::boolean, 'close ' || k)
  FROM unnest(ARRAY['d20', 'd30']) k;
SELECT pg_temp.expect((SELECT count(*) = 2 FROM public.order_admin_closures WHERE account_id = pg_temp.id('acc')), 'two closures');
SELECT pg_temp.expect(pg_temp.names('active') = CASE WHEN pg_temp.stops() THEN 'd30' ELSE 'd20,d30' END, 'closure keeps the case, drops the uncased closed order: ' || pg_temp.names('active'));
SELECT pg_temp.expect(pg_temp.shalom_state() = CASE WHEN pg_temp.stops() THEN 'd20:at_destination:stopped:abandoned,d30:at_destination:stopped:abandoned' ELSE 'd20:at_destination:active:abandoned,d30:at_destination:active:abandoned' END, 'closure stopped both guides: ' || pg_temp.shalom_state());
SELECT pg_temp.expect(pg_temp.names('active') = CASE WHEN pg_temp.stops() THEN 'd30' ELSE 'd20,d30' END, 'd30 still active through its case: ' || pg_temp.names('active'));

-- Only the tray's own resolution removes a case from the active list.
SELECT pg_temp.expect(
  public.apply_non_pickup_case_action(pg_temp.id('acc'), pg_temp.id('logi'), c.id, 'co-resolve-0001', c.row_version, 'resolve', 'atendido', NULL)
    ->> 'status' = 'resolved', 'resolve d30')
  FROM public.non_pickup_cases c WHERE c.order_id = pg_temp.id('d30');
SELECT pg_temp.expect(pg_temp.names('active') = CASE WHEN pg_temp.stops() THEN '' ELSE 'd20' END, 'only resolved leaves: ' || pg_temp.names('active'));
SELECT pg_temp.expect(pg_temp.names('resolved') = 'd30', 'history keeps it');

-- The only change to the production state is the tracking stop caused by the closure.
SELECT pg_temp.expect(pg_temp.shalom_state() = CASE WHEN pg_temp.stops() THEN 'd20:at_destination:stopped:abandoned,d30:at_destination:stopped:abandoned' ELSE (SELECT shalom FROM co_before) END, 'only the closure changed the shalom state: ' || pg_temp.shalom_state());

ROLLBACK;
SELECT 'F3_NR_PROD_LINE_COEXISTENCE_PASS' AS result;
