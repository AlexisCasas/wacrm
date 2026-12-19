-- FLOW-LANES-01 invariants. Run against a database with ALL migrations applied. One transaction ending in ROLLBACK, synthetic data only.
BEGIN;

CREATE FUNCTION pg_temp.attempt(stmt text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE stmt;
  RETURN 'ok';
EXCEPTION
  WHEN unique_violation THEN RETURN 'unique';
  WHEN check_violation THEN RETURN SQLERRM;
END $$;
CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FLOW_LANES_01 FAIL [%]: got % want %', label, got, want; END IF;
END $$;

DO $$
DECLARE ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid(); acc_a uuid; acc_b uuid; fa uuid := gen_random_uuid(); fb uuid := gen_random_uuid();
        ca uuid := gen_random_uuid(); cb uuid := gen_random_uuid(); ins_a text; ins_b text;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (ua, 'lanes-a@example.invalid'), (ub, 'lanes-b@example.invalid');
  SELECT account_id INTO acc_a FROM profiles WHERE user_id = ua;
  SELECT account_id INTO acc_b FROM profiles WHERE user_id = ub;
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES (fa, ua, acc_a, 'A', 'draft', 'manual'), (fb, ub, acc_b, 'B', 'draft', 'manual');
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (ca, ua, acc_a, '+10000000001', 'A'), (cb, ub, acc_b, '+10000000002', 'B');
  ins_a := format('INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (%L, %L, %L, %L, ''active'', %%L)', fa, ua, acc_a, ca);
  ins_b := format('INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (%L, %L, %L, %L, ''active'', %%L)', fb, ub, acc_b, cb);

  -- account without settings: exactly the previous behaviour
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status) VALUES (fa, ua, acc_a, ca, 'active');
  PERFORM pg_temp.expect('default lane', (SELECT lane FROM flow_runs WHERE contact_id = ca), 'main');
  PERFORM pg_temp.expect('off: second active run', pg_temp.attempt(format(ins_a, 'main')), 'unique');
  PERFORM pg_temp.expect('off: follow_up refused', pg_temp.attempt(format(ins_a, 'follow_up')), 'flow_lane_not_enabled');
  PERFORM pg_temp.expect('off: pending refused', pg_temp.attempt(format(ins_a, 'follow_up_pending')), 'flow_lane_not_enabled');
  PERFORM pg_temp.expect('off: lane update refused', pg_temp.attempt(format('UPDATE flow_runs SET lane = ''follow_up'' WHERE contact_id = %L', ca)), 'flow_lane_not_enabled');

  -- enabled account: the old index still allows only one active run at this stage
  INSERT INTO account_flow_followup_settings (account_id, mode) VALUES (acc_a, 'on');
  PERFORM pg_temp.expect('on: old index still holds', pg_temp.attempt(format(ins_a, 'follow_up')), 'unique');
  PERFORM pg_temp.expect('other account unaffected', pg_temp.attempt(format(ins_b, 'follow_up')), 'flow_lane_not_enabled');

  -- what the later index removal will allow (inside this rolled-back transaction only)
  DROP INDEX idx_one_active_run_per_contact;
  PERFORM pg_temp.expect('on: follow_up beside main', pg_temp.attempt(format(ins_a, 'follow_up')), 'ok');
  PERFORM pg_temp.expect('on: one per lane', pg_temp.attempt(format(ins_a, 'follow_up')), 'unique');
  PERFORM pg_temp.expect('on: pending beside both', pg_temp.attempt(format(ins_a, 'follow_up_pending')), 'ok');
  PERFORM pg_temp.expect('off account keeps one run', pg_temp.attempt(format(ins_b, 'main')) || '/' || pg_temp.attempt(format(ins_b, 'main')), 'ok/unique');
  PERFORM pg_temp.expect('cannot switch off with active lanes', pg_temp.attempt(format('UPDATE account_flow_followup_settings SET mode = ''off'' WHERE account_id = %L', acc_a)), 'flow_followup_runs_still_active');

  -- draining: existing runs live on (and may be promoted), no new ones
  UPDATE account_flow_followup_settings SET mode = 'draining' WHERE account_id = acc_a;
  UPDATE flow_runs SET status = 'completed' WHERE contact_id = ca AND lane = 'follow_up';
  PERFORM pg_temp.expect('draining: new refused', pg_temp.attempt(format(ins_a, 'follow_up')), 'flow_lane_not_enabled');
  PERFORM pg_temp.expect('draining: main to lane refused', pg_temp.attempt(format('UPDATE flow_runs SET lane = ''follow_up'' WHERE contact_id = %L AND lane = ''main''', ca)), 'flow_lane_not_enabled');
  PERFORM pg_temp.expect('draining: promotion', pg_temp.attempt(format('UPDATE flow_runs SET lane = ''follow_up'' WHERE contact_id = %L AND lane = ''follow_up_pending''', ca)), 'ok');
  UPDATE flow_runs SET status = 'completed' WHERE contact_id = ca AND lane <> 'main';
  PERFORM pg_temp.expect('off once drained', pg_temp.attempt(format('UPDATE account_flow_followup_settings SET mode = ''off'' WHERE account_id = %L', acc_a)), 'ok');

  -- access: browser roles cannot read or write the switch
  PERFORM pg_temp.expect('anon/authenticated have no access',
    (has_table_privilege('authenticated', 'public.account_flow_followup_settings', 'SELECT,INSERT,UPDATE,DELETE')
     OR has_table_privilege('anon', 'public.account_flow_followup_settings', 'SELECT,INSERT,UPDATE,DELETE'))::text, 'false');
  RAISE NOTICE 'FLOW_LANES_01_SQL: ALL PASS';
END $$;

ROLLBACK;
