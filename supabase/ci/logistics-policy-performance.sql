-- Cost of the six policy rules on synthetic volume (Fase 3 · F3-01B). Disposable database ONLY (its own GitHub Actions job): it commits, because one transaction cannot hold the locks of tens of thousands of orders, and leaves its synthetic rows behind.
-- Run as a superuser: the seed skips triggers and auto_explain shows the plan INSIDE the functions. Nothing here is a business threshold.
-- Volume: 20 000 orders in the measured account (+ 20 000 in another one, which must not be read), a share of each with the state that
-- each rule looks for.
\set ON_ERROR_STOP on
\pset footer off
SET client_min_messages = warning;

CREATE TEMP TABLE perf_ids (k text PRIMARY KEY, v uuid NOT NULL);
DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['a','b'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'perf-' || kk || '@example.invalid');
    INSERT INTO perf_ids VALUES (kk || '_user', u);
    INSERT INTO perf_ids SELECT kk, account_id FROM profiles WHERE user_id = u;
  END LOOP;
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id IN (SELECT v FROM perf_ids WHERE k LIKE '%_user');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM perf_ids WHERE k IN ('a','b') ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_payment_settings (account_id, order_payments_enabled, balance_trusted_since) SELECT v, TRUE, '2020-01-01' FROM perf_ids WHERE k IN ('a','b');
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) SELECT v, TRUE FROM perf_ids WHERE k IN ('a','b');
  INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) SELECT v, TRUE, '2020-01-01' FROM perf_ids WHERE k IN ('a','b');
  UPDATE shalom_provider_circuit SET mode = 'normal', reason = NULL, level = 0, recovery_stage = 0, next_probe_ms = NULL,
         owner_token = NULL, lease_until = NULL, attempt_budget = 0, attempts = 0 WHERE id = 1;
END $$;

-- bulk rows only: the triggers lock each order and would exhaust the lock table in one statement
SET session_replication_role = replica;
CREATE TEMP TABLE perf_orders AS
  SELECT gen_random_uuid() AS id, p.v AS account_id, u.v AS user_id, n
    FROM perf_ids p JOIN perf_ids u ON u.k = p.k || '_user' CROSS JOIN generate_series(1, 20000) n
   WHERE p.k IN ('a','b');

INSERT INTO order_confirmations (id, account_id, customer_name, dni, phone, product, quantity, price, destination, department, seller_name,
                                 confirmed_by_name, request_key, delivery_status, confirmed_at)
  SELECT id, account_id, 'perf', CASE WHEN n % 10 <> 0 THEN '12345678' END, '900000000', 'Prod', 1, 10, 'Lima', 'Lima', 'S', 'S', 'perf-' || id, 'held',
         now() - make_interval(mins => n * 10)
    FROM perf_orders;
-- 60 % have a validated voucher and its logistics row
CREATE TEMP TABLE perf_docs AS SELECT gen_random_uuid() AS doc, o.* FROM perf_orders o WHERE o.n % 10 < 6;
INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type,
                             size_bytes, content_hash, source, uploaded_by, version, reviewed_data, validated_by, validated_at)
  SELECT doc, account_id, id, 'voucher', 'validated', 'manual', 'perf-' || doc, 'account-' || account_id || '/orders/x/vouchers/' || doc || '/v.pdf',
         'v.pdf', 'application/pdf', 10, encode(sha256(convert_to(doc::text, 'UTF8')), 'hex'), 'upload', user_id, 1, '{}'::jsonb, user_id, now() - interval '5 days'
    FROM perf_docs;
INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at, validated_by)
  SELECT id, account_id, 'voucher_validated', doc, now() - interval '5 days', user_id FROM perf_docs;
-- 40 % have a Shalom shipment (1 % of them with a guide shared with another order)
INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, last_success_at, created_by, created_at)
  SELECT id, account_id, CASE WHEN n % 100 = 1 THEN '55555555' ELSE (10000000 + n)::text END, 'AB12', 'at_origin', 'active',
         now() - make_interval(hours => (n % 200)), user_id, now() - interval '9 days'
    FROM perf_orders WHERE n % 10 IN (0, 1, 2, 3);
-- 10 % have an unconfirmed payment
INSERT INTO order_payments (id, account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name, registered_at)
  SELECT gen_random_uuid(), account_id, id, 'perf-' || id, 5, 'advance', now() - interval '4 days', 'recorded', 'S', now() - interval '4 days'
    FROM perf_orders WHERE n % 10 = 7;
SET session_replication_role = origin;
ANALYZE order_confirmations, order_documents, order_logistics, order_shipments, order_payments, order_cancellations, order_tracking_modes,
        order_manual_deliveries, order_finalizations, confirmed_order_list_exclusions, order_shipment_events, logistics_incidents, logistics_incident_detections;

CREATE TEMP TABLE perf_rules (code text PRIMARY KEY, hours int, required jsonb, signals text[]);
INSERT INTO perf_rules VALUES
  ('AUD-04', NULL, '{"dni":"voucher_validated","shalom_guide":"voucher_validated"}', NULL), ('AUD-05', 24, NULL, NULL), ('AUD-06', 24, NULL, NULL),
  ('AUD-09', 48, NULL, NULL), ('AUD-11', 24, NULL, NULL), ('AUD-13', NULL, NULL, ARRAY['voucher_contradiction','shared_guide']);
INSERT INTO logistics_policy_rules (account_id, type_code, enabled, threshold_hours, required_from, signals, approved_by_name, approval_reference)
  SELECT (SELECT v FROM perf_ids WHERE k = 'a'), code, TRUE, hours, required, signals, 'synthetic', 'TEST-ONLY' FROM perf_rules;

CREATE TEMP TABLE perf_results (step text, rule text, ms int, rows_found int);
CREATE FUNCTION pg_temp.measure(p_step text, p_rule text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE t timestamptz := clock_timestamp(); r jsonb; a uuid; x perf_rules%ROWTYPE;
BEGIN
  SELECT v INTO a FROM perf_ids WHERE k = 'a';
  SELECT * INTO x FROM perf_rules WHERE code = p_rule;
  IF p_step = 'simulate' THEN
    r := simulate_logistics_policy_detection(a, p_rule, x.hours, x.required, x.signals, 20);
    INSERT INTO perf_results VALUES (p_step, p_rule, extract(epoch FROM clock_timestamp() - t) * 1000, (r ->> 'would_create')::int);
  ELSE
    r := run_logistics_policy_detection(a, p_rule, 500);
    INSERT INTO perf_results VALUES (p_step, p_rule, extract(epoch FROM clock_timestamp() - t) * 1000, (r ->> 'created')::int);
  END IF;
END $$;

SELECT pg_temp.measure('simulate', code) FROM perf_rules ORDER BY code \g /dev/null
SELECT pg_temp.measure('first run (500)', code) FROM perf_rules ORDER BY code \g /dev/null
-- a ledger as large as the situations: what a run costs once everything has been opened
DO $$
DECLARE c text; r jsonb; i int; a uuid;
BEGIN
  SELECT v INTO a FROM perf_ids WHERE k = 'a';
  FOR c IN SELECT code FROM perf_rules ORDER BY code LOOP
    FOR i IN 1..60 LOOP
      r := run_logistics_policy_detection(a, c, 500);
      COMMIT;
      EXIT WHEN NOT (r ->> 'has_more')::boolean;
    END LOOP;
  END LOOP;
END $$;
ANALYZE logistics_incidents, logistics_incident_detections, logistics_incident_events, logistics_incident_evidence;
SELECT pg_temp.measure('steady run', code) FROM perf_rules ORDER BY code \g /dev/null

\echo '== cost per rule (ms), 20 000 orders in the account, 20 000 elsewhere'
SELECT step, rule, ms, rows_found FROM perf_results ORDER BY step, rule;
\echo '== growth: what one steady hour leaves behind'
SELECT (SELECT count(*) FROM logistics_incident_detections WHERE present) AS ledger_rows_rewritten_per_full_cycle,
       (SELECT count(*) FROM logistics_incidents) AS incidents, (SELECT count(*) FROM logistics_incident_events) AS events,
       pg_size_pretty(pg_total_relation_size('logistics_incident_detections')) AS ledger_size,
       pg_size_pretty(pg_total_relation_size('logistics_incident_events')) AS events_size,
       pg_size_pretty(pg_total_relation_size('logistics_incident_evidence')) AS evidence_size;
SELECT count(*) AS other_account_incidents FROM logistics_incidents WHERE account_id = (SELECT v FROM perf_ids WHERE k = 'b');

\echo '== plans inside the candidate query (auto_explain)'
LOAD 'auto_explain';
SET auto_explain.log_min_duration = 0;
SET auto_explain.log_analyze = on;
SET auto_explain.log_buffers = on;
SET auto_explain.log_nested_statements = on;
SET auto_explain.log_level = 'notice';
SET client_min_messages = notice;
SELECT code, (SELECT count(*) FROM logistics_policy_candidates((SELECT v FROM perf_ids WHERE k = 'a'), code, hours, required, signals)) AS situations
  FROM perf_rules ORDER BY code;
SET auto_explain.log_min_duration = -1;

-- a generous ceiling: it catches a plan that became quadratic, it is not a service level
DO $$
DECLARE slow text;
BEGIN
  SELECT string_agg(step || ' ' || rule || ' ' || ms || ' ms', '; ') INTO slow FROM perf_results WHERE ms > 20000;
  IF slow IS NOT NULL THEN RAISE EXCEPTION 'LOGISTICS_POLICY_PERFORMANCE=FAIL %', slow; END IF;
END $$;
SELECT 'LOGISTICS_POLICY_PERFORMANCE=PASS';
