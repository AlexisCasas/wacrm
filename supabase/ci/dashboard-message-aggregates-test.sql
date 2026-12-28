-- The dashboard aggregates must count every message the caller can see (more than the 1000 rows PostgREST returns), pair responses the way
-- the dashboard did, group by the caller's local day and answer nothing about other accounts. Synthetic data, one transaction, rolled back.
BEGIN;
GRANT SELECT ON public.messages, public.conversations, public.profiles TO authenticated;

DO $$
DECLARE own uuid := gen_random_uuid(); oth uuid := gen_random_uuid(); acc uuid; b uuid; k uuid; conv uuid; other_conv uuid; got text;
  since constant timestamptz := '2030-03-01 00:00+00';
  series constant text := 'SELECT coalesce(string_agg(day || '':'' || incoming || ''/'' || outgoing, '','' ORDER BY day), ''-'') FROM public.dashboard_message_series($1, $2)';
  response constant text := 'SELECT coalesce(string_agg(day || '':'' || round(total_minutes::numeric, 2) || ''/'' || samples, '','' ORDER BY day), ''-'') FROM public.dashboard_response_time($1, $2)';
BEGIN
  INSERT INTO auth.users (id, email) VALUES (own, 'dash-o@example.invalid'), (oth, 'dash-x@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = own;
  SELECT account_id INTO b FROM profiles WHERE user_id = oth;
  INSERT INTO contacts (user_id, account_id, phone, name) VALUES (own, acc, '51840000001', 'n') RETURNING id INTO k;
  INSERT INTO conversations (user_id, account_id, contact_id) VALUES (own, acc, k) RETURNING id INTO conv;
  INSERT INTO contacts (user_id, account_id, phone, name) VALUES (oth, b, '51840000002', 'n') RETURNING id INTO k;
  INSERT INTO conversations (user_id, account_id, contact_id) VALUES (oth, b, k) RETURNING id INTO other_conv;

  -- 1500 bot messages before the turns below: a 1000-row read would never reach them.
  INSERT INTO messages (conversation_id, sender_type, content_text, created_at)
    SELECT conv, 'bot', 'x', since + interval '1 hour' + g * interval '1 second' FROM generate_series(1, 1500) g;
  INSERT INTO messages (conversation_id, sender_type, content_text, created_at)
    SELECT conv, v.s, 'x', v.t::timestamptz FROM (VALUES
      ('customer', '2030-02-28 23:59+00'),   -- before the window
      ('customer', '2030-03-02 04:00+00'),   -- 1 March in Lima, 2 March in UTC
      ('customer', '2030-03-02 04:05+00'),   -- still the same unanswered turn
      ('agent',    '2030-03-02 04:10+00'),   -- 10 minutes
      ('bot',      '2030-03-02 04:11+00'),
      ('customer', '2030-03-03 12:00+00'),
      ('bot',      '2030-03-03 12:30+00'),   -- 30 minutes
      ('customer', '2030-03-03 13:00+00')) v(s, t);  -- unanswered
  INSERT INTO messages (conversation_id, sender_type, content_text, created_at) VALUES (other_conv, 'customer', 'x', since + interval '2 days');

  PERFORM set_config('request.jwt.claims', json_build_object('sub', own, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', own::text, TRUE);
  SET LOCAL ROLE authenticated;
  EXECUTE series INTO got USING since, 'UTC';
  IF got <> '2030-03-01:0/1500,2030-03-02:2/2,2030-03-03:2/1' THEN RAISE EXCEPTION 'DASHBOARD_AGGREGATES FAIL: series UTC %', got; END IF;
  EXECUTE series INTO got USING since, 'America/Lima';
  IF got <> '2030-02-28:0/1500,2030-03-01:2/2,2030-03-03:2/1' THEN RAISE EXCEPTION 'DASHBOARD_AGGREGATES FAIL: series Lima %', got; END IF;
  EXECUTE response INTO got USING since, 'America/Lima';
  IF got <> '2030-03-01:10.00/1,2030-03-03:30.00/1' THEN RAISE EXCEPTION 'DASHBOARD_AGGREGATES FAIL: response %', got; END IF;
  RESET ROLE;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', oth, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', oth::text, TRUE);
  SET LOCAL ROLE authenticated;
  EXECUTE series INTO got USING since, 'UTC';
  IF got <> '2030-03-03:1/0' THEN RAISE EXCEPTION 'DASHBOARD_AGGREGATES FAIL: other account sees %', got; END IF;
  RESET ROLE;

  IF has_function_privilege('anon', 'public.dashboard_message_series(timestamptz, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.dashboard_response_time(timestamptz, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'DASHBOARD_AGGREGATES FAIL: anon may execute';
  END IF;
  RAISE NOTICE 'DASHBOARD_AGGREGATES: ALL PASS';
END $$;
ROLLBACK;
