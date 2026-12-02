-- Behaviour test for 20261219000000_order_voucher_drafts.sql (VOUCHER-DRAFTS-01: save as draft -> send to review | delete while draft). Run against a database
-- that already has ALL migrations applied:
--   psql -v ON_ERROR_STOP=1 -f supabase/ci/order-voucher-drafts-test.sql
-- One transaction that ends in ROLLBACK, synthetic users/accounts only: nothing persists, no existing row is touched.
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid; c uuid; conv uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','sup','comm','logi','logiv','none','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'olg-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc   FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','comm','logi','none'));
  UPDATE profiles SET account_id = acc, account_role = 'viewer' WHERE user_id = (SELECT v FROM ids WHERE k = 'logiv');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = (SELECT v FROM ids WHERE k = 'sup');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = (SELECT v FROM ids WHERE k = 'comm');
  UPDATE profiles SET operational_role = 'logistics'  WHERE user_id IN (SELECT v FROM ids WHERE k IN ('logi','logiv'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled, multiproduct_enabled) VALUES (acc, TRUE, TRUE, TRUE), (acc_f, TRUE, TRUE, FALSE)
    ON CONFLICT (account_id) DO UPDATE SET confirm_enabled = TRUE, logistics_mvp_enabled = TRUE, multiproduct_enabled = EXCLUDED.multiproduct_enabled;

  -- conversations c1 (order o1), c2 (order o2), c3 (multiproduct order), cf (foreign account)
  FOREACH kk IN ARRAY ARRAY['c1','c2','c3','cf'] LOOP
    c := gen_random_uuid(); conv := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name)
      VALUES (c, (SELECT v FROM ids WHERE k = CASE WHEN kk = 'cf' THEN 'foreign' ELSE 'owner' END), CASE WHEN kk = 'cf' THEN acc_f ELSE acc END, '5196' || floor(random()*1e8)::int, 'OLG ' || kk);
    INSERT INTO conversations (id, user_id, account_id, contact_id)
      VALUES (conv, (SELECT v FROM ids WHERE k = CASE WHEN kk = 'cf' THEN 'foreign' ELSE 'owner' END), CASE WHEN kk = 'cf' THEN acc_f ELSE acc END, c);
    INSERT INTO ids VALUES ('conv_' || kk, conv), ('contact_' || kk, c);
  END LOOP;

  -- plain orders inserted directly (as they exist for any account)
  INSERT INTO ids SELECT 'o1', gen_random_uuid(); INSERT INTO ids SELECT 'o2', gen_random_uuid(); INSERT INTO ids SELECT 'o3', gen_random_uuid(); INSERT INTO ids SELECT 'of', gen_random_uuid();
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES ((SELECT v FROM ids WHERE k='o1'), acc, (SELECT v FROM ids WHERE k='conv_c1'), 'OLG one', '900000001', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'OLG-o1', 'held'),
           ((SELECT v FROM ids WHERE k='o2'), acc, (SELECT v FROM ids WHERE k='conv_c2'), 'OLG two', '900000002', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'OLG-o2', 'held'),
           ((SELECT v FROM ids WHERE k='o3'), acc, NULL, 'OLG three', '900000003', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'OLG-o3', 'held'),
           ((SELECT v FROM ids WHERE k='of'), acc_f, (SELECT v FROM ids WHERE k='conv_cf'), 'OLG foreign', '900000004', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'OLG-of', 'held');

  -- chat media: m1 in c1, m2 in c2, mf in the foreign conversation
  INSERT INTO ids SELECT 'm1', gen_random_uuid(); INSERT INTO ids SELECT 'm2', gen_random_uuid(); INSERT INTO ids SELECT 'mf', gen_random_uuid();
  INSERT INTO messages (id, conversation_id, sender_type, content_type, media_url) VALUES
    ((SELECT v FROM ids WHERE k='m1'), (SELECT v FROM ids WHERE k='conv_c1'), 'customer', 'image', 'https://example.invalid/m1.jpg'),
    ((SELECT v FROM ids WHERE k='m2'), (SELECT v FROM ids WHERE k='conv_c2'), 'customer', 'image', 'https://example.invalid/m2.jpg'),
    ((SELECT v FROM ids WHERE k='mf'), (SELECT v FROM ids WHERE k='conv_cf'), 'customer', 'image', 'https://example.invalid/mf.jpg');
END $$;

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

-- Browser-role probe (authenticated session, RLS applies).
CREATE FUNCTION pg_temp.run(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_caller); r text; n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    IF p_sql ILIKE 'select%' THEN
      EXECUTE p_sql INTO r;
    ELSIF p_sql ILIKE 'update%' OR p_sql ILIKE 'delete%' THEN
      EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; r := n::text;
    ELSE
      EXECUTE p_sql; r := 'OK';
    END IF;
  EXCEPTION WHEN OTHERS THEN
    r := 'ERR:' || SQLSTATE || ':' || SQLERRM;
  END;
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  RAISE NOTICE 'PASS %', p_name;
END $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual boolean, p_expected text) RETURNS void LANGUAGE sql AS $$ SELECT pg_temp.expect(p_name, p_actual::text, p_expected) $$;

-- Service-role path (the RPCs): errors are returned as {"err": "SQLSTATE:message"} instead of aborting the test.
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

-- One-line summary of an RPC result.
CREATE FUNCTION pg_temp.sm(j jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT CASE
    WHEN j ? 'err' THEN 'ERR:' || (j->>'err')
    WHEN (j->>'ok') = 'true' THEN 'ok' || COALESCE(':created=' || (j->>'created'), '') || COALESCE(':changed=' || (j->>'changed'), '')
    ELSE 'no:' || COALESCE(j->>'reason', '?')
  END $$;

CREATE FUNCTION pg_temp.h(p text) RETURNS text LANGUAGE sql AS $$ SELECT encode(sha256(convert_to(p, 'UTF8')), 'hex') $$;

-- register a voucher: actor key, account key, order key (or NULL = bulk), request key, content seed
CREATE FUNCTION pg_temp.reg(p_actor text, p_acc text, p_order text, p_key text, p_seed text, p_batch uuid DEFAULT NULL, p_allow boolean DEFAULT FALSE) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE d uuid := gen_random_uuid(); o uuid := CASE WHEN p_order IS NULL THEN NULL ELSE pg_temp.uid(p_order) END; r jsonb;
BEGIN
  r := pg_temp.rpc(format('select public.register_order_document(%L,%L,%L,%L,%L,%L,%L,%L,%L,%s,%L,%L)',
    pg_temp.uid(p_acc), pg_temp.uid(p_actor), d, o, p_batch, p_key,
    'account-' || pg_temp.uid(p_acc) || '/orders/' || COALESCE(p_order, 'unassigned') || '/vouchers/' || d || '/v.pdf', 'v.pdf', 'application/pdf', 1000, pg_temp.h(p_seed), p_allow));
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.cnt(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; BEGIN EXECUTE 'select count(*)::text from ' || p_sql INTO r; RETURN r; END $$;
CREATE FUNCTION pg_temp.docid(p_key text) RETURNS uuid LANGUAGE sql AS $$ SELECT id FROM public.order_documents WHERE request_key = p_key $$;
CREATE FUNCTION pg_temp.drow(p_key text, p_col text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; BEGIN EXECUTE format('select %I::text from public.order_documents where request_key = %L', p_col, p_key) INTO r; RETURN r; END $$;
CREATE FUNCTION pg_temp.lrow(p_order text, p_col text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; BEGIN EXECUTE format('select %I::text from public.order_logistics where order_id = %L', p_col, pg_temp.uid(p_order)) INTO r; RETURN COALESCE(r, 'none'); END $$;
-- Scoped to the synthetic accounts of this test, so rows that already exist in the database (other QA runs) never leak into the expectations.
CREATE FUNCTION pg_temp.ev(p_where text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; BEGIN EXECUTE format('select COALESCE(string_agg(event_type || case when outcome = ''error'' then ''!'' else '''' end, '','' order by created_at, id), ''-'') from public.order_logistics_events where (%s) and account_id in (%L, %L)', p_where, pg_temp.uid('acc'), pg_temp.uid('acc_f')) INTO r; RETURN r; END $$;
CREATE FUNCTION pg_temp.review(p_actor text, p_key text, p_action text, p_data text DEFAULT NULL, p_expected int DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.rpc(format('select public.review_order_document(%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor), pg_temp.docid(p_key), p_action, p_expected, p_data)) $$;

-- draft helpers ---------------------------------------------------------------------------------------------------------------------------
-- save a draft: actor key, account key, order key, request key, content seed, allow duplicate
CREATE FUNCTION pg_temp.sd(p_actor text, p_acc text, p_order text, p_key text, p_seed text, p_allow boolean DEFAULT FALSE) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE d uuid := gen_random_uuid(); o uuid := CASE WHEN p_order IS NULL THEN NULL ELSE pg_temp.uid(p_order) END;
BEGIN
  RETURN pg_temp.rpc(format('select public.save_order_voucher_draft(%L,%L,%L,%L,%L,%L,%L,%L,%s,%L,%L)',
    pg_temp.uid(p_acc), pg_temp.uid(p_actor), d, o, p_key,
    'account-' || pg_temp.uid(p_acc) || '/orders/' || COALESCE(p_order, 'unassigned') || '/vouchers/' || d || '/v.pdf', 'v.pdf', 'application/pdf', 1000, pg_temp.h(p_seed), p_allow));
END $$;
-- submit / discard a draft by request key
CREATE FUNCTION pg_temp.tr(p_fn text, p_actor text, p_acc text, p_key text, p_expected int DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.rpc(format('select public.%I(%L,%L,%L,%L)', p_fn, pg_temp.uid(p_acc), pg_temp.uid(p_actor), pg_temp.docid(p_key), p_expected)) $$;

DO $$
DECLARE r text;
BEGIN
  -- ================= CATALOG =================
  PERFORM pg_temp.expect('draft RPCs are service_role only (no browser role may execute them)',
    (SELECT count(*)::text FROM information_schema.routine_privileges
      WHERE routine_schema = 'public' AND routine_name IN ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft')
        AND grantee IN ('anon','authenticated','PUBLIC')), '0');
  PERFORM pg_temp.expect('the internal transition helper is executable by nobody but its owner',
    (SELECT count(*)::text FROM information_schema.routine_privileges WHERE routine_schema = 'public' AND routine_name = 'order_voucher_draft_transition' AND grantee IN ('anon','authenticated','PUBLIC','service_role')), '0');
  PERFORM pg_temp.expect('a logistics browser session cannot call the RPCs directly',
    left(pg_temp.run('logi', format('select public.discard_order_voucher_draft(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), gen_random_uuid())), 10), 'ERR:42501:');

  PERFORM pg_temp.expect('the audit vocabulary kept EVERY previous event type (evidence, shipments, payments...) and gained the three draft events',
    (SELECT count(*)::text FROM unnest(ARRAY['voucher_uploaded','voucher_validated','packaging_completed','evidence_uploaded','voucher_draft_saved','voucher_draft_submitted','voucher_draft_discarded']) t
      WHERE pg_get_constraintdef((SELECT oid FROM pg_constraint WHERE conname = 'order_logistics_events_type_check' AND conrelid = 'public.order_logistics_events'::regclass)) LIKE '%''' || t || '''%'), '7');

  -- ================= SAVE =================
  PERFORM pg_temp.expect('logistics saves a draft on a known order', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o1', 'dr-1', 'seed-1')), 'ok:created=true');
  PERFORM pg_temp.expect('the row is a direct DRAFT, uploaded by the actor, row_version 1',
    pg_temp.drow('dr-1', 'status') || '/' || pg_temp.drow('dr-1', 'association') || '/' || pg_temp.drow('dr-1', 'uploaded_by') || '/' || pg_temp.drow('dr-1', 'row_version'),
    'draft/direct/' || pg_temp.uid('logi')::text || '/1');
  PERFORM pg_temp.expect('a draft creates NO logistics row (no advance) and is audited', pg_temp.lrow('o1', 'status') || '/' || pg_temp.ev('document_id = ' || quote_literal(pg_temp.docid('dr-1'))), 'none/voucher_draft_saved');
  PERFORM pg_temp.expect('same key + same content = replay, no second row', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o1', 'dr-1', 'seed-1')) || '/' || pg_temp.cnt('public.order_documents where request_key = ''dr-1'''), 'ok:created=false/1');
  PERFORM pg_temp.expect('same key + different content is a conflict', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o1', 'dr-1', 'other')), 'ERR:22023:request_key_conflict');
  PERFORM pg_temp.expect('the same file as another draft is a duplicate unless allowed', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o2', 'dr-1b', 'seed-1')) || '/' || pg_temp.sm(pg_temp.sd('logi', 'acc', 'o2', 'dr-1c', 'seed-1', TRUE)), 'no:duplicate/ok:created=true');
  PERFORM pg_temp.expect('a draft needs an order (bulk upload is not a draft)', pg_temp.sm(pg_temp.sd('logi', 'acc', NULL, 'dr-bulk', 'seed-b')), 'ERR:22023:invalid_request');
  PERFORM pg_temp.expect('supervisor may save too; commercial, viewer and no-area users may not',
    pg_temp.sm(pg_temp.sd('sup', 'acc', 'o1', 'dr-sup', 'seed-s')) || '/' || pg_temp.sm(pg_temp.sd('comm', 'acc', 'o1', 'dr-comm', 'seed-c')) || '/' || pg_temp.sm(pg_temp.sd('logiv', 'acc', 'o1', 'dr-viewer', 'seed-v')) || '/' || pg_temp.sm(pg_temp.sd('none', 'acc', 'o1', 'dr-none', 'seed-n')),
    'ok:created=true/ERR:42501:forbidden/ERR:42501:forbidden/ERR:42501:forbidden');
  PERFORM pg_temp.expect('another account cannot save a draft on this account''s order', pg_temp.sm(pg_temp.sd('foreign', 'acc_f', 'o1', 'dr-x', 'seed-x')), 'ERR:42501:forbidden');

  -- ================= A DRAFT IS INERT =================
  PERFORM pg_temp.expect('a draft can be neither validated, rejected nor corrected', pg_temp.sm(pg_temp.review('logi', 'dr-1', 'validate', '{"dni":"1"}')) || '/' || pg_temp.sm(pg_temp.review('logi', 'dr-1', 'reject')) || '/' || pg_temp.sm(pg_temp.review('logi', 'dr-1', 'correct', '{"dni":"1"}')), 'no:frozen/no:frozen/no:frozen');
  PERFORM pg_temp.expect('a draft is not read by the OCR', pg_temp.sm(pg_temp.rpc(format('select public.begin_document_ocr(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.docid('dr-1')))), 'no:frozen');
  PERFORM pg_temp.expect('still no logistics row and still a draft after those attempts', pg_temp.lrow('o1', 'status') || '/' || pg_temp.drow('dr-1', 'status'), 'none/draft');
  PERFORM pg_temp.expect('the database refuses to move a draft anywhere but review / discarded, or to change anything else on it',
    pg_temp.sm(pg_temp.rpc(format('update public.order_documents set status = ''validated'' where id = %L returning to_jsonb(1)', pg_temp.docid('dr-1')))) || '/' ||
    pg_temp.sm(pg_temp.rpc(format('update public.order_documents set original_filename = ''x.pdf'' where id = %L returning to_jsonb(1)', pg_temp.docid('dr-1')))) || '/' ||
    pg_temp.sm(pg_temp.rpc(format('update public.order_documents set reviewed_data = ''{"a":"b"}'' where id = %L returning to_jsonb(1)', pg_temp.docid('dr-1')))),
    'ERR:22023:illegal document status transition draft -> validated/ERR:42501:document identity is immutable/ERR:42501:a draft voucher only moves to review or to discarded');

  -- ================= SUBMIT =================
  PERFORM pg_temp.expect('a stale row version is refused', pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'logi', 'acc', 'dr-1', 99)), 'no:stale');
  PERFORM pg_temp.expect('another account cannot submit it (indistinguishable from unknown)', pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'foreign', 'acc_f', 'dr-1')), 'ERR:42501:forbidden');
  PERFORM pg_temp.expect('commercial / viewer cannot submit it', pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'comm', 'acc', 'dr-1')) || '/' || pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'logiv', 'acc', 'dr-1')), 'ERR:42501:forbidden/ERR:42501:forbidden');
  PERFORM pg_temp.expect('supervisor submits it: draft -> pending_review, version bumped, nothing validated',
    pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'sup', 'acc', 'dr-1', 1)) || '/' || pg_temp.drow('dr-1', 'status') || '/' || pg_temp.drow('dr-1', 'row_version') || '/' || pg_temp.lrow('o1', 'status') || '/' || COALESCE(pg_temp.drow('dr-1', 'validated_at'), 'null'),
    'ok:changed=true/pending_review/2/none/null');
  PERFORM pg_temp.expect('submitting twice does not duplicate anything', pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'logi', 'acc', 'dr-1')) || '/' || pg_temp.ev('document_id = ' || quote_literal(pg_temp.docid('dr-1'))), 'ok:changed=false/voucher_draft_saved,voucher_draft_submitted');
  PERFORM pg_temp.expect('the submitter is audited (who), the creator is kept', (SELECT actor_user_id::text FROM public.order_logistics_events WHERE document_id = pg_temp.docid('dr-1') AND event_type = 'voucher_draft_submitted') || '/' || pg_temp.drow('dr-1', 'uploaded_by'), pg_temp.uid('sup')::text || '/' || pg_temp.uid('logi')::text);
  PERFORM pg_temp.expect('the EXISTING review flow now applies (correct, then validate) and advances the order',
    pg_temp.sm(pg_temp.review('logi', 'dr-1', 'correct', '{"dni":"1"}')) || '/' || pg_temp.sm(pg_temp.review('logi', 'dr-1', 'validate')) || '/' || pg_temp.lrow('o1', 'status') || '/' || pg_temp.drow('dr-1', 'status'),
    'ok:changed=true/ok:changed=true/voucher_validated/validated');
  PERFORM pg_temp.expect('a validated voucher can never be deleted through the draft function', pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'logi', 'acc', 'dr-1')) || '/' || pg_temp.drow('dr-1', 'status'), 'no:not_draft/validated');

  -- ================= DISCARD =================
  PERFORM pg_temp.expect('a second draft is saved for deletion', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o2', 'dr-2', 'seed-2')), 'ok:created=true');
  PERFORM pg_temp.expect('without permission nothing is deleted', pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'comm', 'acc', 'dr-2')) || '/' || pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'foreign', 'acc_f', 'dr-2')) || '/' || pg_temp.drow('dr-2', 'status'), 'ERR:42501:forbidden/ERR:42501:forbidden/draft');
  PERFORM pg_temp.expect('discard: logical deletion, row kept, audited, version bumped', pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'logi', 'acc', 'dr-2', 1)) || '/' || pg_temp.drow('dr-2', 'status') || '/' || pg_temp.drow('dr-2', 'row_version') || '/' || pg_temp.ev('document_id = ' || quote_literal(pg_temp.docid('dr-2'))), 'ok:changed=true/discarded/2/voucher_draft_saved,voucher_draft_discarded');
  PERFORM pg_temp.expect('discarding twice is an idempotent replay (no second event)', pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'logi', 'acc', 'dr-2')) || '/' || pg_temp.ev('document_id = ' || quote_literal(pg_temp.docid('dr-2'))), 'ok:changed=false/voucher_draft_saved,voucher_draft_discarded');
  PERFORM pg_temp.expect('a discarded draft cannot be submitted, reviewed or revived', pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'logi', 'acc', 'dr-2')) || '/' || pg_temp.sm(pg_temp.review('logi', 'dr-2', 'validate', '{"dni":"1"}')) || '/' || pg_temp.sm(pg_temp.rpc(format('update public.order_documents set status = ''draft'' where id = %L returning to_jsonb(1)', pg_temp.docid('dr-2')))), 'no:not_draft/no:frozen/ERR:22023:illegal document status transition discarded -> draft');
  PERFORM pg_temp.expect('a discarded draft frees its content: the same file can be saved again', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o2', 'dr-2b', 'seed-2')), 'ok:created=true');
  PERFORM pg_temp.expect('a voucher already in review is never deleted by this function', pg_temp.sm(pg_temp.reg('logi', 'acc', 'o3', 'k-rev', 'seed-r')) || '/' || pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'logi', 'acc', 'k-rev')) || '/' || pg_temp.drow('k-rev', 'status'), 'ok:created=true/no:not_draft/pending_review');

  -- ================= PACKAGING LOCK (no exception for drafts) =================
  PERFORM pg_temp.expect('o2: draft saved, then a voucher is validated and packaging starts',
    pg_temp.sm(pg_temp.reg('logi', 'acc', 'o2', 'k-o2', 'seed-o2')) || '/' || pg_temp.sm(pg_temp.review('logi', 'k-o2', 'validate', '{"dni":"2"}')) || '/' || pg_temp.sm(pg_temp.rpc(format('select public.start_order_packaging(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.uid('o2')))),
    'ok:created=true/ok:changed=true/ok:changed=true');
  PERFORM pg_temp.expect('in packaging: a new draft is refused', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o2', 'dr-lock', 'seed-l')), 'no:order_locked');
  PERFORM pg_temp.expect('in packaging: a draft created BEFORE the lock is frozen in place', pg_temp.drow('dr-1c', 'status'), 'draft');
  PERFORM pg_temp.expect('in packaging: submit and discard of that draft are refused', pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'logi', 'acc', 'dr-1c')) || '/' || pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'logi', 'acc', 'dr-1c')), 'no:order_locked/no:order_locked');

  -- ================= FLAG OFF =================
  UPDATE order_integration_settings SET logistics_mvp_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
  PERFORM pg_temp.expect('flag OFF: save / submit / discard refuse', pg_temp.sm(pg_temp.sd('logi', 'acc', 'o3', 'dr-off', 'seed-off')) || '/' || pg_temp.sm(pg_temp.tr('submit_order_voucher_draft', 'logi', 'acc', 'dr-2b')) || '/' || pg_temp.sm(pg_temp.tr('discard_order_voucher_draft', 'logi', 'acc', 'dr-2b')), 'ERR:42501:feature_disabled/ERR:42501:feature_disabled/ERR:42501:feature_disabled');
  UPDATE order_integration_settings SET logistics_mvp_enabled = TRUE WHERE account_id = pg_temp.uid('acc');

  -- ================= HISTORY UNTOUCHED / NO SIDE EFFECTS =================
  PERFORM pg_temp.expect('no payment, dispatch or template row was created by any draft operation',
    (SELECT count(*)::text FROM public.order_template_dispatches WHERE account_id IN (pg_temp.uid('acc'), pg_temp.uid('acc_f'))), '0');
END $$;

ROLLBACK;
