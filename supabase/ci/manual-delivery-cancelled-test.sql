-- Behaviour test for 20261215000000_manual_delivery_cancelled_guard (Fase 3 · F3-05B.1). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/manual-delivery-cancelled-test.sql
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


-- One manual delivery as the backend. A refusal must change nothing: the business hash (orders, money, logistics, documents, shipments, messages,
-- conversations, notifications, cancellations) plus the delivery and finalisation tables are compared before and after.
CREATE FUNCTION pg_temp.del(p_order text, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  v_before text := pg_temp.business() || '|' || (SELECT count(*) FROM order_manual_deliveries) || '|' || (SELECT count(*) FROM order_finalizations);
  j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid(p_order), 'nota'));
  IF j ? 'err' THEN
    IF pg_temp.business() || '|' || (SELECT count(*) FROM order_manual_deliveries) || '|' || (SELECT count(*) FROM order_finalizations) IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: a failed delivery changed something'; END IF;
    RETURN 'ERR:' || split_part(j->>'err', ':', 1);
  END IF;
  IF (j->>'ok') = 'false' THEN
    IF pg_temp.business() || '|' || (SELECT count(*) FROM order_manual_deliveries) || '|' || (SELECT count(*) FROM order_finalizations) IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: a refused delivery changed something'; END IF;
    RETURN 'no:' || (j->>'reason');
  END IF;
  RETURN 'changed=' || (j->>'changed');
END $$;

CREATE FUNCTION pg_temp.state(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT format('manual=%s finalized=%s cancelled=%s logistics=%s', 
    (SELECT count(*) FROM order_manual_deliveries WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_finalizations WHERE order_id = pg_temp.uid(p_order) AND cleared_at IS NULL),
    (SELECT count(*) FROM order_cancellations WHERE order_id = pg_temp.uid(p_order)),
    (SELECT COALESCE(string_agg(status, ','), '-') FROM order_logistics WHERE order_id = pg_temp.uid(p_order)))
$$;

DO $$
DECLARE k text; r jsonb; v_hash text; v_docs bigint; v_pays bigint;
BEGIN
  FOREACH k IN ARRAY ARRAY['m1','m2','m3','m4','m5','m6','m7','m8','m10','m11'] LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('mf', 'accb', 'foreign');

  -- ---------------- 1. a cancelled order is refused ----------------
  PERFORM pg_temp.packed('m1');
  PERFORM pg_temp.expect('fixture: packed, not delivered', pg_temp.state('m1'), 'manual=0 finalized=0 cancelled=0 logistics=ready_for_dispatch');
  PERFORM pg_temp.expect('fixture: the existing cancellation works', (pg_temp.cancel('m1') LIKE '%"changed": true%')::text, 'true');
  v_hash := (SELECT md5(to_jsonb(c)::text) FROM order_cancellations c WHERE order_id = pg_temp.uid('m1'));
  v_docs := (SELECT count(*) FROM order_documents WHERE order_id = pg_temp.uid('m1'));
  PERFORM pg_temp.expect('cancelled first, delivery after: refused', pg_temp.del('m1'), 'no:order_cancelled');
  PERFORM pg_temp.expect('nothing was recorded or finalised', pg_temp.state('m1'), 'manual=0 finalized=0 cancelled=1 logistics=ready_for_dispatch');
  PERFORM pg_temp.expect('a repeat is refused the same way', pg_temp.del('m1'), 'no:order_cancelled');
  PERFORM pg_temp.expect('the supervisor is refused too', pg_temp.del('m1', 'sup'), 'no:order_cancelled');
  PERFORM pg_temp.expect('the cancellation audit is untouched', (SELECT md5(to_jsonb(c)::text) FROM order_cancellations c WHERE order_id = pg_temp.uid('m1')), v_hash);
  PERFORM pg_temp.expect('the evidence documents are untouched', (SELECT count(*) FROM order_documents WHERE order_id = pg_temp.uid('m1'))::text, v_docs::text);

  -- ---------------- 2. cancelled with the order fully paid ----------------
  PERFORM pg_temp.packed('m2');
  PERFORM pg_temp.pay('m2', 'md-m2', '10', TRUE);
  PERFORM pg_temp.expect('fixture: paid in full', (SELECT financial_status FROM order_financials WHERE order_id = pg_temp.uid('m2')), 'paid');
  PERFORM pg_temp.expect('fixture: the supervisor cancels with acknowledgement', (pg_temp.cancel('m2', 'sup', TRUE) LIKE '%"refund_required": true%')::text, 'true');
  v_pays := (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid('m2') AND status = 'confirmed');
  PERFORM pg_temp.expect('paid in full and cancelled: refused', pg_temp.del('m2', 'sup'), 'no:order_cancelled');
  PERFORM pg_temp.expect('paid in full and cancelled: refused for logistics too', pg_temp.del('m2'), 'no:order_cancelled');
  PERFORM pg_temp.expect('not finalised, not delivered', pg_temp.state('m2'), 'manual=0 finalized=0 cancelled=1 logistics=ready_for_dispatch');
  PERFORM pg_temp.expect('the money is exactly as it was', (SELECT financial_status || ':' || paid_confirmed FROM order_financials WHERE order_id = pg_temp.uid('m2')) || ':' || v_pays, 'paid:10.00:1');
  PERFORM pg_temp.expect('the refund obligation is kept', (SELECT refund_required::text FROM order_cancellations WHERE order_id = pg_temp.uid('m2')), 'true');

  -- ---------------- 3. the other order of events: delivery first, then the cancellation ----------------
  PERFORM pg_temp.packed('m3');
  PERFORM pg_temp.expect('delivered by hand first', pg_temp.del('m3'), 'changed=true');
  PERFORM pg_temp.expect('then the cancellation is refused as before', pg_temp.cancel('m3'), '{"ok": false, "reason": "order_closed"}');
  PERFORM pg_temp.expect('delivered, not cancelled', pg_temp.state('m3'), 'manual=1 finalized=0 cancelled=0 logistics=ready_for_dispatch');

  -- ---------------- 4. orders that are not cancelled keep working ----------------
  PERFORM pg_temp.packed('m4');
  PERFORM pg_temp.expect('not cancelled: delivered', pg_temp.del('m4'), 'changed=true');
  PERFORM pg_temp.expect('not cancelled: a repeat is the same delivery', pg_temp.del('m4'), 'changed=false');
  PERFORM pg_temp.expect('one delivery', pg_temp.state('m4'), 'manual=1 finalized=0 cancelled=0 logistics=ready_for_dispatch');
  PERFORM pg_temp.packed('m5');
  PERFORM pg_temp.pay('m5', 'md-m5', '10', TRUE);
  PERFORM pg_temp.expect('paid in full and not cancelled: delivered', pg_temp.del('m5'), 'changed=true');
  PERFORM pg_temp.expect('paid and delivered: finalised, as always', pg_temp.state('m5') || ' ' || (SELECT source FROM order_finalizations WHERE order_id = pg_temp.uid('m5')),
    'manual=1 finalized=1 cancelled=0 logistics=ready_for_dispatch pr06_paid_and_delivered');
  PERFORM pg_temp.expect('never packed: still "not ready"', pg_temp.del('m6'), 'no:not_ready_for_dispatch');
  PERFORM pg_temp.expect('cancelled and never packed: the cancellation is the reason', (SELECT (pg_temp.cancel('m7') LIKE '%"changed": true%')::text || ':' || pg_temp.del('m7')), 'true:no:order_cancelled');
  PERFORM pg_temp.packed('m8');
  PERFORM pg_temp.mk_shipment('m8', 'in_transit');
  PERFORM pg_temp.expect('active Shalom tracking: still refused for its own reason', pg_temp.del('m8'), 'no:shalom_tracking_active');

  -- ---------------- 5. state left by the old behaviour: the replay answers first and writes nothing ----------------
  PERFORM pg_temp.packed('m10');
  PERFORM pg_temp.cancel('m10');
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('m10'), pg_temp.uid('acc'), '2026-07-18T13:10:00Z', 'synthetic');
  PERFORM pg_temp.expect('an old delivery of a cancelled order: idempotent replay, nothing new', pg_temp.del('m10'), 'changed=false');
  PERFORM pg_temp.expect('and no finalisation appears', pg_temp.state('m10'), 'manual=1 finalized=0 cancelled=1 logistics=ready_for_dispatch');

  -- ---------------- 6. roles, accounts, permissions ----------------
  PERFORM pg_temp.packed('m11');
  PERFORM pg_temp.expect('commercial area: refused', pg_temp.del('m11', 'comm'), 'ERR:42501');
  PERFORM pg_temp.expect('viewer: refused', pg_temp.del('m11', 'viewer'), 'ERR:42501');
  PERFORM pg_temp.expect('another account cannot name our order', pg_temp.del('m11', 'foreign', 'accb'), 'ERR:42501');
  PERFORM pg_temp.expect('our actor cannot act in the other account', pg_temp.del('m11', 'logi', 'accb'), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot call the function', pg_temp.run('sup', format('select public.mark_order_delivered_manual(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('m11'), 'x')), 'ERR:42501');
  PERFORM pg_temp.expect('only the service executes it', has_function_privilege('service_role', 'public.mark_order_delivered_manual(uuid,uuid,uuid,text,timestamptz)', 'EXECUTE')::text
    || ':' || has_function_privilege('authenticated', 'public.mark_order_delivered_manual(uuid,uuid,uuid,text,timestamptz)', 'EXECUTE')::text
    || ':' || has_function_privilege('anon', 'public.mark_order_delivered_manual(uuid,uuid,uuid,text,timestamptz)', 'EXECUTE')::text, 'true:false:false');
  PERFORM pg_temp.expect('the refusals above delivered nothing', pg_temp.state('m11'), 'manual=0 finalized=0 cancelled=0 logistics=ready_for_dispatch');
  PERFORM pg_temp.expect('the other account''s order was never touched', (SELECT count(*)::text FROM order_manual_deliveries WHERE order_id = pg_temp.uid('mf')), '0');
END $$;

SELECT 'MANUAL_DELIVERY_CANCELLED=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
