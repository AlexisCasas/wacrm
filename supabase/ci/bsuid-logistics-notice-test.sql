-- Behaviour test for 20270122000000_bsuid_logistics_notice (SHALOM-P05 specific corrective). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/bsuid-logistics-notice-test.sql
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


CREATE FUNCTION pg_temp.chk(p_order text, p_msg text DEFAULT NULL, p_template text DEFAULT 'pedido_llegada_destino', p_conv text DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; v_acc uuid := pg_temp.uid('acc'); v_contact uuid := pg_temp.uid('bc_' || p_order); v_lm uuid := pg_temp.uid('lm_' || p_order);
        v_conv uuid := pg_temp.uid(COALESCE(p_conv, 'bconv_' || p_order));
BEGIN
  SET LOCAL ROLE service_role;
  r := public.bsuid_logistics_send_check(v_acc, v_contact, v_lm, v_conv, p_template);
  RESET ROLE;
  RETURN r;
END $$;

-- a BSUID-only contact + conversation, the order moved onto that conversation, a shipment At destination and a ledger row ready to send
CREATE FUNCTION pg_temp.mk_case(p_key text, p_bsuid text, p_status text DEFAULT 'sending', p_wamid text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_contact uuid; v_conv uuid := gen_random_uuid(); v_lm uuid := gen_random_uuid(); v_order uuid := gen_random_uuid(); v_msg uuid := gen_random_uuid();
BEGIN
  SELECT contact_id INTO v_contact FROM public.resolve_bsuid_contact(pg_temp.uid('acc'), pg_temp.uid('sup'), p_bsuid, NULL, 'u_' || p_key, 'BS ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid('sup'), pg_temp.uid('acc'), v_contact);
  -- the order is born ON the BSUID conversation (a confirmed order is immutable)
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (v_order, pg_temp.uid('acc'), v_conv, 'BS ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'BS-' || p_key, 'held');
  INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (v_msg, v_conv, 'customer', 'text', 'synthetic');
  INSERT INTO ids VALUES (p_key, v_order);
  PERFORM pg_temp.mk_shipment(p_key, 'at_destination');
  INSERT INTO order_shipment_messages (id, account_id, order_id, destination_episode, kind, status, conversation_id, template_name, template_language, attempt, next_attempt_at, claim_token, lease_until, wamid)
    VALUES (v_lm, pg_temp.uid('acc'), v_order, 1, 'destination_arrival_customer', p_status, v_conv, 'pedido_llegada_destino', 'es', 1, NULL,
            CASE WHEN p_status IN ('claimed', 'sending') THEN gen_random_uuid() END, CASE WHEN p_status IN ('claimed', 'sending') THEN now() + interval '10 minutes' END, p_wamid);
  INSERT INTO ids VALUES ('bc_' || p_key, v_contact), ('bconv_' || p_key, v_conv), ('lm_' || p_key, v_lm);
END $$;

CREATE FUNCTION pg_temp.authorize(p_key text, p_ttl interval DEFAULT interval '1 hour') RETURNS void LANGUAGE sql AS $$
  INSERT INTO bsuid_logistics_authorizations (account_id, message_id, expires_at, created_by) VALUES (pg_temp.uid('acc'), pg_temp.uid('lm_' || p_key), now() + p_ttl, 'qa')
$$;

SELECT pg_temp.mk_case('a', 'PE.QALOG0000000001');
SELECT pg_temp.mk_case('b', 'PE.QALOG0000000002');
SELECT pg_temp.mk_case('c', 'PE.QALOG0000000003');
SELECT pg_temp.mk_case('e', 'PE.QALOG0000000005', 'pending');
SELECT pg_temp.mk_case('f', 'PE.QALOG0000000006', 'sending', 'wamid.X');

-- privileges: service role only
SELECT pg_temp.expect('anon cannot execute', has_function_privilege('anon', 'public.bsuid_logistics_send_check(uuid,uuid,uuid,uuid,text)', 'EXECUTE')::text, 'false');
SELECT pg_temp.expect('authenticated cannot execute', has_function_privilege('authenticated', 'public.bsuid_logistics_send_check(uuid,uuid,uuid,uuid,text)', 'EXECUTE')::text, 'false');
SELECT pg_temp.expect('service_role can execute', has_function_privilege('service_role', 'public.bsuid_logistics_send_check(uuid,uuid,uuid,uuid,text)', 'EXECUTE')::text, 'true');
SELECT pg_temp.expect('authenticated cannot read the authorizations', has_table_privilege('authenticated', 'public.bsuid_logistics_authorizations', 'SELECT')::text, 'false');

-- switch off by default (no settings row at all), then off explicitly
SELECT pg_temp.authorize('a');
SELECT pg_temp.expect('no settings row: switch_off', pg_temp.chk('a'), 'switch_off');
INSERT INTO bsuid_logistics_settings (account_id) VALUES (pg_temp.uid('acc'));
SELECT pg_temp.expect('settings default enabled=false: switch_off', pg_temp.chk('a'), 'switch_off');
UPDATE bsuid_logistics_settings SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');

-- every refusal leaves the authorization UNCONSUMED
SELECT pg_temp.expect('template not in the allow list', pg_temp.chk('a', NULL, 'resumen_pedido_confirmado'), 'template_not_allowed');
SELECT pg_temp.expect('template differs from the ledger row', pg_temp.chk('a', NULL, 'pedido_llegada_destino_saldo'), 'template_mismatch');
SELECT pg_temp.expect('conversation of another order', pg_temp.chk('a', NULL, 'pedido_llegada_destino', 'bconv_b'), 'conversation_mismatch');
SELECT pg_temp.expect('ledger row not sending', pg_temp.chk('e'), 'message_not_sending');
SELECT pg_temp.expect('previous send evidence (wamid)', pg_temp.chk('f'), 'previous_send_evidence');
UPDATE contacts SET blocked = TRUE WHERE id = pg_temp.uid('bc_a');
SELECT pg_temp.expect('blocked contact', pg_temp.chk('a'), 'contact_blocked');
UPDATE contacts SET blocked = FALSE WHERE id = pg_temp.uid('bc_a');
UPDATE contact_identities SET superseded_at = now() WHERE contact_id = pg_temp.uid('bc_a') AND kind = 'bsuid';
SELECT pg_temp.expect('no active BSUID', pg_temp.chk('a'), 'no_active_bsuid');
UPDATE contact_identities SET superseded_at = NULL WHERE contact_id = pg_temp.uid('bc_a') AND kind = 'bsuid';
UPDATE order_shipments SET logistic_status = 'delivered' WHERE order_id = pg_temp.uid('a');
SELECT pg_temp.expect('delivered order', pg_temp.chk('a'), 'not_at_destination');
UPDATE order_shipments SET logistic_status = 'at_destination' WHERE order_id = pg_temp.uid('a');
INSERT INTO messages (conversation_id, sender_type, content_type, content_text, template_name) VALUES (pg_temp.uid('bconv_a'), 'agent', 'template', 'x', 'pedido_llegada_destino');
SELECT pg_temp.expect('equivalent notice already given by a person', pg_temp.chk('a'), 'equivalent_notice_exists');
DELETE FROM messages WHERE conversation_id = pg_temp.uid('bconv_a') AND template_name = 'pedido_llegada_destino';
SELECT pg_temp.expect('refusals did not consume the authorization', (SELECT count(*) FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_a') AND consumed_at IS NULL)::text, '1');

-- no authorization / expired authorization
SELECT pg_temp.expect('no authorization for the row: not_authorized', pg_temp.chk('b'), 'not_authorized');
INSERT INTO bsuid_logistics_authorizations (account_id, message_id, expires_at, created_at, created_by) VALUES (pg_temp.uid('acc'), pg_temp.uid('lm_b'), now() - interval '1 minute', now() - interval '2 minutes', 'qa');
SELECT pg_temp.expect('expired authorization: not_authorized', pg_temp.chk('b'), 'not_authorized');

-- the happy path: allowed once, audited, consumed; a second call is refused
SELECT pg_temp.expect('authorized, everything consistent: ok', pg_temp.chk('a'), 'ok');
SELECT pg_temp.expect('the authorization is consumed', (SELECT count(*) FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_a') AND consumed_at IS NOT NULL)::text, '1');
SELECT pg_temp.expect('the allowed send is audited', (SELECT count(*) FROM contact_identity_audit WHERE contact_id = pg_temp.uid('bc_a') AND event = 'logistics_notice_allowed' AND origin = 'logistics_notice')::text, '1');
SELECT pg_temp.expect('single use: the same notice cannot be sent twice', pg_temp.chk('a'), 'not_authorized');
SELECT pg_temp.expect('authorizing one notice does not authorize another', pg_temp.chk('c'), 'not_authorized');

-- hourly cap
UPDATE bsuid_logistics_settings SET max_per_hour = 1 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.authorize('c');
SELECT pg_temp.expect('hourly cap reached: rate_limited', pg_temp.chk('c'), 'rate_limited');
UPDATE bsuid_logistics_settings SET max_per_hour = 10 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('under the cap again: ok', pg_temp.chk('c'), 'ok');

-- closure (append-only table: last)
SELECT pg_temp.mk_case('d', 'PE.QALOG0000000004');
SELECT pg_temp.authorize('d');
INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result) VALUES (pg_temp.uid('d'), pg_temp.uid('acc'), pg_temp.uid('sup'), 'QA', 'returned');
SELECT pg_temp.expect('administratively closed order', pg_temp.chk('d'), 'order_closed');

SELECT 'ALL ' || n || ' CHECKS PASSED' FROM counted;
ROLLBACK;
