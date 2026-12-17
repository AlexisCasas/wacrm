-- FLOW-DUP-01 behaviour test for duplicate_flow_atomic (20270207000000_flow_duplicate_atomic.sql).
-- Run against a database that already has ALL migrations applied:  psql -v ON_ERROR_STOP=1 -f supabase/ci/flow-dup-01-test.sql
-- One transaction that ends in ROLLBACK, synthetic users/accounts only: nothing persists.
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE checks (n int GENERATED ALWAYS AS IDENTITY, label text);
CREATE FUNCTION pg_temp.uid(k text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE ids.k = $1 $$;
CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FLOW_DUP_01 FAIL [%]: got % want %', label, got, want; END IF;
  INSERT INTO checks (label) VALUES (label);
END $$;

DO $$
DECLARE ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid(); acc_a uuid; acc_b uuid; s uuid; sub uuid; sw uuid; c uuid; r uuid;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (ua, 'fdup-a@example.invalid'), (ub, 'fdup-b@example.invalid');
  SELECT account_id INTO acc_a FROM profiles WHERE user_id = ua;
  SELECT account_id INTO acc_b FROM profiles WHERE user_id = ub;
  INSERT INTO ids VALUES ('ua', ua), ('ub', ub), ('acc_a', acc_a), ('acc_b', acc_b);

  -- complex source: condition with branches, a subflow call, a durable wait; it is a draft (068/069 refuse those nodes in an active flow)
  sub := gen_random_uuid(); s := gen_random_uuid(); sw := gen_random_uuid();
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type, trigger_config, entry_node_id)
    VALUES (sub, ua, acc_a, 'Subflow target', 'active', 'manual', '{}', 'start');
  INSERT INTO flows (id, user_id, account_id, name, description, status, trigger_type, trigger_config, entry_node_id, fallback_policy, execution_count, last_executed_at)
    VALUES (s, ua, acc_a, 'Ventas', 'desc', 'draft', 'keyword', '{"keywords":["hola"]}', 'start', '{"on_unknown_reply":"handoff","max_reprompts":5,"on_timeout_hours":12,"on_exhaust":"handoff"}', 9, now());
  INSERT INTO flow_nodes (flow_id, node_key, node_type, config, position_x, position_y) VALUES
    (s, 'start', 'start', '{"next_node_key":"cond"}', 10, 20),
    (s, 'cond', 'condition', '{"subject":"tag","operator":"has","value":"vip","conditions":[{"a":1},{"b":2}],"true_next_node_key":"call","false_next_node_key":"wait"}', 30, 40),
    (s, 'call', 'execute_flow', jsonb_build_object('target_flow_id', sub, 'next_node_key', 'end'), 50, 60),
    (s, 'wait', 'delay', '{"amount":5,"unit":"minutes","next_node_key":"end"}', 70, 80),
    (s, 'end', 'end', '{}', 90, 100);
  INSERT INTO ids VALUES ('src', s), ('sub', sub);

  -- runtime rows of the source that must NEVER be copied
  c := gen_random_uuid();
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, ua, acc_a, '5199' || floor(random()*1e8)::int, 'FDUP contact');
  r := gen_random_uuid();
  INSERT INTO flow_runs (id, flow_id, user_id, account_id, contact_id, status, current_node_key, vars) VALUES (r, s, ua, acc_a, c, 'active', 'cond', '{"x":1}');
  INSERT INTO flow_run_events (flow_run_id, event_type, node_key) VALUES (r, 'started', 'start');

  -- a flow of the other account
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES (gen_random_uuid(), ub, acc_b, 'Ajeno', 'draft', 'manual');
  INSERT INTO ids SELECT 'foreign', id FROM flows WHERE account_id = acc_b;
END $$;

-- 1. basic duplication: new draft, "Copia de <name>", same account, header copied, counters reset
CREATE TEMP TABLE d1 AS SELECT * FROM public.duplicate_flow_atomic(pg_temp.uid('acc_a'), pg_temp.uid('ua'), pg_temp.uid('src'));
SELECT pg_temp.expect('new id differs', (SELECT (flow_id <> pg_temp.uid('src'))::text FROM d1), 'true');
SELECT pg_temp.expect('auto name', (SELECT flow_name FROM d1), 'Copia de Ventas');
SELECT pg_temp.expect('copy is a draft', (SELECT status FROM flows WHERE id = (SELECT flow_id FROM d1)), 'draft');
SELECT pg_temp.expect('same account', (SELECT (account_id = pg_temp.uid('acc_a'))::text FROM flows WHERE id = (SELECT flow_id FROM d1)), 'true');
SELECT pg_temp.expect('header copied', (SELECT (description = 'desc' AND trigger_type = 'keyword' AND trigger_config = '{"keywords":["hola"]}'::jsonb AND entry_node_id = 'start' AND fallback_policy->>'max_reprompts' = '5')::text FROM flows WHERE id = (SELECT flow_id FROM d1)), 'true');
SELECT pg_temp.expect('counters reset', (SELECT (execution_count = 0 AND last_executed_at IS NULL)::text FROM flows WHERE id = (SELECT flow_id FROM d1)), 'true');

-- 2. whole graph copied (condition branches, subflow call, wait), byte-identical per node
SELECT pg_temp.expect('node count', (SELECT count(*)::text FROM flow_nodes WHERE flow_id = (SELECT flow_id FROM d1)), '5');
SELECT pg_temp.expect('nodes identical', (SELECT count(*)::text FROM flow_nodes a JOIN flow_nodes b ON b.node_key = a.node_key AND b.flow_id = pg_temp.uid('src')
  WHERE a.flow_id = (SELECT flow_id FROM d1) AND a.node_type = b.node_type AND a.config = b.config AND a.position_x = b.position_x AND a.position_y = b.position_y), '5');
SELECT pg_temp.expect('node rows are new', (SELECT count(*)::text FROM flow_nodes a JOIN flow_nodes b ON a.id = b.id WHERE a.flow_id = (SELECT flow_id FROM d1) AND b.flow_id = pg_temp.uid('src')), '0');
SELECT pg_temp.expect('subflow call still targets the account flow', (SELECT config->>'target_flow_id' FROM flow_nodes WHERE flow_id = (SELECT flow_id FROM d1) AND node_key = 'call'), pg_temp.uid('sub')::text);

-- 3. nothing runtime is copied, and the original is untouched
SELECT pg_temp.expect('no runs on the copy', (SELECT count(*)::text FROM flow_runs WHERE flow_id = (SELECT flow_id FROM d1)), '0');
SELECT pg_temp.expect('no events on the copy', (SELECT count(*)::text FROM flow_run_events e JOIN flow_runs r ON r.id = e.flow_run_id WHERE r.flow_id = (SELECT flow_id FROM d1)), '0');
SELECT pg_temp.expect('no run points at the copy', (SELECT count(*)::text FROM flow_runs WHERE current_flow_id = (SELECT flow_id FROM d1)), '0');
SELECT pg_temp.expect('original run intact', (SELECT status || '/' || current_node_key FROM flow_runs WHERE flow_id = pg_temp.uid('src')), 'active/cond');
SELECT pg_temp.expect('original intact', (SELECT (name = 'Ventas' AND status = 'draft' AND execution_count = 9)::text FROM flows WHERE id = pg_temp.uid('src')), 'true');
SELECT pg_temp.expect('original nodes intact', (SELECT count(*)::text FROM flow_nodes WHERE flow_id = pg_temp.uid('src')), '5');

-- 4. independence: editing / deleting the copy never touches the original (and the other way round)
UPDATE flows SET name = 'Renombrada' WHERE id = (SELECT flow_id FROM d1);
UPDATE flow_nodes SET config = '{"changed":true}' WHERE flow_id = (SELECT flow_id FROM d1) AND node_key = 'end';
SELECT pg_temp.expect('rename does not touch the original', (SELECT name FROM flows WHERE id = pg_temp.uid('src')), 'Ventas');
SELECT pg_temp.expect('node edit does not touch the original', (SELECT config::text FROM flow_nodes WHERE flow_id = pg_temp.uid('src') AND node_key = 'end'), '{}');

-- 5. duplicating again: name conflicts are avoided; a copy of a copy uses its CURRENT name as base
CREATE TEMP TABLE d2 AS SELECT * FROM public.duplicate_flow_atomic(pg_temp.uid('acc_a'), pg_temp.uid('ua'), pg_temp.uid('src'));
SELECT pg_temp.expect('name freed by the rename is reused', (SELECT flow_name FROM d2), 'Copia de Ventas');
CREATE TEMP TABLE d3 AS SELECT * FROM public.duplicate_flow_atomic(pg_temp.uid('acc_a'), pg_temp.uid('ua'), pg_temp.uid('src'));
SELECT pg_temp.expect('second collision gets a suffix', (SELECT flow_name FROM d3), 'Copia de Ventas (2)');
CREATE TEMP TABLE d4 AS SELECT * FROM public.duplicate_flow_atomic(pg_temp.uid('acc_a'), pg_temp.uid('ua'), (SELECT flow_id FROM d3));
SELECT pg_temp.expect('copy of a copy', (SELECT flow_name FROM d4), 'Copia de Copia de Ventas (2)');

-- 6. an ACTIVE source (with plain nodes) also yields a draft: no accidental activation, no run
UPDATE flows SET status = 'active' WHERE id = pg_temp.uid('sub');
INSERT INTO flow_nodes (flow_id, node_key, node_type, config) VALUES (pg_temp.uid('sub'), 'start', 'start', '{}');
UPDATE flows SET execution_count = 4, last_executed_at = now() WHERE id = pg_temp.uid('sub');
CREATE TEMP TABLE d5 AS SELECT * FROM public.duplicate_flow_atomic(pg_temp.uid('acc_a'), pg_temp.uid('ua'), pg_temp.uid('sub'));
SELECT pg_temp.expect('active source -> draft copy', (SELECT status || '/' || execution_count FROM flows WHERE id = (SELECT flow_id FROM d5)), 'draft/0');
SELECT pg_temp.expect('the source stays active', (SELECT status FROM flows WHERE id = pg_temp.uid('sub')), 'active');
SELECT pg_temp.expect('no active flow was added', (SELECT count(*)::text FROM flows WHERE account_id = pg_temp.uid('acc_a') AND status = 'active'), '1');

-- 7. account isolation: another account's flow is "not found" and nothing is written, in both directions
DO $$
DECLARE before_n bigint; st text;
BEGIN
  SELECT count(*) INTO before_n FROM flows;
  BEGIN
    PERFORM public.duplicate_flow_atomic(pg_temp.uid('acc_a'), pg_temp.uid('ua'), pg_temp.uid('foreign'));
    RAISE EXCEPTION 'cross-account duplicate must fail';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN st := 'P0002';
  END;
  PERFORM pg_temp.expect('foreign flow is not found (A -> B)', st, 'P0002');
  BEGIN
    PERFORM public.duplicate_flow_atomic(pg_temp.uid('acc_b'), pg_temp.uid('ub'), pg_temp.uid('src'));
    RAISE EXCEPTION 'cross-account duplicate must fail';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN st := 'P0002b';
  END;
  PERFORM pg_temp.expect('foreign flow is not found (B -> A)', st, 'P0002b');
  PERFORM pg_temp.expect('nothing written on refusal', (SELECT count(*) FROM flows)::text, before_n::text);
  BEGIN
    PERFORM public.duplicate_flow_atomic(NULL, pg_temp.uid('ua'), pg_temp.uid('src'));
    RAISE EXCEPTION 'null arguments must fail';
  EXCEPTION WHEN SQLSTATE '22023' THEN st := '22023';
  END;
  PERFORM pg_temp.expect('null account is invalid', st, '22023');
END $$;

-- 8. atomicity: a failure while copying the nodes leaves no flow behind (savepoint = the function's own transaction)
-- fire the deferred triggers of the rows above first: ALTER TABLE refuses to run with pending trigger events
SET CONSTRAINTS ALL IMMEDIATE;
SAVEPOINT atomic_probe;
ALTER TABLE flow_nodes ADD CONSTRAINT fdup_probe_fail CHECK (node_key <> 'end') NOT VALID;
DO $$
DECLARE before_n bigint; failed boolean := false;
BEGIN
  SELECT count(*) INTO before_n FROM flows;
  BEGIN
    PERFORM public.duplicate_flow_atomic(pg_temp.uid('acc_a'), pg_temp.uid('ua'), pg_temp.uid('src'));
  EXCEPTION WHEN check_violation THEN failed := true;
  END;
  PERFORM pg_temp.expect('duplicate failed', failed::text, 'true');
  PERFORM pg_temp.expect('no half-copied flow', (SELECT count(*) FROM flows)::text, before_n::text);
END $$;
ROLLBACK TO SAVEPOINT atomic_probe;

-- 9. privileges: service_role only, security invoker (it gains nothing)
SELECT pg_temp.expect('execute only for service_role', (has_function_privilege('service_role','public.duplicate_flow_atomic(uuid,uuid,uuid)','EXECUTE') AND NOT has_function_privilege('authenticated','public.duplicate_flow_atomic(uuid,uuid,uuid)','EXECUTE') AND NOT has_function_privilege('anon','public.duplicate_flow_atomic(uuid,uuid,uuid)','EXECUTE'))::text, 'true');
SELECT pg_temp.expect('security invoker with fixed search_path', (SELECT (NOT prosecdef AND 'search_path=public' = ANY(proconfig))::text FROM pg_proc WHERE oid = 'public.duplicate_flow_atomic(uuid,uuid,uuid)'::regprocedure), 'true');

DO $$ BEGIN RAISE NOTICE 'FLOW_DUP_01_SQL: ALL PASS (% checks)', (SELECT count(*) FROM checks); END $$;
ROLLBACK;
