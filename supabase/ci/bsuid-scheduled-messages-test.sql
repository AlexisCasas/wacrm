-- Behaviour test for 20270226000000_bsuid_scheduled_messages. Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/bsuid-scheduled-messages-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only. Nothing is sent: the SQL only decides what the application may send.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  RAISE NOTICE 'PASS %', p_name;
END $$;

DO $$
DECLARE u uuid := gen_random_uuid(); u2 uuid := gen_random_uuid(); a uuid; other uuid; ct uuid; ct2 uuid; cv uuid := gen_random_uuid(); cv2 uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'bsuid-sched@example.invalid'), (u2, 'bsuid-sched-other@example.invalid');
  SELECT account_id INTO a FROM profiles WHERE user_id = u;
  SELECT account_id INTO other FROM profiles WHERE user_id = u2;
  SELECT contact_id INTO ct FROM resolve_bsuid_contact(a, u, 'PE.sched1', NULL, NULL, 'Hidden one');
  SELECT contact_id INTO ct2 FROM resolve_bsuid_contact(a, u, 'PE.sched2', NULL, NULL, 'Hidden two');
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (cv, u, a, ct), (cv2, u, a, ct2);
  INSERT INTO messages (conversation_id, sender_type, content_type, content_text) VALUES (cv, 'customer', 'text', 'hola'), (cv2, 'customer', 'text', 'hola');
  INSERT INTO whatsapp_config (user_id, account_id, phone_number_id, waba_id, access_token) VALUES (u, a, '990001', '880001', 'synthetic');
  INSERT INTO bsuid_pilot_scopes (account_id, phone_number_id, waba_id, enabled) VALUES (a, '990001', '880001', true);
  INSERT INTO order_scheduled_message_settings (account_id, enabled) VALUES (a, true);
  INSERT INTO ids VALUES ('user', u), ('other_user', u2), ('acc', a), ('other', other), ('contact', ct), ('contact2', ct2), ('conv', cv), ('conv2', cv2);
END $$;

-- A scheduled row, due now, for the first (or second) hidden contact.
CREATE FUNCTION pg_temp.mk(p_key text, p_second boolean DEFAULT false) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid(); s text := CASE WHEN p_second THEN '2' ELSE '' END;
BEGIN
  INSERT INTO order_scheduled_messages (id, account_id, contact_id, conversation_id, kind, body, send_at, next_attempt_at, request_key, created_by, updated_by)
  VALUES (v, pg_temp.uid('acc'), pg_temp.uid('contact' || s), pg_temp.uid('conv' || s), 'text', 'synthetic', now(), now(), gen_random_uuid(), pg_temp.uid('user'), pg_temp.uid('user'));
  INSERT INTO ids VALUES (p_key, v);
END $$;
CREATE FUNCTION pg_temp.grant_of(p_key text, p_version integer DEFAULT 1, p_user text DEFAULT 'user', p_account text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT public.bsuid_scheduled_authorize(pg_temp.uid(p_account), pg_temp.uid(p_key), pg_temp.uid(p_user), p_version) $$;
-- What the worker does before asking: claim the row and mark the send as started.
CREATE FUNCTION pg_temp.claim(p_key text) RETURNS void LANGUAGE sql AS $$
  UPDATE order_scheduled_messages SET status = 'sending', claim_token = gen_random_uuid(), claimed_at = now(), send_started_at = now() WHERE id = pg_temp.uid(p_key) $$;
CREATE FUNCTION pg_temp.spend(p_key text, p_bsuid text DEFAULT 'PE.sched1', p_token uuid DEFAULT NULL, p_body text DEFAULT 'synthetic') RETURNS text LANGUAGE sql AS $$
  SELECT public.bsuid_scheduled_send_check(m.account_id, m.contact_id, m.id, m.conversation_id, coalesce(p_token, m.claim_token), p_bsuid, m.kind, p_body)
    FROM order_scheduled_messages m WHERE m.id = pg_temp.uid(p_key) $$;

SELECT pg_temp.expect('clients cannot read the table', has_table_privilege('authenticated', 'public.bsuid_scheduled_authorizations', 'SELECT,INSERT,UPDATE,DELETE')::text, 'false');
SELECT pg_temp.expect('clients cannot grant', has_function_privilege('authenticated', 'public.bsuid_scheduled_authorize(uuid,uuid,uuid,integer)', 'EXECUTE')::text, 'false');
SELECT pg_temp.expect('clients cannot spend', has_function_privilege('authenticated', 'public.bsuid_scheduled_send_check(uuid,uuid,uuid,uuid,uuid,text,text,text)', 'EXECUTE')::text, 'false');
SELECT pg_temp.expect('anon cannot ask', has_function_privilege('anon', 'public.bsuid_scheduled_eligible(uuid,uuid)', 'EXECUTE')::text, 'false');

SELECT pg_temp.mk('m1');
SELECT pg_temp.expect('off by default', pg_temp.grant_of('m1'), 'switch_off');
UPDATE bsuid_pilot_scopes SET agents_scheduled_messages_enabled = true WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('eligible', public.bsuid_scheduled_eligible(pg_temp.uid('acc'), pg_temp.uid('contact')), 'ok');
SELECT pg_temp.expect('contact of another account', public.bsuid_scheduled_eligible(pg_temp.uid('other'), pg_temp.uid('contact')), 'contact_not_found');
SELECT pg_temp.expect('grant from another account', pg_temp.grant_of('m1', 1, 'user', 'other'), 'message_not_found');
SELECT pg_temp.expect('grant by a stranger', pg_temp.grant_of('m1', 1, 'other_user'), 'message_changed');
SELECT pg_temp.expect('grant for a stale version', pg_temp.grant_of('m1', 2), 'message_changed');
SELECT pg_temp.claim('m1');
SELECT pg_temp.expect('not spendable without a grant', pg_temp.spend('m1'), 'not_authorized');
UPDATE order_scheduled_messages SET status = 'scheduled', claim_token = NULL, send_started_at = NULL WHERE id = pg_temp.uid('m1');
SELECT pg_temp.expect('granted', pg_temp.grant_of('m1'), 'ok');
SELECT pg_temp.expect('granting again', pg_temp.grant_of('m1'), 'ok');
SELECT pg_temp.expect('keeps one open', (SELECT count(*)::text FROM bsuid_scheduled_authorizations WHERE account_id = pg_temp.uid('acc') AND consumed_at IS NULL AND revoked_at IS NULL), '1');
SELECT pg_temp.expect('not before the claim', pg_temp.spend('m1', 'PE.sched1', gen_random_uuid()), 'message_not_sending');
SELECT pg_temp.claim('m1');
SELECT pg_temp.expect('another claim token', pg_temp.spend('m1', 'PE.sched1', gen_random_uuid()), 'claim_mismatch');
SELECT pg_temp.expect('another BSUID', pg_temp.spend('m1', 'PE.sched2'), 'identity_mismatch');
SELECT pg_temp.expect('another content', pg_temp.spend('m1', 'PE.sched1', NULL, 'other'), 'content_mismatch');
UPDATE order_scheduled_message_settings SET enabled = false;
SELECT pg_temp.expect('feature off', pg_temp.spend('m1'), 'feature_disabled');
UPDATE order_scheduled_message_settings SET enabled = true;
UPDATE bsuid_pilot_scopes SET agents_scheduled_messages_enabled = false;
SELECT pg_temp.expect('switched off after scheduling', pg_temp.spend('m1'), 'switch_off');
UPDATE bsuid_pilot_scopes SET agents_scheduled_messages_enabled = true, enabled = false;
SELECT pg_temp.expect('pilot off', pg_temp.spend('m1'), 'switch_off');
UPDATE bsuid_pilot_scopes SET enabled = true;
UPDATE contacts SET blocked = true WHERE id = pg_temp.uid('contact');
SELECT pg_temp.expect('blocked contact', pg_temp.spend('m1'), 'contact_blocked');
UPDATE contacts SET blocked = false WHERE id = pg_temp.uid('contact');
UPDATE messages SET created_at = now() - interval '23 hours 56 minutes' WHERE conversation_id = pg_temp.uid('conv');
SELECT pg_temp.expect('window closed', pg_temp.spend('m1'), 'window_closed');
UPDATE messages SET created_at = now() WHERE conversation_id = pg_temp.uid('conv');
SELECT pg_temp.expect('spent once', pg_temp.spend('m1'), 'ok');
SELECT pg_temp.expect('never twice', pg_temp.spend('m1'), 'not_authorized');
UPDATE order_scheduled_messages SET status = 'scheduled' WHERE id = pg_temp.uid('m1');
SELECT pg_temp.expect('a spent version is not granted again', pg_temp.grant_of('m1'), 'already_consumed');
SELECT pg_temp.expect('audited without the identifier',
  (SELECT count(*)::text FROM contact_identity_audit WHERE account_id = pg_temp.uid('acc') AND event = 'scheduled_message_allowed' AND detail::text NOT LIKE '%sched1%'), '1');

-- expired, edited (other version), replaced identity
SELECT pg_temp.mk('m_exp');
SELECT pg_temp.grant_of('m_exp');
UPDATE bsuid_scheduled_authorizations SET expires_at = now() - interval '1 second' WHERE message_id = pg_temp.uid('m_exp');
SELECT pg_temp.claim('m_exp');
SELECT pg_temp.expect('expired', pg_temp.spend('m_exp'), 'authorization_expired');
SELECT pg_temp.mk('m_edit');
SELECT pg_temp.grant_of('m_edit');
UPDATE order_scheduled_messages SET version = 2 WHERE id = pg_temp.uid('m_edit');
SELECT pg_temp.claim('m_edit');
SELECT pg_temp.expect('grant of an older version', pg_temp.spend('m_edit'), 'authorization_binding_mismatch');
SELECT pg_temp.mk('m_id');
SELECT pg_temp.grant_of('m_id');
SELECT pg_temp.claim('m_id');
SELECT link_contact_bsuid(pg_temp.uid('acc'), pg_temp.uid('contact'), 'PE.sched1new', NULL, NULL, 'PE.sched1');
SELECT pg_temp.expect('replaced BSUID', pg_temp.spend('m_id', 'PE.sched1new'), 'identity_changed');

-- per-contact hourly cap
UPDATE bsuid_pilot_scopes SET max_scheduled_per_contact_hour = 1;
SELECT pg_temp.mk('m_c1', true);
SELECT pg_temp.mk('m_c2', true);
SELECT pg_temp.grant_of('m_c1');
SELECT pg_temp.grant_of('m_c2');
SELECT pg_temp.claim('m_c1');
SELECT pg_temp.claim('m_c2');
SELECT pg_temp.expect('first within the cap', pg_temp.spend('m_c1', 'PE.sched2'), 'ok');
SELECT pg_temp.expect('second over the cap', pg_temp.spend('m_c2', 'PE.sched2'), 'rate_limited');

-- deleting the message removes its grants
DELETE FROM order_scheduled_messages WHERE id = pg_temp.uid('m_c2');
SELECT pg_temp.expect('cascade', (SELECT count(*)::text FROM bsuid_scheduled_authorizations WHERE message_id = pg_temp.uid('m_c2')), '0');

SELECT 'BSUID_SCHEDULED_MESSAGES_SQL: ALL PASS';
ROLLBACK;
