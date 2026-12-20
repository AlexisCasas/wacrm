-- With the global index retired: an account without lanes keeps one active run per contact; a lane account can hold two.
-- Needs flow-lanes-index-drop.sql applied. One transaction ending in ROLLBACK, synthetic data.
BEGIN;
CREATE FUNCTION pg_temp.refused(label text, sql text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE sql;
  RAISE EXCEPTION 'FLOW_LANES_INDEX FAIL [%]: accepted', label;
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> want THEN RAISE EXCEPTION 'FLOW_LANES_INDEX FAIL [%]: % %', label, SQLSTATE, SQLERRM; END IF;
END $$;

DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; f uuid := gen_random_uuid(); c uuid := gen_random_uuid(); ins text;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'lanesidx@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES (f, u, acc, 'F', 'draft', 'manual');
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, u, acc, '+10000000008', 'S');
  ins := format('INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (%L,%L,%L,%L,''active'',', f, u, acc, c);
  EXECUTE ins || '''main'')';
  -- account without a settings row, and with the switch off
  PERFORM pg_temp.refused('second main run', ins || '''main'')', '23505');
  PERFORM pg_temp.refused('follow-up without lanes', ins || '''follow_up'')', '23514');
  INSERT INTO account_flow_followup_settings (account_id, mode) VALUES (acc, 'off');
  PERFORM pg_temp.refused('follow-up while off', ins || '''follow_up'')', '23514');
  UPDATE account_flow_followup_settings SET mode = 'on' WHERE account_id = acc;
  EXECUTE ins || '''follow_up'')';
  PERFORM pg_temp.refused('second follow-up', ins || '''follow_up'')', '23505');
  RAISE NOTICE 'FLOW_LANES_INDEX_SQL: ALL PASS';
END $$;
ROLLBACK;
