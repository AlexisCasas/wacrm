-- Behaviour test for 20261211000000_shalom_no_pickup_detection (Fase 3 · F3-02A). Run from the repository root against a database with ALL
-- migrations applied:   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/shalom-no-pickup-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only. The clock is always explicit.
--
-- Calendar used below (America/Lima = UTC-5): first arrival D = 2026-07-02; D+15 = 07-17 (existing alert); D+16 = 07-18 (due).
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'np-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  -- the account first, the operational area in a later statement (a move clears it)
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
END $$;

-- ---------------- fixtures ----------------
CREATE FUNCTION pg_temp.mk_order(p_key text, p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid(p_user), pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'NP ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid(p_user), pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'NP ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'NP-' || p_key, 'held', '2026-06-01T00:00:00Z');
  INSERT INTO ids VALUES (p_key, v_order);
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
    VALUES (v_order, pg_temp.uid(p_acc), '12345678', 'AB12', pg_temp.uid(p_user));
END $$;

-- One Shalom answer applied through the REAL function the poller uses. p_dest is what the application parsed; p_raw->>'destino_fecha' the text
-- received. A date without explicit raw stands for the usual ISO text with zone.
CREATE FUNCTION pg_temp.poll(p_key text, p_at timestamptz, p_status text, p_dest timestamptz DEFAULT NULL, p_raw jsonb DEFAULT '{}'::jsonb,
                             p_outcome text DEFAULT 'ok', p_acc text DEFAULT 'acc') RETURNS void LANGUAGE plpgsql AS $$
DECLARE j jsonb; v_version int;
BEGIN
  SELECT identifier_version INTO v_version FROM order_shipments WHERE order_id = pg_temp.uid(p_key);
  IF p_dest IS NOT NULL AND p_raw = '{}'::jsonb THEN
    p_raw := jsonb_build_object('destino_fecha', to_char(p_dest AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
  END IF;
  j := public.apply_shipment_poll(pg_temp.uid(p_acc), pg_temp.uid(p_key), NULL, v_version, p_at, p_at, 'cron', p_outcome,
                                  CASE WHEN p_outcome = 'ok' THEN 200 END, 10, CASE WHEN p_outcome = 'ok' THEN p_status END, p_raw, 'h',
                                  p_dest, NULL, FALSE, NULL, p_at);
  IF (j->>'applied') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL fixture: poll of % not applied: %', p_key, j; END IF;
END $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

CREATE FUNCTION pg_temp.svc(p_sql text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  SET LOCAL ROLE service_role;
  BEGIN
    EXECUTE p_sql INTO r;
  EXCEPTION WHEN OTHERS THEN
    r := jsonb_build_object('err', SQLSTATE || ':' || SQLERRM);
  END;
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.run(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_caller); r text;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    EXECUTE p_sql INTO r;
  EXCEPTION WHEN OTHERS THEN
    r := 'ERR:' || SQLSTATE;
  END;
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.own(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; RETURN n::text;
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERR:' || SQLSTATE;
END $$;

-- Everything the detector may only READ, including every channel that could reach a person or a customer.
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_financials x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_logistics x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_alerts x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_voucher_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_arrivals x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_customer_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x)))
$$;

-- One run as the backend; fails the test if any source row, alert, message or notification changed.
CREATE FUNCTION pg_temp.detect(p_now timestamptz, p_limit int DEFAULT 100, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.run_shalom_no_pickup_detection(%L,%s,%L)', pg_temp.uid(p_acc), p_limit, p_now));
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: detection changed a source row or created a communication'; END IF;
  IF j ? 'err' THEN RETURN 'ERR:' || (j->>'err'); END IF;
  IF (j->>'ok') = 'false' THEN RETURN 'no:' || (j->>'reason'); END IF;
  RETURN format('d=%s back=%s x=%s ic=%s il=%s more=%s', j->>'detected', j->>'returned', j->>'cleared', j->>'incidents_created', j->>'incidents_linked', j->>'has_more');
END $$;

CREATE FUNCTION pg_temp.outcome(p_key text, p_now timestamptz) RETURNS text LANGUAGE sql AS $$
  SELECT outcome FROM public.shalom_no_pickup_evaluate(pg_temp.uid('acc'), 16, p_now) WHERE order_id = pg_temp.uid(p_key)
$$;
CREATE FUNCTION pg_temp.arrivals(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(identifier_version || ':' || COALESCE(arrival_date::text, '-') || ':' || date_basis || ':' || captured_by, ',' ORDER BY identifier_version)
    FROM order_shipment_arrivals WHERE order_id = pg_temp.uid(p_key)
$$;
CREATE FUNCTION pg_temp.det(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(identifier_version || ':' || arrival_date || ':' || due_date || ':' || COALESCE(cleared_reason, 'open'), ',' ORDER BY identifier_version)
    FROM shalom_no_pickup_detections WHERE order_id = pg_temp.uid(p_key)
$$;
CREATE FUNCTION pg_temp.incidents(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT count(*) || ':' || COALESCE(min(status), '-') FROM logistics_incidents WHERE type_code = 'AUD-10' AND subject_id = pg_temp.uid(p_key)
$$;

DO $$
DECLARE
  k text; r jsonb; v_inc uuid; v_alerts text; v_notes text; v_row text;
  v_all text[] := ARRAY['o_main','o_pick','o_cancel','o_manual','o_corr','o_late','o_dateonly','o_amb','o_err','o_multi','o_two','o_regress','o_old','o_noarr',
                         'o_fix','o_offset','o_slash','o_local','o_bad','o_impossible'];
BEGIN
  FOREACH k IN ARRAY v_all LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('o_b', 'accb', 'foreign');

  -- ---------------- first arrival ----------------
  FOREACH k IN ARRAY ARRAY['o_main','o_pick','o_cancel','o_manual','o_corr','o_amb','o_err','o_multi','o_two','o_regress'] LOOP
    PERFORM pg_temp.poll(k, '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
  END LOOP;
  PERFORM pg_temp.poll('o_late', '2026-07-02T15:00:00Z', 'at_destination');
  PERFORM pg_temp.poll('o_dateonly', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T00:00:00Z', '{"destino_fecha":"2026-07-02"}');
  PERFORM pg_temp.poll('o_old', '2026-07-02T15:00:00Z', 'at_destination', '2026-06-20T15:00:00Z');
  PERFORM pg_temp.poll('o_noarr', '2026-07-02T15:00:00Z', 'in_transit');
  PERFORM pg_temp.poll('o_b', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z', '{}', 'ok', 'accb');
  -- an offset: 2 July at 22:00 in Lima is already 3 July in UTC
  PERFORM pg_temp.poll('o_offset', '2026-07-03T15:00:00Z', 'at_destination', '2026-07-03T03:00:00Z', '{"destino_fecha":"2026-07-02T22:00:00-05:00"}');
  -- what Date.parse makes of texts that are not unambiguous (the application stores the instant, the database refuses to trust it)
  PERFORM pg_temp.poll('o_slash', '2026-07-02T15:00:00Z', 'at_destination', '2026-05-07T00:00:00Z', '{"destino_fecha":"05/07/2026"}');
  PERFORM pg_temp.poll('o_local', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T12:00:00Z', '{"destino_fecha":"2026-07-02 10:00:00"}');
  PERFORM pg_temp.poll('o_bad', '2026-07-02T15:00:00Z', 'at_destination', NULL, '{"destino_fecha":"13/07/2026"}');
  -- a text with the right shape and an impossible date: the cast fails inside the trigger and the Shalom answer is still applied
  PERFORM pg_temp.poll('o_impossible', '2026-07-02T15:00:00Z', 'at_destination', '2026-03-02T00:00:00Z', '{"destino_fecha":"2026-02-30"}');
  -- a guide corrected BEFORE anything arrived
  PERFORM pg_temp.poll('o_fix', '2026-07-01T15:00:00Z', 'in_transit');
  r := public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_fix'), '12345678', 'CD34', NULL, '2026-07-01T16:00:00Z');
  PERFORM pg_temp.poll('o_fix', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');

  PERFORM pg_temp.expect('ISO with zone', pg_temp.arrivals('o_main'), '1:2026-07-02:zoned_timestamp:trigger');
  PERFORM pg_temp.expect('the offset is applied: Lima day', pg_temp.arrivals('o_offset'), '1:2026-07-02:zoned_timestamp:trigger');
  PERFORM pg_temp.expect('calendar date: the written day', pg_temp.arrivals('o_dateonly'), '1:2026-07-02:calendar_date:trigger');
  PERFORM pg_temp.expect('no Shalom date: the observation is kept for audit', pg_temp.arrivals('o_late'), '1:2026-07-02:first_observation:trigger');
  PERFORM pg_temp.expect('05/07/2026 gives no day', pg_temp.arrivals('o_slash'), '1:-:unrecognized:trigger');
  PERFORM pg_temp.expect('local text that does not match the stored instant', pg_temp.arrivals('o_local'), '1:-:unrecognized:trigger');
  -- the instant must match the text, as Lima time (current parser) or UTC (rows stored before SHALOM-FIX-A)
  PERFORM pg_temp.expect('the form Shalom sends, read as Peru time', (SELECT date_basis || ':' || arrival_date FROM shalom_arrival_basis('2026-07-02T09:00:09-05:00', 'shalom', '2026-07-02 09:00:09')), 'local_timestamp:2026-07-02');
  PERFORM pg_temp.expect('a late hour keeps the written day', (SELECT date_basis || ':' || arrival_date FROM shalom_arrival_basis('2026-07-02T23:30:00-05:00', 'shalom', '2026-07-02 23:30:00')), 'local_timestamp:2026-07-02');
  PERFORM pg_temp.expect('date only, Lima midnight', (SELECT date_basis FROM shalom_arrival_basis('2026-07-02T05:00:00Z', 'shalom', '2026-07-02')), 'calendar_date');
  PERFORM pg_temp.expect('an instant that does not match the text', (SELECT date_basis FROM shalom_arrival_basis('2026-07-02T12:00:00Z', 'shalom', '2026-07-02 09:00:09')), 'unrecognized');
  PERFORM pg_temp.expect('an unreadable text is not turned into an observation', pg_temp.arrivals('o_bad'), '1:-:unrecognized:trigger');
  PERFORM pg_temp.expect('an impossible date gives no day', pg_temp.arrivals('o_impossible'), '1:-:unrecognized:trigger');
  PERFORM pg_temp.expect('and does not break the Shalom answer', (SELECT logistic_status FROM order_shipments WHERE order_id = pg_temp.uid('o_impossible')), 'at_destination');
  PERFORM pg_temp.expect('the received text is kept', (SELECT date_raw FROM order_shipment_arrivals WHERE order_id = pg_temp.uid('o_slash')), '05/07/2026');
  PERFORM pg_temp.expect('never at destination: no arrival', COALESCE(pg_temp.arrivals('o_noarr'), 'none'), 'none');
  PERFORM pg_temp.expect('corrected before arriving: its own arrival', pg_temp.arrivals('o_fix'), '2:2026-07-02:zoned_timestamp:trigger');

  -- repeated answers, a regression and direct rewrites of the shipment never touch the first arrival row
  SELECT ctid::text || '/' || xmin::text INTO v_row FROM order_shipment_arrivals WHERE order_id = pg_temp.uid('o_multi');
  PERFORM pg_temp.poll('o_multi', '2026-07-03T15:00:00Z', 'at_destination', '2026-07-09T15:00:00Z');
  PERFORM pg_temp.poll('o_multi', '2026-07-04T15:00:00Z', 'at_destination', '2026-07-10T15:00:00Z');
  UPDATE order_shipments SET destination_entered_at = '2026-07-09T15:00:00Z' WHERE order_id = pg_temp.uid('o_multi');
  UPDATE order_shipments SET destination_entered_at = '2026-07-02T15:00:00Z' WHERE order_id = pg_temp.uid('o_multi');
  PERFORM pg_temp.expect('several updates: one arrival, the first', pg_temp.arrivals('o_multi'), '1:2026-07-02:zoned_timestamp:trigger');
  PERFORM pg_temp.expect('and the row was never rewritten', (SELECT ctid::text || '/' || xmin::text FROM order_shipment_arrivals WHERE order_id = pg_temp.uid('o_multi')), v_row);
  PERFORM pg_temp.poll('o_regress', '2026-07-03T15:00:00Z', 'in_transit');
  PERFORM pg_temp.expect('a regression is ignored', (SELECT logistic_status FROM order_shipments WHERE order_id = pg_temp.uid('o_regress')), 'at_destination');
  PERFORM pg_temp.expect('and does not move the arrival', pg_temp.arrivals('o_regress'), '1:2026-07-02:zoned_timestamp:trigger');

  -- ---------------- everything off by default ----------------
  PERFORM pg_temp.expect('no settings: nothing runs', pg_temp.detect('2026-08-01T12:00:00Z'), 'no:disabled');
  INSERT INTO shalom_no_pickup_settings (account_id) VALUES (pg_temp.uid('acc'));
  PERFORM pg_temp.expect('switched off by default', pg_temp.detect('2026-08-01T12:00:00Z'), 'no:disabled');
  PERFORM pg_temp.expect('incidents off by default', (SELECT open_incidents::text FROM shalom_no_pickup_settings WHERE account_id = pg_temp.uid('acc')), 'false');
  UPDATE shalom_no_pickup_settings SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('no day criterion set: nothing runs', pg_temp.detect('2026-08-01T12:00:00Z'), 'no:criterion_not_approved');
  PERFORM pg_temp.expect('D+15 cannot be configured', pg_temp.own(format('update shalom_no_pickup_settings set due_offset_days = 15 where account_id = %L', pg_temp.uid('acc'))), 'ERR:23514');
  UPDATE shalom_no_pickup_settings SET due_offset_days = 16 WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('the history window must be chosen', pg_temp.detect('2026-08-01T12:00:00Z'), 'no:detect_from_required');
  UPDATE shalom_no_pickup_settings SET detect_from = '2026-07-01T00:00:00Z' WHERE account_id = pg_temp.uid('acc');
  UPDATE order_shipment_settings SET shalom_tracking_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('Shalom tracking off: source disabled', pg_temp.detect('2026-08-01T12:00:00Z'), 'no:source_disabled');
  UPDATE order_shipment_settings SET shalom_tracking_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('the limit is bounded', pg_temp.detect('2026-08-01T12:00:00Z', 0), 'ERR:22023:invalid_request');
  PERFORM pg_temp.expect('nothing detected so far', (SELECT count(*)::text FROM shalom_no_pickup_detections WHERE account_id = pg_temp.uid('acc')), '0');

  -- ---------------- before the term, day 15, day 16 ----------------
  PERFORM pg_temp.expect('before the term', pg_temp.outcome('o_main', '2026-07-10T12:00:00Z'), 'not_due');
  PERFORM pg_temp.expect('before the term: nothing detected', pg_temp.detect('2026-07-10T12:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');

  -- day 15: the EXISTING alert and pickup condition act, as the cron does today
  PERFORM public.evaluate_destination_alerts('2026-07-17T17:00:00Z', 15);
  PERFORM public.evaluate_pickup_day15('2026-07-17T17:00:00Z', 15);
  PERFORM pg_temp.expect('existing alert fires on D+15', (SELECT due_date::text FROM order_shipment_alerts WHERE order_id = pg_temp.uid('o_main')), '2026-07-17');
  PERFORM pg_temp.expect('KNOWN: the existing alert reads a date without time one day earlier', (SELECT due_date::text FROM order_shipment_alerts WHERE order_id = pg_temp.uid('o_dateonly')), '2026-07-16');
  FOREACH k IN ARRAY ARRAY['o_main','o_late','o_dateonly','o_multi','o_two','o_regress','o_old','o_pick','o_cancel','o_manual','o_corr','o_amb','o_err',
                           'o_fix','o_offset','o_slash','o_local','o_bad','o_impossible'] LOOP
    PERFORM pg_temp.poll(k, '2026-07-17T17:30:00Z', 'at_destination');
  END LOOP;
  PERFORM pg_temp.expect('day 15: not eligible', pg_temp.outcome('o_main', '2026-07-17T18:00:00Z'), 'not_due');
  PERFORM pg_temp.expect('the evaluation answers nothing for another criterion', (SELECT count(*)::text FROM public.shalom_no_pickup_evaluate(pg_temp.uid('acc'), 15, '2026-07-17T18:00:00Z')), '0');
  PERFORM pg_temp.expect('day 15: nothing detected', pg_temp.detect('2026-07-17T18:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');
  PERFORM pg_temp.expect('last second of day 15 in Lima', pg_temp.outcome('o_main', '2026-07-18T04:59:59Z'), 'not_due');
  PERFORM pg_temp.expect('first second of day 16: due, but Shalom has not answered today', pg_temp.outcome('o_main', '2026-07-18T05:00:00Z'), 'awaiting_confirmation');

  -- ---------------- what happened on day 16 ----------------
  FOREACH k IN ARRAY ARRAY['o_main','o_late','o_dateonly','o_multi','o_two','o_regress','o_old','o_cancel','o_manual','o_corr',
                           'o_fix','o_offset','o_slash','o_local','o_bad','o_impossible'] LOOP
    PERFORM pg_temp.poll(k, '2026-07-18T13:00:00Z', 'at_destination');
  END LOOP;
  PERFORM pg_temp.poll('o_pick', '2026-07-18T13:00:00Z', 'delivered');
  PERFORM pg_temp.poll('o_amb', '2026-07-18T13:00:00Z', 'at_destination', NULL, '{"entregado":"[obj]"}');
  PERFORM pg_temp.poll('o_err', '2026-07-18T13:00:00Z', NULL, NULL, '{}', 'timeout');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel'), 'synthetic', pg_temp.uid('sup'), 'synthetic', 0, FALSE);
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o_manual'), pg_temp.uid('acc'), '2026-07-18T13:00:00Z', 'synthetic');
  r := public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_corr'), '87654321', 'ZZ99', NULL, '2026-07-18T13:30:00Z');
  PERFORM pg_temp.expect('guide corrected', r->>'changed', 'true');
  PERFORM pg_temp.expect('the correction erased the date on the shipment', (SELECT COALESCE(destination_entered_at::text, 'erased') FROM order_shipments WHERE order_id = pg_temp.uid('o_corr')), 'erased');
  PERFORM pg_temp.expect('but the arrival of the first guide survives', pg_temp.arrivals('o_corr'), '1:2026-07-02:zoned_timestamp:trigger');
  -- the guide entered after the arrival reaches destination: correction or new shipment, the data cannot tell
  PERFORM pg_temp.poll('o_corr', '2026-07-18T13:45:00Z', 'at_destination', '2026-07-18T13:40:00Z');
  PERFORM pg_temp.expect('both guides keep their evidence', pg_temp.arrivals('o_corr'), '1:2026-07-02:zoned_timestamp:trigger,2:2026-07-18:zoned_timestamp:trigger');

  PERFORM pg_temp.expect('day 16: eligible', pg_temp.outcome('o_main', '2026-07-18T14:00:00Z'), 'eligible');
  PERFORM pg_temp.expect('observed only: never eligible', pg_temp.outcome('o_late', '2026-07-18T14:00:00Z'), 'no_reliable_date');
  PERFORM pg_temp.expect('observed only: not later either', pg_temp.outcome('o_late', '2026-09-30T14:00:00Z'), 'no_reliable_date');
  PERFORM pg_temp.expect('after day 16: still eligible', pg_temp.outcome('o_main', '2026-07-25T14:00:00Z'), 'eligible');
  PERFORM pg_temp.expect('picked up at Shalom', pg_temp.outcome('o_pick', '2026-07-18T14:00:00Z'), 'picked_up');
  PERFORM pg_temp.expect('delivered by hand', pg_temp.outcome('o_manual', '2026-07-18T14:00:00Z'), 'picked_up');
  PERFORM pg_temp.expect('cancelled order', pg_temp.outcome('o_cancel', '2026-07-18T14:00:00Z'), 'cancelled');
  PERFORM pg_temp.expect('guide modified after an arrival: excluded', pg_temp.outcome('o_corr', '2026-07-18T14:00:00Z'), 'guide_change_ambiguous');
  PERFORM pg_temp.expect('and stays excluded: no new term', pg_temp.outcome('o_corr', '2026-09-30T14:00:00Z'), 'guide_change_ambiguous');
  PERFORM pg_temp.expect('guide corrected before any arrival: normal term', pg_temp.outcome('o_fix', '2026-07-18T14:00:00Z'), 'eligible');
  PERFORM pg_temp.expect('offset date: eligible', pg_temp.outcome('o_offset', '2026-07-18T14:00:00Z'), 'eligible');
  PERFORM pg_temp.expect('05/07/2026: never eligible', pg_temp.outcome('o_slash', '2026-09-30T14:00:00Z'), 'no_reliable_date');
  PERFORM pg_temp.expect('mismatched local text: never eligible', pg_temp.outcome('o_local', '2026-07-18T14:00:00Z'), 'no_reliable_date');
  PERFORM pg_temp.expect('unreadable text: never eligible', pg_temp.outcome('o_bad', '2026-07-18T14:00:00Z'), 'no_reliable_date');
  PERFORM pg_temp.expect('impossible date: never eligible', pg_temp.outcome('o_impossible', '2026-07-18T14:00:00Z'), 'no_reliable_date');
  PERFORM pg_temp.expect('dated delivery without the flag: not claimed', pg_temp.outcome('o_amb', '2026-07-18T14:00:00Z'), 'delivery_ambiguous');
  PERFORM pg_temp.expect('failing tracking: not claimed', pg_temp.outcome('o_err', '2026-07-18T14:00:00Z'), 'awaiting_confirmation');
  PERFORM pg_temp.expect('never arrived', pg_temp.outcome('o_noarr', '2026-07-18T14:00:00Z'), 'not_at_destination');

  -- ---------------- detections, idempotency ----------------
  SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) INTO v_alerts FROM order_shipment_alerts x;
  SELECT count(*)::text INTO v_notes FROM notifications;
  PERFORM pg_temp.expect('bounded run says there is more', pg_temp.detect('2026-07-18T14:00:00Z', 2), 'd=2 back=0 x=0 ic=0 il=0 more=true');
  PERFORM pg_temp.expect('the rest', pg_temp.detect('2026-07-18T14:00:00Z'), 'd=5 back=0 x=0 ic=0 il=0 more=false');
  PERFORM pg_temp.expect('repeated run: nothing new', pg_temp.detect('2026-07-18T14:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');
  PERFORM pg_temp.expect('exactly the expected orders', (SELECT string_agg(m.k, ',' ORDER BY m.k) FROM shalom_no_pickup_detections d JOIN ids m ON m.v = d.order_id WHERE d.account_id = pg_temp.uid('acc')),
    'o_dateonly,o_fix,o_main,o_multi,o_offset,o_regress,o_two');
  PERFORM pg_temp.expect('detection traces arrival and due date', pg_temp.det('o_main'), '1:2026-07-02:2026-07-18:open');
  PERFORM pg_temp.expect('and the guide, masked', (SELECT guide_masked FROM shalom_no_pickup_detections WHERE order_id = pg_temp.uid('o_main')), '*****678');
  PERFORM pg_temp.expect('and references the existing alert', (SELECT (d.existing_alert_id = a.id)::text FROM shalom_no_pickup_detections d JOIN order_shipment_alerts a ON a.order_id = d.order_id WHERE d.order_id = pg_temp.uid('o_main')), 'true');
  PERFORM pg_temp.expect('the existing alerts are untouched', (SELECT (string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) = v_alerts)::text FROM order_shipment_alerts x), 'true');
  PERFORM pg_temp.expect('no new notification', (SELECT count(*)::text FROM notifications), v_notes);
  PERFORM pg_temp.expect('no incident while the switch is off', (SELECT count(*)::text FROM logistics_incidents WHERE account_id = pg_temp.uid('acc')), '0');

  -- ---------------- incidents ----------------
  UPDATE shalom_no_pickup_settings SET open_incidents = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('incident module off: detections only', pg_temp.detect('2026-07-18T14:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');
  INSERT INTO logistics_incident_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
  r := pg_temp.svc(format('select public.create_logistics_incident(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'np-manual', 'AUD-10', 'order', pg_temp.uid('o_regress')));
  PERFORM pg_temp.expect('a person already opened one', r->>'created', 'true');
  PERFORM pg_temp.expect('incidents: created and linked', pg_temp.detect('2026-07-18T14:00:00Z'), 'd=0 back=0 x=0 ic=6 il=1 more=false');
  PERFORM pg_temp.expect('once', pg_temp.detect('2026-07-18T14:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');
  PERFORM pg_temp.expect('one AUD-10 per order, the manual one reused', pg_temp.incidents('o_regress'), '1:detected');
  PERFORM pg_temp.expect('commercial area, high priority', (SELECT area || ':' || priority FROM logistics_incidents WHERE subject_id = pg_temp.uid('o_main')), 'commercial:high');
  PERFORM pg_temp.expect('evidence names the arrival and the existing alert',
    (SELECT (e.note LIKE 'guide=*****678 arrival=2026-07-02 due=2026-07-18 date_basis=zoned_timestamp alert=%')::text FROM logistics_incident_evidence e
       JOIN logistics_incidents i ON i.id = e.incident_id WHERE i.subject_id = pg_temp.uid('o_main')), 'true');

  SELECT id INTO v_inc FROM logistics_incidents WHERE type_code = 'AUD-10' AND subject_id = pg_temp.uid('o_main');
  r := pg_temp.svc(format('select public.assign_logistics_incident(%L,%L,%L,%L,1,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'np-assign', v_inc, pg_temp.uid('sup')));
  r := pg_temp.svc(format('select public.resolve_logistics_incident(%L,%L,%L,%L,2,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'np-resolve', v_inc, 'handled by a person'));
  PERFORM pg_temp.expect('a person resolves it', r->>'status', 'resolved');
  PERFORM pg_temp.expect('a later run neither reopens nor duplicates', pg_temp.detect('2026-07-25T14:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');
  PERFORM pg_temp.expect('still resolved', pg_temp.incidents('o_main'), '1:resolved');

  -- ---------------- observed only: no detection, no incident, the observation stays ----------------
  PERFORM pg_temp.poll('o_late', '2026-07-25T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
  PERFORM pg_temp.expect('a date sent later does not rewrite the first arrival', pg_temp.arrivals('o_late'), '1:2026-07-02:first_observation:trigger');
  PERFORM pg_temp.expect('nor makes it eligible', pg_temp.outcome('o_late', '2026-07-25T16:00:00Z'), 'no_reliable_date');
  PERFORM pg_temp.expect('the observed instant and its source are kept',
    (SELECT entered_source || ':' || (entered_at = '2026-07-02T15:00:00Z')::text FROM order_shipment_arrivals WHERE order_id = pg_temp.uid('o_late')), 'observed:true');
  PERFORM pg_temp.expect('observed only: no detection', COALESCE(pg_temp.det('o_late'), 'none'), 'none');
  PERFORM pg_temp.expect('observed only: no incident', pg_temp.incidents('o_late'), '0:-');
  PERFORM pg_temp.expect('an ambiguous date: no detection either', COALESCE(pg_temp.det('o_slash'), 'none'), 'none');
  PERFORM pg_temp.expect('guide changed after arriving: no detection', COALESCE(pg_temp.det('o_corr'), 'none'), 'none');

  -- ---------------- the condition ends, or becomes doubtful ----------------
  PERFORM pg_temp.poll('o_fix', '2026-07-26T13:00:00Z', 'delivered');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_multi'), 'synthetic', pg_temp.uid('sup'), 'synthetic', 0, FALSE);
  PERFORM pg_temp.poll('o_dateonly', '2026-07-26T13:00:00Z', NULL, NULL, '{}', 'timeout');
  PERFORM pg_temp.expect('picked up and cancelled are cleared; a failed query clears nothing', pg_temp.detect('2026-07-26T14:00:00Z'), 'd=0 back=0 x=2 ic=0 il=0 more=false');
  PERFORM pg_temp.expect('picked up', pg_temp.det('o_fix'), '2:2026-07-02:2026-07-18:picked_up');
  PERFORM pg_temp.expect('cancelled', pg_temp.det('o_multi'), '1:2026-07-02:2026-07-18:cancelled');
  PERFORM pg_temp.expect('doubtful stays open', pg_temp.det('o_dateonly'), '1:2026-07-02:2026-07-18:open');
  PERFORM pg_temp.expect('the incident is left to people', pg_temp.incidents('o_fix'), '1:detected');

  -- ---------------- a guide changed after the arrival: correction or new shipment, indistinguishable ----------------
  r := public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_two'), '87654321', 'ZZ99', NULL, '2026-07-27T12:00:00Z');
  PERFORM pg_temp.expect('the detection of the replaced guide is cleared', pg_temp.detect('2026-07-27T12:30:00Z'), 'd=0 back=0 x=1 ic=0 il=0 more=false');
  PERFORM pg_temp.poll('o_two', '2026-07-27T15:00:00Z', 'at_destination', '2026-07-27T15:00:00Z');
  PERFORM pg_temp.expect('each guide keeps its own evidence', pg_temp.arrivals('o_two'), '1:2026-07-02:zoned_timestamp:trigger,2:2026-07-27:zoned_timestamp:trigger');
  PERFORM pg_temp.poll('o_two', '2026-08-12T13:00:00Z', 'at_destination');
  PERFORM pg_temp.expect('no term is interpreted for it', pg_temp.outcome('o_two', '2026-08-12T14:00:00Z'), 'guide_change_ambiguous');
  PERFORM pg_temp.expect('nothing detected', pg_temp.detect('2026-08-12T14:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');
  PERFORM pg_temp.expect('the original detection is kept', pg_temp.det('o_two'), '1:2026-07-02:2026-07-18:guide_changed');
  PERFORM pg_temp.expect('the incident is left to people', pg_temp.incidents('o_two'), '1:detected');
  -- back to the first guide: still a change after an arrival
  r := public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_two'), '12345678', 'AB12', NULL, '2026-08-13T12:00:00Z');
  PERFORM pg_temp.poll('o_two', '2026-08-14T15:00:00Z', 'at_destination', '2026-08-14T15:00:00Z');
  PERFORM pg_temp.expect('going back does not restore the term', pg_temp.outcome('o_two', '2026-08-14T16:00:00Z'), 'guide_change_ambiguous');
  PERFORM pg_temp.expect('nor detects it again', pg_temp.detect('2026-08-14T16:00:00Z'), 'd=0 back=0 x=0 ic=0 il=0 more=false');

  -- ---------------- isolation and permissions ----------------
  PERFORM pg_temp.expect('other account: off, untouched', pg_temp.detect('2026-08-14T16:00:00Z', 100, 'accb'), 'no:disabled');
  PERFORM pg_temp.expect('no row of the other account anywhere', (SELECT count(*)::text FROM shalom_no_pickup_detections WHERE account_id = pg_temp.uid('accb')), '0');
  PERFORM pg_temp.expect('logistics reads detections', (SELECT (pg_temp.run('logi', 'select count(*) from shalom_no_pickup_detections')::int > 0)::text), 'true');
  PERFORM pg_temp.expect('commercial reads none', pg_temp.run('comm', 'select count(*) from shalom_no_pickup_detections'), '0');
  PERFORM pg_temp.expect('commercial reads no arrival', pg_temp.run('comm', 'select count(*) from order_shipment_arrivals'), '0');
  PERFORM pg_temp.expect('the other account sees only its own arrival', pg_temp.run('foreign', 'select count(*) from order_shipment_arrivals'), '1');
  PERFORM pg_temp.expect('and no detection of ours', pg_temp.run('foreign', 'select count(*) from shalom_no_pickup_detections'), '0');
  PERFORM pg_temp.expect('a user cannot run the detector', pg_temp.run('sup', format('select public.run_shalom_no_pickup_detection(%L)', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot call the evaluation', pg_temp.run('sup', format('select count(*) from public.shalom_no_pickup_evaluate(%L, 16)', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot switch it on', pg_temp.run('sup', 'update shalom_no_pickup_settings set enabled = true returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('the backend cannot write arrivals by hand', left(pg_temp.svc('delete from order_shipment_arrivals returning to_jsonb(id)') ->> 'err', 5), '42501');
  PERFORM pg_temp.expect('arrivals are append-only', pg_temp.own(format('update order_shipment_arrivals set arrival_date = %L where order_id = %L', '2026-01-01', pg_temp.uid('o_main'))), 'ERR:42501');
END $$;

-- ---------------- backfill: a shipment that arrived before the migration ----------------
ALTER TABLE order_shipments DISABLE TRIGGER order_shipments_capture_arrival;
SELECT pg_temp.mk_order('o_back');
SELECT pg_temp.poll('o_back', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
SELECT pg_temp.mk_order('o_back2');
SELECT pg_temp.poll('o_back2', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
SELECT pg_temp.poll('o_back2', '2026-07-03T15:00:00Z', 'at_destination');
SELECT pg_temp.expect('without a recorded arrival nothing is assumed', pg_temp.outcome('o_back', '2026-07-30T14:00:00Z'), 'no_reliable_date');
-- re-applying the migration backfills and re-enables the trigger (it must also be re-runnable)
\i supabase/migrations/20261211000000_shalom_no_pickup_detection.sql
SELECT pg_temp.expect('backfilled from the shipment, labelled', pg_temp.arrivals('o_back'), '1:2026-07-02:zoned_timestamp:backfill');
SELECT pg_temp.expect('backfill that cannot verify the text gives no day', pg_temp.arrivals('o_back2'), '1:-:unrecognized:backfill');
SELECT pg_temp.expect('backfill does not rewrite what was captured', pg_temp.arrivals('o_main'), '1:2026-07-02:zoned_timestamp:trigger');
SELECT pg_temp.expect('backfill adds nothing to a corrected order', pg_temp.arrivals('o_corr'), '1:2026-07-02:zoned_timestamp:trigger,2:2026-07-18:zoned_timestamp:trigger');

SELECT 'SHALOM_NO_PICKUP=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
