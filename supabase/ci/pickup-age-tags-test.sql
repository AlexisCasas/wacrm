-- Behaviour test for 20270219000000_pickup_age_tags ("Ofertar" day 20, "Abandono" day 30). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/pickup-age-tags-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only, explicit clock. First arrival D = 2026-07-02 (Lima, UTC-5): D+20 = 07-22, D+30 = 08-01.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'np-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  -- the account first, the operational area in a later statement (a move clears it)
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
END $$;

CREATE FUNCTION pg_temp.mk_order(p_key text, p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid(p_user), pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'NP ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid(p_user), pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'NP ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'NP-' || p_key, 'held', '2026-06-01T00:00:00Z');
  INSERT INTO ids VALUES (p_key, v_order);
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
    VALUES (v_order, pg_temp.uid(p_acc), '12345678', 'AB12', pg_temp.uid(p_user));
END $$;

-- One Shalom answer applied through the REAL function the poller uses. p_dest is what the application parsed; p_raw->>'destino_fecha' the text
-- received. A date without explicit raw stands for the usual ISO text with zone.
CREATE FUNCTION pg_temp.poll(p_key text, p_at timestamptz, p_status text, p_dest timestamptz DEFAULT NULL, p_raw jsonb DEFAULT '{}'::jsonb,
                             p_outcome text DEFAULT 'ok', p_acc text DEFAULT 'acc') RETURNS void LANGUAGE plpgsql AS $$
DECLARE j jsonb; v_version int;
BEGIN
  SELECT identifier_version INTO v_version FROM order_shipments WHERE order_id = pg_temp.uid(p_key);
  IF p_dest IS NOT NULL AND p_raw = '{}'::jsonb THEN
    p_raw := jsonb_build_object('destino_fecha', to_char(p_dest AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
  END IF;
  j := public.apply_shipment_poll(pg_temp.uid(p_acc), pg_temp.uid(p_key), NULL, v_version, p_at, p_at, 'cron', p_outcome,
                                  CASE WHEN p_outcome = 'ok' THEN 200 END, 10, CASE WHEN p_outcome = 'ok' THEN p_status END, p_raw, 'h',
                                  p_dest, NULL, FALSE, NULL, p_at);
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

CREATE FUNCTION pg_temp.own(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; RETURN n::text;
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERR:' || SQLSTATE;
END $$;


-- the order's tag history, the contact's tags and one reconcile as the backend
CREATE FUNCTION pg_temp.contact_of(p_order text) RETURNS uuid LANGUAGE sql AS $$
  SELECT COALESCE(o.contact_id, c.contact_id) FROM order_confirmations o LEFT JOIN conversations c ON c.id = o.conversation_id WHERE o.id = pg_temp.uid(p_order) $$;
CREATE FUNCTION pg_temp.hist(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(system_key || ':' || COALESCE(removed_reason, 'active'), ',' ORDER BY applied_at, system_key), 'none')
    FROM order_pickup_age_tags WHERE order_id = pg_temp.uid(p_order) $$;
CREATE FUNCTION pg_temp.tags_of(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(t.name, ',' ORDER BY t.name), 'none') FROM contact_tags ct JOIN tags t ON t.id = ct.tag_id
   WHERE ct.contact_id = pg_temp.contact_of(p_order) $$;
CREATE FUNCTION pg_temp.rec(p_now timestamptz, p_dry boolean DEFAULT FALSE, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.reconcile_pickup_age_tags(%L,%L,%L)', pg_temp.uid(p_acc), p_now, p_dry));
  IF j ? 'err' THEN RETURN 'ERR:' || (j->>'err'); END IF;
  RETURN format('+%s -%s', j->>'applied', j->>'removed');
END $$;

DO $$
DECLARE k text; v_all text[] := ARRAY['o_main','o_two','o_cancel','o_manual','o_close','o_case','o_stale','o_guide','o_baddate','o_del'];
BEGIN
  FOREACH k IN ARRAY v_all LOOP PERFORM pg_temp.mk_order(k); END LOOP;
  PERFORM pg_temp.mk_order('o_b', 'accb', 'foreign');
  -- o_two belongs to the same contact as o_main
  UPDATE order_confirmations SET conversation_id = (SELECT conversation_id FROM order_confirmations WHERE id = pg_temp.uid('o_main')),
                                 contact_id = pg_temp.contact_of('o_main') WHERE id = pg_temp.uid('o_two');

  -- first arrival: 2 July (Lima). o_two arrives ten days later.
  FOREACH k IN ARRAY v_all LOOP
    IF k NOT IN ('o_two', 'o_baddate') THEN PERFORM pg_temp.poll(k, '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z'); END IF;
  END LOOP;
  PERFORM pg_temp.poll('o_two', '2026-07-12T15:00:00Z', 'at_destination', '2026-07-12T15:00:00Z');
  PERFORM pg_temp.poll('o_baddate', '2026-07-02T15:00:00Z', 'at_destination', '2026-05-07T00:00:00Z', '{"destino_fecha":"05/07/2026"}');
  PERFORM pg_temp.poll('o_b', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z', '{}', 'ok', 'accb');

  -- an ordinary tag that already uses the name is never taken over
  INSERT INTO tags (account_id, user_id, name) VALUES (pg_temp.uid('acc'), pg_temp.uid('sup'), 'ofertar');

  -- ---------------- off by default, dry run ----------------
  PERFORM pg_temp.expect('no settings row: nothing', pg_temp.rec('2026-07-22T12:00:00Z'), '+0 -0');
  PERFORM pg_temp.expect('no system tag is created while off', (SELECT count(*)::text FROM tags WHERE system_key IS NOT NULL), '0');

  -- day 20 is 22 July: Lima midnight is 05:00Z, and Shalom must have answered on or after it
  FOREACH k IN ARRAY v_all LOOP
    IF k <> 'o_stale' THEN PERFORM pg_temp.poll(k, '2026-07-22T06:00:00Z', 'at_destination'); END IF;
  END LOOP;
  PERFORM pg_temp.poll('o_b', '2026-07-22T06:00:00Z', 'at_destination', NULL, '{}', 'ok', 'accb');
  PERFORM pg_temp.expect('dry run counts as if on', (pg_temp.rec('2026-07-22T12:00:00Z', TRUE) <> '+0 -0')::text, 'true');
  PERFORM pg_temp.expect('dry run writes nothing', (SELECT count(*)::text FROM order_pickup_age_tags), '0');

  INSERT INTO pickup_age_tag_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
  PERFORM pg_temp.expect('day 19, one minute before Lima midnight', pg_temp.rec('2026-07-22T04:59:00Z'), '+0 -0');
  PERFORM pg_temp.expect('day 20 applies Ofertar', (pg_temp.rec('2026-07-22T12:00:00Z') <> '+0 -0')::text, 'true');
  PERFORM pg_temp.expect('main order', pg_temp.hist('o_main'), 'pickup_offer:active');
  PERFORM pg_temp.expect('system tag kept apart from the ordinary one', pg_temp.tags_of('o_main'), 'Ofertar (sistema)');
  PERFORM pg_temp.expect('no Shalom answer since day 20: untouched', pg_temp.hist('o_stale'), 'none');
  PERFORM pg_temp.expect('unreliable date: untouched', pg_temp.hist('o_baddate'), 'none');
  PERFORM pg_temp.expect('a second order on day 10: none', pg_temp.hist('o_two'), 'none');
  PERFORM pg_temp.expect('other account untouched', pg_temp.hist('o_b'), 'none');
  PERFORM pg_temp.expect('idempotent', pg_temp.rec('2026-07-22T12:00:00Z'), '+0 -0');

  -- ---------------- nobody else writes these tags ----------------
  DELETE FROM contact_tags WHERE contact_id = pg_temp.contact_of('o_main');
  PERFORM pg_temp.expect('a manual removal is skipped', pg_temp.tags_of('o_main'), 'Ofertar (sistema)');
  INSERT INTO contact_tags (contact_id, tag_id) SELECT pg_temp.contact_of('o_stale'), id FROM tags WHERE account_id = pg_temp.uid('acc') AND system_key = 'pickup_offer';
  PERFORM pg_temp.expect('a manual assignment is skipped', pg_temp.tags_of('o_stale'), 'none');
  DELETE FROM tags WHERE system_key IS NOT NULL;
  PERFORM pg_temp.expect('the system tag cannot be deleted', (SELECT count(*)::text FROM tags WHERE system_key = 'pickup_offer'), '1');
  UPDATE tags SET system_key = 'pickup_abandon' WHERE account_id = pg_temp.uid('acc') AND name = 'ofertar';
  PERFORM pg_temp.expect('an ordinary tag cannot be promoted', (SELECT count(*)::text FROM tags WHERE name = 'ofertar' AND system_key IS NULL), '1');

  -- ---------------- what retires it ----------------
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel'), 'synthetic', pg_temp.uid('sup'), 'S', 0, FALSE);
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o_manual'), pg_temp.uid('acc'), '2026-07-23T13:00:00Z', 'synthetic');
  INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result)
    VALUES (pg_temp.uid('o_close'), pg_temp.uid('acc'), pg_temp.uid('logi'), 'Logistica', 'no_conversation');
  INSERT INTO non_pickup_cases (account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis, management_status)
    SELECT account_id, order_id, guide_hash, '****', arrival_date, date_basis, 'offered' FROM order_shipment_arrivals WHERE order_id = pg_temp.uid('o_case');
  PERFORM public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_guide'), '12345678', 'CD34', NULL, '2026-07-23T13:00:00Z');
  PERFORM pg_temp.rec('2026-07-23T14:00:00Z');
  PERFORM pg_temp.expect('cancelled', pg_temp.hist('o_cancel'), 'pickup_offer:cancelled');
  PERFORM pg_temp.expect('delivered manually', pg_temp.hist('o_manual'), 'pickup_offer:picked_up');
  PERFORM pg_temp.expect('administratively closed', pg_temp.hist('o_close'), 'pickup_offer:closed');
  PERFORM pg_temp.expect('an offered case keeps the tag', pg_temp.hist('o_case'), 'pickup_offer:active');
  PERFORM pg_temp.expect('guide corrected after arriving', (pg_temp.hist('o_guide') LIKE 'pickup_offer:%' AND pg_temp.hist('o_guide') NOT LIKE '%active%')::text, 'true');
  PERFORM pg_temp.expect('the contact loses the tag', pg_temp.tags_of('o_cancel'), 'none');
  UPDATE non_pickup_cases SET management_status = 'in_return' WHERE order_id = pg_temp.uid('o_case');
  PERFORM pg_temp.rec('2026-07-23T15:00:00Z');
  PERFORM pg_temp.expect('a return retires it', pg_temp.hist('o_case'), 'pickup_offer:case_in_return');

  -- ---------------- day 30 ----------------
  PERFORM pg_temp.poll('o_main', '2026-08-01T06:00:00Z', 'at_destination');
  PERFORM pg_temp.poll('o_two', '2026-08-01T06:00:00Z', 'at_destination');
  PERFORM pg_temp.rec('2026-08-01T04:59:00Z');
  PERFORM pg_temp.expect('day 29 is still Ofertar', pg_temp.hist('o_main'), 'pickup_offer:active');
  PERFORM pg_temp.rec('2026-08-01T12:00:00Z');
  PERFORM pg_temp.expect('day 30 replaces Ofertar', pg_temp.hist('o_main'), 'pickup_offer:upgraded,pickup_abandon:active');
  PERFORM pg_temp.expect('two orders: the contact carries both', pg_temp.tags_of('o_main'), 'Abandono,Ofertar (sistema)');
  PERFORM pg_temp.poll('o_two', '2026-08-02T06:00:00Z', 'delivered');
  PERFORM pg_temp.rec('2026-08-02T12:00:00Z');
  PERFORM pg_temp.expect('one order delivered: the other keeps its own', pg_temp.tags_of('o_main'), 'Abandono');

  -- ---------------- visibility and grants ----------------
  PERFORM pg_temp.expect('logistics reads the history', pg_temp.run('logi', 'select (count(*) > 0)::text from order_pickup_age_tags'), 'true');
  PERFORM pg_temp.expect('commercial does not', pg_temp.run('comm', 'select count(*)::text from order_pickup_age_tags'), '0');
  PERFORM pg_temp.expect('another account does not', pg_temp.run('foreign', 'select count(*)::text from order_pickup_age_tags'), '0');
  PERFORM pg_temp.expect('a browser cannot reconcile', pg_temp.run('sup', format('select public.reconcile_pickup_age_tags(%L)::text', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('a browser cannot switch it on', pg_temp.run('sup', 'update pickup_age_tag_settings set enabled = true returning 1::text'), 'ERR:42501');

  -- ---------------- deletions still work, switch off cleans up ----------------
  DELETE FROM contacts WHERE id = pg_temp.contact_of('o_del');
  PERFORM pg_temp.expect('a tagged contact can be deleted', pg_temp.hist('o_del'), 'none');
  UPDATE pickup_age_tag_settings SET enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('switched off: the tick retires everything', (pg_temp.svc(format('select public.reconcile_all_pickup_age_tags(%L)', '2026-08-03T12:00:00Z'::timestamptz))->>'applied'), '0');
  PERFORM pg_temp.expect('no active row left', (SELECT count(*)::text FROM order_pickup_age_tags WHERE removed_at IS NULL), '0');
  PERFORM pg_temp.expect('no system link left', (SELECT count(*)::text FROM contact_tags ct JOIN tags t ON t.id = ct.tag_id WHERE t.system_key IS NOT NULL), '0');
END $$;

DO $$ BEGIN RAISE NOTICE 'PICKUP_AGE_TAGS_SQL: ALL PASS (% checks)', (SELECT n FROM counted); END $$;
ROLLBACK;
