-- Behaviour test for 20270206000000_admin_close_without_voucher (FIN-FIX-03). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/fin-fix-03-close-without-voucher-test.sql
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

CREATE FUNCTION pg_temp.st(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT tracking_state || '/' || coalesce(stop_reason, '-') || '/' || (next_poll_at IS NOT NULL)::text FROM order_shipments WHERE order_id = pg_temp.uid(p_order) $$;
CREATE FUNCTION pg_temp.close_row(p_order text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result)
  VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), pg_temp.uid('logi'), 'Logistica', 'no_conversation') $$;


CREATE FUNCTION pg_temp.elig(p_order text, p_actor text DEFAULT 'logi') RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.order_admin_close_eligibility(pg_temp.uid('acc'), pg_temp.uid(p_actor), pg_temp.uid(p_order)) $$;
CREATE FUNCTION pg_temp.close(p_order text, p_actor text DEFAULT 'logi') RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.close_order_administratively(pg_temp.uid('acc'), pg_temp.uid(p_actor), pg_temp.uid(p_order)) $$;
CREATE FUNCTION pg_temp.stage(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT stage FROM conversation_routing WHERE conversation_id = pg_temp.uid('conv_' || p_order) $$;
-- fingerprint of everything that must NOT change when an order is closed administratively
CREATE FUNCTION pg_temp.untouched(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws('|',
    (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid(p_order)),
    (SELECT coalesce(md5(f::text), '-') FROM order_financials f WHERE f.order_id = pg_temp.uid(p_order)),
    (SELECT md5(o::text) FROM order_confirmations o WHERE o.id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_manual_deliveries WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_finalizations WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM order_documents WHERE order_id = pg_temp.uid(p_order)),
    (SELECT coalesce(string_agg(status, ','), '-') FROM order_documents WHERE order_id = pg_temp.uid(p_order)),
    (SELECT coalesce(string_agg(status, ','), '-') FROM order_logistics WHERE order_id = pg_temp.uid(p_order)),
    (SELECT count(*) FROM messages WHERE conversation_id = pg_temp.uid('conv_' || p_order)),
    (SELECT coalesce(string_agg(logistic_status, ','), '-') FROM order_shipments WHERE order_id = pg_temp.uid(p_order))
  ) $$;

SELECT pg_temp.mk_order(k) FROM unnest(ARRAY['o_nodoc','o_pending','o_both','o_cancel','o_deliv','o_hist','o_ship','o_multi_a']) k;
-- logistic attention for each chat (routing row), plus an order_logistics row without any voucher for o_both ("Pendiente voucher" in the UI)
INSERT INTO conversation_routing (conversation_id, account_id, stage, version)
  SELECT pg_temp.uid('conv_' || k), pg_temp.uid('acc'), 'logistics', 1 FROM unnest(ARRAY['o_nodoc','o_pending','o_both','o_cancel','o_deliv','o_hist','o_ship']) k;
INSERT INTO conversation_routing (conversation_id, account_id, stage, version) VALUES (pg_temp.uid('conv_o_multi_a'), pg_temp.uid('acc'), 'logistics', 1);
-- o_multi_b is a second open order of the SAME chat as o_multi_a (inserted directly: confirmed orders are immutable)
INSERT INTO order_confirmations (id, account_id, conversation_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
  SELECT gen_random_uuid(), pg_temp.uid('acc'), pg_temp.uid('conv_o_multi_a'), c.contact_id, 'LC o_multi_b', '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'LC-o_multi_b', 'held'
    FROM conversations c WHERE c.id = pg_temp.uid('conv_o_multi_a');
SELECT pg_temp.mk_voucher('v_pending', 'o_pending');
SELECT pg_temp.mk_shipment('o_ship', 'at_destination');
INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o_deliv'), pg_temp.uid('acc'), now(), 'synthetic');
INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
  VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel'), 'synthetic', pg_temp.uid('sup'), 'QA', 0, FALSE);
-- a HISTORICAL closure (made while the voucher gate existed) that must stay byte-identical
INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result)
  VALUES (pg_temp.uid('o_hist'), pg_temp.uid('acc'), pg_temp.uid('sup'), 'Historic', 'returned');
CREATE TEMP TABLE hist AS SELECT md5(c::text) AS h FROM order_admin_closures c WHERE c.order_id = pg_temp.uid('o_hist');

-- 1. the acceptance case: confirmed order, no documents at all -> eligible, no voucher reason
SELECT pg_temp.expect('no documents: can_close', pg_temp.elig('o_nodoc') ->> 'can_close', 'true');
SELECT pg_temp.expect('no documents: no reason', coalesce(pg_temp.elig('o_nodoc') ->> 'reason', 'none'), 'none');
SELECT pg_temp.expect('voucher info stays false (informational)', pg_temp.elig('o_nodoc') ->> 'voucher_validated', 'false');
SELECT pg_temp.expect('pending_review voucher: can_close', pg_temp.elig('o_pending') ->> 'can_close', 'true');
SELECT pg_temp.expect('supervisor can_close too', pg_temp.elig('o_nodoc', 'sup') ->> 'can_close', 'true');

-- 2. still guarded
SELECT pg_temp.expect('cancelled stays refused', pg_temp.elig('o_cancel') ->> 'reason', 'order_cancelled');
SELECT pg_temp.expect('delivered stays refused', pg_temp.elig('o_deliv') ->> 'reason', 'already_delivered');
SELECT pg_temp.expect('cancelled: close refused', pg_temp.close('o_cancel') ->> 'reason', 'order_cancelled');
SELECT pg_temp.expect('delivered: close refused', pg_temp.close('o_deliv') ->> 'reason', 'already_delivered');
SELECT pg_temp.expect('refused closes write nothing', (SELECT count(*)::text FROM order_admin_closures WHERE order_id IN (pg_temp.uid('o_cancel'), pg_temp.uid('o_deliv'))), '0');
CREATE FUNCTION pg_temp.denied(p_actor text, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.close_order_administratively(pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid('o_nodoc'));
  RETURN 'allowed';
EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE;
END $$;
SELECT pg_temp.expect('Comercial cannot close', pg_temp.denied('comm'), '42501');
SELECT pg_temp.expect('foreign supervisor is refused (not allowed)', (pg_temp.denied('foreign') <> 'allowed')::text, 'true');
SELECT pg_temp.expect('nothing closed by refused actors', (SELECT count(*)::text FROM order_admin_closures WHERE order_id = pg_temp.uid('o_nodoc')), '0');

-- 3. closing without voucher: closure + audit + routing, nothing else changes
CREATE TEMP TABLE before AS SELECT pg_temp.untouched('o_nodoc') AS u;
SELECT pg_temp.expect('close without voucher succeeds', pg_temp.close('o_nodoc') ->> 'changed', 'true');
SELECT pg_temp.expect('closure row names the actor', (SELECT closed_by::text FROM order_admin_closures WHERE order_id = pg_temp.uid('o_nodoc')), pg_temp.uid('logi')::text);
SELECT pg_temp.expect('routing returned to Comercial', pg_temp.stage('o_nodoc'), 'commercial');
SELECT pg_temp.expect('routing audit event recorded', (SELECT count(*)::text FROM conversation_routing_events WHERE order_id = pg_temp.uid('o_nodoc') AND reason = 'order_admin_closed' AND actor_user_id = pg_temp.uid('logi')), '1');
SELECT pg_temp.expect('payments, deliveries, documents, messages untouched', pg_temp.untouched('o_nodoc'), (SELECT u FROM before));
SELECT pg_temp.expect('no payment row created', (SELECT count(*)::text FROM order_payments WHERE order_id = pg_temp.uid('o_nodoc')), '0');
SELECT pg_temp.expect('no physical delivery created', (SELECT (SELECT count(*) FROM order_manual_deliveries WHERE order_id = pg_temp.uid('o_nodoc')) + (SELECT count(*) FROM order_finalizations WHERE order_id = pg_temp.uid('o_nodoc')))::text, '0');
-- order_ui_states needs an authenticated caller (order_logistics_access); the closure wrapper it uses is checked directly. The browser path is covered by the real-stack QA.
SELECT pg_temp.expect('UI state is Finalizado', public.order_ui_status_closed(pg_temp.uid('acc'), pg_temp.uid('o_nodoc'), 'processed'), 'finalized');
SELECT pg_temp.expect('an open order keeps its state', public.order_ui_status_closed(pg_temp.uid('acc'), pg_temp.uid('o_both'), 'processed'), 'processed');
SELECT pg_temp.expect('eligibility now reports closed', pg_temp.elig('o_nodoc') ->> 'closed', 'true');

-- 4. idempotent
SELECT pg_temp.expect('second close is a no-op', pg_temp.close('o_nodoc') ->> 'changed', 'false');
SELECT pg_temp.expect('still one closure', (SELECT count(*)::text FROM order_admin_closures WHERE order_id = pg_temp.uid('o_nodoc')), '1');
SELECT pg_temp.expect('still one routing event', (SELECT count(*)::text FROM conversation_routing_events WHERE order_id = pg_temp.uid('o_nodoc') AND reason = 'order_admin_closed'), '1');

-- 5. unvalidated voucher document: closes, document stays pending_review (never validated/rejected by the closure)
SELECT pg_temp.expect('pending_review voucher closes', pg_temp.close('o_pending') ->> 'changed', 'true');
SELECT pg_temp.expect('voucher document untouched', (SELECT status FROM order_documents WHERE id = pg_temp.uid('v_pending')), 'pending_review');

-- 6. Shalom tracking is stopped (FIN-08 / SHALOM-LOAD-01 trigger) and no WhatsApp message is created
UPDATE order_shipments SET next_poll_at = now() - interval '1 minute' WHERE order_id = pg_temp.uid('o_ship');
SELECT pg_temp.expect('shipment before close is polled', pg_temp.st('o_ship'), 'active/-/true');
SELECT pg_temp.expect('close with shipment succeeds', pg_temp.close('o_ship') ->> 'changed', 'true');
SELECT pg_temp.expect('Shalom tracking stopped', pg_temp.st('o_ship'), 'stopped/admin_closed/false');
SELECT pg_temp.expect('no outbound message created', (SELECT count(*)::text FROM messages WHERE conversation_id IN (pg_temp.uid('conv_o_ship'), pg_temp.uid('conv_o_nodoc'), pg_temp.uid('conv_o_pending')) AND sender_type <> 'customer'), '0');

-- 7. another open order of the same chat keeps the conversation in Logistica
SELECT pg_temp.expect('multi-order: closes', pg_temp.close('o_multi_a') ->> 'routing', 'kept_other_orders');
SELECT pg_temp.expect('multi-order: chat stays in Logistica', pg_temp.stage('o_multi_a'), 'logistics');

-- 8. historical closures are not altered
SELECT pg_temp.expect('historical closure byte-identical', (SELECT md5(c::text) FROM order_admin_closures c WHERE c.order_id = pg_temp.uid('o_hist')), (SELECT h FROM hist));
SELECT pg_temp.expect('historical re-close is a no-op', pg_temp.close('o_hist') ->> 'changed', 'false');

-- 9. privileges unchanged
SELECT pg_temp.expect('eligibility only for service_role', (has_function_privilege('service_role','public.order_admin_close_eligibility(uuid,uuid,uuid)','EXECUTE') AND NOT has_function_privilege('authenticated','public.order_admin_close_eligibility(uuid,uuid,uuid)','EXECUTE') AND NOT has_function_privilege('anon','public.order_admin_close_eligibility(uuid,uuid,uuid)','EXECUTE'))::text, 'true');
SELECT pg_temp.expect('close only for service_role', (has_function_privilege('service_role','public.close_order_administratively(uuid,uuid,uuid)','EXECUTE') AND NOT has_function_privilege('authenticated','public.close_order_administratively(uuid,uuid,uuid)','EXECUTE') AND NOT has_function_privilege('anon','public.close_order_administratively(uuid,uuid,uuid)','EXECUTE'))::text, 'true');
SELECT pg_temp.expect('both functions are security definer owned by postgres', (SELECT count(*)::text FROM pg_proc WHERE oid IN ('public.order_admin_close_eligibility(uuid,uuid,uuid)'::regprocedure, 'public.close_order_administratively(uuid,uuid,uuid)'::regprocedure) AND prosecdef AND proowner = 'postgres'::regrole AND 'search_path=public' = ANY(proconfig)), '2');
SELECT pg_temp.expect('voucher gate is gone from the definition', (pg_get_functiondef('public.order_admin_close_eligibility(uuid,uuid,uuid)'::regprocedure) LIKE '%voucher_not_validated%')::text, 'false');

DO $$ BEGIN RAISE NOTICE 'FIN_FIX_03_SQL: ALL PASS (% checks)', (SELECT n FROM counted); END $$;
ROLLBACK;
