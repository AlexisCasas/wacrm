-- Behaviour test for 20270126000000_bsuid_logistics_notice (SHALOM-P05 specific corrective). Run against a database with ALL migrations applied:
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


-- args of the check, computed BEFORE the role switch (pg_temp is not visible to service_role)
CREATE FUNCTION pg_temp.chk(p_order text, p_template text DEFAULT 'pedido_llegada_destino', p_conv text DEFAULT NULL, p_lang text DEFAULT 'es', p_token text DEFAULT NULL,
                            p_bsuid text DEFAULT NULL, p_now timestamptz DEFAULT NULL, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; v_acc uuid := pg_temp.uid(p_acc); v_contact uuid := pg_temp.uid('bc_' || p_order); v_lm uuid := pg_temp.uid('lm_' || p_order);
        v_conv uuid := pg_temp.uid(COALESCE(p_conv, 'bconv_' || p_order));
        v_tok uuid := COALESCE(p_token::uuid, (SELECT claim_token FROM order_shipment_messages WHERE id = pg_temp.uid('lm_' || p_order)), gen_random_uuid());
        v_bsuid text := COALESCE(p_bsuid, (SELECT value FROM contact_identities WHERE contact_id = pg_temp.uid('bc_' || p_order) AND kind = 'bsuid' AND superseded_at IS NULL), 'none');
        v_now timestamptz := COALESCE(p_now, now());
BEGIN
  SET LOCAL ROLE service_role;
  r := public.bsuid_logistics_send_check(v_acc, v_contact, v_lm, v_conv, p_template, p_lang, v_tok, v_bsuid, v_now);
  RESET ROLE;
  RETURN r;
END $$;

-- a BSUID-only contact + conversation, the order born ON that conversation, a shipment and a ledger row ready to send
CREATE FUNCTION pg_temp.mk_case(p_key text, p_bsuid text, p_status text DEFAULT 'sending', p_wamid text DEFAULT NULL, p_logistic text DEFAULT 'at_destination', p_state text DEFAULT 'active') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_contact uuid; v_conv uuid := gen_random_uuid(); v_lm uuid := gen_random_uuid(); v_order uuid := gen_random_uuid(); v_msg uuid := gen_random_uuid();
BEGIN
  SELECT contact_id INTO v_contact FROM public.resolve_bsuid_contact(pg_temp.uid('acc'), pg_temp.uid('sup'), p_bsuid, NULL, 'u_' || p_key, 'BS ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid('sup'), pg_temp.uid('acc'), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (v_order, pg_temp.uid('acc'), v_conv, 'BS ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'BS-' || p_key, 'held');
  INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (v_msg, v_conv, 'customer', 'text', 'synthetic');
  INSERT INTO ids VALUES (p_key, v_order);
  PERFORM pg_temp.mk_shipment(p_key, p_logistic, CASE WHEN p_state = 'stopped' THEN 'active' ELSE p_state END);
  IF p_state = 'stopped' THEN
    UPDATE order_shipments SET tracking_state = 'stopped', stop_reason = 'synthetic', stopped_by = pg_temp.uid('sup'), stopped_at = '2026-07-04T00:00:00Z', next_poll_at = NULL WHERE order_id = v_order;
  END IF;
  INSERT INTO order_shipment_messages (id, account_id, order_id, destination_episode, kind, status, conversation_id, template_name, template_language, attempt, next_attempt_at, claim_token, lease_until, wamid)
    VALUES (v_lm, pg_temp.uid('acc'), v_order, 1, 'destination_arrival_customer', p_status, v_conv, 'pedido_llegada_destino', 'es', 1, NULL,
            CASE WHEN p_status IN ('claimed', 'sending') THEN gen_random_uuid() END, CASE WHEN p_status IN ('claimed', 'sending') THEN now() + interval '10 minutes' END, p_wamid);
  INSERT INTO ids VALUES ('bc_' || p_key, v_contact), ('bconv_' || p_key, v_conv), ('lm_' || p_key, v_lm);
END $$;

-- the real operator function (binding captured from the rows), as service_role
CREATE FUNCTION pg_temp.revoke_open(p_acc text DEFAULT 'acc') RETURNS integer LANGUAGE plpgsql AS $$
DECLARE n integer; v_acc uuid := pg_temp.uid(p_acc);
BEGIN
  SET LOCAL ROLE service_role;
  n := public.bsuid_logistics_revoke_open(v_acc);
  RESET ROLE;
  RETURN n;
END $$;

CREATE FUNCTION pg_temp.authorize(p_key text, p_reviewed boolean DEFAULT TRUE, p_ttl int DEFAULT 60, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_acc uuid := pg_temp.uid(p_acc); v_lm uuid := pg_temp.uid('lm_' || p_key);
BEGIN
  SET LOCAL ROLE service_role;
  r := public.bsuid_logistics_authorize(v_acc, v_lm, 'qa', p_ttl, p_reviewed, 'synthetic');
  RESET ROLE;
  RETURN COALESCE(r->>'reason', 'ok');
END $$;

SELECT pg_temp.mk_case('a', 'PE.QALOG0000000001');
SELECT pg_temp.mk_case('b', 'PE.QALOG0000000002');
SELECT pg_temp.mk_case('c', 'PE.QALOG0000000003');
SELECT pg_temp.mk_case('e', 'PE.QALOG0000000005', 'pending');
SELECT pg_temp.mk_case('f', 'PE.QALOG0000000006', 'sending', 'wamid.X');
SELECT pg_temp.mk_case('g', 'PE.QALOG0000000007', 'sending', NULL, 'in_transit');
SELECT pg_temp.mk_case('h', 'PE.QALOG0000000008');
SELECT pg_temp.mk_case('i', 'PE.QALOG0000000009');
SELECT pg_temp.mk_case('j', 'PE.QALOG0000000010');
SELECT pg_temp.mk_case('k', 'PE.QALOG0000000011', 'sending', NULL, 'delivered', 'delivered');
SELECT pg_temp.mk_case('l', 'PE.QALOG0000000012', 'sending', NULL, 'at_destination', 'stopped');
SELECT pg_temp.mk_case('m', 'PE.QALOG0000000013');
SELECT pg_temp.mk_case('o', 'PE.QALOG0000000015');

-- privileges: service role only, for the three functions and the two tables
SELECT pg_temp.expect('anon/authenticated cannot execute the check', (has_function_privilege('anon', 'public.bsuid_logistics_send_check(uuid,uuid,uuid,uuid,text,text,uuid,text,timestamptz)', 'EXECUTE') OR has_function_privilege('authenticated', 'public.bsuid_logistics_send_check(uuid,uuid,uuid,uuid,text,text,uuid,text,timestamptz)', 'EXECUTE'))::text, 'false');
SELECT pg_temp.expect('anon/authenticated cannot authorize', (has_function_privilege('anon', 'public.bsuid_logistics_authorize(uuid,uuid,text,integer,boolean,text)', 'EXECUTE') OR has_function_privilege('authenticated', 'public.bsuid_logistics_authorize(uuid,uuid,text,integer,boolean,text)', 'EXECUTE'))::text, 'false');
SELECT pg_temp.expect('anon/authenticated cannot revoke', (has_function_privilege('anon', 'public.bsuid_logistics_revoke_open(uuid)', 'EXECUTE') OR has_function_privilege('authenticated', 'public.bsuid_logistics_revoke_open(uuid)', 'EXECUTE'))::text, 'false');
SELECT pg_temp.expect('service_role can execute all three', (has_function_privilege('service_role', 'public.bsuid_logistics_send_check(uuid,uuid,uuid,uuid,text,text,uuid,text,timestamptz)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.bsuid_logistics_authorize(uuid,uuid,text,integer,boolean,text)', 'EXECUTE') AND has_function_privilege('service_role', 'public.bsuid_logistics_revoke_open(uuid)', 'EXECUTE'))::text, 'true');
SELECT pg_temp.expect('clients cannot read or write the tables', (has_table_privilege('authenticated', 'public.bsuid_logistics_authorizations', 'SELECT') OR has_table_privilege('anon', 'public.bsuid_logistics_authorizations', 'INSERT')
  OR has_table_privilege('authenticated', 'public.bsuid_logistics_settings', 'SELECT') OR has_table_privilege('anon', 'public.bsuid_logistics_settings', 'UPDATE'))::text, 'false');
SELECT pg_temp.expect('RLS is on for both tables', (SELECT bool_and(relrowsecurity) FROM pg_class WHERE oid IN ('public.bsuid_logistics_authorizations'::regclass, 'public.bsuid_logistics_settings'::regclass))::text, 'true');
SELECT pg_temp.expect('the functions run as their owner with a pinned search_path', (SELECT bool_and(prosecdef AND proconfig IS NOT NULL) FROM pg_proc WHERE proname IN ('bsuid_logistics_send_check', 'bsuid_logistics_authorize', 'bsuid_logistics_revoke_open'))::text, 'true');

-- switch off by default (no settings row at all), then off explicitly: nothing can even be authorized
SELECT pg_temp.expect('no settings row: cannot authorize', pg_temp.authorize('a'), 'switch_off');
SELECT pg_temp.expect('no settings row: switch_off', pg_temp.chk('a'), 'switch_off');
INSERT INTO bsuid_logistics_settings (account_id) VALUES (pg_temp.uid('acc'));
SELECT pg_temp.expect('settings default enabled=false: switch_off', pg_temp.chk('a'), 'switch_off');
UPDATE bsuid_logistics_settings SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');

-- authorizing needs a person's confirmation that the conversation was reviewed (free text written by agents is not visible to the template control)
SELECT pg_temp.expect('authorize without the review confirmation', pg_temp.authorize('a', FALSE), 'review_required');
SELECT pg_temp.expect('authorize a notice that was not sent by the order sender state', pg_temp.authorize('f'), 'previous_send_evidence');
SELECT pg_temp.expect('authorize with an absurd ttl', pg_temp.authorize('a', TRUE, 100000), 'invalid_ttl');
SELECT pg_temp.expect('authorize k (a delivered order is decided at send time)', pg_temp.authorize('k'), 'ok');
SELECT pg_temp.expect('authorize a, once', pg_temp.authorize('a'), 'ok');
SELECT pg_temp.expect('authorize a, twice: already_authorized', pg_temp.authorize('a'), 'already_authorized');
SELECT pg_temp.expect('the binding was captured', (SELECT (template_name = 'pedido_llegada_destino' AND template_language = 'es' AND conversation_id = pg_temp.uid('bconv_a') AND contact_id = pg_temp.uid('bc_a')
  AND order_id = pg_temp.uid('a') AND kind = 'destination_arrival_customer' AND identity_id IS NOT NULL AND free_text_reviewed) FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_a'))::text, 'true');

-- every refusal leaves the authorization UNCONSUMED
SELECT pg_temp.expect('template not in the allow list', pg_temp.chk('a', 'resumen_pedido_confirmado'), 'template_not_allowed');
SELECT pg_temp.expect('template differs from the ledger row', pg_temp.chk('a', 'pedido_llegada_destino_saldo'), 'template_mismatch');
SELECT pg_temp.expect('language differs from the ledger row', pg_temp.chk('a', 'pedido_llegada_destino', NULL, 'en'), 'language_mismatch');
SELECT pg_temp.expect('conversation of another order', pg_temp.chk('a', 'pedido_llegada_destino', 'bconv_b'), 'conversation_mismatch');
SELECT pg_temp.expect('ledger row not sending', pg_temp.chk('e'), 'message_not_sending');
SELECT pg_temp.expect('previous send evidence (wamid)', pg_temp.chk('f'), 'previous_send_evidence');
SELECT pg_temp.expect('old worker: wrong claim token', pg_temp.chk('a', 'pedido_llegada_destino', NULL, 'es', gen_random_uuid()::text), 'claim_mismatch');
SELECT pg_temp.expect('expired lease (the sender clock moved past it)', pg_temp.chk('a', 'pedido_llegada_destino', NULL, 'es', NULL, NULL, now() + interval '11 minutes'), 'lease_expired');
SELECT pg_temp.expect('a BSUID other than the active one', pg_temp.chk('a', 'pedido_llegada_destino', NULL, 'es', NULL, 'PE.OTHER000000000'), 'identity_mismatch');
UPDATE contacts SET blocked = TRUE WHERE id = pg_temp.uid('bc_a');
SELECT pg_temp.expect('blocked contact', pg_temp.chk('a'), 'contact_blocked');
UPDATE contacts SET blocked = FALSE WHERE id = pg_temp.uid('bc_a');
SELECT pg_temp.expect('order no longer At destination (in transit)', pg_temp.chk('g'), 'not_at_destination');
SELECT pg_temp.expect('delivered order', pg_temp.chk('k'), 'not_at_destination');
SELECT pg_temp.expect('suspended tracking (stopped)', pg_temp.chk('l'), 'not_at_destination');
INSERT INTO messages (conversation_id, sender_type, content_type, content_text, template_name) VALUES (pg_temp.uid('bconv_a'), 'agent', 'template', 'x', 'pedido_llegada_destino');
SELECT pg_temp.expect('equivalent notice already given by a person', pg_temp.chk('a'), 'equivalent_notice_exists');
DELETE FROM messages WHERE conversation_id = pg_temp.uid('bconv_a') AND template_name = 'pedido_llegada_destino';
SELECT pg_temp.expect('refusals did not consume the authorization', (SELECT count(*) FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_a') AND consumed_at IS NULL)::text, '1');

-- no authorization / expired / revoked
SELECT pg_temp.expect('no authorization for the row: not_authorized', pg_temp.chk('b'), 'not_authorized');
INSERT INTO bsuid_logistics_authorizations (account_id, message_id, kind, order_id, conversation_id, contact_id, identity_id, template_name, template_language, expires_at, created_at, created_by)
  SELECT pg_temp.uid('acc'), pg_temp.uid('lm_b'), 'destination_arrival_customer', pg_temp.uid('b'), pg_temp.uid('bconv_b'), pg_temp.uid('bc_b'), i.id, 'pedido_llegada_destino', 'es', now() - interval '1 minute', now() - interval '2 minutes', 'qa'
  FROM contact_identities i WHERE i.contact_id = pg_temp.uid('bc_b') AND i.kind = 'bsuid';
SELECT pg_temp.expect('expired authorization: not_authorized', pg_temp.chk('b'), 'not_authorized');
SELECT pg_temp.expect('a new authorization replaces the expired one', pg_temp.authorize('b'), 'ok');
SELECT pg_temp.expect('revoke makes every open authorization unusable', pg_temp.revoke_open()::text, '3');
SELECT pg_temp.expect('a revoked authorization is refused', pg_temp.chk('a'), 'not_authorized');
SELECT pg_temp.expect('a revoked authorization is not "open" any more', (SELECT count(*) FROM bsuid_logistics_authorizations WHERE account_id = pg_temp.uid('acc') AND consumed_at IS NULL AND revoked_at IS NULL)::text, '0');
SELECT pg_temp.expect('re-authorize a after the revocation', pg_temp.authorize('a'), 'ok');

-- the binding: an authorization altered/forged for another template, language or conversation never matches
SELECT pg_temp.expect('authorize h', pg_temp.authorize('h'), 'ok');
UPDATE bsuid_logistics_authorizations SET template_name = 'pedido_llegada_destino_saldo' WHERE message_id = pg_temp.uid('lm_h');
SELECT pg_temp.expect('authorization bound to another template', pg_temp.chk('h'), 'authorization_binding_mismatch');
UPDATE bsuid_logistics_authorizations SET template_name = 'pedido_llegada_destino', template_language = 'en' WHERE message_id = pg_temp.uid('lm_h');
SELECT pg_temp.expect('authorization bound to another language', pg_temp.chk('h'), 'authorization_binding_mismatch');
UPDATE bsuid_logistics_authorizations SET template_language = 'es', conversation_id = pg_temp.uid('bconv_b') WHERE message_id = pg_temp.uid('lm_h');
SELECT pg_temp.expect('authorization bound to another conversation', pg_temp.chk('h'), 'authorization_binding_mismatch');
UPDATE bsuid_logistics_authorizations SET conversation_id = pg_temp.uid('bconv_h'), contact_id = pg_temp.uid('bc_b') WHERE message_id = pg_temp.uid('lm_h');
SELECT pg_temp.expect('authorization bound to another contact', pg_temp.chk('h'), 'authorization_binding_mismatch');
UPDATE bsuid_logistics_authorizations SET contact_id = pg_temp.uid('bc_h'), kind = 'destination_15d_customer' WHERE message_id = pg_temp.uid('lm_h');
SELECT pg_temp.expect('authorization for another message kind', pg_temp.chk('h'), 'authorization_binding_mismatch');
UPDATE bsuid_logistics_authorizations SET kind = 'destination_arrival_customer', order_id = pg_temp.uid('b') WHERE message_id = pg_temp.uid('lm_h');
SELECT pg_temp.expect('authorization bound to another order', pg_temp.chk('h'), 'authorization_binding_mismatch');
UPDATE bsuid_logistics_authorizations SET order_id = pg_temp.uid('h') WHERE message_id = pg_temp.uid('lm_h');

-- identity substituted AFTER the authorization (Meta replaced the id): the old binding is dead
SELECT pg_temp.expect('authorize i', pg_temp.authorize('i'), 'ok');
UPDATE contact_identities SET superseded_at = now() WHERE contact_id = pg_temp.uid('bc_i') AND kind = 'bsuid';
SELECT pg_temp.expect('no active BSUID', pg_temp.chk('i'), 'no_active_bsuid');
INSERT INTO contact_identities (account_id, contact_id, kind, value) VALUES (pg_temp.uid('acc'), pg_temp.uid('bc_i'), 'bsuid', 'PE.QALOGSUBSTITUTE01');
SELECT pg_temp.expect('a substituted identity does not inherit the authorization', pg_temp.chk('i'), 'identity_changed');

-- anything written in the conversation after the authorization invalidates it (agent free text included)
SELECT pg_temp.expect('authorize j', pg_temp.authorize('j'), 'ok');
INSERT INTO messages (conversation_id, sender_type, content_type, content_text, created_at) VALUES (pg_temp.uid('bconv_j'), 'agent', 'text', 'ya te avisé que llegó', now() + interval '1 second');
SELECT pg_temp.expect('free text by an agent after the authorization', pg_temp.chk('j'), 'conversation_changed');

-- cancelled order
SELECT pg_temp.expect('authorize m', pg_temp.authorize('m'), 'ok');
INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES (pg_temp.uid('acc'), pg_temp.uid('m'), 'synthetic', pg_temp.uid('sup'), 'QA');
SELECT pg_temp.expect('cancelled order', pg_temp.chk('m'), 'order_cancelled');

-- account isolation
INSERT INTO bsuid_logistics_settings (account_id, enabled) VALUES (pg_temp.uid('accb'), TRUE);
SELECT pg_temp.expect('another account cannot check our notice', pg_temp.chk('o', 'pedido_llegada_destino', NULL, 'es', NULL, NULL, NULL, 'accb'), 'message_not_found');
SELECT pg_temp.expect('another account cannot authorize our notice', pg_temp.authorize('o', TRUE, 60, 'accb'), 'message_not_found');
UPDATE bsuid_logistics_settings SET enabled = FALSE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('their switch does not open ours', pg_temp.chk('o'), 'switch_off');
UPDATE bsuid_logistics_settings SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');

-- the happy path: allowed once, audited, consumed with the claim of the worker; a second call is refused
SELECT pg_temp.expect('authorized, everything consistent: ok', pg_temp.chk('a'), 'ok');
SELECT pg_temp.expect('the authorization is consumed with the claim token and attempt', (SELECT (consumed_claim_token = (SELECT claim_token FROM order_shipment_messages WHERE id = pg_temp.uid('lm_a')) AND consumed_attempt = 1)
  FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_a') AND consumed_at IS NOT NULL)::text, 'true');
SELECT pg_temp.expect('the allowed send is audited', (SELECT count(*) FROM contact_identity_audit WHERE contact_id = pg_temp.uid('bc_a') AND event = 'logistics_notice_allowed' AND origin = 'logistics_notice')::text, '1');
SELECT pg_temp.expect('single use: the same notice cannot be sent twice', pg_temp.chk('a'), 'not_authorized');
SELECT pg_temp.expect('authorizing one notice does not authorize another', pg_temp.chk('c'), 'not_authorized');

-- hourly cap (the concurrent version of this check runs against the real stack: bsuid-logistics.qa.test.ts)
UPDATE bsuid_logistics_settings SET max_per_hour = 1 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('authorize c', pg_temp.authorize('c'), 'ok');
SELECT pg_temp.expect('hourly cap reached: rate_limited', pg_temp.chk('c'), 'rate_limited');
UPDATE bsuid_logistics_settings SET max_per_hour = 10 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('under the cap again: ok', pg_temp.chk('c'), 'ok');

-- AUTOMATIC MODE (20270127000000): off by default, strict rule when on, every other control unchanged
SELECT pg_temp.expect('auto_authorize is off by default', (SELECT auto_authorize::text FROM bsuid_logistics_settings WHERE account_id = pg_temp.uid('acc')), 'false');
SELECT pg_temp.mk_case('au0', 'PE.QALOGAUTO00000001');
SELECT pg_temp.expect('auto off: no authorization means not_authorized', pg_temp.chk('au0'), 'not_authorized');
UPDATE bsuid_logistics_settings SET auto_authorize = TRUE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('auto on: only the customer wrote, so it authorizes itself', pg_temp.chk('au0'), 'ok');
SELECT pg_temp.expect('auto: the authorization is marked automatic and consumed with the claim', (SELECT (created_by = 'auto' AND consumed_at IS NOT NULL AND consumed_claim_token IS NOT NULL AND free_text_reviewed = FALSE)::text
  FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_au0')), 'true');
SELECT pg_temp.expect('auto: the audit says mode auto', (SELECT detail->>'mode' FROM contact_identity_audit WHERE contact_id = pg_temp.uid('bc_au0') AND event = 'logistics_notice_allowed'), 'auto');
SELECT pg_temp.expect('auto: single use per attempt (a second worker with the same claim gets nothing)', pg_temp.chk('au0'), 'not_authorized');
SELECT pg_temp.expect('auto: exactly one authorization exists for the notice', (SELECT count(*) FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_au0'))::text, '1');

SELECT pg_temp.mk_case('au1', 'PE.QALOGAUTO00000002');
INSERT INTO messages (conversation_id, sender_type, content_type, content_text) VALUES (pg_temp.uid('bconv_au1'), 'agent', 'text', 'ya llegó, recógelo');
SELECT pg_temp.expect('auto: an agent text since the arrival makes it ineligible', pg_temp.chk('au1'), 'auto_not_eligible');
SELECT pg_temp.expect('auto: nothing was created for the ineligible notice', (SELECT count(*) FROM bsuid_logistics_authorizations WHERE message_id = pg_temp.uid('lm_au1'))::text, '0');

SELECT pg_temp.mk_case('au2', 'PE.QALOGAUTO00000003');
INSERT INTO messages (conversation_id, sender_type, content_type, content_text, template_name) VALUES (pg_temp.uid('bconv_au2'), 'agent', 'template', 'x', 'pedido_llegada_destino');
SELECT pg_temp.expect('auto: an equivalent template already given is refused before anything', pg_temp.chk('au2'), 'equivalent_notice_exists');

SELECT pg_temp.mk_case('au3', 'PE.QALOGAUTO00000004', 'sending', NULL, 'in_transit');
SELECT pg_temp.expect('auto: not at destination is still refused', pg_temp.chk('au3'), 'not_at_destination');
SELECT pg_temp.mk_case('au4', 'PE.QALOGAUTO00000005', 'sending', NULL, 'at_destination', 'stopped');
SELECT pg_temp.expect('auto: a suspended tracking is still refused', pg_temp.chk('au4'), 'not_at_destination');

UPDATE bsuid_logistics_settings SET max_per_hour = 1 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.mk_case('au5', 'PE.QALOGAUTO00000006');
SELECT pg_temp.expect('auto: the hourly cap still applies', pg_temp.chk('au5'), 'rate_limited');
UPDATE bsuid_logistics_settings SET max_per_hour = 10 WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('auto: under the cap it goes through', pg_temp.chk('au5'), 'ok');

SELECT pg_temp.mk_case('au6', 'PE.QALOGAUTO00000007', 'sending', 'wamid.synthetic');
SELECT pg_temp.expect('auto: previous send evidence is still refused', pg_temp.chk('au6'), 'previous_send_evidence');
UPDATE bsuid_logistics_settings SET auto_authorize = FALSE WHERE account_id = pg_temp.uid('acc');

-- closure (append-only table: last)
SELECT pg_temp.mk_case('d', 'PE.QALOG0000000004');
SELECT pg_temp.expect('authorize d', pg_temp.authorize('d'), 'ok');
INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result) VALUES (pg_temp.uid('d'), pg_temp.uid('acc'), pg_temp.uid('sup'), 'QA', 'returned');
-- with SHALOM-LOAD-01 the closure also stops the guide, so the destination check answers first; either way the notice is refused
SELECT pg_temp.expect('administratively closed order', pg_temp.chk('d'),
  CASE WHEN to_regprocedure('public.order_admin_closure_stop_tracking()') IS NOT NULL THEN 'not_at_destination' ELSE 'order_closed' END);

SELECT 'ALL ' || n || ' CHECKS PASSED' FROM counted;
ROLLBACK;
