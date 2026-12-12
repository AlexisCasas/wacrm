-- Behaviour test for 20270108000000_late_cancellation_decisions (Fase 3 · F3-03B): observations, approve / reject records, permissions,
-- D03 integration, the closure guard, row-level security and that nothing in the business is touched.
-- Disposable database with ALL migrations applied. One transaction that ends in ROLLBACK, synthetic data only. The approver here is a TEST
-- person: nobody has been defined for real accounts.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','viewer','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'lcd-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  -- the account first, the operational area in a later statement (a move clears it)
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'));
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'viewer' WHERE user_id = pg_temp.uid('viewer');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('viewer'));
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  -- payments BEFORE the orders, so every order gets its financial row
  INSERT INTO order_payment_settings (account_id, order_payments_enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
END $$;

CREATE FUNCTION pg_temp.mk_order(p_key text, p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid(); v_msg uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid(p_user), pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'LC ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid(p_user), pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'LC ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'LC-' || p_key, 'held');
  INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (v_msg, v_conv, 'customer', 'text', 'synthetic');
  INSERT INTO ids VALUES (p_key, v_order), ('conv_' || p_key, v_conv), ('msg_' || p_key, v_msg);
END $$;

CREATE FUNCTION pg_temp.mk_voucher(p_key text, p_order text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_doc uuid := gen_random_uuid();
BEGIN
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
    VALUES (v_doc, pg_temp.uid('acc'), pg_temp.uid(p_order), 'voucher', 'pending_review', 'direct', 'LC-' || p_key,
            'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10, encode(sha256(convert_to(p_key, 'UTF8')), 'hex'),
            'upload', pg_temp.uid('sup'));
  INSERT INTO ids VALUES (p_key, v_doc);
END $$;

CREATE FUNCTION pg_temp.mk_shipment(p_order text, p_logistic text, p_state text DEFAULT 'active', p_pickup text DEFAULT 'none') RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode, destination_entered_at,
                               pickup_state, pickup_abandoned_at, created_by)
  VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), '12345678', 'AB12', p_logistic, p_state,
          CASE WHEN p_logistic = 'at_destination' THEN 1 ELSE 0 END, CASE WHEN p_logistic = 'at_destination' THEN '2026-07-02T15:00:00Z'::timestamptz END,
          p_pickup, CASE WHEN p_pickup = 'abandoned' THEN '2026-07-22T15:00:00Z'::timestamptz END, pg_temp.uid('sup'))
$$;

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

-- Everything a request may only READ: orders, money, stock-less logistics, documents, shipments, alerts and every channel to a person.
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_financials x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_logistics x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_documents x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_alerts x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_cancellations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM conversations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x)))
$$;

-- One request as the backend; fails the test if any business row changed.
CREATE FUNCTION pg_temp.ask(p_order text, p_key text, p_actor text DEFAULT 'logi', p_reason text DEFAULT 'el cliente ya no lo quiere', p_acc text DEFAULT 'acc')
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_key, pg_temp.uid(p_order), p_reason));
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: a request changed a business row'; END IF;
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j->>'err', ':', 1); END IF;
  IF (j->>'ok') = 'false' THEN RETURN 'no:' || (j->>'reason'); END IF;
  RETURN format('created=%s replayed=%s %s%s', j->>'created', j->>'replayed', j->>'situation', COALESCE(' ' || (j->>'reason'), ''));
END $$;

CREATE FUNCTION pg_temp.fact(p_order text, p_fact text) RETURNS text LANGUAGE sql AS $$
  SELECT facts ->> p_fact FROM late_cancellation_requests WHERE order_id = pg_temp.uid(p_order) ORDER BY created_at LIMIT 1
$$;


CREATE FUNCTION pg_temp.req(p_order text) RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM late_cancellation_requests WHERE order_id = pg_temp.uid(p_order) ORDER BY created_at DESC LIMIT 1
$$;
CREATE FUNCTION pg_temp.said(p jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN p ? 'err' THEN 'ERR:' || split_part(p ->> 'err', ':', 1) || ':' || split_part(p ->> 'err', ':', 2)
              WHEN p ->> 'ok' = 'false' THEN 'no:' || (p ->> 'reason')
              ELSE format('ok v%s replayed=%s', p ->> 'version', p ->> 'replayed') END
$$;
CREATE FUNCTION pg_temp.decide(p_order text, p_key text, p_decision text DEFAULT 'approved', p_version int DEFAULT 0, p_actor text DEFAULT 'sup',
                               p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.record_late_cancellation_decision(%L,%L,%L,%L,%s,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor),
                          pg_temp.req(p_order), p_key, p_version, p_decision, 'motivo de prueba', 'sustento de prueba'));
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: a decision changed a business row'; END IF;
  RETURN pg_temp.said(j);
END $$;
CREATE FUNCTION pg_temp.note(p_order text, p_key text, p_text text DEFAULT 'observación', p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc')
RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(j ->> 'replayed', 'ERR:' || split_part(j ->> 'err', ':', 1))
    FROM pg_temp.svc(format('select public.record_late_cancellation_review_note(%L,%L,%L,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor),
                            pg_temp.req(p_order), p_key, 'observation', p_text)) j
$$;
CREATE FUNCTION pg_temp.resolve_case(p_order text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  -- the incident goes detected -> in_progress -> resolved, one version at a time; a refusal undoes both steps
  UPDATE logistics_incidents i SET status = 'in_progress', row_version = i.row_version + 1,
         assignee_user_id = pg_temp.uid('sup'), assignee_name = 'sup', started_at = now()
    FROM late_cancellation_requests r WHERE r.id = pg_temp.req(p_order) AND i.id = r.incident_id AND i.status = 'detected';
  UPDATE logistics_incidents i SET status = 'resolved', row_version = i.row_version + 1, resolved_at = now(), resolved_by = pg_temp.uid('sup'),
         resolved_by_name = 'sup', action = 'revisado', resolution = 'prueba'
    FROM late_cancellation_requests r WHERE r.id = pg_temp.req(p_order) AND i.id = r.incident_id;
  RETURN 'resolved';
EXCEPTION WHEN OTHERS THEN RETURN SQLERRM;
END $$;

INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
INSERT INTO late_cancellation_settings (account_id, requests_enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
DO $$
DECLARE o text;
BEGIN
  FOREACH o IN ARRAY ARRAY['plain','paid','gone','closed'] LOOP
    PERFORM pg_temp.mk_order(o);
    PERFORM pg_temp.mk_voucher('v_' || o, o);
  END LOOP;
  INSERT INTO order_payments (id, account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name, registered_at, confirmed_at, confirmed_by_name)
    VALUES (gen_random_uuid(), pg_temp.uid('acc'), pg_temp.uid('paid'), 'LCD-pay', 5, 'advance', now(), 'confirmed', 'synthetic', now(), now(), 'synthetic');
END $$;
SELECT pg_temp.expect('requests exist: ' || o, pg_temp.ask(o, 'lcd-req-' || o), 'created=true replayed=false voucher')
  FROM unnest(ARRAY['plain','paid','gone','closed']) o;

-- ---------------- 1. off by default, twice ----------------
SELECT pg_temp.expect('no account has decisions on and nobody is an approver',
  concat_ws(',', (SELECT count(*) FROM late_cancellation_settings WHERE decisions_enabled), (SELECT count(*) FROM late_cancellation_approvers)), '0,0');
SELECT pg_temp.expect('switched off nobody decides', pg_temp.decide('plain', 'lcd-off-0001'), 'ERR:42501:feature_disabled');
UPDATE late_cancellation_settings SET decisions_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('switched on, still nobody without being named', pg_temp.decide('plain', 'lcd-off-0002'), 'ERR:42501:approver_required');
SELECT pg_temp.expect('with decisions on the case cannot close undecided', pg_temp.resolve_case('closed'), 'late_decision_pending');
INSERT INTO late_cancellation_approvers (account_id, user_id, approval_reference) VALUES (pg_temp.uid('acc'), pg_temp.uid('sup'), 'TEST-ONLY');
SELECT pg_temp.expect('who was named is on record', (SELECT concat_ws(',', count(*), bool_and(allowed)) FROM late_cancellation_approver_events), '1,t');
SELECT pg_temp.expect('another person of the account is not an approver', pg_temp.decide('plain', 'lcd-logi-001', 'approved', 0, 'logi'), 'ERR:42501:approver_required');
SELECT pg_temp.expect('another account cannot decide this request', pg_temp.decide('plain', 'lcd-for-0001', 'approved', 0, 'foreign', 'accb'), 'ERR:42501:feature_disabled');
UPDATE late_cancellation_settings SET decisions_enabled = TRUE WHERE account_id = pg_temp.uid('accb');
INSERT INTO late_cancellation_approvers (account_id, user_id, approval_reference) VALUES (pg_temp.uid('accb'), pg_temp.uid('foreign'), 'TEST-ONLY');
SELECT pg_temp.expect('not even as approver of its own account', pg_temp.decide('plain', 'lcd-for-0002', 'approved', 0, 'foreign', 'accb'), 'ERR:42501:forbidden');
-- a viewer named by mistake still cannot
INSERT INTO late_cancellation_approvers (account_id, user_id, approval_reference) VALUES (pg_temp.uid('acc'), pg_temp.uid('viewer'), 'TEST-ONLY');
SELECT pg_temp.expect('a viewer never decides', pg_temp.decide('plain', 'lcd-view-001', 'approved', 0, 'viewer'), 'ERR:42501:forbidden');

-- ---------------- 2. record, replay, correct; history is immutable ----------------
SELECT pg_temp.expect('approval recorded', pg_temp.decide('plain', 'lcd-plain-01'), 'ok v1 replayed=false');
SELECT pg_temp.expect('a retry answers the same', pg_temp.decide('plain', 'lcd-plain-01'), 'ok v1 replayed=true');
SELECT pg_temp.expect('the same key with another decision is refused', pg_temp.decide('plain', 'lcd-plain-01', 'rejected'), 'ERR:22023:request_key_conflict');
SELECT pg_temp.expect('an outdated screen is told', pg_temp.decide('plain', 'lcd-plain-02', 'rejected', 0), 'no:stale_version');
SELECT pg_temp.expect('a correction is a new version', pg_temp.decide('plain', 'lcd-plain-03', 'rejected', 1), 'ok v2 replayed=false');
SELECT pg_temp.expect('both versions remain', (SELECT string_agg(decision, ',' ORDER BY version) FROM late_cancellation_decisions), 'approved,rejected');
SELECT pg_temp.expect('who, why, evidence and facts are kept',
  (SELECT concat_ws(',', actor_user_id = pg_temp.uid('sup'), reason, evidence, facts ->> 'documents', (facts ->> 'paid_confirmed')::numeric(12,2), approval_reference)
     FROM late_cancellation_decisions WHERE version = 1), 't,motivo de prueba,sustento de prueba,1,0.00,TEST-ONLY');
DO $$
BEGIN
  BEGIN UPDATE late_cancellation_decisions SET decision = 'approved'; RAISE EXCEPTION 'FAIL rewritten';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN DELETE FROM late_cancellation_decisions; RAISE EXCEPTION 'FAIL deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
SELECT pg_temp.expect('an approval is not a cancellation', (SELECT count(*)::text FROM order_cancellations), '0');

-- ---------------- 3. D03: with money, the advance question comes first; deciding is not returning ----------------
SELECT pg_temp.expect('money and no advances module: no approval', pg_temp.decide('paid', 'lcd-paid-001'), 'no:advance_module_required');
INSERT INTO order_advance_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
SELECT pg_temp.expect('money and no advance decision: no approval', pg_temp.decide('paid', 'lcd-paid-002'), 'no:advance_decision_required');
SELECT pg_temp.expect('a rejection does not need it', pg_temp.decide('paid', 'lcd-paid-003', 'rejected'), 'ok v1 replayed=false');
SELECT pg_temp.expect('the advance is marked pending',
  pg_temp.svc(format('select public.record_order_advance_decision(%L,%L,%L,%L,0,%L,NULL,%L,NULL)',
    pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('paid'), 'lcd-adv-0001', 'pending', 'por revisar')) ->> 'ok', 'true');
SELECT pg_temp.expect('with the advance pending the approval is recorded', pg_temp.decide('paid', 'lcd-paid-004', 'approved', 1), 'ok v2 replayed=false');
SELECT pg_temp.expect('the record says pending and nothing returned',
  (SELECT concat_ws(',', facts ->> 'advance_decision', (facts ->> 'refunded')::numeric(12,2), (facts ->> 'paid_confirmed')::numeric(12,2))
     FROM late_cancellation_decisions WHERE order_id = pg_temp.uid('paid') AND version = 2), 'pending,0.00,5.00');
SELECT pg_temp.expect('and the case stays open while pending', pg_temp.resolve_case('paid'), 'advance_decision_pending');

-- ---------------- 4. inconsistent decisions and closures ----------------
INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('gone'), pg_temp.uid('acc'), now(), 'synthetic');
SELECT pg_temp.expect('a delivered order cannot be approved', pg_temp.decide('gone', 'lcd-gone-001'), 'no:order_closed');
SELECT pg_temp.expect('but the request can be rejected', pg_temp.decide('gone', 'lcd-gone-002', 'rejected'), 'ok v1 replayed=false');
SELECT pg_temp.expect('a decided case closes', pg_temp.resolve_case('gone'), 'resolved');
SELECT pg_temp.expect('a closed case takes no new decision', pg_temp.decide('gone', 'lcd-gone-003', 'approved', 1), 'no:case_closed');
UPDATE late_cancellation_settings SET decisions_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('with decisions off a case closes as before', pg_temp.resolve_case('closed'), 'resolved');

-- ---------------- 5. observations ----------------
SELECT pg_temp.expect('an observation is added', pg_temp.note('plain', 'lcd-note-001'), 'false');
SELECT pg_temp.expect('a retry is not a second one', pg_temp.note('plain', 'lcd-note-001'), 'true');
SELECT pg_temp.expect('the same key with other text is refused', pg_temp.note('plain', 'lcd-note-001', 'otro'), 'ERR:22023');
SELECT pg_temp.expect('commercial cannot', pg_temp.note('plain', 'lcd-note-002', 'x', 'comm'), 'ERR:42501');
SELECT pg_temp.expect('another account cannot', pg_temp.note('plain', 'lcd-note-003', 'x', 'foreign', 'accb'), 'ERR:42501');

-- ---------------- 6. row-level security and privileges ----------------
SELECT pg_temp.expect('Logistics reads the history', pg_temp.run('logi', 'SELECT (count(*) > 0)::text FROM late_cancellation_decisions'), 'true');
SELECT pg_temp.expect('commercial reads nothing', pg_temp.run('comm', 'SELECT count(*)::text FROM late_cancellation_decisions'), '0');
SELECT pg_temp.expect('another account reads nothing',
  concat_ws(',', pg_temp.run('foreign', 'SELECT count(*)::text FROM late_cancellation_decisions'), pg_temp.run('foreign', 'SELECT count(*)::text FROM late_cancellation_review_notes')), '0,0');
SELECT pg_temp.expect('a person cannot: ' || what, pg_temp.run('sup', q), 'ERR:42501')
  FROM (VALUES
    ('name an approver', format('INSERT INTO late_cancellation_approvers (account_id, user_id, approval_reference) VALUES (%L, %L, ''x'') RETURNING ''x''', pg_temp.uid('acc'), pg_temp.uid('logi'))),
    ('read the approvers', 'SELECT count(*)::text FROM late_cancellation_approvers'),
    ('delete a decision', 'DELETE FROM late_cancellation_decisions RETURNING ''x'''),
    ('switch decisions on', 'UPDATE late_cancellation_settings SET decisions_enabled = TRUE RETURNING ''x'''),
    ('call the writer', format('SELECT record_late_cancellation_decision(%L,%L,%L,''lcd-direct-01'',0,''approved'',''x'',''x'')::text', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.req('plain')))) x(what, q);

SELECT 'LATE_CANCELLATION_DECISIONS=PASS checks=' || n FROM counted;
ROLLBACK;
