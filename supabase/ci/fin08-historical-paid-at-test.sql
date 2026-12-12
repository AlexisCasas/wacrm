-- Behaviour test for 20270127000000_fin08_historical_paid_at (FIN-08). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/fin08-historical-paid-at-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only.
\set ON_ERROR_STOP on
BEGIN;

\i supabase/ci/fin08-fixtures.sql

-- ===== facts / holds =====
SELECT pg_temp.expect('a: no blockers', (pg_temp.facts('a')->'blockers')::text, '[]');
SELECT pg_temp.expect('a: balance 60.00', pg_temp.facts('a')->>'balance', '60.00');
SELECT pg_temp.expect('d: held for physical delivery review', (pg_temp.facts('d')->'blockers')::text, '["no_physical_delivery_review"]');
SELECT pg_temp.expect('h: payment under review', (pg_temp.facts('h')->'blockers')::text, '["payment_under_review"]');

-- ===== permissions and attestation =====
SELECT pg_temp.expect('the PEN attestation is required', pg_temp.sqlstate_of($q$ SELECT pg_temp.open_run('sup', 'x', 'run_bad') $q$), '22023');
SELECT pg_temp.expect('a non-supervisor cannot open a run', pg_temp.sqlstate_of($q$ SELECT pg_temp.open_run('logi', 'ACTA-PEN-2026-12-12', 'run_bad2') $q$), '42501');
SELECT pg_temp.open_run('sup', 'ACTA-PEN-2026-12-12', 'run1');
SELECT pg_temp.expect('authenticated cannot execute the reconciliation',
  pg_temp.sqlstate_of(format($q$ SET LOCAL ROLE authenticated; SELECT public.fin08_reconcile_historical_order(%L::uuid, %L::uuid, %L::uuid, %L::uuid, now(), '1', 'x') $q$,
                             pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('a'), pg_temp.uid('run1'))), '42501');
RESET ROLE;
SELECT pg_temp.expect('a non-supervisor cannot reconcile', pg_temp.sqlstate_of($q$ SELECT pg_temp.rec('a', 'run1', NULL, NULL, 'logi') $q$), '42501');

-- ===== the reconciliation =====
SELECT pg_temp.expect('a: reconciled', pg_temp.rec('a', 'run1')->>'outcome', 'reconciled');
SELECT pg_temp.expect('a: one historical payment of 60.00 (balance)',
  (SELECT count(*) || '|' || min(amount) || '|' || min(kind) FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close'), '1|60.00|balance');
SELECT pg_temp.expect('a: the date is UNKNOWN, nothing invented',
  (SELECT (paid_at IS NULL) || '|' || paid_at_precision || '|' || (method IS NULL) || '|' || (operation_number IS NULL) || '|' || (evidence_document_id IS NULL) || '|' || status
     FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close'), 'true|unknown|true|true|true|confirmed');
SELECT pg_temp.expect('a: the original closure is referenced',
  (SELECT (p.historical_closure_at = c.closed_at) FROM order_payments p JOIN order_admin_closures c ON c.order_id = p.order_id WHERE p.order_id = pg_temp.uid('a') AND p.source = 'historical_formal_close')::text, 'true');
SELECT pg_temp.expect('a: financially paid, historical origin, system paid_at set',
  (SELECT financial_status || '|' || paid_confirmed || '|' || financial_origin || '|' || (paid_at IS NOT NULL) FROM order_financials WHERE order_id = pg_temp.uid('a')), 'paid|100.00|historical_formal_close|true');
SELECT pg_temp.expect('a: three audit events',
  (SELECT string_agg(event_type, ',' ORDER BY event_type) FROM order_payment_events WHERE order_id = pg_temp.uid('a') AND event_type IN ('payment_registered', 'payment_confirmed', 'historical_reconciled')
     AND (detail->>'run' IS NOT NULL OR event_type = 'payment_confirmed')), 'historical_reconciled,payment_confirmed,payment_registered');
SELECT pg_temp.expect('a: NO finalization, NO routing', (SELECT count(*) FROM order_finalizations WHERE order_id = pg_temp.uid('a'))::text, '0');
SELECT pg_temp.expect('a: the evaluation skips a historical order', public.order_payments_evaluate_finalization(pg_temp.uid('acc'), pg_temp.uid('a'), pg_temp.uid('sup'), 'QA', now()), 'historical_skip');
SELECT pg_temp.expect('a: the shipment is untouched',
  (SELECT tracking_state || '|' || logistic_status || '|' || (next_poll_at IS NULL) FROM order_shipments WHERE order_id = pg_temp.uid('a')), 'delivered|delivered|true');
SELECT pg_temp.expect('a: the run item keeps the before image', (SELECT (before_image->>'balance') || '|' || outcome FROM fin08_reconciliation_items WHERE order_id = pg_temp.uid('a')), '60.00|reconciled');

SELECT pg_temp.expect('b: reconciled', pg_temp.rec('b', 'run1')->>'outcome', 'reconciled');
SELECT pg_temp.expect('b: one historical payment of 50.00 (full)', (SELECT count(*) || '|' || min(amount) || '|' || min(kind) FROM order_payments WHERE order_id = pg_temp.uid('b') AND source = 'historical_formal_close'), '1|50.00|full');
SELECT pg_temp.expect('c: already paid, no new payment', pg_temp.rec('c', 'run1')->>'outcome', 'no_new_payment');
SELECT pg_temp.expect('c: no payment row added', (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid('c'))::text, '1');
SELECT pg_temp.expect('d: held, nothing written', pg_temp.rec('d', 'run1')->>'outcome', 'skipped_held');
SELECT pg_temp.expect('d: untouched', (SELECT count(*) || '|' || (SELECT financial_status || financial_origin FROM order_financials WHERE order_id = pg_temp.uid('d')) FROM order_payments WHERE order_id = pg_temp.uid('d')), '1|partially_paidnormal');
SELECT pg_temp.expect('h: held (payment under review)', pg_temp.rec('h', 'run1')->>'outcome', 'skipped_held');
SELECT pg_temp.expect('e: a changed ledger / total is not trusted', pg_temp.rec('e', 'run1', repeat('0', 64))->>'outcome', 'skipped_changed');
SELECT pg_temp.expect('e: nothing written', (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid('e') AND source = 'historical_formal_close')::text, '0');

-- ===== idempotency =====
SELECT pg_temp.expect('a: same run again is a replay', pg_temp.rec('a', 'run1')->>'changed', 'false');
SELECT pg_temp.open_run('sup', 'ACTA-PEN-2026-12-12', 'run2');
SELECT pg_temp.expect('a: a later run sees it already reconciled', pg_temp.rec('a', 'run2')->>'outcome', 'already_reconciled');
SELECT pg_temp.expect('a: still ONE historical payment', (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close')::text, '1');
SELECT pg_temp.expect('one live historical payment per order (unique index)',
  pg_temp.sqlstate_of(format($q$ INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, paid_at_precision, status, source, registered_by, registered_by_name,
     confirmed_at, historical_closure_at, reconciliation_run_id) VALUES (%L, %L, 'dup', 1, 'balance', NULL, 'unknown', 'confirmed', 'historical_formal_close', %L, 'QA', now(), now(), %L) $q$,
     pg_temp.uid('acc'), pg_temp.uid('a'), pg_temp.uid('sup'), pg_temp.uid('run1'))), '23505');

-- ===== the normal path and the table shape =====
SELECT pg_temp.expect('the normal RPC still rejects a NULL paid_at',
  pg_temp.sqlstate_of(format($q$ SET LOCAL ROLE service_role; SELECT public.register_order_payment(%L::uuid, %L::uuid, %L::uuid, 'k1', '10', 'advance', NULL, NULL, NULL, NULL, NULL, 'manual', now()) $q$,
     pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('d'))), '22023');
RESET ROLE;
SELECT pg_temp.expect('a NULL paid_at is refused for a manual payment',
  pg_temp.sqlstate_of(format($q$ INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by, registered_by_name) VALUES (%L, %L, 'nul1', 1, 'advance', NULL, 'recorded', %L, 'QA') $q$,
     pg_temp.uid('acc'), pg_temp.uid('d'), pg_temp.uid('sup'))), '23514');
SELECT pg_temp.expect('the historical source cannot carry a date',
  pg_temp.sqlstate_of(format($q$ INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, source, registered_by, registered_by_name) VALUES (%L, %L, 'nul2', 1, 'advance', now(), 'recorded', 'historical_formal_close', %L, 'QA') $q$,
     pg_temp.uid('acc'), pg_temp.uid('d'), pg_temp.uid('sup'))), '23514');
SELECT pg_temp.expect('the historical payment columns are immutable',
  pg_temp.sqlstate_of(format($q$ UPDATE order_payments SET paid_at_precision = 'exact', paid_at = now() WHERE order_id = %L AND source = 'historical_formal_close' $q$, pg_temp.uid('a'))), '42501');

-- ===== a date verified later (append-only) =====
SELECT pg_temp.expect('a non-historical payment takes no later date',
  (SELECT public.fin08_record_historical_paid_date(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, now() - interval '2 days', NULL, 'x')->>'reason' FROM order_payments p WHERE p.order_id = pg_temp.uid('c') LIMIT 1), 'not_historical');
SELECT pg_temp.expect('a verified date is recorded once',
  (SELECT (public.fin08_record_historical_paid_date(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, now() - interval '2 days', NULL, 'verified by the owner')->>'changed') FROM order_payments p WHERE p.order_id = pg_temp.uid('a') AND p.source = 'historical_formal_close'), 'true');
SELECT pg_temp.expect('again: no change',
  (SELECT (public.fin08_record_historical_paid_date(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, now() - interval '1 day', NULL, 'again')->>'changed') FROM order_payments p WHERE p.order_id = pg_temp.uid('a') AND p.source = 'historical_formal_close'), 'false');
SELECT pg_temp.expect('the payment row still has no date', (SELECT (paid_at IS NULL)::text FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close'), 'true');
SELECT pg_temp.expect('the dates table is append-only', pg_temp.sqlstate_of($q$ UPDATE order_payment_historical_dates SET note = 'x' $q$), '42501');

-- ===== undo: the existing void, supervisor =====
SELECT pg_temp.expect('b: void of the historical payment',
  (SELECT public.void_order_payment(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, NULL, 'qa undo', now())->>'financial_status' FROM order_payments p WHERE p.order_id = pg_temp.uid('b') AND p.source = 'historical_formal_close'), 'unpaid');
SELECT pg_temp.expect('b: origin back to normal, no paid_at', (SELECT financial_origin || '|' || (paid_at IS NULL) FROM order_financials WHERE order_id = pg_temp.uid('b')), 'normal|true');
SELECT pg_temp.open_run('sup', 'ACTA-PEN-2026-12-12', 'run3');
-- a void after the closure is a post-close financial change: it is NEVER corrected automatically, a person reviews it
SELECT pg_temp.expect('b: after a void it is HELD, not corrected automatically', pg_temp.rec('b', 'run3')->>'outcome', 'skipped_held');
SELECT pg_temp.expect('b: held for the post-close change', (SELECT blockers::text FROM fin08_reconciliation_items WHERE order_id = pg_temp.uid('b') AND run_id = pg_temp.uid('run3')), '{post_close_financial_change}');

-- ===== run lifecycle =====
SELECT pg_temp.expect('run1 totals',
  (SELECT string_agg(key || '=' || value, ',' ORDER BY key) FROM jsonb_each_text((SELECT public.fin08_close_reconciliation_run(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('run1'))))),
  'no_new_payment=1,reconciled=2,skipped_changed=1,skipped_held=2');
SELECT pg_temp.expect('a closed run takes no more orders', pg_temp.sqlstate_of($q$ SELECT pg_temp.rec('e', 'run1') $q$), '22023');
SELECT pg_temp.expect('the items are append-only', pg_temp.sqlstate_of($q$ DELETE FROM fin08_reconciliation_items $q$), '42501');

SELECT 'ALL ' || n || ' CHECKS PASSED' FROM counted;
ROLLBACK;
