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
DECLARE ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid(); uc uuid := gen_random_uuid(); acc_a uuid; acc_b uuid; acc_c uuid;
        fa uuid := gen_random_uuid(); fb uuid := gen_random_uuid(); fc uuid := gen_random_uuid();
        ca uuid := gen_random_uuid(); cb uuid := gen_random_uuid(); cc uuid := gen_random_uuid();
        ins_a text; ins_b text; off_a text; del_a text; hist text;
  refused CONSTANT text := 'flow_lane_not_enabled'; busy CONSTANT text := 'flow_followup_runs_still_active';
BEGIN
  INSERT INTO auth.users (id, email) VALUES (ua, 'lanes-a@example.invalid'), (ub, 'lanes-b@example.invalid'), (uc, 'lanes-c@example.invalid');
  SELECT account_id INTO acc_a FROM profiles WHERE user_id = ua;
  SELECT account_id INTO acc_b FROM profiles WHERE user_id = ub;
  SELECT account_id INTO acc_c FROM profiles WHERE user_id = uc;
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES
    (fa, ua, acc_a, 'A', 'draft', 'manual'), (fb, ub, acc_b, 'B', 'draft', 'manual'), (fc, uc, acc_c, 'C', 'draft', 'manual');
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES
    (ca, ua, acc_a, '+10000000001', 'A'), (cb, ub, acc_b, '+10000000002', 'B'), (cc, uc, acc_c, '+10000000003', 'C');
  ins_a := format('INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (%L, %L, %L, %L, %%L, %%L)', fa, ua, acc_a, ca);
  ins_b := format('INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (%L, %L, %L, %L, %%L, %%L)', fb, ub, acc_b, cb);
  off_a := format('UPDATE account_flow_followup_settings SET mode = ''off'' WHERE account_id = %L', acc_a);
  del_a := format('DELETE FROM account_flow_followup_settings WHERE account_id = %L', acc_a);
  hist := format('UPDATE flow_runs SET status = ''active'' WHERE contact_id = %L AND lane = ''follow_up'' AND status = ''completed''', ca);

  -- account without settings: exactly the previous behaviour, for insert, lane change and account change
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status) VALUES (fa, ua, acc_a, ca, 'active');
  PERFORM pg_temp.expect('default lane', (SELECT lane FROM flow_runs WHERE contact_id = ca), 'main');
  PERFORM pg_temp.expect('off: second active run', pg_temp.attempt(format(ins_a, 'active', 'main')), 'unique');
  PERFORM pg_temp.expect('off: follow_up refused', pg_temp.attempt(format(ins_a, 'active', 'follow_up')), refused);
  PERFORM pg_temp.expect('off: inactive follow_up refused', pg_temp.attempt(format(ins_a, 'completed', 'follow_up')), refused);
  PERFORM pg_temp.expect('off: pending refused', pg_temp.attempt(format(ins_a, 'active', 'follow_up_pending')), refused);
  PERFORM pg_temp.expect('off: lane update refused', pg_temp.attempt(format('UPDATE flow_runs SET lane = ''follow_up'' WHERE contact_id = %L', ca)), refused);
  PERFORM pg_temp.expect('off: main can be paused and resumed', pg_temp.attempt(format(
    'UPDATE flow_runs SET status = ''paused_by_agent'' WHERE contact_id = %L', ca)) || '/' || pg_temp.attempt(format('UPDATE flow_runs SET status = ''active'' WHERE contact_id = %L', ca)), 'ok/ok');

  -- enabled account: the old index still allows only one active run at this stage
  INSERT INTO account_flow_followup_settings (account_id, mode) VALUES (acc_a, 'on');
  PERFORM pg_temp.expect('on: old index still holds', pg_temp.attempt(format(ins_a, 'active', 'follow_up')), 'unique');
  PERFORM pg_temp.expect('other account unaffected', pg_temp.attempt(format(ins_b, 'active', 'follow_up')), refused);

  -- what the later index removal will allow (inside this rolled-back transaction only)
  DROP INDEX idx_one_active_run_per_contact;
  PERFORM pg_temp.expect('on: follow_up beside main', pg_temp.attempt(format(ins_a, 'active', 'follow_up')), 'ok');
  PERFORM pg_temp.expect('on: one per lane', pg_temp.attempt(format(ins_a, 'active', 'follow_up')), 'unique');
  PERFORM pg_temp.expect('on: pending beside both', pg_temp.attempt(format(ins_a, 'active', 'follow_up_pending')), 'ok');
  PERFORM pg_temp.expect('off account keeps one run without the old index',
    pg_temp.attempt(format(ins_b, 'active', 'main')) || '/' || pg_temp.attempt(format(ins_b, 'active', 'main')), 'ok/unique');
  PERFORM pg_temp.expect('a lane run cannot move to an off account',
    pg_temp.attempt(format('UPDATE flow_runs SET account_id = %L, contact_id = %L WHERE contact_id = %L AND lane = ''follow_up''', acc_b, cb, ca)), refused);
  PERFORM pg_temp.expect('cannot switch off with active lanes', pg_temp.attempt(off_a), busy);
  PERFORM pg_temp.expect('cannot delete the switch with active lanes', pg_temp.attempt(del_a), busy);
  PERFORM pg_temp.expect('cannot truncate the switch with active lanes', pg_temp.attempt('TRUNCATE account_flow_followup_settings'), busy);

  -- draining: existing runs live on (and may be promoted), no new ones and none come back
  UPDATE account_flow_followup_settings SET mode = 'draining' WHERE account_id = acc_a;
  UPDATE flow_runs SET status = 'completed' WHERE contact_id = ca AND lane = 'follow_up';
  PERFORM pg_temp.expect('draining: new refused', pg_temp.attempt(format(ins_a, 'active', 'follow_up')), refused);
  PERFORM pg_temp.expect('draining: reactivation refused', pg_temp.attempt(hist), refused);
  PERFORM pg_temp.expect('draining: main to lane refused', pg_temp.attempt(format('UPDATE flow_runs SET lane = ''follow_up'' WHERE contact_id = %L AND lane = ''main''', ca)), refused);
  PERFORM pg_temp.expect('draining: promotion', pg_temp.attempt(format('UPDATE flow_runs SET lane = ''follow_up'' WHERE contact_id = %L AND lane = ''follow_up_pending''', ca)), 'ok');
  PERFORM pg_temp.expect('draining: a live run can be updated', pg_temp.attempt(format('UPDATE flow_runs SET status = ''active'' WHERE contact_id = %L AND lane = ''follow_up'' AND status = ''active''', ca)), 'ok');
  -- the documented reconciliation
  UPDATE flow_runs SET status = 'completed', end_reason = 'followup_rollback' WHERE account_id = acc_a AND lane <> 'main' AND status = 'active';
  PERFORM pg_temp.expect('off once drained', pg_temp.attempt(off_a), 'ok');
  PERFORM pg_temp.expect('off: history cannot come back', pg_temp.attempt(hist), refused);
  PERFORM pg_temp.expect('off: history can still be edited', pg_temp.attempt(format('UPDATE flow_runs SET status = ''timed_out'' WHERE contact_id = %L AND lane <> ''main''', ca)), 'ok');
  PERFORM pg_temp.expect('switch deletable once drained', pg_temp.attempt(del_a), 'ok');
  PERFORM pg_temp.expect('no switch: history cannot come back', pg_temp.attempt(format('UPDATE flow_runs SET status = ''active'' WHERE contact_id = %L AND lane <> ''main''', ca)), refused);
  PERFORM pg_temp.expect('one active run per contact for every account without a switch',
    (SELECT count(*)::text FROM (SELECT 1 FROM flow_runs r WHERE r.status = 'active' AND r.account_id IN (acc_a, acc_b)
       GROUP BY r.account_id, r.contact_id HAVING count(*) > 1) d), '0');

  -- deleting a whole account with live lanes still works
  INSERT INTO account_flow_followup_settings (account_id, mode) VALUES (acc_c, 'on');
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (fc, uc, acc_c, cc, 'active', 'follow_up');
  PERFORM pg_temp.expect('account deletion cascades', pg_temp.attempt(format('DELETE FROM accounts WHERE id = %L', acc_c)), 'ok');
  PERFORM pg_temp.expect('cascade removed the switch', (SELECT count(*)::text FROM account_flow_followup_settings WHERE account_id = acc_c), '0');

  -- access: browser roles reach neither the switch nor the guards; RLS is on
  PERFORM pg_temp.expect('anon/authenticated have no access',
    (has_table_privilege('authenticated', 'public.account_flow_followup_settings', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
     OR has_table_privilege('anon', 'public.account_flow_followup_settings', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE'))::text, 'false');
  PERFORM pg_temp.expect('service_role cannot truncate', has_table_privilege('service_role', 'public.account_flow_followup_settings', 'TRUNCATE')::text, 'false');
  PERFORM pg_temp.expect('rls enabled', (SELECT relrowsecurity::text FROM pg_class WHERE oid = 'public.account_flow_followup_settings'::regclass), 'true');
  PERFORM pg_temp.expect('guard functions not executable by browser roles',
    (has_function_privilege('authenticated', 'public.flow_run_lane_guard()', 'EXECUTE') OR has_function_privilege('anon', 'public.flow_followup_mode_guard()', 'EXECUTE'))::text, 'false');
  RAISE NOTICE 'FLOW_LANES_01_SQL: ALL PASS';
END $$;

ROLLBACK;
