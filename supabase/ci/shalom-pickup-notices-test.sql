-- Behaviour test for 20270110000000_shalom_pickup_customer_notices (Fase 3 · F3-02B). Run from the repository root against a database with ALL
-- migrations applied:   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/shalom-pickup-notices-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only, explicit clock, NOTHING is sent anywhere.
-- Arrival D = 2026-07-02; D+12 = 07-14; D+15 = 07-17; D+16 = 07-18; D+20 = 07-22 (Lima).
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);
CREATE SEQUENCE pg_temp.guides START 40000001;
CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'ntc-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc','accb');
END $$;

CREATE FUNCTION pg_temp.mk_order(p_key text, p_conv boolean DEFAULT TRUE, p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid(p_user), pg_temp.uid(p_acc), '5191' || nextval('pg_temp.guides'), 'NTC ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid(p_user), pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, dni, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), CASE WHEN p_conv THEN v_conv END, 'Cliente ' || p_key, '44556677', '900001234', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'NTC-' || p_key, 'held', '2026-06-01T00:00:00Z');
  INSERT INTO ids VALUES (p_key, v_order);
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
    VALUES (v_order, pg_temp.uid(p_acc), nextval('pg_temp.guides')::text, 'AB12', pg_temp.uid(p_user));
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


CREATE FUNCTION pg_temp.template(p_name text, p_status text, p_category text DEFAULT 'Utility', p_body text DEFAULT 'Hola {{1}}, tu {{2}} espera en {{3}}.', p_header text DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
  INSERT INTO message_templates (user_id, account_id, name, language, category, body_text, status, header_type)
  VALUES (pg_temp.uid('sup'), pg_temp.uid('acc'), p_name, 'es', p_category, p_body, p_status, p_header)
$$;
CREATE FUNCTION pg_temp.problem(p_name text, p_params text DEFAULT '["customer_name","product","destination"]', p_lang text DEFAULT 'es') RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(reason, 'usable') FROM public.shalom_pickup_notice_template(pg_temp.uid('acc'), p_name, p_lang, p_params::jsonb)
$$;
-- status and every reason of one notice
CREATE FUNCTION pg_temp.state(p_key text, p_kind text DEFAULT 'd12_customer') RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT n.status || CASE WHEN cardinality(n.blockers) > 0 THEN ':' || array_to_string(n.blockers, ',') WHEN n.reason IS NOT NULL THEN ':' || n.reason ELSE '' END
                     FROM shalom_pickup_notices n WHERE n.order_id = pg_temp.uid(p_key) AND n.kind = p_kind), 'none')
$$;
CREATE FUNCTION pg_temp.prepare(p_now timestamptz, p_actor text DEFAULT NULL, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.prepare_shalom_pickup_notices(%L,%L,100,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_now));
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j->>'err', ':', 1); END IF;
  IF (j->>'ok') = 'false' THEN RETURN 'no:' || (j->>'reason'); END IF;
  RETURN 'created=' || (j->>'created');
END $$;
CREATE FUNCTION pg_temp.claim(p_now timestamptz) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
  j := pg_temp.svc(format('select jsonb_build_object(''n'', count(*)) from public.claim_shalom_pickup_notices(%L, 100, 600, %L)', pg_temp.uid('acc'), p_now));
  RETURN COALESCE(j->>'n', 'ERR:' || (j->>'err'));
END $$;
CREATE FUNCTION pg_temp.mark(p_key text, p_now timestamptz, p_kind text DEFAULT 'd12_customer') RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb; n shalom_pickup_notices%ROWTYPE;
BEGIN
  SELECT * INTO n FROM shalom_pickup_notices WHERE order_id = pg_temp.uid(p_key) AND kind = p_kind;
  j := pg_temp.svc(format('select public.mark_shalom_pickup_notice_sending(%L,%L,%L,120,%L)', n.account_id, n.id, n.claim_token, p_now));
  RETURN CASE WHEN (j->>'ok') = 'true' THEN 'ok' ELSE COALESCE(j->>'reason', j->>'err') END;
END $$;
CREATE FUNCTION pg_temp.finish(p_key text, p_outcome text, p_now timestamptz, p_retryable boolean DEFAULT FALSE, p_next timestamptz DEFAULT NULL, p_code text DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb; n shalom_pickup_notices%ROWTYPE;
BEGIN
  SELECT * INTO n FROM shalom_pickup_notices WHERE order_id = pg_temp.uid(p_key) AND kind = 'd12_customer';
  j := pg_temp.svc(format('select public.finish_shalom_pickup_notice(%L,%L,%L,%L,%L,%L,%L,NULL,%L,%L,3,%L)', n.account_id, n.id, n.claim_token, p_outcome, p_code,
         p_retryable, CASE WHEN p_outcome = 'sent' THEN 'wamid.synthetic.' || p_key END, '["Cliente","Prod","Lima"]', p_next, p_now));
  RETURN CASE WHEN (j->>'ok') = 'true' THEN j->>'status' ELSE COALESCE(j->>'reason', j->>'err') END;
END $$;
CREATE FUNCTION pg_temp.act(p_actor text, p_key text, p_action text, p_now timestamptz) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb; n shalom_pickup_notices%ROWTYPE;
BEGIN
  SELECT * INTO n FROM shalom_pickup_notices WHERE order_id = pg_temp.uid(p_key) AND kind = 'd12_customer';
  j := pg_temp.svc(format('select public.act_on_shalom_pickup_notice(%L,%L,%L,%L,%L)', n.account_id, pg_temp.uid(p_actor), n.id, p_action, p_now));
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j->>'err', ':', 1); END IF;
  RETURN CASE WHEN (j->>'ok') = 'true' THEN j->>'status' ELSE j->>'reason' END;
END $$;
-- everything the notices may only READ: nothing that reaches a customer or changes an order
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_alerts x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM conversations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x)))
$$;

DO $$
DECLARE k text; v_before text; j jsonb;
  v_all text[] := ARRAY['o_ok','o_pick','o_cancel','o_guide','o_retry','o_perm','o_unc','o_tpl','o_stale','o_noconv','o_d15'];
BEGIN
  FOREACH k IN ARRAY v_all LOOP PERFORM pg_temp.mk_order(k, k <> 'o_noconv'); END LOOP;
  PERFORM pg_temp.mk_order('o_baddate');
  PERFORM pg_temp.mk_order('o_b', TRUE, 'accb', 'foreign');
  FOREACH k IN ARRAY v_all LOOP
    PERFORM pg_temp.poll(k, '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z', '2026-07-02T15:00:00Z');
  END LOOP;
  -- a text that is not an unambiguous date; read after notify_from so that it is looked at
  PERFORM pg_temp.poll('o_baddate', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-05T00:00:00Z', '07/05/2026');
  PERFORM pg_temp.poll('o_b', '2026-07-02T15:00:00Z', 'at_destination', '2026-07-02T15:00:00Z', '2026-07-02T15:00:00Z', 'accb');

  -- ---------------- off by default; simulation reads only ----------------
  v_before := pg_temp.business();
  j := pg_temp.svc(format('select public.simulate_shalom_pickup_notices(%L,%L)', pg_temp.uid('acc'), '2026-07-14T14:00:00Z'));
  PERFORM pg_temp.expect('the simulation works with everything off', j->>'notify_from_missing', 'true');
  PERFORM pg_temp.expect('and records nothing', (SELECT count(*)::text FROM shalom_pickup_notices), '0');
  PERFORM pg_temp.expect('nor changes anything', (pg_temp.business() = v_before)::text, 'true');
  PERFORM pg_temp.expect('no settings: nothing is prepared', pg_temp.prepare('2026-07-14T14:00:00Z'), 'no:disabled');
  INSERT INTO shalom_pickup_notice_settings (account_id) VALUES (pg_temp.uid('acc'));
  PERFORM pg_temp.expect('switched off by default', (SELECT enabled::text || send_enabled::text FROM shalom_pickup_notice_settings), 'falsefalse');
  UPDATE shalom_pickup_notice_settings SET enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('the start date must be chosen', pg_temp.prepare('2026-07-14T14:00:00Z'), 'no:notify_from_required');
  UPDATE shalom_pickup_notice_settings SET notify_from = '2026-07-01T00:00:00Z' WHERE account_id = pg_temp.uid('acc');

  -- ---------------- arrival: nothing is due before D+12 ----------------
  FOREACH k IN ARRAY v_all LOOP PERFORM pg_temp.poll(k, '2026-07-13T13:00:00Z', 'at_destination'); END LOOP;
  PERFORM pg_temp.prepare('2026-07-13T14:00:00Z');
  PERFORM pg_temp.expect('D+11: no D+12 notice yet', pg_temp.state('o_ok'), 'none');
  PERFORM pg_temp.expect('an unreliable date is kept for review, never due', pg_temp.state('o_baddate', 'd16_customer'), 'blocked:no_reliable_date,decision_pending,template_not_configured,send_disabled');

  -- ---------------- D+12: prepared and blocked while nothing is approved ----------------
  FOREACH k IN ARRAY v_all LOOP
    IF k <> 'o_stale' THEN PERFORM pg_temp.poll(k, '2026-07-14T13:00:00Z', 'at_destination'); END IF;
  END LOOP;
  v_before := pg_temp.business();
  PERFORM pg_temp.expect('D+12: one notice per order', pg_temp.prepare('2026-07-14T14:00:00Z', 'logi'), 'created=11');
  PERFORM pg_temp.expect('preparing touches nothing else', (pg_temp.business() = v_before)::text, 'true');
  PERFORM pg_temp.expect('blocked: no decision, no template, sending off', pg_temp.state('o_ok'), 'blocked:decision_pending,template_not_configured,send_disabled');
  PERFORM pg_temp.expect('without today''s answer from Shalom it is blocked', pg_temp.state('o_stale'), 'blocked:tracking_stale,decision_pending,template_not_configured,send_disabled');
  PERFORM pg_temp.expect('without a conversation there is no recipient', pg_temp.state('o_noconv'), 'blocked:decision_pending,template_not_configured,no_conversation,send_disabled');
  PERFORM pg_temp.expect('D+16 is not due at D+12', pg_temp.state('o_ok', 'd16_customer'), 'none');
  PERFORM pg_temp.expect('only the last digits of the phone are kept', (SELECT recipient_masked FROM shalom_pickup_notices WHERE order_id = pg_temp.uid('o_ok')), '*** 1234');
  PERFORM pg_temp.expect('running again creates nothing', pg_temp.prepare('2026-07-14T14:01:00Z'), 'created=0');
  PERFORM pg_temp.expect('and writes no new history', (SELECT count(*)::text FROM shalom_pickup_notice_events WHERE notice_id = (SELECT id FROM shalom_pickup_notices WHERE order_id = pg_temp.uid('o_ok'))), '1');
  PERFORM pg_temp.expect('nothing can be claimed while blocked', pg_temp.claim('2026-07-14T14:02:00Z'), '0');

  -- ---------------- templates: only what Meta shows as usable ----------------
  PERFORM pg_temp.expect('missing', pg_temp.problem('qa_recojo'), 'template_not_found');
  PERFORM pg_temp.template('qa_pending', 'PENDING');
  PERFORM pg_temp.template('qa_rejected', 'REJECTED');
  PERFORM pg_temp.template('qa_marketing', 'APPROVED', 'Marketing');
  PERFORM pg_temp.template('qa_image', 'APPROVED', 'Utility', 'Hola {{1}} {{2}} {{3}}', 'image');
  PERFORM pg_temp.template('qa_recojo', 'APPROVED');
  PERFORM pg_temp.expect('pending in Meta', pg_temp.problem('qa_pending'), 'template_not_approved');
  PERFORM pg_temp.expect('rejected by Meta', pg_temp.problem('qa_rejected'), 'template_not_approved');
  PERFORM pg_temp.expect('not a utility template', pg_temp.problem('qa_marketing'), 'template_category_not_utility');
  PERFORM pg_temp.expect('needs a media header', pg_temp.problem('qa_image'), 'template_unsupported_components');
  PERFORM pg_temp.expect('wrong number of variables', pg_temp.problem('qa_recojo', '["customer_name"]'), 'template_params_mismatch');
  PERFORM pg_temp.expect('identity documents cannot be a variable', pg_temp.problem('qa_recojo', '["customer_name","dni","destination"]'), 'invalid_params_config');
  PERFORM pg_temp.expect('the language must be exact', pg_temp.problem('qa_recojo', '["customer_name","product","destination"]', 'es_PE'), 'template_not_found');
  PERFORM pg_temp.expect('usable', pg_temp.problem('qa_recojo'), 'usable');

  INSERT INTO shalom_pickup_notice_policies (account_id, kind, decision, template_name, template_language, template_params)
    VALUES (pg_temp.uid('acc'), 'd12_customer', 'approved', 'qa_rejected', 'es', '["customer_name","product","destination"]');
  PERFORM pg_temp.prepare('2026-07-14T14:03:00Z');
  PERFORM pg_temp.expect('Meta rejected the template: still blocked', pg_temp.state('o_ok'), 'blocked:template_not_approved,send_disabled');
  UPDATE shalom_pickup_notice_policies SET template_name = 'qa_recojo' WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.prepare('2026-07-14T14:04:00Z');
  PERFORM pg_temp.expect('approved but the account does not send', pg_temp.state('o_ok'), 'blocked:send_disabled');
  PERFORM pg_temp.expect('nothing to claim with sending off', pg_temp.claim('2026-07-14T14:05:00Z'), '0');
  PERFORM pg_temp.expect('the exact version is recorded', (SELECT (template_body_hash = md5('Hola {{1}}, tu {{2}} espera en {{3}}.') AND template_name = 'qa_recojo' AND template_id IS NOT NULL)::text
    FROM shalom_pickup_notices WHERE order_id = pg_temp.uid('o_ok')), 'true');

  -- ---------------- sending allowed (synthetic): the last check decides ----------------
  UPDATE shalom_pickup_notice_settings SET send_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.prepare('2026-07-14T14:06:00Z');
  PERFORM pg_temp.expect('ready', pg_temp.state('o_ok'), 'pending');
  PERFORM pg_temp.expect('claimed once: stale and without chat stay out', pg_temp.claim('2026-07-14T14:07:00Z'), '9');
  PERFORM pg_temp.expect('a second worker gets nothing', pg_temp.claim('2026-07-14T14:07:30Z'), '0');

  PERFORM pg_temp.expect('last check passes', pg_temp.mark('o_ok', '2026-07-14T14:08:00Z'), 'ok');
  PERFORM pg_temp.expect('sent', pg_temp.finish('o_ok', 'sent', '2026-07-14T14:08:10Z'), 'sent');
  PERFORM pg_temp.expect('a finished claim cannot be finished again', pg_temp.finish('o_ok', 'sent', '2026-07-14T14:08:20Z'), 'claim_lost');

  PERFORM pg_temp.poll('o_pick', '2026-07-14T14:08:00Z', 'delivered');
  PERFORM pg_temp.expect('picked up before the send', pg_temp.mark('o_pick', '2026-07-14T14:08:30Z'), 'excluded');
  PERFORM pg_temp.expect('and says why', pg_temp.state('o_pick'), 'excluded:picked_up');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel'), 'synthetic', pg_temp.uid('sup'), 'synthetic', 0, FALSE);
  PERFORM pg_temp.expect('cancelled before the send', pg_temp.mark('o_cancel', '2026-07-14T14:08:40Z'), 'excluded');
  PERFORM pg_temp.expect('cancelled reason', pg_temp.state('o_cancel'), 'excluded:cancelled');
  PERFORM public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_guide'), '87654321', 'ZZ99', NULL, '2026-07-14T14:08:45Z');
  PERFORM pg_temp.expect('guide changed before the send', pg_temp.mark('o_guide', '2026-07-14T14:08:50Z'), 'excluded');
  PERFORM pg_temp.expect('guide reason', pg_temp.state('o_guide'), 'excluded:guide_changed');

  UPDATE message_templates SET body_text = 'Otro texto {{1}} {{2}} {{3}}' WHERE account_id = pg_temp.uid('acc') AND name = 'qa_recojo';
  PERFORM pg_temp.expect('the template changed after preparing', pg_temp.mark('o_tpl', '2026-07-14T14:08:55Z'), 'blocked');
  PERFORM pg_temp.expect('held', pg_temp.state('o_tpl'), 'blocked:template_changed');
  UPDATE message_templates SET body_text = 'Hola {{1}}, tu {{2}} espera en {{3}}.' WHERE account_id = pg_temp.uid('acc') AND name = 'qa_recojo';

  -- transient failure: retried with backoff, never beyond the limit
  PERFORM pg_temp.mark('o_retry', '2026-07-14T14:09:00Z');
  PERFORM pg_temp.expect('transient: back to the queue', pg_temp.finish('o_retry', 'failed', '2026-07-14T14:09:05Z', TRUE, '2026-07-14T14:20:00Z', 'meta_rate_limited'), 'pending');
  PERFORM pg_temp.expect('not before its time', pg_temp.claim('2026-07-14T14:10:00Z'), '0');
  -- the other claims of the first round expire: the unmarked ones are released, the one left sending becomes doubtful
  PERFORM pg_temp.mark('o_unc', '2026-07-14T14:08:58Z');
  PERFORM pg_temp.mark('o_perm', '2026-07-14T14:09:10Z');
  PERFORM pg_temp.expect('permanent: stays failed', pg_temp.finish('o_perm', 'failed', '2026-07-14T14:09:15Z', FALSE, NULL, 'meta_rejected'), 'failed');
  PERFORM pg_temp.expect('a permanent error cannot be retried', pg_temp.act('logi', 'o_perm', 'retry', '2026-07-14T14:12:00Z'), 'permanent_error');
  PERFORM pg_temp.claim('2026-07-14T14:21:00Z');
  PERFORM pg_temp.expect('a send interrupted midway is doubtful, never re-sent', pg_temp.state('o_unc'), 'uncertain:lease_expired_while_sending');
  PERFORM pg_temp.expect('the retry was claimed again', (SELECT status || ':' || attempt FROM shalom_pickup_notices WHERE order_id = pg_temp.uid('o_retry')), 'claimed:2');
  PERFORM pg_temp.mark('o_retry', '2026-07-14T14:21:10Z');
  PERFORM pg_temp.finish('o_retry', 'failed', '2026-07-14T14:21:15Z', TRUE, '2026-07-14T14:30:00Z', 'meta_rate_limited');
  PERFORM pg_temp.claim('2026-07-14T14:31:00Z');
  PERFORM pg_temp.mark('o_retry', '2026-07-14T14:31:10Z');
  PERFORM pg_temp.expect('third failure: no more automatic retries', pg_temp.finish('o_retry', 'failed', '2026-07-14T14:31:15Z', TRUE, '2026-07-14T15:30:00Z', 'meta_rate_limited'), 'failed');
  PERFORM pg_temp.expect('a person can retry a transient one', pg_temp.act('logi', 'o_retry', 'retry', '2026-07-14T14:40:00Z'), 'pending');
  PERFORM pg_temp.expect('still one row per order and event', (SELECT count(*)::text FROM shalom_pickup_notices WHERE order_id = pg_temp.uid('o_retry')), '1');
  PERFORM pg_temp.expect('every attempt is in the history', (SELECT count(*)::text FROM shalom_pickup_notice_events e JOIN shalom_pickup_notices n ON n.id = e.notice_id
    WHERE n.order_id = pg_temp.uid('o_retry') AND e.event IN ('retry_scheduled','failed')), '3');
  PERFORM pg_temp.expect('doubtful: only confirm', pg_temp.act('logi', 'o_unc', 'retry', '2026-07-14T14:40:00Z'), 'not_failed');
  PERFORM pg_temp.expect('a person confirms it was sent', pg_temp.act('sup', 'o_unc', 'confirm_sent', '2026-07-14T14:41:00Z'), 'sent');
  BEGIN
    INSERT INTO shalom_pickup_notices (account_id, order_id, kind, status, guide_hash, guide_masked)
      VALUES (pg_temp.uid('acc'), pg_temp.uid('o_ok'), 'd12_customer', 'pending', 'x', 'x');
    PERFORM pg_temp.expect('a second notice for the same order and event', 'inserted', 'refused');
  EXCEPTION WHEN unique_violation THEN
    PERFORM pg_temp.expect('a second notice for the same order and event', 'refused', 'refused');
  END;
  BEGIN
    DELETE FROM shalom_pickup_notice_events WHERE account_id = pg_temp.uid('acc');
    PERFORM pg_temp.expect('the history is append-only', 'deleted', 'refused');
  EXCEPTION WHEN OTHERS THEN
    PERFORM pg_temp.expect('the history is append-only', 'refused', 'refused');
  END;

  -- ---------------- D+15: the D+12 window closes; the existing reminder is not touched ----------------
  PERFORM pg_temp.prepare('2026-07-17T14:00:00Z');
  PERFORM pg_temp.expect('D+12 expires at D+15', pg_temp.state('o_noconv'), 'excluded:window_passed');
  PERFORM pg_temp.expect('a sent notice stays sent', pg_temp.state('o_ok'), 'sent');
  INSERT INTO order_shipment_messages (account_id, order_id, destination_episode, status) VALUES (pg_temp.uid('acc'), pg_temp.uid('o_d15'), 1, 'pending');

  -- ---------------- D+16 ----------------
  FOREACH k IN ARRAY ARRAY['o_ok','o_d15','o_noconv','o_perm','o_unc','o_tpl','o_retry'] LOOP
    PERFORM pg_temp.poll(k, '2026-07-18T13:00:00Z', 'at_destination');
  END LOOP;
  INSERT INTO shalom_pickup_notice_policies (account_id, kind, decision, template_name, template_language, template_params)
    VALUES (pg_temp.uid('acc'), 'd16_customer', 'approved', 'qa_recojo', 'es', '["customer_name","product","destination"]');
  PERFORM pg_temp.prepare('2026-07-18T14:00:00Z');
  PERFORM pg_temp.expect('D+16 ready', pg_temp.state('o_ok', 'd16_customer'), 'pending');
  PERFORM pg_temp.expect('D+16 does not repeat the D+15 reminder', pg_temp.state('o_d15', 'd16_customer'), 'blocked:covered_by_d15_reminder');
  UPDATE shalom_pickup_notice_policies SET coexist_with_d15 = TRUE WHERE account_id = pg_temp.uid('acc') AND kind = 'd16_customer';
  PERFORM pg_temp.prepare('2026-07-18T14:01:00Z');
  PERFORM pg_temp.expect('unless the business decides they coexist', pg_temp.state('o_d15', 'd16_customer'), 'pending');
  PERFORM pg_temp.expect('the D+15 row is as it was', (SELECT status || ':' || attempt FROM order_shipment_messages WHERE order_id = pg_temp.uid('o_d15')), 'pending:0');

  -- ---------------- D+20: offer evaluation, no more reminders ----------------
  PERFORM pg_temp.prepare('2026-07-22T14:00:00Z');
  PERFORM pg_temp.expect('D+16 expires at D+20', pg_temp.state('o_ok', 'd16_customer'), 'excluded:window_passed');

  -- ---------------- permissions and isolation ----------------
  PERFORM pg_temp.expect('logistics reads the ledger', (pg_temp.run('logi', 'select count(*) from shalom_pickup_notices')::int > 0)::text, 'true');
  PERFORM pg_temp.expect('commercial reads nothing', pg_temp.run('comm', 'select count(*) from shalom_pickup_notices'), '0');
  PERFORM pg_temp.expect('nor the history', pg_temp.run('comm', 'select count(*) from shalom_pickup_notice_events'), '0');
  PERFORM pg_temp.expect('another account reads nothing', pg_temp.run('foreign', 'select count(*) from shalom_pickup_notices'), '0');
  PERFORM pg_temp.expect('another account is off', pg_temp.prepare('2026-07-14T14:00:00Z', NULL, 'accb'), 'no:disabled');
  PERFORM pg_temp.expect('nothing of the other account was recorded', (SELECT count(*)::text FROM shalom_pickup_notices WHERE account_id = pg_temp.uid('accb')), '0');
  PERFORM pg_temp.expect('a commercial actor cannot prepare', pg_temp.prepare('2026-07-22T14:00:00Z', 'comm'), 'ERR:42501');
  PERFORM pg_temp.expect('nor an actor of another account', pg_temp.prepare('2026-07-22T14:00:00Z', 'foreign'), 'ERR:42501');
  PERFORM pg_temp.expect('nor act on a notice', pg_temp.act('comm', 'o_perm', 'retry', '2026-07-22T14:00:00Z'), 'ERR:42501');
  FOREACH k IN ARRAY ARRAY[
    'select public.prepare_shalom_pickup_notices(gen_random_uuid())',
    'select count(*) from public.claim_shalom_pickup_notices(gen_random_uuid())',
    'select public.simulate_shalom_pickup_notices(gen_random_uuid())',
    'update shalom_pickup_notice_settings set send_enabled = true returning 1',
    'update shalom_pickup_notice_policies set decision = ''approved'' returning 1',
    'update shalom_pickup_notices set status = ''pending'' returning 1'] LOOP
    PERFORM pg_temp.expect('a signed-in user is refused: ' || left(k, 48), pg_temp.run('sup', k), 'ERR:42501');
  END LOOP;
  PERFORM pg_temp.expect('the backend cannot write the ledger by hand',
    (COALESCE(pg_temp.svc('update shalom_pickup_notices set status = ''pending'' returning to_jsonb(1)')->>'err', 'written') LIKE '42501%')::text, 'true');
  PERFORM pg_temp.expect('no message was ever written by the notices', (SELECT count(*)::text FROM messages m JOIN conversations c ON c.id = m.conversation_id WHERE c.account_id IN (pg_temp.uid('acc'), pg_temp.uid('accb'))), '0');
  PERFORM pg_temp.expect('and the existing ledger only has the fixture row', (SELECT count(*)::text FROM order_shipment_messages WHERE account_id = pg_temp.uid('acc')), '1');
END $$;

SELECT 'SHALOM_PICKUP_NOTICES=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
