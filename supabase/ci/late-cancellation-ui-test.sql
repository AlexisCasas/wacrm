-- Persistence test of the late-cancellation SCREEN (Fase 3 · F3-UI-01). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/late-cancellation-ui-test.sql
-- What src/lib/orders/late-cancellation/service.ts reads (as the signed-in user, row-level security) and writes (request_late_cancellation, as the
-- service role) is proven here against PostgreSQL: the exact column lists, who can read what, the key shapes the screen sends, duplicates, and that
-- a request never changes a business row. One transaction that ends in ROLLBACK, synthetic data only.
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


-- A request as the SCREEN sends it: key 'ui:' + the browser's key, the reason trimmed by the server.
CREATE FUNCTION pg_temp.screen_ask(p_order text, p_browser_key text, p_reason text DEFAULT 'el cliente pide anular', p_actor text DEFAULT 'logi')
RETURNS text LANGUAGE sql AS $$ SELECT pg_temp.ask(p_order, 'ui:' || p_browser_key, p_actor, btrim(p_reason)) $$;

-- a read as the signed-in user, or (NULL caller) as the table owner: the truth that row-level security is compared against
CREATE FUNCTION pg_temp.q(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
  IF p_caller IS NULL THEN EXECUTE p_sql INTO r; RETURN r; END IF;
  -- the one read the screen makes with the service role (order_finalizations has no grant for signed-in users)
  IF p_caller = '@service' THEN
    SET LOCAL ROLE service_role;
    EXECUTE p_sql INTO r;
    RESET ROLE;
    RETURN r;
  END IF;
  RETURN pg_temp.run(p_caller, p_sql);
END $$;

-- Exactly the reads the screen's server code makes, as the signed-in user (row-level security decides).
CREATE FUNCTION pg_temp.screen_reads(p_caller text, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text := quote_literal(pg_temp.uid(p_acc)); r text := '';
BEGIN
  r := r || pg_temp.q(p_caller, 'select count(*) from late_cancellation_settings where account_id = ' || a || ' and requests_enabled') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id, order_id, incident_id, reason, situation, facts, requested_by_name, requested_by_role, created_at from late_cancellation_requests where account_id = ' || a || ' order by created_at desc, id desc limit 11) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id, status, assignee_name from logistics_incidents where account_id = ' || a || ') s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id, customer_name, product, destination from order_confirmations where account_id = ' || a || ' and customer_name ilike ''%LC o_%'' order by confirmed_at desc, id desc limit 10) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select order_id from order_cancellations where account_id = ' || a || ') s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select order_id, logistic_status, tracking_state, pickup_state from order_shipments where account_id = ' || a || ') s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select order_id from order_manual_deliveries where account_id = ' || a || ') s') || '/';
  r := r || pg_temp.q(CASE WHEN p_caller IS NULL THEN NULL ELSE '@service' END, 'select count(*) from (select order_id from order_finalizations where account_id = ' || a || ' and cleared_at is null) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select order_id, status from order_logistics where account_id = ' || a || ') s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select order_id from order_documents where account_id = ' || a || ' and kind = ''voucher'' and status in (''pending_review'', ''validated'')) s');
  RETURN r;
END $$;

DO $$
DECLARE k text; r jsonb; v_inc uuid; v_long text := repeat('k', 80); v_reason text := repeat('r', 300);
BEGIN
  FOREACH k IN ARRAY ARRAY['o_plain','o_voucher','o_transit','o_dest','o_done','o_cancel','o_edit'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_order('o_b', 'accb', 'foreign');
  PERFORM pg_temp.mk_voucher('v1', 'o_voucher');
  PERFORM pg_temp.mk_shipment('o_transit', 'in_transit');
  PERFORM pg_temp.mk_shipment('o_dest', 'at_destination');
  PERFORM pg_temp.mk_shipment('o_done', 'delivered', 'delivered');
  PERFORM pg_temp.mk_shipment('o_edit', 'in_transit');
  r := pg_temp.svc(format('select public.cancel_order_confirmation(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o_cancel'), 'synthetic'));
  PERFORM pg_temp.expect('fixture: the existing cancellation works', r->>'changed', 'true');
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');

  -- ---------------- off until the account switches it on ----------------
  PERFORM pg_temp.expect('no settings row: the screen reads no switch', pg_temp.run('logi', format('select count(*) from late_cancellation_settings where account_id = %L and requests_enabled', pg_temp.uid('acc'))), '0');
  PERFORM pg_temp.expect('and the request is refused as disabled', pg_temp.screen_ask('o_transit', 'ui-key-off-0001'), 'no:disabled');
  INSERT INTO late_cancellation_settings (account_id, requests_enabled) VALUES (pg_temp.uid('acc'), TRUE), (pg_temp.uid('accb'), FALSE);

  -- ---------------- what the screen reads, per role and account ----------------
  -- settings / requests / incidents / orders / cancellations / shipments / manual deliveries / finalisations / logistics / vouchers.
  -- The truth is what the table owner sees; the signed-in roles must see exactly that (nothing hidden from the preview, nothing extra).
  PERFORM pg_temp.expect('truth: seven orders, one cancellation, four shipments, one voucher',
    split_part(pg_temp.screen_reads(NULL), '/', 4) || '/' || split_part(pg_temp.screen_reads(NULL), '/', 5) || '/' || split_part(pg_temp.screen_reads(NULL), '/', 6) || '/' || split_part(pg_temp.screen_reads(NULL), '/', 10), '7/1/4/1');
  PERFORM pg_temp.expect('logistics reads every table the screen needs, all of it', pg_temp.screen_reads('logi'), pg_temp.screen_reads(NULL));
  PERFORM pg_temp.expect('supervisor reads the same', pg_temp.screen_reads('sup'), pg_temp.screen_reads(NULL));
  PERFORM pg_temp.expect('order_finalizations has no grant for signed-in users, which is why the screen reads it with the service role', pg_temp.run('logi', 'select count(*) from order_finalizations'), 'ERR:42501');
  PERFORM pg_temp.expect('the service role reads it', pg_temp.q('@service', 'select count(*) from order_finalizations'), '0');
  PERFORM pg_temp.expect('commercial reads no settings, request or incident', substr(pg_temp.screen_reads('comm'), 1, 5), '0/0/0');
  PERFORM pg_temp.expect('another account reads nothing of ours', pg_temp.screen_reads('foreign'), '0/0/0/0/0/0/0/0/0/0');
  PERFORM pg_temp.expect('another account has its own, switched off', pg_temp.run('foreign', format('select count(*) from late_cancellation_settings where account_id = %L and requests_enabled', pg_temp.uid('accb'))), '0');
  PERFORM pg_temp.expect('the browser role cannot switch it on', pg_temp.run('sup', 'update late_cancellation_settings set requests_enabled = true returning 1'), 'ERR:42501');

  -- ---------------- the write of the screen ----------------
  PERFORM pg_temp.expect('first request', pg_temp.screen_ask('o_transit', 'ui-key-transit-01'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('the browser key is stored under the ui: prefix', (SELECT request_key FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_transit')), 'ui:ui-key-transit-01');
  PERFORM pg_temp.expect('a double submit (same key) is the same request', pg_temp.screen_ask('o_transit', 'ui-key-transit-01'), 'created=false replayed=true in_transit');
  PERFORM pg_temp.expect('the same key with other text is refused', pg_temp.screen_ask('o_transit', 'ui-key-transit-01', 'otro motivo'), 'ERR:22023');
  PERFORM pg_temp.expect('the reason is stored trimmed', (SELECT reason FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_transit')), 'el cliente pide anular');
  PERFORM pg_temp.expect('trimmed and untrimmed spell the same request', pg_temp.ask('o_transit', 'ui:ui-key-transit-01', 'logi', '  el cliente pide anular  '), 'created=false replayed=true in_transit');
  PERFORM pg_temp.expect('another key while it is open: the first one answers', pg_temp.screen_ask('o_transit', 'ui-key-transit-02', 'otro', 'sup'), 'created=false replayed=false in_transit already_open');
  PERFORM pg_temp.expect('exactly one request and one AUD-12', (SELECT count(*)::text FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_transit'))
    || '/' || (SELECT count(*)::text FROM logistics_incidents WHERE subject_id = pg_temp.uid('o_transit') AND type_code = 'AUD-12'), '1/1');
  PERFORM pg_temp.expect('the longest browser key the screen accepts (80) works end to end', pg_temp.screen_ask('o_dest', v_long), 'created=true replayed=false at_destination');
  PERFORM pg_temp.expect('and its incident key is within the limit', (SELECT max(length(request_key))::text FROM logistics_incident_requests WHERE incident_id = (SELECT incident_id FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_dest'))), '95');
  PERFORM pg_temp.expect('a reason of exactly 300 characters', pg_temp.screen_ask('o_voucher', 'ui-key-voucher-01', v_reason), 'created=true replayed=false voucher');
  PERFORM pg_temp.expect('301 characters: refused, nothing written', pg_temp.screen_ask('o_edit', 'ui-key-edit-0001', v_reason || 'r'), 'ERR:22023');
  PERFORM pg_temp.expect('a blank reason: refused', pg_temp.screen_ask('o_edit', 'ui-key-edit-0002', '    '), 'ERR:22023');
  PERFORM pg_temp.expect('no request for the refused ones', (SELECT count(*)::text FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_edit')), '0');

  -- ---------------- orders that cannot take one: the screen shows the database answer as it comes ----------------
  PERFORM pg_temp.expect('confirmed without voucher or packing', pg_temp.screen_ask('o_plain', 'ui-key-plain-001'), 'no:use_existing_cancellation');
  PERFORM pg_temp.expect('delivered', pg_temp.screen_ask('o_done', 'ui-key-done-0001'), 'no:order_closed');
  PERFORM pg_temp.expect('cancelled', pg_temp.screen_ask('o_cancel', 'ui-key-cancel-01'), 'no:order_cancelled');
  PERFORM pg_temp.expect('the refused ones left no request', (SELECT count(*)::text FROM late_cancellation_requests WHERE order_id IN (pg_temp.uid('o_plain'), pg_temp.uid('o_done'), pg_temp.uid('o_cancel'))), '0');

  -- ---------------- who may ask ----------------
  PERFORM pg_temp.expect('commercial: no new powers until D05', pg_temp.screen_ask('o_edit', 'ui-key-comm-0001', 'x', 'comm'), 'ERR:42501');
  PERFORM pg_temp.expect('viewer: refused', pg_temp.screen_ask('o_edit', 'ui-key-view-0001', 'x', 'viewer'), 'ERR:42501');
  PERFORM pg_temp.expect('supervisor may ask', pg_temp.screen_ask('o_edit', 'ui-key-sup-00001', 'x', 'sup'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('a signed-in user cannot call the function from the browser', pg_temp.run('sup', format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'ui:direct-000001', pg_temp.uid('o_dest'), 'x')), 'ERR:42501');
  PERFORM pg_temp.expect('nor insert a request', pg_temp.run('sup', format('insert into late_cancellation_requests (account_id, order_id, incident_id, request_key, reason, situation, facts, requested_by, requested_by_name, requested_by_role, created_at) select account_id, order_id, incident_id, ''ui:x'', reason, situation, facts, requested_by, requested_by_name, requested_by_role, created_at from late_cancellation_requests limit 1 returning 1')), 'ERR:42501');

  -- ---------------- what the list shows afterwards ----------------
  PERFORM pg_temp.expect('the list reads four requests, newest first, as logistics', pg_temp.run('logi', format('select count(*) from late_cancellation_requests where account_id = %L', pg_temp.uid('acc'))), '4');
  PERFORM pg_temp.expect('requester name and area are stored', (SELECT string_agg(DISTINCT requested_by_role, ',' ORDER BY requested_by_role) FROM late_cancellation_requests WHERE account_id = pg_temp.uid('acc')), 'logistics,supervisor');
  PERFORM pg_temp.expect('every request has the five state facts the screen shows', (SELECT count(*)::text FROM late_cancellation_requests WHERE account_id = pg_temp.uid('acc') AND facts ?& ARRAY['logistics_status','has_voucher','shipment_status','tracking_state','pickup_state']), '4');
  PERFORM pg_temp.expect('the linked incident is readable by logistics, with status', pg_temp.run('logi', format('select status from logistics_incidents where id = %L', (SELECT incident_id FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_transit')))), 'detected');
  PERFORM pg_temp.expect('another account reads none of the list', pg_temp.run('foreign', format('select count(*) from late_cancellation_requests where account_id = %L', pg_temp.uid('acc'))), '0');
  PERFORM pg_temp.expect('the preview reads see the open request of the order', pg_temp.run('logi', format('select count(*) from late_cancellation_requests x join logistics_incidents i on i.id = x.incident_id where x.order_id = %L and i.status <> ''resolved''', pg_temp.uid('o_transit'))), '1');

  -- a person resolves the incident with the existing function: the order can take a new request, and nothing was cancelled
  SELECT incident_id INTO v_inc FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_transit');
  r := pg_temp.svc(format('select public.assign_logistics_incident(%L,%L,%L,%L,1,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'lcui-assign', v_inc, pg_temp.uid('sup')));
  r := pg_temp.svc(format('select public.resolve_logistics_incident(%L,%L,%L,%L,2,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'lcui-resolve', v_inc, 'closed by a person'));
  PERFORM pg_temp.expect('the incident is resolved by a person', r->>'status', 'resolved');
  PERFORM pg_temp.expect('the preview now sees no open request', pg_temp.run('logi', format('select count(*) from late_cancellation_requests x join logistics_incidents i on i.id = x.incident_id where x.order_id = %L and i.status <> ''resolved''', pg_temp.uid('o_transit'))), '0');
  PERFORM pg_temp.expect('a new request is accepted', pg_temp.screen_ask('o_transit', 'ui-key-transit-03'), 'created=true replayed=false in_transit');
  PERFORM pg_temp.expect('the order was never cancelled by any of this', (SELECT count(*)::text FROM order_cancellations WHERE order_id = pg_temp.uid('o_transit')), '0');
  PERFORM pg_temp.expect('the existing cancellation is the only one in the account', (SELECT count(*)::text FROM order_cancellations WHERE account_id = pg_temp.uid('acc')), '1');
END $$;

SELECT 'LATE_CANCELLATION_UI=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
