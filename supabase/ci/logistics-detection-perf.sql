-- F3-01B.1 · execution plans of the detection conditions BEFORE (20261209000000, no new indexes) and AFTER (20261210000000) on the same
-- synthetic volume. Disposable PostgreSQL only (GitHub Actions); one transaction, ROLLBACK at the end. Informative: it sets no time threshold.
-- It fails only if both versions disagree on which conditions hold for this data (which contains none of the cases the hardening changes).
-- Not measured: packaging dispatches (their guard needs one evidence file each) and AUD-01 volume beyond the generated documents.
--   psql -X -q -v ON_ERROR_STOP=1 -f supabase/ci/logistics-detection-perf.sql      (from the repository root)
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE acc (n int PRIMARY KEY, account_id uuid, user_id uuid, conversation_id uuid);

DO $$
DECLARE k int; u uuid; a uuid; c uuid; conv uuid;
BEGIN
  FOR k IN 1..5 LOOP
    u := gen_random_uuid(); c := gen_random_uuid(); conv := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'perf-' || k || '@example.invalid');
    SELECT account_id INTO a FROM profiles WHERE user_id = u;
    UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = u;
    INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (a, TRUE, TRUE)
      ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
    INSERT INTO order_payment_settings (account_id, order_payments_enabled, balance_trusted_since) VALUES (a, TRUE, '2026-01-01T00:00:00Z');
    INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (a, TRUE);
    INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) VALUES (a, TRUE, '2020-01-01T00:00:00Z');
    INSERT INTO logistics_incident_rules (account_id, type_code, enabled) SELECT a, x, TRUE FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) x;
    INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, u, a, '51900000' || k, 'PERF');
    INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (conv, u, a, c);
    INSERT INTO acc VALUES (k, a, u, conv);
  END LOOP;
END $$;

-- 4000 orders per account; about 2 % of each source is a problem row
CREATE TEMP TABLE o AS
  SELECT gen_random_uuid() AS id, a.account_id, a.user_id, a.conversation_id, g AS i, gen_random_uuid() AS doc_id
    FROM acc a CROSS JOIN generate_series(1, 4000) g;

INSERT INTO order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
  SELECT id, account_id, 'PERF', '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'PERF-' || i, 'held', '2026-07-01T00:00:00Z'::timestamptz + (i || ' seconds')::interval FROM o;

INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash,
                             source, uploaded_by, ocr_status, ocr_attempts, ocr_error_code, created_at)
  SELECT doc_id, account_id, id, 'voucher', 'pending_review', 'direct', 'PERF-' || i, 'account-' || account_id || '/orders/x/vouchers/' || doc_id || '/v.pdf', 'v.pdf',
         'application/pdf', 10, encode(sha256(convert_to(doc_id::text, 'UTF8')), 'hex'), 'upload', user_id,
         CASE WHEN i % 50 = 0 THEN 'failed' ELSE 'done' END, 1, CASE WHEN i % 50 = 0 THEN 'ocr_timeout' END, '2026-07-01T00:00:00Z' FROM o;

INSERT INTO order_customer_template_dispatches (account_id, order_id, voucher_document_id, kind, status, conversation_id, template_name, template_language, actor_user_id)
  SELECT account_id, id, doc_id, 'summary', CASE WHEN i % 50 = 1 THEN 'failed' ELSE 'sent' END, conversation_id, 'tpl', 'es', user_id FROM o;

INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, last_error_kind, last_error_code, created_by)
  SELECT id, account_id, '12345678', 'AB12',
         CASE WHEN i % 50 = 2 THEN NULL WHEN i % 10 = 3 THEN 'delivered' ELSE 'in_transit' END,
         CASE WHEN i % 50 = 2 THEN 'requires_attention' WHEN i % 10 = 3 THEN 'delivered' ELSE 'active' END,
         CASE WHEN i % 50 = 2 THEN 'order' END, CASE WHEN i % 50 = 2 THEN 'not_found' END, user_id FROM o;

INSERT INTO order_shipment_voucher_messages (account_id, order_id, identifier_version, status, wamid)
  SELECT account_id, id, 1, CASE WHEN i % 50 = 4 THEN 'failed' ELSE 'sent' END, CASE WHEN i % 50 <> 4 THEN 'perf-v-' || id END FROM o;

INSERT INTO order_shipment_messages (account_id, order_id, destination_episode, kind, status, wamid)
  SELECT account_id, id, 1, 'destination_15d_customer', CASE WHEN i % 50 = 5 THEN 'failed' ELSE 'sent' END, CASE WHEN i % 50 <> 5 THEN 'perf-m-' || id END FROM o;

SELECT account_id AS account FROM acc WHERE n = 1 \gset

-- \gexec runs every column of every row in order: first the label, then the plan.
-- ================================================== BEFORE ==================================================
SAVEPOINT before_hardening;
\echo '################ BEFORE (20261209000000, without the hardening indexes) ################'
\i supabase/migrations/20261209000000_logistics_incident_detection.sql
DROP INDEX order_documents_detect_ocr_failed_idx, order_template_dispatches_detect_failed_idx, order_customer_template_dispatches_detect_failed_idx,
           order_shipment_voucher_messages_detect_failed_idx, order_shipment_messages_detect_failed_idx;
ANALYZE order_confirmations, order_documents, order_customer_template_dispatches, order_template_dispatches, order_shipments, order_shipment_voucher_messages,
        order_shipment_messages, order_financials, logistics_incidents, logistics_incident_detections;

SELECT format('SELECT %L AS plan_for', rule), format('EXPLAIN (ANALYZE, BUFFERS) %s', replace(replace(p.prosrc, 'p_account', quote_literal(:'account') || '::uuid'), 'p_type', quote_literal(rule))) AS q
  FROM pg_proc p, unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) rule
 WHERE p.oid = 'public.logistics_detection_candidates(uuid,text)'::regprocedure \gexec
SELECT string_agg(r || '=' || (SELECT count(*) || '/' || md5(COALESCE(string_agg(k::text, ',' ORDER BY k.subject_id, k.cause_key), '')) FROM logistics_detection_candidates(:'account', r) k), ' ' ORDER BY r) AS before_set
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) r \gset
\echo 'BEFORE whole run (first detection, then repeated run), rule AUD-07'
EXPLAIN (ANALYZE, BUFFERS) SELECT public.run_logistics_detection(:'account', 'AUD-07', 500);
EXPLAIN (ANALYZE, BUFFERS) SELECT public.run_logistics_detection(:'account', 'AUD-07', 500);
ROLLBACK TO SAVEPOINT before_hardening;

-- ================================================== AFTER ==================================================
\echo '################ AFTER (20261210000000) ################'
ANALYZE order_confirmations, order_documents, order_customer_template_dispatches, order_template_dispatches, order_shipments, order_shipment_voucher_messages,
        order_shipment_messages, order_financials, logistics_incidents, logistics_incident_detections;

SELECT format('SELECT %L AS plan_for', rule), format('EXPLAIN (ANALYZE, BUFFERS) %s', replace(replace(p.prosrc, 'p_account', quote_literal(:'account') || '::uuid'), 'p_type', quote_literal(rule))) AS q
  FROM pg_proc p, unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) rule
 WHERE p.oid = 'public.logistics_detection_candidates(uuid,text)'::regprocedure \gexec
SELECT string_agg(r || '=' || (SELECT count(*) || '/' || md5(COALESCE(string_agg(k::text, ',' ORDER BY k.subject_id, k.cause_key), '')) FROM logistics_detection_candidates(:'account', r) k), ' ' ORDER BY r) AS after_set
  FROM unnest(ARRAY['AUD-01','AUD-03','AUD-07','AUD-08','AUD-14']) r \gset
\echo 'AFTER whole run (first detection, then repeated run), rule AUD-07'
EXPLAIN (ANALYZE, BUFFERS) SELECT public.run_logistics_detection(:'account', 'AUD-07', 500);
EXPLAIN (ANALYZE, BUFFERS) SELECT public.run_logistics_detection(:'account', 'AUD-07', 500);

\echo 'conditions before:' :before_set
\echo 'conditions after: ' :after_set
SELECT 1 / (CASE WHEN :'before_set' = :'after_set' THEN 1 ELSE 0 END) AS same_conditions;
\echo 'LOGISTICS_DETECTION_PERF=MEASURED (same conditions before and after)'
ROLLBACK;
