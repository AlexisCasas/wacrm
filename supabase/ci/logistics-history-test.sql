-- Behaviour test for 20270120000000_logistics_history_audit (historical audit and follow-up).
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
    INSERT INTO auth.users (id, email) VALUES (u, 'hist-' || kk || '@example.invalid');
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
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, v_user, pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'HIST ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, v_user, pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, dni, phone, product, quantity, price, destination, department, seller_name,
                                   confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'HIST ' || p_key, p_dni, '900000000', 'Prod', 1, 10, 'Lima', 'Lima', 'Seller', 'Seller', 'HIST-' || p_key, 'held', p_confirmed);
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
            CASE WHEN p_order IS NULL THEN 'pending' ELSE 'manual' END, 'HIST-' || p_key,
            'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10,
            encode(sha256(convert_to(p_key, 'UTF8')), 'hex'), 'upload', pg_temp.uid('sup'), CASE WHEN p_order IS NOT NULL THEN 1 END, p_ocr, 1, '2026-07-01T00:00:00Z');
  INSERT INTO ids VALUES (p_key, v_doc);
END $$;

-- ---------------- fixtures: detect_from is 2026-08-01, "now" is 2026-08-20 ----------------
CREATE FUNCTION pg_temp.deliver(p_order text, p_at timestamptz) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), p_at, 'synthetic')
$$;
DO $$
BEGIN
  -- old, still pending
  PERFORM pg_temp.mk_order('notfound');
  PERFORM pg_temp.mk_shipment('notfound', NULL, 'requires_attention', NULL, NULL, 'order', 'not_found');
  -- old, two independent problems
  PERFORM pg_temp.mk_order('multi');
  PERFORM pg_temp.mk_shipment('multi', 'at_origin', 'active', '2026-08-19T00:00:00Z');
  INSERT INTO order_shipment_voucher_messages (account_id, order_id, identifier_version, status) VALUES (pg_temp.uid('acc'), pg_temp.uid('multi'), 1, 'failed');
  PERFORM pg_temp.deliver('multi', '2026-07-03T00:00:00Z');
  -- old, already solved: the tracking asked for attention once and answered later
  PERFORM pg_temp.mk_order('solved');
  PERFORM pg_temp.mk_shipment('solved', 'in_transit', 'active', '2026-08-19T00:00:00Z');
  INSERT INTO order_shipment_events (account_id, order_id, event_type, created_at) VALUES (pg_temp.uid('acc'), pg_temp.uid('solved'), 'requires_attention', '2026-07-03T00:00:00Z');
  -- old, insufficient evidence: delivered before the balances were trusted / no record at all
  PERFORM pg_temp.mk_order('untrusted', '12345678', '2026-05-01T00:00:00Z');
  PERFORM pg_temp.deliver('untrusted', '2026-05-03T00:00:00Z');
  PERFORM pg_temp.mk_order('silent');
  -- old, at destination and never picked up
  PERFORM pg_temp.mk_order('unpicked');
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, last_success_at,
                               destination_episode, destination_entered_at, destination_entered_source, last_raw, created_by, created_at)
    VALUES (pg_temp.uid('unpicked'), pg_temp.uid('acc'), '70000001', 'AB12', 'at_destination', 'active', '2026-08-19T00:00:00Z',
            1, '2026-07-02T15:00:00Z', 'shalom', '{"destino_fecha": "2026-07-02 10:00:00"}', pg_temp.uid('sup'), '2026-07-02T00:00:00Z');
  -- newer than detect_from: belongs to the live detectors
  PERFORM pg_temp.mk_order('fresh', '12345678', '2026-08-05T00:00:00Z');
  PERFORM pg_temp.deliver('fresh', '2026-08-06T00:00:00Z');
END $$;

CREATE FUNCTION pg_temp.class(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(type_code || ':' || classification, ',' ORDER BY type_code, classification), '')
    FROM logistics_history_findings(pg_temp.uid('acc'), '2026-08-20T00:00:00Z') WHERE order_id = pg_temp.uid(p_order)
$$;
CREATE FUNCTION pg_temp.manifest() RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(jsonb_build_object('type_code', type_code, 'subject_kind', subject_kind, 'subject_id', subject_id, 'cause_key', cause_key))
    FROM logistics_history_findings(pg_temp.uid('acc'), '2026-08-20T00:00:00Z')
   WHERE incorporable AND classification = 'confirmed_pending' AND subject_at < '2026-08-01T00:00:00Z'
$$;
CREATE TEMP TABLE m (items jsonb, sha text);
CREATE FUNCTION pg_temp.incorporate(p_actor text, p_limit int, p_sha text DEFAULT NULL, p_acc text DEFAULT 'acc') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT incorporate_logistics_history(%L, %L, %L::jsonb, %L, %L, %s, %L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor),
                            m.items, COALESCE(p_sha, m.sha), 'synthetic authorization', p_limit, '2026-08-20T00:00:00Z')) FROM m
$$;
CREATE FUNCTION pg_temp.total(p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT count(*)::text FROM logistics_incidents WHERE account_id = pg_temp.uid(p_acc)
$$;
GRANT SELECT ON m, ids TO service_role, authenticated;

-- ---------------- 1. classification, without writing ----------------
CREATE TEMP TABLE b0 AS SELECT pg_temp.business() AS fingerprint;
SELECT pg_temp.expect('an old unsolved problem is confirmed', pg_temp.class('notfound'), 'AUD-08:confirmed_pending');
SELECT pg_temp.expect('one order can have several independent problems', pg_temp.class('multi'), 'AUD-07:confirmed_pending,AUD-14:confirmed_pending');
SELECT pg_temp.expect('a solved one is reported as solved only', pg_temp.class('solved'), 'AUD-08:resolved');
SELECT pg_temp.expect('an untrusted balance is insufficient evidence', pg_temp.class('untrusted'), 'AUD-14:insufficient');
SELECT pg_temp.expect('an empty record is not an error', pg_temp.class('silent'), 'AUD-05:insufficient');
SELECT pg_temp.expect('not picked up after 16 days is confirmed', pg_temp.class('unpicked'), 'AUD-10:confirmed_pending');
SELECT pg_temp.expect('classifying wrote nothing', concat_ws(',', pg_temp.total(), pg_temp.business() = (SELECT fingerprint FROM b0)), '0,t');
SELECT pg_temp.expect('another account has no finding of this one',
  (SELECT count(*)::text FROM logistics_history_findings(pg_temp.uid('accb'), '2026-08-20T00:00:00Z')), '0');
SELECT pg_temp.expect('a person cannot call it', pg_temp.run('sup', format('SELECT count(*)::text FROM logistics_history_findings(%L)', pg_temp.uid('acc'))), 'ERR:42501');

-- ---------------- 2. incorporation needs the switch, a supervisor and the exact authorized list ----------------
INSERT INTO m SELECT pg_temp.manifest(), logistics_history_manifest_sha256(pg_temp.manifest());
SELECT pg_temp.expect('four old problems are proposed', (SELECT jsonb_array_length(items)::text FROM m), '4');
SELECT pg_temp.expect('with incidents off it refuses', pg_temp.incorporate('sup', 50) ->> 'err', '42501');
INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) VALUES (pg_temp.uid('acc'), TRUE, '2026-08-01T00:00:00Z');
SELECT pg_temp.expect('a logistics member cannot', pg_temp.incorporate('logi', 50) ->> 'err', '42501');
SELECT pg_temp.expect('a supervisor of another account cannot', pg_temp.incorporate('foreign', 50) ->> 'err', '42501');
SELECT pg_temp.expect('a different list than the authorized one is refused', pg_temp.incorporate('sup', 50, repeat('0', 64)) ->> 'err', '22023');
SELECT pg_temp.expect('nothing was written by any refusal', pg_temp.total(), '0');

-- ---------------- 3. batches, interruption and repetition ----------------
CREATE TEMP TABLE b1 AS SELECT pg_temp.business() AS fingerprint;
SELECT pg_temp.expect('first batch of two', (SELECT concat_ws(',', r ->> 'created', r ->> 'has_more') FROM pg_temp.incorporate('sup', 2) r), '2,true');
SELECT pg_temp.expect('it resumes where it stopped',
  (SELECT concat_ws(',', r ->> 'created', r ->> 'already_registered', r ->> 'has_more') FROM pg_temp.incorporate('sup', 50) r), '2,2,false');
SELECT pg_temp.expect('running it again creates nothing',
  (SELECT concat_ws(',', r ->> 'created', r ->> 'already_registered') FROM pg_temp.incorporate('sup', 50) r), '0,4');
SELECT pg_temp.expect('four incidents, one batch',
  concat_ws(',', pg_temp.total(), (SELECT count(*) FROM logistics_history_batches WHERE account_id = pg_temp.uid('acc'))), '4,1');
SELECT pg_temp.expect('each keeps when the problem started, or says it does not know',
  (SELECT concat_ws(',', count(*), count(*) FILTER (WHERE origin = 'historical'), count(*) FILTER (WHERE incorporated_at = '2026-08-20T00:00:00Z'))
     FROM logistics_history_incidents WHERE account_id = pg_temp.uid('acc')), '4,4,4');
SELECT pg_temp.expect('no order, payment, shipment or message changed', pg_temp.business(), (SELECT fingerprint FROM b1));
SELECT pg_temp.expect('detect_from was not touched',
  (SELECT (detect_from = '2026-08-01T00:00:00Z')::text FROM logistics_incident_settings WHERE account_id = pg_temp.uid('acc')), 'true');

-- ---------------- 4. the live detector takes them over: no duplicate, clearing is recorded, nobody is assumed to have solved it ----------------
INSERT INTO logistics_incident_rules (account_id, type_code, enabled) SELECT pg_temp.uid('acc'), t, TRUE FROM unnest(ARRAY['AUD-07','AUD-08','AUD-14']) t;
SELECT pg_temp.expect('the live run adds only the newer order',
  pg_temp.svc(format('SELECT run_logistics_detection(%L, ''AUD-14'', 100, %L)', pg_temp.uid('acc'), '2026-08-20T00:00:00Z')) ->> 'created', '1');
UPDATE order_shipments SET tracking_state = 'active', last_error_kind = NULL, last_error_code = NULL, last_success_at = '2026-08-20T00:00:00Z'
 WHERE order_id = pg_temp.uid('notfound');
SELECT pg_temp.svc(format('SELECT run_logistics_detection(%L, ''AUD-08'', 100, %L)', pg_temp.uid('acc'), '2026-08-21T00:00:00Z'));
CREATE FUNCTION pg_temp.board(p_order text, p_type text, p_col text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
  EXECUTE format('SELECT %I::text FROM logistics_incident_board WHERE order_id = %L AND type_code = %L', p_col, pg_temp.uid(p_order), p_type) INTO r;
  RETURN r;
END $$;
SELECT pg_temp.expect('the data no longer shows it', pg_temp.board('notfound', 'AUD-08', 'condition_present'), 'false');
SELECT pg_temp.expect('but it stays open until a person verifies', pg_temp.board('notfound', 'AUD-08', 'work_state'), 'pending');

-- ---------------- 5. resolve, return, reopen ----------------
CREATE FUNCTION pg_temp.inc(p_order text, p_type text) RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM logistics_incidents WHERE order_id = pg_temp.uid(p_order) AND type_code = p_type
$$;
CREATE FUNCTION pg_temp.ver(p_order text, p_type text) RETURNS int LANGUAGE sql AS $$
  SELECT row_version FROM logistics_incidents WHERE id = pg_temp.inc(p_order, p_type)
$$;
SELECT pg_temp.svc(format('SELECT assign_logistics_incident(%L, %L, ''h-a1'', %L, %s, %L)', pg_temp.uid('acc'), pg_temp.uid('sup'),
                          pg_temp.inc('notfound', 'AUD-08'), pg_temp.ver('notfound', 'AUD-08'), pg_temp.uid('sup')));
SELECT pg_temp.expect('in management', pg_temp.board('notfound', 'AUD-08', 'work_state'), 'in_progress');
SELECT pg_temp.svc(format('SELECT resolve_logistics_incident(%L, %L, ''h-r1'', %L, %s, ''guia corregida'')', pg_temp.uid('acc'), pg_temp.uid('sup'),
                          pg_temp.inc('notfound', 'AUD-08'), pg_temp.ver('notfound', 'AUD-08')));
SELECT pg_temp.expect('solved, and its history is kept',
  concat_ws(',', pg_temp.board('notfound', 'AUD-08', 'work_state'),
            (SELECT count(*) >= 3 FROM logistics_incident_events WHERE incident_id = pg_temp.inc('notfound', 'AUD-08'))), 'resolved,t');
SELECT pg_temp.expect('incorporating again does not recreate a solved one', pg_temp.incorporate('sup', 50) ->> 'created', '0');
UPDATE order_shipments SET tracking_state = 'requires_attention', last_error_kind = 'order', last_error_code = 'not_found'
 WHERE order_id = pg_temp.uid('notfound');
SELECT pg_temp.expect('the problem comes back: the same incident reopens',
  pg_temp.svc(format('SELECT run_logistics_detection(%L, ''AUD-08'', 100, %L)', pg_temp.uid('acc'), '2026-08-22T00:00:00Z')) ->> 'reopened', '1');
SELECT pg_temp.expect('shown as reopened, still historical',
  concat_ws(',', pg_temp.board('notfound', 'AUD-08', 'work_state'), pg_temp.board('notfound', 'AUD-08', 'origin')), 'reopened,historical');

-- ---------------- 6. dismiss ----------------
CREATE FUNCTION pg_temp.dismiss(p_actor text, p_key text, p_version int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT dismiss_logistics_incident(%L, %L, %L, %L, %s, ''pedido de prueba'')', pg_temp.uid('acc'), pg_temp.uid(p_actor), p_key,
                            pg_temp.inc('multi', 'AUD-07'), p_version))
$$;
CREATE TEMP TABLE dv AS SELECT pg_temp.ver('multi', 'AUD-07') AS v;
GRANT SELECT ON dv TO service_role;
SELECT pg_temp.expect('logistics cannot dismiss', pg_temp.dismiss('logi', 'h-d0', (SELECT v FROM dv)) ->> 'reason', 'supervisor_required');
SELECT pg_temp.expect('a stale version is refused', pg_temp.dismiss('sup', 'h-d0', 99) ->> 'reason', 'stale_version');
SELECT pg_temp.expect('a supervisor dismisses', pg_temp.dismiss('sup', 'h-d1', (SELECT v FROM dv)) ->> 'ok', 'true');
SELECT pg_temp.expect('shown as dismissed', pg_temp.board('multi', 'AUD-07', 'work_state'), 'dismissed');
SELECT pg_temp.expect('the same request again changes nothing', pg_temp.dismiss('sup', 'h-d1', (SELECT v FROM dv)) ->> 'changed', 'false');
SELECT pg_temp.expect('the other problem of the order is untouched', pg_temp.board('multi', 'AUD-14', 'work_state'), 'pending');

-- ---------------- 7. who sees what, and the counts ----------------
CREATE FUNCTION pg_temp.counts(p_caller text, p_state text DEFAULT 'open') RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.run(p_caller, format('SELECT concat_ws('','', o->>''incidents'', o->>''orders'', o->>''historical'') FROM logistics_incident_overview(%L, %L) o',
                                      pg_temp.uid('acc'), p_state))
$$;
-- open: notfound(08), multi(14), unpicked(10), fresh(14); multi(07) is dismissed
SELECT pg_temp.expect('the supervisor counts incidents and affected orders', pg_temp.counts('sup'), '4,4,3');
SELECT pg_temp.expect('logistics sees the same', pg_temp.counts('logi'), '4,4,3');
SELECT pg_temp.expect('dismissed are counted apart', pg_temp.counts('sup', 'dismissed'), '1,1,1');
SELECT pg_temp.expect('commercial sees nothing', pg_temp.counts('comm'), '0,0,0');
SELECT pg_temp.expect('another account sees nothing', pg_temp.counts('foreign'), '0,0,0');
SELECT pg_temp.expect('nor through the view', pg_temp.run('foreign', format('SELECT count(*)::text FROM logistics_incident_board WHERE account_id = %L', pg_temp.uid('acc'))), '0');
SELECT pg_temp.expect('nobody writes the side tables directly',
  pg_temp.run('sup', 'INSERT INTO logistics_incident_dispositions VALUES (gen_random_uuid(), gen_random_uuid(), 1, ''x'', gen_random_uuid(), ''x'') RETURNING ''x'''), 'ERR:42501');

-- ---------------- 8. follow-up of NEW problems on OLD orders ----------------
CREATE FUNCTION pg_temp.follow(p_now timestamptz) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('SELECT run_logistics_history_followup(%L, %L)', pg_temp.uid('acc'), p_now))
$$;
SELECT pg_temp.expect('off by default', pg_temp.follow('2026-08-23T00:00:00Z') ->> 'reason', 'disabled');
INSERT INTO logistics_history_settings (account_id, follow_up_enabled, follow_up_since, per_run_limit, min_interval_minutes)
  VALUES (pg_temp.uid('acc'), TRUE, '2026-08-20T00:00:00Z', 1, 60);
SELECT pg_temp.mk_order('late1');
SELECT pg_temp.deliver('late1', '2026-08-22T00:00:00Z');
SELECT pg_temp.mk_order('late2');
SELECT pg_temp.deliver('late2', '2026-08-22T01:00:00Z');
SELECT pg_temp.mk_order('backlog');
SELECT pg_temp.deliver('backlog', '2026-07-10T00:00:00Z');
SELECT pg_temp.expect('it takes one new problem and says there is more',
  (SELECT concat_ws(',', r ->> 'created', r ->> 'has_more') FROM pg_temp.follow('2026-08-23T00:00:00Z') r), '1,true');
SELECT pg_temp.expect('not again before the interval', pg_temp.follow('2026-08-23T00:30:00Z') ->> 'reason', 'not_due');
SELECT pg_temp.expect('the next run takes the other', pg_temp.follow('2026-08-23T02:00:00Z') ->> 'created', '1');
SELECT pg_temp.expect('then nothing: the older backlog waits for an authorized batch', pg_temp.follow('2026-08-23T04:00:00Z') ->> 'created', '0');
SELECT pg_temp.expect('those are shown as new, not historical',
  concat_ws(',', pg_temp.board('late1', 'AUD-14', 'origin'), pg_temp.board('late2', 'AUD-14', 'origin'),
            (SELECT count(*) FROM logistics_incidents WHERE order_id = pg_temp.uid('backlog'))), 'new,new,0');
UPDATE logistics_history_settings SET follow_up_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('paused', pg_temp.follow('2026-08-24T00:00:00Z') ->> 'reason', 'disabled');

DO $$ BEGIN RAISE NOTICE 'logistics history audit: % checks passed', (SELECT n FROM counted); END $$;
ROLLBACK;
