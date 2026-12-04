-- ============================================================
-- Fase 3 · measurements BEFORE any production apply. READ-ONLY.
--
-- How to run (only with a specific, written authorisation, preferably against a read replica or a restored backup, off-peak):
--   psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f supabase/ops/f3-readonly-measurements.sql
-- It is a single READ ONLY transaction that always ends in ROLLBACK. It writes nothing, takes no lock stronger than the ACCESS SHARE of a SELECT, has
-- its own statement/lock timeouts, never reads message text, customer data or payment data, and never prints a query text of another session.
-- It uses EXPLAIN WITHOUT ANALYZE (ANALYZE would execute the statement). Row counts of big tables come from the planner statistics (reltuples),
-- NOT from count(*), except where a count is the point of the check and is bounded by the timeout.
-- CI runs this exact file against a disposable database (syntax and column names), and a contract test forbids any write keyword in it.
-- ============================================================
BEGIN READ ONLY;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '2s';
SET LOCAL idle_in_transaction_session_timeout = '60s';

\echo '== 1. Size and activity of the tables the Phase 3 migrations touch (estimates, no scan)'
SELECT t.name AS table_name,
       c.oid IS NOT NULL AS exists_here,
       c.reltuples::bigint AS estimated_rows,
       pg_size_pretty(pg_table_size(c.oid)) AS table_size,
       pg_size_pretty(pg_indexes_size(c.oid)) AS indexes_size,
       s.n_live_tup, s.n_dead_tup, s.last_autovacuum, s.last_autoanalyze
  FROM (VALUES ('order_shipments'), ('order_confirmations'), ('order_documents'), ('order_template_dispatches'),
               ('order_customer_template_dispatches'), ('order_shipment_voucher_messages'), ('order_shipment_messages'),
               ('order_payments'), ('notifications'), ('logistics_incidents')) t(name)
  LEFT JOIN pg_class c ON c.oid = to_regclass('public.' || t.name)
  LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
 ORDER BY pg_table_size(c.oid) DESC NULLS LAST;

\echo '== 2. State of the five F3-01B.1 indexes (a leftover INVALID one would be skipped by IF NOT EXISTS)'
SELECT n.name AS index_name,
       CASE WHEN i.indexrelid IS NULL THEN 'absent' WHEN i.indisvalid AND i.indisready THEN 'valid' ELSE 'INVALID' END AS state,
       pg_size_pretty(pg_relation_size(c.oid)) AS size
  FROM (VALUES ('order_documents_detect_ocr_failed_idx'), ('order_template_dispatches_detect_failed_idx'),
               ('order_customer_template_dispatches_detect_failed_idx'), ('order_shipment_voucher_messages_detect_failed_idx'),
               ('order_shipment_messages_detect_failed_idx')) n(name)
  LEFT JOIN pg_class c ON c.relname = n.name AND c.relnamespace = 'public'::regnamespace
  LEFT JOIN pg_index i ON i.indexrelid = c.oid;

\echo '== 2b. Any INVALID index in public (must be empty before and after the apply)'
SELECT c.relname AS invalid_index, t.relname AS on_table
  FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_class t ON t.oid = i.indrelid
 WHERE NOT i.indisvalid AND c.relnamespace = 'public'::regnamespace;

\echo '== 3. How many rows each partial-index predicate matches (a bounded scan each; small numbers mean small indexes and short builds)'
SELECT 'order_documents: voucher, pending_review, ocr failed' AS predicate,
       count(*) FILTER (WHERE kind = 'voucher' AND status = 'pending_review' AND ocr_status = 'failed') AS matching_rows, count(*) AS table_rows
  FROM public.order_documents;
SELECT 'order_template_dispatches: failed' AS predicate, count(*) FILTER (WHERE status = 'failed') AS matching_rows, count(*) AS table_rows
  FROM public.order_template_dispatches;
SELECT 'order_customer_template_dispatches: failed' AS predicate, count(*) FILTER (WHERE status = 'failed') AS matching_rows, count(*) AS table_rows
  FROM public.order_customer_template_dispatches;
SELECT 'order_shipment_voucher_messages: failed' AS predicate, count(*) FILTER (WHERE status = 'failed') AS matching_rows, count(*) AS table_rows
  FROM public.order_shipment_voucher_messages;
SELECT 'order_shipment_messages: failed and no retry' AS predicate,
       count(*) FILTER (WHERE status = 'failed' AND next_attempt_at IS NULL) AS matching_rows, count(*) AS table_rows
  FROM public.order_shipment_messages;

\echo '== 3b. Plans (estimates only, nothing executed): before the indexes exist the planner shows a scan; after, an index scan is expected'
EXPLAIN (COSTS ON, ANALYZE OFF) SELECT account_id FROM public.order_template_dispatches WHERE status = 'failed';
EXPLAIN (COSTS ON, ANALYZE OFF) SELECT account_id FROM public.order_shipment_messages WHERE status = 'failed' AND next_attempt_at IS NULL;

\echo '== 4. notifications: volume, and the rows the two new constraints would refuse (they must be 0 for VALIDATE to pass)'
SELECT c.reltuples::bigint AS estimated_rows, pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size FROM pg_class c WHERE c.oid = 'public.notifications'::regclass;
SELECT type, count(*) AS rows FROM public.notifications GROUP BY type ORDER BY rows DESC;
SELECT count(*) AS rows_refused_by_type_check
  FROM public.notifications WHERE type NOT IN ('conversation_assigned', 'shipment_destination_alert', 'shalom_pickup_advisor');
SELECT count(*) AS rows_refused_by_unlinked_check
  FROM public.notifications
 WHERE NOT (type <> 'shalom_pickup_advisor' OR (conversation_id IS NULL AND contact_id IS NULL AND order_id IS NULL AND actor_user_id IS NULL));

\echo '== 4b. Constraints that exist today on notifications (and whether they are validated)'
SELECT conname, convalidated, pg_get_constraintdef(oid) AS definition
  FROM pg_constraint WHERE conrelid = 'public.notifications'::regclass AND contype = 'c' ORDER BY conname;

\echo '== 5. Backfill of order_shipment_arrivals (F3-02A): how many rows the INSERT ... SELECT would see, by source and by shape of the date text'
SELECT destination_entered_source AS entered_source,
       CASE WHEN NULLIF(btrim(last_raw ->> 'destino_fecha'), '') IS NULL THEN 'no_text'
            WHEN btrim(last_raw ->> 'destino_fecha') ~ '^\d{4}-\d{2}-\d{2}$' THEN 'iso_date'
            WHEN btrim(last_raw ->> 'destino_fecha') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?(Z|[+-]\d{2}:?\d{2})$' THEN 'iso_timestamp_zone'
            ELSE 'other_unrecognised' END AS date_text_shape,
       count(*) AS shipments
  FROM public.order_shipments
 WHERE destination_entered_at IS NOT NULL AND destination_episode >= 1
 GROUP BY 1, 2 ORDER BY shipments DESC;

\echo '== 5b. Shipments currently at destination, and writes per day on order_shipments (the trigger runs on these writes)'
SELECT logistic_status, tracking_state, count(*) AS shipments FROM public.order_shipments GROUP BY 1, 2 ORDER BY shipments DESC;
SELECT s.n_tup_ins AS inserts_since_stats_reset, s.n_tup_upd AS updates_since_stats_reset, s.n_tup_hot_upd AS hot_updates, s.n_tup_del AS deletes,
       (SELECT stats_reset FROM pg_stat_database WHERE datname = current_database()) AS stats_reset
  FROM pg_stat_user_tables s WHERE s.relid = 'public.order_shipments'::regclass;

\echo '== 6. Things that make CREATE INDEX CONCURRENTLY or VALIDATE wait (long transactions, prepared transactions). No query text is read.'
SELECT pid, state, wait_event_type, wait_event, now() - xact_start AS transaction_age, now() - query_start AS query_age, backend_type
  FROM pg_stat_activity
 WHERE xact_start IS NOT NULL AND pid <> pg_backend_pid() AND now() - xact_start > interval '1 minute'
 ORDER BY xact_start;
SELECT count(*) AS prepared_transactions FROM pg_prepared_xacts;
SELECT l.relation::regclass AS locked_table, l.mode, l.granted, count(*) AS sessions
  FROM pg_locks l
 WHERE l.relation IN (SELECT to_regclass('public.' || n) FROM unnest(ARRAY['order_shipments', 'notifications', 'order_documents', 'order_template_dispatches',
                                                                        'order_customer_template_dispatches', 'order_shipment_voucher_messages', 'order_shipment_messages']) n
                       WHERE to_regclass('public.' || n) IS NOT NULL)
   AND l.pid <> pg_backend_pid()
 GROUP BY 1, 2, 3 ORDER BY 1, 2;

\echo '== 7. Settings that change the duration of the work'
SELECT name, setting, unit FROM pg_settings
 WHERE name IN ('lock_timeout', 'statement_timeout', 'idle_in_transaction_session_timeout', 'maintenance_work_mem', 'max_parallel_maintenance_workers',
                'autovacuum', 'max_connections', 'default_transaction_read_only', 'hot_standby');
SELECT pg_is_in_recovery() AS is_replica, pg_size_pretty(pg_database_size(current_database())) AS database_size, version() AS server_version;

ROLLBACK;
