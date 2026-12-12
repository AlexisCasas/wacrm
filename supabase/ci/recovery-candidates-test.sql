-- Behaviour test for 20261214000000_recovery_candidates (Fase 3 · F3-04A). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/recovery-candidates-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only.
-- Calendar (America/Lima = UTC-5): first arrival D = 2026-07-02; D+15 = 07-17 (existing alert); D+16 = 07-18 (due, from 05:00 UTC).
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);
CREATE TEMP TABLE lastres (res jsonb);
INSERT INTO lastres VALUES (NULL);

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi','comm','viewer','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'rc-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  INSERT INTO ids SELECT 'accb', account_id FROM profiles WHERE user_id = pg_temp.uid('foreign');
  -- the account first, the operational area in a later statement (a move clears it)
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('comm'));
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'viewer' WHERE user_id = pg_temp.uid('viewer');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.uid('sup'), pg_temp.uid('foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id IN (pg_temp.uid('logi'), pg_temp.uid('viewer'));
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE ids.k IN ('acc','accb') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  -- payments BEFORE the orders, so every order gets its financial row
  INSERT INTO order_payment_settings (account_id, order_payments_enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
END $$;

CREATE FUNCTION pg_temp.mk_order(p_key text, p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid(p_user), pg_temp.uid(p_acc), '5190' || floor(random() * 1e8)::bigint, 'RC ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid(p_user), pg_temp.uid(p_acc), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
    VALUES (v_order, pg_temp.uid(p_acc), v_conv, 'RC ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'RC-' || p_key, 'held', '2026-06-01T00:00:00Z');
  INSERT INTO ids VALUES (p_key, v_order), ('conv_' || p_key, v_conv);
END $$;

CREATE FUNCTION pg_temp.mk_ship(p_key text, p_acc text DEFAULT 'acc', p_user text DEFAULT 'sup') RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
  VALUES (pg_temp.uid(p_key), pg_temp.uid(p_acc), '12345678', 'AB12', pg_temp.uid(p_user))
$$;

CREATE FUNCTION pg_temp.mk_voucher(p_key text, p_order text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_doc uuid := gen_random_uuid();
BEGIN
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
    VALUES (v_doc, pg_temp.uid('acc'), pg_temp.uid(p_order), 'voucher', 'pending_review', 'direct', 'RC-' || p_key,
            'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10, encode(sha256(convert_to(p_key, 'UTF8')), 'hex'),
            'upload', pg_temp.uid('sup'));
  INSERT INTO ids VALUES (p_key, v_doc);
END $$;

-- One Shalom answer applied through the REAL function the poller uses (same helper as the F3-02A test).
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

-- first arrival: Shalom says it reached the destination on 2026-07-02; and Shalom answering again on the due day
CREATE FUNCTION pg_temp.arrive(p_key text, p_acc text DEFAULT 'acc') RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.poll(p_key, '2026-07-02T15:30:00Z', 'at_destination', '2026-07-02T15:00:00Z', '{}'::jsonb, 'ok', p_acc)
$$;
CREATE FUNCTION pg_temp.answer(p_key text, p_acc text DEFAULT 'acc') RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.poll(p_key, '2026-07-18T13:00:00Z', 'at_destination', NULL, '{}'::jsonb, 'ok', p_acc)
$$;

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

-- as the table owner: constraints and guards, not permissions
CREATE FUNCTION pg_temp.own(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; RETURN n::text;
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERR:' || SQLSTATE;
END $$;

-- Everything an identification may only READ: orders, money, logistics, shipments and their history, alerts, requests, incidents and every channel to a person.
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_financials x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_logistics x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_documents x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_arrivals x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_alerts x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_cancellations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_template_dispatches x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM late_cancellation_requests x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM logistics_incidents x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM logistics_incident_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM logistics_incident_evidence x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM shalom_no_pickup_detections x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM messages x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM conversations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x)))
$$;

-- One identification as the backend; fails the test if any business row changed. Returns "reason/location/new|old,... sup=N" ("-" = none).
CREATE FUNCTION pg_temp.ident(p_order text, p_now timestamptz, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.identify_recovery_candidates(%L,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid(p_order), p_now));
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: an identification changed a business row'; END IF;
  UPDATE lastres SET res = j;
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j->>'err', ':', 1); END IF;
  IF (j->>'ok') = 'false' THEN RETURN 'no:' || (j->>'reason'); END IF;
  RETURN COALESCE((SELECT string_agg((x->>'reason') || '/' || (x->>'location') || '/' || CASE WHEN (x->>'created') = 'true' THEN 'new' ELSE 'old' END, ',' ORDER BY x->>'reason')
                     FROM jsonb_array_elements(j->'candidates') x), '-') || ' sup=' || (j->>'superseded');
END $$;

CREATE FUNCTION pg_temp.excl(p_which text) RETURNS text LANGUAGE sql AS $$ SELECT COALESCE(res->'excluded'->>p_which, 'none') FROM lastres $$;

-- every row of one order: reason/location/status[/closed_reason]
CREATE FUNCTION pg_temp.cand(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(reason || '/' || location || '/' || status || COALESCE('/' || closed_reason, ''), ',' ORDER BY reason, location, status), '-')
    FROM recovery_candidates WHERE order_id = pg_temp.uid(p_order)
$$;

CREATE FUNCTION pg_temp.dismiss(p_candidate uuid, p_reason text, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_before text := pg_temp.business(); j jsonb;
BEGIN
  j := pg_temp.svc(format('select public.dismiss_recovery_candidate(%L,%L,%L,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_candidate, p_reason, '2026-07-18T15:00:00Z'::timestamptz));
  IF pg_temp.business() IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL: a dismissal changed a business row'; END IF;
  IF j ? 'err' THEN RETURN 'ERR:' || split_part(j->>'err', ':', 1); END IF;
  IF (j->>'ok') = 'false' THEN RETURN 'no:' || (j->>'reason'); END IF;
  RETURN format('changed=%s %s', j->>'changed', j->>'status');
END $$;

CREATE FUNCTION pg_temp.cid(p_order text) RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM recovery_candidates WHERE order_id = pg_temp.uid(p_order) AND status = 'identified' ORDER BY reason LIMIT 1
$$;

DO $$
DECLARE
  k text; r jsonb; v_pay uuid; v_inc uuid; v_id uuid;
  v_now CONSTANT timestamptz := '2026-07-18T14:00:00Z';
  v_dest text[] := ARRAY['o_main','o_picked','o_manual','o_cancel','o_final','o_stop','o_corr','o_slash','o_amb','o_obs','o_dis','o_pick2','o_cancel2','o_stop2','o_corr2','o_ep','o_apay'];
BEGIN
  FOREACH k IN ARRAY v_dest || ARRAY['o_transit','o_btr','o_bslash','o_bpay','o_bclose','o_bcancel','o_vouch'] LOOP
    PERFORM pg_temp.mk_order(k);
  END LOOP;
  PERFORM pg_temp.mk_order('o_b', 'accb', 'foreign');
  FOREACH k IN ARRAY v_dest || ARRAY['o_transit','o_btr','o_bslash','o_bpay','o_bclose','o_bcancel'] LOOP
    PERFORM pg_temp.mk_ship(k);
  END LOOP;
  PERFORM pg_temp.mk_ship('o_b', 'accb', 'foreign');
  PERFORM pg_temp.mk_voucher('v1', 'o_vouch');

  -- ---------------- off by default ----------------
  PERFORM pg_temp.expect('incidents off: refused', pg_temp.ident('o_main', v_now), 'ERR:42501');
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE ids.k IN ('acc','accb');
  PERFORM pg_temp.expect('no settings row: disabled', pg_temp.ident('o_main', v_now), 'no:disabled');
  INSERT INTO recovery_candidate_settings (account_id) VALUES (pg_temp.uid('acc'));
  PERFORM pg_temp.expect('a settings row is off by default', (SELECT identification_enabled::text FROM recovery_candidate_settings WHERE account_id = pg_temp.uid('acc')), 'false');
  PERFORM pg_temp.expect('switched off: disabled', pg_temp.ident('o_main', v_now), 'no:disabled');
  PERFORM pg_temp.expect('the dismissal is off too', pg_temp.dismiss(gen_random_uuid(), 'x'), 'no:disabled');
  PERFORM pg_temp.expect('nothing recorded while off', (SELECT count(*)::text FROM recovery_candidates), '0');
  UPDATE recovery_candidate_settings SET identification_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('commercial area: refused', pg_temp.ident('o_main', v_now, 'comm'), 'ERR:42501');
  PERFORM pg_temp.expect('viewer: refused', pg_temp.ident('o_main', v_now, 'viewer'), 'ERR:42501');
  PERFORM pg_temp.expect('invalid request', pg_temp.ident('o_main', NULL), 'ERR:22023');

  -- ---------------- arrivals: Shalom answers on 07-02, only o_main is timed ----------------
  FOREACH k IN ARRAY v_dest LOOP
    IF k NOT IN ('o_slash', 'o_obs') THEN PERFORM pg_temp.arrive(k); END IF;
  END LOOP;
  PERFORM pg_temp.poll('o_slash', '2026-07-02T15:30:00Z', 'at_destination', '2026-07-02T15:00:00Z', '{"destino_fecha":"05/07/2026"}');
  PERFORM pg_temp.poll('o_obs', '2026-07-02T15:30:00Z', 'at_destination');
  PERFORM pg_temp.poll('o_transit', '2026-07-03T10:00:00Z', 'in_transit');

  PERFORM pg_temp.expect('before the term: nothing', pg_temp.ident('o_main', '2026-07-10T12:00:00Z'), '- sup=0');
  PERFORM pg_temp.expect('before the term: why', pg_temp.excl('no_pickup'), 'not_due');
  PERFORM pg_temp.expect('day 15 (the existing alert day) is not a candidate', pg_temp.ident('o_main', '2026-07-17T18:00:00Z'), '- sup=0');
  PERFORM pg_temp.expect('day 15: why', pg_temp.excl('no_pickup'), 'not_due');
  PERFORM pg_temp.expect('day 16, Shalom has not answered since: no candidate', pg_temp.ident('o_main', '2026-07-18T05:00:00Z'), '- sup=0');
  PERFORM pg_temp.expect('day 16: why', pg_temp.excl('no_pickup'), 'awaiting_confirmation');
  PERFORM pg_temp.expect('nothing recorded yet', (SELECT count(*)::text FROM recovery_candidates), '0');

  -- Shalom answers on the due day (everything except the orders that must differ)
  FOREACH k IN ARRAY v_dest LOOP
    IF k NOT IN ('o_picked', 'o_amb') THEN PERFORM pg_temp.answer(k); END IF;
  END LOOP;
  PERFORM pg_temp.poll('o_picked', '2026-07-18T13:00:00Z', 'delivered');
  PERFORM pg_temp.poll('o_amb', '2026-07-18T13:00:00Z', 'at_destination', NULL, '{"entregado":"[obj]"}');

  -- ---------------- A. not picked up: the candidate and its record ----------------
  PERFORM pg_temp.expect('day 16, answered: candidate', pg_temp.ident('o_main', v_now), 'no_pickup/at_destination/new sup=0');
  PERFORM pg_temp.expect('one live row', pg_temp.cand('o_main'), 'no_pickup/at_destination/identified');
  PERFORM pg_temp.expect('who and which rules', (SELECT identified_by_role || ':' || rules_version || ':' || (identified_by = pg_temp.uid('logi'))::text FROM recovery_candidates WHERE order_id = pg_temp.uid('o_main')), 'logistics:1:true');
  PERFORM pg_temp.expect('the blockers: only the pending business rules', (SELECT array_to_string(blockers, ',') FROM recovery_candidates WHERE order_id = pg_temp.uid('o_main')), 'business_rules_pending');
  PERFORM pg_temp.expect('categories only, no amounts or personal data', (SELECT string_agg(kk, ',' ORDER BY kk) FROM recovery_candidates c, jsonb_object_keys(c.evidence) kk WHERE c.order_id = pg_temp.uid('o_main')),
    'arrival_date,arrival_id,date_basis,days_since_arrival,due_date,entered_source,financial_status,has_confirmed_payment,has_unconfirmed_payment,pickup_state,shipment_status,tracking_state');
  PERFORM pg_temp.expect('the evidence of the arrival', (SELECT (evidence->>'arrival_date') || ':' || (evidence->>'days_since_arrival') || ':' || (evidence->>'date_basis') FROM recovery_candidates WHERE order_id = pg_temp.uid('o_main')), '2026-07-02:16:zoned_timestamp');
  PERFORM pg_temp.expect('the guide is masked, never whole', (SELECT (guide_masked <> '12345678' AND guide_masked <> '' AND char_length(guide_hash) = 12)::text FROM recovery_candidates WHERE order_id = pg_temp.uid('o_main')), 'true');
  PERFORM pg_temp.expect('a repeat answers the same row', pg_temp.ident('o_main', v_now), 'no_pickup/at_destination/old sup=0');
  PERFORM pg_temp.expect('days later, still the same row', pg_temp.ident('o_main', '2026-07-25T14:00:00Z', 'sup'), 'no_pickup/at_destination/old sup=0');
  PERFORM pg_temp.expect('one row after repeats', (SELECT count(*)::text FROM recovery_candidates WHERE order_id = pg_temp.uid('o_main')), '1');

  -- ---------------- exclusions ----------------
  PERFORM pg_temp.expect('delivered by Shalom', pg_temp.ident('o_picked', v_now), '- sup=0');
  PERFORM pg_temp.expect('delivered: why', pg_temp.excl('no_pickup') || '/' || pg_temp.excl('cancellation_review'), 'picked_up/picked_up');
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o_manual'), pg_temp.uid('acc'), '2026-07-18T13:10:00Z', 'synthetic');
  PERFORM pg_temp.expect('delivered by hand', pg_temp.ident('o_manual', v_now), '- sup=0');
  PERFORM pg_temp.expect('by hand: why', pg_temp.excl('no_pickup'), 'picked_up');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel'), 'synthetic', pg_temp.uid('sup'), 'synthetic', 0, FALSE);
  PERFORM pg_temp.expect('cancelled order', pg_temp.ident('o_cancel', v_now), '- sup=0');
  PERFORM pg_temp.expect('cancelled: why', pg_temp.excl('no_pickup'), 'cancelled');
  INSERT INTO order_finalizations (order_id, account_id, finalized_at, source) VALUES (pg_temp.uid('o_final'), pg_temp.uid('acc'), '2026-07-18T13:10:00Z', 'qa_simulation');
  PERFORM pg_temp.expect('finalised order', pg_temp.ident('o_final', v_now), '- sup=0');
  PERFORM pg_temp.expect('finalised: why', pg_temp.excl('no_pickup'), 'closed');
  r := pg_temp.svc(format('select public.stop_order_shipment(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_stop'), 'manual', '2026-07-18T13:10:00Z'::timestamptz));
  PERFORM pg_temp.expect('fixture: tracking stopped', r->>'changed', 'true');
  PERFORM pg_temp.expect('stopped tracking', pg_temp.ident('o_stop', v_now), '- sup=0');
  PERFORM pg_temp.expect('stopped: why', pg_temp.excl('no_pickup'), 'tracking_stopped');
  r := public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_corr'), '87654321', 'ZZ99', NULL, '2026-07-18T13:30:00Z');
  PERFORM pg_temp.expect('fixture: guide corrected', r->>'changed', 'true');
  PERFORM pg_temp.poll('o_corr', '2026-07-18T13:45:00Z', 'at_destination', '2026-07-18T13:40:00Z');
  PERFORM pg_temp.expect('guide changed after arriving: ambiguous, no candidate', pg_temp.ident('o_corr', v_now), '- sup=0');
  PERFORM pg_temp.expect('ambiguous guide: why', pg_temp.excl('no_pickup'), 'guide_change_ambiguous');
  PERFORM pg_temp.expect('a date in a doubtful format', pg_temp.ident('o_slash', v_now), '- sup=0');
  PERFORM pg_temp.expect('doubtful date: why', pg_temp.excl('no_pickup'), 'no_reliable_date');
  PERFORM pg_temp.expect('only WACRM observed the arrival', pg_temp.ident('o_obs', v_now), '- sup=0');
  PERFORM pg_temp.expect('observed only: why', pg_temp.excl('no_pickup'), 'no_reliable_date');
  PERFORM pg_temp.expect('Shalom dated a delivery without flagging it', pg_temp.ident('o_amb', v_now), '- sup=0');
  PERFORM pg_temp.expect('delivery ambiguity: why', pg_temp.excl('no_pickup'), 'delivery_ambiguous');
  PERFORM pg_temp.expect('in transit, no request: nothing', pg_temp.ident('o_transit', v_now), '- sup=0');
  PERFORM pg_temp.expect('in transit: why', pg_temp.excl('no_pickup') || '/' || pg_temp.excl('cancellation_review'), 'not_at_destination/no_open_request');
  PERFORM pg_temp.expect('no shipment at all', pg_temp.ident('o_vouch', v_now), '- sup=0');
  PERFORM pg_temp.expect('no shipment: why', pg_temp.excl('no_pickup'), 'no_shipment');
  PERFORM pg_temp.expect('the carrier can only be Shalom', pg_temp.own(format(
    'update order_shipments set carrier = %L where order_id = %L', 'other', pg_temp.uid('o_main'))), 'ERR:23514');
  PERFORM pg_temp.expect('none of those produced a row', (SELECT count(*)::text FROM recovery_candidates WHERE order_id <> pg_temp.uid('o_main')), '0');

  -- ---------------- B. late-cancellation review ----------------
  INSERT INTO late_cancellation_settings (account_id, requests_enabled) VALUES (pg_temp.uid('acc'), TRUE);
  PERFORM pg_temp.poll('o_btr', '2026-07-03T10:00:00Z', 'in_transit');
  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'rc-btr', pg_temp.uid('o_btr'), 'el cliente ya no lo quiere'));
  PERFORM pg_temp.expect('fixture: request in transit', r->>'situation', 'in_transit');
  PERFORM pg_temp.expect('in transit: a cancellation review, not goods at the destination', pg_temp.ident('o_btr', v_now), 'cancellation_review/in_transit/new sup=0');
  PERFORM pg_temp.expect('in transit: nothing is "at destination"', (SELECT count(*)::text FROM recovery_candidates WHERE order_id = pg_temp.uid('o_btr') AND location = 'at_destination'), '0');
  PERFORM pg_temp.expect('in transit: not a no-pickup either', pg_temp.excl('no_pickup'), 'not_at_destination');
  PERFORM pg_temp.expect('the review names its request', (SELECT (late_cancellation_request_id = (SELECT id FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_btr')))::text
                                                              || ':' || (evidence->>'request_situation') FROM recovery_candidates WHERE order_id = pg_temp.uid('o_btr')), 'true:in_transit');
  PERFORM pg_temp.expect('an unapproved cancellation blocks', (SELECT array_to_string(blockers, ',') FROM recovery_candidates WHERE order_id = pg_temp.uid('o_btr')), 'business_rules_pending,cancellation_unapproved');
  PERFORM pg_temp.expect('a repeat is the same row', pg_temp.ident('o_btr', v_now), 'cancellation_review/in_transit/old sup=0');
  -- it reaches the destination (Shalom dates it 07-02 and answers on the due day)
  PERFORM pg_temp.poll('o_btr', '2026-07-18T13:00:00Z', 'at_destination', '2026-07-02T15:00:00Z');
  PERFORM pg_temp.expect('now at the destination: the in-transit review is replaced', pg_temp.ident('o_btr', v_now), 'cancellation_review/at_destination/new,no_pickup/at_destination/new sup=1');
  PERFORM pg_temp.expect('history of the order', pg_temp.cand('o_btr'),
    'cancellation_review/at_destination/identified,cancellation_review/in_transit/superseded/location_changed,no_pickup/at_destination/identified');
  PERFORM pg_temp.expect('the no-pickup row is blocked by the open request', (SELECT array_to_string(blockers, ',') FROM recovery_candidates WHERE order_id = pg_temp.uid('o_btr') AND reason = 'no_pickup'),
    'business_rules_pending,cancellation_unapproved');

  PERFORM pg_temp.poll('o_bslash', '2026-07-02T15:30:00Z', 'at_destination', '2026-07-02T15:00:00Z', '{"destino_fecha":"05/07/2026"}');
  PERFORM pg_temp.poll('o_bslash', '2026-07-18T13:00:00Z', 'at_destination');
  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'rc-bslash', pg_temp.uid('o_bslash'), 'motivo'));
  PERFORM pg_temp.expect('fixture: request at destination', r->>'situation', 'at_destination');
  PERFORM pg_temp.expect('at destination with a doubtful date: no review', pg_temp.ident('o_bslash', v_now), '- sup=0');
  PERFORM pg_temp.expect('doubtful date: why', pg_temp.excl('cancellation_review'), 'no_reliable_date');

  PERFORM pg_temp.poll('o_bpay', '2026-07-03T10:00:00Z', 'in_transit');
  r := pg_temp.svc(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_bpay'), 'rc-pay-1', '5', 'advance', now()));
  v_pay := (r->>'payment_id')::uuid;
  r := pg_temp.svc(format('select public.confirm_order_payment(%L,%L,%L,1)', pg_temp.uid('acc'), pg_temp.uid('sup'), v_pay));
  PERFORM pg_temp.expect('fixture: a confirmed advance', r->>'financial_status', 'partially_paid');
  r := pg_temp.svc(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_bpay'), 'rc-pay-2', '5', 'advance', now()));
  PERFORM pg_temp.expect('fixture: an unconfirmed advance', r->>'status', 'recorded');
  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'rc-bpay', pg_temp.uid('o_bpay'), 'motivo'));
  PERFORM pg_temp.expect('with money in play', pg_temp.ident('o_bpay', v_now), 'cancellation_review/in_transit/new sup=0');
  PERFORM pg_temp.expect('every blocker', (SELECT array_to_string(blockers, ',') FROM recovery_candidates WHERE order_id = pg_temp.uid('o_bpay')),
    'business_rules_pending,unreconciled_payment,refund_possible,cancellation_unapproved');
  PERFORM pg_temp.expect('only categories of money: no amounts', (SELECT (evidence->>'has_confirmed_payment') || ':' || (evidence->>'has_unconfirmed_payment') || ':' || (evidence->>'financial_status')
                                                                    FROM recovery_candidates WHERE order_id = pg_temp.uid('o_bpay')), 'true:true:partially_paid');
  PERFORM pg_temp.expect('the live blockers agree', (pg_temp.svc(format('select to_jsonb(public.recovery_candidate_blockers(%L,%L))', pg_temp.uid('acc'), pg_temp.uid('o_bpay'))))::text,
    '["business_rules_pending", "unreconciled_payment", "refund_possible", "cancellation_unapproved"]');

  PERFORM pg_temp.poll('o_bclose', '2026-07-03T10:00:00Z', 'in_transit');
  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'rc-bclose', pg_temp.uid('o_bclose'), 'motivo'));
  PERFORM pg_temp.expect('a review to close', pg_temp.ident('o_bclose', v_now), 'cancellation_review/in_transit/new sup=0');
  SELECT incident_id INTO v_inc FROM late_cancellation_requests WHERE order_id = pg_temp.uid('o_bclose');
  r := pg_temp.svc(format('select public.assign_logistics_incident(%L,%L,%L,%L,1,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'rc-assign', v_inc, pg_temp.uid('sup')));
  r := pg_temp.svc(format('select public.resolve_logistics_incident(%L,%L,%L,%L,2,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'rc-resolve', v_inc, 'closed by a person'));
  PERFORM pg_temp.expect('fixture: the incident is closed', r->>'status', 'resolved');
  PERFORM pg_temp.expect('request closed: the review is superseded', pg_temp.ident('o_bclose', v_now), '- sup=1');
  PERFORM pg_temp.expect('request closed: why', pg_temp.excl('cancellation_review'), 'no_open_request');
  PERFORM pg_temp.expect('request closed: the record', pg_temp.cand('o_bclose'), 'cancellation_review/in_transit/superseded/request_closed');

  PERFORM pg_temp.poll('o_bcancel', '2026-07-03T10:00:00Z', 'in_transit');
  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'rc-bcancel', pg_temp.uid('o_bcancel'), 'motivo'));
  PERFORM pg_temp.expect('a review that will be overtaken by a cancellation', pg_temp.ident('o_bcancel', v_now), 'cancellation_review/in_transit/new sup=0');
  r := pg_temp.svc(format('select public.cancel_order_confirmation(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o_bcancel'), 'synthetic'));
  PERFORM pg_temp.expect('fixture: the existing cancellation works', r->>'changed', 'true');
  PERFORM pg_temp.expect('cancelled: the review is superseded', pg_temp.ident('o_bcancel', v_now), '- sup=1');
  PERFORM pg_temp.expect('cancelled: the record', pg_temp.cand('o_bcancel'), 'cancellation_review/in_transit/superseded/cancelled');

  r := pg_temp.svc(format('select public.request_late_cancellation(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), 'rc-vouch', pg_temp.uid('o_vouch'), 'motivo'));
  PERFORM pg_temp.expect('fixture: a request before any shipment', r->>'situation', 'voucher');
  PERFORM pg_temp.expect('no shipment: no review', pg_temp.ident('o_vouch', v_now), '- sup=0');
  PERFORM pg_temp.expect('no shipment: why', pg_temp.excl('cancellation_review'), 'no_shipment');

  -- ---------------- the state changes after a candidate was identified ----------------
  PERFORM pg_temp.expect('o_pick2: identified', pg_temp.ident('o_pick2', v_now), 'no_pickup/at_destination/new sup=0');
  PERFORM pg_temp.poll('o_pick2', '2026-07-18T13:30:00Z', 'delivered');
  PERFORM pg_temp.expect('picked up afterwards: superseded', pg_temp.ident('o_pick2', v_now), '- sup=1');
  PERFORM pg_temp.expect('picked up: the record', pg_temp.cand('o_pick2'), 'no_pickup/at_destination/superseded/picked_up');

  PERFORM pg_temp.expect('o_cancel2: identified', pg_temp.ident('o_cancel2', v_now), 'no_pickup/at_destination/new sup=0');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel2'), 'synthetic', pg_temp.uid('sup'), 'synthetic', 0, FALSE);
  PERFORM pg_temp.expect('cancelled afterwards: superseded', pg_temp.ident('o_cancel2', v_now), '- sup=1');
  PERFORM pg_temp.expect('cancelled: the record', pg_temp.cand('o_cancel2'), 'no_pickup/at_destination/superseded/cancelled');

  PERFORM pg_temp.expect('o_stop2: identified', pg_temp.ident('o_stop2', v_now), 'no_pickup/at_destination/new sup=0');
  r := pg_temp.svc(format('select public.stop_order_shipment(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_stop2'), 'manual', '2026-07-18T13:40:00Z'::timestamptz));
  PERFORM pg_temp.expect('tracking stopped afterwards: superseded', pg_temp.ident('o_stop2', v_now), '- sup=1');
  PERFORM pg_temp.expect('stopped: the record', pg_temp.cand('o_stop2'), 'no_pickup/at_destination/superseded/tracking_stopped');

  PERFORM pg_temp.expect('o_corr2: identified', pg_temp.ident('o_corr2', v_now), 'no_pickup/at_destination/new sup=0');
  r := public.correct_order_shipment_identifier(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_corr2'), '87654321', 'ZZ99', NULL, '2026-07-18T13:30:00Z');
  PERFORM pg_temp.expect('guide corrected afterwards: superseded', pg_temp.ident('o_corr2', v_now), '- sup=1');
  PERFORM pg_temp.expect('guide corrected: the record', pg_temp.cand('o_corr2'), 'no_pickup/at_destination/superseded/guide_changed');
  PERFORM pg_temp.poll('o_corr2', '2026-07-18T13:45:00Z', 'at_destination', '2026-07-18T13:40:00Z');
  PERFORM pg_temp.expect('the new guide at destination is ambiguous: nothing new', pg_temp.ident('o_corr2', v_now), '- sup=0');
  PERFORM pg_temp.expect('new guide: why', pg_temp.excl('no_pickup'), 'guide_change_ambiguous');

  -- a new episode at the destination: the old basis is closed, the new one is recorded
  PERFORM pg_temp.expect('o_ep: identified', pg_temp.ident('o_ep', v_now), 'no_pickup/at_destination/new sup=0');
  UPDATE order_shipments SET destination_episode = 2 WHERE order_id = pg_temp.uid('o_ep');
  PERFORM pg_temp.expect('a new destination episode: new basis, old one superseded', pg_temp.ident('o_ep', v_now), 'no_pickup/at_destination/new sup=1');
  PERFORM pg_temp.expect('new episode: the record', pg_temp.cand('o_ep'), 'no_pickup/at_destination/identified,no_pickup/at_destination/superseded/new_episode');
  PERFORM pg_temp.expect('new episode: a repeat changes nothing', pg_temp.ident('o_ep', v_now), 'no_pickup/at_destination/old sup=0');

  -- ---------------- a payment still unreconciled ----------------
  r := pg_temp.svc(format('select public.register_order_payment(%L,%L,%L,%L,%L,%L,NULL,NULL,%L,NULL,NULL)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_apay'), 'rc-pay-3', '5', 'advance', now()));
  PERFORM pg_temp.expect('fixture: an unconfirmed advance', r->>'status', 'recorded');
  PERFORM pg_temp.expect('not picked up with money unreconciled', pg_temp.ident('o_apay', v_now), 'no_pickup/at_destination/new sup=0');
  PERFORM pg_temp.expect('blocked for any later operation', (SELECT array_to_string(blockers, ',') FROM recovery_candidates WHERE order_id = pg_temp.uid('o_apay')), 'business_rules_pending,unreconciled_payment');

  -- ---------------- dismissal ----------------
  PERFORM pg_temp.expect('o_dis: identified', pg_temp.ident('o_dis', v_now), 'no_pickup/at_destination/new sup=0');
  v_id := pg_temp.cid('o_dis');
  PERFORM pg_temp.expect('commercial cannot dismiss', pg_temp.dismiss(v_id, 'x', 'comm'), 'ERR:42501');
  PERFORM pg_temp.expect('a reason is required', pg_temp.dismiss(v_id, '   '), 'ERR:22023');
  PERFORM pg_temp.expect('dismissed', pg_temp.dismiss(v_id, 'no relevante para la prueba'), 'changed=true dismissed');
  PERFORM pg_temp.expect('the same dismissal again', pg_temp.dismiss(v_id, 'no relevante para la prueba'), 'changed=false dismissed');
  PERFORM pg_temp.expect('another reason: already closed', pg_temp.dismiss(v_id, 'otro motivo'), 'no:not_identified');
  PERFORM pg_temp.expect('an unknown candidate', pg_temp.dismiss(gen_random_uuid(), 'x'), 'no:not_found');
  PERFORM pg_temp.expect('the same basis is not identified again', pg_temp.ident('o_dis', v_now), 'no_pickup/at_destination/old sup=0');
  PERFORM pg_temp.expect('dismissed: the record', pg_temp.cand('o_dis'), 'no_pickup/at_destination/dismissed/no relevante para la prueba');
  PERFORM pg_temp.expect('a superseded row cannot be dismissed', pg_temp.dismiss((SELECT id FROM recovery_candidates WHERE order_id = pg_temp.uid('o_pick2')), 'x'), 'no:not_identified');
  PERFORM pg_temp.expect('dismissing changed no order', (SELECT count(*)::text FROM order_cancellations WHERE account_id = pg_temp.uid('acc')), '3');

  -- ---------------- isolation between accounts ----------------
  INSERT INTO recovery_candidate_settings (account_id, identification_enabled) VALUES (pg_temp.uid('accb'), TRUE);
  PERFORM pg_temp.arrive('o_b', 'accb');
  PERFORM pg_temp.answer('o_b', 'accb');
  PERFORM pg_temp.expect('another account cannot name our order', pg_temp.ident('o_main', v_now, 'foreign', 'accb'), 'ERR:42501');
  PERFORM pg_temp.expect('our actor cannot name theirs', pg_temp.ident('o_b', v_now, 'logi', 'acc'), 'ERR:42501');
  PERFORM pg_temp.expect('the other account identifies its own', pg_temp.ident('o_b', v_now, 'foreign', 'accb'), 'no_pickup/at_destination/new sup=0');
  PERFORM pg_temp.expect('another account cannot dismiss ours', pg_temp.dismiss(pg_temp.cid('o_main'), 'x', 'foreign', 'accb'), 'no:not_found');
  PERFORM pg_temp.expect('the other account reads only its own row', pg_temp.run('foreign', 'select count(*) from recovery_candidates'), '1');
  PERFORM pg_temp.expect('logistics reads ours', pg_temp.run('logi', 'select count(*) from recovery_candidates'), (SELECT count(*)::text FROM recovery_candidates WHERE account_id = pg_temp.uid('acc')));
  PERFORM pg_temp.expect('commercial reads none', pg_temp.run('comm', 'select count(*) from recovery_candidates'), '0');
  PERFORM pg_temp.expect('commercial reads no settings', pg_temp.run('comm', 'select count(*) from recovery_candidate_settings'), '0');
  PERFORM pg_temp.expect('a user cannot run the identification', pg_temp.run('sup', format('select public.identify_recovery_candidates(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('o_main'))), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot dismiss', pg_temp.run('sup', format('select public.dismiss_recovery_candidate(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.cid('o_main'), 'x')), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot read the live blockers', pg_temp.run('sup', format('select public.recovery_candidate_blockers(%L,%L)', pg_temp.uid('acc'), pg_temp.uid('o_main'))), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot call the internal writer', pg_temp.run('sup', 'select public.recovery_candidates_add(null,null,null,null,null,null,null,null,null,null,null,null)'), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot switch it on', pg_temp.run('sup', 'update recovery_candidate_settings set identification_enabled = true returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot write rows', pg_temp.run('sup', format('insert into recovery_candidates (account_id) values (%L) returning 1', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot change rows', pg_temp.run('sup', 'update recovery_candidates set status = ''dismissed'' returning 1'), 'ERR:42501');
  PERFORM pg_temp.expect('a user cannot delete rows', pg_temp.run('sup', 'delete from recovery_candidates returning 1'), 'ERR:42501');

  -- ---------------- rows are evidence ----------------
  PERFORM pg_temp.expect('the evidence is never rewritten', pg_temp.own(format('update recovery_candidates set evidence = %L where id = %L', '{}', pg_temp.cid('o_main'))), 'ERR:42501');
  PERFORM pg_temp.expect('nor the blockers', pg_temp.own(format('update recovery_candidates set blockers = ARRAY[%L, %L] where id = %L', 'business_rules_pending', 'unreconciled_payment', pg_temp.cid('o_main'))), 'ERR:42501');
  PERFORM pg_temp.expect('a closed row is final', pg_temp.own(format('update recovery_candidates set status = %L, closed_at = NULL, closed_by = NULL, closed_reason = NULL where id = %L', 'identified', v_id)), 'ERR:42501');
  PERFORM pg_temp.expect('nor its reason', pg_temp.own(format('update recovery_candidates set closed_reason = %L where id = %L', 'otro', v_id)), 'ERR:42501');
  PERFORM pg_temp.expect('a superseded row only takes a known reason', pg_temp.own(format(
    'update recovery_candidates set status = %L, closed_at = now(), closed_by = %L, closed_reason = %L where id = %L', 'superseded', pg_temp.uid('sup'), 'texto libre', pg_temp.cid('o_apay'))), 'ERR:23514');
  PERFORM pg_temp.expect('the row stayed identified', (SELECT status FROM recovery_candidates WHERE id = pg_temp.cid('o_apay')), 'identified');
  PERFORM pg_temp.expect('one live row per basis', pg_temp.own(format(
    'insert into recovery_candidates (account_id, order_id, shipment_id, identifier_version, destination_episode, guide_hash, guide_masked, reason, location, late_cancellation_request_id, rules_version, evidence, blockers, identified_by, identified_by_name, identified_by_role, identified_at) '
    'select account_id, order_id, shipment_id, identifier_version, destination_episode, guide_hash, guide_masked, reason, location, late_cancellation_request_id, rules_version, evidence, blockers, identified_by, identified_by_name, identified_by_role, identified_at '
    'from recovery_candidates where id = %L', pg_temp.cid('o_main'))), 'ERR:23505');
END $$;

CREATE FUNCTION pg_temp.ins(p_reason text, p_loc text, p_request text, p_blockers text, p_rules int, p_status text DEFAULT 'identified', p_closed text DEFAULT 'NULL') RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.own(format(
    'insert into recovery_candidates (account_id, order_id, shipment_id, identifier_version, destination_episode, guide_hash, guide_masked, reason, location, late_cancellation_request_id, rules_version, evidence, blockers, status, closed_at, identified_by, identified_by_name, identified_by_role, identified_at) '
    'values (%L, %L, gen_random_uuid(), 1, 77, %L, %L, %L, %L, %s, %s, %L, %s, %L, %s, %L, %L, %L, now())',
    pg_temp.uid('acc'), pg_temp.uid('o_main'), 'h', 'm', p_reason, p_loc, p_request, p_rules, '{}', p_blockers, p_status, p_closed, pg_temp.uid('sup'), 'n', 'r'))
$$;

DO $$
DECLARE v_now CONSTANT timestamptz := '2026-07-18T14:00:00Z';
BEGIN
  -- ---------------- the shape of a row ----------------
  PERFORM pg_temp.expect('a no-pickup is at the destination', pg_temp.ins('no_pickup', 'in_transit', 'NULL', 'ARRAY[''business_rules_pending'']', 1), 'ERR:23514');
  PERFORM pg_temp.expect('an unknown reason', pg_temp.ins('resale', 'at_destination', 'NULL', 'ARRAY[''business_rules_pending'']', 1), 'ERR:23514');
  PERFORM pg_temp.expect('a no-pickup has no request', pg_temp.ins('no_pickup', 'at_destination', quote_literal(gen_random_uuid()::text) || '::uuid', 'ARRAY[''business_rules_pending'']', 1), 'ERR:23514');
  PERFORM pg_temp.expect('a cancellation review names its request', pg_temp.ins('cancellation_review', 'in_transit', 'NULL', 'ARRAY[''business_rules_pending'']', 1), 'ERR:23514');
  PERFORM pg_temp.expect('the pending business rules are always a blocker', pg_temp.ins('no_pickup', 'at_destination', 'NULL', 'ARRAY[''unreconciled_payment'']', 1), 'ERR:23514');
  PERFORM pg_temp.expect('only known blockers', pg_temp.ins('no_pickup', 'at_destination', 'NULL', 'ARRAY[''business_rules_pending'', ''authorised'']', 1), 'ERR:23514');
  PERFORM pg_temp.expect('rules are versioned', pg_temp.ins('no_pickup', 'at_destination', 'NULL', 'ARRAY[''business_rules_pending'']', 0), 'ERR:23514');
  PERFORM pg_temp.expect('an identified row is not closed', pg_temp.ins('no_pickup', 'at_destination', 'NULL', 'ARRAY[''business_rules_pending'']', 1, 'identified', quote_literal(now()::text)), 'ERR:23514');
  PERFORM pg_temp.expect('a status outside the three', pg_temp.ins('no_pickup', 'at_destination', 'NULL', 'ARRAY[''business_rules_pending'']', 1, 'reserved'), 'ERR:23514');

  -- ---------------- off again ----------------
  UPDATE recovery_candidate_settings SET identification_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('switched off again: disabled', pg_temp.ident('o_main', v_now), 'no:disabled');
  PERFORM pg_temp.expect('switched off: dismissal disabled', pg_temp.dismiss(pg_temp.cid('o_main'), 'x'), 'no:disabled');
  PERFORM pg_temp.expect('switched off: the rows stay', (SELECT status FROM recovery_candidates WHERE id = pg_temp.cid('o_main')), 'identified');
  UPDATE recovery_candidate_settings SET identification_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('switched on: the same row', pg_temp.ident('o_main', v_now), 'no_pickup/at_destination/old sup=0');

  -- ---------------- nothing else changed ----------------
  PERFORM pg_temp.expect('no cancellation was ever created by an identification', (SELECT count(*)::text FROM order_cancellations WHERE account_id = pg_temp.uid('acc')), '3');
  PERFORM pg_temp.expect('no incident of ours came from an identification', (SELECT count(*)::text FROM logistics_incidents WHERE account_id = pg_temp.uid('acc') AND type_code <> 'AUD-12'), '0');
  PERFORM pg_temp.expect('no message to a person', (SELECT count(*)::text FROM order_shipment_messages WHERE account_id = pg_temp.uid('acc')), '0');
END $$;

SELECT 'RECOVERY_CANDIDATES=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
