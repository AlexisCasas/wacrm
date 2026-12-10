-- Representative volume: 10,000 confirmed orders (about four times the real account) with delivered, not-found and silent ones.
-- Disposable database. One transaction that ends in ROLLBACK. Fails if the classification or one follow-up run is slow.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE u uuid := gen_random_uuid(); a uuid; t timestamptz; ms int; n int;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'hist-perf@example.invalid');
  SELECT account_id INTO a FROM profiles WHERE user_id = u;
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = u;
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (a, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_payment_settings (account_id, order_payments_enabled, balance_trusted_since) VALUES (a, TRUE, '2026-06-01Z');
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (a, TRUE);
  INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) VALUES (a, TRUE, '2026-08-01Z');
  INSERT INTO logistics_incident_rules (account_id, type_code, enabled) VALUES (a, 'AUD-14', TRUE), (a, 'AUD-08', TRUE);

  CREATE TEMP TABLE p ON COMMIT DROP AS SELECT i, gen_random_uuid() AS o, gen_random_uuid() AS c, gen_random_uuid() AS v FROM generate_series(1, 10000) i;
  INSERT INTO contacts (id, user_id, account_id, phone, name) SELECT c, u, a, '5192' || lpad(i::text, 8, '0'), 'PERF' FROM p;
  INSERT INTO conversations (id, user_id, account_id, contact_id) SELECT v, u, a, c FROM p;
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, dni, phone, product, quantity, price, destination, department,
                                   seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
    SELECT o, a, v, 'PERF', '12345678', '900000000', 'Prod', 1, 10, 'Lima', 'Lima', 'S', 'S', 'PERF-' || i, 'held', '2026-07-01Z' FROM p;
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) SELECT o, a, '2026-07-03Z', 'synthetic' FROM p WHERE i % 10 = 0;
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, tracking_state, last_error_kind, last_error_code, created_by, created_at)
    SELECT o, a, (20000000 + i)::text, 'AB12', 'requires_attention', 'order', 'not_found', u, '2026-07-02Z' FROM p WHERE i % 50 = 1;
  ANALYZE order_confirmations; ANALYZE order_shipments; ANALYZE order_manual_deliveries;

  t := clock_timestamp();
  SELECT count(*) INTO n FROM logistics_history_findings(a, '2026-08-20Z');
  ms := extract(epoch FROM clock_timestamp() - t) * 1000;
  RAISE NOTICE 'classification of 10000 orders: % findings in % ms', n, ms;
  IF ms > 5000 THEN RAISE EXCEPTION 'FAIL: classification took % ms', ms; END IF;

  INSERT INTO logistics_history_settings (account_id, follow_up_enabled, follow_up_since, per_run_limit) VALUES (a, TRUE, '2026-01-01Z', 100);
  t := clock_timestamp();
  PERFORM run_logistics_history_followup(a, '2026-08-20Z');
  ms := extract(epoch FROM clock_timestamp() - t) * 1000;
  SELECT count(*) INTO n FROM logistics_incidents WHERE account_id = a;
  RAISE NOTICE 'one follow-up run: % incidents in % ms', n, ms;
  IF n <> 100 THEN RAISE EXCEPTION 'FAIL: expected a capped batch of 100, got %', n; END IF;
  IF ms > 15000 THEN RAISE EXCEPTION 'FAIL: follow-up took % ms', ms; END IF;
END $$;
ROLLBACK;
