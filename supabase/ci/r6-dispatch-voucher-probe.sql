-- DIAGNOSTIC PROBE (Fase 3 · F3-05B.2 / R6). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/r6-dispatch-voucher-probe.sql
-- It OBSERVES whether a CANCELLED order can still advance through begin_template_dispatch (and the dispatch chain after it) and through the review of its voucher.
-- It asserts NO business policy and changes NO function: every "PROBE <id> :: <observed>" line is a fact; every "FIXTURE_ERROR" makes the probes that depend
-- on it INCONCLUSIVE. Each result says whether the cancellation was the reason (a 23514 order_cancelled), another precondition, or an operation ACCEPTED.
-- One transaction that ends in ROLLBACK, synthetic data only. The fixtures are those of the F3-03A test and the F3-05A probe.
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


-- the same call, plus whether ANY business row (orders, money, logistics, documents, dispatches, messages, conversations, notifications...) changed
CREATE FUNCTION pg_temp.obs(p_id text, p_sql text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); r text;
BEGIN
  r := pg_temp.call(p_sql);
  PERFORM pg_temp.probe(p_id, r || ' | business_changed=' || (pg_temp.business() IS DISTINCT FROM v_before)::text);
END $$;

-- logistics in `packing` WITH the evidence selected: the minimum for begin_template_dispatch to reach its own checks
CREATE FUNCTION pg_temp.packing(p_order text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_evid uuid := gen_random_uuid(); v_voucher text := 'vk_' || p_order;
BEGIN
  PERFORM pg_temp.mk_voucher(v_voucher, p_order);
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, source_message_id, uploaded_by)
    VALUES (v_evid, pg_temp.uid('acc'), pg_temp.uid(p_order), 'evidence', 'active', 'direct', 'R6-evid-' || p_order, 'account-' || pg_temp.uid('acc') || '/orders/x/evidence/' || p_order || '.jpg',
            'e.jpg', 'image/jpeg', 10, encode(sha256(convert_to('r6-evid-' || p_order, 'UTF8')), 'hex'), 'chat_message', pg_temp.uid('msg_' || p_order), pg_temp.uid('sup'));
  ALTER TABLE order_logistics DISABLE TRIGGER order_logistics_guard;
  BEGIN
    INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at, evidence_document_id, packaging_started_at, packaging_started_by)
      VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), 'packing', pg_temp.uid(v_voucher), now(), v_evid, now(), pg_temp.uid('sup'));
  EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'FIXTURE_ERROR packing % :: % %', p_order, SQLSTATE, SQLERRM;
  END;
  ALTER TABLE order_logistics ENABLE TRIGGER order_logistics_guard;
END $$;

CREATE FUNCTION pg_temp.begin_sql(p_order text, p_key text, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT format('select public.begin_template_dispatch(%L,%L,%L,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid(p_order), p_key, 'tpl', 'es')
$$;
CREATE FUNCTION pg_temp.dispatch_of(p_order text) RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM order_template_dispatches WHERE order_id = pg_temp.uid(p_order) ORDER BY claimed_at DESC LIMIT 1
$$;
CREATE FUNCTION pg_temp.dstate(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT format('dispatches=%s [%s] logistics=%s cancelled=%s', (SELECT count(*) FROM order_template_dispatches WHERE order_id = pg_temp.uid(p_order)),
    (SELECT COALESCE(string_agg(status || '#' || attempt, ',' ORDER BY claimed_at), '-') FROM order_template_dispatches WHERE order_id = pg_temp.uid(p_order)),
    (SELECT COALESCE(string_agg(status, ','), '-') FROM order_logistics WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_cancellations WHERE order_id = pg_temp.uid(p_order)))
$$;
CREATE FUNCTION pg_temp.review_sql(p_doc text, p_action text, p_data text, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT format('select public.review_order_document(%L,%L,%L,%L,NULL,%L::jsonb)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid(p_doc), p_action, p_data)
$$;
CREATE FUNCTION pg_temp.vstate(p_order text, p_doc text) RETURNS text LANGUAGE sql AS $$
  SELECT format('voucher=%s reviewed_data=%s | logistics=%s | cancelled=%s', (SELECT status FROM order_documents WHERE id = pg_temp.uid(p_doc)),
    (SELECT COALESCE(reviewed_data::text, '-') FROM order_documents WHERE id = pg_temp.uid(p_doc)),
    (SELECT COALESCE(string_agg(status, ','), '-') FROM order_logistics WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_cancellations WHERE order_id = pg_temp.uid(p_order)))
$$;

DO $$
DECLARE k text; r jsonb; v_d uuid;
BEGIN
  FOREACH k IN ARRAY ARRAY['d0','d1','d2','d3','d4','d5','d6','v0','v1','v2','v3','v4','v5','v6','v7'] LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('rfx', 'accb', 'foreign');
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');

  -- ================= A. begin_template_dispatch =================
  -- A-0 CONTROL: not cancelled, evidence selected -> the function reaches its own insert
  PERFORM pg_temp.packing('d0');
  PERFORM pg_temp.probe('A-0a control state', pg_temp.dstate('d0'));
  PERFORM pg_temp.obs('A-0b control: begin on a NOT cancelled order', pg_temp.begin_sql('d0', 'r6-d0'));
  PERFORM pg_temp.probe('A-0c control after', pg_temp.dstate('d0'));
  PERFORM pg_temp.obs('A-0d control: the same key again (claimed less than 5 minutes ago)', pg_temp.begin_sql('d0', 'r6-d0'));
  PERFORM pg_temp.obs('A-0e control: another key while one is open', pg_temp.begin_sql('d0', 'r6-d0-other'));

  -- A-1 cancelled BEFORE the first begin
  PERFORM pg_temp.packing('d1');
  PERFORM pg_temp.probe('A-1a cancel', pg_temp.cancel('d1'));
  PERFORM pg_temp.obs('A-1b begin AFTER the cancellation (fresh key)', pg_temp.begin_sql('d1', 'r6-d1'));
  PERFORM pg_temp.obs('A-1c repeat', pg_temp.begin_sql('d1', 'r6-d1'));
  PERFORM pg_temp.probe('A-1d state', pg_temp.dstate('d1'));

  -- A-2 the window between begin and the send: begin, THEN cancel, then the next steps of the chain
  PERFORM pg_temp.packing('d2');
  PERFORM pg_temp.obs('A-2a begin (not yet cancelled)', pg_temp.begin_sql('d2', 'r6-d2'));
  v_d := pg_temp.dispatch_of('d2');
  PERFORM pg_temp.probe('A-2b cancel while the dispatch is claimed', pg_temp.cancel('d2'));
  PERFORM pg_temp.obs('A-2c mark_template_dispatch_sending AFTER the cancellation (the go-ahead to call Meta)',
    format('select public.mark_template_dispatch_sending(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_d));
  PERFORM pg_temp.probe('A-2d state', pg_temp.dstate('d2'));
  PERFORM pg_temp.obs('A-2e finish_template_dispatch as sent AFTER the cancellation (completes the packaging)',
    format('select public.finish_template_dispatch(%L,%L,%L,%L,NULL,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_d, 'sent', 'wamid.synthetic'));
  PERFORM pg_temp.probe('A-2f state', pg_temp.dstate('d2'));

  -- A-3 the retry branch: a FAILED dispatch is re-claimed by an UPDATE (the guard only covers INSERT)
  PERFORM pg_temp.packing('d3');
  PERFORM pg_temp.obs('A-3a begin', pg_temp.begin_sql('d3', 'r6-d3'));
  v_d := pg_temp.dispatch_of('d3');
  PERFORM pg_temp.obs('A-3b mark sending', format('select public.mark_template_dispatch_sending(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_d));
  PERFORM pg_temp.obs('A-3c finish as failed', format('select public.finish_template_dispatch(%L,%L,%L,%L,NULL,NULL,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_d, 'failed', 'probe_failed'));
  PERFORM pg_temp.probe('A-3d before the cancellation', pg_temp.dstate('d3'));
  PERFORM pg_temp.probe('A-3e cancel', pg_temp.cancel('d3'));
  PERFORM pg_temp.obs('A-3f begin with the SAME key AFTER the cancellation (retry of the failed dispatch)', pg_temp.begin_sql('d3', 'r6-d3'));
  PERFORM pg_temp.probe('A-3g state', pg_temp.dstate('d3'));
  PERFORM pg_temp.obs('A-3h and the go-ahead to send again', format('select public.mark_template_dispatch_sending(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_d));
  PERFORM pg_temp.probe('A-3i state', pg_temp.dstate('d3'));

  -- A-4 not packing: other preconditions (to tell them apart from the cancellation)
  PERFORM pg_temp.logistics('d4', 'voucher_validated');
  PERFORM pg_temp.cancel('d4');
  PERFORM pg_temp.obs('A-4 cancelled and only voucher_validated: refused by another precondition', pg_temp.begin_sql('d4', 'r6-d4'));

  -- A-5 roles and accounts (not cancelled, evidence selected)
  PERFORM pg_temp.packing('d5');
  PERFORM pg_temp.obs('A-5a commercial', pg_temp.begin_sql('d5', 'r6-d5', 'comm'));
  PERFORM pg_temp.obs('A-5b viewer', pg_temp.begin_sql('d5', 'r6-d5', 'viewer'));
  PERFORM pg_temp.obs('A-5c another account', pg_temp.begin_sql('d5', 'r6-d5', 'foreign', 'accb'));
  PERFORM pg_temp.probe('A-5d an authenticated user calls it directly', pg_temp.run('sup', pg_temp.begin_sql('d5', 'r6-d5', 'sup')));
  PERFORM pg_temp.probe('A-5e nothing was started by those', pg_temp.dstate('d5'));
  -- A-6 a cancelled order never packed (no logistics row at all)
  PERFORM pg_temp.cancel('d6');
  PERFORM pg_temp.obs('A-6 cancelled, no logistics row', pg_temp.begin_sql('d6', 'r6-d6'));

  -- ================= B. review of the voucher =================
  -- B-0 CONTROL: not cancelled, valid reviewed data
  PERFORM pg_temp.mk_voucher('vd0', 'v0');
  PERFORM pg_temp.obs('B-0a control: validate on a NOT cancelled order', pg_temp.review_sql('vd0', 'validate', '{"amount":"10.00","operation":"op-1"}'));
  PERFORM pg_temp.probe('B-0b control after', pg_temp.vstate('v0', 'vd0'));
  PERFORM pg_temp.obs('B-0c control: validate again (idempotent replay)', pg_temp.review_sql('vd0', 'validate', '{"amount":"10.00","operation":"op-1"}'));

  -- B-1 cancelled, pending voucher, valid reviewed data
  PERFORM pg_temp.mk_voucher('vd1', 'v1');
  PERFORM pg_temp.probe('B-1a before', pg_temp.vstate('v1', 'vd1'));
  PERFORM pg_temp.probe('B-1b cancel', pg_temp.cancel('v1'));
  PERFORM pg_temp.obs('B-1c validate AFTER the cancellation, with valid reviewed data', pg_temp.review_sql('vd1', 'validate', '{"amount":"10.00","operation":"op-2"}'));
  PERFORM pg_temp.obs('B-1d repeat', pg_temp.review_sql('vd1', 'validate', '{"amount":"10.00","operation":"op-2"}'));
  PERFORM pg_temp.probe('B-1e state', pg_temp.vstate('v1', 'vd1'));

  -- B-2 cancelled, a voucher already validated and a NEW one that would supersede it
  PERFORM pg_temp.mk_voucher('vd2a', 'v2');
  PERFORM pg_temp.obs('B-2a first voucher validated (not cancelled yet)', pg_temp.review_sql('vd2a', 'validate', '{"amount":"10.00","operation":"op-3"}'));
  PERFORM pg_temp.mk_voucher('vd2b', 'v2');
  PERFORM pg_temp.probe('B-2b cancel', pg_temp.cancel('v2'));
  PERFORM pg_temp.obs('B-2c validate the second voucher AFTER the cancellation (supersedes the first)', pg_temp.review_sql('vd2b', 'validate', '{"amount":"10.00","operation":"op-4"}'));
  PERFORM pg_temp.probe('B-2d first voucher', pg_temp.vstate('v2', 'vd2a'));
  PERFORM pg_temp.probe('B-2e second voucher', pg_temp.vstate('v2', 'vd2b'));

  -- B-3 correct / reject on a cancelled order (UPDATEs of the document: not covered by the INSERT guard)
  PERFORM pg_temp.mk_voucher('vd3', 'v3');
  PERFORM pg_temp.cancel('v3');
  PERFORM pg_temp.obs('B-3a correct the reviewed data AFTER the cancellation', pg_temp.review_sql('vd3', 'correct', '{"amount":"99.00"}'));
  PERFORM pg_temp.probe('B-3b state', pg_temp.vstate('v3', 'vd3'));
  PERFORM pg_temp.mk_voucher('vd4', 'v4');
  PERFORM pg_temp.cancel('v4');
  PERFORM pg_temp.obs('B-4a reject the voucher AFTER the cancellation', pg_temp.review_sql('vd4', 'reject', NULL));
  PERFORM pg_temp.probe('B-4b state', pg_temp.vstate('v4', 'vd4'));

  -- B-5 cancelled and the voucher has no reviewed data: refused by ANOTHER precondition
  PERFORM pg_temp.mk_voucher('vd5', 'v5');
  PERFORM pg_temp.cancel('v5');
  PERFORM pg_temp.obs('B-5 validate without reviewed data', pg_temp.review_sql('vd5', 'validate', NULL));

  -- B-6 cancelled with a logistics row already `packing`: refused by order_locked or by the cancellation?
  PERFORM pg_temp.mk_voucher('vd6', 'v6');
  PERFORM pg_temp.logistics('v6', 'packing');
  PERFORM pg_temp.cancel('v6');
  PERFORM pg_temp.obs('B-6 validate a voucher of a cancelled order that is already packing', pg_temp.review_sql('vd6', 'validate', '{"amount":"10.00","operation":"op-5"}'));

  -- B-7 roles and accounts
  PERFORM pg_temp.mk_voucher('vd7', 'v7');
  PERFORM pg_temp.obs('B-7a commercial', pg_temp.review_sql('vd7', 'validate', '{"amount":"10.00"}', 'comm'));
  PERFORM pg_temp.obs('B-7b viewer', pg_temp.review_sql('vd7', 'validate', '{"amount":"10.00"}', 'viewer'));
  PERFORM pg_temp.obs('B-7c another account', pg_temp.review_sql('vd7', 'validate', '{"amount":"10.00"}', 'foreign', 'accb'));
  PERFORM pg_temp.probe('B-7d an authenticated user calls it directly', pg_temp.run('sup', pg_temp.review_sql('vd7', 'validate', '{"amount":"10.00"}', 'sup')));
  PERFORM pg_temp.probe('B-7e nothing was changed by those', pg_temp.vstate('v7', 'vd7'));
END $$;

SELECT 'R6_PROBE=COMPLETED (observations only, see the PROBE lines)' AS result;
ROLLBACK;
