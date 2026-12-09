-- Behaviour test for 20270111000000_late_cancellation_execution_and_returns: execute an approved late cancellation (off by default),
-- return of its parcel through the existing flow, and the targets of the candidate search.
-- Disposable database with ALL migrations applied. One transaction that ends in ROLLBACK, synthetic data only. Approvers are TEST people.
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


CREATE FUNCTION pg_temp.exec(p_order text, p_key text, p_version int DEFAULT 1, p_actor text DEFAULT 'sup', p_ack boolean DEFAULT FALSE,
                             p_reason text DEFAULT 'anulación aprobada') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.execute_late_cancellation(%L,%L,%L,%L,%s,%L,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor),
                          pg_temp.req(p_order), p_key, p_version, p_reason, p_ack));
  IF j ? 'err' OR j ->> 'ok' = 'false' THEN
    IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: a refused execution changed a business row'; END IF;
  END IF;
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j ->> 'err', ':', 1) || ':' || split_part(j ->> 'err', ':', 2); END IF;
  IF j ->> 'ok' = 'false' THEN RETURN 'no:' || (j ->> 'reason'); END IF;
  RETURN 'ok replayed=' || (j ->> 'replayed');
END $$;
-- everything a cancellation must keep
CREATE FUNCTION pg_temp.kept() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_documents x),
    (SELECT string_agg(x.tracking_number || x.tracking_code, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT count(*)::text FROM order_cancellation_refunds)))
$$;
CREATE FUNCTION pg_temp.back(p_order text, p_actor text DEFAULT 'logi') RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN j ? 'err' THEN 'ERR:' || split_part(j ->> 'err', ':', 1) WHEN j ->> 'ok' = 'false' THEN 'no:' || (j ->> 'reason')
              ELSE 'ok created=' || (j ->> 'created') END
    FROM pg_temp.svc(format('select public.open_cancellation_return_case(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor),
                            pg_temp.uid(p_order), 'paquete por recuperar')) j
$$;

INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
INSERT INTO late_cancellation_settings (account_id, requests_enabled, decisions_enabled) SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb');
INSERT INTO late_cancellation_approvers (account_id, user_id, approval_reference)
  SELECT pg_temp.uid('acc'), v, 'TEST-ONLY' FROM ids WHERE k IN ('sup','logi');
INSERT INTO order_advance_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);

DO $$
DECLARE o text;
BEGIN
  FOREACH o IN ARRAY ARRAY['moving','paid','changed','pending_pay','refused','warehouse','live'] LOOP
    PERFORM pg_temp.mk_order(o);
    PERFORM pg_temp.mk_voucher('v_' || o, o);
    IF o <> 'warehouse' THEN PERFORM pg_temp.mk_shipment(o, 'in_transit'); END IF;
  END LOOP;
  INSERT INTO order_payments (id, account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name, registered_at, confirmed_at, confirmed_by_name)
    VALUES (gen_random_uuid(), pg_temp.uid('acc'), pg_temp.uid('paid'), 'LCX-pay', 5, 'advance', now(), 'confirmed', 'synthetic', now(), now(), 'synthetic');
END $$;
SELECT pg_temp.expect('request: ' || o, left(pg_temp.ask(o, 'lcx-req-' || o), 12), 'created=true')
  FROM unnest(ARRAY['moving','paid','changed','pending_pay','refused','warehouse','live']) o;
SELECT pg_temp.expect('advance marked pending',
  pg_temp.svc(format('select public.record_order_advance_decision(%L,%L,%L,%L,0,%L,NULL,%L,NULL)',
    pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('paid'), 'lcx-adv-0001', 'pending', 'por revisar')) ->> 'ok', 'true');
SELECT pg_temp.expect('approved: ' || o, pg_temp.decide(o, 'lcx-dec-' || o), 'ok v1 replayed=false')
  FROM unnest(ARRAY['moving','paid','changed','pending_pay','warehouse']) o;
SELECT pg_temp.expect('rejected', pg_temp.decide('refused', 'lcx-dec-refused', 'rejected'), 'ok v1 replayed=false');

-- ---------------- 1. off by default ----------------
SELECT pg_temp.expect('no account has execution on', (SELECT count(*)::text FROM late_cancellation_settings WHERE execution_enabled AND account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))), '0');
SELECT pg_temp.expect('an approval alone executes nothing', pg_temp.exec('moving', 'lcx-off-0001'), 'ERR:42501:feature_disabled');
UPDATE late_cancellation_settings SET execution_enabled = TRUE WHERE account_id = pg_temp.uid('acc');

-- ---------------- 2. refusals ----------------
SELECT pg_temp.expect('commercial is not an approver', pg_temp.exec('moving', 'lcx-comm-001', 1, 'comm'), 'ERR:42501:approver_required');
SELECT pg_temp.expect('an outdated screen is told', pg_temp.exec('moving', 'lcx-stale-01', 2), 'no:stale_version');
SELECT pg_temp.expect('a rejection is not executable', pg_temp.exec('refused', 'lcx-rej-0001'), 'no:no_approval');
UPDATE order_shipments SET logistic_status = 'at_destination', destination_episode = 1, destination_entered_at = now() WHERE order_id = pg_temp.uid('changed');
SELECT pg_temp.expect('the order moved since the approval', pg_temp.exec('changed', 'lcx-chg-0001'), 'no:facts_changed');
INSERT INTO order_payments (id, account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name, registered_at)
  VALUES (gen_random_uuid(), pg_temp.uid('acc'), pg_temp.uid('pending_pay'), 'LCX-rec', 3, 'advance', now(), 'recorded', 'synthetic', now());
SELECT pg_temp.expect('unconfirmed money blocks it', pg_temp.exec('pending_pay', 'lcx-rec-0001'), 'no:unconfirmed_payments');
SELECT pg_temp.expect('with money, Logistics cannot', pg_temp.exec('paid', 'lcx-paid-001', 1, 'logi', TRUE), 'no:supervisor_required');
SELECT pg_temp.expect('and the Supervisor must acknowledge it', pg_temp.exec('paid', 'lcx-paid-002'), 'no:paid_requires_ack');
SELECT pg_temp.expect('nothing was cancelled by any refusal', (SELECT count(*)::text FROM order_cancellations WHERE account_id = pg_temp.uid('acc')), '0');

-- ---------------- 3. execution ----------------
CREATE TEMP TABLE before AS SELECT pg_temp.kept() AS h;
SELECT pg_temp.expect('executed', pg_temp.exec('moving', 'lcx-ok-00001', 1, 'logi'), 'ok replayed=false');
SELECT pg_temp.expect('a retry is the same execution', pg_temp.exec('moving', 'lcx-ok-00001', 1, 'logi'), 'ok replayed=true');
SELECT pg_temp.expect('the same key with another reason is refused', pg_temp.exec('moving', 'lcx-ok-00001', 1, 'logi', FALSE, 'otro'), 'ERR:22023:request_key_conflict');
SELECT pg_temp.expect('a second execution finds it cancelled', pg_temp.exec('moving', 'lcx-ok-00002', 1, 'logi'), 'no:order_cancelled');
SELECT pg_temp.expect('executed with money', pg_temp.exec('paid', 'lcx-paid-003', 1, 'sup', TRUE), 'ok replayed=false');
SELECT pg_temp.expect('orders, payments, vouchers, guide and messages are kept, nothing returned', pg_temp.kept(), (SELECT h FROM before));
SELECT pg_temp.expect('tracking stopped and a return of money flagged, not made',
  (SELECT concat_ws(',', s.tracking_state, c.refund_required, c.customer_notice) FROM order_cancellations c
     JOIN order_shipments s ON s.order_id = c.order_id WHERE c.order_id = pg_temp.uid('paid')), 'stopped,t,not_requested');
SELECT pg_temp.expect('who executed, on which approval', (SELECT concat_ws(',', count(*), min(decision_version), min(approval_reference)) FROM late_cancellation_executions WHERE account_id = pg_temp.uid('acc')), '2,1,TEST-ONLY');
DO $$
BEGIN
  BEGIN DELETE FROM late_cancellation_executions; RAISE EXCEPTION 'FAIL deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
SELECT pg_temp.expect('the case closes with its resolution', pg_temp.resolve_case('moving'), 'resolved');

-- ---------------- 4. the parcel comes back ----------------
SELECT pg_temp.expect('returns are off by default', pg_temp.back('moving'), 'ERR:42501');
INSERT INTO non_pickup_case_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
INSERT INTO non_pickup_unit_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
SELECT pg_temp.expect('an order that was not cancelled has no return', pg_temp.back('live'), 'no:not_a_late_cancellation');
SELECT pg_temp.expect('commercial cannot open it', pg_temp.back('moving', 'comm'), 'ERR:42501');
SELECT pg_temp.expect('a parcel that never left has nothing to return',
  concat_ws(',', pg_temp.exec('warehouse', 'lcx-wh-00001'), pg_temp.back('warehouse')), 'ok replayed=false,no:nothing_to_return');
SELECT pg_temp.expect('return case opened', pg_temp.back('moving'), 'ok created=true');
SELECT pg_temp.expect('only once', pg_temp.back('moving'), 'ok created=false');
SELECT pg_temp.expect('no arrival date and no age', (SELECT concat_ws(',', origin, arrival_date IS NULL, management_status) FROM non_pickup_cases WHERE order_id = pg_temp.uid('moving')), 'cancellation,t,in_review');
CREATE FUNCTION pg_temp.case_of(p_order text) RETURNS uuid LANGUAGE sql AS $$ SELECT id FROM non_pickup_cases WHERE order_id = pg_temp.uid(p_order) $$;
SELECT pg_temp.expect('the shared tray lists it without D+20 / D+30',
  pg_temp.svc(format('select to_jsonb(x) from public.list_non_pickup_tracking(%L,%L,%L) x where x.case_id = %L', pg_temp.uid('acc'), pg_temp.uid('logi'), 'active', pg_temp.case_of('moving'))) ->> 'age_bucket',
  'not_applicable');
SELECT pg_temp.expect('return started',
  pg_temp.svc(format('select public.apply_non_pickup_case_action(%L,%L,%L,%L,1,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.case_of('moving'), 'lcx-ret-0001', 'start_return', 'pedido a la agencia')) ->> 'ok', 'true');
DO $$
DECLARE r uuid := gen_random_uuid(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.confirm_non_pickup_return(%L,%L,%L,%L,2,%L,%L,%L,%L,%L,10,%L)',
    pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.case_of('moving'), 'lcx-ret-0002', 'recibido', r,
    'account-' || pg_temp.uid('acc') || '/orders/' || pg_temp.uid('moving') || '/return-receipts/' || r || '/f.jpg',
    repeat('a', 64), 'image/jpeg', 'intact'));
  PERFORM pg_temp.expect('physical return confirmed with evidence', j ->> 'status', 'returned');
END $$;
SELECT pg_temp.expect('verified as available',
  pg_temp.svc(format('select public.verify_non_pickup_unit(%L,%L,%L,%L,0,TRUE,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.case_of('moving'), 'lcx-ver-0001', 'intact', 'revisado')) ->> 'status', 'available');
SELECT pg_temp.expect('the ledger says it is a cancellation return',
  pg_temp.svc(format('select public.get_non_pickup_case_ledger(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.case_of('moving'))) ->> 'milestone', 'cancellation_return');
SELECT pg_temp.expect('a sale is still not authorised',
  (SELECT public.non_pickup_unit_blockers(pg_temp.uid('acc'), id) @> ARRAY['authorization_pending'] FROM non_pickup_recovered_units WHERE case_id = pg_temp.case_of('moving'))::text, 'true');

-- ---------------- 5. candidate search targets and privileges ----------------
CREATE FUNCTION pg_temp.targets(p_actor text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(j ->> 'n', 'ERR:' || split_part(j ->> 'err', ':', 1))
    FROM pg_temp.svc(format('select jsonb_build_object(''n'', count(*)) from public.list_recovery_identification_targets(%L,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor))) j
$$;
SELECT pg_temp.expect('identification is off by default', pg_temp.targets('logi'), 'ERR:42501');
INSERT INTO recovery_candidate_settings (account_id, identification_enabled) VALUES (pg_temp.uid('acc'), TRUE);
SELECT pg_temp.expect('open requests are targets', (pg_temp.targets('logi')::int > 0)::text, 'true');
SELECT pg_temp.expect('commercial gets none', pg_temp.targets('comm'), 'ERR:42501');
SELECT pg_temp.expect('Logistics reads the executions', pg_temp.run('logi', 'SELECT (count(*) > 0)::text FROM late_cancellation_executions'), 'true');
SELECT pg_temp.expect('another account reads none', pg_temp.run('foreign', 'SELECT count(*)::text FROM late_cancellation_executions'), '0');
SELECT pg_temp.expect('a person cannot: ' || what, pg_temp.run('sup', q), 'ERR:42501')
  FROM (VALUES
    ('switch execution on', 'UPDATE late_cancellation_settings SET execution_enabled = TRUE RETURNING ''x'''),
    ('call the executor', format('SELECT execute_late_cancellation(%L,%L,%L,''lcx-direct-01'',1,''x'')::text', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.req('live'))),
    ('open a return directly', format('SELECT open_cancellation_return_case(%L,%L,%L,''x'')::text', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('moving')))) x(what, q);

SELECT 'LATE_CANCELLATION_EXECUTION=PASS checks=' || n FROM counted;
ROLLBACK;
