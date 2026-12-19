-- What the webhook leases do when a Flow pass outlives them. Real functions, synthetic rows, rolled back. Time is moved by rewriting
-- lease_until, never by sleeping.
BEGIN;
CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FLOW_PASS_LEASE FAIL [%]: got % want %', label, got, want; END IF;
END $$;

DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; ct uuid := gen_random_uuid(); fl uuid := gen_random_uuid(); t1 uuid; t2 uuid; o text; ev uuid; tok uuid;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'lease@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES (fl, u, acc, 'lease', 'draft', 'manual');
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (ct, u, acc, '+10000000042', 'lease');

  PERFORM inbound_dispatch_begin(acc, 'w1', false, false);
  SELECT outcome, token INTO o, t1 FROM inbound_dispatch_claim(acc, 'w1');
  PERFORM pg_temp.expect('first claim', o, 'claimed');
  PERFORM inbound_dispatch_step(acc, 'w1', t1, 'flows', 'started');
  PERFORM pg_temp.expect('live claim is exclusive', (SELECT outcome FROM inbound_dispatch_claim(acc, 'w1')), 'busy');

  -- renewal (what the heartbeat does) pushes an almost expired claim forward again
  UPDATE inbound_dispatch_ledger SET lease_until = now() + interval '1 second' WHERE account_id = acc AND wamid = 'w1';
  PERFORM pg_temp.expect('renewal accepted', inbound_dispatch_step(acc, 'w1', t1, 'flows', 'started')::text, 'true');
  PERFORM pg_temp.expect('renewed for 180 s', (SELECT (lease_until = now() + interval '180 seconds')::text FROM inbound_dispatch_ledger WHERE account_id = acc AND wamid = 'w1'), 'true');

  -- expiry with NOBODY else claiming harms nothing: the owner still records its step
  UPDATE inbound_dispatch_ledger SET lease_until = now() - interval '1 second' WHERE account_id = acc AND wamid = 'w1';
  PERFORM pg_temp.expect('expired but unclaimed: owner still writes', inbound_dispatch_step(acc, 'w1', t1, 'flows', 'started')::text, 'true');

  -- expiry AND a retry (the case renewal prevents): the row is taken over and the slow worker is fenced off
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status) VALUES (fl, u, acc, ct, 'active');
  UPDATE inbound_dispatch_ledger SET lease_until = now() - interval '1 second' WHERE account_id = acc AND wamid = 'w1';
  SELECT outcome, token INTO o, t2 FROM inbound_dispatch_claim(acc, 'w1');
  PERFORM pg_temp.expect('taken over', o, 'claimed');
  PERFORM pg_temp.expect('old owner fenced', inbound_dispatch_step(acc, 'w1', t1, 'flows', 'done')::text, 'false');
  -- the retry (and the retry after a restart) finds a trace of the run, so it does not run the Flow again
  PERFORM pg_temp.expect('a started Flow step leaves a trace', inbound_dispatch_has_trace(acc, 'w1', ct, 'flows')::text, 'true');
  PERFORM inbound_dispatch_step(acc, 'w1', t2, 'flows', 'reconcile');
  PERFORM pg_temp.expect('parked for review, never re-run', inbound_dispatch_finish(acc, 'w1', t2), 'needs_reconciliation');

  -- the inbox claim is NOT renewed: a pass longer than 180 s cannot confirm it, so the event is retried ...
  ev := whatsapp_webhook_inbox_enqueue(repeat('a', 64), '{"entry":[]}'::jsonb);
  SELECT c.token INTO tok FROM whatsapp_webhook_inbox_claim(1, ev) c;
  UPDATE whatsapp_webhook_inbox SET lease_until = now() - interval '1 second' WHERE id = ev;
  PERFORM pg_temp.expect('late completion refused', whatsapp_webhook_inbox_complete(ev, tok)::text, 'false');
  PERFORM pg_temp.expect('the failure is recorded', whatsapp_webhook_inbox_fail(ev, tok, 'processing_failed')::text, 'true');
  PERFORM pg_temp.expect('and the event is pending again', (SELECT state FROM whatsapp_webhook_inbox WHERE id = ev), 'pending');
  -- ... and the retry of a message whose ledger is complete does nothing
  PERFORM inbound_dispatch_begin(acc, 'w2', false, false);
  SELECT token INTO t1 FROM inbound_dispatch_claim(acc, 'w2');
  PERFORM inbound_dispatch_finish(acc, 'w2', t1);
  PERFORM pg_temp.expect('retry after completion', (SELECT outcome FROM inbound_dispatch_claim(acc, 'w2')), 'completed');
  RAISE NOTICE 'FLOW_PASS_LEASE_SQL: ALL PASS';
END $$;
ROLLBACK;
