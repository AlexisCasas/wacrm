-- Behaviour test for 20270105000000_logistics_policy_detection (Fase 3 · F3-01B: AUD-04, 05, 06, 09, 11, 13).
-- Disposable database with ALL migrations applied. One transaction that ends in ROLLBACK, synthetic data only. Every number used here as a
-- deadline is a TEST value: it is not a proposal and not an approved rule.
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
    INSERT INTO auth.users (id, email) VALUES (u, 'pol-' || kk || '@example.invalid');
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

-- ---------------- fixtures ----------------
CREATE FUNCTION pg_temp.mk_order(p_key text, p_dni text DEFAULT '12345678', p_confirmed timestamptz DEFAULT '2026-07-01T00:00:00Z', p_acc text DEFAULT 'acc')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid();
        v_user uuid := pg_temp.uid(CASE WHEN p_acc = 'acc' THEN 'sup' ELSE 'foreign' END);
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, v_user, pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'POL ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, v_user, pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, dni, phone, product, quantity, price, destination, department, seller_name,
                                   confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'POL ' || p_key, p_dni, '900000000', 'Prod', 1, 10, 'Lima', 'Lima', 'Seller', 'Seller', 'POL-' || p_key, 'held', p_confirmed);
  INSERT INTO ids VALUES (p_key, v_order);
END $$;

-- a validated voucher and the order_logistics row that uses it
CREATE FUNCTION pg_temp.mk_validated(p_order text, p_validated timestamptz DEFAULT '2026-07-02T00:00:00Z', p_reviewed jsonb DEFAULT '{}'::jsonb,
                                     p_hash text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_doc uuid := gen_random_uuid();
BEGIN
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash,
                               source, uploaded_by, version, reviewed_data, validated_by, validated_at)
    VALUES (v_doc, pg_temp.uid('acc'), pg_temp.uid(p_order), 'voucher', 'validated', 'manual', 'POL-v-' || p_order,
            'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10,
            encode(sha256(convert_to(COALESCE(p_hash, p_order), 'UTF8')), 'hex'), 'upload', pg_temp.uid('sup'), 1, p_reviewed, pg_temp.uid('logi'), p_validated);
  INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at, validated_by)
    VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), 'voucher_validated', v_doc, p_validated, pg_temp.uid('logi'));
  INSERT INTO ids VALUES ('v_' || p_order, v_doc);
END $$;

CREATE FUNCTION pg_temp.mk_shipment(p_order text, p_logistic text, p_state text, p_success timestamptz, p_number text DEFAULT NULL,
                                    p_kind text DEFAULT NULL, p_code text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, last_success_at, last_error_kind, last_error_code,
                               destination_episode, destination_entered_at, created_by, created_at)
  VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), COALESCE(p_number, (10000000 + floor(random() * 8e7)::bigint)::text), 'AB12', p_logistic, p_state, p_success, p_kind, p_code,
          CASE WHEN p_logistic = 'at_destination' THEN 1 ELSE 0 END, CASE WHEN p_logistic = 'at_destination' THEN '2026-07-02T00:00:00Z'::timestamptz END,
          pg_temp.uid('sup'), '2026-07-02T00:00:00Z')
$$;

CREATE FUNCTION pg_temp.mk_payment(p_key text, p_order text, p_status text, p_registered timestamptz) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO order_payments (id, account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name, registered_at, confirmed_at, confirmed_by_name)
    VALUES (v, pg_temp.uid('acc'), pg_temp.uid(p_order), 'POL-' || p_key, 5, 'advance', p_registered, p_status, 'synthetic', p_registered,
            CASE WHEN p_status = 'confirmed' THEN p_registered END, CASE WHEN p_status = 'confirmed' THEN 'synthetic' END);
  INSERT INTO ids VALUES (p_key, v);
END $$;

-- Everything the rules may only READ.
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

CREATE FUNCTION pg_temp.own(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN EXECUTE p_sql; RETURN 'ok'; EXCEPTION WHEN OTHERS THEN RETURN 'ERR:' || SQLSTATE; END $$;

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

CREATE FUNCTION pg_temp.detect(p_type text, p_now timestamptz DEFAULT '2026-07-10T00:00:00Z') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT run_logistics_policy_detection(%L, %L, 100, %L)', pg_temp.uid('acc'), p_type, p_now))
$$;
-- keys of the fixture orders that have an ACTIVE incident of the rule
CREATE FUNCTION pg_temp.flagged(p_type text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(DISTINCT k.k, ',' ORDER BY k.k), '')
    FROM logistics_incidents i JOIN ids k ON k.v = i.order_id
   WHERE i.account_id = pg_temp.uid('acc') AND i.type_code = p_type AND i.status <> 'resolved'
$$;
CREATE FUNCTION pg_temp.present(p_type text) RETURNS text LANGUAGE sql AS $$
  SELECT count(*) FILTER (WHERE present) || '/' || count(*) FROM logistics_incident_detections WHERE account_id = pg_temp.uid('acc') AND type_code = p_type
$$;
CREATE FUNCTION pg_temp.rule(p_type text, p_hours int, p_required jsonb, p_signals text[], p_enabled boolean DEFAULT TRUE) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.own(format(
    'INSERT INTO logistics_policy_rules (account_id, type_code, enabled, threshold_hours, required_from, signals, approved_by_name, approval_reference)
     VALUES (%L, %L, %L, %L, %L, %L, ''synthetic'', ''TEST-ONLY'')
     ON CONFLICT (account_id, type_code) DO UPDATE SET enabled = EXCLUDED.enabled, threshold_hours = EXCLUDED.threshold_hours,
       required_from = EXCLUDED.required_from, signals = EXCLUDED.signals, approved_by_name = EXCLUDED.approved_by_name,
       approval_reference = EXCLUDED.approval_reference',
    pg_temp.uid('acc'), p_type, p_enabled, p_hours, p_required, p_signals))
$$;

-- ---------------- 1. nothing is on, and nothing can be switched on without a criterion and an approval ----------------
SELECT pg_temp.expect('no account has a rule', (SELECT count(*)::text FROM logistics_policy_rules), '0');
SELECT pg_temp.expect('incidents off: refused', pg_temp.detect('AUD-05') ->> 'reason', 'disabled');
INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) VALUES (pg_temp.uid('acc'), TRUE, '2026-06-01T00:00:00Z');
SELECT pg_temp.expect('no row: ' || t, pg_temp.detect(t) ->> 'reason', 'rule_disabled')
  FROM unnest(ARRAY['AUD-04','AUD-05','AUD-06','AUD-09','AUD-11','AUD-13']) t;
SELECT pg_temp.expect('the five engine rules are not accepted here', pg_temp.detect('AUD-01') ->> 'err', '22023');
SELECT pg_temp.expect('a deadline rule cannot be enabled without hours', pg_temp.rule('AUD-05', NULL, NULL, NULL), 'ERR:23514');
SELECT pg_temp.expect('zero hours is not a deadline', pg_temp.rule('AUD-06', 0, NULL, NULL), 'ERR:23514');
SELECT pg_temp.expect('AUD-04 cannot be enabled without fields', pg_temp.rule('AUD-04', NULL, NULL, NULL), 'ERR:23514');
SELECT pg_temp.expect('DNI can never be required to confirm', pg_temp.rule('AUD-04', NULL, '{"dni":"confirmed"}', NULL), 'ERR:23514');
SELECT pg_temp.expect('unknown field refused', pg_temp.rule('AUD-04', NULL, '{"phone2":"packing"}', NULL), 'ERR:23514');
SELECT pg_temp.expect('AUD-13 cannot be enabled without a signal', pg_temp.rule('AUD-13', NULL, NULL, NULL), 'ERR:23514');
SELECT pg_temp.expect('a repeated file is not an accepted signal', pg_temp.rule('AUD-13', NULL, NULL, ARRAY['same_file']), 'ERR:23514');
SELECT pg_temp.expect('no approval reference, no activation', pg_temp.own(format(
  'INSERT INTO logistics_policy_rules (account_id, type_code, enabled, threshold_hours) VALUES (%L, ''AUD-09'', TRUE, 24)', pg_temp.uid('acc'))), 'ERR:23514');
SELECT pg_temp.expect('a rule can be prepared while off', pg_temp.own(format(
  'INSERT INTO logistics_policy_rules (account_id, type_code) VALUES (%L, ''AUD-09'')', pg_temp.uid('acc'))), 'ok');
SELECT pg_temp.expect('prepared and off still refuses', pg_temp.detect('AUD-09') ->> 'reason', 'rule_disabled');

-- ---------------- 2. data ----------------
DO $$
DECLARE k text;
BEGIN
  -- AUD-05 (a confirmed order is immutable: dates are set when it is created)
  PERFORM pg_temp.mk_order('o05_young', '12345678', '2026-07-09T23:00:00Z');
  FOREACH k IN ARRAY ARRAY['o05_idle','o05_voucher','o05_ship','o05_manual','o05_paid','o05_cancel','o05_hidden'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_order('o05_history', '12345678', '2025-01-01T00:00:00Z');
  INSERT INTO order_documents (account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o05_voucher'), 'voucher', 'pending_review', 'direct', 'POL-o05', 'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/a/v.pdf',
            'v.pdf', 'application/pdf', 10, repeat('a', 64), 'upload', pg_temp.uid('sup'));
  PERFORM pg_temp.mk_shipment('o05_ship', 'at_origin', 'active', '2026-07-09T23:30:00Z');
  INSERT INTO order_tracking_modes (account_id, order_id, tracking_mode, manual_agency_name, configured_by)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o05_manual'), 'manual', 'Olva', pg_temp.uid('logi'));
  PERFORM pg_temp.mk_payment('p05', 'o05_paid', 'confirmed', '2026-07-02T00:00:00Z');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES (pg_temp.uid('acc'), pg_temp.uid('o05_cancel'), 'synthetic', pg_temp.uid('sup'), 'synthetic');
  INSERT INTO confirmed_order_list_exclusions (account_id, order_id, excluded_by) VALUES (pg_temp.uid('acc'), pg_temp.uid('o05_hidden'), pg_temp.uid('sup'));

  -- AUD-06 (o06_dup repeats the file of o06_late: an operator may allow it)
  PERFORM pg_temp.mk_order('o06_late');  PERFORM pg_temp.mk_validated('o06_late', '2026-07-02T00:00:00Z', '{}', 'same-file');
  PERFORM pg_temp.mk_order('o06_dup');   PERFORM pg_temp.mk_validated('o06_dup', '2026-07-09T23:00:00Z', '{}', 'same-file');
  PERFORM pg_temp.mk_order('o06_olva');  PERFORM pg_temp.mk_validated('o06_olva');
  INSERT INTO order_tracking_modes (account_id, order_id, tracking_mode, manual_agency_name, configured_by)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o06_olva'), 'manual', 'Olva', pg_temp.uid('logi'));
  PERFORM pg_temp.mk_order('o06_moving'); PERFORM pg_temp.mk_validated('o06_moving');
  PERFORM pg_temp.mk_shipment('o06_moving', 'in_transit', 'active', '2026-07-09T23:30:00Z');
  PERFORM pg_temp.mk_order('o06_done');  PERFORM pg_temp.mk_validated('o06_done');
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o06_done'), pg_temp.uid('acc'), '2026-07-05T00:00:00Z', 'synthetic');

  -- AUD-09
  FOREACH k IN ARRAY ARRAY['o09_stale','o09_fresh','o09_error','o09_notfound','o09_stopped','o09_delivered','o09_never'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_shipment('o09_stale', 'in_transit', 'active', '2026-07-03T00:00:00Z');
  PERFORM pg_temp.mk_shipment('o09_fresh', 'in_transit', 'active', '2026-07-09T23:30:00Z');
  PERFORM pg_temp.mk_shipment('o09_error', 'in_transit', 'requires_attention', '2026-07-03T00:00:00Z', NULL, 'integration', 'timeout');
  PERFORM pg_temp.mk_shipment('o09_notfound', NULL, 'requires_attention', NULL, NULL, 'order', 'not_found');
  PERFORM pg_temp.mk_shipment('o09_delivered', 'delivered', 'delivered', '2026-07-03T00:00:00Z');
  PERFORM pg_temp.mk_shipment('o09_never', NULL, 'active', NULL);
  PERFORM pg_temp.mk_shipment('o09_stopped', 'in_transit', 'active', '2026-07-03T00:00:00Z');
  UPDATE order_shipments SET tracking_state = 'stopped', stop_reason = 'synthetic', stopped_by = pg_temp.uid('logi'), stopped_at = '2026-07-04T00:00:00Z', next_poll_at = NULL
   WHERE order_id = pg_temp.uid('o09_stopped');

  -- AUD-11
  FOREACH k IN ARRAY ARRAY['o11_wait','o11_young','o11_ok','o11_delivered','o11_cancel'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_order('o11_untrusted', '12345678', '2026-03-01T00:00:00Z');
  PERFORM pg_temp.mk_payment('p11', 'o11_wait', 'recorded', '2026-07-02T00:00:00Z');
  PERFORM pg_temp.mk_payment('p11_young', 'o11_young', 'recorded', '2026-07-09T23:00:00Z');
  PERFORM pg_temp.mk_payment('p11_ok', 'o11_ok', 'confirmed', '2026-07-02T00:00:00Z');
  PERFORM pg_temp.mk_payment('p11_del', 'o11_delivered', 'recorded', '2026-07-02T00:00:00Z');
  PERFORM pg_temp.mk_payment('p11_can', 'o11_cancel', 'recorded', '2026-07-02T00:00:00Z');
  PERFORM pg_temp.mk_payment('p11_old', 'o11_untrusted', 'recorded', '2026-07-02T00:00:00Z');
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o11_delivered'), pg_temp.uid('acc'), '2026-07-05T00:00:00Z', 'synthetic');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES (pg_temp.uid('acc'), pg_temp.uid('o11_cancel'), 'synthetic', pg_temp.uid('sup'), 'synthetic');

  -- AUD-13
  PERFORM pg_temp.mk_order('o13_contra'); PERFORM pg_temp.mk_validated('o13_contra', '2026-07-09T23:00:00Z');
  PERFORM pg_temp.mk_shipment('o13_contra', 'at_origin', 'active', '2026-07-09T23:30:00Z');
  UPDATE order_shipments SET suspended_at = '2026-07-09T00:00:00Z', suspended_reason = 'voucher_contradiction', suspended_document_id = pg_temp.uid('v_o13_contra'), next_poll_at = NULL
   WHERE order_id = pg_temp.uid('o13_contra');
  PERFORM pg_temp.mk_order('o13_a'); PERFORM pg_temp.mk_order('o13_b');
  PERFORM pg_temp.mk_shipment('o13_a', 'at_origin', 'active', '2026-07-09T23:30:00Z', '77777777');
  PERFORM pg_temp.mk_shipment('o13_b', 'at_origin', 'active', '2026-07-09T23:30:00Z', '77777777');

  -- AUD-04: no DNI, at two different stages
  PERFORM pg_temp.mk_order('o04_confirmed', NULL);
  PERFORM pg_temp.mk_order('o04_validated', '  '); PERFORM pg_temp.mk_validated('o04_validated', '2026-07-09T23:00:00Z');
  PERFORM pg_temp.mk_order('o04_guide'); PERFORM pg_temp.mk_validated('o04_guide', '2026-07-09T23:00:00Z', '{"shalom_number":"12345678","shalom_code":"AB12"}');
  -- another account: same shape of data, never touched
  PERFORM pg_temp.mk_order('b_idle', NULL, '2026-07-01T00:00:00Z', 'accb');
END $$;

-- ---------------- simulation helpers (20270106000000) ----------------
CREATE FUNCTION pg_temp.sim(p_type text, p_hours int, p_required jsonb, p_signals text[], p_now timestamptz DEFAULT '2026-07-10T00:00:00Z',
                            p_acc text DEFAULT 'acc') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT simulate_logistics_policy_detection(%L, %L, %L, %L, %L, 100, %L)', pg_temp.uid(p_acc), p_type, p_hours, p_required, p_signals, p_now))
$$;
CREATE FUNCTION pg_temp.engine() RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws('|', (SELECT count(*) || ':' || COALESCE(sum(row_version), 0) FROM logistics_incidents), (SELECT count(*) FROM logistics_incident_events),
                   (SELECT count(*) FROM logistics_incident_evidence), (SELECT md5(COALESCE(string_agg(to_jsonb(d)::text, ',' ORDER BY d.subject_id, d.type_code, d.cause_key), '')) FROM logistics_incident_detections d))
$$;
-- the same data, simulated and then really run; the run is undone. 'ok' only if both say the same and the simulation wrote nothing.
CREATE FUNCTION pg_temp.parity(p_type text, p_hours int, p_required jsonb, p_signals text[], p_now timestamptz DEFAULT '2026-07-10T00:00:00Z')
RETURNS text LANGUAGE plpgsql AS $$
DECLARE s jsonb; r jsonb; before text; same boolean;
BEGIN
  BEGIN
    PERFORM pg_temp.rule(p_type, p_hours, p_required, p_signals);
    before := pg_temp.engine();
    s := pg_temp.sim(p_type, p_hours, p_required, p_signals, p_now);
    same := before = pg_temp.engine();
    r := pg_temp.detect(p_type, p_now);
    RAISE EXCEPTION USING ERRCODE = 'P0999';
  EXCEPTION WHEN SQLSTATE 'P0999' THEN NULL;
  END;
  IF NOT same THEN RETURN 'the simulation wrote something'; END IF;
  IF concat_ws('/', s ->> 'would_create', s ->> 'would_reopen', s ->> 'would_link', s ->> 'would_clear')
     IS DISTINCT FROM concat_ws('/', r ->> 'created', r ->> 'reopened', r ->> 'linked', r ->> 'cleared') OR s ->> 'ok' <> 'true' THEN
    RETURN 'simulation ' || s::text || ' run ' || r::text;
  END IF;
  RETURN 'ok';
END $$;
CREATE FUNCTION pg_temp.parity_all(p_now timestamptz) RETURNS TABLE (t text, verdict text) LANGUAGE sql AS $$
  VALUES ('AUD-04', pg_temp.parity('AUD-04', NULL, '{"dni":"voucher_validated","shalom_guide":"voucher_validated"}', NULL, p_now)),
         ('AUD-05', pg_temp.parity('AUD-05', 48, NULL, NULL, p_now)),
         ('AUD-06', pg_temp.parity('AUD-06', 24, NULL, NULL, p_now)),
         ('AUD-09', pg_temp.parity('AUD-09', 24, NULL, NULL, p_now)),
         ('AUD-11', pg_temp.parity('AUD-11', 24, NULL, NULL, p_now)),
         ('AUD-13', pg_temp.parity('AUD-13', NULL, NULL, ARRAY['voucher_contradiction','shared_guide'], p_now))
$$;

CREATE TEMP TABLE before_runs AS SELECT pg_temp.business() AS h;
SELECT pg_temp.expect('simulation matches the first run: ' || t, verdict, 'ok') FROM pg_temp.parity_all('2026-07-10T00:00:00Z');

-- ---------------- 3. AUD-05 ----------------
SELECT pg_temp.rule('AUD-05', 48, NULL, NULL);
SELECT pg_temp.expect('AUD-05 run', pg_temp.detect('AUD-05') ->> 'ok', 'true');
SELECT pg_temp.expect('AUD-05 flags only orders with no trace of progress', pg_temp.flagged('AUD-05'), 'o04_confirmed,o05_idle');

-- ---------------- 4. AUD-06, 09, 11, 13, 04 ----------------
SELECT pg_temp.rule('AUD-06', 24, NULL, NULL);
SELECT pg_temp.expect('AUD-06 run', pg_temp.detect('AUD-06') ->> 'ok', 'true');
SELECT pg_temp.expect('AUD-06: not other agencies, moving parcels, delivered or recent', pg_temp.flagged('AUD-06'), 'o06_late');

SELECT pg_temp.rule('AUD-09', 24, NULL, NULL);
SELECT pg_temp.expect('AUD-09 run', pg_temp.detect('AUD-09') ->> 'ok', 'true');
SELECT pg_temp.expect('AUD-09: age of the last good answer, not not-found, stopped, suspended or delivered', pg_temp.flagged('AUD-09'), 'o09_error,o09_never,o09_stale');

SELECT pg_temp.rule('AUD-11', 24, NULL, NULL);
SELECT pg_temp.expect('AUD-11 run', pg_temp.detect('AUD-11') ->> 'ok', 'true');
SELECT pg_temp.expect('AUD-11: unconfirmed payments only, delivered orders included, trusted cut-off', pg_temp.flagged('AUD-11'), 'o11_delivered,o11_wait');
SELECT pg_temp.expect('AUD-11 evidence is the payment itself',
  (SELECT count(*)::text FROM logistics_incident_evidence e JOIN logistics_incidents i ON i.id = e.incident_id
    WHERE i.order_id = pg_temp.uid('o11_wait') AND i.type_code = 'AUD-11' AND e.kind = 'payment' AND e.ref_id = pg_temp.uid('p11')), '1');

SELECT pg_temp.rule('AUD-13', NULL, NULL, ARRAY['voucher_contradiction']);
SELECT pg_temp.expect('AUD-13 run (one signal)', pg_temp.detect('AUD-13') ->> 'ok', 'true');
SELECT pg_temp.expect('AUD-13: only the approved signal; a repeated file and a manual association are not flagged', pg_temp.flagged('AUD-13'), 'o13_contra');
SELECT pg_temp.rule('AUD-13', NULL, NULL, ARRAY['voucher_contradiction','shared_guide']);
SELECT pg_temp.expect('AUD-13 second signal adds the shared guide', pg_temp.detect('AUD-13') ->> 'created', '2');
SELECT pg_temp.expect('AUD-13 both orders of a shared guide', pg_temp.flagged('AUD-13'), 'o13_a,o13_b,o13_contra');

SELECT pg_temp.rule('AUD-04', NULL, '{"dni":"voucher_validated"}', NULL);
SELECT pg_temp.expect('AUD-04 run', pg_temp.detect('AUD-04') ->> 'ok', 'true');
SELECT pg_temp.expect('AUD-04: DNI only from the approved stage, never at confirmation', pg_temp.flagged('AUD-04'), 'o04_validated');
SELECT pg_temp.rule('AUD-04', NULL, '{"dni":"voucher_validated","shalom_guide":"voucher_validated"}', NULL);
SELECT pg_temp.expect('AUD-04 guide run', pg_temp.detect('AUD-04') ->> 'ok', 'true');
SELECT pg_temp.expect('AUD-04: missing guide only on Shalom orders without one', pg_temp.flagged('AUD-04'), 'o04_validated,o06_dup,o06_late');
SELECT pg_temp.expect('AUD-04 one incident per missing field',
  (SELECT string_agg(cause_key, ',' ORDER BY cause_key) FROM logistics_incidents WHERE type_code = 'AUD-04' AND order_id = pg_temp.uid('o04_validated')), 'dni,shalom_guide');

-- ---------------- 5. read only, idempotent, isolated ----------------
SELECT pg_temp.expect('no order, document, payment, logistics, shipment, message or notification changed', pg_temp.business(), (SELECT h FROM before_runs));
SELECT pg_temp.expect('second run creates nothing: ' || t, (SELECT (r ->> 'created') || '/' || (r ->> 'reopened') || '/' || (r ->> 'linked') || '/' || (r ->> 'cleared')
         FROM pg_temp.detect(t) r), '0/0/0/0')
  FROM unnest(ARRAY['AUD-04','AUD-05','AUD-06','AUD-09','AUD-11','AUD-13']) t;
SELECT pg_temp.expect('the other account has nothing', (SELECT count(*)::text FROM logistics_incidents WHERE account_id = pg_temp.uid('accb')), '0');
SELECT pg_temp.expect('history says system and carries the approval reference',
  (SELECT count(*)::text FROM logistics_incident_events e JOIN logistics_incidents i ON i.id = e.incident_id
    WHERE i.order_id = pg_temp.uid('o05_idle') AND e.event_type = 'created' AND e.actor_role = 'system' AND e.detail ->> 'approval_reference' = 'TEST-ONLY'
      AND e.detail ->> 'threshold_hours' = '48'), '1');

-- the ledger is not rewritten on every run: only after a day
CREATE FUNCTION pg_temp.seen() RETURNS text LANGUAGE sql AS $$
  SELECT to_char(max(last_seen_at) AT TIME ZONE 'UTC', 'DD HH24') FROM logistics_incident_detections WHERE account_id = pg_temp.uid('acc') AND type_code = 'AUD-11'
$$;
SELECT pg_temp.detect('AUD-11', '2026-07-10T01:00:00Z') \g /dev/null
SELECT pg_temp.expect('an unchanged run an hour later rewrites nothing', pg_temp.seen(), '10 00');
SELECT pg_temp.detect('AUD-11', '2026-07-11T00:00:00Z') \g /dev/null
SELECT pg_temp.expect('a day later the ledger says it is still there', pg_temp.seen(), '11 00');

-- RLS: the inbox reads these tables directly
SELECT pg_temp.expect('Logistics sees the incidents', (pg_temp.run('logi', 'SELECT (count(*) > 0)::text FROM logistics_incidents WHERE type_code = ''AUD-11''')), 'true');
SELECT pg_temp.expect('another account sees none', pg_temp.run('foreign', 'SELECT count(*)::text FROM logistics_incidents'), '0');
SELECT pg_temp.expect('another account sees no criteria', pg_temp.run('foreign', 'SELECT count(*)::text FROM logistics_policy_rules'), '0');
SELECT pg_temp.expect('a person cannot change a criterion', pg_temp.run('sup', 'UPDATE logistics_policy_rules SET threshold_hours = 1 RETURNING ''x'''), 'ERR:42501');
SELECT pg_temp.expect('a person cannot run the detector', pg_temp.run('sup', format('SELECT run_logistics_policy_detection(%L, ''AUD-05'')::text', pg_temp.uid('acc'))), 'ERR:42501');
SELECT pg_temp.expect('nobody calls the candidates directly',
  pg_temp.svc(format('SELECT to_jsonb(count(*)) FROM logistics_policy_candidates(%L, ''AUD-05'', 1, NULL, NULL)', pg_temp.uid('acc'))) ->> 'err', '42501');

-- ---------------- 6. resolution, disappearance, reopening ----------------
-- a deadline change is not a solution
SELECT pg_temp.rule('AUD-05', 2000, NULL, NULL);
SELECT pg_temp.expect('raising the deadline clears nothing', pg_temp.detect('AUD-05') ->> 'cleared', '0');
SELECT pg_temp.rule('AUD-05', 48, NULL, NULL);

-- a person resolves while the situation is still there: it stays resolved
DO $$
DECLARE i logistics_incidents%ROWTYPE;
BEGIN
  SELECT * INTO i FROM logistics_incidents WHERE type_code = 'AUD-05' AND order_id = pg_temp.uid('o05_idle');
  PERFORM assign_logistics_incident(pg_temp.uid('acc'), pg_temp.uid('sup'), 'pol-a1', i.id, i.row_version, pg_temp.uid('logi'));
  PERFORM resolve_logistics_incident(pg_temp.uid('acc'), pg_temp.uid('sup'), 'pol-r1', i.id, i.row_version + 1, 'handled');
END $$;
SELECT pg_temp.expect('resolved by a person is not reopened', pg_temp.detect('AUD-05') ->> 'reopened', '0');

-- AUD-05: progress appears; the incident is left to people
SELECT pg_temp.mk_shipment('o04_confirmed', 'at_origin', 'active', '2026-07-09T23:30:00Z');
SELECT pg_temp.expect('AUD-05 progress is recorded as gone', pg_temp.detect('AUD-05') ->> 'cleared', '1');
SELECT pg_temp.expect('AUD-05 the engine does not resolve', pg_temp.flagged('AUD-05'), 'o04_confirmed');

-- AUD-06: packaging starts
UPDATE order_logistics SET status = 'packing', packaging_started_at = '2026-07-09T00:00:00Z', packaging_started_by = pg_temp.uid('logi'), version = version + 1
 WHERE order_id = pg_temp.uid('o06_late');
SELECT pg_temp.expect('AUD-06 packaging started is recorded as gone', pg_temp.detect('AUD-06') ->> 'cleared', '1');

-- AUD-09: provider held back, then a fresh answer, then stale again
UPDATE shalom_provider_circuit SET mode = 'open', reason = 'outage', level = 1, next_probe_ms = 1 WHERE id = 1;
SELECT pg_temp.expect('AUD-09 provider held back: refused', pg_temp.detect('AUD-09') ->> 'reason', 'source_unavailable');
SELECT pg_temp.expect('AUD-09 an outage clears nothing', pg_temp.present('AUD-09'), '3/3');
UPDATE shalom_provider_circuit SET mode = 'normal', reason = NULL, level = 0, next_probe_ms = NULL WHERE id = 1;
UPDATE order_shipment_settings SET shalom_tracking_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('AUD-09 tracking off: refused', pg_temp.detect('AUD-09') ->> 'reason', 'source_disabled');
SELECT pg_temp.expect('AUD-13 tracking off: refused', pg_temp.detect('AUD-13') ->> 'reason', 'source_disabled');
UPDATE order_shipment_settings SET shalom_tracking_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
DO $$
DECLARE i logistics_incidents%ROWTYPE;
BEGIN
  SELECT * INTO i FROM logistics_incidents WHERE type_code = 'AUD-09' AND order_id = pg_temp.uid('o09_stale');
  PERFORM assign_logistics_incident(pg_temp.uid('acc'), pg_temp.uid('sup'), 'pol-a2', i.id, i.row_version, pg_temp.uid('logi'));
  PERFORM resolve_logistics_incident(pg_temp.uid('acc'), pg_temp.uid('sup'), 'pol-r2', i.id, i.row_version + 1, 'checked with the agency');
END $$;
UPDATE order_shipments SET last_success_at = '2026-07-09T23:50:00Z' WHERE order_id = pg_temp.uid('o09_stale');
SELECT pg_temp.expect('AUD-09 a fresh answer is recorded as gone', pg_temp.detect('AUD-09') ->> 'cleared', '1');
SELECT pg_temp.expect('AUD-09 stale again reopens the same incident', pg_temp.detect('AUD-09', '2026-07-20T00:00:00Z') ->> 'reopened', '1');
SELECT pg_temp.expect('AUD-09 reopened once, with the previous resolution in the history',
  (SELECT i.reopen_count || ':' || (e.detail ->> 'previous_resolution') FROM logistics_incidents i JOIN logistics_incident_events e ON e.incident_id = i.id AND e.event_type = 'reopened'
    WHERE i.type_code = 'AUD-09' AND i.order_id = pg_temp.uid('o09_stale')), '1:checked with the agency');

-- AUD-11: someone confirms the payment
UPDATE order_payments SET status = 'confirmed', confirmed_at = '2026-07-09T00:00:00Z', confirmed_by_name = 'synthetic', row_version = row_version + 1 WHERE id = pg_temp.uid('p11');
SELECT pg_temp.expect('AUD-11 confirmed payment is recorded as gone', pg_temp.detect('AUD-11') ->> 'cleared', '1');

-- AUD-13: the voucher agrees again
UPDATE order_shipments SET suspended_at = NULL, suspended_reason = NULL, suspended_document_id = NULL WHERE order_id = pg_temp.uid('o13_contra');
SELECT pg_temp.expect('AUD-13 released suspension is recorded as gone', pg_temp.detect('AUD-13') ->> 'cleared', '1');

-- AUD-04: the guide gets registered. The order's own fields (DNI, department, description) can never be completed: a confirmed order is
-- immutable, so those incidents are closed by a person.
SELECT pg_temp.mk_shipment('o06_dup', 'at_origin', 'active', '2026-07-09T23:30:00Z');
SELECT pg_temp.expect('AUD-04 completed data is recorded as gone', pg_temp.detect('AUD-04') ->> 'cleared', '1');
SELECT pg_temp.expect('a confirmed order cannot be completed after the fact',
  pg_temp.own(format('UPDATE order_confirmations SET dni = ''87654321'' WHERE id = %L', pg_temp.uid('o04_validated'))), 'ERR:P0001');

-- bounded runs
DELETE FROM logistics_policy_rules WHERE type_code = 'AUD-05';
SELECT pg_temp.mk_order('o05_more1'); SELECT pg_temp.mk_order('o05_more2');
SELECT pg_temp.rule('AUD-05', 48, NULL, NULL);
SELECT pg_temp.expect('limit bounds a run and says there is more',
  (SELECT (r ->> 'created') || ':' || (r ->> 'has_more') FROM pg_temp.svc(format('SELECT run_logistics_policy_detection(%L, ''AUD-05'', 1, ''2026-07-10T00:00:00Z'')', pg_temp.uid('acc'))) r), '1:true');

-- ---------------- 7. production line only: the simplified Shalom mode and the administrative closure ----------------
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'order_logistics_settings' AND column_name = 'shalom_voucher_direct_from') THEN
    EXECUTE format('INSERT INTO order_logistics_settings (account_id, shalom_voucher_direct_from) VALUES (%L, ''2026-01-01'')
                    ON CONFLICT (account_id) DO UPDATE SET shalom_voucher_direct_from = EXCLUDED.shalom_voucher_direct_from', pg_temp.uid('acc'));
    PERFORM pg_temp.mk_order('o06_direct');
    PERFORM pg_temp.mk_validated('o06_direct');
    PERFORM pg_temp.expect('prod line: the order is in the simplified mode',
      (SELECT to_jsonb(l) ->> 'packaging_mode' FROM order_logistics l WHERE l.order_id = pg_temp.uid('o06_direct')), 'voucher_direct');
    PERFORM pg_temp.detect('AUD-06');
    PERFORM pg_temp.expect('prod line: AUD-06 ignores orders that skip packaging',
      (SELECT count(*)::text FROM logistics_incidents WHERE type_code = 'AUD-06' AND order_id = pg_temp.uid('o06_direct')), '0');
  ELSE
    RAISE NOTICE 'SKIP simplified Shalom mode: not part of this branch';
  END IF;
  IF to_regclass('public.order_admin_closures') IS NOT NULL THEN
    PERFORM pg_temp.mk_order('o05_closed');
    EXECUTE format('INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result) VALUES (%L, %L, %L, ''synthetic'', ''no_conversation'')',
                   pg_temp.uid('o05_closed'), pg_temp.uid('acc'), pg_temp.uid('sup'));
    PERFORM pg_temp.detect('AUD-05');
    PERFORM pg_temp.expect('prod line: an administratively closed order is not flagged',
      (SELECT count(*)::text FROM logistics_incidents WHERE order_id = pg_temp.uid('o05_closed')), '0');
  ELSE
    RAISE NOTICE 'SKIP administrative closure: not part of this branch';
  END IF;
END $$;

-- ---------------- 8. simulation after reopenings, disappearances and manual incidents ----------------
SELECT pg_temp.expect('simulation matches a later run: ' || t, verdict, 'ok') FROM pg_temp.parity_all('2026-07-20T00:00:00Z');
SELECT pg_temp.expect('DNI is not required by default: a criterion without it never reports it',
  (SELECT count(*)::text FROM jsonb_array_elements(pg_temp.sim('AUD-04', NULL, '{"department":"confirmed","order_description":"confirmed"}', NULL) -> 'sample') e
    WHERE e ->> 'note' LIKE 'missing=dni%'), '0');
SELECT pg_temp.expect('simulation refuses DNI at confirmation', pg_temp.sim('AUD-04', NULL, '{"dni":"confirmed"}', NULL) ->> 'reason', 'criterion_invalid');
SELECT pg_temp.expect('simulation needs a criterion', pg_temp.sim('AUD-05', NULL, NULL, NULL) ->> 'reason', 'criterion_invalid');
UPDATE shalom_provider_circuit SET mode = 'open', reason = 'outage', level = 1, next_probe_ms = 1 WHERE id = 1;
SELECT pg_temp.expect('AUD-09 simulation says the run would be held back', pg_temp.sim('AUD-09', 24, NULL, NULL) ->> 'blockers', '["source_unavailable"]');
UPDATE shalom_provider_circuit SET mode = 'normal', reason = NULL, level = 0, next_probe_ms = NULL WHERE id = 1;
SELECT pg_temp.expect('simulation of another account sees only its own orders',
  (SELECT string_agg(DISTINCT k.k, ',') FROM jsonb_array_elements(pg_temp.sim('AUD-05', 48, NULL, NULL, '2026-07-10T00:00:00Z', 'accb') -> 'sample') e
     JOIN ids k ON k.v = (e ->> 'order_id')::uuid), 'b_idle');
SELECT pg_temp.expect('a person cannot call: ' || fn, pg_temp.run('sup', q), 'ERR:42501')
  FROM (VALUES
    ('simulate', format('SELECT simulate_logistics_policy_detection(%L, ''AUD-05'', 1, NULL, NULL)::text', pg_temp.uid('acc'))),
    ('save', format('SELECT set_logistics_policy_rule(%L, %L, ''AUD-05'', FALSE, 1, NULL, NULL, NULL, NULL, NULL)::text', pg_temp.uid('acc'), pg_temp.uid('sup'))),
    ('due runs', 'SELECT count(*)::text FROM logistics_policy_due_runs()'),
    ('scheduled run', format('SELECT run_logistics_policy_rule_scheduled(%L, ''AUD-05'')::text', pg_temp.uid('acc')))) x(fn, q);

-- AUD-13: a person accepts a legitimate shared guide; it stays accepted
SELECT pg_temp.rule('AUD-13', NULL, NULL, ARRAY['voucher_contradiction','shared_guide']);
SELECT pg_temp.detect('AUD-13');
DO $$
DECLARE i logistics_incidents%ROWTYPE;
BEGIN
  SELECT * INTO i FROM logistics_incidents WHERE type_code = 'AUD-13' AND order_id = pg_temp.uid('o13_a') AND cause_key = 'shared_guide';
  PERFORM assign_logistics_incident(pg_temp.uid('acc'), pg_temp.uid('sup'), 'pol-a3', i.id, i.row_version, pg_temp.uid('logi'));
  PERFORM resolve_logistics_incident(pg_temp.uid('acc'), pg_temp.uid('sup'), 'pol-r3', i.id, i.row_version + 1, 'one parcel for two orders, authorised');
END $$;
SELECT pg_temp.expect('AUD-13 an accepted duplicate is not reopened', pg_temp.detect('AUD-13', '2026-07-25T00:00:00Z') ->> 'reopened', '0');
SELECT pg_temp.expect('AUD-13 and the simulation agrees', pg_temp.sim('AUD-13', NULL, NULL, ARRAY['shared_guide'], '2026-07-25T00:00:00Z') ->> 'would_reopen', '0');
CREATE TEMP TABLE before_sim AS SELECT pg_temp.business() AS h;
SELECT pg_temp.sim('AUD-11', 1, NULL, NULL), pg_temp.sim('AUD-05', 1, NULL, NULL), pg_temp.sim('AUD-13', NULL, NULL, ARRAY['shared_guide']) \g /dev/null
SELECT pg_temp.expect('simulating changes no order, payment, balance or message', pg_temp.business(), (SELECT h FROM before_sim));

-- ---------------- 9. saving a criterion ----------------
DELETE FROM logistics_policy_rules WHERE account_id = pg_temp.uid('acc');
DELETE FROM logistics_policy_rule_history WHERE account_id = pg_temp.uid('acc');
CREATE FUNCTION pg_temp.save(p_actor text, p_enabled boolean, p_hours int, p_by text, p_ref text, p_expected text DEFAULT NULL, p_type text DEFAULT 'AUD-05')
RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT set_logistics_policy_rule(%L, %L, %L, %L, %L, NULL, NULL, %L, %L, %L)',
    pg_temp.uid('acc'), pg_temp.uid(p_actor), p_type, p_enabled, p_hours, p_by, p_ref, p_expected))
$$;
CREATE FUNCTION pg_temp.version() RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(updated_at) #>> '{}' FROM logistics_policy_rules WHERE account_id = pg_temp.uid('acc') AND type_code = 'AUD-05'
$$;
SELECT pg_temp.expect('an agent cannot configure', pg_temp.save('logi', FALSE, 12, NULL, NULL) ->> 'reason', 'forbidden');
SELECT pg_temp.expect('the owner of another account cannot', pg_temp.save('foreign', FALSE, 12, NULL, NULL) ->> 'reason', 'forbidden');
SELECT pg_temp.expect('activation without approval is refused', pg_temp.save('sup', TRUE, 12, 'someone', '  ') ->> 'reason', 'approval_required');
SELECT pg_temp.expect('activation without a criterion is refused', pg_temp.save('sup', TRUE, NULL, 'someone', 'REF') ->> 'reason', 'approval_required');
SELECT pg_temp.expect('an invalid criterion is refused', pg_temp.save('sup', FALSE, 0, NULL, NULL) ->> 'reason', 'criterion_invalid');
SELECT pg_temp.expect('a criterion of another kind is refused', pg_temp.save('sup', FALSE, 12, NULL, NULL, NULL, 'AUD-13') ->> 'reason', 'criterion_invalid');
SELECT pg_temp.expect('nothing was stored by the refusals', (SELECT count(*)::text FROM logistics_policy_rules WHERE account_id = pg_temp.uid('acc')), '0');
SELECT pg_temp.expect('saved off', pg_temp.save('sup', FALSE, 12, NULL, NULL) ->> 'ok', 'true');
SELECT pg_temp.expect('a second writer with the old version is told', pg_temp.save('sup', FALSE, 13, NULL, NULL) ->> 'reason', 'stale');
SELECT pg_temp.expect('activated with approval', pg_temp.save('sup', TRUE, 12, 'someone', 'TEST-ONLY', pg_temp.version()) ->> 'ok', 'true');
SELECT pg_temp.expect('saving the same values adds no history', pg_temp.save('sup', TRUE, 12, 'someone', 'TEST-ONLY', pg_temp.version()) ->> 'ok', 'true');
SELECT pg_temp.expect('history keeps who and what',
  (SELECT string_agg(enabled::text || ':' || threshold_hours || ':' || (changed_by = pg_temp.uid('sup'))::text, ',' ORDER BY changed_at)
     FROM logistics_policy_rule_history WHERE account_id = pg_temp.uid('acc')), 'false:12:true,true:12:true');
SELECT pg_temp.expect('Logistics reads the history', pg_temp.run('logi', 'SELECT count(*)::text FROM logistics_policy_rule_history'), '2');
SELECT pg_temp.expect('another account does not', pg_temp.run('foreign', 'SELECT count(*)::text FROM logistics_policy_rule_history'), '0');
SELECT pg_temp.expect('nobody rewrites the history', pg_temp.svc('WITH d AS (DELETE FROM logistics_policy_rule_history RETURNING 1) SELECT to_jsonb(count(*)) FROM d') ->> 'err', '42501');

-- ---------------- 10. the periodic runner ----------------
CREATE FUNCTION pg_temp.tick(p_now timestamptz, p_type text DEFAULT 'AUD-05') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT run_logistics_policy_rule_scheduled(%L, %L, %L)', pg_temp.uid('acc'), p_type, p_now))
$$;
CREATE FUNCTION pg_temp.due(p_now timestamptz) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT to_jsonb(COALESCE(string_agg(type_code, '','' ORDER BY type_code), '''')) FROM logistics_policy_due_runs(100, %L) WHERE account_id = %L',
    p_now, pg_temp.uid('acc'))) #>> '{}'
$$;
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $$
  SELECT last_outcome || ':' || consecutive_failures || ':' || (extract(epoch FROM next_attempt_at - last_started_at) / 60)::int
    FROM logistics_policy_runner_state WHERE account_id = pg_temp.uid('acc') AND type_code = 'AUD-05'
$$;
SELECT pg_temp.expect('no account has the runner on', (SELECT count(*)::text FROM logistics_policy_runner_accounts), '0');
SELECT pg_temp.expect('without its row an account is never run', pg_temp.tick('2026-08-01T00:00:00Z') ->> 'reason', 'runner_disabled');
SELECT pg_temp.expect('and nothing is due', pg_temp.due('2026-08-01T00:00:00Z'), '');
INSERT INTO logistics_policy_runner_accounts (account_id) VALUES (pg_temp.uid('acc'));
SELECT pg_temp.expect('the row starts off', pg_temp.tick('2026-08-01T00:00:00Z') ->> 'reason', 'runner_disabled');
UPDATE logistics_policy_runner_accounts SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('only enabled rules are due', pg_temp.due('2026-08-01T00:00:00Z'), 'AUD-05');
SELECT pg_temp.mk_order('o05_run1');
SELECT pg_temp.expect('a scheduled run detects', (pg_temp.tick('2026-08-01T00:00:00Z') ->> 'ok'), 'true');
SELECT pg_temp.expect('state: ok, next in 60 minutes', pg_temp.state(), 'ok:0:60');
SELECT pg_temp.expect('not due again before that', pg_temp.tick('2026-08-01T00:30:00Z') ->> 'reason', 'not_due');
SELECT pg_temp.expect('nor listed', pg_temp.due('2026-08-01T00:30:00Z'), '');
CREATE TEMP TABLE logged AS SELECT count(*) AS n FROM logistics_policy_runs;
SELECT pg_temp.expect('a run with nothing new', pg_temp.tick('2026-08-01T01:00:00Z') ->> 'created', '0');
SELECT pg_temp.expect('leaves no log row', (SELECT count(*)::text FROM logistics_policy_runs), (SELECT n::text FROM logged));

-- failures: partial writes undone, recorded, retried later with a doubling delay (a cancelled statement counts too)
CREATE FUNCTION public.pol_test_break() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'broken on purpose' USING ERRCODE = current_setting('pol.code'); END $$;
CREATE TRIGGER pol_test_break BEFORE INSERT ON logistics_incident_detections FOR EACH ROW EXECUTE FUNCTION public.pol_test_break();
SELECT pg_temp.mk_order('o05_run2');
SELECT set_config('pol.code', 'P0001', TRUE);
SELECT pg_temp.expect('a failing run says so', pg_temp.tick('2026-08-01T03:00:00Z') ->> 'reason', 'failed');
SELECT pg_temp.expect('its partial writes are undone', (SELECT count(*)::text FROM logistics_incidents WHERE order_id = pg_temp.uid('o05_run2')), '0');
SELECT pg_temp.expect('first retry in 5 minutes', pg_temp.state(), 'failed:1:5');
SELECT pg_temp.expect('no retry before', pg_temp.tick('2026-08-01T03:01:00Z') ->> 'reason', 'not_due');
SELECT set_config('pol.code', '57014', TRUE);
SELECT pg_temp.expect('a cancelled statement is a failure too', pg_temp.tick('2026-08-01T03:05:00Z') ->> 'error', '57014');
SELECT pg_temp.expect('second retry in 10 minutes', pg_temp.state(), 'failed:2:10');
SELECT pg_temp.expect('failures are logged',
  (SELECT string_agg(error_code, ',' ORDER BY finished_at) FROM logistics_policy_runs WHERE account_id = pg_temp.uid('acc') AND outcome = 'failed'), 'P0001,57014');
DROP TRIGGER pol_test_break ON logistics_incident_detections;
DROP FUNCTION public.pol_test_break();
UPDATE logistics_policy_runner_accounts SET per_rule_limit = 1 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.mk_order('o05_run3');
SELECT pg_temp.expect('recovers, one per batch', (SELECT (r ->> 'created') || ':' || (r ->> 'has_more') FROM pg_temp.tick('2026-08-01T04:00:00Z') r), '1:true');
SELECT pg_temp.expect('with work left it is due at once and failures reset', pg_temp.state(), 'ok:0:0');

-- old log rows go; a refused source is not a failure
INSERT INTO logistics_policy_runs (account_id, type_code, finished_at, outcome, duration_ms) VALUES (pg_temp.uid('acc'), 'AUD-05', '2026-01-01', 'changed', 1);
SELECT pg_temp.tick('2026-08-01T05:00:00Z');
SELECT pg_temp.expect('log rows older than 90 days are removed', (SELECT count(*)::text FROM logistics_policy_runs WHERE finished_at < '2026-05-01'), '0');
SELECT pg_temp.rule('AUD-09', 24, NULL, NULL);
UPDATE shalom_provider_circuit SET mode = 'open', reason = 'outage', level = 1, next_probe_ms = 1 WHERE id = 1;
SELECT pg_temp.expect('provider paused: refused', pg_temp.tick('2026-08-01T06:00:00Z', 'AUD-09') ->> 'reason', 'source_unavailable');
SELECT pg_temp.expect('and not counted as a failure',
  (SELECT consecutive_failures::text FROM logistics_policy_runner_state WHERE account_id = pg_temp.uid('acc') AND type_code = 'AUD-09'), '0');
UPDATE shalom_provider_circuit SET mode = 'normal', reason = NULL, level = 0, next_probe_ms = NULL WHERE id = 1;
SELECT pg_temp.expect('another account sees no runner state', pg_temp.run('foreign', 'SELECT count(*)::text FROM logistics_policy_runner_state'), '0');
SELECT pg_temp.expect('a person cannot switch the runner on', pg_temp.run('sup', 'UPDATE logistics_policy_runner_accounts SET enabled = TRUE RETURNING ''x'''), 'ERR:42501');

SELECT 'LOGISTICS_POLICY_DETECTION=PASS checks=' || n FROM counted;
ROLLBACK;
