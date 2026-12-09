-- Behaviour test for 20261220000000_shalom_auto_register_validated_voucher.sql (WACRM-SHALOM-H1). Run against a database with ALL migrations applied:
--   psql -v ON_ERROR_STOP=1 -f supabase/ci/shalom-auto-register-test.sql
-- One transaction that ends in ROLLBACK, synthetic users / accounts only: nothing persists, no existing row is touched, no provider is ever called.
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','sup','logi','comm','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'h1-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc   FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','logi','comm'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','foreign'));
  UPDATE profiles SET operational_role = 'logistics'  WHERE user_id = (SELECT v FROM ids WHERE k = 'logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = (SELECT v FROM ids WHERE k = 'comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled, multiproduct_enabled) VALUES (acc, TRUE, TRUE, TRUE), (acc_f, TRUE, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET confirm_enabled = TRUE, logistics_mvp_enabled = TRUE;
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (acc, TRUE), (acc_f, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET shalom_tracking_enabled = TRUE;
END $$;

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  RAISE NOTICE 'PASS %', p_name;
END $$;

CREATE FUNCTION pg_temp.rpc(p_sql text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  BEGIN
    EXECUTE p_sql INTO r;
  EXCEPTION WHEN OTHERS THEN
    r := jsonb_build_object('err', SQLSTATE || ':' || SQLERRM);
  END;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.sm(j jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT CASE
    WHEN j ? 'err' THEN 'ERR:' || (j->>'err')
    WHEN (j->>'ok') = 'true' THEN 'ok' || COALESCE(':changed=' || (j->>'changed'), '')
    ELSE 'no:' || COALESCE(j->>'reason', '?')
  END $$;

CREATE FUNCTION pg_temp.auto(p_on boolean) RETURNS void LANGUAGE sql AS $$
  UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher = p_on WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('acc_f')) $$;

CREATE FUNCTION pg_temp.mko(p_key text, p_acc text DEFAULT 'acc') RETURNS void LANGUAGE plpgsql AS $$
DECLARE o uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
  VALUES (o, pg_temp.uid(p_acc), 'H1 synthetic', '900000001', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'h1-' || p_key, 'held');
  INSERT INTO ids VALUES (p_key, o);
END $$;

-- a pending_review voucher; p_order NULL = bulk upload (pending association)
CREATE FUNCTION pg_temp.voucher(p_doc text, p_order text, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS void LANGUAGE plpgsql AS $$
DECLARE d uuid := gen_random_uuid(); o uuid := CASE WHEN p_order IS NULL THEN NULL ELSE pg_temp.uid(p_order) END; r jsonb;
BEGIN
  r := public.register_order_document(pg_temp.uid(p_acc), pg_temp.uid(p_actor), d, o, CASE WHEN o IS NULL THEN gen_random_uuid() END, 'h1-' || p_doc,
    'account-' || pg_temp.uid(p_acc) || '/orders/' || COALESCE(o::text, 'unassigned') || '/vouchers/' || d || '/v.pdf', 'v.pdf', 'application/pdf', 1000,
    encode(sha256(convert_to(p_doc, 'UTF8')), 'hex'), FALSE);
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture voucher %: %', p_doc, r; END IF;
  INSERT INTO ids VALUES (p_doc, d);
END $$;

CREATE FUNCTION pg_temp.g(p_number text, p_code text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object('dni', '12345678', 'shalom_number', p_number, 'shalom_code', p_code)) $$;

CREATE FUNCTION pg_temp.validate(p_doc text, p_data jsonb, p_actor text DEFAULT 'logi', p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.sm(pg_temp.rpc(format('select public.review_order_document(%L,%L,%L,%L,NULL,%L::jsonb)',
    pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.uid(p_doc), 'validate', p_data))) $$;

-- order + voucher + validation in one step
CREATE FUNCTION pg_temp.done(p_order text, p_number text, p_code text, p_acc text DEFAULT 'acc', p_actor text DEFAULT 'logi') RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.mko(p_order, p_acc);
  PERFORM pg_temp.voucher(p_order || '-v', p_order, p_actor, p_acc);
  RETURN pg_temp.validate(p_order || '-v', pg_temp.g(p_number, p_code), p_actor, p_acc);
END $$;

-- number/code/version/source/state of the order's shipment, or 'none'
CREATE FUNCTION pg_temp.sh(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT concat_ws('/', s.tracking_number, s.tracking_code, s.identifier_version, s.identifier_source, s.tracking_state, COALESCE(s.logistic_status, '-'))
                     FROM public.order_shipments s WHERE s.order_id = pg_temp.uid(p_order)), 'none') $$;
CREATE FUNCTION pg_temp.ev(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(e.event_type || COALESCE(':' || (e.detail ->> 'reason'), ''), ',' ORDER BY e.created_at, e.id), '-')
    FROM public.order_shipment_events e WHERE e.order_id = pg_temp.uid(p_order) $$;
CREATE FUNCTION pg_temp.ls(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT status FROM public.order_logistics WHERE order_id = pg_temp.uid(p_order)), 'none') $$;
CREATE FUNCTION pg_temp.claimed(p_order text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.claim_shipment_polls(5, 600, pg_temp.uid(p_order), now() + interval '1 second') $$;
CREATE FUNCTION pg_temp.apply(p_order text, p_claim jsonb, p_status text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.apply_shipment_poll(
    p_account => pg_temp.uid('acc'), p_order => pg_temp.uid(p_order), p_claim_token => (p_claim -> 0 ->> 'claim_token')::uuid,
    p_identifier_version => (p_claim -> 0 ->> 'identifier_version')::integer, p_started_at => now(), p_finished_at => now() + interval '1 second',
    p_trigger => 'cron', p_outcome => 'ok', p_http_status => 200, p_latency_ms => 10, p_normalized => p_status, p_raw_summary => '{"origen":true}'::jsonb,
    p_raw_hash => 'h-' || p_status, p_destination_at => NULL, p_next_poll_at => CASE WHEN p_status = 'delivered' THEN NULL ELSE now() + interval '3 hours' END,
    p_attention => FALSE, p_error_code => NULL, p_now => now() + interval '1 second') $$;
CREATE FUNCTION pg_temp.recon(p_apply boolean, p_actor text DEFAULT 'sup', p_acc text DEFAULT 'acc') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.rpc(format('select public.reconcile_shalom_voucher_shipments(%L,%L,%L,100)', pg_temp.uid(p_acc), pg_temp.uid(p_actor), p_apply)) $$;
CREATE FUNCTION pg_temp.item(j jsonb, p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT x ->> 'outcome' FROM jsonb_array_elements(j -> 'items') x WHERE x ->> 'order_id' = pg_temp.uid(p_order)::text), 'absent') $$;
-- fingerprint of everything the reconciliation could write
CREATE FUNCTION pg_temp.fp() RETURNS text LANGUAGE sql AS $$
  SELECT md5(COALESCE((SELECT string_agg(s::text, '' ORDER BY s.id) FROM public.order_shipments s), '') || '#' ||
             COALESCE((SELECT string_agg(e.id::text, '' ORDER BY e.id) FROM public.order_shipment_events e), '') || '#' ||
             COALESCE((SELECT string_agg(l::text, '' ORDER BY l.order_id) FROM public.order_logistics l), '') || '#' ||
             COALESCE((SELECT string_agg(d::text, '' ORDER BY d.id) FROM public.order_documents d), '')) $$;

DO $$
DECLARE r jsonb; c jsonb; f text; t text;
BEGIN
  -- ============ catalog / permissions ============
  PERFORM pg_temp.expect('the switch exists and is OFF by default',
    (SELECT column_default || '/' || is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='order_shipment_settings' AND column_name='shalom_auto_register_from_voucher'), 'false/NO');
  PERFORM pg_temp.expect('no browser role may execute any H1 function',
    (SELECT count(*)::text FROM information_schema.routine_privileges WHERE routine_schema='public' AND grantee IN ('anon','authenticated','PUBLIC')
       AND routine_name IN ('order_shipments_voucher_guide','order_shipments_auto_register_enabled','order_shipments_classify_voucher','order_shipments_apply_voucher','order_logistics_voucher_tracking','order_logistics_voucher_tracking_lock','reconcile_shalom_voucher_shipments','order_shipments_suspension_guard','order_shipments_suspension_audit','order_shipment_suspended_message_guard','order_shipments_guide_in_use','order_shipments_guide_lock','order_shipments_unique_guide')), '0');
  PERFORM pg_temp.expect('service_role reaches only the reconciliation (the internals are owner-only)',
    (SELECT string_agg(DISTINCT routine_name, ',') FROM information_schema.routine_privileges WHERE routine_schema='public' AND grantee='service_role'
       AND routine_name IN ('order_shipments_voucher_guide','order_shipments_auto_register_enabled','order_shipments_classify_voucher','order_shipments_apply_voucher','order_logistics_voucher_tracking','order_logistics_voucher_tracking_lock','reconcile_shalom_voucher_shipments','order_shipments_suspension_guard','order_shipments_suspension_audit','order_shipment_suspended_message_guard','order_shipments_guide_in_use','order_shipments_guide_lock','order_shipments_unique_guide')), 'reconcile_shalom_voucher_shipments');
  PERFORM pg_temp.expect('the event vocabulary kept the previous types and gained the new one',
    (SELECT count(*)::text FROM unnest(ARRAY['shipment_registered','identifier_corrected','destination_arrival_message_due','shipment_voucher_resolved','pickup_abandoned','auto_registration_skipped']) x
      WHERE pg_get_constraintdef((SELECT oid FROM pg_constraint WHERE conname='order_shipment_events_type_check' AND conrelid='public.order_shipment_events'::regclass)) LIKE '%''' || x || '''%'), '6');

  -- ============ switch OFF = previous behaviour ============
  PERFORM pg_temp.expect('with the switch OFF a validation registers nothing and logs nothing', pg_temp.done('off1', '10000001', 'OFF1') || '|' || pg_temp.sh('off1') || '|' || pg_temp.ev('off1'), 'ok:changed=true|none|-');
  PERFORM pg_temp.expect('apply mode of the reconciliation is refused while the switch is OFF', pg_temp.sm(pg_temp.recon(TRUE)), 'no:auto_register_disabled');

  PERFORM pg_temp.auto(TRUE);

  -- ============ QA01 / QA02 / QA03 ============
  PERFORM pg_temp.mko('q1'); PERFORM pg_temp.voucher('q1-v', 'q1');
  PERFORM pg_temp.expect('QA02 an uploaded, not yet validated voucher registers nothing', pg_temp.sh('q1') || '|' || pg_temp.ls('q1'), 'none|none');
  PERFORM pg_temp.sm(pg_temp.rpc(format('select public.review_order_document(%L,%L,%L,%L,NULL,%L::jsonb)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('q1-v'), 'correct', pg_temp.g('20000001', 'AB12'))));
  PERFORM pg_temp.expect('QA02 correcting the data without validating registers nothing', pg_temp.sh('q1'), 'none');
  PERFORM pg_temp.expect('QA01 validation registers the guide (normalized) without any operator step', pg_temp.validate('q1-v', pg_temp.g(' 20000001 ', ' ab12 ')) || '|' || pg_temp.sh('q1'), 'ok:changed=true|20000001/AB12/1/voucher_auto/active/-');
  PERFORM pg_temp.expect('QA01 the logistics axis is untouched (not transit, not destination, not finalized) and the shipment is due now',
    pg_temp.ls('q1') || '|' || (SELECT (next_poll_at <= now() AND claim_token IS NULL AND last_polled_at IS NULL)::text FROM public.order_shipments WHERE order_id = pg_temp.uid('q1'))
      || '|' || (SELECT count(*)::text FROM public.order_finalizations WHERE order_id = pg_temp.uid('q1')), 'voucher_validated|true|0');
  PERFORM pg_temp.expect('QA01 audit: masked guide, source, document, validator; no provider query',
    (SELECT concat_ws('/', e.event_type, e.detail ->> 'source', e.detail ->> 'number', (e.detail ->> 'document_id' = pg_temp.uid('q1-v')::text)::text, (e.actor_user_id = pg_temp.uid('logi'))::text)
       FROM public.order_shipment_events e WHERE e.order_id = pg_temp.uid('q1')) || '/' || (SELECT count(*)::text FROM public.order_shipment_polls WHERE order_id = pg_temp.uid('q1')),
    'shipment_registered/voucher_auto/*****001/true/true/0');
  PERFORM pg_temp.expect('QA03 validating again is a no-op: one shipment, one event', pg_temp.validate('q1-v', pg_temp.g('20000001', 'AB12')) || '|' || pg_temp.sh('q1') || '|' || pg_temp.ev('q1'), 'ok:changed=false|20000001/AB12/1/voucher_auto/active/-|shipment_registered');
  PERFORM public.start_order_packaging(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('q1'));
  PERFORM pg_temp.expect('QA01 packaging goes on normally and the shipment stays eligible while packing', pg_temp.ls('q1') || '|' || jsonb_array_length(pg_temp.claimed('q1'))::text, 'packing|1');

  -- ============ QA04 ============
  PERFORM pg_temp.expect('QA04 missing code: the voucher is validated, no tracking, the reason is recorded', pg_temp.done('q4a', '20000002', NULL) || '|' || pg_temp.sh('q4a') || '|' || pg_temp.ev('q4a'), 'ok:changed=true|none|auto_registration_skipped:identifiers_missing');
  PERFORM pg_temp.expect('QA04 missing number', pg_temp.done('q4b', NULL, 'AB12') || '|' || pg_temp.sh('q4b') || '|' || pg_temp.ev('q4b'), 'ok:changed=true|none|auto_registration_skipped:identifiers_missing');
  PERFORM pg_temp.expect('QA04 badly formed number is never guessed', pg_temp.done('q4c', '2000-0003', 'AB12') || '|' || pg_temp.sh('q4c') || '|' || pg_temp.ev('q4c'), 'ok:changed=true|none|auto_registration_skipped:identifiers_invalid');
  PERFORM pg_temp.expect('QA04 badly formed code', pg_temp.done('q4d', '20000004', 'TOOLONG1') || '|' || pg_temp.sh('q4d'), 'ok:changed=true|none');

  -- ============ QA05 / QA22 ============
  PERFORM pg_temp.done('q5', '20000005', 'AA55');
  c := pg_temp.claimed('q5');
  PERFORM pg_temp.voucher('q5-v2', 'q5');
  PERFORM pg_temp.expect('QA05 a replacement voucher with a new guide corrects the automatic one: version + 1, same row', pg_temp.validate('q5-v2', pg_temp.g('20000055', 'BB55')) || '|' || pg_temp.sh('q5') || '|' || (SELECT count(*)::text FROM public.order_shipments WHERE order_id = pg_temp.uid('q5')), 'ok:changed=true|20000055/BB55/2/voucher_auto/active/-|1');
  PERFORM pg_temp.expect('QA05 the correction is audited with both guides masked', (SELECT concat_ws('/', e.detail ->> 'old_number', e.detail ->> 'new_number', e.identifier_version) FROM public.order_shipment_events e WHERE e.order_id = pg_temp.uid('q5') AND e.event_type = 'identifier_corrected'), '*****005/*****055/2');
  r := pg_temp.apply('q5', c, 'delivered');
  PERFORM pg_temp.expect('QA22 the late answer of the OLD guide is ignored', (r ->> 'applied') || '|' || pg_temp.sh('q5'), 'false|20000055/BB55/2/voucher_auto/active/-');
  PERFORM pg_temp.voucher('q5-v3', 'q5');
  PERFORM pg_temp.expect('QA05 an INCOMPLETE replacement never overwrites a valid guide', pg_temp.validate('q5-v3', pg_temp.g('20000099', NULL)) || '|' || pg_temp.sh('q5'), 'ok:changed=true|20000055/BB55/2/voucher_auto/active/-');
  PERFORM pg_temp.voucher('q5-v4', 'q5');
  PERFORM pg_temp.expect('QA05 a replacement carrying the SAME guide changes nothing', pg_temp.validate('q5-v4', pg_temp.g('20000055', 'bb55')) || '|' || pg_temp.sh('q5'), 'ok:changed=true|20000055/BB55/2/voucher_auto/active/-');

  -- ============ QA16 ============
  PERFORM pg_temp.done('q16', '20000016', 'CC16');
  r := pg_temp.apply('q16', pg_temp.claimed('q16'), 'in_transit');
  PERFORM pg_temp.expect('QA16 a (simulated) provider answer updates the shipment by the existing rules; packaging axis untouched', (r ->> 'applied') || '|' || pg_temp.sh('q16') || '|' || pg_temp.ls('q16'), 'true|20000016/CC16/1/voucher_auto/active/in_transit|voucher_validated');

  -- ============ QA07: closed tracking is never reopened ============
  PERFORM pg_temp.done('q7', '20000007', 'DD07');
  PERFORM public.stop_order_shipment(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('q7'), 'manual');
  PERFORM pg_temp.voucher('q7-v2', 'q7');
  PERFORM pg_temp.expect('QA07 a stopped tracking is not reactivated by a new voucher', pg_temp.validate('q7-v2', pg_temp.g('20000077', 'DD77')) || '|' || pg_temp.sh('q7') || '|' || pg_temp.ev('q7'), 'ok:changed=true|20000007/DD07/1/voucher_auto/stopped/-|shipment_registered,tracking_stopped:manual,auto_registration_skipped:tracking_closed');
  PERFORM pg_temp.done('q7b', '20000078', 'DD78');
  PERFORM pg_temp.apply('q7b', pg_temp.claimed('q7b'), 'delivered');
  PERFORM pg_temp.voucher('q7b-v2', 'q7b');
  PERFORM pg_temp.expect('QA07 a delivered shipment is not reopened', pg_temp.validate('q7b-v2', pg_temp.g('20000079', 'DD79')) || '|' || pg_temp.sh('q7b'), 'ok:changed=true|20000078/DD78/1/voucher_auto/delivered/delivered');

  -- ============ QA09 ============
  PERFORM pg_temp.mko('q9'); PERFORM pg_temp.voucher('q9-v', 'q9');
  PERFORM pg_temp.expect('QA09 another account cannot validate this voucher', pg_temp.validate('q9-v', pg_temp.g('20000009', 'EE09'), 'foreign', 'acc_f') || '|' || pg_temp.sh('q9'), 'ERR:42501:forbidden|none');
  PERFORM pg_temp.expect('QA09 another account''s supervisor cannot reconcile this account', pg_temp.sm(pg_temp.recon(FALSE, 'foreign', 'acc')) || '/' || pg_temp.sm(pg_temp.recon(TRUE, 'foreign', 'acc')), 'ERR:42501:forbidden/ERR:42501:forbidden');
  PERFORM pg_temp.expect('QA09 a non supervisor cannot reconcile', pg_temp.sm(pg_temp.recon(FALSE, 'logi')) || '/' || pg_temp.sm(pg_temp.recon(FALSE, 'comm')), 'ERR:42501:forbidden/ERR:42501:forbidden');
  PERFORM pg_temp.expect('QA09 the same guide in ANOTHER account is not a conflict (isolation)', pg_temp.done('q9f', '20000001', 'AB12', 'acc_f', 'foreign') || '|' || pg_temp.sh('q9f'), 'ok:changed=true|20000001/AB12/1/voucher_auto/active/-');

  -- ============ QA12 ============
  UPDATE public.order_shipment_settings SET shalom_tracking_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('QA12 tracking disabled: validation works, nothing is registered or logged', pg_temp.done('q12', '20000012', 'FF12') || '|' || pg_temp.sh('q12') || '|' || pg_temp.ev('q12'), 'ok:changed=true|none|-');
  PERFORM pg_temp.expect('QA12 the poller claims nothing of a disabled account', jsonb_array_length(public.claim_shipment_polls(5, 600, pg_temp.uid('q16'), now() + interval '2 days'))::text || '/' || jsonb_array_length(pg_temp.claimed('q12'))::text, '0/0');
  PERFORM pg_temp.expect('QA12 the dry run reports the account as not enabled', pg_temp.item(pg_temp.recon(FALSE), 'q12'), 'account_disabled');
  UPDATE public.order_shipment_settings SET shalom_tracking_enabled = TRUE WHERE account_id = pg_temp.uid('acc');

  -- ============ QA13 / QA21: bulk upload, later association ============
  FOREACH t IN ARRAY ARRAY['b1','b2','b3'] LOOP
    PERFORM pg_temp.mko(t);
    PERFORM pg_temp.voucher(t || '-v', NULL);
  END LOOP;
  PERFORM pg_temp.expect('QA21 an unassociated voucher cannot be validated, so nothing is registered', pg_temp.validate('b1-v', pg_temp.g('21000001', 'GG01')) || '|' || pg_temp.sh('b1'), 'no:association_required|none');
  FOREACH t IN ARRAY ARRAY['b1','b2','b3'] LOOP
    PERFORM public.associate_order_document(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid(t || '-v'), pg_temp.uid(t), 'manual');
  END LOOP;
  PERFORM pg_temp.expect('QA21 associating alone registers nothing', pg_temp.sh('b1'), 'none');
  PERFORM pg_temp.expect('QA13 / QA21 every voucher of a bulk batch registers when validated',
    pg_temp.validate('b1-v', pg_temp.g('21000001', 'GG01')) || pg_temp.validate('b2-v', pg_temp.g('21000002', 'GG02')) || pg_temp.validate('b3-v', pg_temp.g('21000003', 'GG03')) || '|' || pg_temp.sh('b1') || '|' || pg_temp.sh('b2') || '|' || pg_temp.sh('b3'),
    'ok:changed=trueok:changed=trueok:changed=true|21000001/GG01/1/voucher_auto/active/-|21000002/GG02/1/voucher_auto/active/-|21000003/GG03/1/voucher_auto/active/-');

  -- ============ QA14: a persistence failure never leaves a validated voucher without its record ============
  CREATE FUNCTION pg_temp.boom() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RAISE EXCEPTION ''simulated_persistence_failure'' USING ERRCODE = ''58030''; END';
  CREATE TRIGGER zz_h1_boom BEFORE INSERT ON public.order_shipments FOR EACH ROW EXECUTE FUNCTION pg_temp.boom();
  PERFORM pg_temp.mko('q14'); PERFORM pg_temp.voucher('q14-v', 'q14');
  PERFORM pg_temp.expect('QA14 the failure surfaces and the WHOLE validation rolls back',
    pg_temp.validate('q14-v', pg_temp.g('20000014', 'HH14')) || '|' || (SELECT status FROM public.order_documents WHERE id = pg_temp.uid('q14-v')) || '|' || pg_temp.ls('q14') || '|' || pg_temp.sh('q14'),
    'ERR:58030:simulated_persistence_failure|pending_review|none|none');
  DROP TRIGGER zz_h1_boom ON public.order_shipments;
  PERFORM pg_temp.expect('QA14 retrying afterwards succeeds', pg_temp.validate('q14-v', pg_temp.g('20000014', 'HH14')) || '|' || pg_temp.sh('q14'), 'ok:changed=true|20000014/HH14/1/voucher_auto/active/-');

  -- ============ QA15: contradictions are surfaced, never resolved by picking ============
  PERFORM pg_temp.done('q15a', '20000015', 'II15');
  PERFORM pg_temp.expect('QA15 the same guide on a second order is not registered', pg_temp.done('q15b', '20000015', 'ii15') || '|' || pg_temp.sh('q15b') || '|' || pg_temp.ev('q15b'), 'ok:changed=true|none|auto_registration_skipped:guide_in_use');
  PERFORM pg_temp.mko('q15m'); PERFORM pg_temp.voucher('q15m-v', 'q15m');
  PERFORM pg_temp.auto(FALSE);
  PERFORM pg_temp.validate('q15m-v', pg_temp.g('20000150', 'JJ15'));
  PERFORM public.start_order_packaging(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('q15m'));
  INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_source, next_poll_at, created_by)
    VALUES (pg_temp.uid('q15m'), pg_temp.uid('acc'), '99999999', 'JJ15', 'manual', now(), pg_temp.uid('logi'));
  PERFORM pg_temp.auto(TRUE);
  r := pg_temp.recon(TRUE);
  PERFORM pg_temp.expect('QA15 a guide typed by a person that differs from the voucher is reported, never overwritten', pg_temp.item(r, 'q15m') || '|' || pg_temp.sh('q15m'), 'identifier_conflict|99999999/JJ15/1/manual/active/-');

  -- ============ QA06 / QA07 / QA10 / QA11 / QA21: historical data (validated while the switch was OFF) ============
  PERFORM pg_temp.auto(FALSE);
  PERFORM pg_temp.done('h_pack', '30000001', 'KK01'); PERFORM public.start_order_packaging(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('h_pack'));
  PERFORM pg_temp.done('h_val', '30000002', 'KK02');
  PERFORM pg_temp.done('h_miss', '30000003', NULL);
  PERFORM pg_temp.done('h_bad', 'ABC', 'KK04');
  PERFORM pg_temp.done('h_dup1', '30000005', 'KK05'); PERFORM pg_temp.done('h_dup2', '30000005', 'KK05');
  PERFORM pg_temp.done('h_conf', '30000006', 'KK06'); PERFORM pg_temp.voucher('h_conf-v2', 'h_conf');
  PERFORM pg_temp.rpc(format('select public.review_order_document(%L,%L,%L,%L,NULL,%L::jsonb)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('h_conf-v2'), 'correct', pg_temp.g('30000066', 'KK66')));
  PERFORM pg_temp.done('h_canc', '30000007', 'KK07');
  INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES (pg_temp.uid('acc'), pg_temp.uid('h_canc'), 'synthetic', pg_temp.uid('sup'), 'Sup');
  PERFORM pg_temp.done('h_fin', '30000008', 'KK08');
  INSERT INTO public.order_finalizations (order_id, account_id, finalized_at, source) VALUES (pg_temp.uid('h_fin'), pg_temp.uid('acc'), now(), 'h1_test');
  PERFORM pg_temp.done('h_hidden', '30000009', 'KK09');
  INSERT INTO public.confirmed_order_list_exclusions (account_id, order_id, excluded_by) VALUES (pg_temp.uid('acc'), pg_temp.uid('h_hidden'), pg_temp.uid('sup'));
  -- an order PR-04 left ready_for_dispatch (packaging evidence + sent dispatch)
  PERFORM pg_temp.done('h_ready', '30000010', 'KK10'); PERFORM public.start_order_packaging(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('h_ready'));
  DECLARE ev uuid := gen_random_uuid(); dp uuid := gen_random_uuid(); o uuid := pg_temp.uid('h_ready'); a uuid := pg_temp.uid('acc'); u uuid := pg_temp.uid('logi');
  BEGIN
    INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
      VALUES (ev, a, o, 'evidence', 'active', 'direct', 'h1-ready-ev', 'account-' || a || '/orders/' || o || '/evidences/' || ev || '/f.pdf', 'f.pdf', 'application/pdf', 10, encode(sha256(convert_to('h1ev', 'UTF8')), 'hex'), 'upload', u);
    INSERT INTO public.order_template_dispatches (id, account_id, order_id, request_key, status, evidence_document_id, template_name, template_language, actor_user_id)
      VALUES (dp, a, o, 'h1-ready-d', 'claimed', ev, 't', 'es', u);
    UPDATE public.order_template_dispatches SET status = 'sending', sending_at = now() WHERE id = dp;
    UPDATE public.order_template_dispatches SET status = 'sent', wamid = 'wamid.h1', finished_at = now() WHERE id = dp;
    UPDATE public.order_logistics SET status = 'ready_for_dispatch', evidence_document_id = ev, packaging_completed_at = now(), packaging_completed_by = u, completed_dispatch_id = dp, version = version + 1 WHERE order_id = o;
  END;
  PERFORM pg_temp.expect('QA11 compatibility: manual registration of a ready_for_dispatch order still works as before',
    pg_temp.sm(pg_temp.rpc(format('select public.register_order_shipment(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('h_ready'), '30000010', 'kk10'))) || '|' || pg_temp.sh('h_ready'),
    'ok|30000010/KK10/1/manual/active/-');
  PERFORM pg_temp.expect('QA11 manual registration of a packing order is still refused (that RPC is unchanged)',
    pg_temp.sm(pg_temp.rpc(format('select public.register_order_shipment(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('h_pack'), '30000001', 'KK01'))), 'no:not_ready_for_dispatch');
  PERFORM pg_temp.auto(TRUE);

  f := pg_temp.fp();
  r := pg_temp.recon(FALSE);
  PERFORM pg_temp.expect('QA10 the dry run writes nothing', pg_temp.fp(), f);
  PERFORM pg_temp.expect('QA10 dry run classification',
    concat_ws(',', pg_temp.item(r, 'h_pack'), pg_temp.item(r, 'h_val'), pg_temp.item(r, 'h_miss'), pg_temp.item(r, 'h_bad'), pg_temp.item(r, 'h_dup1'), pg_temp.item(r, 'h_dup2'),
      pg_temp.item(r, 'h_conf'), pg_temp.item(r, 'h_canc'), pg_temp.item(r, 'h_fin'), pg_temp.item(r, 'h_hidden'), pg_temp.item(r, 'h_ready'), pg_temp.item(r, 'q15m'), pg_temp.item(r, 'q9f')),
    'eligible_register,eligible_register,identifiers_missing,identifiers_invalid,guide_in_use,guide_in_use,voucher_conflict,cancelled,finalized,list_excluded,already_tracked,identifier_conflict,absent');
  PERFORM pg_temp.expect('QA10 the report never carries a full guide', (r::text NOT LIKE '%30000001%')::text || '/' || (SELECT x ->> 'number' FROM jsonb_array_elements(r -> 'items') x WHERE x ->> 'order_id' = pg_temp.uid('h_pack')::text), 'true/*****001');
  PERFORM pg_temp.expect('QA10 totals add up', ((SELECT sum(value::int) FROM jsonb_each_text(r -> 'counts')) = (r ->> 'processed')::int)::text, 'true');
  -- batching: walking with small pages visits every row exactly once
  DECLARE after uuid; page jsonb; seen int := 0;
  BEGIN
    LOOP
      page := public.reconcile_shalom_voucher_shipments(pg_temp.uid('acc'), pg_temp.uid('sup'), FALSE, 3, after);
      seen := seen + (page ->> 'processed')::int;
      after := (page ->> 'next_after')::uuid;
      EXIT WHEN after IS NULL;
    END LOOP;
    PERFORM pg_temp.expect('QA10 batched walk covers the same set', seen::text, r ->> 'processed');
  END;

  r := pg_temp.recon(TRUE);
  PERFORM pg_temp.expect('QA01 / QA21 reconciliation registers the previously validated vouchers, packing included, without moving logistics',
    pg_temp.item(r, 'h_pack') || '|' || pg_temp.sh('h_pack') || '|' || pg_temp.ls('h_pack') || '|' || pg_temp.item(r, 'h_val') || '|' || pg_temp.sh('h_val'),
    'registered|30000001/KK01/1/voucher_auto/active/-|packing|registered|30000002/KK02/1/voucher_auto/active/-');
  PERFORM pg_temp.expect('QA06 / QA07 / QA15 excluded orders stay without tracking',
    concat_ws(',', pg_temp.sh('h_miss'), pg_temp.sh('h_bad'), pg_temp.sh('h_dup1'), pg_temp.sh('h_dup2'), pg_temp.sh('h_conf'), pg_temp.sh('h_canc'), pg_temp.sh('h_fin'), pg_temp.sh('h_hidden')),
    'none,none,none,none,none,none,none,none');
  PERFORM pg_temp.expect('QA06 replaying the validation on a cancelled order stays inert',
    (SELECT CASE WHEN pg_temp.validate('h_canc-v', pg_temp.g('30000007', 'KK07')) LIKE 'ok:changed=false' AND pg_temp.sh('h_canc') = 'none' THEN 'inert' ELSE 'changed' END), 'inert');
  PERFORM pg_temp.auto(FALSE); PERFORM pg_temp.mko('h_canc2'); PERFORM pg_temp.voucher('h_canc2-v', 'h_canc2'); PERFORM pg_temp.auto(TRUE);
  INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES (pg_temp.uid('acc'), pg_temp.uid('h_canc2'), 'synthetic', pg_temp.uid('sup'), 'Sup');
  -- Integrated line: the F3-05B.3 guard (20261216) refuses first with the structured reason order_cancelled; on the Olva-only line the same case surfaced later as a
  -- trigger exception (ERR:...order_cancelled). Either way nothing is validated and no tracking is registered ('none').
  PERFORM pg_temp.expect('QA06 a pending voucher of a cancelled order cannot be validated at all',
    (pg_temp.validate('h_canc2-v', pg_temp.g('30000077', 'KK77')) = 'no:order_cancelled')::text || '|' || pg_temp.sh('h_canc2'), 'true|none');
  f := pg_temp.fp();
  r := pg_temp.recon(TRUE);
  PERFORM pg_temp.expect('QA03 running the reconciliation again changes nothing (idempotent, no repeated audit)', pg_temp.fp(), f);
  PERFORM pg_temp.expect('QA03 second run reports them as already tracked', pg_temp.item(r, 'h_pack') || '/' || pg_temp.item(r, 'h_val'), 'already_tracked/already_tracked');

  -- manual delivery and cancellation after the automatic registration keep their rules
  INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES (pg_temp.uid('acc'), TRUE)
    ON CONFLICT (account_id) DO UPDATE SET order_payments_enabled = TRUE;
  r := pg_temp.rpc(format('select public.cancel_order_confirmation(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('h_val'), 'synthetic'));
  PERFORM pg_temp.expect('QA06 the cancelled order is stopped and never claimed again', pg_temp.sm(r) || '|' || pg_temp.sh('h_val') || '|' || jsonb_array_length(pg_temp.claimed('h_val'))::text || '|' || pg_temp.item(pg_temp.recon(TRUE), 'h_val'),
    'ok:changed=true|30000002/KK02/1/voucher_auto/stopped/-|0|cancelled');
END $$;

-- OBS helpers
CREATE FUNCTION pg_temp.susp(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT suspended_reason FROM public.order_shipments WHERE order_id = pg_temp.uid(p_order)), '-') $$;
CREATE FUNCTION pg_temp.n_ev(p_order text, p_type text) RETURNS text LANGUAGE sql AS $$
  SELECT count(*)::text FROM public.order_shipment_events WHERE order_id = pg_temp.uid(p_order) AND event_type = p_type $$;
CREATE FUNCTION pg_temp.msgs(p_order text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(kind || ':' || status, ',' ORDER BY kind), '-') FROM public.order_shipment_messages WHERE order_id = pg_temp.uid(p_order) $$;
CREATE FUNCTION pg_temp.claim_at(p_order text, p_after interval) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.claim_shipment_polls(5, 600, pg_temp.uid(p_order), now() + p_after) $$;
CREATE FUNCTION pg_temp.apply_at(p_order text, p_claim jsonb, p_status text, p_after interval) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.apply_shipment_poll(
    p_account => pg_temp.uid('acc'), p_order => pg_temp.uid(p_order), p_claim_token => (p_claim -> 0 ->> 'claim_token')::uuid,
    p_identifier_version => (p_claim -> 0 ->> 'identifier_version')::integer, p_started_at => now() + p_after, p_finished_at => now() + p_after,
    p_trigger => 'cron', p_outcome => 'ok', p_http_status => 200, p_latency_ms => 10, p_normalized => p_status, p_raw_summary => '{"origen":true}'::jsonb,
    p_raw_hash => 'h-' || p_status, p_destination_at => NULL, p_next_poll_at => CASE WHEN p_status = 'delivered' THEN NULL ELSE now() + p_after + interval '3 hours' END,
    p_attention => FALSE, p_error_code => NULL, p_now => now() + p_after) $$;
CREATE FUNCTION pg_temp.revalidate(p_order text, p_doc text, p_number text, p_code text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.voucher(p_doc, p_order);
  RETURN pg_temp.validate(p_doc, pg_temp.g(p_number, p_code));
END $$;
CREATE FUNCTION pg_temp.correct(p_order text, p_number text, p_code text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.sm(pg_temp.rpc(format('select public.correct_order_shipment_identifier(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid(p_order), p_number, p_code))) $$;
CREATE FUNCTION pg_temp.pending(p_order text, p_user text DEFAULT 'logi') RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.uid(p_user), 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.uid(p_user)::text, TRUE);
  r := public.order_voucher_tracking_pending(pg_temp.uid('acc'), pg_temp.uid(p_order));
  RETURN (r ->> 'pending') || ':' || COALESCE(r ->> 'reason', '-');
END $$;

DO $$
DECLARE r jsonb; c jsonb;
BEGIN
  -- ============ OBS01: a contradicting voucher SUSPENDS the active guide, reversibly ============
  UPDATE public.order_payment_settings SET activated_at = COALESCE(activated_at, now()) WHERE account_id = pg_temp.uid('acc');
  UPDATE public.order_shipment_settings SET destination_customer_message_enabled = TRUE,
         customer_message_template_name = 'h1_day15', customer_message_template_language = 'es',
         arrival_message_template_name = 'h1_arrival', arrival_message_template_language = 'es',
         voucher_message_template_name = 'h1_voucher', voucher_message_template_language = 'es'
   WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('OBS01 incomplete vouchers never suspend the guide', pg_temp.susp('q5'), '-');
  PERFORM pg_temp.expect('OBS01 the historical reconciliation reports a conflict without suspending', pg_temp.susp('q15m'), '-');
  PERFORM pg_temp.auto(FALSE);
  PERFORM pg_temp.done('lm', '40000090', 'LM01');
  INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_source, next_poll_at, created_by)
    VALUES (pg_temp.uid('lm'), pg_temp.uid('acc'), '88888888', 'LM01', 'manual', now(), pg_temp.uid('logi'));
  PERFORM pg_temp.auto(TRUE);
  PERFORM pg_temp.expect('OBS01 a LIVE voucher contradicting a typed guide suspends it and keeps it',
    pg_temp.revalidate('lm', 'lm-v2', '40000091', 'LM02') || '|' || pg_temp.sh('lm') || '|' || pg_temp.susp('lm'), 'ok:changed=true|88888888/LM01/1/manual/active/-|voucher_contradiction');
  PERFORM pg_temp.done('s1', '40000001', 'SS01'); PERFORM pg_temp.done('s2', '40000002', 'SS02');
  PERFORM pg_temp.apply('s1', pg_temp.claimed('s1'), 'in_transit');
  c := pg_temp.claim_at('s1', interval '4 hours');
  PERFORM pg_temp.expect('OBS01 the guide of another order on a new voucher suspends: state, last status and version are preserved',
    pg_temp.revalidate('s1', 's1-v2', '40000002', 'SS02') || '|' || pg_temp.sh('s1') || '|' || pg_temp.susp('s1') || '|' || pg_temp.n_ev('s1', 'tracking_suspended') || '|' || pg_temp.n_ev('s1', 'status_changed'),
    'ok:changed=true|40000001/SS01/1/voucher_auto/active/in_transit|voucher_contradiction|1|1');
  r := pg_temp.apply_at('s1', c, 'delivered', interval '4 hours');
  PERFORM pg_temp.expect('OBS01 an answer already in flight is ignored', (r ->> 'applied') || '|' || pg_temp.sh('s1'), 'false|40000001/SS01/1/voucher_auto/active/in_transit');
  PERFORM pg_temp.expect('OBS01 a suspended guide is never claimed', jsonb_array_length(pg_temp.claim_at('s1', interval '30 days'))::text, '0');
  r := pg_temp.rpc(format('select public.request_shipment_refresh(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('s1')));
  PERFORM pg_temp.expect('OBS01 a manual refresh does not lift the suspension', pg_temp.sm(r) || '|' || pg_temp.susp('s1'), 'ERR:55000:shipment_suspended|voucher_contradiction');
  PERFORM pg_temp.expect('OBS01 correcting the guide releases it (new version)',
    pg_temp.correct('s1', '40000011', 'SS11') || '|' || pg_temp.sh('s1') || '|' || pg_temp.susp('s1') || '|' || pg_temp.n_ev('s1', 'tracking_resumed') || '|' || jsonb_array_length(pg_temp.claim_at('s1', interval '1 second'))::text,
    'ok:changed=true|40000011/SS11/2/manual/active/-|-|1|1');

  -- notices and timers of a suspended guide
  PERFORM pg_temp.done('s3', '40000003', 'SS03');
  PERFORM pg_temp.apply('s3', pg_temp.claimed('s3'), 'at_destination');
  PERFORM pg_temp.expect('OBS01 fixture: one arrival notice is pending', pg_temp.msgs('s3'), 'destination_arrival_customer:pending');
  PERFORM pg_temp.revalidate('s3', 's3-v2', '40000002', 'SS02');
  PERFORM pg_temp.expect('OBS01 the pending notice of a questioned guide is not claimed', jsonb_array_length(public.claim_shipment_messages(5, 600, 3, pg_temp.uid('s3'), now() + interval '1 day'))::text || '|' || pg_temp.msgs('s3'), '0|destination_arrival_customer:pending');
  PERFORM public.evaluate_pickup_day15(now() + interval '16 days');
  PERFORM public.evaluate_destination_alerts(now() + interval '16 days');
  PERFORM public.evaluate_pickup_abandonment(now() + interval '21 days');
  PERFORM pg_temp.expect('OBS01 no day-15 notice, no alert, no abandonment while suspended',
    pg_temp.msgs('s3') || '|' || (SELECT count(*)::text FROM public.order_shipment_alerts WHERE order_id = pg_temp.uid('s3')) || '|' || (SELECT pickup_state FROM public.order_shipments WHERE order_id = pg_temp.uid('s3')),
    'destination_arrival_customer:pending|0|waiting_pickup');
  r := pg_temp.rpc(format('with i as (insert into public.order_shipment_voucher_messages (account_id, order_id, identifier_version, status, claim_token, lease_until) values (%L,%L,1,''claimed'',gen_random_uuid(),now()) returning 1) select to_jsonb(count(*)) from i',
    pg_temp.uid('acc'), pg_temp.uid('s3')));
  PERFORM pg_temp.expect('OBS01 no voucher notice can be claimed for a suspended guide', pg_temp.sm(r) || '|' || (SELECT count(*)::text FROM public.order_shipment_voucher_messages WHERE order_id = pg_temp.uid('s3')), 'ERR:55000:shipment_suspended|0');
  PERFORM pg_temp.expect('OBS01 a voucher agreeing again releases it: same version, same episode, the same single notice becomes claimable',
    pg_temp.revalidate('s3', 's3-v3', '40000003', 'SS03') || '|' || pg_temp.sh('s3') || '|' || pg_temp.susp('s3') || '|' || (SELECT destination_episode::text FROM public.order_shipments WHERE order_id = pg_temp.uid('s3'))
      || '|' || jsonb_array_length(pg_temp.claim_at('s3', interval '1 second'))::text || '|' || jsonb_array_length(public.claim_shipment_messages(5, 600, 3, pg_temp.uid('s3'), now() + interval '1 day'))::text || '|' || pg_temp.msgs('s3'),
    'ok:changed=true|40000003/SS03/1/voucher_auto/active/at_destination|-|1|1|1|destination_arrival_customer:claimed');
  PERFORM pg_temp.revalidate('s3', 's3-v4', '40000002', 'SS02');
  PERFORM public.stop_order_shipment(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('s3'), 'manual');
  PERFORM pg_temp.expect('OBS01 stopping a suspended guide stays possible', pg_temp.susp('s3') || '|' || (SELECT tracking_state FROM public.order_shipments WHERE order_id = pg_temp.uid('s3')), '-|stopped');

  -- ============ OBS02: the operator sees why a validated voucher is not in tracking ============
  PERFORM pg_temp.expect('OBS02 pending reasons', concat_ws(',', pg_temp.pending('q4a'), pg_temp.pending('q4c'), pg_temp.pending('q15b')), 'true:identifiers_missing,true:identifiers_invalid,true:guide_in_use');
  PERFORM pg_temp.expect('OBS02 nothing pending for a tracked or cancelled order', pg_temp.pending('q1') || ',' || pg_temp.pending('h_canc'), 'false:-,false:-');
  PERFORM pg_temp.expect('OBS02 no information for commercial or another account', pg_temp.pending('q4a', 'comm') || ',' || pg_temp.pending('q4a', 'foreign'), 'false:-,false:-');
  PERFORM pg_temp.auto(FALSE);
  PERFORM pg_temp.expect('OBS02 silent with the switch OFF', pg_temp.pending('q4a'), 'false:-');
  PERFORM pg_temp.done('vo', '41000001', 'VO01');
  PERFORM pg_temp.auto(TRUE);
  PERFORM pg_temp.expect('OBS02 a voucher validated before activation shows as awaiting reconciliation', pg_temp.pending('vo'), 'true:eligible_register');

  -- ============ OBS03: manual and automatic registration share one duplicate rule ============
  PERFORM pg_temp.expect('OBS03 a manual correction cannot take the guide of another tracked order', pg_temp.correct('b1', '21000002', 'GG02') || '|' || pg_temp.sh('b1'), 'ERR:23505:guide_in_use|21000001/GG01/1/voucher_auto/active/-');
  PERFORM pg_temp.expect('OBS03 nor a guide on another order''s validated voucher', pg_temp.correct('b1', '41000001', 'VO01'), 'ERR:23505:guide_in_use');
  PERFORM pg_temp.mko('dupm');
  r := pg_temp.rpc(format('with i as (insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_source, next_poll_at, created_by) values (%L,%L,%L,%L,%L,now(),%L) returning 1) select to_jsonb(count(*)) from i',
    pg_temp.uid('dupm'), pg_temp.uid('acc'), '21000002', 'GG02', 'manual', pg_temp.uid('logi')));
  PERFORM pg_temp.expect('OBS03 no new row can duplicate a guide', pg_temp.sh('dupm'), 'none');
  PERFORM pg_temp.done('iso', '41000002', 'VO02', 'acc_f', 'foreign');
  PERFORM pg_temp.expect('OBS03 the rule is isolated by account', pg_temp.correct('b2', '41000002', 'VO02'), 'ok:changed=true');
  PERFORM pg_temp.auto(FALSE);
  PERFORM pg_temp.expect('OBS03 with the switch OFF manual behaviour is the previous one', pg_temp.correct('b3', '41000001', 'VO01'), 'ok:changed=true');
  PERFORM pg_temp.auto(TRUE);

  -- ============ OBS04: early registration in packing: no duplicate notices, no undue finalization ============
  PERFORM pg_temp.done('p1', '42000001', 'PP01'); PERFORM public.start_order_packaging(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('p1'));
  PERFORM pg_temp.apply('p1', pg_temp.claimed('p1'), 'at_destination');
  PERFORM pg_temp.apply_at('p1', pg_temp.claim_at('p1', interval '4 hours'), 'at_destination', interval '4 hours');
  PERFORM public.evaluate_pickup_day15(now() + interval '16 days');
  PERFORM public.evaluate_pickup_day15(now() + interval '16 days');
  PERFORM pg_temp.expect('OBS04 one arrival and one day-15 notice, whatever the repetitions', pg_temp.msgs('p1') || '|' || pg_temp.n_ev('p1', 'destination_arrival_message_due') || '|' || pg_temp.ls('p1'),
    'destination_15d_customer:pending,destination_arrival_customer:pending|1|packing');
  PERFORM pg_temp.apply_at('p1', pg_temp.claim_at('p1', interval '17 days'), 'delivered', interval '17 days');
  PERFORM public.evaluate_order_finalizations(now() + interval '18 days', 200, pg_temp.uid('acc'));
  PERFORM pg_temp.expect('OBS04 delivered but NOT paid does not finalize, and packaging is not completed by the carrier',
    (SELECT count(*)::text FROM public.order_finalizations WHERE order_id = pg_temp.uid('p1')) || '|' || pg_temp.ls('p1'), '0|packing');
  PERFORM pg_temp.done('p2', '42000002', 'PP02'); PERFORM public.start_order_packaging(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('p2'));
  r := public.register_order_payment(pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('p2'), 'h1-pay', '10.00', 'full', 'yape', 'H1OP1', now(), NULL, NULL);
  PERFORM public.confirm_order_payment(pg_temp.uid('acc'), pg_temp.uid('logi'), (r ->> 'payment_id')::uuid);
  PERFORM pg_temp.expect('OBS04 paid but not delivered does not finalize', (SELECT count(*)::text FROM public.order_finalizations WHERE order_id = pg_temp.uid('p2')), '0');
  PERFORM pg_temp.apply('p2', pg_temp.claimed('p2'), 'delivered');
  PERFORM public.evaluate_order_finalizations(now() + interval '1 day', 200, pg_temp.uid('acc'));
  PERFORM pg_temp.expect('OBS04 EXISTING rule, unchanged: paid + delivered by Shalom finalizes even if packaging was not closed',
    (SELECT count(*)::text FROM public.order_finalizations WHERE order_id = pg_temp.uid('p2')) || '|' || pg_temp.ls('p2'), '1|packing');

  -- ============ switch OFF does not stop what is already registered ============
  PERFORM pg_temp.done('w1', '43000001', 'WW01');
  PERFORM pg_temp.auto(FALSE);
  PERFORM pg_temp.expect('SWITCH OFF: an already registered shipment is still claimed by the poller', jsonb_array_length(pg_temp.claimed('w1'))::text, '1');
  UPDATE public.order_shipments SET claim_token = NULL, lease_until = NULL WHERE order_id = pg_temp.uid('w1');
END $$;

-- the operational pause / resume scripts, exactly as an operator runs them
SELECT v AS account FROM ids WHERE k = 'acc' \gset
\i scripts/ops/shalom-h1/PAUSE.sql
DO $$
BEGIN
  PERFORM pg_temp.expect('PAUSE.sql: the automatic shipments stop being claimed, history kept', pg_temp.susp('w1') || '|' || jsonb_array_length(pg_temp.claimed('w1'))::text || '|' || pg_temp.n_ev('w1', 'shipment_registered'), 'operator_pause|0|1');
  PERFORM pg_temp.expect('PAUSE.sql leaves typed guides and questioned guides as they were', pg_temp.susp('h_ready') || '|' || pg_temp.susp('lm'), '-|voucher_contradiction');
END $$;
\i scripts/ops/shalom-h1/RESUME.sql
DO $$
BEGIN
  PERFORM pg_temp.expect('RESUME.sql releases only the operator pause', pg_temp.susp('w1') || '|' || jsonb_array_length(pg_temp.claimed('w1'))::text || '|' || pg_temp.susp('lm'), '-|1|voucher_contradiction');
END $$;

ROLLBACK;
