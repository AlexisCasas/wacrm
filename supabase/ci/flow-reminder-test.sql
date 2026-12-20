-- FLOW-REMINDER-01 on the real schema: what a seller's message, a confirmed order and a block stop. One transaction, rolled back.
BEGIN;
CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FLOW_REMINDER FAIL [%]: got % want %', label, got, want; END IF;
END $$;

DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; pay uuid := gen_random_uuid(); other uuid := gen_random_uuid(); c uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'reminder@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES (pay, u, acc, 'P', 'draft', 'manual'), (other, u, acc, 'O', 'draft', 'manual');
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, u, acc, '+10000000005', 'S');
  INSERT INTO account_flow_followup_settings (account_id, mode) VALUES (acc, 'on');
  INSERT INTO flow_followup_roles (account_id, flow_id, role) VALUES (acc, pay, 'payment_reminder');
  DROP INDEX idx_one_active_run_per_contact; -- only inside this rolled-back transaction
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES
    (other, u, acc, c, 'active', 'main'), (other, u, acc, c, 'active', 'follow_up'), (pay, u, acc, c, 'active', 'reminder');

  PERFORM pg_temp.expect('seller, lanes on: only the unmarked main', flow_pause_for_seller(acc, c)::text, '1');
  PERFORM pg_temp.expect('the others keep going', (SELECT string_agg(lane, ',' ORDER BY lane) FROM flow_runs WHERE contact_id = c AND status = 'active'), 'follow_up,reminder');
  -- a marked run still in the main lane (started before the lanes were on)
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (pay, u, acc, c, 'active', 'main');
  PERFORM pg_temp.expect('is protected too', flow_pause_for_seller(acc, c)::text, '0');

  INSERT INTO flow_inbound_uses (account_id, contact_id, message_wamid, use) VALUES (acc, c, 'wamid.rem.1', 'other_flow');
  PERFORM stop_contact_automations_for_order(acc, c, u);
  PERFORM pg_temp.expect('a confirmed order stops all of them', (SELECT count(*)::text FROM flow_runs WHERE contact_id = c AND status = 'active'), '0');

  -- without lanes every active run stops, as always, marked or not
  UPDATE account_flow_followup_settings SET mode = 'off' WHERE account_id = acc;
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status) VALUES (pay, u, acc, c, 'active');
  PERFORM pg_temp.expect('seller, lanes off', flow_pause_for_seller(acc, c)::text, '1');

  PERFORM pg_temp.expect('privileges',
    has_function_privilege('authenticated', 'flow_pause_for_seller(uuid,uuid)', 'execute')::text ||
    has_function_privilege('anon', 'flow_pause_for_seller(uuid,uuid)', 'execute')::text ||
    has_function_privilege('service_role', 'flow_pause_for_seller(uuid,uuid)', 'execute')::text, 'falsefalsetrue');
  RAISE NOTICE 'FLOW_REMINDER_SQL: ALL PASS';
END $$;
ROLLBACK;
