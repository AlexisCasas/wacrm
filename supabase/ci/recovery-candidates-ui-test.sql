-- Persistence test of the recovery-candidates INBOX (Fase 3 · F3-UI-02). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/recovery-candidates-ui-test.sql
-- What src/lib/orders/recovery-candidates/service.ts reads (as the signed-in user, row-level security) is proven here against PostgreSQL: the exact column
-- lists, who can read what, per role and account, compared with what the table owner sees; and that the browser can neither write the table nor call the
-- functions. The candidates are built through the REAL functions where they exist (request, dismissal) and by direct insert only for the shapes the
-- identification would produce (it is never called here). One transaction that ends in ROLLBACK, synthetic data only.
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


-- a read as the signed-in user, or (NULL caller) as the table owner: the truth that row-level security is compared against
CREATE FUNCTION pg_temp.q(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
  IF p_caller IS NULL THEN EXECUTE p_sql INTO r; RETURN r; END IF;
  RETURN pg_temp.run(p_caller, p_sql);
END $$;

-- Exactly the reads the inbox's server code makes, as the signed-in user (row-level security decides). The orders and candidates it looks at are those of p_acc.
CREATE FUNCTION pg_temp.inbox_reads(p_caller text, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text := quote_literal(pg_temp.uid(p_acc)); r text := '';
BEGIN
  -- 1 settings  2 list  3 detail  4 names by search  5 customers  6 shipments  7 logistics  8 vouchers  9 requests  10 incidents-free: members
  r := r || pg_temp.q(p_caller, 'select count(*) from recovery_candidate_settings where account_id = ' || a || ' and identification_enabled') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id, order_id, reason, location, status, blockers, identified_at, identified_by_name, identified_by_role, closed_at, closed_reason from recovery_candidates where account_id = ' || a || ' order by identified_at desc, id desc limit 51) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select guide_masked, destination_episode, rules_version, evidence, late_cancellation_request_id, closed_by from recovery_candidates where account_id = ' || a || ') s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id from order_confirmations where account_id = ' || a || ' and customer_name ilike ''%LC o_%'' limit 100) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id, customer_name, product, destination from order_confirmations where account_id = ' || a || ' and id in (select order_id from recovery_candidates)) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select logistic_status, tracking_state, pickup_state from order_shipments where account_id = ' || a || ' and order_id in (select order_id from recovery_candidates)) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select status from order_logistics where account_id = ' || a || ' and order_id in (select order_id from recovery_candidates)) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id from order_documents where account_id = ' || a || ' and kind = ''voucher'' and status in (''pending_review'', ''validated'') and order_id in (select order_id from recovery_candidates)) s') || '/';
  r := r || pg_temp.q(p_caller, 'select count(*) from (select id, incident_id, situation, reason, requested_by_name, created_at from late_cancellation_requests where account_id = ' || a || ' and id in (select late_cancellation_request_id from recovery_candidates)) s') || '/';
  -- The application reads the reviewer's profile with service_role ONLY after a candidate
  -- was visible through caller RLS, and only for its session account and closed_by id.
  -- A caller with no visible candidates never reaches this privileged lookup.
  IF p_caller IS NULL THEN
    r := r || pg_temp.q(NULL, 'select count(*) from (select full_name, operational_role from profiles where account_id = ' || a || ' and user_id in (select closed_by from recovery_candidates where closed_by is not null)) s');
  ELSIF pg_temp.q(p_caller, 'select count(*) from recovery_candidates where account_id = ' || a) = '0' THEN
    r := r || '0';
  ELSE
    r := r || pg_temp.svc('select count(*) from (select full_name, operational_role from profiles where account_id = ' || a || ' and user_id in (select closed_by from recovery_candidates where account_id = ' || a || ' and closed_by is not null)) s')::text;
  END IF;
  RETURN r;
END $$;

-- a candidate in the shape the identification would record (it is never called here)
CREATE FUNCTION pg_temp.mk_candidate(p_key text, p_order text, p_reason text, p_acc text DEFAULT 'acc', p_request uuid DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  INSERT INTO recovery_candidates (account_id, order_id, shipment_id, identifier_version, destination_episode, guide_hash, guide_masked, reason, location,
                                   late_cancellation_request_id, rules_version, evidence, blockers, status, identified_by, identified_by_name, identified_by_role, identified_at)
  VALUES (pg_temp.uid(p_acc), pg_temp.uid(p_order), gen_random_uuid(), 1, 1, md5(p_key), '****' || right(p_key, 4), p_reason,
          CASE WHEN p_reason = 'no_pickup' THEN 'at_destination' ELSE 'in_transit' END, p_request, 1,
          jsonb_build_object('tracking_state', 'active', 'pickup_state', 'none', 'shipment_status', 'in_transit', 'financial_status', 'paid', 'has_confirmed_payment', true),
          ARRAY['business_rules_pending'], 'identified', pg_temp.uid('logi'), 'RC logistics', 'logistics', now())
$$;

DO $$
DECLARE k text; r jsonb; v_req uuid; v_cand uuid;
BEGIN
  FOREACH k IN ARRAY ARRAY['o_nopick','o_cancel','o_dismissed','o_superseded','o_plain'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_order('o_b', 'accb', 'foreign');
  PERFORM pg_temp.mk_voucher('v1', 'o_cancel');
  PERFORM pg_temp.mk_shipment('o_nopick', 'at_destination');
  PERFORM pg_temp.mk_shipment('o_cancel', 'in_transit');
  PERFORM pg_temp.mk_shipment('o_dismissed', 'at_destination');
  PERFORM pg_temp.mk_shipment('o_superseded', 'at_destination');
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
  INSERT INTO late_cancellation_settings (account_id, requests_enabled) VALUES (pg_temp.uid('acc'), TRUE);
  INSERT INTO recovery_candidate_settings (account_id, identification_enabled) VALUES (pg_temp.uid('acc'), TRUE), (pg_temp.uid('accb'), FALSE);

  -- precondition of the fixture: the real request exists (it is the one a cancellation-review candidate points to)
  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'rcui-req-0001', pg_temp.uid('o_cancel'), 'el cliente pide anular'));
  PERFORM pg_temp.expect('fixture: the late-cancellation request exists', r->>'created', 'true');
  v_req := (r->>'request_id')::uuid;
  PERFORM pg_temp.mk_candidate('c-nopick', 'o_nopick', 'no_pickup');
  PERFORM pg_temp.mk_candidate('c-cancel', 'o_cancel', 'cancellation_review', 'acc', v_req);
  PERFORM pg_temp.mk_candidate('c-dismissed', 'o_dismissed', 'no_pickup');
  PERFORM pg_temp.mk_candidate('c-superseded', 'o_superseded', 'no_pickup');
  PERFORM pg_temp.expect('fixture: four candidates in the account', (SELECT count(*)::text FROM recovery_candidates WHERE account_id = pg_temp.uid('acc')), '4');
  -- the dismissal through the REAL function, the supersession the way the identification closes a row
  SELECT id INTO v_cand FROM recovery_candidates WHERE order_id = pg_temp.uid('o_dismissed');
  r := pg_temp.svc(format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_cand, 'no relevante'));
  PERFORM pg_temp.expect('fixture: a candidate dismissed by the real function', r->>'status', 'dismissed');
  UPDATE recovery_candidates SET status = 'superseded', closed_at = now(), closed_reason = 'picked_up' WHERE order_id = pg_temp.uid('o_superseded');
  PERFORM pg_temp.expect('fixture: one of each state', (SELECT string_agg(status, ',' ORDER BY status) FROM recovery_candidates WHERE account_id = pg_temp.uid('acc')), 'dismissed,identified,identified,superseded');

  -- ---------------- what the inbox reads, per role and account ----------------
  PERFORM pg_temp.expect('truth: switch on, four candidates, five tables of context, one request, one reviewer',
    split_part(pg_temp.inbox_reads(NULL), '/', 1) || '/' || split_part(pg_temp.inbox_reads(NULL), '/', 2) || '/' || split_part(pg_temp.inbox_reads(NULL), '/', 3) || '/' || split_part(pg_temp.inbox_reads(NULL), '/', 9) || '/' || split_part(pg_temp.inbox_reads(NULL), '/', 10), '1/4/4/1/1');
  PERFORM pg_temp.expect('logistics reads everything the inbox needs, all of it', pg_temp.inbox_reads('logi'), pg_temp.inbox_reads(NULL));
  PERFORM pg_temp.expect('supervisor reads the same', pg_temp.inbox_reads('sup'), pg_temp.inbox_reads(NULL));
  PERFORM pg_temp.expect('commercial reads no switch and no candidate', substr(pg_temp.inbox_reads('comm'), 1, 5), '0/0/0');
  PERFORM pg_temp.expect('another account reads nothing of ours', pg_temp.inbox_reads('foreign'), '0/0/0/0/0/0/0/0/0/0');
  PERFORM pg_temp.expect('another account has its own switch, off', pg_temp.run('foreign', format('select count(*) from recovery_candidate_settings where account_id = %L and identification_enabled', pg_temp.uid('accb'))), '0');
  PERFORM pg_temp.expect('the reviewer of a dismissal can be named by logistics', split_part(pg_temp.inbox_reads('logi'), '/', 10), '1');
  PERFORM pg_temp.expect('logistics cannot read reviewer profile directly', pg_temp.run('logi', 'select full_name from profiles limit 1'), 'ERR:42501');
  PERFORM pg_temp.expect('service-role reviewer lookup is restricted to this account', (pg_temp.svc(format('select count(*) from profiles where account_id = %L and user_id = %L', pg_temp.uid('acc'), pg_temp.uid('logi'))))::text, '1');

  -- ---------------- the browser can only read ----------------
  PERFORM pg_temp.expect('a user cannot insert a candidate', pg_temp.run('sup', 'insert into recovery_candidates (account_id) values (gen_random_uuid()) returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('nor change one', pg_temp.run('sup', 'update recovery_candidates set status = ''dismissed'' returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('nor delete one', pg_temp.run('sup', 'delete from recovery_candidates returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('nor switch the feature on', pg_temp.run('sup', 'update recovery_candidate_settings set identification_enabled = true returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('nor call the dismissal', pg_temp.run('sup', format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), v_cand, 'x')), 'ERR:42501');
  PERFORM pg_temp.expect('nor the identification', pg_temp.run('sup', format('select public.identify_recovery_candidates(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_nopick'))), 'ERR:42501');
  PERFORM pg_temp.expect('nor read the current blockers', pg_temp.run('sup', format('select public.recovery_candidate_blockers(%L,%L)', pg_temp.uid('acc'), pg_temp.uid('o_cancel'))), 'ERR:42501');
  PERFORM pg_temp.expect('the service role reads them (what the detail does), and always has the pending business rules', ((pg_temp.svc(format('select to_jsonb(public.recovery_candidate_blockers(%L,%L))', pg_temp.uid('acc'), pg_temp.uid('o_cancel')))) ? 'business_rules_pending')::text, 'true');

  -- ---------------- the blockers read NOW come from the same order, nothing is written ----------------
  PERFORM pg_temp.expect('an open request adds its blockers', ((pg_temp.svc(format('select to_jsonb(public.recovery_candidate_blockers(%L,%L))', pg_temp.uid('acc'), pg_temp.uid('o_cancel')))) ? 'cancellation_unapproved')::text, 'true');
  PERFORM pg_temp.expect('an order without one does not', ((pg_temp.svc(format('select to_jsonb(public.recovery_candidate_blockers(%L,%L))', pg_temp.uid('acc'), pg_temp.uid('o_nopick')))) ? 'cancellation_unapproved')::text, 'false');

  -- ---------------- the dismissal contract the (locked) screen would rely on; none of it touches the business ----------------
  SELECT id INTO v_cand FROM recovery_candidates WHERE order_id = pg_temp.uid('o_nopick');
  DECLARE v_before text := pg_temp.business(); BEGIN
    r := pg_temp.svc(format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_cand, '  no relevante  '));
    PERFORM pg_temp.expect('a dismissal by logistics', r->>'changed', 'true');
    PERFORM pg_temp.expect('the same one again is not applied twice', (pg_temp.svc(format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_cand, 'no relevante')))->>'changed', 'false');
    PERFORM pg_temp.expect('another reason on a closed row is refused', (pg_temp.svc(format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), v_cand, 'otro')))->>'reason', 'not_identified');
    PERFORM pg_temp.expect('a dismissed candidate is closed with the trimmed reason', (SELECT status || ':' || closed_reason FROM recovery_candidates WHERE id = v_cand), 'dismissed:no relevante');
    PERFORM pg_temp.expect('no business row changed', (pg_temp.business() = v_before)::text, 'true');
  END;
  PERFORM pg_temp.expect('commercial cannot dismiss', split_part(pg_temp.svc(format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('comm'), (SELECT id FROM recovery_candidates WHERE order_id = pg_temp.uid('o_cancel')), 'x'))->>'err', ':', 1), '42501');
  UPDATE recovery_candidate_settings SET identification_enabled = TRUE WHERE account_id = pg_temp.uid('accb');
  PERFORM pg_temp.expect('another account (switched on) cannot name our candidate', (pg_temp.svc(format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('accb'), pg_temp.uid('foreign'), (SELECT id FROM recovery_candidates WHERE order_id = pg_temp.uid('o_cancel')), 'x')))->>'reason', 'not_found');
  PERFORM pg_temp.expect('the open candidate of the request is still open', (SELECT status FROM recovery_candidates WHERE order_id = pg_temp.uid('o_cancel')), 'identified');
  PERFORM pg_temp.expect('nothing was cancelled by any of this', (SELECT count(*)::text FROM order_cancellations WHERE account_id = pg_temp.uid('acc')), '0');
END $$;

SELECT 'RECOVERY_CANDIDATES_UI=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
