-- INBOX-RLS-01: contacts_select must read the caller's account once per statement and show exactly the same rows as before.
-- Synthetic data, one transaction, rolled back.
BEGIN;
GRANT SELECT ON public.contacts TO authenticated, anon;
CREATE FUNCTION pg_temp.as_user(u uuid, q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE line text; out text := '';
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', coalesce(u::text, ''), TRUE);
  SET LOCAL ROLE authenticated;
  FOR line IN EXECUTE q LOOP out := out || line || E'\n'; END LOOP;
  RESET ROLE;
  RETURN out;
END $$;

DO $$
DECLARE own uuid := gen_random_uuid(); oth uuid := gen_random_uuid(); mem uuid; acc uuid; b uuid; r text; got text; p text;
  seen constant text := 'SELECT count(*)::text || '':'' || coalesce(md5(string_agg(id::text, '','' ORDER BY id)), ''-'') FROM public.contacts';
  want text; want_oth text;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (own, 'rls-o@example.invalid'), (oth, 'rls-x@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = own;
  SELECT account_id INTO b FROM profiles WHERE user_id = oth;
  INSERT INTO contacts (user_id, account_id, phone, name) SELECT own, acc, '5181' || lpad(i::text, 7, '0'), 'A' FROM generate_series(1, 300) i;
  INSERT INTO contacts (user_id, account_id, phone, name) SELECT oth, b, '5182' || lpad(i::text, 7, '0'), 'B' FROM generate_series(1, 40) i;
  SELECT count(*)::text || ':' || md5(string_agg(id::text, ',' ORDER BY id)) INTO want FROM contacts WHERE account_id = acc;
  SELECT count(*)::text || ':' || md5(string_agg(id::text, ',' ORDER BY id)) INTO want_oth FROM contacts WHERE account_id = b;

  FOREACH r IN ARRAY ARRAY['owner', 'admin', 'agent', 'viewer'] LOOP
    mem := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (mem, 'rls-' || r || '@example.invalid');
    UPDATE profiles SET account_id = acc, account_role = r::account_role_enum WHERE user_id = mem;
    got := btrim(pg_temp.as_user(mem, seen), E'\n');
    IF got <> want THEN RAISE EXCEPTION 'INBOX_RLS_01 FAIL: % sees % instead of %', r, got, want; END IF;
  END LOOP;
  got := btrim(pg_temp.as_user(oth, seen), E'\n');
  IF got <> want_oth THEN RAISE EXCEPTION 'INBOX_RLS_01 FAIL: the other account sees %', got; END IF;
  got := btrim(pg_temp.as_user(gen_random_uuid(), seen), E'\n');
  IF got <> '0:-' THEN RAISE EXCEPTION 'INBOX_RLS_01 FAIL: a user without profile sees %', got; END IF;

  p := pg_temp.as_user(own, 'EXPLAIN (COSTS OFF) SELECT id FROM public.contacts WHERE name ILIKE ''%zz%''');
  IF p LIKE '%is_account_member%' OR p NOT LIKE '%InitPlan%' THEN RAISE EXCEPTION 'INBOX_RLS_01 FAIL: per-row check in the plan: %', p; END IF;
  RAISE NOTICE 'INBOX_RLS_01: ALL PASS';
END $$;
ROLLBACK;
