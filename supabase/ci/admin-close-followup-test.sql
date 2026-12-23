-- Behaviour test for 20270222000000_admin_close_followup (CLOSE-FOLLOWUP-01). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/admin-close-followup-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only. Nothing is sent: the SQL only decides what the application may send.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);
CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

DO $$
DECLARE u uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'close-followup@example.invalid');
  INSERT INTO ids VALUES ('sup', u);
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = u;
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = u;
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (pg_temp.uid('acc'), TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
END $$;

-- An order of a new contact (or of an existing one), with a customer message p_age old.
CREATE FUNCTION pg_temp.mk_order(p_key text, p_age interval DEFAULT '1 hour', p_same_contact text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid; v_conv uuid;
BEGIN
  IF p_same_contact IS NULL THEN
    v_contact := gen_random_uuid(); v_conv := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid('sup'), pg_temp.uid('acc'), '5190' || floor(random() * 1e8)::bigint, 'CF ' || p_key);
    INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid('sup'), pg_temp.uid('acc'), v_contact);
    INSERT INTO messages (conversation_id, sender_type, content_type, content_text, created_at) VALUES (v_conv, 'customer', 'text', 'synthetic', now() - p_age);
  ELSE
    v_contact := pg_temp.uid('contact_' || p_same_contact); v_conv := pg_temp.uid('conv_' || p_same_contact);
  END IF;
  INSERT INTO order_confirmations (id, account_id, conversation_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (v_order, pg_temp.uid('acc'), v_conv, v_contact, 'CF ' || p_key, '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'CF-' || p_key, 'held');
  INSERT INTO ids VALUES (p_key, v_order), ('contact_' || p_key, v_contact), ('conv_' || p_key, v_conv);
END $$;
CREATE FUNCTION pg_temp.confirm_pause(p_key text) RETURNS void LANGUAGE sql AS $$
  SELECT public.stop_contact_automations_for_order(pg_temp.uid('acc'), pg_temp.uid('contact_' || p_key), pg_temp.uid('sup')) $$;
CREATE FUNCTION pg_temp.close(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT public.close_order_administratively(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid(p_key)) ->> 'changed' $$;
CREATE FUNCTION pg_temp.paused(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT keyword_automations_paused::text FROM contact_automation_settings WHERE contact_id = pg_temp.uid('contact_' || p_key) $$;
CREATE FUNCTION pg_temp.row_of(p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce((SELECT status || '/' || coalesce(reason, '-') FROM order_admin_close_followups WHERE order_id = pg_temp.uid(p_key)), 'none') $$;
CREATE FUNCTION pg_temp.claim(p_key text, p_manual boolean DEFAULT false) RETURNS text LANGUAGE sql AS $$
  SELECT jsonb_array_length(public.claim_admin_close_followups(pg_temp.uid(p_key), p_manual, 5))::text $$;
CREATE FUNCTION pg_temp.mk_flow(p_key text, p_name text, p_status text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO flows (id, account_id, user_id, name, status, trigger_type, entry_node_id) VALUES (v, pg_temp.uid('acc'), pg_temp.uid('sup'), p_name, p_status, 'keyword', 'start');
  INSERT INTO ids VALUES (p_key, v);
END $$;
CREATE FUNCTION pg_temp.mk_run(p_key text, p_flow text, p_contact text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO flow_runs (id, flow_id, account_id, user_id, contact_id, conversation_id, status)
    VALUES (v, pg_temp.uid(p_flow), pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('contact_' || p_contact), pg_temp.uid('conv_' || p_contact), 'active');
  INSERT INTO ids VALUES (p_key, v);
END $$;

-- 0. switched off (default) and historical closures: nothing is queued, nothing is resumed
SELECT pg_temp.mk_order('o_hist');
SELECT pg_temp.confirm_pause('o_hist');
SELECT pg_temp.expect('off by default: closes', pg_temp.close('o_hist'), 'true');
SELECT pg_temp.expect('off by default: no follow-up', pg_temp.row_of('o_hist'), 'none');
SELECT pg_temp.expect('off by default: still paused', pg_temp.paused('o_hist'), 'true');
INSERT INTO order_admin_close_followup_settings (account_id, enabled) VALUES (pg_temp.uid('acc'), TRUE);
SELECT pg_temp.expect('activation does not backfill', pg_temp.row_of('o_hist'), 'none');
SELECT pg_temp.expect('re-closing an already closed order changes nothing', pg_temp.close('o_hist'), 'false');
SELECT pg_temp.expect('historical order still has no follow-up', pg_temp.row_of('o_hist'), 'none');
SELECT pg_temp.expect('historical order cannot be sent manually', pg_temp.claim('o_hist', TRUE), '0');

SELECT pg_temp.mk_flow('offers', 'Ofertas Herramientas', 'active');
SELECT pg_temp.mk_flow('other', 'Ofertas Herramientas / envio directo', 'active');

-- 1. the transition: resume + one queued follow-up; what the confirmation ended stays ended
SELECT pg_temp.mk_order('o_ok');
SELECT pg_temp.mk_run('old_run', 'other', 'o_ok');
SELECT pg_temp.confirm_pause('o_ok');
SELECT pg_temp.expect('paused by the confirmation', pg_temp.paused('o_ok'), 'true');
SELECT pg_temp.expect('closes', pg_temp.close('o_ok'), 'true');
SELECT pg_temp.expect('automations resumed', pg_temp.paused('o_ok'), 'false');
SELECT pg_temp.expect('one follow-up queued', pg_temp.row_of('o_ok'), 'pending/-');
SELECT pg_temp.expect('the ended run is not revived', (SELECT status || '/' || end_reason FROM flow_runs WHERE id = pg_temp.uid('old_run')), 'paused_by_agent/order_confirmed');
SELECT pg_temp.expect('the ended run can never send again', public.flow_run_stopped_by_order(pg_temp.uid('acc'), pg_temp.uid('contact_o_ok'), pg_temp.uid('old_run'))::text, 'true');
SELECT pg_temp.expect('second close is a no-op', pg_temp.close('o_ok'), 'false');
SELECT pg_temp.expect('first claim takes it', pg_temp.claim('o_ok'), '1');
SELECT pg_temp.expect('second claim gets nothing', pg_temp.claim('o_ok'), '0');
SELECT pg_temp.expect('a manual retry cannot take a row being sent', pg_temp.claim('o_ok', TRUE), '0');
SELECT pg_temp.expect('claimed with the exact flow', (SELECT flow_id::text FROM order_admin_close_followups WHERE order_id = pg_temp.uid('o_ok')), pg_temp.uid('offers')::text);
UPDATE order_admin_close_followups SET status = 'sent' WHERE order_id = pg_temp.uid('o_ok');
SELECT pg_temp.expect('sent is never taken again', pg_temp.claim('o_ok', TRUE), '0');

-- 2. a process that died while sending is never resent
SELECT pg_temp.mk_order('o_dead');
SELECT pg_temp.close('o_dead');
SELECT pg_temp.claim('o_dead');
UPDATE order_admin_close_followups SET claimed_at = now() - interval '11 minutes' WHERE order_id = pg_temp.uid('o_dead');
SELECT pg_temp.expect('stale claim: nothing taken', pg_temp.claim('o_dead', TRUE), '0');
SELECT pg_temp.expect('stale claim: uncertain', pg_temp.row_of('o_dead'), 'uncertain/send_interrupted');

-- 3. a manual pause is respected, and can be retried after the seller resumes
SELECT pg_temp.mk_order('o_manual');
SELECT pg_temp.confirm_pause('o_manual');
UPDATE contact_automation_settings SET updated_at = clock_timestamp() + interval '1 second' WHERE contact_id = pg_temp.uid('contact_o_manual');
SELECT pg_temp.close('o_manual');
SELECT pg_temp.expect('manual pause kept', pg_temp.paused('o_manual'), 'true');
SELECT pg_temp.expect('manual pause: not sent', pg_temp.claim('o_manual'), '0');
SELECT pg_temp.expect('manual pause: visible reason', pg_temp.row_of('o_manual'), 'failed/contact_paused_manually');
UPDATE contact_automation_settings SET keyword_automations_paused = FALSE, updated_at = clock_timestamp() WHERE contact_id = pg_temp.uid('contact_o_manual');
SELECT pg_temp.expect('after Reanudar the retry is taken', pg_temp.claim('o_manual', TRUE), '1');

-- 4. another open order of the contact keeps the pause; closing that one releases it
SELECT pg_temp.mk_order('o_first');
SELECT pg_temp.mk_order('o_second', '1 hour', 'o_first');
SELECT pg_temp.confirm_pause('o_first');
SELECT pg_temp.close('o_first');
SELECT pg_temp.expect('other open order: still paused', pg_temp.paused('o_first'), 'true');
SELECT pg_temp.expect('other open order: not sent', pg_temp.claim('o_first'), '0');
SELECT pg_temp.expect('other open order: reason', pg_temp.row_of('o_first'), 'failed/other_open_order');
SELECT pg_temp.close('o_second');
SELECT pg_temp.expect('last order closed: resumed', pg_temp.paused('o_first'), 'false');
SELECT pg_temp.expect('the second order has its own follow-up', pg_temp.row_of('o_second'), 'pending/-');

-- 5. WhatsApp window closed: not sent; retried once the customer writes
SELECT pg_temp.mk_order('o_window', '25 hours');
SELECT pg_temp.close('o_window');
SELECT pg_temp.expect('window closed: not sent', pg_temp.claim('o_window'), '0');
SELECT pg_temp.expect('window closed: reason', pg_temp.row_of('o_window'), 'failed/whatsapp_window_closed');
INSERT INTO messages (conversation_id, sender_type, content_type, content_text) VALUES (pg_temp.uid('conv_o_window'), 'customer', 'text', 'synthetic again');
SELECT pg_temp.expect('an automatic claim never retries a failed row', pg_temp.claim('o_window'), '0');
SELECT pg_temp.expect('window reopened: still failed', pg_temp.row_of('o_window'), 'failed/whatsapp_window_closed');
SELECT pg_temp.expect('manual retry after the reply', pg_temp.claim('o_window', TRUE), '1');

-- 6. flow missing / inactive: recoverable
UPDATE flows SET status = 'draft' WHERE id = pg_temp.uid('offers');
SELECT pg_temp.mk_order('o_flow');
SELECT pg_temp.close('o_flow');
SELECT pg_temp.expect('inactive flow: not sent', pg_temp.claim('o_flow'), '0');
SELECT pg_temp.expect('inactive flow: reason', pg_temp.row_of('o_flow'), 'failed/flow_not_active');
UPDATE flows SET name = 'Renombrado' WHERE id = pg_temp.uid('offers');
SELECT pg_temp.claim('o_flow', TRUE);
SELECT pg_temp.expect('a similar name is not the flow', pg_temp.row_of('o_flow'), 'failed/flow_not_found');
UPDATE flows SET name = 'Ofertas Herramientas', status = 'active' WHERE id = pg_temp.uid('offers');
SELECT pg_temp.expect('flow restored: retry taken', pg_temp.claim('o_flow', TRUE), '1');

-- 7. another flow is talking to the contact: wait, do not cut it
SELECT pg_temp.mk_order('o_busy');
SELECT pg_temp.close('o_busy');
SELECT pg_temp.mk_run('busy_run', 'other', 'o_busy');
SELECT pg_temp.expect('busy: not sent', pg_temp.claim('o_busy'), '0');
SELECT pg_temp.expect('busy: stays pending', pg_temp.row_of('o_busy'), 'pending/active_flow_exists');
SELECT pg_temp.expect('busy: the running flow is untouched', (SELECT status FROM flow_runs WHERE id = pg_temp.uid('busy_run')), 'active');

-- 8. pausing the feature holds queued rows; other ways of ending an order queue nothing
UPDATE order_admin_close_followup_settings SET enabled = FALSE;
SELECT pg_temp.expect('switched off: queued row not sent', pg_temp.claim('o_second', TRUE), '0');
UPDATE order_admin_close_followup_settings SET enabled = TRUE;
SELECT pg_temp.mk_order('o_cancel');
INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
  VALUES (pg_temp.uid('acc'), pg_temp.uid('o_cancel'), 'synthetic', pg_temp.uid('sup'), 'QA', 0, FALSE);
SELECT pg_temp.mk_order('o_deliv');
INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (pg_temp.uid('o_deliv'), pg_temp.uid('acc'), now(), 'synthetic');
SELECT pg_temp.expect('cancellation queues nothing', pg_temp.row_of('o_cancel'), 'none');
SELECT pg_temp.expect('delivery queues nothing', pg_temp.row_of('o_deliv'), 'none');

-- the cron path (no order given) picks up a due pending row, once
SELECT pg_temp.mk_order('o_cron');
SELECT pg_temp.close('o_cron');
SELECT public.claim_admin_close_followups(NULL, FALSE, 25);
SELECT pg_temp.expect('cron takes the due row', (SELECT status || '/' || attempts FROM order_admin_close_followups WHERE order_id = pg_temp.uid('o_cron')), 'sending/1');
SELECT public.claim_admin_close_followups(NULL, FALSE, 25);
SELECT pg_temp.expect('the next pass does not take it again', (SELECT attempts::text FROM order_admin_close_followups WHERE order_id = pg_temp.uid('o_cron')), '1');

-- 9. privileges
SELECT pg_temp.expect('claim only for service_role', (has_function_privilege('service_role', 'public.claim_admin_close_followups(uuid,boolean,integer)', 'EXECUTE') AND NOT has_function_privilege('authenticated', 'public.claim_admin_close_followups(uuid,boolean,integer)', 'EXECUTE') AND NOT has_function_privilege('anon', 'public.claim_admin_close_followups(uuid,boolean,integer)', 'EXECUTE'))::text, 'true');
SELECT pg_temp.expect('tables are server only', (has_table_privilege('authenticated', 'public.order_admin_close_followups', 'SELECT') OR has_table_privilege('authenticated', 'public.order_admin_close_followup_settings', 'UPDATE'))::text, 'false');

DO $$ BEGIN RAISE NOTICE 'CLOSE_FOLLOWUP_SQL: ALL PASS (% checks)', (SELECT n FROM counted); END $$;
ROLLBACK;
