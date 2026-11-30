-- Behaviour test for 20261209000000_logistics_incident_detection (Fase 3 · F3-01B). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/logistics-detection-test.sql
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
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'det-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  -- the account first, the operational area in a later statement (a move clears it)
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  -- payments BEFORE the orders, so every order gets its financial row
  INSERT INTO order_payment_settings (account_id, order_payments_enabled, balance_trusted_since) VALUES (pg_temp.uid('acc'), TRUE, '2026-06-01T00:00:00Z');
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
END $$;

-- ---------------- fixtures ----------------
CREATE FUNCTION pg_temp.mk_order(p_key text, p_confirmed timestamptz DEFAULT '2026-07-01T00:00:00Z') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid(); v_msg uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid('sup'), pg_temp.uid('acc'), '5190' || floor(random() * 1e8)::bigint, 'DET ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid('sup'), pg_temp.uid('acc'), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid('acc'), v_conv, 'DET ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'DET-' || p_key, 'held', p_confirmed);
  INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (v_msg, v_conv, 'customer', 'text', 'synthetic');
  INSERT INTO ids VALUES (p_key, v_order), ('conv_' || p_key, v_conv), ('msg_' || p_key, v_msg);
END $$;

CREATE FUNCTION pg_temp.mk_voucher(p_key text, p_order text, p_ocr text, p_created timestamptz DEFAULT '2026-07-01T00:00:00Z',
                                   p_status text DEFAULT 'pending_review', p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_doc uuid := gen_random_uuid(); v_order uuid := CASE WHEN p_order IS NULL THEN NULL ELSE pg_temp.uid(p_order) END;
BEGIN
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash,
                               source, uploaded_by, ocr_status, ocr_attempts, ocr_error_code, created_at)
    VALUES (v_doc, pg_temp.uid(p_acc), v_order, 'voucher', p_status, CASE WHEN v_order IS NULL THEN 'pending' ELSE 'direct' END, 'DET-' || p_key,
            'account-' || pg_temp.uid(p_acc) || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10, encode(sha256(convert_to(p_key, 'UTF8')), 'hex'),
            'upload', pg_temp.uid(p_user), p_ocr, CASE WHEN p_ocr IN ('done','failed') THEN 1 ELSE 0 END, CASE WHEN p_ocr = 'failed' THEN 'ocr_timeout' END, p_created);
  INSERT INTO ids VALUES (p_key, v_doc);
END $$;

CREATE FUNCTION pg_temp.mk_shipment(p_order text, p_logistic text, p_state text, p_kind text DEFAULT NULL, p_code text DEFAULT NULL, p_version int DEFAULT 1) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_version, logistic_status, tracking_state, last_error_kind, last_error_code,
                               destination_episode, destination_entered_at, created_by)
  VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), '12345678', 'AB12', p_version, p_logistic, p_state, p_kind, p_code,
          CASE WHEN p_logistic = 'at_destination' THEN 1 ELSE 0 END, CASE WHEN p_logistic = 'at_destination' THEN '2026-07-02T00:00:00Z'::timestamptz END, pg_temp.uid('sup'))
$$;

CREATE FUNCTION pg_temp.mk_customer_dispatch(p_order text, p_doc text, p_status text, p_created timestamptz) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_customer_template_dispatches (account_id, order_id, voucher_document_id, kind, status, conversation_id, template_name, template_language, actor_user_id, created_at, claimed_at)
  VALUES (pg_temp.uid('acc'), pg_temp.uid(p_order), pg_temp.uid(p_doc), 'summary', p_status, pg_temp.uid('conv_' || p_order), 'tpl', 'es', pg_temp.uid('sup'), p_created, p_created)
$$;

DO $$
DECLARE k text; v_evid uuid := gen_random_uuid(); v_dispatch uuid := gen_random_uuid();
BEGIN
  FOREACH k IN ARRAY ARRAY['o_doc','o_vcancel','o_cust','o_cust_ok','o_cancel','o_pack','o_vmsg','o_vmsg_old','o_smsg','o_smsg_retry',
                           'o_nf','o_int','o_bal','o_man','o_paid'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_order('o_nf_old', '2025-01-01T00:00:00Z');
  PERFORM pg_temp.mk_order('o_untrusted', '2026-03-01T00:00:00Z');

  -- vouchers: AUD-01 expects only v1; AUD-03 only v_fail
  PERFORM pg_temp.mk_voucher('v1', NULL, 'done');
  PERFORM pg_temp.mk_voucher('v_none', NULL, 'none');
  PERFORM pg_temp.mk_voucher('v_direct', 'o_doc', 'done');
  PERFORM pg_temp.mk_voucher('v_old', NULL, 'done', '2025-01-01T00:00:00Z');
  PERFORM pg_temp.mk_voucher('v_fail', 'o_doc', 'failed');
  PERFORM pg_temp.mk_voucher('v_rej', 'o_doc', 'failed', '2026-07-01T00:00:00Z', 'rejected');
  PERFORM pg_temp.mk_voucher('v_fail_cancel', 'o_vcancel', 'failed');

  -- AUD-07: customer templates
  PERFORM pg_temp.mk_voucher('d_cust', 'o_cust', 'none');
  PERFORM pg_temp.mk_customer_dispatch('o_cust', 'd_cust', 'failed', '2026-07-03T00:00:00Z');
  PERFORM pg_temp.mk_voucher('d_ok_a', 'o_cust_ok', 'none');
  PERFORM pg_temp.mk_voucher('d_ok_b', 'o_cust_ok', 'none');
  PERFORM pg_temp.mk_customer_dispatch('o_cust_ok', 'd_ok_a', 'failed', '2026-07-03T00:00:00Z');
  PERFORM pg_temp.mk_customer_dispatch('o_cust_ok', 'd_ok_b', 'sent', '2026-07-04T00:00:00Z');
  PERFORM pg_temp.mk_voucher('d_cancel', 'o_cancel', 'none');
  PERFORM pg_temp.mk_customer_dispatch('o_cancel', 'd_cancel', 'failed', '2026-07-03T00:00:00Z');

  -- AUD-07: packaging
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, source_message_id, uploaded_by)
    VALUES (v_evid, pg_temp.uid('acc'), pg_temp.uid('o_pack'), 'evidence', 'active', 'direct', 'DET-evid', 'account-' || pg_temp.uid('acc') || '/orders/x/evidence/e.jpg',
            'e.jpg', 'image/jpeg', 10, encode(sha256(convert_to('evid', 'UTF8')), 'hex'), 'chat_message', pg_temp.uid('msg_o_pack'), pg_temp.uid('sup'));
  INSERT INTO order_template_dispatches (id, account_id, order_id, request_key, evidence_document_id, conversation_id, template_name, template_language, actor_user_id)
    VALUES (v_dispatch, pg_temp.uid('acc'), pg_temp.uid('o_pack'), 'DET-pack', v_evid, pg_temp.uid('conv_o_pack'), 'tpl', 'es', pg_temp.uid('sup'));
  UPDATE order_template_dispatches SET status = 'failed', error_code = 'meta_error', finished_at = now() WHERE id = v_dispatch;

  -- AUD-07: shipment notices
  PERFORM pg_temp.mk_shipment('o_vmsg', 'in_transit', 'active');
  INSERT INTO order_shipment_voucher_messages (account_id, order_id, identifier_version, status) VALUES (pg_temp.uid('acc'), pg_temp.uid('o_vmsg'), 1, 'failed');
  PERFORM pg_temp.mk_shipment('o_vmsg_old', 'in_transit', 'active', NULL, NULL, 2);
  INSERT INTO order_shipment_voucher_messages (account_id, order_id, identifier_version, status) VALUES (pg_temp.uid('acc'), pg_temp.uid('o_vmsg_old'), 1, 'failed');
  PERFORM pg_temp.mk_shipment('o_smsg', 'at_destination', 'active');
  INSERT INTO order_shipment_messages (account_id, order_id, destination_episode, kind, status, next_attempt_at)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_smsg'), 1, 'destination_15d_customer', 'failed', NULL);
  PERFORM pg_temp.mk_shipment('o_smsg_retry', 'at_destination', 'active');
  INSERT INTO order_shipment_messages (account_id, order_id, destination_episode, kind, status, next_attempt_at)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_smsg_retry'), 1, 'destination_15d_customer', 'failed', now() + interval '1 hour');

  -- AUD-08
  PERFORM pg_temp.mk_shipment('o_nf', NULL, 'requires_attention', 'order', 'not_found');
  PERFORM pg_temp.mk_shipment('o_nf_old', NULL, 'requires_attention', 'order', 'not_found');
  PERFORM pg_temp.mk_shipment('o_int', NULL, 'requires_attention', 'integration', 'timeout');

  -- AUD-14
  PERFORM pg_temp.mk_shipment('o_bal', 'delivered', 'delivered');
  PERFORM pg_temp.mk_shipment('o_paid', 'delivered', 'delivered');
  PERFORM pg_temp.mk_shipment('o_untrusted', 'delivered', 'delivered');
  UPDATE order_financials SET paid_confirmed = 10, financial_status = 'paid', paid_at = now() WHERE order_id = pg_temp.uid('o_paid');
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o_man'), pg_temp.uid('acc'), now(), 'synthetic');
  UPDATE order_financials SET paid_confirmed = 3, financial_status = 'partially_paid' WHERE order_id = pg_temp.uid('o_man');

  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    SELECT pg_temp.uid('acc'), pg_temp.uid(x), 'synthetic', pg_temp.uid('sup'), 'synthetic', 0, FALSE FROM unnest(ARRAY['o_cancel','o_vcancel']) x;

  PERFORM pg_temp.mk_voucher('vb', NULL, 'failed', '2026-07-01T00:00:00Z', 'pending_review', 'accb', 'foreign');
END $$;

-- ---------------- helpers ----------------
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

-- Everything the engine may only READ.
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_documents x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_financials x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_logistics x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_voucher_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_customer_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x)))
$$;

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
DECLARE c uuid := pg_temp.uid(p_caller); r text; n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    IF p_sql ILIKE 'select%' THEN
      EXECUTE p_sql INTO r;
    ELSE
      EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; r := n::text;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    r := 'ERR:' || SQLSTATE;
  END;
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.own(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; RETURN n::text;
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERR:' || SQLSTATE;
END $$;

-- One detection run as the backend; fails the test if any source row changed.
CREATE FUNCTION pg_temp.detect(p_type text, p_limit int DEFAULT 100, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.run_logistics_detection(%L,%L,%s)', pg_temp.uid(p_acc), p_type, p_limit));
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: detection % changed a source row', p_type; END IF;
  IF j ? 'err' THEN RETURN 'ERR:' || (j->>'err'); END IF;
  IF (j->>'ok') = 'false' THEN RETURN 'no:' || (j->>'reason'); END IF;
  RETURN format('c=%s r=%s l=%s x=%s more=%s', j->>'created', j->>'reopened', j->>'linked', j->>'cleared', j->>'has_more');
END $$;

CREATE FUNCTION pg_temp.subjects(p_type text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(m.k || CASE WHEN i.cause_key <> '' THEN '/' || i.cause_key ELSE '' END, ',' ORDER BY m.k)
    FROM logistics_incidents i JOIN ids m ON m.v = i.subject_id
   WHERE i.account_id = pg_temp.uid('acc') AND i.type_code = p_type
$$;
CREATE FUNCTION pg_temp.inc(p_type text, p_subject text) RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM logistics_incidents WHERE type_code = p_type AND subject_id = pg_temp.uid(p_subject)
$$;
CREATE FUNCTION pg_temp.state(p_type text, p_subject text) RETURNS text LANGUAGE sql AS $$
  SELECT count(*) || ':' || min(i.status) || ':reopens=' || min(i.reopen_count) || ':present=' || bool_and(d.present)
    FROM logistics_incidents i JOIN logistics_incident_detections d ON d.incident_id = i.id
   WHERE i.type_code = p_type AND i.subject_id = pg_temp.uid(p_subject)
$$;
-- assign + resolve through the F3-01A functions, as logistics
CREATE FUNCTION pg_temp.human_resolve(p_incident uuid, p_key text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v int; j jsonb;
BEGIN
  SELECT row_version INTO v FROM logistics_incidents WHERE id = p_incident;
  j := pg_temp.svc(format('select public.assign_logistics_incident(%L,%L,%L,%L,%s,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), p_key || '-a', p_incident, v, pg_temp.uid('logi')));
  IF (j->>'ok') IS DISTINCT FROM 'true' THEN RETURN 'assign:' || j::text; END IF;
  j := pg_temp.svc(format('select public.resolve_logistics_incident(%L,%L,%L,%L,%s,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), p_key || '-r', p_incident, v + 1, 'handled by a person'));
  RETURN COALESCE(j->>'status', j::text);
END $$;

DO $$
DECLARE
  t text; r jsonb; v_events text; v_inc uuid; v_nil uuid := '00000000-0000-0000-0000-000000000000';
BEGIN
  -- ---------------- gates: everything off by default ----------------
  PERFORM pg_temp.expect('no settings: nothing runs', pg_temp.detect('AUD-03'), 'no:disabled');
  INSERT INTO logistics_incident_settings (account_id) VALUES (pg_temp.uid('acc'));
  PERFORM pg_temp.expect('incidents switched off by default', pg_temp.detect('AUD-03'), 'no:disabled');
  UPDATE logistics_incident_settings SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('history window must be chosen explicitly', pg_temp.detect('AUD-03'), 'no:detect_from_required');
  UPDATE logistics_incident_settings SET detect_from = '2026-01-01T00:00:00Z' WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('rules are off by default', pg_temp.detect('AUD-03'), 'no:rule_disabled');
  PERFORM pg_temp.expect('a pending rule cannot be enabled', pg_temp.own(format('insert into logistics_incident_rules (account_id, type_code, enabled) values (%L, %L, true)', pg_temp.uid('acc'), 'AUD-05')), 'ERR:23514');
  PERFORM pg_temp.expect('a pending rule cannot be run', pg_temp.detect('AUD-05'), 'ERR:22023:invalid_request');
  PERFORM pg_temp.expect('the limit is bounded', pg_temp.detect('AUD-03', 0), 'ERR:22023:invalid_request');
  INSERT INTO logistics_incident_rules (account_id, type_code, enabled) SELECT pg_temp.uid('acc'), x, TRUE FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) x;
  PERFORM pg_temp.expect('nothing detected before any run', (SELECT count(*)::text FROM logistics_incidents WHERE account_id = pg_temp.uid('acc')), '0');

  UPDATE order_shipment_settings SET shalom_tracking_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('tracking off: AUD-08 does not run', pg_temp.detect('AUD-08'), 'no:source_disabled');
  UPDATE order_shipment_settings SET shalom_tracking_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  UPDATE order_payment_settings SET balance_trusted_since = NULL WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('untrusted balance: AUD-14 does not run', pg_temp.detect('AUD-14'), 'no:source_disabled');
  UPDATE order_payment_settings SET balance_trusted_since = '2026-06-01T00:00:00Z' WHERE account_id = pg_temp.uid('acc');

  -- ---------------- detection and absence of false positives ----------------
  PERFORM pg_temp.expect('AUD-01 run', pg_temp.detect('AUD-01'), 'c=1 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('AUD-01 only the processed voucher without order', pg_temp.subjects('AUD-01'), 'v1');
  PERFORM pg_temp.expect('AUD-03 run', pg_temp.detect('AUD-03'), 'c=1 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('AUD-03 not the rejected nor the cancelled one', pg_temp.subjects('AUD-03'), 'v_fail');
  PERFORM pg_temp.expect('AUD-07 run', pg_temp.detect('AUD-07'), 'c=4 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('AUD-07 four sources, no superseded / retried / old-guide / cancelled', pg_temp.subjects('AUD-07'),
    'o_cust/customer:summary,o_pack/packaging,o_smsg/shipment:destination_15d_customer,o_vmsg/shipment:voucher');
  PERFORM pg_temp.expect('AUD-08 run', pg_temp.detect('AUD-08'), 'c=1 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('AUD-08 not the integration error nor the old order', pg_temp.subjects('AUD-08'), 'o_nf');
  PERFORM pg_temp.expect('AUD-14 run', pg_temp.detect('AUD-14'), 'c=2 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('AUD-14 not the paid nor the untrusted one', pg_temp.subjects('AUD-14'), 'o_bal,o_man');

  -- ---------------- idempotency ----------------
  SELECT count(*)::text INTO v_events FROM logistics_incident_events WHERE account_id = pg_temp.uid('acc');
  FOREACH t IN ARRAY ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14'] LOOP
    PERFORM pg_temp.expect(t || ' second run changes nothing', pg_temp.detect(t), 'c=0 r=0 l=0 x=0 more=false');
  END LOOP;
  PERFORM pg_temp.expect('no new history on repeated runs', (SELECT count(*)::text FROM logistics_incident_events WHERE account_id = pg_temp.uid('acc')), v_events);

  -- ---------------- system actor and evidence ----------------
  PERFORM pg_temp.expect('every event is a system event', (SELECT count(*)::text FROM logistics_incident_events WHERE account_id = pg_temp.uid('acc') AND (actor_role <> 'system' OR actor_user_id <> v_nil)), '0');
  PERFORM pg_temp.expect('every incident starts detected without assignee', (SELECT count(*)::text FROM logistics_incidents WHERE account_id = pg_temp.uid('acc') AND (status <> 'detected' OR assignee_user_id IS NOT NULL)), '0');
  PERFORM pg_temp.expect('every incident has evidence', (SELECT count(*)::text FROM logistics_incidents i WHERE i.account_id = pg_temp.uid('acc') AND NOT EXISTS (SELECT 1 FROM logistics_incident_evidence e WHERE e.incident_id = i.id)), '0');
  PERFORM pg_temp.expect('the nil actor cannot use the human functions',
    pg_temp.svc(format('select public.create_logistics_incident(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), v_nil, 'det-nil', 'AUD-04', 'order', pg_temp.uid('o_doc')))->>'err', '42501:forbidden');

  -- ---------------- security ----------------
  PERFORM pg_temp.expect('browser cannot run detection', pg_temp.run('sup', format('select public.run_logistics_detection(%L,%L)', pg_temp.uid('acc'), 'AUD-03')), 'ERR:42501');
  PERFORM pg_temp.expect('browser cannot list candidates', pg_temp.run('sup', format('select count(*) from public.logistics_detection_candidates(%L,%L)', pg_temp.uid('acc'), 'AUD-03')), 'ERR:42501');
  PERFORM pg_temp.expect('service_role cannot call the internal candidates function',
    left(pg_temp.svc(format('select to_jsonb(count(*)) from public.logistics_detection_candidates(%L,%L)', pg_temp.uid('acc'), 'AUD-03'))->>'err', 5), '42501');
  PERFORM pg_temp.expect('browser cannot enable a rule', pg_temp.run('sup', format('update logistics_incident_rules set enabled = true where account_id = %L', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('browser cannot touch the detection ledger', pg_temp.run('sup', 'delete from logistics_incident_detections'), 'ERR:42501');
  PERFORM pg_temp.expect('commercial reads no detections', pg_temp.run('comm', 'select count(*) from logistics_incident_detections'), '0');

  -- ---------------- isolation ----------------
  PERFORM pg_temp.expect('another account is still off', pg_temp.detect('AUD-03', 100, 'accb'), 'no:disabled');
  INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) VALUES (pg_temp.uid('accb'), TRUE, '2026-01-01T00:00:00Z');
  INSERT INTO logistics_incident_rules (account_id, type_code, enabled) VALUES (pg_temp.uid('accb'), 'AUD-03', TRUE);
  PERFORM pg_temp.expect('another account detects only its own', pg_temp.detect('AUD-03', 100, 'accb'), 'c=1 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('its incident is its voucher', (SELECT count(*) || ':' || bool_and(subject_id = pg_temp.uid('vb'))::text FROM logistics_incidents WHERE account_id = pg_temp.uid('accb')), '1:true');
  PERFORM pg_temp.expect('foreign reads one incident', pg_temp.run('foreign', 'select count(*) from logistics_incidents'), '1');
  PERFORM pg_temp.expect('foreign reads one detection', pg_temp.run('foreign', 'select count(*) from logistics_incident_detections'), '1');
  PERFORM pg_temp.expect('the first account does not see it', pg_temp.run('sup', format('select count(*) from logistics_incidents where account_id = %L', pg_temp.uid('accb'))), '0');

  -- ---------------- resolution, persistence and reappearance ----------------
  v_inc := pg_temp.inc('AUD-03', 'v_fail');
  PERFORM pg_temp.expect('a person resolves a system incident (F3-01A functions)', pg_temp.human_resolve(v_inc, 'det-1'), 'resolved');
  PERFORM pg_temp.expect('condition still there: the resolution is respected', pg_temp.detect('AUD-03'), 'c=0 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('still one, resolved', pg_temp.state('AUD-03', 'v_fail'), '1:resolved:reopens=0:present=true');
  UPDATE order_documents SET ocr_status = 'done', ocr_error_code = NULL WHERE id = pg_temp.uid('v_fail');
  PERFORM pg_temp.expect('condition gone is only recorded', pg_temp.detect('AUD-03'), 'c=0 r=0 l=0 x=1 more=false');
  PERFORM pg_temp.expect('cleared, still resolved', pg_temp.state('AUD-03', 'v_fail'), '1:resolved:reopens=0:present=false');
  UPDATE order_documents SET ocr_status = 'failed', ocr_error_code = 'ocr_timeout' WHERE id = pg_temp.uid('v_fail');
  PERFORM pg_temp.expect('it came back: reopened', pg_temp.detect('AUD-03'), 'c=0 r=1 l=0 x=0 more=false');
  PERFORM pg_temp.expect('same incident, one reopen', pg_temp.state('AUD-03', 'v_fail'), '1:detected:reopens=1:present=true');
  PERFORM pg_temp.expect('previous resolution kept', (SELECT detail->>'previous_resolution' FROM logistics_incident_events WHERE incident_id = v_inc AND event_type = 'reopened'), 'handled by a person');
  PERFORM pg_temp.expect('resolved again', pg_temp.human_resolve(v_inc, 'det-2'), 'resolved');
  UPDATE order_documents SET ocr_attempts = 2 WHERE id = pg_temp.uid('v_fail');
  PERFORM pg_temp.expect('a NEW failed attempt reopens without a gap', pg_temp.detect('AUD-03'), 'c=0 r=1 l=0 x=0 more=false');
  PERFORM pg_temp.expect('two reopens', pg_temp.state('AUD-03', 'v_fail'), '1:detected:reopens=2:present=true');
  UPDATE order_documents SET ocr_status = 'done', ocr_error_code = NULL WHERE id = pg_temp.uid('v_fail');
  PERFORM pg_temp.expect('active incident: clearing does not resolve it', pg_temp.detect('AUD-03'), 'c=0 r=0 l=0 x=1 more=false');
  UPDATE order_documents SET ocr_status = 'failed', ocr_error_code = 'ocr_timeout' WHERE id = pg_temp.uid('v_fail');
  PERFORM pg_temp.expect('active incident: reappearance only links', pg_temp.detect('AUD-03'), 'c=0 r=0 l=1 x=0 more=false');
  PERFORM pg_temp.expect('never duplicated', pg_temp.state('AUD-03', 'v_fail'), '1:detected:reopens=2:present=true');

  UPDATE order_financials SET paid_confirmed = 10, financial_status = 'paid', paid_at = now() WHERE order_id = pg_temp.uid('o_bal');
  PERFORM pg_temp.expect('AUD-14 paid: recorded as cleared', pg_temp.detect('AUD-14'), 'c=0 r=0 l=0 x=1 more=false');
  PERFORM pg_temp.expect('the engine never resolves', pg_temp.state('AUD-14', 'o_bal'), '1:detected:reopens=0:present=false');

  -- AUD-08: refreshing a guide is not evidence that it was found
  v_inc := pg_temp.inc('AUD-08', 'o_nf');
  PERFORM pg_temp.expect('a person resolves the not-found incident', pg_temp.human_resolve(v_inc, 'det-nf'), 'resolved');
  UPDATE order_shipments SET tracking_state = 'active' WHERE order_id = pg_temp.uid('o_nf');
  PERFORM pg_temp.expect('manual refresh does not clear it', pg_temp.detect('AUD-08'), 'c=0 r=0 l=0 x=0 more=false');
  UPDATE order_shipments SET last_error_kind = 'integration', last_error_code = 'timeout' WHERE order_id = pg_temp.uid('o_nf');
  PERFORM pg_temp.expect('a provider error does not clear it', pg_temp.detect('AUD-08'), 'c=0 r=0 l=0 x=0 more=false');
  UPDATE order_shipments SET tracking_state = 'requires_attention', last_error_kind = 'order', last_error_code = 'not_found' WHERE order_id = pg_temp.uid('o_nf');
  PERFORM pg_temp.expect('same guide not found again: the resolution is respected', pg_temp.detect('AUD-08'), 'c=0 r=0 l=0 x=0 more=false');
  PERFORM pg_temp.expect('still resolved', pg_temp.state('AUD-08', 'o_nf'), '1:resolved:reopens=0:present=true');
  UPDATE order_shipments SET tracking_state = 'active', last_error_kind = NULL, last_error_code = NULL WHERE order_id = pg_temp.uid('o_nf');
  PERFORM pg_temp.expect('a good answer clears it', pg_temp.detect('AUD-08'), 'c=0 r=0 l=0 x=1 more=false');
  UPDATE order_shipments SET tracking_state = 'requires_attention', last_error_kind = 'order', last_error_code = 'not_found' WHERE order_id = pg_temp.uid('o_nf');
  PERFORM pg_temp.expect('not found after having been found: reopened', pg_temp.detect('AUD-08'), 'c=0 r=1 l=0 x=0 more=false');
  PERFORM pg_temp.expect('resolved once more', pg_temp.human_resolve(v_inc, 'det-nf2'), 'resolved');
  UPDATE order_shipments SET identifier_version = 2 WHERE order_id = pg_temp.uid('o_nf');
  PERFORM pg_temp.expect('a corrected guide that is not found either: reopened', pg_temp.detect('AUD-08'), 'c=0 r=1 l=0 x=0 more=false');
  PERFORM pg_temp.expect('AUD-08 never duplicated', pg_temp.state('AUD-08', 'o_nf'), '1:detected:reopens=2:present=true');

  -- ---------------- coexistence with manual incidents, bounded batches ----------------
  PERFORM pg_temp.mk_voucher('v_manual', 'o_doc', 'failed');
  PERFORM pg_temp.expect('a person creates first',
    pg_temp.svc(format('select public.create_logistics_incident(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'det-manual', 'AUD-03', 'document', pg_temp.uid('v_manual')))->>'created', 'true');
  PERFORM pg_temp.expect('the engine links to it', pg_temp.detect('AUD-03'), 'c=0 r=0 l=1 x=0 more=false');
  PERFORM pg_temp.expect('one incident for that voucher', pg_temp.state('AUD-03', 'v_manual'), '1:detected:reopens=0:present=true');
  PERFORM pg_temp.mk_voucher('v_l1', 'o_doc', 'failed', '2026-07-05T00:00:00Z');
  PERFORM pg_temp.mk_voucher('v_l2', 'o_doc', 'failed', '2026-07-06T00:00:00Z');
  PERFORM pg_temp.expect('batch of one', pg_temp.detect('AUD-03', 1), 'c=1 r=0 l=0 x=0 more=true');
  PERFORM pg_temp.expect('the rest', pg_temp.detect('AUD-03', 1), 'c=1 r=0 l=0 x=0 more=false');

  -- ================ F3-01B.1 hardening ================

  -- AUD-01: a voucher whose OCR has just finished may still be associated by the same request
  PERFORM pg_temp.mk_voucher('v_busy', NULL, 'done');
  UPDATE order_documents SET ocr_claimed_at = now() WHERE id = pg_temp.uid('v_busy');
  PERFORM pg_temp.expect('AUD-01 waits while it may still be processing', pg_temp.detect('AUD-01'), 'c=0 r=0 l=0 x=0 more=false');
  UPDATE order_documents SET ocr_claimed_at = now() - interval '10 minutes' WHERE id = pg_temp.uid('v_busy');
  PERFORM pg_temp.expect('AUD-01 afterwards', pg_temp.detect('AUD-01'), 'c=1 r=0 l=0 x=0 more=false');
  UPDATE order_documents SET ocr_status = 'pending', ocr_claimed_at = now() WHERE id = pg_temp.uid('v_busy');
  PERFORM pg_temp.expect('AUD-01 reprocessing does not clear it', pg_temp.detect('AUD-01'), 'c=0 r=0 l=0 x=0 more=false');

  -- AUD-03: solved by a LATER validated voucher; an upload made after the validation is still a failure
  PERFORM pg_temp.mk_voucher('v_f4', 'o_paid', 'failed');
  PERFORM pg_temp.expect('AUD-03 failed upload', pg_temp.detect('AUD-03'), 'c=1 r=0 l=0 x=0 more=false');
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, version, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash,
                               source, uploaded_by, validated_by, validated_at, reviewed_data, created_at)
    VALUES (gen_random_uuid(), pg_temp.uid('acc'), pg_temp.uid('o_paid'), 'voucher', 'validated', 'direct', 1, 'DET-valid', 'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/ok/v.pdf',
            'v.pdf', 'application/pdf', 10, encode(sha256(convert_to('valid', 'UTF8')), 'hex'), 'upload', pg_temp.uid('sup'), pg_temp.uid('sup'), '2026-08-01T00:00:00Z', '{}'::jsonb, '2026-07-15T00:00:00Z');
  PERFORM pg_temp.expect('AUD-03 solved by the validated voucher', pg_temp.detect('AUD-03'), 'c=0 r=0 l=0 x=1 more=false');
  PERFORM pg_temp.mk_voucher('v_f5', 'o_paid', 'failed', '2026-09-01T00:00:00Z');
  PERFORM pg_temp.expect('AUD-03 a failed replacement uploaded later is flagged', pg_temp.detect('AUD-03'), 'c=1 r=0 l=0 x=0 more=false');
  UPDATE order_documents SET ocr_status = 'pending', ocr_attempts = 2, ocr_error_code = NULL, ocr_claimed_at = now() WHERE id = pg_temp.uid('v_f5');
  PERFORM pg_temp.expect('AUD-03 a retry in flight does not clear it', pg_temp.detect('AUD-03'), 'c=0 r=0 l=0 x=0 more=false');
  UPDATE order_documents SET ocr_status = 'failed', ocr_error_code = 'ocr_timeout' WHERE id = pg_temp.uid('v_f5');
  PERFORM pg_temp.expect('AUD-03 new failed attempt on an open incident', pg_temp.detect('AUD-03'), 'c=0 r=0 l=1 x=0 more=false');
  PERFORM pg_temp.expect('the new instance is in the history', (SELECT event_type || ':' || (detail->>'trigger') || ':' || (detail->>'previous_fingerprint') || '>' || (detail->>'fingerprint')
    FROM logistics_incident_events WHERE incident_id = pg_temp.inc('AUD-03', 'v_f5') ORDER BY version DESC LIMIT 1), 'evidence_added:new_instance:1>2');

  -- AUD-07 packaging: real retry of the same dispatch, then reappearance, then success
  v_inc := pg_temp.inc('AUD-07', 'o_pack');
  PERFORM pg_temp.expect('a person resolves the packaging failure', pg_temp.human_resolve(v_inc, 'det-pk'), 'resolved');
  UPDATE order_template_dispatches SET status = 'claimed', attempt = attempt + 1, claimed_at = clock_timestamp() WHERE order_id = pg_temp.uid('o_pack');
  PERFORM pg_temp.expect('AUD-07 retry claimed: not cleared', pg_temp.detect('AUD-07'), 'c=0 r=0 l=0 x=0 more=false');
  UPDATE order_template_dispatches SET status = 'sending', sending_at = clock_timestamp() WHERE order_id = pg_temp.uid('o_pack');
  UPDATE order_template_dispatches SET status = 'failed', error_code = 'meta_error', finished_at = clock_timestamp() WHERE order_id = pg_temp.uid('o_pack');
  PERFORM pg_temp.expect('AUD-07 the retry failed: reopened', pg_temp.detect('AUD-07'), 'c=0 r=1 l=0 x=0 more=false');
  PERFORM pg_temp.expect('the reopening says why', (SELECT detail->>'trigger' FROM logistics_incident_events WHERE incident_id = v_inc AND event_type = 'reopened'), 'new_instance');
  UPDATE order_template_dispatches SET status = 'claimed', attempt = attempt + 1, claimed_at = clock_timestamp() WHERE order_id = pg_temp.uid('o_pack');
  UPDATE order_template_dispatches SET status = 'sending', sending_at = clock_timestamp() WHERE order_id = pg_temp.uid('o_pack');
  UPDATE order_template_dispatches SET status = 'sent', wamid = 'wamid-det-pack', finished_at = clock_timestamp() WHERE order_id = pg_temp.uid('o_pack');
  PERFORM pg_temp.expect('AUD-07 sent: cleared, not resolved', pg_temp.detect('AUD-07'), 'c=0 r=0 l=0 x=1 more=false');
  PERFORM pg_temp.expect('still open for a person', pg_temp.state('AUD-07', 'o_pack'), '1:detected:reopens=1:present=false');

  -- AUD-07 destination message: the existing manual retry leaves it pending
  r := pg_temp.svc(format('select public.retry_shipment_message(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'),
                          (SELECT id FROM order_shipment_messages WHERE order_id = pg_temp.uid('o_smsg'))));
  PERFORM pg_temp.expect('real message retry accepted', COALESCE(r->>'ok', r->>'err'), 'true');
  PERFORM pg_temp.expect('AUD-07 pending retry: not cleared', pg_temp.detect('AUD-07'), 'c=0 r=0 l=0 x=0 more=false');

  -- AUD-07 manual and automatic
  PERFORM pg_temp.mk_order('o_dup_same'); PERFORM pg_temp.mk_order('o_dup_other');
  PERFORM pg_temp.mk_voucher('d_dup_same', 'o_dup_same', 'none'); PERFORM pg_temp.mk_voucher('d_dup_other', 'o_dup_other', 'none');
  PERFORM pg_temp.mk_customer_dispatch('o_dup_same', 'd_dup_same', 'failed', '2026-07-03T00:00:00Z');
  PERFORM pg_temp.mk_customer_dispatch('o_dup_other', 'd_dup_other', 'failed', '2026-07-03T00:00:00Z');
  PERFORM pg_temp.svc(format('select public.create_logistics_incident(%L,%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'det-dup-1', 'AUD-07', 'order', pg_temp.uid('o_dup_same'), 'customer:summary'));
  PERFORM pg_temp.svc(format('select public.create_logistics_incident(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'det-dup-2', 'AUD-07', 'order', pg_temp.uid('o_dup_other')));
  PERFORM pg_temp.expect('AUD-07 with manual incidents', pg_temp.detect('AUD-07'), 'c=1 r=0 l=1 x=0 more=false');
  PERFORM pg_temp.expect('same cause key: one incident', (SELECT count(*)::text FROM logistics_incidents WHERE type_code = 'AUD-07' AND subject_id = pg_temp.uid('o_dup_same')), '1');
  -- KNOWN, pending a functional decision: a manual incident under another cause key does not absorb the automatic one
  PERFORM pg_temp.expect('different cause key: two incidents (current behaviour)', (SELECT count(*)::text FROM logistics_incidents WHERE type_code = 'AUD-07' AND subject_id = pg_temp.uid('o_dup_other')), '2');

  -- AUD-08 with the REAL Shalom functions: refresh -> claim -> apply
  PERFORM pg_temp.mk_order('o_real');
  PERFORM pg_temp.mk_shipment('o_real', NULL, 'requires_attention', 'order', 'not_found');
  PERFORM pg_temp.expect('AUD-08 detected', pg_temp.detect('AUD-08'), 'c=1 r=0 l=0 x=0 more=false');
  v_inc := pg_temp.inc('AUD-08', 'o_real');
  PERFORM pg_temp.expect('resolved by a person', pg_temp.human_resolve(v_inc, 'det-real'), 'resolved');
  r := pg_temp.svc(format('select public.request_shipment_refresh(%L,%L,%L,0,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_real'), clock_timestamp()));
  PERFORM pg_temp.expect('real refresh accepted', COALESCE(r->>'ok', r->>'err'), 'true');
  PERFORM pg_temp.expect('after a real refresh: not cleared', pg_temp.detect('AUD-08'), 'c=0 r=0 l=0 x=0 more=false');
  r := pg_temp.svc(format('select public.claim_shipment_polls(1,600,%L,%L)', pg_temp.uid('o_real'), clock_timestamp()));
  r := pg_temp.svc(format('select public.apply_shipment_poll(%L,%L,%L,1,%L,%L,''manual'',''not_found'',404,10,NULL,''{}''::jsonb,''h1'',NULL,NULL,TRUE,''not_found'')',
                          pg_temp.uid('acc'), pg_temp.uid('o_real'), r->0->>'claim_token', clock_timestamp(), clock_timestamp()));
  PERFORM pg_temp.expect('real poll: not found applied', COALESCE(r->>'applied', r->>'err'), 'true');
  PERFORM pg_temp.expect('same guide not found again: respected', pg_temp.detect('AUD-08'), 'c=0 r=0 l=0 x=0 more=false');
  r := pg_temp.svc(format('select public.request_shipment_refresh(%L,%L,%L,0,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_real'), clock_timestamp()));
  r := pg_temp.svc(format('select public.claim_shipment_polls(1,600,%L,%L)', pg_temp.uid('o_real'), clock_timestamp()));
  r := pg_temp.svc(format('select public.apply_shipment_poll(%L,%L,%L,1,%L,%L,''manual'',''ok'',200,10,''in_transit'',''{}''::jsonb,''h2'',NULL,%L,FALSE,NULL)',
                          pg_temp.uid('acc'), pg_temp.uid('o_real'), r->0->>'claim_token', clock_timestamp(), clock_timestamp(), now() + interval '3 hours'));
  PERFORM pg_temp.expect('real poll: found', COALESCE(r->>'applied', r->>'err'), 'true');
  PERFORM pg_temp.expect('a real good answer clears it', pg_temp.detect('AUD-08'), 'c=0 r=0 l=0 x=1 more=false');

  -- AUD-14 with the REAL payment functions
  PERFORM pg_temp.mk_order('o_pay');
  PERFORM pg_temp.mk_shipment('o_pay', 'delivered', 'delivered');
  PERFORM pg_temp.expect('AUD-14 delivered, unpaid', pg_temp.detect('AUD-14'), 'c=1 r=0 l=0 x=0 more=false');
  r := pg_temp.svc(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_pay'), 'det-pay-1', '10', 'full', now()));
  PERFORM pg_temp.expect('payment registered, unconfirmed', COALESCE(r->>'status', r->>'err'), 'recorded');
  -- KNOWN, pending a functional decision: an unconfirmed payment is not balance covered
  PERFORM pg_temp.expect('AUD-14 stays while unconfirmed (current behaviour)', pg_temp.detect('AUD-14'), 'c=0 r=0 l=0 x=0 more=false');
  r := pg_temp.svc(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), r->>'payment_id'));
  PERFORM pg_temp.expect('payment confirmed', COALESCE(r->>'financial_status', r->>'err'), 'paid');
  PERFORM pg_temp.expect('AUD-14 cleared after the payment', pg_temp.detect('AUD-14'), 'c=0 r=0 l=0 x=1 more=false');
  PERFORM pg_temp.expect('the engine did not resolve it', pg_temp.state('AUD-14', 'o_pay'), '1:detected:reopens=0:present=false');

  -- idempotency after all of the above
  FOREACH t IN ARRAY ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14'] LOOP
    PERFORM pg_temp.detect(t);
    PERFORM pg_temp.expect(t || ' settles: a repeated run changes nothing', pg_temp.detect(t), 'c=0 r=0 l=0 x=0 more=false');
  END LOOP;

  -- ---------------- account deletion ----------------
  DELETE FROM accounts WHERE id = pg_temp.uid('accb');
  PERFORM pg_temp.expect('account deletion removes rules and detections', (SELECT ((SELECT count(*) FROM logistics_incident_rules WHERE account_id = pg_temp.uid('accb'))
    + (SELECT count(*) FROM logistics_incident_detections WHERE account_id = pg_temp.uid('accb')) + (SELECT count(*) FROM logistics_incidents WHERE account_id = pg_temp.uid('accb')))::text), '0');
END $$;

SELECT 'LOGISTICS_DETECTION=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
