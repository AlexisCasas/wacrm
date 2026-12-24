-- Behaviour test for 20270224000000_chat_scheduled_messages. One transaction that ends in ROLLBACK, synthetic data only.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE u uuid := gen_random_uuid(); a uuid; ct uuid := gen_random_uuid(); cv uuid := gen_random_uuid(); m uuid := gen_random_uuid(); n text;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'chat-scheduled@example.invalid');
  SELECT account_id INTO a FROM profiles WHERE user_id = u;
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (ct, u, a, '51900000012', 'CS');
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (cv, u, a, ct);
  INSERT INTO order_scheduled_message_settings (account_id, enabled) VALUES (a, TRUE);
  INSERT INTO order_scheduled_messages (id, account_id, order_id, contact_id, conversation_id, kind, body, send_at, next_attempt_at, request_key, created_by, updated_by)
  VALUES (m, a, NULL, ct, cv, 'text', 'synthetic', now() - interval '1 minute', now() - interval '1 minute', gen_random_uuid(), u, u);
  SELECT jsonb_array_length(public.claim_order_scheduled_messages(25))::text INTO n;
  IF n <> '1' THEN RAISE EXCEPTION 'FAIL claim without order: got %', n; END IF;
  IF (SELECT status FROM order_scheduled_messages WHERE id = m) <> 'sending' THEN RAISE EXCEPTION 'FAIL not claimed'; END IF;
  DELETE FROM conversations WHERE id = cv;
  IF EXISTS (SELECT 1 FROM order_scheduled_messages WHERE id = m) THEN RAISE EXCEPTION 'FAIL chat deletion'; END IF;
END $$;
SELECT 'CHAT_SCHEDULED_MESSAGES_SQL: ALL PASS';
ROLLBACK;
