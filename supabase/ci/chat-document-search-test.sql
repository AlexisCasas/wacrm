-- ROS-02 (migration 20270205000000). Disposable database only: everything runs in one transaction that is rolled back.
\set ON_ERROR_STOP on
BEGIN;

DO $qa$
DECLARE
  u uuid := gen_random_uuid(); u2 uuid := gen_random_uuid(); acct uuid; other uuid; ct uuid; cv uuid; n int; got text;
BEGIN
  -- extraction rules
  SELECT string_agg(doc_type || ':' || document, ',' ORDER BY document) INTO got
    FROM public.extract_chat_documents(E'Juan Perez\n01234567\n987654321\nChiclayo');
  ASSERT got = 'dni:01234567', 'lone line keeps the leading zero and ignores the mobile: ' || coalesce(got, 'null');
  SELECT string_agg(document, ',') INTO got FROM public.extract_chat_documents('mi DNI es 45678912 gracias');
  ASSERT got = '45678912', 'word DNI';
  SELECT string_agg(document, ',') INTO got FROM public.extract_chat_documents(E'D.N.I.\n45678913');
  ASSERT got = '45678913', 'D.N.I. with line break';
  SELECT string_agg(doc_type || ':' || document, ',') INTO got FROM public.extract_chat_documents('Carné de extranjería: 001234567');
  ASSERT got = 'ce:001234567', 'foreign card: ' || coalesce(got, 'null');
  SELECT string_agg(doc_type || ':' || document, ',') INTO got FROM public.extract_chat_documents('CE 002345678');
  ASSERT got = 'ce:002345678', 'CE abbreviation: ' || coalesce(got, 'null');
  SELECT count(*) INTO n FROM public.extract_chat_documents('mi numero es 987654321, yape 92999894, pedido 12345678901');
  ASSERT n = 0, 'loose numbers in a sentence are not documents';

  INSERT INTO auth.users(id, email) VALUES (u, 'ros02-qa@example.test'), (u2, 'ros02-qa2@example.test');
  SELECT account_id INTO acct FROM public.profiles WHERE user_id = u;
  SELECT account_id INTO other FROM public.profiles WHERE user_id = u2;
  INSERT INTO public.contacts(account_id, user_id, phone, name) VALUES (acct, u, '+51900000021', 'qa') RETURNING id INTO ct;
  INSERT INTO public.conversations(account_id, user_id, contact_id) VALUES (acct, u, ct) RETURNING id INTO cv;

  -- disabled by default: nothing stored, nobody may search
  INSERT INTO public.messages(conversation_id, sender_type, content_type, content_text) VALUES (cv, 'customer', 'text', '11111111');
  SELECT count(*) INTO n FROM public.contact_chat_documents;
  ASSERT n = 0, 'off without settings';
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  ASSERT NOT public.can_search_chat_documents(acct), 'owner cannot search while off';

  INSERT INTO public.chat_document_search_settings(account_id, enabled) VALUES (acct, true);
  INSERT INTO public.messages(conversation_id, sender_type, content_type, content_text) VALUES (cv, 'customer', 'text', 'DNI 22222222');
  INSERT INTO public.messages(conversation_id, sender_type, content_type, content_text) VALUES (cv, 'agent', 'text', 'DNI 33333333');
  SELECT string_agg(document, ',') INTO got FROM public.contact_chat_documents;
  ASSERT got = '22222222', 'only customer messages are captured: ' || coalesce(got, 'null');

  n := public.backfill_chat_documents(acct, now() - interval '1 day', now() + interval '1 day');
  ASSERT n = 1, 'history adds only the earlier message';
  n := public.backfill_chat_documents(acct, now() - interval '1 day', now() + interval '1 day');
  ASSERT n = 0, 'history is repeatable';
  ASSERT public.backfill_chat_documents(other, now() - interval '1 day', now() + interval '1 day') = 0, 'other account is off';

  SELECT count(*) INTO n FROM public.search_chat_documents(acct, '22222222');
  ASSERT n = 1, 'owner finds the conversation';
  SELECT count(*) INTO n FROM public.search_chat_documents(acct, '2222222');
  ASSERT n = 0, 'exact match only';

  PERFORM set_config('request.jwt.claims', json_build_object('sub', u2, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM * FROM public.search_chat_documents(acct, '22222222');
    RAISE EXCEPTION 'other account allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- an agent of the same account without an operational role is refused
  UPDATE public.profiles SET account_id = acct, account_role = 'agent' WHERE user_id = u2;
  ASSERT NOT public.can_search_chat_documents(acct), 'plain agent refused';

  DELETE FROM public.contacts WHERE id = ct;
  SELECT count(*) INTO n FROM public.contact_chat_documents;
  ASSERT n = 0, 'documents leave with the contact';

  ASSERT NOT has_table_privilege('authenticated', 'public.contact_chat_documents', 'SELECT'), 'table is not readable';
  ASSERT NOT has_function_privilege('authenticated', 'public.backfill_chat_documents(uuid,timestamptz,timestamptz)', 'EXECUTE'), 'backfill is operator only';
  RAISE NOTICE 'ROS02_SQL: ALL PASS';
END;
$qa$;
ROLLBACK;
