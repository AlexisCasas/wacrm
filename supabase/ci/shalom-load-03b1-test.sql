-- Behaviour test for 20270129000000_closed_order_stops_tracking (SHALOM-LOAD-01). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/closed-order-stops-tracking-test.sql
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

SELECT pg_temp.mk_order(k) FROM unnest(ARRAY['o_open','o_closed','o_att','o_deliv','o_none','o_guard']) k;
SELECT pg_temp.mk_shipment(k, 'at_destination') FROM unnest(ARRAY['o_open','o_closed','o_guard']) k;
SELECT pg_temp.mk_shipment('o_att', 'at_origin', 'requires_attention');
SELECT pg_temp.mk_shipment('o_deliv', 'delivered', 'delivered');
UPDATE order_shipments SET next_poll_at = now() - interval '1 minute' WHERE order_id IN (SELECT pg_temp.uid(k) FROM unnest(ARRAY['o_open','o_closed','o_guard']) k);
UPDATE order_shipments SET lease_until = now() + interval '5 minutes', claim_token = gen_random_uuid() WHERE order_id = pg_temp.uid('o_closed');

-- 1. closing stops the shipment in the same transaction; open orders are untouched
SELECT pg_temp.close_row('o_closed');
SELECT pg_temp.expect('closed active shipment is stopped, not polled', pg_temp.st('o_closed'), 'stopped/admin_closed/false');
SELECT pg_temp.expect('claim and lease cleared', (SELECT (claim_token IS NULL AND lease_until IS NULL)::text FROM order_shipments WHERE order_id = pg_temp.uid('o_closed')), 'true');
SELECT pg_temp.expect('stop event recorded with the reason', (SELECT count(*)::text FROM order_shipment_events WHERE order_id = pg_temp.uid('o_closed') AND event_type = 'tracking_stopped' AND detail ->> 'reason' = 'admin_closed'), '1');
SELECT pg_temp.expect('open order keeps tracking', pg_temp.st('o_open'), 'active/-/true');

-- 2. requires_attention is stopped too; delivered stays delivered; no shipment is a no-op
SELECT pg_temp.close_row('o_att');
SELECT pg_temp.expect('attention shipment stopped', pg_temp.st('o_att'), 'stopped/admin_closed/false');
SELECT pg_temp.close_row('o_deliv');
SELECT pg_temp.expect('delivered shipment untouched', pg_temp.st('o_deliv'), 'delivered/-/false');
SELECT pg_temp.close_row('o_none');
SELECT pg_temp.expect('order without shipment: no shipment appears', (SELECT count(*)::text FROM order_shipments WHERE order_id = pg_temp.uid('o_none')), '0');

-- 3. claim safety net: with the trigger off, a closed order's due shipment is still not claimed, an open one is
ALTER TABLE order_admin_closures DISABLE TRIGGER order_admin_closure_stop_tracking;
SELECT pg_temp.close_row('o_guard');
ALTER TABLE order_admin_closures ENABLE TRIGGER order_admin_closure_stop_tracking;
SELECT pg_temp.expect('guard case is still active before claiming', pg_temp.st('o_guard'), 'active/-/true');
SELECT pg_temp.expect('claim skips the closed order', (SELECT count(*)::text FROM jsonb_array_elements(claim_shipment_polls(50, 60, pg_temp.uid('o_guard'))) ), '0');
SELECT pg_temp.expect('claim still serves the open order', (SELECT count(*)::text FROM jsonb_array_elements(claim_shipment_polls(50, 60, pg_temp.uid('o_open'))) ), '1');

-- 4. the trigger function is not callable by API roles
SELECT pg_temp.expect('trigger fn not executable by service_role', has_function_privilege('service_role', 'public.order_admin_closure_stop_tracking()', 'EXECUTE')::text, 'false');

-- 5. entry guards, even when the closure was created before any shipment
SELECT pg_temp.expect('manual registration of closed order without shipment is blocked',
  register_order_shipment(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o_none'), '87654321', 'ZX12', 'manual', now())->>'reason', 'stopped');
SELECT pg_temp.expect('live voucher classifier refuses closed order',
  order_shipments_classify_voucher(pg_temp.uid('acc'), pg_temp.uid('o_none'), false)->>'outcome', 'finalized');
SELECT pg_temp.expect('historical reconciliation refuses closed order',
  order_shipments_classify_voucher(pg_temp.uid('acc'), pg_temp.uid('o_none'), true)->>'outcome', 'finalized');
UPDATE order_shipment_settings SET shalom_auto_register_from_voucher = true WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('autorregister refuses closed order',
  order_shipments_apply_voucher(pg_temp.uid('acc'), pg_temp.uid('o_none'), pg_temp.uid('logi'), false, now())->>'outcome', 'finalized');
DO $$
BEGIN
  BEGIN
    PERFORM pg_temp.mk_shipment('o_none', 'at_origin');
    RAISE EXCEPTION 'closed direct insert succeeded';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM <> 'administratively_closed_order' THEN RAISE; END IF;
  END;
END $$;
SELECT pg_temp.expect('no shipment created by any route', (SELECT count(*)::text FROM order_shipments WHERE order_id = pg_temp.uid('o_none')), '0');
-- Turn the flag back off before unrelated synthetic duplicate-guide fixtures.
UPDATE order_shipment_settings SET shalom_auto_register_from_voucher = false WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('refresh blocked on pre-existing inconsistent active closed row',
  request_shipment_refresh(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o_guard'), 300, now())->>'reason', 'stopped');
SELECT pg_temp.expect('guide correction blocked on pre-existing inconsistent active closed row',
  correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o_guard'), '98765432', 'ZX12', 1, now())->>'reason', 'stopped');
SELECT pg_temp.expect('guarded row unchanged', pg_temp.st('o_guard'), 'active/-/true');
SELECT pg_temp.expect('open order refresh still works', request_shipment_refresh(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o_open'), 300, now())->>'ok', 'true');
SELECT pg_temp.expect('closed insert trigger cannot be called by service role', has_function_privilege('service_role', 'public.reject_shalom_insert_for_closed_order()', 'EXECUTE')::text, 'false');
SELECT pg_temp.expect('closed insert trigger cannot be called by browser', has_function_privilege('authenticated', 'public.reject_shalom_insert_for_closed_order()', 'EXECUTE')::text, 'false');
DO $$ BEGIN RAISE NOTICE 'SHALOM_LOAD_03B1_SQL=PASS (% checks)', (SELECT n FROM counted); END $$;
ROLLBACK;
