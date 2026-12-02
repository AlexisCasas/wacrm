-- Behaviour test for 20261216000000_cancelled_order_dispatch_voucher_guards (Fase 3 · F3-05B.3, R6a-R6d). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/cancelled-dispatch-voucher-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only. No call to Meta exists in SQL: the send itself is covered by the unit tests with a mocked sender.
-- The fixtures are those of the F3-03A test and the F3-05A / F3-05B.2 probes.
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
  IF v IS NULL THEN RAISE EXCEPTION 'FIXTURE_ERROR pay % :: %', p_key, r; END IF;
  IF p_confirm THEN
    r := pg_temp.svc(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), v));
    IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FIXTURE_ERROR confirm % :: %', p_key, r; END IF;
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
    RAISE EXCEPTION 'FIXTURE_ERROR logistics % % :: % %', p_order, p_status, SQLSTATE, SQLERRM;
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

-- logistics in `packing` WITH the evidence selected, built through the REAL operations (no trigger is disabled): the voucher is VALIDATED by review_order_document,
-- packaging is started by start_order_packaging and the evidence is selected by select_order_evidence. That is the state production reaches before a dispatch, and the
-- one order_logistics_guard requires (a validated voucher of the same order) for the later `packing -> ready_for_dispatch` update of finish_template_dispatch(sent).
CREATE FUNCTION pg_temp.packing(p_order text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  v_voucher text := 'vk_' || p_order; v_evid uuid := gen_random_uuid(); r jsonb;
BEGIN
  PERFORM pg_temp.mk_voucher(v_voucher, p_order);
  r := pg_temp.svc(format('select public.review_order_document(%L,%L,%L,%L,NULL,%L::jsonb)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid(v_voucher), 'validate',
                          '{"amount":"10.00","operation":"fx-' || p_order || '"}'));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FIXTURE_ERROR packing % validate :: %', p_order, r; END IF;
  r := pg_temp.svc(format('select public.start_order_packaging(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid(p_order)));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FIXTURE_ERROR packing % start :: %', p_order, r; END IF;
  r := pg_temp.svc(format('select public.select_order_evidence(%L,%L,%L,%L,%L,%L,%L,%L,%L,10,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid(p_order), pg_temp.uid('msg_' || p_order), v_evid,
                          'fx-evid-' || p_order, 'account-' || pg_temp.uid('acc') || '/orders/' || pg_temp.uid(p_order) || '/evidence/' || v_evid || '/e.jpg', 'e.jpg', 'image/jpeg',
                          encode(sha256(convert_to('fx-evid-' || p_order, 'UTF8')), 'hex')));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FIXTURE_ERROR packing % evidence :: %', p_order, r; END IF;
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

CREATE FUNCTION pg_temp.mark_sql(p_dispatch uuid, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT format('select public.mark_template_dispatch_sending(%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_dispatch)
$$;
CREATE FUNCTION pg_temp.finish_sql(p_dispatch uuid, p_outcome text) RETURNS text LANGUAGE sql AS $$
  SELECT CASE p_outcome
    -- a wamid belongs to ONE dispatch (unique index order_template_dispatches_wamid_unique): a synthetic one derived from the dispatch id
    WHEN 'sent' THEN format('select public.finish_template_dispatch(%L,%L,%L,%L,NULL,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), p_dispatch, 'sent', 'wamid.synthetic.' || p_dispatch::text)
    ELSE format('select public.finish_template_dispatch(%L,%L,%L,%L,NULL,NULL,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), p_dispatch, p_outcome, 'probe_failed') END
$$;

DO $$
DECLARE k text; v_d uuid; v_h text;
BEGIN
  FOREACH k IN ARRAY ARRAY['a1','a2','a3','a4','a5','a6','a7','a8','a9','b1','b2','b3','b4','b5','b6','b7','b8'] LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('rfx', 'accb', 'foreign');
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');

  -- ================= flows of orders that are NOT cancelled keep working =================
  PERFORM pg_temp.packing('a1');
  PERFORM pg_temp.expect('begin: a first attempt', pg_temp.verdict(pg_temp.begin_sql('a1', 'k-a1')), 'ok');
  v_d := pg_temp.dispatch_of('a1');
  PERFORM pg_temp.need('dispatch of a1 exists', (v_d IS NOT NULL)::text, 'true');
  PERFORM pg_temp.expect('begin: the same key while claimed', pg_temp.verdict(pg_temp.begin_sql('a1', 'k-a1')), 'in_progress');
  PERFORM pg_temp.expect('begin: another key while one is open', pg_temp.verdict(pg_temp.begin_sql('a1', 'k-a1-b')), 'dispatch_open');
  PERFORM pg_temp.expect('mark: claimed -> sending', pg_temp.verdict(pg_temp.mark_sql(v_d)), 'ok');
  PERFORM pg_temp.expect('mark: again is "invalid_state", as before', pg_temp.verdict(pg_temp.mark_sql(v_d)), 'invalid_state');
  PERFORM pg_temp.expect('finish: sent completes the packaging', pg_temp.verdict(pg_temp.finish_sql(v_d, 'sent')), 'ok');
  PERFORM pg_temp.expect('finish: the order is ready for dispatch', pg_temp.dstate('a1'), 'dispatches=1 [sent#1] logistics=ready_for_dispatch cancelled=0');
  PERFORM pg_temp.expect('begin: a completed operation is replayed, not repeated', pg_temp.verdict(pg_temp.begin_sql('a1', 'k-a1')), 'ok:replay');

  PERFORM pg_temp.packing('a2');
  PERFORM pg_temp.need('prep: pg_tempbegin_sqla2 k-a2', pg_temp.verdict(pg_temp.begin_sql('a2', 'k-a2')), 'ok');
  v_d := pg_temp.dispatch_of('a2');
  PERFORM pg_temp.need('dispatch of a2 exists', (v_d IS NOT NULL)::text, 'true');
  PERFORM pg_temp.need('prep: pg_tempmark_sqlv_d', pg_temp.verdict(pg_temp.mark_sql(v_d)), 'ok');
  PERFORM pg_temp.expect('finish: a failure leaves the order packing', pg_temp.verdict(pg_temp.finish_sql(v_d, 'failed')), 'ok');
  PERFORM pg_temp.expect('begin: the same key retries a failed dispatch (not cancelled)', pg_temp.verdict(pg_temp.begin_sql('a2', 'k-a2')), 'ok');
  PERFORM pg_temp.expect('the retry is attempt 2', pg_temp.dstate('a2'), 'dispatches=1 [claimed#2] logistics=packing cancelled=0');

  -- ================= R6a / R6b: the dispatch =================
  -- cancelled BEFORE the first begin: refused with the reason, nothing written
  PERFORM pg_temp.packing('a3');
  PERFORM pg_temp.expect('fixture: cancelled', (pg_temp.cancel('a3') LIKE '%"changed": true%')::text, 'true');
  PERFORM pg_temp.expect('begin after the cancellation: order_cancelled', pg_temp.refused(pg_temp.begin_sql('a3', 'k-a3')), 'order_cancelled');
  PERFORM pg_temp.expect('and again', pg_temp.refused(pg_temp.begin_sql('a3', 'k-a3')), 'order_cancelled');
  PERFORM pg_temp.expect('no dispatch exists', pg_temp.dstate('a3'), 'dispatches=0 [-] logistics=packing cancelled=1');

  -- cancelled BETWEEN begin and mark (R6a)
  PERFORM pg_temp.packing('a4');
  PERFORM pg_temp.need('prep: pg_tempbegin_sqla4 k-a4', pg_temp.verdict(pg_temp.begin_sql('a4', 'k-a4')), 'ok');
  v_d := pg_temp.dispatch_of('a4');
  PERFORM pg_temp.need('dispatch of a4 exists', (v_d IS NOT NULL)::text, 'true');
  PERFORM pg_temp.cancel_ok('a4');
  PERFORM pg_temp.expect('mark after the cancellation: the go-ahead is refused', pg_temp.refused(pg_temp.mark_sql(v_d)), 'order_cancelled');
  PERFORM pg_temp.expect('the dispatch is untouched (still claimed, never sending)', pg_temp.dstate('a4'), 'dispatches=1 [claimed#1] logistics=packing cancelled=1');
  PERFORM pg_temp.expect('the same key while claimed answers as a replay would', pg_temp.refused(pg_temp.begin_sql('a4', 'k-a4')), 'in_progress');
  -- the application closes it as failed (a fact): that must still work on a cancelled order, and be final
  PERFORM pg_temp.expect('finish as failed is still recorded on a cancelled order', pg_temp.verdict(pg_temp.finish_sql(v_d, 'failed')), 'ok');
  PERFORM pg_temp.expect('and the dispatch is failed', pg_temp.dstate('a4'), 'dispatches=1 [failed#1] logistics=packing cancelled=1');
  PERFORM pg_temp.expect('a failed dispatch cannot be sent', pg_temp.refused(pg_temp.mark_sql(v_d)), 'invalid_state');

  -- a FAILED dispatch is not retried after the cancellation (R6b)
  PERFORM pg_temp.packing('a5');
  PERFORM pg_temp.need('prep: pg_tempbegin_sqla5 k-a5', pg_temp.verdict(pg_temp.begin_sql('a5', 'k-a5')), 'ok');
  v_d := pg_temp.dispatch_of('a5');
  PERFORM pg_temp.need('dispatch of a5 exists', (v_d IS NOT NULL)::text, 'true');
  PERFORM pg_temp.need('prep: pg_tempmark_sqlv_d', pg_temp.verdict(pg_temp.mark_sql(v_d)), 'ok');
  PERFORM pg_temp.need('prep: pg_tempfinish_sqlv_d failed', pg_temp.verdict(pg_temp.finish_sql(v_d, 'failed')), 'ok');
  PERFORM pg_temp.cancel_ok('a5');
  PERFORM pg_temp.expect('retry of the failed dispatch after the cancellation: order_cancelled', pg_temp.refused(pg_temp.begin_sql('a5', 'k-a5')), 'order_cancelled');
  PERFORM pg_temp.expect('it stays failed, attempt 1', pg_temp.dstate('a5'), 'dispatches=1 [failed#1] logistics=packing cancelled=1');
  PERFORM pg_temp.expect('and cannot be sent', pg_temp.refused(pg_temp.mark_sql(v_d)), 'invalid_state');
  PERFORM pg_temp.expect('a new key is refused too', pg_temp.refused(pg_temp.begin_sql('a5', 'k-a5-new')), 'order_cancelled');

  -- a send that already completed is replayed as a fact, also after the cancellation
  PERFORM pg_temp.packing('a6');
  PERFORM pg_temp.need('prep: pg_tempbegin_sqla6 k-a6', pg_temp.verdict(pg_temp.begin_sql('a6', 'k-a6')), 'ok');
  v_d := pg_temp.dispatch_of('a6');
  PERFORM pg_temp.need('dispatch of a6 exists', (v_d IS NOT NULL)::text, 'true');
  PERFORM pg_temp.need('prep: pg_tempmark_sqlv_d', pg_temp.verdict(pg_temp.mark_sql(v_d)), 'ok');
  PERFORM pg_temp.need('prep: pg_tempfinish_sqlv_d sent', pg_temp.verdict(pg_temp.finish_sql(v_d, 'sent')), 'ok');
  PERFORM pg_temp.need('a6 the dispatch is sent and the order ready before the cancellation', pg_temp.dstate('a6'), 'dispatches=1 [sent#1] logistics=ready_for_dispatch cancelled=0');
  PERFORM pg_temp.cancel_ok('a6');
  PERFORM pg_temp.expect('a completed send is replayed after the cancellation', pg_temp.refused(pg_temp.begin_sql('a6', 'k-a6')), 'ok:replay');
  PERFORM pg_temp.expect('the finished dispatch is untouched', pg_temp.dstate('a6'), 'dispatches=1 [sent#1] logistics=ready_for_dispatch cancelled=1');

  -- other preconditions keep their own reason
  PERFORM pg_temp.logistics('a7', 'voucher_validated');
  PERFORM pg_temp.cancel_ok('a7');
  PERFORM pg_temp.expect('cancelled and not packing: not_packing, as before', pg_temp.refused(pg_temp.begin_sql('a7', 'k-a7')), 'not_packing');
  PERFORM pg_temp.cancel_ok('a8');
  PERFORM pg_temp.expect('cancelled with no logistics row: not_packing', pg_temp.refused(pg_temp.begin_sql('a8', 'k-a8')), 'not_packing');

  -- roles, accounts, permissions
  PERFORM pg_temp.packing('a9');
  PERFORM pg_temp.expect('begin: commercial', pg_temp.refused(pg_temp.begin_sql('a9', 'k-a9', 'comm')), 'ERR:42501');
  PERFORM pg_temp.expect('begin: viewer', pg_temp.refused(pg_temp.begin_sql('a9', 'k-a9', 'viewer')), 'ERR:42501');
  PERFORM pg_temp.expect('begin: another account', pg_temp.refused(pg_temp.begin_sql('a9', 'k-a9', 'foreign', 'accb')), 'ERR:42501');
  PERFORM pg_temp.expect('begin: a user calls it directly', pg_temp.run('sup', pg_temp.begin_sql('a9', 'k-a9', 'sup')), 'ERR:42501');
  PERFORM pg_temp.need('prep: pg_tempbegin_sqla9 k-a9', pg_temp.verdict(pg_temp.begin_sql('a9', 'k-a9')), 'ok');
  v_d := pg_temp.dispatch_of('a9');
  PERFORM pg_temp.need('dispatch of a9 exists', (v_d IS NOT NULL)::text, 'true');
  PERFORM pg_temp.expect('mark: commercial', pg_temp.refused(pg_temp.mark_sql(v_d, 'comm')), 'ERR:42501');
  PERFORM pg_temp.expect('mark: another account', pg_temp.refused(pg_temp.mark_sql(v_d, 'foreign', 'accb')), 'ERR:42501');
  PERFORM pg_temp.expect('mark: a user calls it directly', pg_temp.run('sup', pg_temp.mark_sql(v_d, 'sup')), 'ERR:42501');
  PERFORM pg_temp.expect('nothing was sent by those', pg_temp.dstate('a9'), 'dispatches=1 [claimed#1] logistics=packing cancelled=0');

  -- ================= R6c / R6d: the voucher =================
  -- not cancelled: every action works
  PERFORM pg_temp.mk_voucher('vb1', 'b1');
  PERFORM pg_temp.expect('validate (not cancelled)', pg_temp.verdict(pg_temp.review_sql('vb1', 'validate', '{"amount":"10.00","operation":"op-1"}')), 'ok');
  PERFORM pg_temp.expect('validate again: unchanged', pg_temp.verdict(pg_temp.review_sql('vb1', 'validate', '{"amount":"10.00","operation":"op-1"}')), 'ok:unchanged');
  PERFORM pg_temp.mk_voucher('vb2', 'b6');
  PERFORM pg_temp.expect('correct (not cancelled)', pg_temp.verdict(pg_temp.review_sql('vb2', 'correct', '{"amount":"7.00"}')), 'ok');
  PERFORM pg_temp.expect('reject (not cancelled)', pg_temp.verdict(pg_temp.review_sql('vb2', 'reject', NULL)), 'ok');
  PERFORM pg_temp.expect('reject again: unchanged', pg_temp.verdict(pg_temp.review_sql('vb2', 'reject', NULL)), 'ok:unchanged');

  -- cancelled, pending voucher: validate, correct and reject are refused and change nothing
  PERFORM pg_temp.mk_voucher('vb3', 'b2');
  PERFORM pg_temp.cancel_ok('b2');
  PERFORM pg_temp.expect('cancelled: validate', pg_temp.refused(pg_temp.review_sql('vb3', 'validate', '{"amount":"10.00","operation":"op-3"}')), 'order_cancelled');
  PERFORM pg_temp.expect('cancelled: correct (R6d)', pg_temp.refused(pg_temp.review_sql('vb3', 'correct', '{"amount":"99.00"}')), 'order_cancelled');
  PERFORM pg_temp.expect('cancelled: reject (R6d)', pg_temp.refused(pg_temp.review_sql('vb3', 'reject', NULL)), 'order_cancelled');
  PERFORM pg_temp.expect('cancelled: repeat', pg_temp.refused(pg_temp.review_sql('vb3', 'validate', '{"amount":"10.00","operation":"op-3"}')), 'order_cancelled');
  PERFORM pg_temp.expect('the voucher is exactly as it was', pg_temp.vstate('b2', 'vb3'), 'voucher=pending_review reviewed_data=- | logistics=- | cancelled=1');

  -- cancelled, a voucher already validated and a new one (R6c): nothing is superseded
  PERFORM pg_temp.mk_voucher('vb4a', 'b3');
  PERFORM pg_temp.need('prep: pg_tempreview_sqlvb4a validate amount:1000o', pg_temp.verdict(pg_temp.review_sql('vb4a', 'validate', '{"amount":"10.00","operation":"op-4"}')), 'ok');
  PERFORM pg_temp.mk_voucher('vb4b', 'b3');
  PERFORM pg_temp.cancel_ok('b3');
  PERFORM pg_temp.expect('cancelled: a new voucher does not replace the validated one', pg_temp.refused(pg_temp.review_sql('vb4b', 'validate', '{"amount":"10.00","operation":"op-5"}')), 'order_cancelled');
  PERFORM pg_temp.expect('the validated voucher is kept', pg_temp.vstate('b3', 'vb4a'), 'voucher=validated reviewed_data={"amount": "10.00", "operation": "op-4"} | logistics=voucher_validated | cancelled=1');
  PERFORM pg_temp.expect('the new one stays pending', pg_temp.vstate('b3', 'vb4b'), 'voucher=pending_review reviewed_data=- | logistics=voucher_validated | cancelled=1');
  PERFORM pg_temp.expect('replays and frozen answers are unchanged: validate the validated one', pg_temp.refused(pg_temp.review_sql('vb4a', 'validate', '{"amount":"10.00","operation":"op-4"}')), 'ok:unchanged');
  PERFORM pg_temp.expect('a validated voucher cannot be rejected: frozen', pg_temp.refused(pg_temp.review_sql('vb4a', 'reject', NULL)), 'frozen');

  -- a rejected voucher: the replay of the rejection is a fact, also after the cancellation
  PERFORM pg_temp.mk_voucher('vb5', 'b4');
  PERFORM pg_temp.need('prep: pg_tempreview_sqlvb5 reject null', pg_temp.verdict(pg_temp.review_sql('vb5', 'reject', NULL)), 'ok');
  PERFORM pg_temp.cancel_ok('b4');
  PERFORM pg_temp.expect('cancelled: the rejection replays', pg_temp.refused(pg_temp.review_sql('vb5', 'reject', NULL)), 'ok:unchanged');

  -- the cancellation is now the reason where another precondition used to answer first (documented)
  PERFORM pg_temp.mk_voucher('vb6', 'b5');
  PERFORM pg_temp.cancel_ok('b5');
  PERFORM pg_temp.expect('cancelled and no reviewed data: order_cancelled', pg_temp.refused(pg_temp.review_sql('vb6', 'validate', NULL)), 'order_cancelled');
  PERFORM pg_temp.mk_voucher('vb7', 'b7');
  PERFORM pg_temp.logistics('b7', 'packing');
  PERFORM pg_temp.cancel_ok('b7');
  PERFORM pg_temp.expect('cancelled and already packing: order_cancelled', pg_temp.refused(pg_temp.review_sql('vb7', 'validate', '{"amount":"10.00"}')), 'order_cancelled');

  -- roles and accounts
  PERFORM pg_temp.mk_voucher('vbr', 'a1');
  PERFORM pg_temp.expect('review: commercial', pg_temp.refused(pg_temp.review_sql('vbr', 'validate', '{"amount":"10.00"}', 'comm')), 'ERR:42501');
  PERFORM pg_temp.expect('review: viewer', pg_temp.refused(pg_temp.review_sql('vbr', 'validate', '{"amount":"10.00"}', 'viewer')), 'ERR:42501');
  PERFORM pg_temp.expect('review: another account', pg_temp.refused(pg_temp.review_sql('vbr', 'validate', '{"amount":"10.00"}', 'foreign', 'accb')), 'ERR:42501');
  PERFORM pg_temp.expect('review: a user calls it directly', pg_temp.run('sup', pg_temp.review_sql('vbr', 'validate', '{"amount":"10.00"}', 'sup')), 'ERR:42501');

  -- permissions are the original ones, and R1 / R3 are untouched
  PERFORM pg_temp.expect('only the service executes the three functions', (SELECT string_agg(f || ':' || has_function_privilege('service_role', f, 'EXECUTE') || ':' || has_function_privilege('authenticated', f, 'EXECUTE') || ':' || has_function_privilege('anon', f, 'EXECUTE'), ',' ORDER BY f)
    FROM unnest(ARRAY['public.begin_template_dispatch(uuid,uuid,uuid,text,text,text)', 'public.mark_template_dispatch_sending(uuid,uuid,uuid)', 'public.review_order_document(uuid,uuid,uuid,text,integer,jsonb)']) f),
    'public.begin_template_dispatch(uuid,uuid,uuid,text,text,text):true:false:false,public.mark_template_dispatch_sending(uuid,uuid,uuid):true:false:false,public.review_order_document(uuid,uuid,uuid,text,integer,jsonb):true:false:false');
  -- R3 (F3-05B.1) is preserved; R1 is NOT under test here: the line is an observation, not a requirement that the defect stays
  PERFORM pg_temp.packed('b8');
  PERFORM pg_temp.cancel_ok('b8');
  PERFORM pg_temp.expect('R3 stays fixed: manual delivery of a cancelled order is refused', pg_temp.refused(format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('b8'), 'x')), 'order_cancelled');
  PERFORM pg_temp.pay('b6', 'r6g-pay', '5', FALSE);
  PERFORM pg_temp.cancel_ok('b6');
  PERFORM pg_temp.probe('R1 observation (policy pending with Keyler, not changed here)',
    pg_temp.verdict(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), (SELECT id FROM order_payments WHERE order_id = pg_temp.uid('b6')))));
END $$;

SELECT 'CANCELLED_DISPATCH_VOUCHER=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
