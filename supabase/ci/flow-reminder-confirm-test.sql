-- FLOW-REMINDER-02 on the real schema: what survives "Confirmar pedido", what stops it, and which order it belongs to. One transaction, rolled back.
BEGIN;
CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FLOW_REMINDER_02 FAIL [%]: got % want %', label, got, want; END IF;
END $$;
CREATE FUNCTION pg_temp.order_(a uuid, c uuid, price numeric) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE o uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.order_confirmations (id, account_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, a, c, 'T', '900000000', 'Sintetico', 1, price, 'Lima', 'V', 'V', 'rk-' || o, 'held');
  RETURN o;
END $$;
CREATE FUNCTION pg_temp.state(c uuid) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(lane || ':' || status || ':' || coalesce(end_reason, ''), ' ' ORDER BY lane, started_at), '') FROM public.flow_runs WHERE contact_id = c
$$;

DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; pay uuid := gen_random_uuid(); prod uuid := gen_random_uuid();
        c1 uuid := gen_random_uuid(); c2 uuid := gen_random_uuid(); c3 uuid := gen_random_uuid(); c4 uuid := gen_random_uuid();
        o uuid; o2 uuid; r uuid; r2 uuid;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'rem2@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES (pay, u, acc, 'P', 'draft', 'manual'), (prod, u, acc, 'Q', 'draft', 'manual');
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c1, u, acc, '+10000000011', 'A'), (c2, u, acc, '+10000000012', 'B'), (c3, u, acc, '+10000000013', 'C'), (c4, u, acc, '+10000000014', 'D');
  INSERT INTO account_flow_followup_settings (account_id, mode) VALUES (acc, 'on');
  INSERT INTO order_payment_settings (account_id, order_payments_enabled) VALUES (acc, true);
  DROP INDEX idx_one_active_run_per_contact; -- only inside this rolled-back transaction

  -- 1. the option is off (the default): the confirmation stops everything, exactly as before
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (pay, u, acc, c1, 'active', 'reminder'), (prod, u, acc, c1, 'active', 'follow_up');
  o := pg_temp.order_(acc, c1, 100);
  PERFORM stop_contact_automations_for_order(acc, c1, u);
  PERFORM pg_temp.expect('off by default: nothing survives', pg_temp.state(c1), 'follow_up:paused_by_agent:order_confirmed reminder:paused_by_agent:order_confirmed');

  -- 2. the option on: the reminder started BEFORE the order survives, bound to it; the product follow-up stops
  UPDATE account_flow_followup_settings SET reminder_after_confirm = true WHERE account_id = acc;
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (pay, u, acc, c2, 'active', 'reminder'), (prod, u, acc, c2, 'active', 'follow_up'), (prod, u, acc, c2, 'active', 'main');
  o := pg_temp.order_(acc, c2, 100);
  SELECT id INTO r FROM flow_runs WHERE contact_id = c2 AND lane = 'reminder';
  PERFORM stop_contact_automations_for_order(acc, c2, u);
  PERFORM pg_temp.expect('only the reminder survives', pg_temp.state(c2), 'follow_up:paused_by_agent:order_confirmed main:paused_by_agent:order_confirmed reminder:active:');
  PERFORM pg_temp.expect('bound to the confirmed order', (SELECT order_id FROM flow_runs WHERE id = r)::text, o::text);
  PERFORM pg_temp.expect('the fence lets it send', flow_run_stopped_by_order(acc, c2, r)::text, 'false');
  PERFORM pg_temp.expect('and still stops a run that is not a bound reminder', flow_run_stopped_by_order(acc, c2, (SELECT id FROM flow_runs WHERE contact_id = c2 AND lane = 'main'))::text, 'true');

  -- 3. a recorded voucher is not money; a partial payment leaves a balance
  UPDATE order_financials SET paid_confirmed = 40, financial_status = 'partially_paid' WHERE order_id = o;
  PERFORM pg_temp.expect('partial payment: continues', (pg_temp.state(c2) LIKE '%reminder:active:%' AND flow_run_stopped_by_order(acc, c2, r) = false)::text, 'true');

  -- 4. the payment completes: stopped by the same transaction, before any later send
  UPDATE order_financials SET paid_confirmed = 100, financial_status = 'paid', paid_at = now() WHERE order_id = o;
  PERFORM pg_temp.expect('paid: stopped', (SELECT status || ':' || end_reason FROM flow_runs WHERE id = r), 'paused_by_agent:reminder_paid');
  PERFORM pg_temp.expect('paid: the fence refuses', flow_run_stopped_by_order(acc, c2, r)::text, 'true');
  -- a later void does not reopen anything
  UPDATE order_financials SET paid_confirmed = 0, financial_status = 'unpaid', paid_at = NULL WHERE order_id = o;
  PERFORM pg_temp.expect('a void does not reactivate', (SELECT status FROM flow_runs WHERE id = r), 'paused_by_agent');

  -- 5. cancellation stops it
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (pay, u, acc, c3, 'active', 'reminder');
  o := pg_temp.order_(acc, c3, 100);
  PERFORM stop_contact_automations_for_order(acc, c3, u);
  PERFORM pg_temp.expect('c3 survives', pg_temp.state(c3), 'reminder:active:');
  INSERT INTO order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required) VALUES (acc, o, 't', u, 'S', 0, false);
  PERFORM pg_temp.expect('cancelled: stopped', pg_temp.state(c3), 'reminder:paused_by_agent:reminder_order_cancelled');

  -- 6. two open orders and an unbound reminder: no reliable association, so the confirmation stops it as today
  o := pg_temp.order_(acc, c4, 100);
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (pay, u, acc, c4, 'active', 'reminder');
  PERFORM pg_temp.expect('started with one open order: bound by the trigger', (SELECT order_id FROM flow_runs WHERE contact_id = c4 AND lane = 'reminder')::text, o::text);
  o2 := pg_temp.order_(acc, c4, 50);
  PERFORM stop_contact_automations_for_order(acc, c4, u);
  PERFORM pg_temp.expect('a second order does not take over the reminder of the first', (SELECT order_id FROM flow_runs WHERE contact_id = c4 AND lane = 'reminder')::text, o::text);
  UPDATE order_financials SET paid_confirmed = 50, financial_status = 'paid', paid_at = now() WHERE order_id = o2;
  PERFORM pg_temp.expect('paying the OTHER order does not stop it', pg_temp.state(c4), 'reminder:active:');
  UPDATE order_financials SET paid_confirmed = 100, financial_status = 'paid', paid_at = now() WHERE order_id = o;
  PERFORM pg_temp.expect('paying its own order does', pg_temp.state(c4), 'reminder:paused_by_agent:reminder_paid');
  -- two open orders, then a reminder: nothing is guessed
  o := pg_temp.order_(acc, c4, 70); o2 := pg_temp.order_(acc, c4, 80);
  INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES (pay, u, acc, c4, 'active', 'reminder');
  PERFORM pg_temp.expect('several candidates: unbound', (SELECT order_id IS NULL FROM flow_runs WHERE contact_id = c4 AND status = 'active' AND lane = 'reminder')::text, 'true');
  PERFORM stop_contact_automations_for_order(acc, c4, u);
  PERFORM pg_temp.expect('and stopped by the confirmation', (SELECT count(*) FROM flow_runs WHERE contact_id = c4 AND status = 'active')::text, '0');

  -- 7. another account is untouched: option off, payments off
  UPDATE account_flow_followup_settings SET reminder_after_confirm = false WHERE account_id = acc;
  PERFORM pg_temp.expect('flag off: disabled', flow_reminder_enabled(acc)::text, 'false');
  UPDATE account_flow_followup_settings SET reminder_after_confirm = true WHERE account_id = acc;
  UPDATE order_payment_settings SET order_payments_enabled = false WHERE account_id = acc;
  PERFORM pg_temp.expect('payments off: disabled', flow_reminder_enabled(acc)::text, 'false');

  PERFORM pg_temp.expect('privileges', has_function_privilege('authenticated', 'flow_reminder_may_continue(uuid,uuid)', 'execute')::text || has_function_privilege('service_role', 'flow_reminder_may_continue(uuid,uuid)', 'execute')::text, 'falsetrue');
  RAISE NOTICE 'FLOW_REMINDER_02_SQL: ALL PASS';
END $$;
ROLLBACK;
