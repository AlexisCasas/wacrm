-- DIAGNOSTIC PROBE (Fase 3 · F3-05B.5). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/associate-voucher-probe.sql
-- It OBSERVES whether associate_order_document can still attach a voucher to a CANCELLED order, or move one OUT of it. It asserts NO policy and changes NO function:
-- every "PROBE <id> :: <observed>" line is a fact; every "FIXTURE_ERROR" makes the probes that depend on it INCONCLUSIVE.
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

DO $$
DECLARE k text;
BEGIN
  FOREACH k IN ARRAY ARRAY['t_ok','t_canc','t_from','t_to','t_replay','t_lock','t_role'] LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('t_other', 'accb', 'foreign');

  -- control: a loose voucher to an order that is NOT cancelled
  PERFORM pg_temp.loose('ld0');
  PERFORM pg_temp.obs('AV-0a control: associate (manual) to a NOT cancelled order', pg_temp.assoc_sql('ld0', 't_ok', 'manual'));
  PERFORM pg_temp.probe('AV-0b control state', pg_temp.av_doc_state('ld0'));
  PERFORM pg_temp.obs('AV-0c control: the same association again (idempotent)', pg_temp.assoc_sql('ld0', 't_ok', 'manual'));

  -- 1. a loose voucher to a CANCELLED order
  PERFORM pg_temp.loose('ld1');
  PERFORM pg_temp.probe('AV-1a cancel the target', pg_temp.cancel('t_canc'));
  PERFORM pg_temp.obs('AV-1b associate a loose voucher (manual) to a CANCELLED order', pg_temp.assoc_sql('ld1', 't_canc', 'manual'));
  PERFORM pg_temp.probe('AV-1c state', pg_temp.av_doc_state('ld1'));
  PERFORM pg_temp.loose('ld1b');
  PERFORM pg_temp.obs('AV-1d same with the automatic method', pg_temp.assoc_sql('ld1b', 't_canc', 'auto'));
  PERFORM pg_temp.probe('AV-1e state', pg_temp.av_doc_state('ld1b'));

  -- 2. a voucher already attached by hand to an order that is then cancelled: moved OUT to another order
  PERFORM pg_temp.loose('ld2');
  PERFORM pg_temp.obs('AV-2a attach by hand to the order that will be cancelled', pg_temp.assoc_sql('ld2', 't_from', 'manual'));
  PERFORM pg_temp.probe('AV-2b cancel that order', pg_temp.cancel('t_from'));
  PERFORM pg_temp.obs('AV-2c reassign its voucher to another (not cancelled) order', pg_temp.assoc_sql('ld2', 't_to', 'manual'));
  PERFORM pg_temp.probe('AV-2d state: is the voucher still on the cancelled order?', pg_temp.av_doc_state('ld2'));
  PERFORM pg_temp.probe('AV-2e vouchers left on the cancelled order', (SELECT count(*)::text FROM order_documents WHERE order_id = pg_temp.uid('t_from') AND kind = 'voucher'));

  -- 3. a voucher already on a cancelled order, the same association again
  PERFORM pg_temp.loose('ld3');
  PERFORM pg_temp.obs('AV-3a attach by hand', pg_temp.assoc_sql('ld3', 't_replay', 'manual'));
  PERFORM pg_temp.probe('AV-3b cancel', pg_temp.cancel('t_replay'));
  PERFORM pg_temp.obs('AV-3c the same association again after the cancellation (replay)', pg_temp.assoc_sql('ld3', 't_replay', 'manual'));

  -- 4. other preconditions keep their own reason (cancelled AND already packing)
  PERFORM pg_temp.loose('ld4');
  PERFORM pg_temp.logistics('t_lock', 'packing');
  PERFORM pg_temp.cancel('t_lock');
  PERFORM pg_temp.obs('AV-4 cancelled and already packing: which reason answers?', pg_temp.assoc_sql('ld4', 't_lock', 'manual'));

  -- 5. evidence documents are not vouchers
  PERFORM pg_temp.packed('t_role');
  PERFORM pg_temp.obs('AV-5 associate an EVIDENCE document', format('select public.associate_order_document(%L,%L,%L,%L,%L,%L::jsonb)', pg_temp.uid('acc'), pg_temp.uid('logi'),
    (SELECT id FROM order_documents WHERE order_id = pg_temp.uid('t_role') AND kind = 'evidence' LIMIT 1), pg_temp.uid('t_ok'), 'manual', '[]'));

  -- 6. roles and accounts
  PERFORM pg_temp.loose('ld6');
  PERFORM pg_temp.obs('AV-6a commercial', pg_temp.assoc_sql('ld6', 't_ok', 'manual', 'comm'));
  PERFORM pg_temp.obs('AV-6b viewer', pg_temp.assoc_sql('ld6', 't_ok', 'manual', 'viewer'));
  PERFORM pg_temp.obs('AV-6c another account (its actor, our voucher)', pg_temp.assoc_sql('ld6', 't_ok', 'manual', 'foreign', 'accb'));
  PERFORM pg_temp.obs('AV-6d our actor and voucher, an order of the other account', pg_temp.assoc_sql('ld6', 't_other', 'manual'));
  PERFORM pg_temp.probe('AV-6e a user calls it directly', pg_temp.run('sup', pg_temp.assoc_sql('ld6', 't_ok', 'manual', 'sup')));
  PERFORM pg_temp.probe('AV-6f the voucher was never moved by those', pg_temp.av_doc_state('ld6'));
END $$;

SELECT 'ASSOCIATE_PROBE=COMPLETED (observations only, see the PROBE lines)' AS result;
ROLLBACK;
