-- WACRM-PERF-02: conversations_select must show exactly what stage_visible() decides, to every kind of user, and no longer call it per row.
-- Needs the production conversations_select (fixture + CALL-ROUTE-01 + this migration). Synthetic data, one transaction, rolled back.
BEGIN;
GRANT SELECT, INSERT, UPDATE ON public.conversations TO authenticated;
GRANT SELECT ON public.conversations, public.profiles TO anon, authenticated;
CREATE TEMP TABLE who(name text PRIMARY KEY, uid uuid);
GRANT SELECT ON who TO authenticated, anon;
CREATE FUNCTION pg_temp.as_user(n text, q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE u uuid; line text; out text := '';
BEGIN
  SELECT uid INTO u FROM who WHERE name = n;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', coalesce(u::text, ''), TRUE);
  SET LOCAL ROLE authenticated;
  FOR line IN EXECUTE q LOOP out := out || line || E'\n'; END LOOP;
  RESET ROLE;
  RETURN rtrim(out, E'\n');
END $$;

DO $$
DECLARE own uuid := gen_random_uuid(); oth uuid := gen_random_uuid(); acc uuid; b uuid; u uuid; m record; c uuid; i int; got text; want text; p text;
  ids constant text := 'SELECT coalesce(string_agg(t.tag, '','' ORDER BY t.tag), ''-'') FROM public.conversations v JOIN tag t ON t.id = v.id';
BEGIN
  CREATE TEMP TABLE tag(id uuid PRIMARY KEY, tag text); GRANT SELECT ON tag TO authenticated;
  INSERT INTO auth.users (id, email) VALUES (own, 'perf-o@example.invalid'), (oth, 'perf-x@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = own;
  SELECT account_id INTO b FROM profiles WHERE user_id = oth;
  INSERT INTO order_integration_settings (account_id, logistics_mvp_enabled) VALUES (acc, true)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = true;
  INSERT INTO who VALUES ('owner', own), ('other', oth), ('nobody', gen_random_uuid());
  FOR m IN SELECT * FROM (VALUES ('commercial','agent','commercial'), ('logistics','agent','logistics'), ('supervisor','agent','supervisor'),
                                 ('admin_logistics','admin','logistics'), ('viewer','viewer',NULL)) v(n, r, op) LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'perf-' || m.n || '@example.invalid');
    UPDATE profiles SET account_id = acc, account_role = m.r::account_role_enum WHERE user_id = u;
    -- Second statement: changing account resets the operational role.
    UPDATE profiles SET operational_role = m.op::operational_role_enum WHERE user_id = u;
    INSERT INTO who VALUES (m.n, u);
  END LOOP;
  -- a none (no routing row), b commercial, c logistics, d shared; x belongs to the other account and is routed to logistics
  FOR i IN 1..5 LOOP
    INSERT INTO contacts (user_id, account_id, phone, name) VALUES (CASE WHEN i = 5 THEN oth ELSE own END, CASE WHEN i = 5 THEN b ELSE acc END, '5183000000' || i, 'n')
      RETURNING id INTO c;
    INSERT INTO conversations (user_id, account_id, contact_id) VALUES (CASE WHEN i = 5 THEN oth ELSE own END, CASE WHEN i = 5 THEN b ELSE acc END, c) RETURNING id INTO c;
    INSERT INTO tag VALUES (c, (ARRAY['a','b','c','d','x'])[i]);
    DELETE FROM conversation_routing WHERE conversation_id = c;
    IF i > 1 THEN
      INSERT INTO conversation_routing (conversation_id, account_id, stage)
        VALUES (c, CASE WHEN i = 5 THEN b ELSE acc END, (ARRAY['-','commercial','logistics','shared','logistics'])[i]);
    END IF;
  END LOOP;

  FOR m IN SELECT * FROM (VALUES ('owner','a,b,c,d'), ('commercial','a,b,d'), ('logistics','c,d'), ('supervisor','a,b,c,d'),
                                 ('admin_logistics','c,d'), ('viewer','-'), ('other','x'), ('nobody','-')) v(n, expect) LOOP
    IF m.n = 'owner' THEN UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = own; END IF;
    got := pg_temp.as_user(m.n, ids);
    IF got <> m.expect THEN RAISE EXCEPTION 'WACRM_PERF_02 FAIL: % sees % instead of %', m.n, got, m.expect; END IF;
  END LOOP;

  -- writes: same rows as before
  got := pg_temp.as_user('commercial', 'UPDATE public.conversations SET unread_count = 1 WHERE id IN (SELECT id FROM tag) RETURNING (SELECT t.tag FROM tag t WHERE t.id = conversations.id)');
  IF (SELECT string_agg(x, ',' ORDER BY x) FROM unnest(string_to_array(got, E'\n')) x) IS DISTINCT FROM 'a,b,d' THEN
    RAISE EXCEPTION 'WACRM_PERF_02 FAIL: commercial updated %', got; END IF;
  got := pg_temp.as_user('logistics', 'UPDATE public.conversations SET unread_count = 2 WHERE id IN (SELECT id FROM tag) RETURNING (SELECT t.tag FROM tag t WHERE t.id = conversations.id)');
  IF (SELECT string_agg(x, ',' ORDER BY x) FROM unnest(string_to_array(got, E'\n')) x) IS DISTINCT FROM 'c,d' THEN RAISE EXCEPTION 'WACRM_PERF_02 FAIL: logistics updated %', got; END IF;
  INSERT INTO contacts (user_id, account_id, phone, name) VALUES (own, acc, '51830000009', 'n') RETURNING id INTO c;
  SELECT uid INTO u FROM who WHERE name = 'commercial';
  got := pg_temp.as_user('commercial', format('INSERT INTO public.conversations (user_id, account_id, contact_id) VALUES (%L, %L, %L) RETURNING ''ok''', u, acc, c));
  IF got <> 'ok' THEN RAISE EXCEPTION 'WACRM_PERF_02 FAIL: commercial insert returned %', got; END IF;

  p := pg_temp.as_user('commercial', 'EXPLAIN (COSTS OFF) SELECT id FROM public.conversations WHERE last_message_text ILIKE ''%zz%''');
  IF p LIKE '%stage_visible%' OR p NOT LIKE '%hashed SubPlan%' THEN RAISE EXCEPTION 'WACRM_PERF_02 FAIL: not evaluated once per statement: %', p; END IF;

  -- flag off: every member sees the whole account, still only its own account
  UPDATE order_integration_settings SET logistics_mvp_enabled = false WHERE account_id = acc;
  got := pg_temp.as_user('logistics', ids);
  IF got <> 'a,b,c,d' THEN RAISE EXCEPTION 'WACRM_PERF_02 FAIL: flag off, logistics sees %', got; END IF;

  PERFORM set_config('request.jwt.claims', '', TRUE); PERFORM set_config('request.jwt.claim.sub', '', TRUE);
  SET LOCAL ROLE anon;
  -- signed out: no rows, or refused outright (anon may not execute the live-call helper). Never data.
  BEGIN
    SELECT count(*)::text INTO got FROM public.conversations;
  EXCEPTION WHEN insufficient_privilege THEN got := '0';
  END;
  RESET ROLE;
  IF got <> '0' THEN RAISE EXCEPTION 'WACRM_PERF_02 FAIL: anon sees %', got; END IF;
  RAISE NOTICE 'WACRM_PERF_02: ALL PASS';
END $$;
ROLLBACK;
