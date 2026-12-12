-- Shared fixtures of the FIN-08 tests: helpers, one account, six closed orders (a delivered 40/100, b delivered 0/50, c delivered paid, d NOT delivered, e, h).
-- Included INSIDE the caller's transaction (\i); it has no BEGIN / COMMIT / ROLLBACK. Synthetic data only.
CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);
CREATE TEMP TABLE res (k text PRIMARY KEY, r jsonb);

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

-- the SQLSTATE of a statement that must fail
CREATE FUNCTION pg_temp.sqlstate_of(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'no_error';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'f8-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = pg_temp.uid('sup');
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (pg_temp.uid('acc'), TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  -- payments BEFORE the orders, so every order gets its financial row
  INSERT INTO order_payment_settings (account_id, order_payments_enabled) VALUES (pg_temp.uid('acc'), TRUE);
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (pg_temp.uid('acc'), TRUE);
END $$;

CREATE FUNCTION pg_temp.mk_shipment(p_order text, p_logistic text, p_state text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode, destination_entered_at,
                               pickup_state, pickup_abandoned_at, created_by, next_poll_at)
  VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), '12345678', 'AB12', p_logistic, p_state,
          CASE WHEN p_logistic = 'at_destination' THEN 1 ELSE 0 END, CASE WHEN p_logistic = 'at_destination' THEN '2026-07-02T15:00:00Z'::timestamptz END,
          'none', NULL, pg_temp.uid('sup'), CASE WHEN p_state = 'active' THEN now() + interval '1 hour' END)
$$;

-- an order, its validated voucher, the confirmed money already in the ledger, the shipment and the ORIGINAL administrative closure
CREATE FUNCTION pg_temp.mk_closed(p_key text, p_price numeric, p_paid numeric, p_delivered boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid(); v_msg uuid := gen_random_uuid(); v_doc uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid('sup'), pg_temp.uid('acc'), '5190' || floor(random() * 1e8)::bigint, 'F8 ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid('sup'), pg_temp.uid('acc'), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (v_order, pg_temp.uid('acc'), v_conv, 'F8 ' || p_key, '900000000', 'Prod', 1, p_price, 'Lima', 'Seller', 'Seller', 'F8-' || p_key, 'held');
  INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (v_msg, v_conv, 'customer', 'text', 'synthetic');
  INSERT INTO ids VALUES (p_key, v_order);
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by,
                               validated_by, validated_at, reviewed_data, version)
    VALUES (v_doc, pg_temp.uid('acc'), v_order, 'voucher', 'validated', 'direct', 'F8V-' || p_key,
            'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10, encode(sha256(convert_to(p_key, 'UTF8')), 'hex'),
            'upload', pg_temp.uid('sup'), pg_temp.uid('sup'), now(), '{}'::jsonb, 1);
  ALTER TABLE order_logistics DISABLE TRIGGER order_logistics_guard;
  INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at) VALUES (v_order, pg_temp.uid('acc'), 'voucher_validated', v_doc, now());
  ALTER TABLE order_logistics ENABLE TRIGGER order_logistics_guard;
  IF p_paid > 0 THEN
    INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by, registered_by_name, confirmed_by, confirmed_by_name, confirmed_at)
      VALUES (pg_temp.uid('acc'), v_order, 'F8P-' || p_key, p_paid, 'advance', now() - interval '3 days', 'confirmed', pg_temp.uid('sup'), 'QA', pg_temp.uid('sup'), 'QA', now() - interval '3 days');
    PERFORM public.order_payments_recalc(pg_temp.uid('acc'), v_order, now());
  END IF;
  IF p_delivered THEN PERFORM pg_temp.mk_shipment(p_key, 'delivered', 'delivered');
  ELSE PERFORM pg_temp.mk_shipment(p_key, 'at_destination', 'active');
  END IF;
  INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result) VALUES (v_order, pg_temp.uid('acc'), pg_temp.uid('sup'), 'QA', 'returned');
END $$;

SELECT pg_temp.mk_closed('a', 100, 40, TRUE);   -- delivered, partially paid   -> balance 60 'balance'
SELECT pg_temp.mk_closed('b', 50, 0, TRUE);     -- delivered, unpaid           -> balance 50 'full'
SELECT pg_temp.mk_closed('c', 30, 30, TRUE);    -- delivered, paid             -> no new payment
SELECT pg_temp.mk_closed('d', 80, 10, FALSE);   -- NOT delivered               -> held for a separate review
SELECT pg_temp.mk_closed('e', 70, 20, TRUE);    -- stale expectation
SELECT pg_temp.mk_closed('h', 90, 0, TRUE);     -- delivered with a payment under review
INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by, registered_by_name)
  VALUES (pg_temp.uid('acc'), pg_temp.uid('h'), 'F8P-h', 10, 'advance', now(), 'recorded', pg_temp.uid('sup'), 'QA');

-- facts exactly as the dry-run would compute them, before the role switch
CREATE FUNCTION pg_temp.facts(p_key text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_acc uuid := pg_temp.uid('acc'); v_order uuid := pg_temp.uid(p_key);
BEGIN
  SET LOCAL ROLE service_role;
  r := public.fin08_historical_facts(v_acc, v_order);
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.open_run(p_actor text, p_ref text, p_name text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_run uuid; v_acc uuid := pg_temp.uid('acc'); v_actor uuid := pg_temp.uid(p_actor);
BEGIN
  SET LOCAL ROLE service_role;
  v_run := public.fin08_open_reconciliation_run(v_acc, v_actor, repeat('a', 64), repeat('b', 64), now(), p_ref);
  RESET ROLE;
  INSERT INTO ids VALUES (p_name, v_run);
  RETURN v_run;
END $$;

CREATE FUNCTION pg_temp.rec(p_key text, p_run text, p_hash text DEFAULT NULL, p_total text DEFAULT NULL, p_actor text DEFAULT 'sup') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE f jsonb := pg_temp.facts(p_key); r jsonb; v_acc uuid := pg_temp.uid('acc'); v_actor uuid := pg_temp.uid(p_actor); v_order uuid := pg_temp.uid(p_key); v_run uuid := pg_temp.uid(p_run);
BEGIN
  SET LOCAL ROLE service_role;
  r := public.fin08_reconcile_historical_order(v_acc, v_actor, v_order, v_run, (f->>'closed_at')::timestamptz,
                                              COALESCE(p_total, f->>'total'), COALESCE(p_hash, f->>'ledger_hash'));
  RESET ROLE;
  RETURN r;
END $$;

