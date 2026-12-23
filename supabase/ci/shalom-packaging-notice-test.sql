-- Behaviour of 20270221000000_shalom_packaging_notice. Run against a database with ALL migrations applied:
--   psql -v ON_ERROR_STOP=1 -f supabase/ci/shalom-packaging-notice-test.sql
-- One transaction ending in ROLLBACK, synthetic data only.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  RAISE NOTICE 'PASS %', p_name;
END $$;
-- 'ok', the refusal reason, or ERR:<sqlstate>
CREATE FUNCTION pg_temp.rpc(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  BEGIN EXECUTE p_sql INTO r; EXCEPTION WHEN OTHERS THEN RETURN 'ERR:' || SQLSTATE; END;
  RETURN CASE WHEN (r->>'ok') = 'true' THEN 'ok' ELSE COALESCE(r->>'reason', '?') END;
END $$;

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','sup','logi','comm','viewer','none','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'pkn-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc FROM profiles WHERE user_id = pg_temp.uid('owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = pg_temp.uid('foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','logi','comm','none'));
  UPDATE profiles SET account_id = acc, account_role = 'viewer' WHERE user_id = pg_temp.uid('viewer');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('logi','viewer'));
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.uid('comm');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (acc, TRUE, TRUE), (acc_f, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET confirm_enabled = TRUE, logistics_mvp_enabled = TRUE;
  INSERT INTO order_logistics_settings (account_id, shalom_voucher_direct_from) VALUES (acc, now() - interval '30 days'), (acc_f, now() - interval '30 days')
    ON CONFLICT (account_id) DO UPDATE SET shalom_voucher_direct_from = EXCLUDED.shalom_voucher_direct_from;
END $$;

-- An order of an account with its chat; offset is relative to p_base (the cut-off).
CREATE FUNCTION pg_temp.mkorder(p_key text, p_acc text, p_created timestamptz, p_voucher text DEFAULT 'pending_review', p_agency text DEFAULT 'Shalom') RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE o uuid := gen_random_uuid(); c uuid := gen_random_uuid(); conv uuid := gen_random_uuid(); d uuid := gen_random_uuid();
  acc uuid := pg_temp.uid(p_acc); owner uuid := pg_temp.uid(CASE p_acc WHEN 'acc' THEN 'owner' ELSE 'foreign' END);
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, owner, acc, '5197' || lpad(floor(random()*1e7)::int::text, 7, '0'), 'PKN ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (conv, owner, acc, c);
  INSERT INTO messages (conversation_id, sender_type, content_type, content_text) VALUES (conv, 'customer', 'text', 'hola'); -- the 24 h window is open
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, agency, created_at)
    VALUES (o, acc, conv, 'PKN ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'PKN-' || p_key, 'held', p_agency, p_created);
  IF p_voucher IS NOT NULL THEN
    INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by, version, reviewed_data, validated_by, validated_at)
    VALUES (d, acc, o, 'voucher', p_voucher, 'direct', 'v-' || p_key, 'account-' || acc || '/orders/' || o || '/vouchers/' || d || '/v.pdf', 'v.pdf', 'application/pdf', 10,
            encode(sha256(convert_to(p_key, 'UTF8')), 'hex'), 'upload', pg_temp.uid('owner'),
            CASE WHEN p_voucher = 'validated' THEN 1 END, CASE WHEN p_voucher = 'validated' THEN '{}'::jsonb END,
            CASE WHEN p_voucher = 'validated' THEN pg_temp.uid('owner') END, CASE WHEN p_voucher = 'validated' THEN now() END);
  END IF;
  INSERT INTO ids VALUES (p_key, o), (p_key || '_conv', conv);
  RETURN o;
END $$;

CREATE FUNCTION pg_temp.refusal(p_order text, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(public.packaging_notice_refusal(pg_temp.uid(p_acc), pg_temp.uid(p_order)), 'ok') $$;
CREATE FUNCTION pg_temp.photo(p_order text, p_key text, p_actor text DEFAULT 'logi', p_seed text DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $$
DECLARE i uuid := gen_random_uuid();
BEGIN
  RETURN pg_temp.rpc(format('select public.register_packaging_photo(%L,%L,%L,%L,%L,%L,%L,%s,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor), pg_temp.uid(p_order), i, p_key,
    'account-' || pg_temp.uid('acc') || '/orders/x/' || i || '/p.jpg', 'image/jpeg', 100, encode(sha256(convert_to(COALESCE(p_seed, p_key), 'UTF8')), 'hex')));
END $$;
CREATE FUNCTION pg_temp.begin_(p_order text, p_key text, p_actor text DEFAULT 'logi') RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  RETURN pg_temp.rpc(format('select public.begin_packaging_notice(%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid(p_actor), pg_temp.uid(p_order), p_key));
END $$;
CREATE FUNCTION pg_temp.notice(p_order text, p_key text) RETURNS uuid LANGUAGE sql AS $$
  SELECT id FROM public.order_packaging_notices WHERE order_id = pg_temp.uid(p_order) AND request_key = p_key $$;
CREATE FUNCTION pg_temp.mark(p_order text, p_key text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  RETURN pg_temp.rpc(format('select public.mark_packaging_notice_sending(%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.notice(p_order, p_key)));
END $$;
CREATE FUNCTION pg_temp.finish(p_order text, p_key text, p_outcome text, p_msg uuid DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  RETURN pg_temp.rpc(format('select public.finish_packaging_notice(%L,%L,%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('logi'), pg_temp.notice(p_order, p_key), p_outcome, p_msg,
    CASE WHEN p_outcome = 'accepted' THEN 'wamid-' || p_key END, CASE WHEN p_outcome <> 'accepted' THEN 'meta_rejected' END));
END $$;
CREATE FUNCTION pg_temp.resolve(p_order text, p_key text, p_res text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  RETURN pg_temp.rpc(format('select public.resolve_packaging_notice(%L,%L,%L,%L,%L)', pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid(p_order), pg_temp.notice(p_order, p_key), p_res));
END $$;
CREATE FUNCTION pg_temp.status(p_order text, p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT status FROM public.order_packaging_notices WHERE order_id = pg_temp.uid(p_order) AND request_key = p_key $$;

-- 1. OFF by default: nothing is in scope, nothing can be written.
SELECT pg_temp.mkorder('early', 'acc', now() - interval '1 day');
SELECT pg_temp.expect('default off', (SELECT packaging_notice_enabled::text || coalesce(packaging_notice_from::text, '-') FROM order_logistics_settings WHERE account_id = pg_temp.uid('acc')), 'false-');
SELECT pg_temp.expect('off: refused', pg_temp.refusal('early'), 'not_activated');
SELECT pg_temp.expect('off: no upload', pg_temp.photo('early', 'k0'), 'not_activated');
UPDATE order_logistics_settings SET packaging_notice_from = '2000-01-01' WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('a supplied cut-off is ignored while off', (SELECT coalesce(packaging_notice_from::text, '-') FROM order_logistics_settings WHERE account_id = pg_temp.uid('acc')), '-');

-- 2. Activation stamps T; it cannot be moved, and pausing keeps it.
UPDATE order_logistics_settings SET packaging_notice_enabled = TRUE, packaging_notice_from = '2000-01-01' WHERE account_id = pg_temp.uid('acc');
CREATE TEMP TABLE t AS SELECT packaging_notice_from AS v FROM order_logistics_settings WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('T is the activation instant, not the supplied date', (SELECT (v > now() - interval '1 minute')::text FROM t), 'true');
SELECT pg_temp.expect('T cannot be moved', pg_temp.rpc(format('update order_logistics_settings set packaging_notice_from = now() - interval ''1 year'' where account_id = %L returning ''{"ok":true}''::jsonb', pg_temp.uid('acc'))), 'ERR:42501');
SELECT pg_temp.expect('T cannot be cleared', pg_temp.rpc(format('update order_logistics_settings set packaging_notice_from = null where account_id = %L returning ''{"ok":true}''::jsonb', pg_temp.uid('acc'))), 'ERR:42501');

SELECT pg_temp.mkorder('before', 'acc', (SELECT v FROM t) - interval '1 microsecond');
SELECT pg_temp.mkorder('at', 'acc', (SELECT v FROM t));
SELECT pg_temp.mkorder('new', 'acc', (SELECT v FROM t) + interval '1 second');
SELECT pg_temp.mkorder('valid', 'acc', (SELECT v FROM t) + interval '1 second', 'validated');
SELECT pg_temp.expect('old order stays out even with a new voucher', pg_temp.refusal('before'), 'before_cutoff');
SELECT pg_temp.expect('the order created at T is in', pg_temp.refusal('at'), 'ok');
SELECT pg_temp.expect('voucher pending review enables', pg_temp.refusal('new'), 'ok');
SELECT pg_temp.expect('voucher validated enables', pg_temp.refusal('valid'), 'ok');

-- 3. Only an uploaded (pending_review / validated) voucher.
SELECT pg_temp.mkorder('v_none', 'acc', (SELECT v FROM t) + interval '1 second', NULL);
SELECT pg_temp.mkorder('v_draft', 'acc', (SELECT v FROM t) + interval '1 second', 'draft');
SELECT pg_temp.mkorder('v_rejected', 'acc', (SELECT v FROM t) + interval '1 second', 'rejected');
SELECT pg_temp.mkorder('v_superseded', 'acc', (SELECT v FROM t) + interval '1 second', 'superseded');
SELECT pg_temp.mkorder('v_discarded', 'acc', (SELECT v FROM t) + interval '1 second', 'discarded');
SELECT pg_temp.expect('voucher ' || k, pg_temp.refusal(k), 'voucher_required') FROM unnest(ARRAY['v_none','v_draft','v_rejected','v_superseded','v_discarded']) k;

-- 4. Account, agency, simplified flow, cancellation.
SELECT pg_temp.mkorder('other', 'acc_f', (SELECT v FROM t) + interval '1 second');
SELECT pg_temp.expect('another account is not activated', pg_temp.refusal('other', 'acc_f'), 'not_activated');
SELECT pg_temp.expect('an order of another account is not reachable', pg_temp.photo('other', 'k-other'), 'ERR:42501');
SELECT pg_temp.mkorder('olva_col', 'acc', (SELECT v FROM t) + interval '1 second', 'pending_review', 'Olva');
SELECT pg_temp.expect('agency other than Shalom', pg_temp.refusal('olva_col'), 'not_shalom');
SELECT pg_temp.mkorder('manual', 'acc', (SELECT v FROM t) + interval '1 second');
INSERT INTO order_tracking_modes (account_id, order_id, tracking_mode, manual_agency_name, configured_by) VALUES (pg_temp.uid('acc'), pg_temp.uid('manual'), 'manual', 'Olva', pg_temp.uid('sup'));
SELECT pg_temp.expect('manual agency', pg_temp.refusal('manual'), 'not_shalom');
SELECT pg_temp.mkorder('standard', 'acc', (SELECT v FROM t) + interval '1 second');
UPDATE order_logistics_settings SET shalom_voucher_direct_from = NULL WHERE account_id = pg_temp.uid('acc');
INSERT INTO order_logistics (order_id, account_id, status) VALUES (pg_temp.uid('standard'), pg_temp.uid('acc'), 'pending_voucher');
UPDATE order_logistics_settings SET shalom_voucher_direct_from = now() - interval '30 days' WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('an order of the previous flow', pg_temp.refusal('standard'), 'not_simplified');
INSERT INTO order_logistics (order_id, account_id, status) VALUES (pg_temp.uid('new'), pg_temp.uid('acc'), 'pending_voucher');
SELECT pg_temp.expect('a simplified logistics row stays eligible', pg_temp.refusal('new'), 'ok');
SELECT pg_temp.mkorder('cancelled', 'acc', (SELECT v FROM t) + interval '1 second');
INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES (pg_temp.uid('acc'), pg_temp.uid('cancelled'), 'x', pg_temp.uid('sup'), 's');
SELECT pg_temp.expect('cancelled order', pg_temp.refusal('cancelled'), 'order_cancelled');
SELECT pg_temp.expect('cancelled: no upload', pg_temp.photo('cancelled', 'k-c'), 'order_cancelled');

-- 5. Roles.
SELECT pg_temp.expect('role ' || k, pg_temp.photo('valid', 'role-' || k, k), 'ERR:42501') FROM unnest(ARRAY['comm','viewer','none','foreign']) k;
SELECT pg_temp.expect('supervisor uploads', pg_temp.photo('valid', 'sup-photo', 'sup'), 'ok');

-- Everything the logistics flow owns, before any send.
CREATE TEMP TABLE snap AS
  SELECT 'l' AS t, to_jsonb(x)::text AS doc FROM order_logistics x
  UNION ALL SELECT 'd', to_jsonb(x)::text FROM order_documents x
  UNION ALL SELECT 'e', to_jsonb(x)::text FROM order_logistics_events x
  UNION ALL SELECT 't', to_jsonb(x)::text FROM order_template_dispatches x;

-- 6. Photo, send, duplicates, failure and retry.
SELECT pg_temp.expect('no send without a photo', pg_temp.begin_('new', 's1'), 'photo_required');
SELECT pg_temp.expect('upload', pg_temp.photo('new', 'p1'), 'ok');
SELECT pg_temp.expect('same upload key again', pg_temp.photo('new', 'p1'), 'ok');
SELECT pg_temp.expect('replace before sending', pg_temp.photo('new', 'p2'), 'ok');
SELECT pg_temp.expect('one active photo, the old one kept', (SELECT string_agg(status, ',' ORDER BY status) FROM order_packaging_photos WHERE order_id = pg_temp.uid('new')), 'active,superseded');
SELECT pg_temp.expect('claim', pg_temp.begin_('new', 's1'), 'ok');
SELECT pg_temp.expect('double click same key', pg_temp.begin_('new', 's1'), 'in_progress');
SELECT pg_temp.expect('second operator other key', pg_temp.begin_('new', 's2'), 'in_progress');
SELECT pg_temp.expect('no replace while a send is open', pg_temp.photo('new', 'p3'), 'in_progress');
SELECT pg_temp.expect('mark', pg_temp.mark('new', 's1'), 'ok');
SELECT pg_temp.expect('mark twice', pg_temp.mark('new', 's1'), 'in_progress');
SELECT pg_temp.expect('failed before acceptance', pg_temp.finish('new', 's1', 'failed'), 'ok');
SELECT pg_temp.expect('a closed attempt is not reused', pg_temp.begin_('new', 's1'), 'attempt_closed');
SELECT pg_temp.expect('retry', pg_temp.begin_('new', 's2'), 'ok');
SELECT pg_temp.expect('retry mark', pg_temp.mark('new', 's2'), 'ok');

-- 7. Accepted and pending blocks; delivered blocks; Meta `failed` afterwards allows a new attempt.
INSERT INTO messages (id, conversation_id, sender_type, content_type, message_id, status) VALUES ('00000000-0000-4000-8000-0000000000a1', pg_temp.uid('new_conv'), 'agent', 'template', 'wamid-s2', 'sent');
SELECT pg_temp.expect('accept', pg_temp.finish('new', 's2', 'accepted', '00000000-0000-4000-8000-0000000000a1'), 'ok');
SELECT pg_temp.expect('accepted replay', pg_temp.begin_('new', 's2'), 'ok');
SELECT pg_temp.expect('accepted, delivery pending: blocked', pg_temp.begin_('new', 's3'), 'already_sent');
SELECT pg_temp.expect('accepted: no replace', pg_temp.photo('new', 'p4'), 'already_sent');
UPDATE messages SET status = 'delivered' WHERE id = '00000000-0000-4000-8000-0000000000a1';
SELECT pg_temp.expect('delivered: blocked', pg_temp.begin_('new', 's3'), 'already_sent');
UPDATE messages SET status = 'failed' WHERE id = '00000000-0000-4000-8000-0000000000a1';
SELECT pg_temp.expect('not delivered: new attempt', pg_temp.begin_('new', 's3'), 'ok');
SELECT pg_temp.expect('the old attempt is recorded as undelivered', pg_temp.status('new', 's2'), 'undelivered');
SELECT pg_temp.expect('attempts are numbered and kept', (SELECT string_agg(attempt || ':' || status, ',' ORDER BY attempt) FROM order_packaging_notices WHERE order_id = pg_temp.uid('new')), '1:failed,2:undelivered,3:claimed');

-- 8. Interrupted and uncertain.
UPDATE order_packaging_notices SET claimed_at = now() - interval '6 minutes' WHERE id = pg_temp.notice('new', 's3');
SELECT pg_temp.expect('an abandoned claim expires', pg_temp.begin_('new', 's4'), 'ok');
SELECT pg_temp.expect('expired', pg_temp.status('new', 's3'), 'failed');
SELECT pg_temp.expect('mark s4', pg_temp.mark('new', 's4'), 'ok');
UPDATE order_packaging_notices SET sending_at = now() - interval '6 minutes' WHERE id = pg_temp.notice('new', 's4');
SELECT pg_temp.expect('an interrupted send is never re-sent', pg_temp.begin_('new', 's5'), 'uncertain');
SELECT pg_temp.expect('became uncertain', pg_temp.status('new', 's4'), 'uncertain');
SELECT pg_temp.expect('uncertain blocks the upload', pg_temp.photo('new', 'p5'), 'uncertain');
SELECT pg_temp.expect('not sent', pg_temp.resolve('new', 's4', 'confirmed_not_sent'), 'ok');
SELECT pg_temp.expect('then a new attempt', pg_temp.begin_('new', 's6'), 'ok');
SELECT pg_temp.expect('mark s6', pg_temp.mark('new', 's6'), 'ok');
SELECT pg_temp.expect('uncertain s6', pg_temp.finish('new', 's6', 'uncertain'), 'ok');
SELECT pg_temp.expect('confirmed sent', pg_temp.resolve('new', 's6', 'confirmed_sent'), 'ok');
SELECT pg_temp.expect('confirmed blocks', pg_temp.begin_('new', 's7'), 'already_sent');
SELECT pg_temp.expect('who resolved', (SELECT (resolved_by = pg_temp.uid('sup') AND actor_user_id = pg_temp.uid('logi'))::text FROM order_packaging_notices WHERE id = pg_temp.notice('new', 's6')), 'true');

-- 9. Conditions checked again right before the send.
CREATE FUNCTION pg_temp.ready(p_key text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.mkorder(p_key, 'acc', (SELECT v FROM t) + interval '1 second');
  PERFORM pg_temp.photo(p_key, 'ph-' || p_key);
  PERFORM pg_temp.begin_(p_key, 'go-' || p_key);
END $$;
SELECT pg_temp.ready(k) FROM unnest(ARRAY['r_voucher','r_cancel','r_agency','r_pause']) k;
UPDATE order_documents SET status = 'rejected' WHERE order_id = pg_temp.uid('r_voucher');
SELECT pg_temp.expect('voucher rejected meanwhile', pg_temp.mark('r_voucher', 'go-r_voucher'), 'voucher_required');
INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES (pg_temp.uid('acc'), pg_temp.uid('r_cancel'), 'x', pg_temp.uid('sup'), 's');
SELECT pg_temp.expect('cancelled meanwhile', pg_temp.mark('r_cancel', 'go-r_cancel'), 'order_cancelled');
INSERT INTO order_tracking_modes (account_id, order_id, tracking_mode, manual_agency_name, configured_by) VALUES (pg_temp.uid('acc'), pg_temp.uid('r_agency'), 'manual', 'Olva', pg_temp.uid('sup'));
SELECT pg_temp.expect('agency changed meanwhile', pg_temp.mark('r_agency', 'go-r_agency'), 'not_shalom');

-- 10. Pause and resume.
UPDATE order_logistics_settings SET packaging_notice_enabled = FALSE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('paused meanwhile', pg_temp.mark('r_pause', 'go-r_pause'), 'feature_paused');
SELECT pg_temp.mkorder('during_pause', 'acc', (SELECT v FROM t) + interval '2 seconds');
SELECT pg_temp.expect('paused: refused', pg_temp.refusal('during_pause'), 'feature_paused');
UPDATE order_logistics_settings SET packaging_notice_enabled = TRUE WHERE account_id = pg_temp.uid('acc');
SELECT pg_temp.expect('resume keeps T', (SELECT (packaging_notice_from = (SELECT v FROM t))::text FROM order_logistics_settings WHERE account_id = pg_temp.uid('acc')), 'true');
SELECT pg_temp.expect('created during the pause: eligible', pg_temp.refusal('during_pause'), 'ok');
SELECT pg_temp.expect('older order still out', pg_temp.refusal('before'), 'before_cutoff');

-- 11. The logistics flow is byte for byte what it was (the only document change is the test's own rejection).
SELECT pg_temp.expect('no logistics row, event or old dispatch changed by the feature', (
  SELECT count(*)::text FROM (
    SELECT t, doc FROM snap WHERE t <> 'd'
    EXCEPT
    (SELECT 'l', to_jsonb(x)::text FROM order_logistics x UNION ALL SELECT 'e', to_jsonb(x)::text FROM order_logistics_events x UNION ALL SELECT 't', to_jsonb(x)::text FROM order_template_dispatches x)
  ) z), '0');
SELECT pg_temp.expect('no new logistics row', (SELECT count(*)::text FROM order_logistics), (SELECT count(*)::text FROM snap WHERE t = 'l'));
SELECT pg_temp.expect('no new logistics event', (SELECT count(*)::text FROM order_logistics_events), (SELECT count(*)::text FROM snap WHERE t = 'e'));

-- 12. Meta reports `failed` BEFORE the sent message is saved.
SELECT pg_temp.ready('meta_early');
SELECT pg_temp.expect('mark early', pg_temp.mark('meta_early', 'go-meta_early'), 'ok');
CREATE FUNCTION pg_temp.meta_failed(p_wamid text, p_acc text DEFAULT 'acc') RETURNS text LANGUAGE plpgsql AS $$
DECLARE matched int;
BEGIN
  SELECT count(*) INTO matched FROM public.apply_whatsapp_message_status(pg_temp.uid(p_acc), p_wamid, 'failed', now());
  RETURN matched || ' ' || (public.record_packaging_delivery_failure(pg_temp.uid(p_acc), p_wamid)->>'stored');
END $$;
SELECT pg_temp.expect('the webhook finds no message, the fact is kept', pg_temp.meta_failed('wamid-go-meta_early'), '0 true');
SELECT pg_temp.expect('the same event again', pg_temp.meta_failed('wamid-go-meta_early'), '0 true');
INSERT INTO messages (id, conversation_id, sender_type, content_type, message_id, status) VALUES ('00000000-0000-4000-8000-0000000000e1', pg_temp.uid('meta_early_conv'), 'agent', 'template', 'wamid-go-meta_early', 'sent');
SELECT pg_temp.expect('accept after the failure', pg_temp.finish('meta_early', 'go-meta_early', 'accepted', '00000000-0000-4000-8000-0000000000e1'), 'ok');
SELECT pg_temp.expect('not left pending', pg_temp.status('meta_early', 'go-meta_early'), 'undelivered');
SELECT pg_temp.expect('the chat message says failed too', (SELECT status FROM messages WHERE id = '00000000-0000-4000-8000-0000000000e1'), 'failed');
SELECT pg_temp.expect('retry allowed', pg_temp.begin_('meta_early', 'again'), 'ok');
SELECT pg_temp.expect('only once', pg_temp.begin_('meta_early', 'twice'), 'in_progress');
SELECT pg_temp.expect('mark retry', pg_temp.mark('meta_early', 'again'), 'ok');
SELECT pg_temp.expect('accept retry', pg_temp.finish('meta_early', 'again', 'accepted'), 'ok');
SELECT pg_temp.expect('the old failure does not touch the new attempt', pg_temp.begin_('meta_early', 'third'), 'already_sent');
-- the failure recorded after the attempt was already closed as accepted
SELECT pg_temp.expect('late record', (public.record_packaging_delivery_failure(pg_temp.uid('acc'), 'wamid-again')->>'stored'), 'true');
SELECT pg_temp.expect('next action reconciles it', pg_temp.begin_('meta_early', 'fourth'), 'ok');
SELECT pg_temp.expect('never activated: nothing stored', (public.record_packaging_delivery_failure(pg_temp.uid('acc_f'), 'wamid-x')->>'stored'), 'false');

-- 13. WhatsApp only takes the image within 24 h of the customer's last message.
SELECT pg_temp.ready('w_mark');
SELECT pg_temp.mkorder('w_begin', 'acc', (SELECT v FROM t) + interval '1 second');
SELECT pg_temp.expect('upload does not need the window', pg_temp.photo('w_begin', 'ph-w'), 'ok');
UPDATE messages SET created_at = now() - interval '24 hours' WHERE sender_type = 'customer' AND conversation_id IN (pg_temp.uid('w_begin_conv'), pg_temp.uid('w_mark_conv'));
SELECT pg_temp.expect('closed: nothing is claimed', pg_temp.begin_('w_begin', 'w1'), 'window_closed');
SELECT pg_temp.expect('closed: no attempt', (SELECT count(*)::text FROM order_packaging_notices WHERE order_id = pg_temp.uid('w_begin')), '0');
SELECT pg_temp.expect('closed between claim and send', pg_temp.mark('w_mark', 'go-w_mark'), 'window_closed');
SELECT pg_temp.expect('recorded as failed, not sent', pg_temp.status('w_mark', 'go-w_mark'), 'failed');
INSERT INTO messages (conversation_id, sender_type, content_type, content_text) VALUES (pg_temp.uid('w_begin_conv'), 'customer', 'text', 'ya volví');
SELECT pg_temp.expect('the customer writes again: allowed', pg_temp.begin_('w_begin', 'w2'), 'ok');
SELECT pg_temp.expect('mark w2', pg_temp.mark('w_begin', 'w2'), 'ok');
SELECT pg_temp.expect('accept w2', pg_temp.finish('w_begin', 'w2', 'accepted'), 'ok');
SELECT pg_temp.expect('Meta refuses for the window afterwards', (public.record_packaging_delivery_failure(pg_temp.uid('acc'), 'wamid-w2', 131047)->>'stored'), 'true');
SELECT pg_temp.expect('and it can be retried', pg_temp.begin_('w_begin', 'w3'), 'ok');
SELECT pg_temp.expect('the reason is kept', (SELECT error_code FROM order_packaging_notices WHERE id = pg_temp.notice('w_begin', 'w2')), 'window_closed');

-- 14. The browser has no access.
SELECT pg_temp.expect('no table access ' || r, (has_table_privilege(r, 'public.order_packaging_notices', 'SELECT') OR has_table_privilege(r, 'public.order_packaging_photos', 'SELECT') OR has_table_privilege(r, 'public.order_packaging_delivery_failures', 'SELECT'))::text, 'false')
  FROM unnest(ARRAY['anon','authenticated']) r;
SELECT pg_temp.expect('service_role cannot write the ledger directly', has_table_privilege('service_role', 'public.order_packaging_notices', 'INSERT,UPDATE,DELETE')::text, 'false');
SELECT pg_temp.expect('no execute ' || p.proname, (has_function_privilege('authenticated', p.oid, 'EXECUTE') OR has_function_privilege('anon', p.oid, 'EXECUTE'))::text, 'false')
  FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname ~ 'packaging_(notice|photo|delivery)';

\echo SHALOM_PACKAGING_NOTICE_SQL: ALL PASS
ROLLBACK;
