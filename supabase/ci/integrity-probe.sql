-- DIAGNOSTIC PROBE (Fase 3 · F3-05A). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/integrity-probe.sql
-- It OBSERVES what the current code allows after an order is cancelled (R1 money, R3 manual delivery, R6 logistics). It asserts NO business policy and changes
-- NO function: every "PROBE <id> :: <observed>" line is a fact, every "FIXTURE_ERROR" makes the probes that depend on it INCONCLUSIVE.
-- One transaction that ends in ROLLBACK, synthetic data only. The fixtures are the ones of the F3-03A test.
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
    INSERT INTO auth.users (id, email) VALUES (u, 'ip-' || kk || '@example.invalid');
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


-- ---------------------------------------------------------------------------------------------------------------------------------------------
-- Probe helpers. Nothing below asserts a business rule: every line "PROBE <id> :: <observed>" is a fact about what TODAY'S code does.
-- A fixture that cannot be built prints "FIXTURE_ERROR" and the probes that depend on it are INCONCLUSIVE, not "not reproduced".
-- ---------------------------------------------------------------------------------------------------------------------------------------------
CREATE FUNCTION pg_temp.probe(p_id text, p_observed text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN RAISE NOTICE 'PROBE % :: %', p_id, p_observed; END $$;

-- a fixture step: runs as the owner; a failure is reported and swallowed (its own savepoint)
CREATE FUNCTION pg_temp.fx(p_name text, p_sql text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'FIXTURE_ERROR % :: % %', p_name, SQLSTATE, SQLERRM;
END $$;

-- the service-role call, as text
CREATE FUNCTION pg_temp.call(p_sql text) RETURNS text LANGUAGE sql AS $$ SELECT pg_temp.svc(p_sql)::text $$;

CREATE FUNCTION pg_temp.snap(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT format('payments=%s confirmed=%s cancelled=%s manual_delivery=%s finalized=%s tracking=%s logistics=%s alerts_open=%s incidents_open=%s',
    (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid(p_order) AND status = 'confirmed'),
    (SELECT count(*) FROM order_cancellations WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_manual_deliveries WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_finalizations WHERE order_id = pg_temp.uid(p_order) AND cleared_at IS NULL),
    (SELECT COALESCE(string_agg(tracking_state || '/' || COALESCE(logistic_status, 'registered'), ','), '-') FROM order_shipments WHERE order_id = pg_temp.uid(p_order)),
    (SELECT COALESCE(string_agg(status, ','), '-') FROM order_logistics WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_shipment_alerts WHERE order_id = pg_temp.uid(p_order) AND status IN ('open', 'acknowledged')),
    (SELECT count(*) FROM logistics_incidents WHERE subject_id = pg_temp.uid(p_order) AND status <> 'resolved'))
$$;

CREATE FUNCTION pg_temp.cancel(p_order text, p_actor text DEFAULT 'logi', p_ack boolean DEFAULT FALSE, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.call(format('select public.cancel_order_confirmation(%L,%L,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid(p_order), 'probe', p_ack))
$$;

-- an order whose payments are in the given state: amounts are synthetic
CREATE FUNCTION pg_temp.pay(p_order text, p_key text, p_amount text, p_confirm boolean) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE r jsonb; v uuid;
BEGIN
  r := pg_temp.svc(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid(p_order), p_key, p_amount, 'advance', now()));
  v := (r->>'payment_id')::uuid;
  IF v IS NULL THEN RAISE NOTICE 'FIXTURE_ERROR pay % :: %', p_key, r; RETURN NULL; END IF;
  IF p_confirm THEN
    r := pg_temp.svc(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), v));
    IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE NOTICE 'FIXTURE_ERROR confirm % :: %', p_key, r; END IF;
  END IF;
  RETURN v;
END $$;

-- a logistics row in a given state (the transition guard is bypassed on purpose: the state is the fixture, not what is under test)
CREATE FUNCTION pg_temp.logistics(p_order text, p_status text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_voucher text := 'v_' || p_order;
BEGIN
  PERFORM pg_temp.mk_voucher(v_voucher, p_order);
  ALTER TABLE order_logistics DISABLE TRIGGER order_logistics_guard;
  BEGIN
    INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at, packaging_started_at, packaging_started_by)
      VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), p_status, pg_temp.uid(v_voucher), now(),
              CASE WHEN p_status = 'packing' THEN now() END, CASE WHEN p_status = 'packing' THEN pg_temp.uid('sup') END);
  EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FIXTURE_ERROR logistics % % :: % %', p_order, p_status, SQLSTATE, SQLERRM;
  END;
  ALTER TABLE order_logistics ENABLE TRIGGER order_logistics_guard;
END $$;

-- ready_for_dispatch, the way F3-03A's fixture builds it
CREATE FUNCTION pg_temp.packed(p_order text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_evid uuid := gen_random_uuid(); v_dispatch uuid := gen_random_uuid(); v_voucher text := 'vp_' || p_order;
BEGIN
  PERFORM pg_temp.mk_voucher(v_voucher, p_order);
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, source_message_id, uploaded_by)
    VALUES (v_evid, pg_temp.uid('acc'), pg_temp.uid(p_order), 'evidence', 'active', 'direct', 'IP-evid-' || p_order, 'account-' || pg_temp.uid('acc') || '/orders/x/evidence/' || p_order || '.jpg',
            'e.jpg', 'image/jpeg', 10, encode(sha256(convert_to('ip-evid-' || p_order, 'UTF8')), 'hex'), 'chat_message', pg_temp.uid('msg_' || p_order), pg_temp.uid('sup'));
  INSERT INTO order_template_dispatches (id, account_id, order_id, request_key, evidence_document_id, conversation_id, template_name, template_language, actor_user_id)
    VALUES (v_dispatch, pg_temp.uid('acc'), pg_temp.uid(p_order), 'IP-pack-' || p_order, v_evid, pg_temp.uid('conv_' || p_order), 'tpl', 'es', pg_temp.uid('sup'));
  ALTER TABLE order_logistics DISABLE TRIGGER order_logistics_guard;
  INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at, evidence_document_id, packaging_started_at, packaging_completed_at, packaging_completed_by, completed_dispatch_id)
    VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), 'ready_for_dispatch', pg_temp.uid(v_voucher), now(), v_evid, now(), now(), pg_temp.uid('sup'), v_dispatch);
  ALTER TABLE order_logistics ENABLE TRIGGER order_logistics_guard;
END $$;

DO $$
DECLARE
  k text; r jsonb; v_pay uuid; v_pay2 uuid; v_before text;
BEGIN
  FOREACH k IN ARRAY ARRAY['r1a','r1b','r1c','r1d','r1e','r3a','r3b','r3c','r6a','r6b','r6c','r6d','r6e','r6f','r6g','rcc','rzz'] LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('rfx', 'accb', 'foreign');
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
  INSERT INTO late_cancellation_settings (account_id, requests_enabled) VALUES (pg_temp.uid('acc'), TRUE);

  -- ================= R1: money after the cancellation =================
  -- R1-1: a RECORDED payment, a logistics cancellation, then the confirmation
  v_pay := pg_temp.pay('r1a', 'ip-r1a', '5', FALSE);
  PERFORM pg_temp.probe('R1-1a before', pg_temp.snap('r1a'));
  PERFORM pg_temp.probe('R1-1b logistics cancels with a RECORDED payment', pg_temp.cancel('r1a'));
  PERFORM pg_temp.probe('R1-1c supervisor confirms that payment AFTER the cancellation', pg_temp.call(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), v_pay)));
  PERFORM pg_temp.probe('R1-1d state: the audit row keeps refund_required while money is now confirmed', pg_temp.snap('r1a')
    || ' | audit refund_required=' || (SELECT refund_required FROM order_cancellations WHERE order_id = pg_temp.uid('r1a')) || ' paid_confirmed=' || (SELECT paid_confirmed FROM order_cancellations WHERE order_id = pg_temp.uid('r1a'))
    || ' | financial=' || (SELECT financial_status || '/' || paid_confirmed FROM order_financials WHERE order_id = pg_temp.uid('r1a')));
  PERFORM pg_temp.probe('R1-1e repeat the confirmation', pg_temp.call(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), v_pay)));
  PERFORM pg_temp.probe('R1-1f register a NEW payment after the cancellation', pg_temp.call(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('r1a'), 'ip-r1a-2', '5', 'advance', now())));
  PERFORM pg_temp.probe('R1-1g repeat the cancellation', pg_temp.cancel('r1a'));

  -- R1-2: a recorded payment, the cancellation, then the REJECTION
  v_pay := pg_temp.pay('r1b', 'ip-r1b', '5', FALSE);
  PERFORM pg_temp.probe('R1-2a cancel', pg_temp.cancel('r1b'));
  PERFORM pg_temp.probe('R1-2b reject the recorded payment after the cancellation', pg_temp.call(format('select public.reject_order_payment(%L,%L,%L,1,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_pay, 'probe')));

  -- R1-3: CONFIRMED money
  v_pay := pg_temp.pay('r1c', 'ip-r1c', '5', TRUE);
  PERFORM pg_temp.probe('R1-3a logistics cancels with CONFIRMED money', pg_temp.cancel('r1c', 'logi'));
  PERFORM pg_temp.probe('R1-3b supervisor without acknowledgement', pg_temp.cancel('r1c', 'sup'));
  PERFORM pg_temp.probe('R1-3c supervisor with acknowledgement', pg_temp.cancel('r1c', 'sup', TRUE));
  PERFORM pg_temp.probe('R1-3d void the confirmed payment after the cancellation', pg_temp.call(format('select public.void_order_payment(%L,%L,%L,2,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), v_pay, 'probe')));
  PERFORM pg_temp.probe('R1-3e state after the void', pg_temp.snap('r1c') || ' | audit refund_required=' || (SELECT refund_required FROM order_cancellations WHERE order_id = pg_temp.uid('r1c'))
    || ' paid_confirmed=' || (SELECT paid_confirmed FROM order_cancellations WHERE order_id = pg_temp.uid('r1c')) || ' | financial=' || (SELECT financial_status || '/' || paid_confirmed FROM order_financials WHERE order_id = pg_temp.uid('r1c')));
  PERFORM pg_temp.probe('R1-3f the payment rows are all preserved', (SELECT string_agg(status, ',' ORDER BY registered_at) FROM order_payments WHERE order_id = pg_temp.uid('r1c')));

  -- R1-4: correct a confirmed payment after the cancellation
  v_pay := pg_temp.pay('r1d', 'ip-r1d', '5', TRUE);
  PERFORM pg_temp.cancel('r1d', 'sup', TRUE);
  PERFORM pg_temp.probe('R1-4 correct_order_payment after the cancellation (void + new payment in one transaction)',
    pg_temp.call(format('select public.correct_order_payment(%L,%L,%L,NULL,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), v_pay, 'probe', 'ip-r1d-fix', '4', 'advance', now())));
  PERFORM pg_temp.probe('R1-4b payments after that call', (SELECT string_agg(status, ',' ORDER BY registered_at) FROM order_payments WHERE order_id = pg_temp.uid('r1d')));

  -- ================= R3: manual delivery after the cancellation =================
  PERFORM pg_temp.packed('r3a');
  PERFORM pg_temp.probe('R3-1a a packed order, before', pg_temp.snap('r3a'));
  PERFORM pg_temp.probe('R3-1b cancel (no money)', pg_temp.cancel('r3a'));
  PERFORM pg_temp.probe('R3-1c manual delivery AFTER the cancellation', pg_temp.call(format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r3a'), 'probe')));
  PERFORM pg_temp.probe('R3-1d final state', pg_temp.snap('r3a'));
  PERFORM pg_temp.probe('R3-1e repeat the manual delivery', pg_temp.call(format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r3a'), 'probe')));
  PERFORM pg_temp.probe('R3-1f repeat the cancellation of a delivered-by-hand order', pg_temp.cancel('r3a'));

  -- R3-2: fully paid, cancelled with acknowledgement, then delivered by hand: can it end "finalized"?
  PERFORM pg_temp.packed('r3b');
  PERFORM pg_temp.pay('r3b', 'ip-r3b', '10', TRUE);
  PERFORM pg_temp.probe('R3-2a paid in full', (SELECT financial_status FROM order_financials WHERE order_id = pg_temp.uid('r3b')));
  PERFORM pg_temp.probe('R3-2b supervisor cancels with acknowledgement', pg_temp.cancel('r3b', 'sup', TRUE));
  PERFORM pg_temp.probe('R3-2c manual delivery', pg_temp.call(format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('r3b'), 'probe')));
  PERFORM pg_temp.probe('R3-2d final state (finalized = the conversation may go back to Commercial)', pg_temp.snap('r3b')
    || ' | finalization source=' || COALESCE((SELECT source FROM order_finalizations WHERE order_id = pg_temp.uid('r3b')), '-'));

  -- R3-3: not packed at all
  PERFORM pg_temp.cancel('r3c');
  PERFORM pg_temp.probe('R3-3 manual delivery of a cancelled order that was never packed', pg_temp.call(format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r3c'), 'probe')));

  -- ================= R6: logistics operations after the cancellation =================
  -- voucher_validated -> start packaging
  PERFORM pg_temp.logistics('r6a', 'voucher_validated');
  PERFORM pg_temp.probe('R6-1a voucher_validated, before', pg_temp.snap('r6a'));
  PERFORM pg_temp.cancel('r6a');
  PERFORM pg_temp.probe('R6-1b start packaging AFTER the cancellation', pg_temp.call(format('select public.start_order_packaging(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r6a'))));
  PERFORM pg_temp.probe('R6-1c state', pg_temp.snap('r6a'));
  -- packing -> begin a template dispatch (creates a row: guarded on INSERT)
  PERFORM pg_temp.logistics('r6b', 'packing');
  PERFORM pg_temp.cancel('r6b');
  PERFORM pg_temp.probe('R6-2a begin a template dispatch AFTER the cancellation', pg_temp.call(format('select public.begin_template_dispatch(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r6b'), 'ip-r6b', 'tpl', 'es')));
  PERFORM pg_temp.probe('R6-2b state', pg_temp.snap('r6b'));
  -- ready_for_dispatch -> start packaging / dispatch
  PERFORM pg_temp.packed('r6c');
  PERFORM pg_temp.cancel('r6c');
  PERFORM pg_temp.probe('R6-3a ready_for_dispatch: start packaging after the cancellation', pg_temp.call(format('select public.start_order_packaging(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r6c'))));
  PERFORM pg_temp.probe('R6-3b ready_for_dispatch: begin a template dispatch after the cancellation', pg_temp.call(format('select public.begin_template_dispatch(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r6c'), 'ip-r6c', 'tpl', 'es')));
  -- an uploaded voucher still pending review: validate it after the cancellation
  PERFORM pg_temp.mk_voucher('v_r6d', 'r6d');
  PERFORM pg_temp.cancel('r6d');
  PERFORM pg_temp.probe('R6-4a validate a pending voucher AFTER the cancellation',
    pg_temp.call(format('select public.review_order_document(%L,%L,%L,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('v_r6d'), 'validate')));
  PERFORM pg_temp.probe('R6-4b state (INCONCLUSIVE if 4a answered a data-quality refusal)', pg_temp.snap('r6d') || ' | voucher=' || (SELECT status FROM order_documents WHERE id = pg_temp.uid('v_r6d')));
  -- shipment: register / correct the guide after the cancellation
  PERFORM pg_temp.mk_shipment('r6e', 'in_transit');
  PERFORM pg_temp.cancel('r6e');
  PERFORM pg_temp.probe('R6-5a shipment after the cancellation', pg_temp.snap('r6e'));
  PERFORM pg_temp.probe('R6-5b correct the guide of a cancelled order', pg_temp.call(format('select public.correct_order_shipment_identifier(%L,%L,%L,%L,%L,NULL,%L)',
    pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('r6e'), '87654321', 'ZZ99', '2026-07-18T13:30:00Z'::timestamptz)));
  PERFORM pg_temp.probe('R6-5c a Shalom answer arrives after the cancellation', pg_temp.call(format(
    'select public.apply_shipment_poll(%L,%L,NULL,2,%L,%L,%L,%L,200,10,%L,%L::jsonb,%L,NULL,NULL,FALSE,NULL,%L)',
    pg_temp.uid('acc'), pg_temp.uid('r6e'), '2026-07-18T14:00:00Z'::timestamptz, '2026-07-18T14:00:00Z'::timestamptz, 'cron', 'ok', 'at_destination', '{}', 'h', '2026-07-18T14:00:00Z'::timestamptz)));
  PERFORM pg_temp.probe('R6-5d state after both', pg_temp.snap('r6e'));
  -- manual stop / refresh on a cancelled order
  PERFORM pg_temp.mk_shipment('r6f', 'at_destination', 'active', 'alerted_15d');
  PERFORM pg_temp.cancel('r6f');
  PERFORM pg_temp.probe('R6-6 the existing pickup evaluation of a cancelled order', COALESCE((SELECT outcome FROM public.shalom_no_pickup_evaluate(pg_temp.uid('acc'), 16, '2026-07-18T14:00:00Z') WHERE order_id = pg_temp.uid('r6f')), 'none'));

  -- ================= C: an order at the agency, with an open late-cancellation request =================
  PERFORM pg_temp.mk_shipment('rcc', 'at_destination', 'active', 'alerted_15d');
  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'ip-rcc', pg_temp.uid('rcc'), 'probe'));
  PERFORM pg_temp.probe('C-1 request at destination', r::text);
  PERFORM pg_temp.probe('C-2 before', pg_temp.snap('rcc'));
  PERFORM pg_temp.probe('C-3 logistics cancels an order at the agency (no confirmed money)', pg_temp.cancel('rcc'));
  PERFORM pg_temp.probe('C-4 after (AUD-12 incident, alerts, shipment)', pg_temp.snap('rcc'));

  -- ================= E / F: evidence preserved, accounts and roles =================
  PERFORM pg_temp.probe('E-1 nothing was deleted by any cancellation above', format('payments=%s documents=%s cancellations=%s events=%s',
    (SELECT count(*) FROM order_payments), (SELECT count(*) FROM order_documents), (SELECT count(*) FROM order_cancellations), (SELECT count(*) FROM order_shipment_events)));
  PERFORM pg_temp.probe('F-1 another account cancels our order', pg_temp.cancel('rzz', 'foreign', FALSE, 'accb'));
  PERFORM pg_temp.probe('F-2 commercial cancels', pg_temp.cancel('rzz', 'comm'));
  PERFORM pg_temp.probe('F-3 viewer cancels', pg_temp.cancel('rzz', 'viewer'));
  PERFORM pg_temp.probe('F-4 an authenticated user calls the function directly', pg_temp.run('sup', format('select public.cancel_order_confirmation(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('rzz'), 'probe')));
  PERFORM pg_temp.probe('F-5 the order of the other account is untouched', pg_temp.snap('rzz'));
  PERFORM pg_temp.probe('F-6 commercial confirms a payment', (SELECT pg_temp.call(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('comm'), gen_random_uuid()))));
END $$;

SELECT 'INTEGRITY_PROBE=COMPLETED (observations only, see the PROBE lines)' AS result;
ROLLBACK;
