-- Behaviour test for supabase/release/fin08-rollback.sql. Run against a database with ALL migrations applied, from the repository root:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/fin08-rollback-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only. The refusal is tried inside a SAVEPOINT.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/ci/fin08-fixtures.sql

SELECT pg_temp.open_run('sup', 'ACTA-PEN-2026-12-12', 'run1');
SELECT pg_temp.expect('a: reconciled before the rollback', pg_temp.rec('a', 'run1')->>'outcome', 'reconciled');

-- 1. REFUSED while a live historical payment exists; nothing changes
SAVEPOINT refused;
\set ON_ERROR_STOP off
\i supabase/release/fin08-rollback.sql
\set ON_ERROR_STOP on
ROLLBACK TO SAVEPOINT refused;
SELECT pg_temp.expect('refused: the new recalc is still installed', (SELECT (prosrc LIKE '%financial_origin%')::text FROM pg_proc WHERE proname = 'order_payments_recalc'), 'true');
SELECT pg_temp.expect('refused: the new guard is still installed', (SELECT (prosrc LIKE '%paid_at_precision%')::text FROM pg_proc WHERE proname = 'order_payments_guard'), 'true');
SELECT pg_temp.expect('refused: the entry points are still there', (SELECT count(*)::text FROM pg_proc WHERE proname LIKE 'fin08\_%' AND pronamespace = 'public'::regnamespace AND proname IN ('fin08_reconcile_historical_order', 'fin08_historical_facts')), '2');

-- 2. undo the money first (existing supervisor RPC), then the rollback runs
SELECT pg_temp.expect('a: voided',
  (SELECT public.void_order_payment(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, NULL, 'qa rollback', now())->>'financial_status' FROM order_payments p WHERE p.order_id = pg_temp.uid('a') AND p.source = 'historical_formal_close'), 'partially_paid');
\i supabase/release/fin08-rollback.sql
\i supabase/release/fin08-rollback.sql

-- 3. the three functions are the pre-FIN-08 ones, the entry points are gone
SELECT pg_temp.expect('guard restored', (SELECT (prosrc NOT LIKE '%paid_at_precision%' AND prosrc LIKE '%payment data is immutable%')::text FROM pg_proc WHERE proname = 'order_payments_guard'), 'true');
SELECT pg_temp.expect('recalc restored', (SELECT (prosrc NOT LIKE '%financial_origin%' AND prosrc LIKE '%partially_paid%')::text FROM pg_proc WHERE proname = 'order_payments_recalc'), 'true');
SELECT pg_temp.expect('evaluate_finalization restored', (SELECT (prosrc NOT LIKE '%historical%')::text FROM pg_proc WHERE proname = 'order_payments_evaluate_finalization'), 'true');
SELECT pg_temp.expect('no fin08 entry point left', (SELECT count(*)::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN
  ('fin08_reconcile_historical_order', 'fin08_record_historical_paid_date', 'fin08_close_reconciliation_run', 'fin08_open_reconciliation_run', 'fin08_historical_facts')), '0');

-- 4. the evidence stays
SELECT pg_temp.expect('the audit items stay', (SELECT count(*)::text FROM fin08_reconciliation_items WHERE order_id = pg_temp.uid('a')), '1');
SELECT pg_temp.expect('the voided historical payment stays, without a date', (SELECT status || '|' || (paid_at IS NULL) FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close'), 'voided|true');
SELECT pg_temp.expect('the events stay', (SELECT count(*)::text FROM order_payment_events WHERE order_id = pg_temp.uid('a') AND event_type = 'historical_reconciled'), '1');

-- 5. the normal payment engine works again on the old definitions
SELECT pg_temp.expect('recalc works', (public.order_payments_recalc(pg_temp.uid('acc'), pg_temp.uid('a'), now())->>'status_after'), 'partially_paid');
SELECT pg_temp.expect('the guard still protects money data',
  pg_temp.sqlstate_of(format($q$ UPDATE order_payments SET amount = amount + 1 WHERE order_id = %L $q$, pg_temp.uid('a'))), '42501');
SELECT pg_temp.expect('the old finalization function runs (d: not delivered, partially paid)',
  public.order_payments_evaluate_finalization(pg_temp.uid('acc'), pg_temp.uid('d'), pg_temp.uid('sup'), 'QA', now()), 'not_finalized');

SELECT 'ALL ' || n || ' CHECKS PASSED' FROM counted;
ROLLBACK;
