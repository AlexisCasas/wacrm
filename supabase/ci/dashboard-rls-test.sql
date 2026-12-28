-- WACRM-PERF-03: every kind of user reads and writes the same messages and automation logs as before. Passes on the original policies
-- too (-v optimized=off), so the same expectations prove equivalence. Synthetic data, one transaction, rolled back.
BEGIN;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.messages TO authenticated;
GRANT SELECT ON public.conversations, public.profiles, public.automation_logs TO authenticated;
SELECT set_config('perf03.optimized', :'optimized', TRUE);
CREATE TEMP TABLE who(name text PRIMARY KEY, uid uuid);
GRANT SELECT ON who TO authenticated;
CREATE TEMP TABLE tag(id uuid PRIMARY KEY, tag text, conv uuid);
GRANT SELECT ON tag TO authenticated;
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
-- 'ok' when the write reaches its row, 'no' when row-level security refuses or hides it. Always undone.
CREATE FUNCTION pg_temp.try(n text, q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE got text;
BEGIN
  BEGIN
    got := pg_temp.as_user(n, q);
    RAISE EXCEPTION USING errcode = 'P0999', message = CASE WHEN got = '' THEN 'no' ELSE 'ok' END;
  EXCEPTION
    WHEN sqlstate 'P0999' THEN RETURN SQLERRM;
    WHEN insufficient_privilege THEN RETURN 'no';
  END;
END $$;

DO $$
DECLARE own uuid := gen_random_uuid(); oth uuid := gen_random_uuid(); acc uuid; b uuid; u uuid; m record; t record; k uuid; c uuid; msg uuid; au uuid; i int; got text; p text;
  reads constant text := 'SELECT coalesce(string_agg(t.tag, '','' ORDER BY t.tag), ''-'') FROM public.messages v JOIN tag t ON t.id = v.id';
  logs constant text := 'SELECT count(*)::text FROM public.automation_logs l JOIN tag t ON t.id = l.id';
BEGIN
  INSERT INTO auth.users (id, email) VALUES (own, 'perf3-o@example.invalid'), (oth, 'perf3-x@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = own;
  SELECT account_id INTO b FROM profiles WHERE user_id = oth;
  INSERT INTO order_integration_settings (account_id, logistics_mvp_enabled) VALUES (acc, true)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = true;
  INSERT INTO who VALUES ('owner', own), ('other', oth), ('nobody', gen_random_uuid());
  FOR m IN SELECT * FROM (VALUES ('commercial','agent','commercial'), ('logistics','agent','logistics'), ('supervisor','agent','supervisor'),
                                 ('viewer','viewer','supervisor')) v(n, r, op) LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'perf3-' || m.n || '@example.invalid');
    UPDATE profiles SET account_id = acc, account_role = m.r::account_role_enum WHERE user_id = u;
    UPDATE profiles SET operational_role = m.op::operational_role_enum WHERE user_id = u;
    INSERT INTO who VALUES (m.n, u);
  END LOOP;
  -- a none (no routing row), b commercial, c logistics, d shared; x belongs to the other account
  FOR i IN 1..5 LOOP
    INSERT INTO contacts (user_id, account_id, phone, name) VALUES (CASE WHEN i = 5 THEN oth ELSE own END, CASE WHEN i = 5 THEN b ELSE acc END, '5185000000' || i, 'n')
      RETURNING id INTO k;
    INSERT INTO conversations (user_id, account_id, contact_id) VALUES (CASE WHEN i = 5 THEN oth ELSE own END, CASE WHEN i = 5 THEN b ELSE acc END, k) RETURNING id INTO c;
    DELETE FROM conversation_routing WHERE conversation_id = c;
    IF i BETWEEN 2 AND 4 THEN
      INSERT INTO conversation_routing (conversation_id, account_id, stage) VALUES (c, acc, (ARRAY['-','commercial','logistics','shared'])[i]);
    END IF;
    INSERT INTO messages (conversation_id, sender_type, content_text) VALUES (c, 'customer', 'x') RETURNING id INTO msg;
    INSERT INTO tag VALUES (msg, (ARRAY['a','b','c','d','x'])[i], c);
  END LOOP;
  INSERT INTO automations (user_id, account_id, name, trigger_type) VALUES (own, acc, 'n', 'new_message_received') RETURNING id INTO au;
  INSERT INTO automation_logs (automation_id, user_id, account_id, trigger_event, status) VALUES (au, own, acc, 'new_message_received', 'success') RETURNING id INTO k;
  INSERT INTO tag VALUES (k, 'log', NULL);

  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = own;
  FOR m IN SELECT * FROM (VALUES ('owner','a,b,c,d','1'), ('commercial','a,b,d','1'), ('logistics','c,d','1'), ('supervisor','a,b,c,d','1'),
                                 ('viewer','a,b,c,d','1'), ('other','x','0'), ('nobody','-','0')) v(n, expect, logs_expect) LOOP
    got := pg_temp.as_user(m.n, reads);
    IF got <> m.expect THEN RAISE EXCEPTION 'WACRM_PERF_03 FAIL: % reads % instead of %', m.n, got, m.expect; END IF;
    got := pg_temp.as_user(m.n, logs);
    IF got <> m.logs_expect THEN RAISE EXCEPTION 'WACRM_PERF_03 FAIL: % reads % automation logs', m.n, got; END IF;
    -- insert, update and delete per conversation: allowed exactly for agents and up on a conversation they can read
    FOR t IN SELECT * FROM tag WHERE conv IS NOT NULL ORDER BY tag LOOP
      p := CASE WHEN m.n <> 'viewer' AND t.tag = ANY (string_to_array(m.expect, ',')) THEN 'ok,ok,ok' ELSE 'no,no,no' END;
      got := concat_ws(',',
        pg_temp.try(m.n, format('INSERT INTO public.messages (conversation_id, sender_type, content_text) VALUES (%L, ''agent'', ''w'') RETURNING ''ok''', t.conv)),
        pg_temp.try(m.n, format('UPDATE public.messages SET status = status WHERE id = %L RETURNING ''ok''', t.id)),
        pg_temp.try(m.n, format('DELETE FROM public.messages WHERE id = %L RETURNING ''ok''', t.id)));
      IF got <> p THEN RAISE EXCEPTION 'WACRM_PERF_03 FAIL: % writes on %: % instead of %', m.n, t.tag, got, p; END IF;
    END LOOP;
  END LOOP;

  IF current_setting('perf03.optimized') = 'on' THEN
    p := (SELECT pg_get_expr(polqual, polrelid) FROM pg_policy WHERE polrelid = 'public.automation_logs'::regclass AND polname = 'automation_logs_select');
    IF p LIKE '%is_account_member%' THEN RAISE EXCEPTION 'WACRM_PERF_03 FAIL: automation_logs still calls a function per row: %', p; END IF;
    IF EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = 'public.messages'::regclass AND polcmd = '*') THEN
      RAISE EXCEPTION 'WACRM_PERF_03 FAIL: a FOR ALL policy still applies to message reads';
    END IF;
    IF (SELECT pg_get_expr(polqual, polrelid) FROM pg_policy WHERE polrelid = 'public.messages'::regclass AND polname = 'messages_select') LIKE '%conversation_operational_access%' THEN
      RAISE EXCEPTION 'WACRM_PERF_03 FAIL: message reads still call the access function';
    END IF;
  END IF;

  -- flag off: every member reads the whole account, still only its own account
  UPDATE order_integration_settings SET logistics_mvp_enabled = false WHERE account_id = acc;
  got := pg_temp.as_user('logistics', reads);
  IF got <> 'a,b,c,d' THEN RAISE EXCEPTION 'WACRM_PERF_03 FAIL: flag off, logistics reads %', got; END IF;
  got := pg_temp.as_user('other', reads);
  IF got <> 'x' THEN RAISE EXCEPTION 'WACRM_PERF_03 FAIL: flag off, other account reads %', got; END IF;
  RAISE NOTICE 'WACRM_PERF_03: ALL PASS';
END $$;
ROLLBACK;
