-- Behaviour test for the ISOLATION of the F3-02A arrival capture (docs/operations/LOGISTICS-F3-02A-CAPTURE-ISOLATION-DESIGN.md, cases T1-T8, T10, T11).
-- Run against a database with ALL migrations applied:   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/shalom-arrival-capture-isolation-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only.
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


CREATE FUNCTION pg_temp.arr(p_key text) RETURNS integer LANGUAGE sql AS $$ SELECT count(*)::int FROM order_shipment_arrivals WHERE order_id = pg_temp.uid(p_key) $$;
CREATE FUNCTION pg_temp.fails(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(sqlstate, ','), '-') FROM order_shipment_arrival_capture_failures WHERE order_id = pg_temp.uid(p_key) $$;
CREATE FUNCTION pg_temp.ship(p_key text) RETURNS text LANGUAGE sql AS $$ SELECT COALESCE(logistic_status, 'none') FROM order_shipments WHERE order_id = pg_temp.uid(p_key) $$;
-- a poll that is expected to ABORT: returns the SQLSTATE, and the sub-transaction rolls everything of that poll back
CREATE FUNCTION pg_temp.poll_aborts(p_key text, p_dest timestamptz, p_raw jsonb) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.poll(p_key, '2026-07-02T15:00:00Z', 'at_destination', p_dest, p_raw);
  RETURN 'no_error';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

SELECT pg_temp.expect('detector is OFF in this test (no settings row)', (SELECT count(*)::text FROM shalom_no_pickup_settings), '0');

-- T1 happy path: one arrival, no failure, status applied
SELECT pg_temp.mk_order('o1');
SELECT pg_temp.poll('o1', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
SELECT pg_temp.expect('T1 one arrival captured by the trigger', pg_temp.arr('o1') || ':' || pg_temp.fails('o1') || ':' || pg_temp.ship('o1'), '1:-:at_destination');
-- T2 idempotent
SELECT pg_temp.poll('o1', '2026-07-03T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
SELECT pg_temp.expect('T2 a repeated answer neither duplicates nor records a failure', pg_temp.arr('o1') || ':' || pg_temp.fails('o1'), '1:-');

-- T3 a CHECK violation (23514) of the arrival insert: Shalom write survives, failure recorded, no arrival
ALTER TABLE order_shipment_arrivals ADD CONSTRAINT zz_force CHECK (date_raw IS DISTINCT FROM 'FORCE23');
SELECT pg_temp.mk_order('o3');
SELECT pg_temp.poll('o3', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z', '{"destino_fecha":"FORCE23"}');
SELECT pg_temp.expect('T3 Shalom write survives, evidence is the failure row', pg_temp.ship('o3') || ':' || pg_temp.arr('o3') || ':' || pg_temp.fails('o3'), 'at_destination:0:23514');
SELECT pg_temp.expect('T3 the failure row carries the raw text and a MASKED guide', (SELECT date_raw || ':' || (guide_masked <> '12345678')::text FROM order_shipment_arrival_capture_failures WHERE order_id = pg_temp.uid('o3')), 'FORCE23:true');
ALTER TABLE order_shipment_arrivals DROP CONSTRAINT zz_force;

-- T4 a data exception (class 22) raised by the insert is isolated the same way
CREATE FUNCTION pg_temp.boom22() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'forced' USING ERRCODE = '22012'; END $$;
CREATE TRIGGER zz_boom BEFORE INSERT ON order_shipment_arrivals FOR EACH ROW EXECUTE FUNCTION pg_temp.boom22();
SELECT pg_temp.mk_order('o4');
SELECT pg_temp.poll('o4', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
SELECT pg_temp.expect('T4 class 22 isolated and recorded', pg_temp.ship('o4') || ':' || pg_temp.arr('o4') || ':' || pg_temp.fails('o4'), 'at_destination:0:22012');
DROP TRIGGER zz_boom ON order_shipment_arrivals;

-- T6 an error that is NOT in the closed list (lock_not_available 55P03) propagates and the whole write is rolled back
CREATE FUNCTION pg_temp.boom55() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'forced' USING ERRCODE = '55P03'; END $$;
CREATE TRIGGER zz_boom BEFORE INSERT ON order_shipment_arrivals FOR EACH ROW EXECUTE FUNCTION pg_temp.boom55();
SELECT pg_temp.mk_order('o6');
SELECT pg_temp.expect('T6 55P03 propagates', pg_temp.poll_aborts('o6', '2026-07-02T15:00:00Z', '{}'::jsonb), '55P03');
SELECT pg_temp.expect('T6 nothing of the aborted write remains', pg_temp.ship('o6') || ':' || pg_temp.arr('o6') || ':' || pg_temp.fails('o6'), 'none:0:-');
DROP TRIGGER zz_boom ON order_shipment_arrivals;
-- same for 40001 (serialization)
CREATE FUNCTION pg_temp.boom40() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'forced' USING ERRCODE = '40001'; END $$;
CREATE TRIGGER zz_boom BEFORE INSERT ON order_shipment_arrivals FOR EACH ROW EXECUTE FUNCTION pg_temp.boom40();
SELECT pg_temp.expect('T6b 40001 propagates', pg_temp.poll_aborts('o6', '2026-07-02T15:00:00Z', '{}'::jsonb), '40001');
DROP TRIGGER zz_boom ON order_shipment_arrivals;

-- T5 if the failure cannot be RECORDED the whole write aborts (fail closed): no silent loss
ALTER TABLE order_shipment_arrivals ADD CONSTRAINT zz_force CHECK (date_raw IS DISTINCT FROM 'FORCE23');
ALTER TABLE order_shipment_arrival_capture_failures ADD CONSTRAINT zz_never CHECK (false) NOT VALID;
SELECT pg_temp.mk_order('o5');
SELECT pg_temp.expect('T5 recording failure aborts the write', pg_temp.poll_aborts('o5', '2026-07-02T15:00:00Z', '{"destino_fecha":"FORCE23"}'::jsonb), '23514');
SELECT pg_temp.expect('T5 nothing remains', pg_temp.ship('o5') || ':' || pg_temp.arr('o5') || ':' || pg_temp.fails('o5'), 'none:0:-');
ALTER TABLE order_shipment_arrival_capture_failures DROP CONSTRAINT zz_never;
ALTER TABLE order_shipment_arrivals DROP CONSTRAINT zz_force;

-- T7 repair: creates the missing arrivals once, a second run changes nothing
SELECT pg_temp.expect('T7 repair as the backend recovers o3 and o4', pg_temp.svc(format('select public.repair_arrival_captures(%L)', pg_temp.uid('acc')))::text, '2');
SELECT pg_temp.expect('T7 repaired arrivals are labelled', (SELECT string_agg(captured_by, ',') FROM order_shipment_arrivals WHERE order_id IN (pg_temp.uid('o3'), pg_temp.uid('o4'))), 'repair,repair');
SELECT pg_temp.expect('T7 second run is a no-op', pg_temp.svc(format('select public.repair_arrival_captures(%L)', pg_temp.uid('acc')))::text, '0');
SELECT pg_temp.expect('T7 the failure evidence is kept after repair', (SELECT count(*)::text FROM order_shipment_arrival_capture_failures), '2');

-- T8 access: the account supervisor reads the failures, another account does not, nobody but the backend repairs
SELECT pg_temp.expect('T8 supervisor sees the failures of the account', pg_temp.run('sup', 'select count(*)::text from order_shipment_arrival_capture_failures'), '2');
SELECT pg_temp.expect('T8 another account sees none', pg_temp.run('foreign', 'select count(*)::text from order_shipment_arrival_capture_failures'), '0');
SELECT pg_temp.expect('T8 authenticated cannot repair', pg_temp.run('sup', format('select public.repair_arrival_captures(%L)::text', pg_temp.uid('acc'))), 'ERR:42501');
SELECT pg_temp.expect('T8 authenticated cannot write failures', pg_temp.run('sup', format('with x as (insert into order_shipment_arrival_capture_failures (account_id, order_id, sqlstate, message) values (%L, %L, ''x'', ''x'') returning 1) select count(*)::text from x', pg_temp.uid('acc'), pg_temp.uid('o1'))), 'ERR:42501');

-- T11 re-applying the migration is a no-op for the failure evidence and the arrivals
\i supabase/migrations/20261211000000_shalom_no_pickup_detection.sql
SELECT pg_temp.expect('T11 re-applied migration keeps evidence', (SELECT count(*)::text FROM order_shipment_arrival_capture_failures) || ':' || pg_temp.arr('o3') || ':' || pg_temp.arr('o1'), '2:1:1');

SELECT 'SHALOM_ARRIVAL_CAPTURE_ISOLATION=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
