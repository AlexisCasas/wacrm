-- F3-03 recorded refunds, on the real migration. Synthetic data, disposable database, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE rf_ids (k TEXT PRIMARY KEY, v UUID NOT NULL);
CREATE FUNCTION pg_temp.id(name TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT v FROM rf_ids WHERE k = name $$;
CREATE FUNCTION pg_temp.expect(ok BOOLEAN, label TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'RF check failed: %', label; END IF;
END $$;
-- Records a refund with defaults; returns the RPC result, or {"denied": sqlstate}.
CREATE FUNCTION pg_temp.rec(who TEXT, ord TEXT, rkey TEXT, amount NUMERIC, op TEXT, hash TEXT, acc TEXT DEFAULT 'acc', day DATE DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE r UUID := gen_random_uuid();
BEGIN
  RETURN public.record_order_cancellation_refund(
    pg_temp.id(acc), pg_temp.id(who), pg_temp.id(ord), rkey, r, amount, 'Yape', op,
    COALESCE(day, (now() AT TIME ZONE 'America/Lima')::date), 'devolucion sintetica',
    'account-' || pg_temp.id(acc) || '/orders/' || pg_temp.id(ord) || '/refund-proofs/' || r || '/p.png',
    repeat(hash, 64), 'image/png', 10);
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN
  RETURN jsonb_build_object('denied', SQLSTATE);
END $$;

DO $$
DECLARE k TEXT; u UUID;
BEGIN
  FOREACH k IN ARRAY ARRAY['sup', 'logi', 'commercial', 'foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'rf-' || k || '@example.invalid');
    INSERT INTO rf_ids VALUES (k, u);
  END LOOP;
  INSERT INTO rf_ids SELECT 'acc', account_id FROM public.profiles WHERE user_id = pg_temp.id('sup');
  INSERT INTO rf_ids SELECT 'other', account_id FROM public.profiles WHERE user_id = pg_temp.id('foreign');
  UPDATE public.profiles SET account_id = pg_temp.id('acc'), account_role = 'agent' WHERE user_id IN (pg_temp.id('logi'), pg_temp.id('commercial'));
  UPDATE public.profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.id('logi');
  UPDATE public.profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.id('commercial');
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.id('sup'), pg_temp.id('foreign'));
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM rf_ids WHERE rf_ids.k IN ('acc', 'other')
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.order_payment_settings (account_id, order_payments_enabled)
    SELECT v, TRUE FROM rf_ids WHERE rf_ids.k IN ('acc', 'other')
    ON CONFLICT (account_id) DO UPDATE SET order_payments_enabled = TRUE;
END $$;

-- Orders: 'paid' was cancelled with S/100 confirmed, 'free' without money, 'live' is not cancelled.
DO $$
DECLARE v_kind TEXT; v_order UUID; v_contact UUID; v_conv UUID; n INTEGER := 0;
BEGIN
  FOREACH v_kind IN ARRAY ARRAY['paid', 'free', 'live'] LOOP
    n := n + 1;
    v_order := gen_random_uuid(); v_contact := gen_random_uuid(); v_conv := gen_random_uuid();
    INSERT INTO public.contacts (id, user_id, account_id, phone, name)
      VALUES (v_contact, pg_temp.id('sup'), pg_temp.id('acc'), '5199988000' || n, 'RF synthetic');
    INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.id('sup'), pg_temp.id('acc'), v_contact);
    INSERT INTO public.order_confirmations
      (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      VALUES (v_order, pg_temp.id('acc'), v_conv, 'Cliente ' || v_kind, '900000000', 'Producto sintetico', 1, 100, 'Lima', 'V', 'V', 'RF-' || v_kind, 'held');
    INSERT INTO rf_ids VALUES (v_kind, v_order);
  END LOOP;
  INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.id('acc'), pg_temp.id('paid'), 'sintetica', pg_temp.id('sup'), 'Sup', 100, TRUE),
           (pg_temp.id('acc'), pg_temp.id('free'), 'sintetica', pg_temp.id('sup'), 'Sup', 0, FALSE);
END $$;

-- Off by default. 20270103000000 (D03): the three areas record, only after a 'yes' decision; only the Supervisor voids.
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-off', 10, 'op-0', '0') ->> 'denied' = '42501', 'off by default');
INSERT INTO public.order_cancellation_refund_settings (account_id, recording_enabled) VALUES (pg_temp.id('acc'), TRUE), (pg_temp.id('other'), TRUE);
SELECT pg_temp.expect(pg_temp.rec('logi', 'paid', 'rf-key-log', 10, 'op-0', '0') ->> 'reason' = 'decision_required', 'no refund before a decision');
SELECT pg_temp.expect(pg_temp.rec('commercial', 'paid', 'rf-key-com', 10, 'op-0', '0') ->> 'denied' = '42501', 'commercial cannot record');
SELECT pg_temp.expect(pg_temp.rec('foreign', 'paid', 'rf-key-for', 10, 'op-0', '0') ->> 'denied' = '42501', 'foreign actor');
SELECT pg_temp.expect(pg_temp.rec('foreign', 'paid', 'rf-key-fo2', 10, 'op-0', '0', 'other') ->> 'reason' = 'no_advance_case', 'foreign account sees nothing');
SELECT pg_temp.expect(pg_temp.rec('sup', 'live', 'rf-key-live', 10, 'op-0', '0') ->> 'reason' = 'no_advance_case', 'no case');
SELECT pg_temp.expect(pg_temp.rec('sup', 'free', 'rf-key-free', 10, 'op-0', '0') ->> 'reason' = 'refund_not_required', 'nothing was paid');
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-fut', 10, 'op-0', '0', 'acc', (now() AT TIME ZONE 'America/Lima')::date + 1) ->> 'denied' = '22023', 'future date');
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-neg', -1, 'op-0', '0') ->> 'denied' = '22023', 'negative amount');

-- The decision: the whole confirmed amount is to be returned.
INSERT INTO public.order_advance_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE);
SELECT pg_temp.expect((public.record_order_advance_decision(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('paid'), 'rf-dec-0001', 0,
  'yes', 100, 'devolver adelanto', NULL) ->> 'ok') = 'true', 'decision yes');

-- Partial refunds, replay, duplicates and the cap.
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-0001', 60, 'op-1', 'a') ->> 'remaining' = '40.00', 'first partial');
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-0001', 60, 'op-1', 'a') ->> 'replayed' = 'true', 'replay');
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-0001', 61, 'op-1', 'a') ->> 'denied' = '22023', 'key reused with other data');
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-0002', 10, 'OP-1', 'b') ->> 'reason' = 'duplicate_refund', 'same operation');
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-0003', 10, 'op-2', 'a') ->> 'reason' = 'duplicate_refund', 'same proof');
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-0004', 40.01, 'op-3', 'c') ->> 'reason' = 'exceeds_paid', 'cap');
SELECT pg_temp.expect((SELECT count(*) = 1 FROM public.order_cancellation_refunds), 'one record');

-- Immutable; a wrong record is voided and the amount becomes recordable again.
DO $$
BEGIN
  BEGIN UPDATE public.order_cancellation_refunds SET amount = 1; RAISE EXCEPTION 'RF check failed: update accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN DELETE FROM public.order_cancellation_refunds; RAISE EXCEPTION 'RF check failed: delete accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
SELECT pg_temp.expect((public.void_order_cancellation_refund(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('paid'), id, 'error de digitacion') ->> 'changed') = 'true', 'void')
  FROM public.order_cancellation_refunds;
SELECT pg_temp.expect((public.void_order_cancellation_refund(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('paid'), id, 'otra vez') ->> 'changed') = 'false', 'void twice')
  FROM public.order_cancellation_refunds;
SELECT pg_temp.expect(pg_temp.rec('sup', 'paid', 'rf-key-0005', 100, 'op-1', 'a') ->> 'remaining' = '0.00', 'record again after void');

-- No side effects on money, cancellation or order.
SELECT pg_temp.expect((SELECT count(*) = 0 FROM public.order_payments WHERE account_id = pg_temp.id('acc')), 'payments untouched');
SELECT pg_temp.expect((SELECT paid_confirmed = 100 AND refund_required FROM public.order_cancellations WHERE order_id = pg_temp.id('paid')), 'cancellation untouched');

-- RLS and grants: Logistics reads, Commercial and foreign accounts do not, the browser never writes.
SELECT pg_temp.expect(NOT has_table_privilege('authenticated', 'public.order_cancellation_refunds', 'INSERT'), 'no browser insert');
SELECT pg_temp.expect(NOT has_table_privilege('service_role', 'public.order_cancellation_refunds', 'INSERT'), 'only the RPC inserts');
SELECT pg_temp.expect(NOT has_function_privilege('authenticated', 'public.record_order_cancellation_refund(uuid,uuid,uuid,text,uuid,numeric,text,text,date,text,text,text,text,integer)', 'EXECUTE'), 'no browser rpc');
GRANT SELECT ON rf_ids TO authenticated;
CREATE FUNCTION pg_temp.visible(who TEXT) RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE n INTEGER;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(who), 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.id(who)::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.order_cancellation_refunds;
  RESET ROLE;
  RETURN n;
END $$;
SELECT pg_temp.expect(pg_temp.visible('logi') = 2, 'logistics reads');
SELECT pg_temp.expect(pg_temp.visible('commercial') = 0, 'commercial reads nothing');
SELECT pg_temp.expect(pg_temp.visible('foreign') = 0, 'foreign reads nothing');

\echo F3_REFUNDS_PASS
ROLLBACK;
