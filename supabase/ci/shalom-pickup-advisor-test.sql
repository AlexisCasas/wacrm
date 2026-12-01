-- Behaviour test for 20261212000000_shalom_pickup_advisor_notice (Fase 3 · F3-02B). Run from the repository root against a database with ALL
-- migrations applied:   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/shalom-pickup-advisor-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only, explicit clock. Arrival D = 2026-07-02; D+15 = 07-17; D+16 = 07-18 (Lima).
\set ON_ERROR_STOP on
-- what `authenticated` holds before the test, to prove below that the grant of the transaction does not survive it
SELECT has_table_privilege('authenticated', 'public.notifications', 'SELECT') AS grant_before \gset
BEGIN;

-- The application reads notifications with the user's session and relies on the project's default privileges for SELECT, which this CI stack does
-- not grant. Given here ONLY inside this transaction (it ends in ROLLBACK); row-level security stays on and decides who sees each row.
GRANT SELECT ON public.notifications TO authenticated;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','comm2','gone','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'adv-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  -- the account first, the operational area in a later statement (a move clears it)
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'), pg_temp.uid('comm2'), pg_temp.uid('gone'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id IN (pg_temp.uid('comm'), pg_temp.uid('comm2'), pg_temp.uid('gone'));
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
END $$;

-- An order with its advisor (NULL = none), a recognisable name, phone and DNI, and a registered guide.
CREATE FUNCTION pg_temp.mk_order(p_key text, p_seller text, p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid(); v_name text := 'Seller';
BEGIN
  IF p_seller IS NOT NULL THEN
    SELECT c.name INTO v_name FROM order_seller_candidates(pg_temp.uid(p_acc)) c WHERE c.user_id = pg_temp.uid(p_seller);
  END IF;
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid(p_user), pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'ADV ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid(p_user), pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, dni, phone, product, quantity, price, destination, seller_name, seller_user_id, confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'Cliente ' || p_key, '44556677', '900000000', 'Prod', 1, 10, 'Lima', v_name,
            CASE WHEN p_seller IS NOT NULL THEN pg_temp.uid(p_seller) END, 'Seller', 'ADV-' || p_key, 'held', '2026-06-01T00:00:00Z');
  INSERT INTO ids VALUES (p_key, v_order);
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
    VALUES (v_order, pg_temp.uid(p_acc), '12345678', 'AB12', pg_temp.uid(p_user));
END $$;

-- One Shalom answer through the REAL function of the poller. p_fecha is the text Shalom sent, p_dest what the application parsed.
CREATE FUNCTION pg_temp.poll(p_key text, p_at timestamptz, p_status text, p_dest timestamptz DEFAULT NULL, p_fecha text DEFAULT NULL, p_acc text DEFAULT 'acc')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE j jsonb; v_version int;
BEGIN
  SELECT identifier_version INTO v_version FROM order_shipments WHERE order_id = pg_temp.uid(p_key);
  j := public.apply_shipment_poll(pg_temp.uid(p_acc), pg_temp.uid(p_key), NULL, v_version, p_at, p_at, 'cron', 'ok', 200, 10, p_status,
         CASE WHEN p_fecha IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('destino_fecha', p_fecha) END, 'h', p_dest, NULL, FALSE, NULL, p_at);
  IF (j->>'applied') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL fixture: poll of % not applied: %', p_key, j; END IF;
END $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

CREATE FUNCTION pg_temp.svc(p_sql text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  SET LOCAL ROLE service_role;
  BEGIN
    EXECUTE p_sql INTO r;
  EXCEPTION WHEN OTHERS THEN
    r := jsonb_build_object('err', SQLSTATE || ':' || SQLERRM);
  END;
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.run(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_caller); r text;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    EXECUTE p_sql INTO r;
  EXCEPTION WHEN OTHERS THEN
    r := 'ERR:' || SQLSTATE;
  END;
  RESET ROLE;
  RETURN r;
END $$;

-- Everything a run may only READ, including every channel that could reach a customer, and the notifications of every other kind.
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_financials x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_logistics x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_alerts x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_voucher_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_customer_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM conversations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM logistics_incidents x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x WHERE x.type <> 'shalom_pickup_advisor')))
$$;

-- One run as the backend; fails the test if anything but its own evidence and advisor notices changed.
CREATE FUNCTION pg_temp.go(p_now timestamptz, p_limit int DEFAULT 100, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.run_shalom_pickup_advisor_notices(%L,%s,%L)', pg_temp.uid(p_acc), p_limit, p_now));
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: the run changed something it may only read'; END IF;
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j->>'err', ':', 1); END IF;
  IF (j->>'ok') = 'false' THEN RETURN 'no:' || (j->>'reason'); END IF;
  RETURN format('sent=%s skipped=%s more=%s', j->>'sent', j->>'skipped', j->>'has_more');
END $$;

CREATE FUNCTION pg_temp.notices() RETURNS text LANGUAGE sql AS $$
  SELECT count(*)::text FROM notifications WHERE type = 'shalom_pickup_advisor'
$$;
CREATE FUNCTION pg_temp.evidence() RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(m.k || ':' || n.status || COALESCE(':' || n.skip_reason, ''), ',' ORDER BY m.k, n.status)
    FROM shalom_pickup_advisor_notices n JOIN ids m ON m.v = n.order_id WHERE n.account_id = pg_temp.uid('acc')
$$;

DO $$
DECLARE k text; r jsonb; v_first text; v_n notifications%ROWTYPE;
  v_all text[] := ARRAY['o_ok','o_picked','o_cancel','o_baddate','o_observed','o_guide','o_noseller','o_moved','o_logiseller','o_stale'];
BEGIN
  PERFORM pg_temp.mk_order('o_ok', 'comm');
  PERFORM pg_temp.mk_order('o_picked', 'comm');
  PERFORM pg_temp.mk_order('o_cancel', 'comm');
  PERFORM pg_temp.mk_order('o_baddate', 'comm');
  PERFORM pg_temp.mk_order('o_observed', 'comm');
  PERFORM pg_temp.mk_order('o_guide', 'comm');
  PERFORM pg_temp.mk_order('o_noseller', NULL);
  PERFORM pg_temp.mk_order('o_moved', 'gone');
  PERFORM pg_temp.mk_order('o_logiseller', 'logi');
  PERFORM pg_temp.mk_order('o_stale', 'comm');
  PERFORM pg_temp.mk_order('o_b', 'foreign', 'accb', 'foreign');

  FOREACH k IN ARRAY ARRAY['o_ok','o_picked','o_cancel','o_guide','o_noseller','o_moved','o_logiseller','o_stale'] LOOP
    PERFORM pg_temp.poll(k, '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z', '2026-07-02T15:00:00Z');
  END LOOP;
  PERFORM pg_temp.poll('o_baddate', '2026-07-02T15:00:00Z', 'at_destination', '2026-05-07T00:00:00Z', '05/07/2026');
  PERFORM pg_temp.poll('o_observed', '2026-07-02T15:00:00Z', 'at_destination');
  PERFORM pg_temp.poll('o_b', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z', '2026-07-02T15:00:00Z', 'accb');
  -- the advisor of o_moved leaves the account after the order was confirmed
  UPDATE profiles SET account_id = pg_temp.uid('accb') WHERE user_id = pg_temp.uid('gone');

  -- ---------------- off by default ----------------
  PERFORM pg_temp.expect('no settings: nothing runs', pg_temp.go('2026-07-18T14:00:00Z'), 'no:disabled');
  INSERT INTO shalom_pickup_advisor_settings (account_id) VALUES (pg_temp.uid('acc'));
  PERFORM pg_temp.expect('switched off by default', pg_temp.go('2026-07-18T14:00:00Z'), 'no:disabled');
  UPDATE shalom_pickup_advisor_settings SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('the history window must be chosen', pg_temp.go('2026-07-18T14:00:00Z'), 'no:notify_from_required');
  UPDATE shalom_pickup_advisor_settings SET notify_from = '2026-07-01T00:00:00Z' WHERE account_id = pg_temp.uid('acc');
  UPDATE order_shipment_settings SET shalom_tracking_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('Shalom tracking off: source disabled', pg_temp.go('2026-07-18T14:00:00Z'), 'no:source_disabled');
  UPDATE order_shipment_settings SET shalom_tracking_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('the limit is bounded', pg_temp.go('2026-07-18T14:00:00Z', 0), 'ERR:22023');
  PERFORM pg_temp.expect('nothing written so far', pg_temp.notices(), '0');

  -- ---------------- day 15 ----------------
  PERFORM public.evaluate_destination_alerts('2026-07-17T17:00:00Z', 15);
  FOREACH k IN ARRAY v_all LOOP
    PERFORM pg_temp.poll(k, '2026-07-17T17:30:00Z', 'at_destination');
  END LOOP;
  PERFORM pg_temp.expect('D+15: no notice', pg_temp.go('2026-07-17T18:00:00Z'), 'sent=0 skipped=0 more=false');

  -- ---------------- day 16 ----------------
  FOREACH k IN ARRAY ARRAY['o_ok','o_cancel','o_baddate','o_observed','o_guide','o_noseller','o_moved','o_logiseller'] LOOP
    PERFORM pg_temp.poll(k, '2026-07-18T13:00:00Z', 'at_destination');
  END LOOP;
  PERFORM pg_temp.poll('o_picked', '2026-07-18T13:00:00Z', 'delivered');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel'), 'synthetic', pg_temp.uid('sup'), 'synthetic', 0, FALSE);
  r := public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_guide'), '87654321', 'ZZ99', NULL, '2026-07-18T13:10:00Z');
  PERFORM pg_temp.poll('o_guide', '2026-07-18T13:20:00Z', 'at_destination', '2026-07-02T15:00:00Z', '2026-07-02T15:00:00Z');

  -- a failure while writing the notification leaves nothing behind
  ALTER TABLE notifications ADD CONSTRAINT tmp_refuse_advisor CHECK (type <> 'shalom_pickup_advisor') NOT VALID;
  PERFORM pg_temp.expect('the write fails: the run fails', pg_temp.go('2026-07-18T14:00:00Z'), 'ERR:23514');
  PERFORM pg_temp.expect('no evidence of a notice that was not written', (SELECT count(*)::text FROM shalom_pickup_advisor_notices WHERE account_id = pg_temp.uid('acc')), '0');
  ALTER TABLE notifications DROP CONSTRAINT tmp_refuse_advisor;

  v_first := pg_temp.go('2026-07-18T14:00:00Z', 1);
  PERFORM pg_temp.expect('a bounded run says there is more', right(v_first, 9), 'more=true');
  PERFORM pg_temp.expect('the retry writes the rest', (pg_temp.go('2026-07-18T14:00:00Z') LIKE '%more=false')::text, 'true');
  PERFORM pg_temp.expect('one notice and three reasons', pg_temp.evidence(), 'o_logiseller:skipped:not_commercial,o_moved:skipped:not_member,o_noseller:skipped:no_advisor,o_ok:sent');
  PERFORM pg_temp.expect('exactly one notification', pg_temp.notices(), '1');
  PERFORM pg_temp.expect('repeated run: nothing new', pg_temp.go('2026-07-18T14:00:00Z'), 'sent=0 skipped=0 more=false');
  PERFORM pg_temp.expect('later run: still nothing new', pg_temp.go('2026-07-25T14:00:00Z'), 'sent=0 skipped=0 more=false');
  PERFORM pg_temp.expect('still one notification', pg_temp.notices(), '1');

  -- ---------------- what was written ----------------
  SELECT * INTO v_n FROM notifications WHERE type = 'shalom_pickup_advisor';
  PERFORM pg_temp.expect('to the advisor, in the account', (v_n.user_id = pg_temp.uid('comm') AND v_n.account_id = pg_temp.uid('acc'))::text, 'true');
  PERFORM pg_temp.expect('with no link and no actor', (v_n.conversation_id IS NULL AND v_n.contact_id IS NULL AND v_n.order_id IS NULL AND v_n.actor_user_id IS NULL)::text, 'true');
  PERFORM pg_temp.expect('text: customer name and arrival day', v_n.body, 'El pedido de Cliente o_ok llegó a la agencia el 02/07/2026 y sigue sin recoger. Coordina con Logística.');
  PERFORM pg_temp.expect('no phone, DNI or guide in the text', ((v_n.title || v_n.body) !~ '900000000|44556677|12345678|AB12')::text, 'true');
  PERFORM pg_temp.expect('evidence links the notification and the event',
    (SELECT (n.notification_id = v_n.id AND n.recipient_user_id = v_n.user_id AND n.event_key LIKE 'no_pickup_d16:' || pg_temp.uid('o_ok') || ':%' AND n.due_date = '2026-07-18')::text
       FROM shalom_pickup_advisor_notices n WHERE n.status = 'sent' AND n.account_id = pg_temp.uid('acc')), 'true');
  BEGIN
    INSERT INTO shalom_pickup_advisor_notices (account_id, order_id, event_key, status, recipient_user_id, notification_id, arrival_date, due_date, guide_masked)
      SELECT account_id, order_id, event_key, 'sent', recipient_user_id, gen_random_uuid(), arrival_date, due_date, guide_masked
        FROM shalom_pickup_advisor_notices WHERE status = 'sent' AND account_id = pg_temp.uid('acc');
    PERFORM pg_temp.expect('the database refuses a second notice for the same event and recipient', 'inserted', 'refused');
  EXCEPTION WHEN unique_violation THEN
    PERFORM pg_temp.expect('the database refuses a second notice for the same event and recipient', 'refused', 'refused');
  END;
  BEGIN
    INSERT INTO notifications (account_id, user_id, type, order_id, title) VALUES (pg_temp.uid('acc'), pg_temp.uid('comm'), 'shalom_pickup_advisor', pg_temp.uid('o_ok'), 'x');
    PERFORM pg_temp.expect('an advisor notice with a link', 'inserted', 'refused');
  EXCEPTION WHEN check_violation THEN
    PERFORM pg_temp.expect('an advisor notice with a link', 'refused', 'refused');
  END;
  BEGIN
    UPDATE shalom_pickup_advisor_notices SET due_date = '2026-01-01' WHERE account_id = pg_temp.uid('acc');
    PERFORM pg_temp.expect('the evidence is append-only', 'updated', 'refused');
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.expect('the evidence is append-only', 'refused', 'refused');
  END;

  -- ---------------- permissions: the commercial area gains nothing ----------------
  PERFORM pg_temp.expect('the advisor reads their notification', pg_temp.run('comm', 'select count(*) from notifications where type = ''shalom_pickup_advisor'''), '1');
  PERFORM pg_temp.expect('nobody else reads it', pg_temp.run('logi', 'select count(*) from notifications where type = ''shalom_pickup_advisor'''), '0');
  PERFORM pg_temp.expect('the supervisor does not read it', pg_temp.run('sup', 'select count(*) from notifications where type = ''shalom_pickup_advisor'''), '0');
  PERFORM pg_temp.expect('another advisor of the account does not read it', pg_temp.run('comm2', 'select count(*) from notifications where type = ''shalom_pickup_advisor'''), '0');
  PERFORM pg_temp.expect('a user of another account does not read it', pg_temp.run('foreign', 'select count(*) from notifications where type = ''shalom_pickup_advisor'''), '0');
  PERFORM pg_temp.expect('row-level security is on', (SELECT relrowsecurity::text FROM pg_class WHERE oid = 'public.notifications'::regclass), 'true');
  PERFORM pg_temp.expect('and the user role cannot bypass it', (SELECT rolbypassrls::text FROM pg_roles WHERE rolname = 'authenticated'), 'false');
  -- no INSERT or DELETE policy exists: with RLS on, those are refused whatever table privileges a project grants
  PERFORM pg_temp.expect('the only policies are read own and mark own', (SELECT string_agg(cmd, ',' ORDER BY cmd) FROM pg_policies WHERE schemaname = 'public' AND tablename = 'notifications'), 'SELECT,UPDATE');
  PERFORM pg_temp.expect('a user cannot insert a notification', pg_temp.run('comm', format('insert into notifications (account_id, user_id, type, title) values (%L, %L, ''conversation_assigned'', ''forged'') returning 1', pg_temp.uid('acc'), pg_temp.uid('comm'))), 'ERR:42501');
  PERFORM pg_temp.expect('nothing was inserted', (SELECT count(*)::text FROM notifications WHERE title = 'forged'), '0');
  PERFORM pg_temp.expect('not even the recipient rewrites the text', pg_temp.run('comm', 'update notifications set title = ''changed'' where type = ''shalom_pickup_advisor'' returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('another user cannot mark it read', COALESCE(pg_temp.run('sup', 'update notifications set read_at = now() where type = ''shalom_pickup_advisor'' returning 1'), 'no row'), 'no row');
  PERFORM pg_temp.expect('it is still unread', (SELECT (read_at IS NULL)::text FROM notifications WHERE type = 'shalom_pickup_advisor'), 'true');
  PERFORM pg_temp.run('comm', 'delete from notifications where type = ''shalom_pickup_advisor'' returning 1');
  PERFORM pg_temp.expect('not even the recipient deletes it', pg_temp.notices(), '1');
  PERFORM pg_temp.expect('the recipient marks it read', pg_temp.run('comm', 'update notifications set read_at = now() where type = ''shalom_pickup_advisor'' returning 1'), '1');
  PERFORM pg_temp.expect('the advisor cannot run the privileged function', pg_temp.run('comm', format('select public.run_shalom_pickup_advisor_notices(%L)', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('the advisor reads no evidence', pg_temp.run('comm', 'select count(*) from shalom_pickup_advisor_notices'), '0');
  PERFORM pg_temp.expect('no shipment access', pg_temp.run('comm', format('select public.order_shipments_access(%L)::text', pg_temp.uid('acc'))), 'false');
  PERFORM pg_temp.expect('no incident inbox access', pg_temp.run('comm', format('select public.logistics_incidents_access(%L)::text', pg_temp.uid('acc'))), 'false');
  PERFORM pg_temp.expect('no shipment row visible', pg_temp.run('comm', 'select count(*) from order_shipments'), '0');
  PERFORM pg_temp.expect('logistics reads the evidence', pg_temp.run('logi', 'select count(*) from shalom_pickup_advisor_notices'), '4');
  PERFORM pg_temp.expect('a user cannot run it', pg_temp.run('sup', format('select public.run_shalom_pickup_advisor_notices(%L)', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot switch it on', pg_temp.run('sup', 'update shalom_pickup_advisor_settings set enabled = true returning 1'), 'ERR:42501');

  -- ---------------- a valid advisor later ----------------
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('logi');
  PERFORM pg_temp.expect('once the advisor is valid, one notice', pg_temp.go('2026-07-25T14:00:00Z'), 'sent=1 skipped=0 more=false');
  PERFORM pg_temp.expect('and only once', pg_temp.go('2026-07-25T14:00:00Z'), 'sent=0 skipped=0 more=false');

  -- ---------------- another account ----------------
  PERFORM pg_temp.expect('the other account is off', pg_temp.go('2026-07-25T14:00:00Z', 100, 'accb'), 'no:disabled');
  PERFORM pg_temp.expect('no notice crossed accounts', (SELECT count(*)::text FROM notifications n
     WHERE n.type = 'shalom_pickup_advisor' AND NOT EXISTS (SELECT 1 FROM profiles p WHERE p.user_id = n.user_id AND p.account_id = n.account_id)), '0');
  PERFORM pg_temp.expect('the other account reads none of our evidence', pg_temp.run('foreign', 'select count(*) from shalom_pickup_advisor_notices'), '0');

  -- ---------------- the day-15 alert is untouched ----------------
  PERFORM pg_temp.expect('no customer message was ever queued', (SELECT count(*)::text FROM order_shipment_messages WHERE account_id = pg_temp.uid('acc')), '0');
  PERFORM pg_temp.expect('the day-15 alert still goes to logistics and supervisor only',
    (SELECT count(*)::text FROM notifications n WHERE n.type = 'shipment_destination_alert' AND n.account_id = pg_temp.uid('acc') AND n.user_id = pg_temp.uid('comm')), '0');
END $$;

SELECT 'SHALOM_PICKUP_ADVISOR=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;

SELECT has_table_privilege('authenticated', 'public.notifications', 'SELECT') = :'grant_before'::boolean AS grant_reverted \gset
\if :grant_reverted
  \echo SHALOM_PICKUP_ADVISOR_GRANT_REVERTED=PASS
\else
  \echo SHALOM_PICKUP_ADVISOR_GRANT_REVERTED=FAIL
  SELECT 1 / 0;
\endif
