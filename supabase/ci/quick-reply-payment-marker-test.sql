-- POST-FIX-02: quick_replies.mark_payment_pending. Run against a database with ALL migrations applied. One transaction ending in ROLLBACK; synthetic data only.
BEGIN;
CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','agent','foreign'] LOOP
    u := gen_random_uuid(); INSERT INTO auth.users (id, email) VALUES (u, 'qr-' || kk || '@example.invalid'); INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id = (SELECT v FROM ids WHERE k = 'agent');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  INSERT INTO quick_replies (id, account_id, user_id, title, kind, content_text) VALUES
    (gen_random_uuid(), acc, (SELECT v FROM ids WHERE k='owner'), 'plain', 'text', 'hola'),
    (gen_random_uuid(), acc, (SELECT v FROM ids WHERE k='owner'), 'inter', 'interactive', NULL);
END $$;
CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF; RAISE NOTICE 'PASS %', p_name; END $$;
CREATE FUNCTION pg_temp.browser_write(p_user text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_user); r text; n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; r := CASE WHEN n = 0 THEN 'ZERO' ELSE 'OK' END;
  EXCEPTION WHEN OTHERS THEN r := SQLSTATE; END;
  RESET ROLE; RETURN r;
END $$;
DO $$
DECLARE acc uuid := pg_temp.uid('acc'); own uuid := pg_temp.uid('owner'); plain uuid; inter uuid;
BEGIN
  SELECT id INTO plain FROM quick_replies WHERE account_id = acc AND title = 'plain';
  SELECT id INTO inter FROM quick_replies WHERE account_id = acc AND title = 'inter';
  PERFORM pg_temp.expect('default is false for every row', (SELECT count(*)::text FROM quick_replies WHERE account_id = acc AND mark_payment_pending), '0');
  PERFORM pg_temp.expect('column is NOT NULL default false',
    (SELECT (is_nullable = 'NO' AND column_default = 'false')::text FROM information_schema.columns WHERE table_schema='public' AND table_name='quick_replies' AND column_name='mark_payment_pending'), 'true');
  -- browser (an agent of the SAME account, RLS lets agents edit quick replies) cannot set or change the flag
  PERFORM pg_temp.expect('agent browser UPDATE of the flag is blocked', pg_temp.browser_write('agent', format('UPDATE public.quick_replies SET mark_payment_pending = true WHERE id = %L', plain)), '42501');
  PERFORM pg_temp.expect('agent browser INSERT with the flag is blocked', pg_temp.browser_write('agent',
    format('INSERT INTO public.quick_replies (account_id, user_id, title, kind, content_text, mark_payment_pending) VALUES (%L, %L, ''x'', ''text'', ''y'', true)', acc, pg_temp.uid('agent'))), '42501');
  PERFORM pg_temp.expect('agent can still edit the text of an unflagged quick reply', pg_temp.browser_write('agent', format('UPDATE public.quick_replies SET content_text = ''hola 2'' WHERE id = %L', plain)), 'OK');
  PERFORM pg_temp.expect('flag still false after the blocked attempts', (SELECT mark_payment_pending::text FROM quick_replies WHERE id = plain), 'false');
  -- server (service role / owner of the connection) can set it on a text reply, and only on text
  UPDATE public.quick_replies SET mark_payment_pending = true WHERE id = plain;
  PERFORM pg_temp.expect('server can set the flag on a text quick reply', (SELECT mark_payment_pending::text FROM quick_replies WHERE id = plain), 'true');
  BEGIN UPDATE public.quick_replies SET mark_payment_pending = true WHERE id = inter; RAISE EXCEPTION 'FAIL interactive flagged'; EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS interactive quick reply cannot carry the flag'; END;
  -- a flagged row: agent browser cannot flip it back either
  PERFORM pg_temp.expect('agent browser cannot clear the flag', pg_temp.browser_write('agent', format('UPDATE public.quick_replies SET mark_payment_pending = false WHERE id = %L', plain)), '42501');
  -- account isolation: foreign user sees none of it
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.uid('foreign'), 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.uid('foreign')::text, TRUE);
  SET LOCAL ROLE authenticated;
  PERFORM pg_temp.expect('foreign account sees no quick replies of this account', (SELECT count(*)::text FROM public.quick_replies WHERE account_id = acc), '0');
  RESET ROLE;
  RAISE NOTICE 'QUICK_REPLY_PAYMENT_MARKER_OK';
END $$;
ROLLBACK;
