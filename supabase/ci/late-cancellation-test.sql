-- Behaviour test for 20261213000000_late_cancellation_requests (Fase 3 · F3-03A). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/late-cancellation-test.sql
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
    INSERT INTO auth.users (id, email) VALUES (u, 'lc-' || kk || '@example.invalid');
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

DO $$
DECLARE k text; r jsonb; v_inc uuid; v_evid uuid := gen_random_uuid(); v_dispatch uuid := gen_random_uuid(); v_pay uuid;
BEGIN
  FOREACH k IN ARRAY ARRAY['o_plain','o_voucher','o_packed','o_transit','o_registered','o_dest','o_aband','o_picked','o_manual','o_cancel','o_paid','o_rec','o_inc','o_later'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_order('o_b', 'accb', 'foreign');

  PERFORM pg_temp.mk_voucher('v1', 'o_voucher');
  -- packed: the state packaging leaves behind (the guard of the transitions is not what is under test here)
  PERFORM pg_temp.mk_voucher('v2', 'o_packed');
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, source_message_id, uploaded_by)
    VALUES (v_evid, pg_temp.uid('acc'), pg_temp.uid('o_packed'), 'evidence', 'active', 'direct', 'LC-evid', 'account-' || pg_temp.uid('acc') || '/orders/x/evidence/e.jpg',
            'e.jpg', 'image/jpeg', 10, encode(sha256(convert_to('lc-evid', 'UTF8')), 'hex'), 'chat_message', pg_temp.uid('msg_o_packed'), pg_temp.uid('sup'));
  INSERT INTO order_template_dispatches (id, account_id, order_id, request_key, evidence_document_id, conversation_id, template_name, template_language, actor_user_id)
    VALUES (v_dispatch, pg_temp.uid('acc'), pg_temp.uid('o_packed'), 'LC-pack', v_evid, pg_temp.uid('conv_o_packed'), 'tpl', 'es', pg_temp.uid('sup'));
  ALTER TABLE order_logistics DISABLE TRIGGER order_logistics_guard;
  INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at, evidence_document_id, packaging_started_at, packaging_completed_at, packaging_completed_by, completed_dispatch_id)
    VALUES (pg_temp.uid('o_packed'), pg_temp.uid('acc'), 'ready_for_dispatch', pg_temp.uid('v2'), now(), v_evid, now(), now(), pg_temp.uid('sup'), v_dispatch);
  ALTER TABLE order_logistics ENABLE TRIGGER order_logistics_guard;

  PERFORM pg_temp.mk_shipment('o_transit', 'in_transit');
  PERFORM pg_temp.mk_shipment('o_registered', NULL);
  PERFORM pg_temp.mk_shipment('o_dest', 'at_destination');
  PERFORM pg_temp.mk_shipment('o_aband', 'at_destination', 'active', 'abandoned');
  PERFORM pg_temp.mk_shipment('o_picked', 'delivered', 'delivered');
  PERFORM pg_temp.mk_shipment('o_paid', 'in_transit');
  PERFORM pg_temp.mk_shipment('o_rec', 'in_transit');
  PERFORM pg_temp.mk_shipment('o_inc', 'in_transit');
  PERFORM pg_temp.mk_shipment('o_later', 'in_transit');
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o_manual'), pg_temp.uid('acc'), now(), 'synthetic');
  r := pg_temp.svc(format('select public.cancel_order_confirmation(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o_cancel'), 'synthetic'));
  PERFORM pg_temp.expect('fixture: the existing cancellation works', r->>'changed', 'true');
  r := pg_temp.svc(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_paid'), 'lc-pay-1', '5', 'advance', now()));
  v_pay := (r->>'payment_id')::uuid;
  r := pg_temp.svc(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), v_pay));
  PERFORM pg_temp.expect('fixture: a confirmed advance', r->>'financial_status', 'partially_paid');
  r := pg_temp.svc(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_rec'), 'lc-pay-2', '5', 'advance', now()));
  PERFORM pg_temp.expect('fixture: an unconfirmed advance', r->>'status', 'recorded');

  -- ---------------- off by default ----------------
  PERFORM pg_temp.expect('incidents off: refused', pg_temp.ask('o_transit', 'k0'), 'ERR:42501');
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
  PERFORM pg_temp.expect('no settings: disabled', pg_temp.ask('o_transit', 'k0'), 'no:disabled');
  INSERT INTO late_cancellation_settings (account_id) VALUES (pg_temp.uid('acc'));
  PERFORM pg_temp.expect('switched off by default', pg_temp.ask('o_transit', 'k0'), 'no:disabled');
  UPDATE late_cancellation_settings SET requests_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('a reason is required', pg_temp.ask('o_transit', 'k0', 'logi', '   '), 'ERR:22023');
  PERFORM pg_temp.expect('nothing was written so far', (SELECT count(*)::text FROM late_cancellation_requests WHERE account_id = pg_temp.uid('acc')), '0');

  -- ---------------- which orders take a request ----------------
  PERFORM pg_temp.expect('confirmed without voucher: the existing cancellation applies', pg_temp.ask('o_plain', 'k-plain'), 'no:use_existing_cancellation');
  PERFORM pg_temp.expect('with a voucher', pg_temp.ask('o_voucher', 'k-voucher'), 'created=true replayed=false voucher');
  PERFORM pg_temp.expect('packed', pg_temp.ask('o_packed', 'k-packed'), 'created=true replayed=false packed');
  PERFORM pg_temp.expect('in transit', pg_temp.ask('o_transit', 'k-transit'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('guide registered, no answer yet: in transit', pg_temp.ask('o_registered', 'k-registered'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('at the agency', pg_temp.ask('o_dest', 'k-dest'), 'created=true replayed=false at_destination');
  PERFORM pg_temp.expect('in abandonment: accepted and recorded', pg_temp.ask('o_aband', 'k-aband'), 'created=true replayed=false at_destination');
  PERFORM pg_temp.expect('the abandonment is in the facts', pg_temp.fact('o_aband', 'pickup_state'), 'abandoned');
  PERFORM pg_temp.expect('already picked up', pg_temp.ask('o_picked', 'k-picked'), 'no:order_closed');
  PERFORM pg_temp.expect('delivered by hand', pg_temp.ask('o_manual', 'k-manual'), 'no:order_closed');
  PERFORM pg_temp.expect('already cancelled', pg_temp.ask('o_cancel', 'k-cancel'), 'no:order_cancelled');
  PERFORM pg_temp.expect('confirmed payment: accepted', pg_temp.ask('o_paid', 'k-paid'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('and only recorded as a fact', pg_temp.fact('o_paid', 'has_confirmed_payment') || '/' || pg_temp.fact('o_paid', 'financial_status'), 'true/partially_paid');
  PERFORM pg_temp.expect('unconfirmed payment: accepted', pg_temp.ask('o_rec', 'k-rec'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('and flagged', pg_temp.fact('o_rec', 'has_unconfirmed_payment') || '/' || pg_temp.fact('o_rec', 'has_confirmed_payment'), 'true/false');
  PERFORM pg_temp.expect('facts carry no amounts or personal data', (SELECT (string_agg(facts::text, '') !~ '900000000|LC o_|12345678|AB12|amount')::text FROM late_cancellation_requests WHERE account_id = pg_temp.uid('acc')), 'true');

  -- ---------------- the incident ----------------
  SELECT incident_id INTO v_inc FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_transit');
  PERFORM pg_temp.expect('AUD-12, high, for the supervisor, open', (SELECT type_code || ':' || priority || ':' || area || ':' || status FROM logistics_incidents WHERE id = v_inc), 'AUD-12:high:supervisor:detected');
  PERFORM pg_temp.expect('the reason is on the incident', (SELECT cause FROM logistics_incidents WHERE id = v_inc), 'el cliente ya no lo quiere');
  PERFORM pg_temp.expect('with an evidence note of the situation', (SELECT count(*)::text FROM logistics_incident_evidence WHERE incident_id = v_inc AND note LIKE 'late-cancellation request; situation=in_transit %'), '1');
  PERFORM pg_temp.expect('who asked', (SELECT (requested_by = pg_temp.uid('logi'))::text || ':' || requested_by_role FROM late_cancellation_requests WHERE incident_id = v_inc), 'true:logistics');

  -- ---------------- duplicates and retries ----------------
  PERFORM pg_temp.expect('a retry answers the same', pg_temp.ask('o_transit', 'k-transit'), 'created=false replayed=true in_transit');
  PERFORM pg_temp.expect('the same key with another reason', pg_temp.ask('o_transit', 'k-transit', 'logi', 'otro motivo'), 'ERR:22023');
  PERFORM pg_temp.expect('a second request while open', pg_temp.ask('o_transit', 'k-transit-2', 'sup'), 'created=false replayed=false in_transit already_open');
  PERFORM pg_temp.expect('one request, one incident', (SELECT count(*)::text FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_transit'))
    || '/' || (SELECT count(*)::text FROM logistics_incidents WHERE subject_id = pg_temp.uid('o_transit') AND type_code = 'AUD-12'), '1/1');
  r := pg_temp.svc(format('select public.assign_logistics_incident(%L,%L,%L,%L,1,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'lc-assign', v_inc, pg_temp.uid('sup')));
  r := pg_temp.svc(format('select public.resolve_logistics_incident(%L,%L,%L,%L,2,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'lc-resolve', v_inc, 'closed by a person'));
  PERFORM pg_temp.expect('a person closes the incident with the existing function', r->>'status', 'resolved');
  PERFORM pg_temp.expect('closing it cancels nothing', (SELECT count(*)::text FROM order_cancellations WHERE order_id = pg_temp.uid('o_transit')), '0');
  PERFORM pg_temp.expect('after that, a new request', pg_temp.ask('o_transit', 'k-transit-3'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('with its own incident', (SELECT count(*)::text FROM logistics_incidents WHERE subject_id = pg_temp.uid('o_transit') AND type_code = 'AUD-12'), '2');

  r := pg_temp.svc(format('select public.create_logistics_incident(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'lc-man', 'AUD-12', 'order', pg_temp.uid('o_inc')));
  PERFORM pg_temp.expect('a person had opened AUD-12 by hand', r->>'created', 'true');
  PERFORM pg_temp.expect('the request is recorded on it', pg_temp.ask('o_inc', 'k-inc'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('still one incident', (SELECT count(*)::text FROM logistics_incidents WHERE subject_id = pg_temp.uid('o_inc') AND type_code = 'AUD-12'), '1');

  -- the order changes between one request and the next
  UPDATE order_shipments SET logistic_status = 'delivered', tracking_state = 'delivered' WHERE order_id = pg_temp.uid('o_later');
  PERFORM pg_temp.expect('state read at the moment of the request', pg_temp.ask('o_later', 'k-later'), 'no:order_closed');

  -- ---------------- who may ask, who may read ----------------
  PERFORM pg_temp.expect('commercial area: refused', pg_temp.ask('o_dest', 'k-comm', 'comm'), 'ERR:42501');
  PERFORM pg_temp.expect('viewer: refused', pg_temp.ask('o_dest', 'k-view', 'viewer'), 'ERR:42501');
  PERFORM pg_temp.expect('an actor of another account: refused', pg_temp.ask('o_dest', 'k-foreign', 'foreign'), 'ERR:42501');
  INSERT INTO late_cancellation_settings (account_id, requests_enabled) VALUES (pg_temp.uid('accb'), TRUE);
  PERFORM pg_temp.expect('another account cannot name our order', pg_temp.ask('o_dest', 'k-cross', 'foreign', 'x', 'accb'), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot call the function', pg_temp.run('sup', format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'k-direct', pg_temp.uid('o_dest'), 'x')), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot switch it on', pg_temp.run('sup', 'update late_cancellation_settings set requests_enabled = true returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('logistics reads the requests', (SELECT (pg_temp.run('logi', 'select count(*) from late_cancellation_requests')::int > 0)::text), 'true');
  PERFORM pg_temp.expect('commercial reads none', pg_temp.run('comm', 'select count(*) from late_cancellation_requests'), '0');
  PERFORM pg_temp.expect('another account reads none of ours', pg_temp.run('foreign', 'select count(*) from late_cancellation_requests'), '0');
  BEGIN
    UPDATE late_cancellation_requests SET reason = 'changed' WHERE account_id = pg_temp.uid('acc');
    PERFORM pg_temp.expect('requests are append-only', 'updated', 'refused');
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.expect('requests are append-only', 'refused', 'refused');
  END;
  PERFORM pg_temp.expect('no cancellation was ever created by a request', (SELECT count(*)::text FROM order_cancellations WHERE account_id = pg_temp.uid('acc')), '1');
END $$;

SELECT 'LATE_CANCELLATION=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
