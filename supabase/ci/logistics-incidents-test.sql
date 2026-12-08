-- Behaviour test for 20261208000000_logistics_incidents (Fase 3 · F3-01A). Run against a database that already has ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/logistics-incidents-test.sql
-- One transaction that ends in ROLLBACK, synthetic users / accounts / orders only: nothing persists.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid; c uuid; conv uuid; d uuid; o uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','sup','logi','logi2','comm','none','viewer','foreign','tmp'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'inc-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc   FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  INSERT INTO ids SELECT 'acc_t', account_id FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'tmp');
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','logi','logi2','comm','none'));
  UPDATE profiles SET account_id = acc, account_role = 'viewer' WHERE user_id = (SELECT v FROM ids WHERE k = 'viewer');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','foreign','tmp'));
  UPDATE profiles SET operational_role = 'logistics'  WHERE user_id IN (SELECT v FROM ids WHERE k IN ('logi','logi2','viewer'));
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = (SELECT v FROM ids WHERE k = 'comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ids WHERE k IN ('acc','acc_f','acc_t')
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;

  FOREACH kk IN ARRAY ARRAY['o1','o2','of','ot'] LOOP
    o := gen_random_uuid(); c := gen_random_uuid(); conv := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name)
      SELECT c, (SELECT v FROM ids WHERE k = CASE kk WHEN 'of' THEN 'foreign' WHEN 'ot' THEN 'tmp' ELSE 'owner' END),
             (SELECT v FROM ids WHERE k = CASE kk WHEN 'of' THEN 'acc_f' WHEN 'ot' THEN 'acc_t' ELSE 'acc' END), '5190' || floor(random()*1e8)::bigint, 'INC ' || kk;
    INSERT INTO conversations (id, user_id, account_id, contact_id)
      SELECT conv, x.user_id, x.account_id, x.id FROM contacts x WHERE x.id = c;
    INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      SELECT o, x.account_id, conv, 'INC ' || kk, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'INC-' || kk, 'held' FROM contacts x WHERE x.id = c;
    INSERT INTO ids VALUES (kk, o);
    d := gen_random_uuid();
    INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (d, conv, 'customer', 'text', 'synthetic');
    INSERT INTO ids VALUES ('msg_' || kk, d);
  END LOOP;

  -- one bulk voucher without order per account, one non-voucher-free reference for AUD-13
  FOREACH kk IN ARRAY ARRAY['v1','vf'] LOOP
    d := gen_random_uuid();
    INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
      SELECT d, a.v, NULL, 'voucher', 'pending_review', 'pending', 'INC-' || kk, 'account-' || a.v || '/orders/unassigned/vouchers/' || d || '/v.pdf', 'v.pdf', 'application/pdf', 10,
             encode(sha256(convert_to(kk, 'UTF8')), 'hex'), 'upload', (SELECT v FROM ids WHERE k = CASE kk WHEN 'vf' THEN 'foreign' ELSE 'sup' END)
        FROM ids a WHERE a.k = CASE kk WHEN 'vf' THEN 'acc_f' ELSE 'acc' END;
    INSERT INTO ids VALUES (kk, d);
  END LOOP;
END $$;

-- Fingerprint of everything the incident functions must never touch.
CREATE FUNCTION pg_temp.business() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_confirmations x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_documents x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_financials x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_payments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.order_id) FROM order_logistics x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipments x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM order_shipment_events x),
    (SELECT string_agg(to_jsonb(x)::text, ',' ORDER BY x.id) FROM notifications x)))
$$;
CREATE TEMP TABLE before_business AS SELECT pg_temp.business() AS h;

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

-- Backend path: the statement runs as service_role (the only role allowed to execute the functions). Errors come back as {"err": SQLSTATE:message}.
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

-- Browser path: authenticated session of p_caller, RLS applies.
CREATE FUNCTION pg_temp.run(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_caller); r text; n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    IF p_sql ILIKE 'select%' THEN
      EXECUTE p_sql INTO r;
    ELSE
      EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; r := n::text;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    r := 'ERR:' || SQLSTATE;
  END;
  RESET ROLE;
  RETURN r;
END $$;

-- Owner-level attempt (bypasses grants and RLS): only the guard triggers / constraints can stop it.
CREATE FUNCTION pg_temp.own(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; RETURN n::text;
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERR:' || SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.sm(j jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT CASE
    WHEN j ? 'err' THEN 'ERR:' || (j->>'err')
    WHEN (j->>'ok') = 'true' THEN 'ok' || COALESCE(':created=' || (j->>'created'), '') || ':changed=' || (j->>'changed') || ':' || (j->>'status') || ':v' || (j->>'row_version') || COALESCE(':replayed=' || (j->>'replayed'), '')
    ELSE 'no:' || (j->>'reason')
  END $$;

CREATE FUNCTION pg_temp.create_inc(p_actor text, p_acc text, p_key text, p_type text, p_kind text, p_subject text, p_cause_key text DEFAULT '', p_evidence jsonb DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('select public.create_logistics_incident(%L,%L,%L,%L,%L,%L,%L,%L,NULL,NULL,%L)',
    pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_key, p_type, p_kind, pg_temp.uid(p_subject), p_cause_key, 'synthetic cause', p_evidence))
$$;
CREATE FUNCTION pg_temp.assign(p_actor text, p_key text, p_inc uuid, p_version int, p_assignee text, p_acc text DEFAULT 'acc') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('select public.assign_logistics_incident(%L,%L,%L,%L,%s,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_key, p_inc, p_version, pg_temp.uid(p_assignee), 'call the customer'))
$$;
CREATE FUNCTION pg_temp.resolve(p_actor text, p_key text, p_inc uuid, p_version int, p_resolution text DEFAULT 'checked', p_evidence jsonb DEFAULT NULL, p_acc text DEFAULT 'acc') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('select public.resolve_logistics_incident(%L,%L,%L,%L,%s,%L,%L)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_key, p_inc, p_version, p_resolution, p_evidence))
$$;
CREATE FUNCTION pg_temp.reopen(p_actor text, p_key text, p_inc uuid, p_version int, p_reason text, p_evidence jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('select public.reopen_logistics_incident(%L,%L,%L,%L,%s,%L,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor), p_key, p_inc, p_version, p_reason, p_evidence))
$$;
CREATE FUNCTION pg_temp.evid(p_actor text, p_key text, p_inc uuid, p_evidence jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.svc(format('select public.add_logistics_incident_evidence(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor), p_key, p_inc, p_evidence))
$$;

DO $$
DECLARE
  note jsonb := '[{"kind":"note","note":"synthetic note"}]';
  r jsonb; i1 uuid; i2 uuid; i3 uuid; iv uuid; iff uuid; it uuid;
BEGIN
  -- ---------------- catalogue and default OFF ----------------
  PERFORM pg_temp.expect('catalogue has AUD-01..AUD-14', (SELECT count(*) || ':' || min(code) || ':' || max(code) FROM logistics_incident_types), '14:AUD-01:AUD-14');
  PERFORM pg_temp.expect('no account enabled by the migration', (SELECT count(*)::text FROM logistics_incident_settings WHERE enabled), '0');
  PERFORM pg_temp.expect('without a settings row every write is refused', pg_temp.sm(pg_temp.create_inc('sup','acc','k-off','AUD-04','order','o1')), 'ERR:42501:feature_disabled');
  INSERT INTO logistics_incident_settings (account_id) SELECT v FROM ids WHERE k = 'acc';
  PERFORM pg_temp.expect('a settings row is disabled by default', pg_temp.sm(pg_temp.create_inc('sup','acc','k-off','AUD-04','order','o1')), 'ERR:42501:feature_disabled');
  PERFORM pg_temp.svc(format('update public.logistics_incident_settings set enabled = true where account_id = %L returning to_jsonb(account_id)', pg_temp.uid('acc')));
  INSERT INTO logistics_incident_settings (account_id, enabled) SELECT v, TRUE FROM ids WHERE k IN ('acc_f','acc_t');

  -- ---------------- permissions on create ----------------
  PERFORM pg_temp.expect('commercial cannot create', pg_temp.sm(pg_temp.create_inc('comm','acc','k-p1','AUD-04','order','o1')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('no area cannot create', pg_temp.sm(pg_temp.create_inc('none','acc','k-p2','AUD-04','order','o1')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('viewer with logistics area cannot create', pg_temp.sm(pg_temp.create_inc('viewer','acc','k-p3','AUD-04','order','o1')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('another account supervisor cannot create here', pg_temp.sm(pg_temp.create_inc('foreign','acc','k-p4','AUD-04','order','o1')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('foreign order refused', pg_temp.sm(pg_temp.create_inc('sup','acc','k-p5','AUD-04','order','of')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('foreign voucher refused', pg_temp.sm(pg_temp.create_inc('sup','acc','k-p6','AUD-01','document','vf')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('subject kind must match the catalogue', pg_temp.sm(pg_temp.create_inc('sup','acc','k-p7','AUD-01','order','o1')), 'ERR:22023:invalid_request');
  PERFORM pg_temp.expect('AUD-15 is not in the catalogue', pg_temp.sm(pg_temp.create_inc('sup','acc','k-p8','AUD-15','order','o1')), 'ERR:22023:invalid_request');
  PERFORM pg_temp.expect('refused calls left nothing', (SELECT count(*)::text FROM logistics_incidents), '0');

  -- ---------------- creation, idempotency, deduplication ----------------
  r := pg_temp.create_inc('logi','acc','k-c1','AUD-10','order','o1','', note);
  i1 := (r->>'incident_id')::uuid;
  PERFORM pg_temp.expect('logistics creates', pg_temp.sm(r), 'ok:created=true:changed=true:detected:v1');
  PERFORM pg_temp.expect('catalogue defaults applied', (SELECT priority || ':' || area FROM logistics_incidents WHERE id = i1), 'high:commercial');
  r := pg_temp.create_inc('logi','acc','k-c1','AUD-10','order','o1','', note);
  PERFORM pg_temp.expect('same key replays', pg_temp.sm(r), 'ok:created=false:changed=false:detected:v1:replayed=true');
  PERFORM pg_temp.expect('replay returns the same incident', r->>'incident_id', i1::text);
  PERFORM pg_temp.expect('same key with other parameters is refused', pg_temp.sm(pg_temp.create_inc('logi','acc','k-c1','AUD-10','order','o2','', note)), 'ERR:22023:request_key_conflict');
  PERFORM pg_temp.expect('same key by another actor is refused', pg_temp.sm(pg_temp.create_inc('sup','acc','k-c1','AUD-10','order','o1','', note)), 'ERR:22023:request_key_conflict');
  r := pg_temp.create_inc('sup','acc','k-c2','AUD-10','order','o1');
  PERFORM pg_temp.expect('active duplicate is not created', pg_temp.sm(r), 'ok:created=false:changed=false:detected:v1');
  PERFORM pg_temp.expect('duplicate answer points to the active one', r->>'incident_id', i1::text);
  r := pg_temp.create_inc('sup','acc','k-c3','AUD-10','order','o1','episode-2');
  PERFORM pg_temp.expect('another cause of the same type is distinct', pg_temp.sm(r), 'ok:created=true:changed=true:detected:v1');
  r := pg_temp.create_inc('sup','acc','k-c4','AUD-01','document','v1');
  iv := (r->>'incident_id')::uuid;
  PERFORM pg_temp.expect('voucher without order', (SELECT subject_kind || ':' || COALESCE(order_id::text, 'no-order') FROM logistics_incidents WHERE id = iv), 'document:no-order');
  PERFORM pg_temp.expect('one event per created incident', (SELECT count(*)::text FROM logistics_incident_events), '3');
  PERFORM pg_temp.expect('creation evidence stored', (SELECT count(*)::text FROM logistics_incident_evidence WHERE incident_id = i1), '1');

  -- request keys are per account
  r := pg_temp.create_inc('foreign','acc_f','k-c1','AUD-10','order','of');
  iff := (r->>'incident_id')::uuid;
  PERFORM pg_temp.expect('the same key works independently in another account', pg_temp.sm(r), 'ok:created=true:changed=true:detected:v1');

  -- ---------------- evidence ----------------
  PERFORM pg_temp.expect('evidence referencing an own message and voucher', pg_temp.sm(pg_temp.evid('logi','k-e1', i1,
    jsonb_build_array(jsonb_build_object('kind','message','ref_id',pg_temp.uid('msg_o1')), jsonb_build_object('kind','order_document','ref_id',pg_temp.uid('v1'))))),
    'ok:changed=true:detected:v2');
  PERFORM pg_temp.expect('foreign message refused', pg_temp.sm(pg_temp.evid('logi','k-e2', i1, jsonb_build_array(jsonb_build_object('kind','message','ref_id',pg_temp.uid('msg_of'))))), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('foreign voucher refused as evidence', pg_temp.sm(pg_temp.evid('logi','k-e3', i1, jsonb_build_array(jsonb_build_object('kind','order_document','ref_id',pg_temp.uid('vf'))))), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('unknown evidence key refused', pg_temp.sm(pg_temp.evid('logi','k-e4', i1, '[{"kind":"note","note":"x","url":"y"}]')), 'ERR:22023:invalid_evidence');
  PERFORM pg_temp.expect('non-object evidence refused', pg_temp.sm(pg_temp.evid('logi','k-e5', i1, '["x"]')), 'ERR:22023:invalid_evidence');
  PERFORM pg_temp.expect('non-array evidence refused', pg_temp.sm(pg_temp.evid('logi','k-e6', i1, '{"kind":"note"}')), 'ERR:22023:evidence_required');
  PERFORM pg_temp.expect('a refused evidence call changed nothing', (SELECT row_version || ':' || (SELECT count(*) FROM logistics_incident_evidence e WHERE e.incident_id = i1) FROM logistics_incidents WHERE id = i1), '2:3');

  -- ---------------- assignment ----------------
  PERFORM pg_temp.expect('resolve needs in_progress', pg_temp.sm(pg_temp.resolve('sup','k-r0', i1, 2)), 'no:not_in_progress');
  PERFORM pg_temp.expect('commercial cannot assign', pg_temp.sm(pg_temp.assign('comm','k-a0', i1, 2, 'logi')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('logistics cannot assign someone else', pg_temp.sm(pg_temp.assign('logi','k-a1', i1, 2, 'logi2')), 'no:supervisor_required');
  PERFORM pg_temp.expect('commercial cannot be the assignee', pg_temp.sm(pg_temp.assign('sup','k-a2', i1, 2, 'comm')), 'no:invalid_assignee');
  PERFORM pg_temp.expect('viewer cannot be the assignee', pg_temp.sm(pg_temp.assign('sup','k-a3', i1, 2, 'viewer')), 'no:invalid_assignee');
  PERFORM pg_temp.expect('foreign member cannot be the assignee', pg_temp.sm(pg_temp.assign('sup','k-a4', i1, 2, 'foreign')), 'no:invalid_assignee');
  PERFORM pg_temp.expect('stale version refused', pg_temp.sm(pg_temp.assign('sup','k-a5', i1, 1, 'logi')), 'no:stale_version');
  PERFORM pg_temp.expect('logistics takes it', pg_temp.sm(pg_temp.assign('logi','k-a6', i1, 2, 'logi')), 'ok:changed=true:in_progress:v3');
  PERFORM pg_temp.expect('retry of the take replays', pg_temp.sm(pg_temp.assign('logi','k-a6', i1, 2, 'logi')), 'ok:created=false:changed=false:in_progress:v3:replayed=true');
  PERFORM pg_temp.expect('another logistics cannot steal it', pg_temp.sm(pg_temp.assign('logi2','k-a7', i1, 3, 'logi2')), 'no:supervisor_required');
  PERFORM pg_temp.expect('another logistics cannot resolve it', pg_temp.sm(pg_temp.resolve('logi2','k-r1', i1, 3)), 'no:supervisor_required');
  PERFORM pg_temp.expect('supervisor reassigns', pg_temp.sm(pg_temp.assign('sup','k-a8', i1, 3, 'logi2')), 'ok:changed=true:in_progress:v4');
  PERFORM pg_temp.expect('foreign incident is invisible to this account', pg_temp.sm(pg_temp.assign('sup','k-a9', iff, 1, 'logi')), 'ERR:42501:forbidden');

  -- ---------------- resolution and reopening ----------------
  PERFORM pg_temp.expect('resolution text required', pg_temp.sm(pg_temp.resolve('logi2','k-r2', i1, 4, '   ')), 'ERR:22023:resolution_required');
  PERFORM pg_temp.expect('assignee resolves with evidence', pg_temp.sm(pg_temp.resolve('logi2','k-r3', i1, 4, 'picked up', note)), 'ok:changed=true:resolved:v5');
  PERFORM pg_temp.expect('retry of the resolution replays', pg_temp.sm(pg_temp.resolve('logi2','k-r3', i1, 4, 'picked up', note)), 'ok:created=false:changed=false:resolved:v5:replayed=true');
  PERFORM pg_temp.expect('resolved cannot be assigned', pg_temp.sm(pg_temp.assign('sup','k-a10', i1, 5, 'logi')), 'no:resolved');
  PERFORM pg_temp.expect('resolved receives no loose evidence', pg_temp.sm(pg_temp.evid('sup','k-e7', i1, note)), 'no:resolved');
  PERFORM pg_temp.expect('the duplicate key does not reopen or create after resolution', pg_temp.create_inc('sup','acc','k-c2','AUD-10','order','o1')->>'incident_id', i1::text);
  PERFORM pg_temp.expect('reopen needs a reason', pg_temp.sm(pg_temp.reopen('sup','k-o1', i1, 5, ' ', note)), 'ERR:22023:reason_required');
  PERFORM pg_temp.expect('reopen needs evidence', pg_temp.sm(pg_temp.reopen('sup','k-o2', i1, 5, 'came back', NULL)), 'ERR:22023:evidence_required');
  PERFORM pg_temp.expect('reopen needs non-empty evidence', pg_temp.sm(pg_temp.reopen('sup','k-o3', i1, 5, 'came back', '[]')), 'ERR:22023:evidence_required');
  PERFORM pg_temp.expect('commercial cannot reopen', pg_temp.sm(pg_temp.reopen('comm','k-o4', i1, 5, 'came back', note)), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('logistics reopens with evidence', pg_temp.sm(pg_temp.reopen('logi','k-o5', i1, 5, 'came back', note)), 'ok:changed=true:detected:v6');
  PERFORM pg_temp.expect('reopen clears the working fields', (SELECT COALESCE(assignee_user_id::text, '-') || COALESCE(resolution, '-') || reopen_count FROM logistics_incidents WHERE id = i1), '--1');
  PERFORM pg_temp.expect('the previous resolution stays in the history', (SELECT detail->>'previous_resolution' FROM logistics_incident_events WHERE incident_id = i1 AND event_type = 'reopened'), 'picked up');
  PERFORM pg_temp.expect('reopen of an active incident refused', pg_temp.sm(pg_temp.reopen('sup','k-o6', i1, 6, 'again', note)), 'no:not_resolved');

  -- resolved, then a NEW incident of the same cause: the old one cannot be reopened over it
  PERFORM pg_temp.assign('sup','k-a11', i1, 6, 'logi');
  PERFORM pg_temp.expect('supervisor resolves someone else''s', pg_temp.sm(pg_temp.resolve('sup','k-r4', i1, 7)), 'ok:changed=true:resolved:v8');
  r := pg_temp.create_inc('sup','acc','k-c5','AUD-10','order','o1');
  i2 := (r->>'incident_id')::uuid;
  PERFORM pg_temp.expect('a resolved incident does not block a new one', pg_temp.sm(r) || ':' || (i2 <> i1)::text, 'ok:created=true:changed=true:detected:v1:true');
  PERFORM pg_temp.expect('reopen over an active duplicate refused', pg_temp.sm(pg_temp.reopen('sup','k-o7', i1, 8, 'again', note)), 'no:active_duplicate');

  -- ---------------- history ----------------
  PERFORM pg_temp.expect('full ordered history', (SELECT string_agg(event_type, ',' ORDER BY version) FROM logistics_incident_events WHERE incident_id = i1),
    'created,evidence_added,assigned,reassigned,resolved,reopened,assigned,resolved');
  PERFORM pg_temp.expect('versions have no gaps', (SELECT (max(version) = count(*) AND min(version) = 1)::text FROM logistics_incident_events WHERE incident_id = i1), 'true');
  PERFORM pg_temp.expect('history records the actor area', (SELECT actor_role FROM logistics_incident_events WHERE incident_id = i1 AND version = 8), 'supervisor');

  -- ---------------- immutability, even for the table owner ----------------
  PERFORM pg_temp.expect('events cannot be updated', pg_temp.own(format('update logistics_incident_events set reason = %L where incident_id = %L', 'x', i1)), 'ERR:42501');
  PERFORM pg_temp.expect('events cannot be deleted', pg_temp.own(format('delete from logistics_incident_events where incident_id = %L', i1)), 'ERR:42501');
  PERFORM pg_temp.expect('evidence cannot be updated', pg_temp.own(format('update logistics_incident_evidence set note = %L where incident_id = %L', 'x', i1)), 'ERR:42501');
  PERFORM pg_temp.expect('evidence cannot be deleted', pg_temp.own(format('delete from logistics_incident_evidence where incident_id = %L', i1)), 'ERR:42501');
  PERFORM pg_temp.expect('resolved incident cannot be deleted', pg_temp.own(format('delete from logistics_incidents where id = %L', i1)), 'ERR:42501');
  PERFORM pg_temp.expect('illegal transition blocked', pg_temp.own(format('update logistics_incidents set status = %L, row_version = row_version + 1 where id = %L', 'resolved', i2)), 'ERR:22023');
  PERFORM pg_temp.expect('identity is immutable', pg_temp.own(format('update logistics_incidents set cause_key = %L, row_version = row_version + 1 where id = %L', 'x', i2)), 'ERR:42501');
  PERFORM pg_temp.expect('service_role has no direct write', pg_temp.svc(format('update public.logistics_incidents set priority = %L where id = %L returning to_jsonb(id)', 'low', i2))->>'err',
    '42501:permission denied for table logistics_incidents');

  -- ---------------- reading (RLS) ----------------
  PERFORM pg_temp.expect('supervisor reads only the own account', pg_temp.run('sup','select count(*) from logistics_incidents'), '4');
  PERFORM pg_temp.expect('logistics reads', pg_temp.run('logi','select count(*) from logistics_incidents'), '4');
  PERFORM pg_temp.expect('foreign reads only its own', pg_temp.run('foreign','select count(*) from logistics_incidents'), '1');
  PERFORM pg_temp.expect('foreign sees no history of this account', pg_temp.run('foreign', format('select count(*) from logistics_incident_events where incident_id = %L', i1)), '0');
  PERFORM pg_temp.expect('foreign sees no evidence of this account', pg_temp.run('foreign', format('select count(*) from logistics_incident_evidence where incident_id = %L', i1)), '0');
  PERFORM pg_temp.expect('commercial reads nothing', pg_temp.run('comm','select count(*) from logistics_incidents'), '0');
  PERFORM pg_temp.expect('commercial reads no history', pg_temp.run('comm','select count(*) from logistics_incident_events'), '0');
  PERFORM pg_temp.expect('no area reads nothing', pg_temp.run('none','select count(*) from logistics_incidents'), '0');
  PERFORM pg_temp.expect('viewer reads nothing', pg_temp.run('viewer','select count(*) from logistics_incidents'), '0');
  PERFORM pg_temp.expect('the request ledger is not readable by users', pg_temp.run('sup','select count(*) from logistics_incident_requests'), 'ERR:42501');
  PERFORM pg_temp.expect('browser cannot insert', pg_temp.run('sup', format('insert into logistics_incident_settings (account_id) values (%L)', pg_temp.uid('acc'))), 'ERR:42501');
  PERFORM pg_temp.expect('browser cannot update', pg_temp.run('sup','update logistics_incidents set priority = ''low'''), 'ERR:42501');
  PERFORM pg_temp.expect('browser cannot execute the functions', pg_temp.run('sup', format('select public.add_logistics_incident_evidence(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), 'k-b', i2, note)), 'ERR:42501');

  -- switching the account off hides everything and keeps it
  UPDATE logistics_incident_settings SET enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('disabled: nothing readable', pg_temp.run('sup','select count(*) from logistics_incidents'), '0');
  PERFORM pg_temp.expect('disabled: replay is refused too', pg_temp.sm(pg_temp.create_inc('logi','acc','k-c1','AUD-10','order','o1','', note)), 'ERR:42501:feature_disabled');
  PERFORM pg_temp.expect('disabled: history preserved', (SELECT count(*)::text FROM logistics_incidents WHERE account_id = pg_temp.uid('acc')), '4');

  -- ---------------- nothing outside the incident tables moved ----------------
  PERFORM pg_temp.expect('orders, documents, payments, logistics, shipments and notifications unchanged', pg_temp.business(), (SELECT h FROM before_business));

  -- ---------------- account deletion removes the account's incidents (the only way a row disappears) ----------------
  r := pg_temp.create_inc('tmp','acc_t','k-t1','AUD-04','order','ot','', note);
  it := (r->>'incident_id')::uuid;
  PERFORM pg_temp.expect('temporary account incident', pg_temp.sm(r), 'ok:created=true:changed=true:detected:v1');
  DELETE FROM accounts WHERE id = pg_temp.uid('acc_t');
  PERFORM pg_temp.expect('account deletion cascades', (SELECT ((SELECT count(*) FROM logistics_incidents WHERE id = it) + (SELECT count(*) FROM logistics_incident_events WHERE incident_id = it)
    + (SELECT count(*) FROM logistics_incident_evidence WHERE incident_id = it))::text), '0');
END $$;

-- F3-01B AUD-02: existing incident RPC integration on a synthetic voucher.
-- NO production action: this entire fixture remains inside the outer ROLLBACK.
-- It tests an explicitly authorized human action, NOT an automatic OCR trigger.
DO $$
DECLARE
  v_business text := pg_temp.business();
  v_doc uuid := pg_temp.uid('v1');
  v_account uuid := pg_temp.uid('acc');
  v_evidence jsonb := jsonb_build_array(
    jsonb_build_object('kind', 'order_document', 'ref_id', v_doc),
    jsonb_build_object('kind', 'note', 'note', 'ambiguous: two distinct order candidates, manual review required')
  );
  v_first jsonb;
  v_replay jsonb;
  v_duplicate jsonb;
  v_incident uuid;
BEGIN
  -- The main fixture deliberately turned this account OFF. Re-enable only
  -- inside its disposable synthetic transaction for this isolated test.
  UPDATE logistics_incident_settings SET enabled = TRUE WHERE account_id = v_account;
  v_first := pg_temp.create_inc('sup','acc','aud02-review-1','AUD-02','document','v1','',v_evidence);
  IF v_first->>'ok' IS DISTINCT FROM 'true' OR v_first->>'created' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'AUD02 incident creation failed: %', v_first;
  END IF;
  v_incident := (v_first->>'incident_id')::uuid;
  PERFORM pg_temp.expect('AUD-02 is a document incident with immutable source', 
    (SELECT type_code || ':' || subject_kind || ':' || document_id::text FROM logistics_incidents WHERE id = v_incident),
    'AUD-02:document:' || v_doc::text);
  PERFORM pg_temp.expect('AUD-02 source reference and human note attached',
    (SELECT count(*)::text FROM logistics_incident_evidence WHERE incident_id = v_incident), '2');
  PERFORM pg_temp.expect('AUD-02 has one created history event',
    (SELECT count(*)::text FROM logistics_incident_events WHERE incident_id = v_incident AND event_type = 'created'), '1');

  v_replay := pg_temp.create_inc('sup','acc','aud02-review-1','AUD-02','document','v1','',v_evidence);
  PERFORM pg_temp.expect('AUD-02 identical request is idempotent', 
    (v_replay->>'replayed') || ':' || (v_replay->>'incident_id'), 'true:' || v_incident::text);

  v_duplicate := pg_temp.create_inc('logi','acc','aud02-review-2','AUD-02','document','v1','',v_evidence);
  PERFORM pg_temp.expect('AUD-02 distinct request does not duplicate active incident',
    (v_duplicate->>'created') || ':' || (v_duplicate->>'incident_id'), 'false:' || v_incident::text);
  PERFORM pg_temp.expect('AUD-02 has one active incidence',
    (SELECT count(*)::text FROM logistics_incidents
      WHERE account_id = v_account AND type_code = 'AUD-02'
        AND subject_id = v_doc AND status <> 'resolved'), '1');

  PERFORM pg_temp.expect('AUD-02 never changed voucher, orders, payments, tracking or notifications',
    pg_temp.business(), v_business);
  UPDATE logistics_incident_settings SET enabled = FALSE WHERE account_id = v_account;
END $$;

SELECT 'LOGISTICS_INCIDENTS=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
