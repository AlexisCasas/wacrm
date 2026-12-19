-- FLOW-LANES-02: promotion, destination uses and privileges. All migrations applied. One transaction ending in ROLLBACK, synthetic data.
BEGIN;

CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FLOW_LANES_02 FAIL [%]: got % want %', label, got, want; END IF;
END $$;

DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; f uuid := gen_random_uuid(); c uuid := gen_random_uuid();
        old_run uuid := gen_random_uuid(); new_run uuid := gen_random_uuid(); main_run uuid := gen_random_uuid(); ended uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'lanes02@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES (f, u, acc, 'F', 'draft', 'manual');
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, u, acc, '+10000000009', 'S');
  INSERT INTO account_flow_followup_settings (account_id, mode) VALUES (acc, 'on');
  DROP INDEX idx_one_active_run_per_contact; -- only inside this rolled-back transaction

  INSERT INTO flow_runs (id, flow_id, user_id, account_id, contact_id, status, lane) VALUES
    (main_run, f, u, acc, c, 'active', 'main'), (old_run, f, u, acc, c, 'active', 'follow_up'), (new_run, f, u, acc, c, 'active', 'follow_up_pending');

  PERFORM pg_temp.expect('a run that is not pending changes nothing', flow_followup_promote(acc, c, main_run)::text, 'false');
  PERFORM pg_temp.expect('another account changes nothing', flow_followup_promote(gen_random_uuid(), c, new_run)::text, 'false');
  PERFORM pg_temp.expect('promotion', flow_followup_promote(acc, c, new_run)::text, 'true');
  PERFORM pg_temp.expect('old closed', (SELECT status || '/' || end_reason FROM flow_runs WHERE id = old_run), 'paused_by_agent/followup_replaced');
  PERFORM pg_temp.expect('new in place', (SELECT lane || '/' || status FROM flow_runs WHERE id = new_run), 'follow_up/active');
  PERFORM pg_temp.expect('main untouched', (SELECT lane || '/' || status FROM flow_runs WHERE id = main_run), 'main/active');
  PERFORM pg_temp.expect('twice is a no-op', flow_followup_promote(acc, c, new_run)::text, 'false');

  -- a new run that finished after sending still ends the old follow-up
  INSERT INTO flow_runs (id, flow_id, user_id, account_id, contact_id, status, lane) VALUES (ended, f, u, acc, c, 'completed', 'follow_up_pending');
  PERFORM pg_temp.expect('finished new run', flow_followup_promote(acc, c, ended)::text, 'true');
  PERFORM pg_temp.expect('previous follow-up closed', (SELECT status FROM flow_runs WHERE id = new_run), 'paused_by_agent');

  INSERT INTO flow_inbound_uses (account_id, contact_id, message_wamid, use) VALUES (acc, c, 'wamid.sql.1', 'destination');
  PERFORM pg_temp.expect('one use per message', (SELECT count(*)::text FROM flow_inbound_uses WHERE account_id = acc), '1');

  PERFORM pg_temp.expect('privileges',
    has_table_privilege('authenticated', 'flow_inbound_uses', 'select')::text ||
    has_table_privilege('anon', 'flow_inbound_uses', 'insert')::text ||
    has_function_privilege('authenticated', 'flow_followup_promote(uuid,uuid,uuid)', 'execute')::text ||
    has_function_privilege('service_role', 'flow_followup_promote(uuid,uuid,uuid)', 'execute')::text, 'falsefalsefalsetrue');
  PERFORM pg_temp.expect('rls', (SELECT relrowsecurity::text FROM pg_class WHERE oid = 'flow_inbound_uses'::regclass), 'true');
  RAISE NOTICE 'FLOW_LANES_02_SQL: ALL PASS';
END $$;
ROLLBACK;
