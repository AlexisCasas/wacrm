-- Behaviour test for 20270107000000_logistics_engine_runner (Fase 3 · F3-01B: simulation and controlled execution of AUD-01, 03, 07, 08, 14).
-- Disposable database with ALL migrations applied. One transaction that ends in ROLLBACK, synthetic data only.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);
CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'eng-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_payment_settings (account_id, order_payments_enabled, balance_trusted_since) VALUES (pg_temp.uid('acc'), TRUE, '2026-06-01T00:00:00Z');
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
  UPDATE shalom_provider_circuit SET mode = 'normal', reason = NULL, level = 0, recovery_stage = 0, next_probe_ms = NULL,
         owner_token = NULL, lease_until = NULL, attempt_budget = 0, attempts = 0 WHERE id = 1;
END $$;

CREATE FUNCTION pg_temp.mk_order(p_key text, p_dni text DEFAULT '12345678', p_confirmed timestamptz DEFAULT '2026-07-01T00:00:00Z', p_acc text DEFAULT 'acc')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid();
        v_user uuid := pg_temp.uid(CASE WHEN p_acc = 'acc' THEN 'sup' ELSE 'foreign' END);
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, v_user, pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'ENG ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, v_user, pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, dni, phone, product, quantity, price, destination, department, seller_name,
                                   confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'ENG ' || p_key, p_dni, '900000000', 'Prod', 1, 10, 'Lima', 'Lima', 'Seller', 'Seller', 'ENG-' || p_key, 'held', p_confirmed);
  INSERT INTO ids VALUES (p_key, v_order);
END $$;
CREATE FUNCTION pg_temp.mk_shipment(p_order text, p_logistic text, p_state text, p_success timestamptz, p_number text DEFAULT NULL,
                                    p_kind text DEFAULT NULL, p_code text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, last_success_at, last_error_kind, last_error_code,
                               destination_episode, destination_entered_at, created_by, created_at)
  VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), COALESCE(p_number, (10000000 + floor(random() * 8e7)::bigint)::text), 'AB12', p_logistic, p_state, p_success, p_kind, p_code,
          CASE WHEN p_logistic = 'at_destination' THEN 1 ELSE 0 END, CASE WHEN p_logistic = 'at_destination' THEN '2026-07-02T00:00:00Z'::timestamptz END,
          pg_temp.uid('sup'), '2026-07-02T00:00:00Z')
$$;
CREATE FUNCTION pg_temp.svc(p_sql text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  SET LOCAL ROLE service_role;
  BEGIN EXECUTE p_sql INTO r;
  EXCEPTION WHEN OTHERS THEN r := jsonb_build_object('err', SQLSTATE);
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
  BEGIN EXECUTE p_sql INTO r;
  EXCEPTION WHEN OTHERS THEN r := 'ERR:' || SQLSTATE;
  END;
  RESET ROLE;
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_documents x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_financials x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_logistics x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x)))
$$;

CREATE FUNCTION pg_temp.mk_voucher(p_key text, p_order text, p_ocr text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_doc uuid := gen_random_uuid();
BEGIN
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash,
                               source, uploaded_by, version, ocr_status, ocr_attempts, created_at)
    VALUES (v_doc, pg_temp.uid('acc'), CASE WHEN p_order IS NOT NULL THEN pg_temp.uid(p_order) END, 'voucher', 'pending_review',
            CASE WHEN p_order IS NULL THEN 'pending' ELSE 'manual' END, 'ENG-' || p_key,
            'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10,
            encode(sha256(convert_to(p_key, 'UTF8')), 'hex'), 'upload', pg_temp.uid('sup'), CASE WHEN p_order IS NOT NULL THEN 1 END, p_ocr, 1, '2026-07-01T00:00:00Z');
  INSERT INTO ids VALUES (p_key, v_doc);
END $$;

-- one open case for each of the five detectors
DO $$
BEGIN
  PERFORM pg_temp.mk_order('o3');
  PERFORM pg_temp.mk_order('o7');
  PERFORM pg_temp.mk_order('o8');
  PERFORM pg_temp.mk_order('o14');
  PERFORM pg_temp.mk_voucher('d1', NULL, 'done');
  PERFORM pg_temp.mk_voucher('d3', 'o3', 'failed');
  PERFORM pg_temp.mk_shipment('o7', 'at_origin', 'active', '2026-07-02T00:00:00Z');
  INSERT INTO order_shipment_voucher_messages (account_id, order_id, identifier_version, status) VALUES (pg_temp.uid('acc'), pg_temp.uid('o7'), 1, 'failed');
  PERFORM pg_temp.mk_shipment('o8', NULL, 'requires_attention', NULL, NULL, 'order', 'not_found');
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o14'), pg_temp.uid('acc'), '2026-07-03T00:00:00Z', 'synthetic');
END $$;

CREATE FUNCTION pg_temp.sim(p_type text, p_acc text DEFAULT 'acc') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT simulate_logistics_engine_detection(%L, %L, 20)', pg_temp.uid(p_acc), p_type))
$$;
CREATE FUNCTION pg_temp.tick(p_type text, p_now timestamptz) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT run_logistics_policy_rule_scheduled(%L, %L, %L)', pg_temp.uid('acc'), p_type, p_now))
$$;
CREATE FUNCTION pg_temp.due(p_now timestamptz) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(type_code, ',' ORDER BY type_code), '') FROM logistics_policy_due_runs(100, p_now) WHERE account_id = pg_temp.uid('acc')
$$;
-- other suites of the same CI job leave committed rows of their own: every count here is about this test's two accounts
CREATE FUNCTION pg_temp.traces() RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(',', (SELECT count(*) FROM logistics_incidents WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))), (SELECT count(*) FROM logistics_incident_detections WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))),
                        (SELECT count(*) FROM logistics_incident_events WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))), (SELECT count(*) FROM logistics_policy_runs WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))),
                        (SELECT count(*) FROM logistics_policy_runner_state WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))))
$$;

-- ---------------- 1. everything is off, and the simulation still answers without writing ----------------
SELECT pg_temp.expect('nothing is switched on by the migration',
  concat_ws(',', (SELECT count(*) FROM logistics_incident_rules WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb')) AND enabled), (SELECT count(*) FROM logistics_policy_runner_accounts WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb')))), '0,0');
SELECT pg_temp.expect('without settings nothing is eligible and the simulation says why: ' || t,
  concat_ws(',', pg_temp.sim(t) ->> 'would_create', pg_temp.sim(t) -> 'blockers' ? 'disabled', pg_temp.sim(t) -> 'blockers' ? 'detect_from_required',
            (pg_temp.sim(t) ->> 'before_detect_from')::int > 0), '0,t,t,t')
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) VALUES (pg_temp.uid('acc'), TRUE, '2026-01-01T00:00:00Z');
SELECT pg_temp.expect('one case would be opened by each detector: ' || t, concat_ws(',', pg_temp.sim(t) ->> 'would_create', pg_temp.sim(t) ->> 'blockers'), '1,[]')
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('a voucher without order is named by its document',
  concat_ws(',', pg_temp.sim('AUD-01') -> 'sample' -> 0 ->> 'order_id' IS NULL, (pg_temp.sim('AUD-01') -> 'sample' -> 0 ->> 'subject_id')::uuid = pg_temp.uid('d1')), 't,t');
SELECT pg_temp.expect('simulating wrote nothing', pg_temp.traces(), '0,0,0,0,0');
SELECT pg_temp.expect('another account sees nothing of it', pg_temp.sim(t, 'accb') ->> 'would_create', '0')
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('a policy code is not an engine code', pg_temp.sim('AUD-05') ->> 'reason', 'invalid_request');
SELECT pg_temp.expect('a person cannot call the simulation',
  pg_temp.run('sup', format('SELECT simulate_logistics_engine_detection(%L, ''AUD-01'')::text', pg_temp.uid('acc'))), 'ERR:42501');

-- ---------------- 2. controlled execution: three switches, all off by default ----------------
INSERT INTO logistics_incident_rules (account_id, type_code, enabled) SELECT pg_temp.uid('acc'), t, TRUE FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('rules on, runner off: nothing is due', pg_temp.due('2026-08-01T00:00:00Z'), '');
SELECT pg_temp.expect('and a direct tick refuses', pg_temp.tick('AUD-14', '2026-08-01T00:00:00Z') ->> 'reason', 'runner_disabled');
INSERT INTO logistics_policy_runner_accounts (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
SELECT pg_temp.expect('the runner of the policy rules does not start the older detectors', pg_temp.due('2026-08-01T00:00:00Z'), '');
SELECT pg_temp.expect('nor does a direct tick', pg_temp.tick('AUD-14', '2026-08-01T00:00:00Z') ->> 'reason', 'runner_disabled');
UPDATE logistics_policy_runner_accounts SET engine_rules_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('with the engine switch the five are due', pg_temp.due('2026-08-01T00:00:00Z'), 'AUD-01,AUD-03,AUD-07,AUD-08,AUD-14');

-- ---------------- 3. what runs is what was simulated, once ----------------
SELECT pg_temp.expect('the run opens exactly what the simulation said: ' || t, pg_temp.tick(t, '2026-08-01T00:00:00Z') ->> 'created', '1')
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('five incidents, all in this account',
  (SELECT concat_ws(',', count(*), count(*) FILTER (WHERE account_id = pg_temp.uid('acc'))) FROM logistics_incidents WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))), '5,5');
SELECT pg_temp.expect('the same moment again is not due', pg_temp.tick('AUD-14', '2026-08-01T00:00:00Z') ->> 'reason', 'not_due');
SELECT pg_temp.expect('a later run creates nothing more: ' || t, pg_temp.tick(t, '2026-08-02T00:00:00Z') ->> 'created', '0')
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('the simulation now says they are tracked: ' || t,
  concat_ws(',', pg_temp.sim(t) ->> 'would_create', pg_temp.sim(t) ->> 'already_tracked'), '0,1')
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('only the runs that changed something are logged', (SELECT count(*)::text FROM logistics_policy_runs WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))), '5');

-- ---------------- 4. a condition that goes away: simulation and run agree ----------------
UPDATE order_shipments SET tracking_state = 'active', last_error_kind = NULL, last_error_code = NULL WHERE order_id = pg_temp.uid('o8');
SELECT pg_temp.expect('the simulation announces the clearance', pg_temp.sim('AUD-08') ->> 'would_clear', '1');
SELECT pg_temp.expect('the run clears the same', pg_temp.tick('AUD-08', '2026-08-03T00:00:00Z') ->> 'cleared', '1');

-- ---------------- 5. limits ----------------
SELECT pg_temp.mk_order('o14b');
INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o14b'), pg_temp.uid('acc'), '2026-07-03T00:00:00Z', 'synthetic');
SELECT pg_temp.mk_order('o14c');
INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o14c'), pg_temp.uid('acc'), '2026-07-03T00:00:00Z', 'synthetic');
UPDATE logistics_policy_runner_accounts SET per_rule_limit = 1 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('the batch limit applies and says there is more',
  (SELECT concat_ws(',', r ->> 'created', r ->> 'has_more') FROM pg_temp.tick('AUD-14', '2026-08-04T00:00:00Z') r), '1,true');
SELECT pg_temp.expect('the rest follows at the next tick', pg_temp.tick('AUD-14', '2026-08-04T00:00:00Z') ->> 'created', '1');

-- ---------------- 6. no side effects ----------------
-- (the fixtures of sections 4 and 5 added business rows on purpose; compare around one more full round)
CREATE TEMP TABLE before_round AS SELECT pg_temp.business() AS fingerprint;
SELECT pg_temp.tick(t, '2026-08-10T00:00:00Z'), pg_temp.sim(t) FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('detecting and simulating change no order, payment, document or shipment', pg_temp.business(), (SELECT fingerprint FROM before_round));

SELECT 'LOGISTICS_ENGINE_RUNNER=PASS checks=' || n FROM counted;
ROLLBACK;
