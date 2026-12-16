-- ROS-09A (migration 20270204000000). Disposable database only: everything runs in one transaction that is rolled back.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE q (k text PRIMARY KEY, v uuid) ON COMMIT DROP;

DO $qa$
DECLARE
  u uuid := gen_random_uuid(); acct uuid; ct uuid; cv uuid; ficha uuid; cusco uuid; piura uuid; src uuid; req uuid; got uuid; st text; rs text; n int;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (u, 'ros09a-qa@example.test');
  SELECT id INTO acct FROM public.accounts WHERE owner_user_id = u;
  IF acct IS NULL THEN
    INSERT INTO public.accounts(name, owner_user_id) VALUES ('ros09a-qa', u) RETURNING id INTO acct;
  END IF;
  INSERT INTO public.contacts(account_id, user_id, phone, name) VALUES (acct, u, '+51900000001', 'qa') RETURNING id INTO ct;
  INSERT INTO public.conversations(account_id, user_id, contact_id) VALUES (acct, u, ct) RETURNING id INTO cv;
  INSERT INTO public.flows(account_id, user_id, name, status, trigger_type) VALUES (acct, u, 'qa-ficha', 'active', 'keyword') RETURNING id INTO ficha;
  INSERT INTO public.flows(account_id, user_id, name, status, trigger_type) VALUES (acct, u, 'qa-cusco', 'active', 'keyword') RETURNING id INTO cusco;
  INSERT INTO public.flows(account_id, user_id, name, status, trigger_type) VALUES (acct, u, 'qa-piura', 'active', 'keyword') RETURNING id INTO piura;
  INSERT INTO public.flow_deferred_destination_settings(account_id, enabled, product_field_id, destination_field_id)
    VALUES (acct, true, gen_random_uuid(), gen_random_uuid());
  INSERT INTO q VALUES ('acct', acct), ('ct', ct), ('cv', cv), ('cusco', cusco), ('ficha', ficha);

  -- helper state: one product run, reset between cases
  INSERT INTO public.flow_runs(flow_id, account_id, user_id, contact_id, conversation_id, status) VALUES (ficha, acct, u, ct, cv, 'active') RETURNING id INTO src;
  INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id)
    VALUES (acct, ct, cv, src, 'wamid.1', cusco) RETURNING id INTO req;

  SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
  ASSERT n = 0, 'nothing is served while the product flow is active';
  SELECT status INTO st FROM public.flow_deferred_destinations WHERE id = req;
  ASSERT st = 'pending', 'request stays pending';

  BEGIN
    INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id)
      VALUES (acct, ct, cv, src, 'wamid.1', piura);
    RAISE EXCEPTION 'duplicate message accepted';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  UPDATE public.flow_runs SET status = 'completed', end_reason = 'end_node', ended_at = now() WHERE id = src;
  SELECT c.id INTO got FROM public.flow_deferred_destination_claim(acct, ct) c;
  ASSERT got = req, 'served after completion';
  SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
  ASSERT n = 0, 'a claimed request is not handed out twice';

  -- abandoned claim without a run row: nothing was sent, so it is retried
  UPDATE public.flow_deferred_destinations SET claimed_at = now() - interval '3 minutes' WHERE id = req;
  SELECT c.id INTO got FROM public.flow_deferred_destination_claim(acct, ct) c;
  ASSERT got = req, 'abandoned claim without a run is retried';

  -- abandoned claim WITH a run row: reconciled as started, never sent again
  INSERT INTO public.flow_runs(flow_id, account_id, user_id, contact_id, conversation_id, status, vars)
    VALUES (cusco, acct, u, ct, cv, 'failed', jsonb_build_object('deferred_destination_id', req));
  UPDATE public.flow_deferred_destinations SET claimed_at = now() - interval '3 minutes' WHERE id = req;
  SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
  ASSERT n = 0, 'no resend when a run exists';
  SELECT status INTO st FROM public.flow_deferred_destinations WHERE id = req;
  ASSERT st = 'started', 'reconciled as started';
  BEGIN
    INSERT INTO public.flow_runs(flow_id, account_id, user_id, contact_id, conversation_id, status, vars)
      VALUES (cusco, acct, u, ct, cv, 'completed', jsonb_build_object('deferred_destination_id', req));
    RAISE EXCEPTION 'second run for one request accepted';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- every closing gate, each from a clean request
  FOREACH rs IN ARRAY ARRAY['source_not_completed','expired','contact_blocked','paused','order_confirmed','agent_replied','target_inactive','disabled'] LOOP
    DELETE FROM public.flow_deferred_destinations WHERE account_id = acct;
    DELETE FROM public.flow_runs WHERE account_id = acct;
    DELETE FROM public.messages WHERE conversation_id = cv;
    DELETE FROM public.contact_automation_settings WHERE contact_id = ct;
    UPDATE public.contacts SET blocked = false WHERE id = ct;
    UPDATE public.flows SET status = 'active' WHERE id = cusco;
    UPDATE public.flow_deferred_destination_settings SET enabled = true WHERE account_id = acct;
    INSERT INTO public.flow_runs(flow_id, account_id, user_id, contact_id, conversation_id, status, end_reason, ended_at)
      VALUES (ficha, acct, u, ct, cv, 'completed', 'end_node', now()) RETURNING id INTO src;
    INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id)
      VALUES (acct, ct, cv, src, 'wamid.' || rs, cusco) RETURNING id INTO req;
    IF rs = 'source_not_completed' THEN UPDATE public.flow_runs SET status = 'failed', end_reason = 'send_text_failed' WHERE id = src;
    ELSIF rs = 'expired' THEN UPDATE public.flow_deferred_destinations SET created_at = now() - interval '1 hour' WHERE id = req;
    ELSIF rs = 'contact_blocked' THEN UPDATE public.contacts SET blocked = true WHERE id = ct;
    ELSIF rs = 'paused' THEN INSERT INTO public.contact_automation_settings(contact_id, account_id, keyword_automations_paused) VALUES (ct, acct, true);
    ELSIF rs = 'order_confirmed' THEN INSERT INTO public.contact_automation_settings(contact_id, account_id, order_stop_at) VALUES (ct, acct, now());
    ELSIF rs = 'agent_replied' THEN INSERT INTO public.messages(conversation_id, sender_type, content_type, content_text) VALUES (cv, 'agent', 'text', 'qa');
    ELSIF rs = 'target_inactive' THEN UPDATE public.flows SET status = 'draft' WHERE id = cusco;
    ELSE UPDATE public.flow_deferred_destination_settings SET enabled = false WHERE account_id = acct;
    END IF;
    SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
    ASSERT n = 0, 'gate must not serve: ' || rs;
    ASSERT (SELECT status = 'skipped' AND reason = rs FROM public.flow_deferred_destinations WHERE id = req), 'gate reason: ' || rs;
  END LOOP;

  -- several destinations: the LAST one sent wins (message time, not the order they were recorded), and waiting while a run is active
  DELETE FROM public.flow_deferred_destinations WHERE account_id = acct;
  DELETE FROM public.flow_runs WHERE account_id = acct;
  DELETE FROM public.messages WHERE conversation_id = cv;
  UPDATE public.flow_deferred_destination_settings SET enabled = true WHERE account_id = acct;
  INSERT INTO public.flow_runs(flow_id, account_id, user_id, contact_id, conversation_id, status, end_reason)
    VALUES (ficha, acct, u, ct, cv, 'completed', 'end_node') RETURNING id INTO src;
  INSERT INTO public.messages(conversation_id, sender_type, content_type, content_text, message_id, created_at)
    VALUES (cv, 'customer', 'text', 'qa', 'wamid.a', now() - interval '2 seconds'), (cv, 'customer', 'text', 'qa', 'wamid.b', now() - interval '5 seconds');
  INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id, created_at)
    VALUES (acct, ct, cv, src, 'wamid.a', piura, now() - interval '1 second'), (acct, ct, cv, src, 'wamid.b', cusco, now());
  INSERT INTO public.flow_runs(flow_id, account_id, user_id, contact_id, conversation_id, status) VALUES (ficha, acct, u, ct, cv, 'active');
  SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
  ASSERT n = 0, 'waits while a run is active';
  UPDATE public.flow_runs SET status = 'completed', end_reason = 'end_node' WHERE account_id = acct AND status = 'active';
  SELECT c.target_flow_id INTO got FROM public.flow_deferred_destination_claim(acct, ct) c;
  ASSERT got = piura, 'the last destination sent is served';
  ASSERT (SELECT status = 'skipped' AND reason = 'superseded' FROM public.flow_deferred_destinations WHERE account_id = acct AND source_message_id = 'wamid.b'), 'earlier one superseded';

  -- a request that turns up after one was already taken for that product flow is not served as a second one
  INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id)
    VALUES (acct, ct, cv, src, 'wamid.late', cusco);
  SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
  ASSERT n = 0 AND (SELECT reason = 'already_served' FROM public.flow_deferred_destinations WHERE account_id = acct AND source_message_id = 'wamid.late'), 'one destination per product flow';

  -- if the last one is refused, an earlier one is not served in its place
  DELETE FROM public.flow_deferred_destinations WHERE account_id = acct;
  UPDATE public.flows SET status = 'draft' WHERE id = piura;
  INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id, created_at)
    VALUES (acct, ct, cv, src, 'wamid.c', cusco, now() - interval '2 seconds'), (acct, ct, cv, src, 'wamid.d', piura, now());
  SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
  ASSERT n = 0 AND (SELECT count(*) = 2 FROM public.flow_deferred_destinations WHERE account_id = acct AND status = 'skipped' AND reason IN ('superseded', 'target_inactive')), 'no fallback to an earlier destination';
  UPDATE public.flows SET status = 'active' WHERE id = piura;

  -- the same destination repeated: served once
  DELETE FROM public.flow_deferred_destinations WHERE account_id = acct;
  INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id, created_at)
    VALUES (acct, ct, cv, src, 'wamid.e', cusco, now() - interval '2 seconds'), (acct, ct, cv, src, 'wamid.f', cusco, now());
  SELECT count(*) INTO n FROM public.flow_deferred_destination_claim(acct, ct);
  ASSERT n = 1 AND (SELECT count(*) = 1 FROM public.flow_deferred_destinations WHERE account_id = acct AND status = 'skipped' AND reason = 'duplicate'), 'same destination served once';

  ASSERT NOT has_table_privilege('authenticated', 'public.flow_deferred_destinations', 'SELECT'), 'queue is not readable from the browser';
  ASSERT NOT has_function_privilege('authenticated', 'public.flow_deferred_destination_claim(uuid,uuid)', 'EXECUTE'), 'claim is service-only';
  RAISE NOTICE 'ROS09A_SQL: ALL PASS';
END $qa$;

ROLLBACK;
