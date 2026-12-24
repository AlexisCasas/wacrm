-- CALL-ROUTE-01: the temporary access must not change how the inbox list is read. Needs production's conversations_select installed.
-- Synthetic data, one transaction, rolled back.
BEGIN;
GRANT SELECT ON public.conversations TO authenticated;
CREATE FUNCTION pg_temp.plan_of(u uuid) RETURNS text LANGUAGE plpgsql AS $$
DECLARE line text; out text := '';
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', u::text, TRUE);
  SET LOCAL ROLE authenticated;
  FOR line IN EXECUTE 'EXPLAIN (COSTS OFF) SELECT id FROM public.conversations ORDER BY last_message_at DESC LIMIT 50' LOOP
    out := out || line || E'\n';
  END LOOP;
  RESET ROLE;
  RETURN out;
END $$;

DO $$
DECLARE com uuid := gen_random_uuid(); own uuid := gen_random_uuid(); acc uuid; p text;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (own, 'plan-o@example.invalid'), (com, 'plan-c@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = own;
  UPDATE profiles SET account_id = acc, account_role = 'agent', operational_role = 'commercial' WHERE user_id = com;
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (acc, true, true)
    ON CONFLICT (account_id) DO UPDATE SET confirm_enabled = true, logistics_mvp_enabled = true;
  WITH c AS (
    INSERT INTO contacts (user_id, account_id, phone, name)
    SELECT own, acc, '5180' || lpad(i::text, 7, '0'), 'P' FROM generate_series(1, 3000) i RETURNING id)
  INSERT INTO conversations (user_id, account_id, contact_id, last_message_at)
  SELECT own, acc, id, now() - random() * interval '30 days' FROM c;
  ANALYZE public.conversations;
  SET LOCAL enable_seqscan = off;

  p := pg_temp.plan_of(com);
  IF p LIKE '%BitmapOr%' OR p NOT LIKE '%Index Cond: (account_id =%' THEN
    RAISE EXCEPTION 'CALL_ROUTE_01_PLAN FAIL: the account index is not used: %', p;
  END IF;

  -- control: the first version (a separate permissive policy) must be caught by the check above
  CREATE POLICY plan_control ON public.conversations FOR SELECT TO authenticated
    USING (id = ANY (ARRAY(SELECT public.live_call_conversation_ids())));
  p := pg_temp.plan_of(com);
  IF NOT (p LIKE '%BitmapOr%' OR p NOT LIKE '%Index Cond: (account_id =%') THEN
    RAISE EXCEPTION 'CALL_ROUTE_01_PLAN FAIL: the control did not reproduce the regression: %', p;
  END IF;
  RAISE NOTICE 'CALL_ROUTE_01_PLAN: ALL PASS';
END $$;
ROLLBACK;
