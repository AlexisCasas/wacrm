-- Behaviour test for 20270223000000_order_scheduled_messages (ORDER-SCHEDULED-MSG-01). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/order-scheduled-messages-test.sql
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
DECLARE u uuid := gen_random_uuid(); a uuid; ct uuid := gen_random_uuid(); cv uuid := gen_random_uuid(); o uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'scheduled-msg@example.invalid');
  SELECT account_id INTO a FROM profiles WHERE user_id = u;
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (ct, u, a, '51900000011', 'SM');
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (cv, u, a, ct);
  INSERT INTO order_confirmations (id, account_id, conversation_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, a, cv, ct, 'SM', '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'SM-' || o, 'held');
  INSERT INTO ids VALUES ('user', u), ('acc', a), ('contact', ct), ('conv', cv), ('order', o);
END $$;

-- A message due p_due ago (negative = in the future).
CREATE FUNCTION pg_temp.mk(p_key text, p_due interval DEFAULT '1 minute', p_audio boolean DEFAULT false) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO order_scheduled_messages (id, account_id, order_id, contact_id, conversation_id, kind, body, audio_path, send_at, next_attempt_at, request_key, created_by, updated_by)
  VALUES (v, pg_temp.uid('acc'), pg_temp.uid('order'), pg_temp.uid('contact'), pg_temp.uid('conv'),
          CASE WHEN p_audio THEN 'audio' ELSE 'text' END, CASE WHEN p_audio THEN NULL ELSE 'synthetic' END,
          CASE WHEN p_audio THEN 'account-' || pg_temp.uid('acc') || '/' || v || '.ogg' END,
          now() - p_due, now() - p_due, gen_random_uuid(), pg_temp.uid('user'), pg_temp.uid('user'));
  INSERT INTO ids VALUES (p_key, v);
END $$;
CREATE FUNCTION pg_temp.row_of(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT status || '/' || coalesce(reason, '-') FROM order_scheduled_messages WHERE id = pg_temp.uid(p_key) $$;
CREATE FUNCTION pg_temp.claim() RETURNS text LANGUAGE sql AS $$ SELECT jsonb_array_length(public.claim_order_scheduled_messages(25))::text $$;
CREATE FUNCTION pg_temp.events(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(event, ',' ORDER BY id) FROM order_scheduled_message_events WHERE message_id = pg_temp.uid(p_key) $$;

SELECT pg_temp.expect('private bucket', (SELECT public::text FROM storage.buckets WHERE id = 'scheduled-audio'), 'false');
SELECT pg_temp.expect('no client can read', has_table_privilege('authenticated', 'public.order_scheduled_messages', 'SELECT')::text, 'false');
SELECT pg_temp.expect('no client can write', has_table_privilege('authenticated', 'public.order_scheduled_messages', 'INSERT,UPDATE,DELETE')::text, 'false');
SELECT pg_temp.expect('no client can claim', has_function_privilege('authenticated', 'public.claim_order_scheduled_messages(integer)', 'EXECUTE')::text, 'false');

-- off by default: nothing is claimed
SELECT pg_temp.mk('m_off');
SELECT pg_temp.expect('off by default: nothing claimed', pg_temp.claim(), '0');
SELECT pg_temp.expect('off by default: stays', pg_temp.row_of('m_off'), 'scheduled/-');
SELECT pg_temp.mk('m_off_late', '20 minutes');
SELECT pg_temp.claim();
SELECT pg_temp.expect('off and late', pg_temp.row_of('m_off_late'), 'not_sent/feature_disabled');

INSERT INTO order_scheduled_message_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
SELECT pg_temp.mk('m_future', '-1 hour');
SELECT pg_temp.mk('m_late', '16 minutes');
SELECT pg_temp.expect('claims the due one only', pg_temp.claim(), '1');
SELECT pg_temp.expect('claimed', pg_temp.row_of('m_off'), 'sending/-');
SELECT pg_temp.expect('future untouched', pg_temp.row_of('m_future'), 'scheduled/-');
SELECT pg_temp.expect('more than 15 minutes late', pg_temp.row_of('m_late'), 'not_sent/late');
SELECT pg_temp.expect('never claimed twice', pg_temp.claim(), '0');

-- a customer reply, a payment or a confirmation never cancels
INSERT INTO messages (conversation_id, sender_type, content_type, content_text) VALUES (pg_temp.uid('conv'), 'customer', 'text', 'ya pagué');
UPDATE order_confirmations SET updated_at = now() WHERE id = pg_temp.uid('order');
SELECT pg_temp.expect('reply does not cancel', pg_temp.row_of('m_future'), 'scheduled/-');

-- a worker that died: before calling WhatsApp -> retried; after -> uncertain and never again
SELECT pg_temp.mk('m_died_before', '1 minute');
SELECT pg_temp.claim();
UPDATE order_scheduled_messages SET claimed_at = now() - interval '11 minutes' WHERE id = pg_temp.uid('m_died_before');
UPDATE order_scheduled_messages SET claimed_at = now() - interval '11 minutes', send_started_at = now() - interval '11 minutes' WHERE id = pg_temp.uid('m_off');
SELECT pg_temp.expect('interrupted before sending is taken again', pg_temp.claim(), '1');
SELECT pg_temp.expect('interrupted after: uncertain', pg_temp.row_of('m_off'), 'uncertain/send_interrupted');
SELECT pg_temp.expect('uncertain is never claimed', pg_temp.claim(), '0');
SELECT pg_temp.expect('audit trail', pg_temp.events('m_off'), 'created,sending,uncertain');

-- the author left the account
SELECT pg_temp.mk('m_orphan');
UPDATE order_scheduled_messages SET created_by = gen_random_uuid() WHERE id = pg_temp.uid('m_orphan');
SELECT pg_temp.claim();
SELECT pg_temp.expect('author no longer a member', pg_temp.row_of('m_orphan'), 'not_sent/author_not_member');

-- audio retention and deletion cascade
SELECT pg_temp.mk('a_cancel', '-1 hour', TRUE);
UPDATE order_scheduled_messages SET status = 'cancelled' WHERE id = pg_temp.uid('a_cancel');
SELECT pg_temp.expect('cancelled audio kept 7 days', (SELECT (purge_after > now() + interval '6 days')::text FROM order_scheduled_message_purges WHERE path LIKE '%' || pg_temp.uid('a_cancel') || '.ogg'), 'true');
SELECT pg_temp.mk('a_contact', '-1 hour', TRUE);
UPDATE order_scheduled_messages SET history_path = 'account-' || pg_temp.uid('acc') || '/copy.ogg' WHERE id = pg_temp.uid('a_contact');
DELETE FROM contacts WHERE id = pg_temp.uid('contact');
SELECT pg_temp.expect('contact deletion removes the messages', (SELECT count(*)::text FROM order_scheduled_messages WHERE account_id = pg_temp.uid('acc')), '0');
SELECT pg_temp.expect('contact deletion queues the audio now', (SELECT count(*)::text FROM order_scheduled_message_purges WHERE account_id = pg_temp.uid('acc') AND bucket = 'scheduled-audio' AND purge_after <= now()), '2');
SELECT pg_temp.expect('and the history copy', (SELECT count(*)::text FROM order_scheduled_message_purges WHERE account_id = pg_temp.uid('acc') AND bucket = 'chat-media'), '1');

SELECT 'ORDER_SCHEDULED_MESSAGES_SQL: ALL PASS';
ROLLBACK;
