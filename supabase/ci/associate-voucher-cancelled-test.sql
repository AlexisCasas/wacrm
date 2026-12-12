-- Behaviour test for 20261218000000_associate_voucher_cancelled_guard (Fase 3 · F3-05B.6). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/associate-voucher-cancelled-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only. The crossed and concurrent cases are in associate-voucher-cancelled-concurrency.sh.
-- Preconditions use pg_temp.need (a FIXTURE_ERROR, not a counted check).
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


-- a bulk-uploaded voucher that is still "pending association" (no order)
CREATE FUNCTION pg_temp.loose(p_key text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_doc uuid := gen_random_uuid();
BEGIN
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
    VALUES (v_doc, pg_temp.uid('acc'), NULL, 'voucher', 'pending_review', 'pending', 'AV-' || p_key, 'account-' || pg_temp.uid('acc') || '/vouchers/' || v_doc || '/v.pdf',
            'v.pdf', 'application/pdf', 10, encode(sha256(convert_to('av-' || p_key, 'UTF8')), 'hex'), 'upload', pg_temp.uid('sup'));
  INSERT INTO ids VALUES (p_key, v_doc);
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'FIXTURE_ERROR loose % :: % %', p_key, SQLSTATE, SQLERRM;
END $$;

CREATE FUNCTION pg_temp.assoc_sql(p_doc text, p_order text, p_method text, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT format('select public.associate_order_document(%L,%L,%L,%L,%L,%L::jsonb)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid(p_doc), pg_temp.uid(p_order), p_method, '["amount"]')
$$;
CREATE FUNCTION pg_temp.av_doc_state(p_doc text) RETURNS text LANGUAGE sql AS $$
  SELECT format('association=%s order=%s status=%s', d.association, COALESCE((SELECT k FROM ids WHERE v = d.order_id), 'none'), d.status) FROM order_documents d WHERE d.id = pg_temp.uid(p_doc)
$$;

-- the verdict of one call: "ok", the refusal reason, or ERR:<sqlstate>
CREATE FUNCTION pg_temp.verdict(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb := pg_temp.svc(p_sql);
BEGIN
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j->>'err', ':', 1); END IF;
  IF (j->>'ok') = 'true' THEN RETURN 'ok' || CASE WHEN j ? 'replay' AND (j->>'replay') = 'true' THEN ':replay' WHEN j ? 'changed' AND (j->>'changed') = 'false' THEN ':unchanged' ELSE '' END; END IF;
  RETURN COALESCE(j->>'reason', 'refused');
END $$;

-- a refusal must change NOTHING (orders, money, logistics, documents, dispatches, messages, conversations, notifications, cancellations)
CREATE FUNCTION pg_temp.refused(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); v text := pg_temp.verdict(p_sql);
BEGIN
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: a refused or failed call changed a business row (%)', v; END IF;
  RETURN v;
END $$;

-- a PRECONDITION of a scenario (not one of the counted checks): if it does not hold the test stops with a FIXTURE_ERROR instead of running on a half-built state
CREATE FUNCTION pg_temp.need(p_what text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FIXTURE_ERROR %: got [%] expected [%]', p_what, p_actual, p_expected; END IF;
END $$;
-- the same cancellation as pg_temp.cancel, which must have just happened
CREATE FUNCTION pg_temp.cancel_ok(p_order text, p_actor text DEFAULT 'logi', p_ack boolean DEFAULT FALSE) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.need('cancel ' || p_order, (pg_temp.cancel(p_order, p_actor, p_ack) LIKE '%"changed": true%')::text, 'true');
END $$;


CREATE FUNCTION pg_temp.evcount() RETURNS bigint LANGUAGE sql AS $$ SELECT count(*) FROM order_logistics_events $$;
CREATE FUNCTION pg_temp.on_order(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT (SELECT count(*) FROM order_documents WHERE order_id = pg_temp.uid(p_order) AND kind = 'voucher')::text
$$;

DO $$
DECLARE k text; v_ev bigint;
BEGIN
  FOREACH k IN ARRAY ARRAY['u1','u2','c1','c2','k1','a1','a2','d1','f1','z1','p1','p2','e1','r3','r6','t_role'] LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('t_other', 'accb', 'foreign');
  PERFORM pg_temp.cancel_ok('c1');
  PERFORM pg_temp.cancel_ok('c2');

  -- 1. a loose voucher to an active order: allowed, idempotent
  PERFORM pg_temp.loose('v1');
  v_ev := pg_temp.evcount();
  PERFORM pg_temp.expect('loose voucher -> active order: allowed', pg_temp.verdict(pg_temp.assoc_sql('v1', 'u1', 'manual')), 'ok');
  PERFORM pg_temp.expect('it is on that order', pg_temp.av_doc_state('v1'), 'association=manual order=u1 status=pending_review');
  PERFORM pg_temp.expect('the association is audited', (pg_temp.evcount() - v_ev)::text, '1');
  v_ev := pg_temp.evcount();
  PERFORM pg_temp.expect('the same association again: unchanged', pg_temp.refused(pg_temp.assoc_sql('v1', 'u1', 'manual')), 'ok:unchanged');
  PERFORM pg_temp.expect('and writes no audit row', (pg_temp.evcount() - v_ev)::text, '0');

  -- 2. a loose voucher to a CANCELLED order: refused, nothing written
  PERFORM pg_temp.loose('v2');
  v_ev := pg_temp.evcount();
  PERFORM pg_temp.expect('loose voucher -> cancelled order (manual): refused', pg_temp.refused(pg_temp.assoc_sql('v2', 'c1', 'manual')), 'order_cancelled');
  PERFORM pg_temp.expect('loose voucher -> cancelled order (auto): refused', pg_temp.refused(pg_temp.assoc_sql('v2', 'c1', 'auto')), 'order_cancelled');
  PERFORM pg_temp.expect('it is still loose', pg_temp.av_doc_state('v2'), 'association=pending order=none status=pending_review');
  PERFORM pg_temp.expect('no audit row was written', (pg_temp.evcount() - v_ev)::text, '0');

  -- 3. a voucher on an order that is cancelled afterwards: it cannot be moved out, and the replay is still answered
  PERFORM pg_temp.loose('v3');
  PERFORM pg_temp.need('v3: attached to k1', pg_temp.verdict(pg_temp.assoc_sql('v3', 'k1', 'manual')), 'ok');
  PERFORM pg_temp.cancel_ok('k1');
  v_ev := pg_temp.evcount();
  PERFORM pg_temp.expect('voucher of a cancelled order -> an active order: refused', pg_temp.refused(pg_temp.assoc_sql('v3', 'u2', 'manual')), 'order_cancelled');
  PERFORM pg_temp.expect('voucher of a cancelled order -> another cancelled order: refused', pg_temp.refused(pg_temp.assoc_sql('v3', 'c2', 'manual')), 'order_cancelled');
  PERFORM pg_temp.expect('it stays on the cancelled order', pg_temp.av_doc_state('v3') || ':' || pg_temp.on_order('k1') || ':' || pg_temp.on_order('u2'), 'association=manual order=k1 status=pending_review:1:0');
  PERFORM pg_temp.expect('the replay after the cancellation is still answered', pg_temp.refused(pg_temp.assoc_sql('v3', 'k1', 'manual')), 'ok:unchanged');
  PERFORM pg_temp.expect('no audit row was written', (pg_temp.evcount() - v_ev)::text, '0');

  -- 4. two active orders: the valid move keeps working
  PERFORM pg_temp.loose('v4');
  PERFORM pg_temp.need('v4: attached to a1', pg_temp.verdict(pg_temp.assoc_sql('v4', 'a1', 'manual')), 'ok');
  PERFORM pg_temp.expect('voucher between two active orders: moved', pg_temp.verdict(pg_temp.assoc_sql('v4', 'a2', 'manual')), 'ok');
  PERFORM pg_temp.expect('it left the first and is on the second', pg_temp.on_order('a1') || ':' || pg_temp.on_order('a2'), '0:1');

  -- 5. the other answers keep their reason, also when the target is cancelled
  PERFORM pg_temp.mk_voucher('vd', 'd1');
  PERFORM pg_temp.expect('a direct voucher: direct_locked', pg_temp.refused(pg_temp.assoc_sql('vd', 'u1', 'manual')), 'direct_locked');
  PERFORM pg_temp.expect('a direct voucher to a cancelled order: still direct_locked', pg_temp.refused(pg_temp.assoc_sql('vd', 'c1', 'manual')), 'direct_locked');
  PERFORM pg_temp.mk_voucher('vz', 'z1');
  PERFORM pg_temp.need('vz validated', pg_temp.verdict(pg_temp.review_sql('vz', 'validate', '{"amount":"10.00","operation":"av-1"}')), 'ok');
  PERFORM pg_temp.expect('a validated voucher: frozen', pg_temp.refused(pg_temp.assoc_sql('vz', 'u1', 'manual')), 'frozen');
  PERFORM pg_temp.expect('a validated voucher to a cancelled order: still frozen', pg_temp.refused(pg_temp.assoc_sql('vz', 'c1', 'manual')), 'frozen');
  PERFORM pg_temp.expect('automatic on an already associated voucher: not_pending', pg_temp.refused(pg_temp.assoc_sql('v4', 'u1', 'auto')), 'not_pending');
  PERFORM pg_temp.expect('... also towards a cancelled order', pg_temp.refused(pg_temp.assoc_sql('v4', 'c1', 'auto')), 'not_pending');

  -- 6. order_locked is preserved for active orders; for a cancelled one the cancellation answers first (documented)
  PERFORM pg_temp.logistics('p1', 'packing');
  PERFORM pg_temp.loose('v6');
  PERFORM pg_temp.expect('active order already packing: order_locked', pg_temp.refused(pg_temp.assoc_sql('v6', 'p1', 'manual')), 'order_locked');
  PERFORM pg_temp.logistics('p2', 'packing');
  PERFORM pg_temp.cancel_ok('p2');
  PERFORM pg_temp.expect('cancelled and packing: order_cancelled', pg_temp.refused(pg_temp.assoc_sql('v6', 'p2', 'manual')), 'order_cancelled');

  -- 7. an evidence document is not a voucher
  PERFORM pg_temp.packed('e1');
  PERFORM pg_temp.expect('an evidence document: frozen', pg_temp.refused(format('select public.associate_order_document(%L,%L,%L,%L,%L,%L::jsonb)', pg_temp.uid('acc'), pg_temp.uid('logi'),
    (SELECT id FROM order_documents WHERE order_id = pg_temp.uid('e1') AND kind = 'evidence' LIMIT 1), pg_temp.uid('u1'), 'manual', '[]')), 'frozen');

  -- 8. roles, accounts, permissions
  PERFORM pg_temp.loose('v8');
  PERFORM pg_temp.expect('commercial', pg_temp.refused(pg_temp.assoc_sql('v8', 'u1', 'manual', 'comm')), 'ERR:42501');
  PERFORM pg_temp.expect('viewer', pg_temp.refused(pg_temp.assoc_sql('v8', 'u1', 'manual', 'viewer')), 'ERR:42501');
  PERFORM pg_temp.expect('another account, our voucher', pg_temp.refused(pg_temp.assoc_sql('v8', 'u1', 'manual', 'foreign', 'accb')), 'ERR:42501');
  PERFORM pg_temp.expect('our voucher, an order of another account', pg_temp.refused(pg_temp.assoc_sql('v8', 't_other', 'manual')), 'ERR:42501');
  PERFORM pg_temp.expect('a user calls it directly', pg_temp.run('sup', pg_temp.assoc_sql('v8', 'u1', 'manual', 'sup')), 'ERR:42501');
  PERFORM pg_temp.expect('the voucher never moved', pg_temp.av_doc_state('v8'), 'association=pending order=none status=pending_review');
  PERFORM pg_temp.expect('only the service executes it', has_function_privilege('service_role', 'public.associate_order_document(uuid,uuid,uuid,uuid,text,jsonb)', 'EXECUTE')::text
    || ':' || has_function_privilege('authenticated', 'public.associate_order_document(uuid,uuid,uuid,uuid,text,jsonb)', 'EXECUTE')::text
    || ':' || has_function_privilege('anon', 'public.associate_order_document(uuid,uuid,uuid,uuid,text,jsonb)', 'EXECUTE')::text, 'true:false:false');

  -- 9. R3 and R6c stay fixed
  PERFORM pg_temp.packed('r3');
  PERFORM pg_temp.cancel_ok('r3');
  PERFORM pg_temp.expect('R3: manual delivery of a cancelled order is refused', pg_temp.refused(format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('r3'), 'x')), 'order_cancelled');
  PERFORM pg_temp.mk_voucher('vr6', 'r6');
  PERFORM pg_temp.cancel_ok('r6');
  PERFORM pg_temp.expect('R6c: validating the voucher of a cancelled order is refused', pg_temp.refused(pg_temp.review_sql('vr6', 'validate', '{"amount":"10.00"}')), 'order_cancelled');
END $$;

SELECT 'ASSOCIATE_VOUCHER_CANCELLED=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
