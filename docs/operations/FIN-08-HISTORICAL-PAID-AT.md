# FIN-08 — Historical reconciliation with an UNKNOWN collection date

Base: production P05 (`433347458e7c`). Migration `20270127000000_fin08_historical_paid_at.sql`, test `supabase/ci/fin08-historical-paid-at-test.sql`, dry-run V2 `scripts/qa/fin07/dry-run-v2.sql` (derived from the audited FIN-07 script, git blob `29f9fb18`). Nothing is applied or deployed by this change; the migration is inert until a run is opened.

## What it does
- `order_payments.paid_at` becomes nullable **only** for `source='historical_formal_close'` (CHECK `order_payments_paid_at_shape`): precision `unknown`, original closure (`historical_closure_at`), run reference, no method / operation / voucher, kind `balance` or `full`. `register_order_payment` and `correct_order_payment` are unchanged and still reject a NULL date.
- `order_financials.financial_origin` (`normal` / `historical_formal_close`). `order_payments_evaluate_finalization` returns `historical_skip` for the latter: no finalization, no routing, no "delivered" claim. `order_financials.paid_at` keeps its meaning (moment the system became fully paid). `order_payments_recalc` returns the origin to `normal` as soon as the order is not paid.
- Audit: `fin08_reconciliation_runs` (manifest + SQL SHA256, written PEN attestation reference) and `fin08_reconciliation_items` (outcome, blockers, before image), both append-only. Events `historical_reconciled` and `historical_paid_date_recorded`.
- `fin08_historical_facts`: the dry-run hold rules evaluated inside the transaction, plus `no_physical_delivery_review` (owner decision 2026-12-12: orders without physical delivery are held for a separate review) and `already_historical`.
- `fin08_reconcile_historical_order`: supervisor only, `service_role` only, one transaction per order, advisory lock + row locks, rejects a changed closure / total / ledger hash, idempotent per run and across runs (unique live historical payment per order). **Money only**: no tracking stop, no incident change, no message, no guide, no routing.
- `fin08_record_historical_paid_date`: a date verified later goes to the append-only `order_payment_historical_dates`; the payment row stays immutable.
- Undo: the existing `void_order_payment` (supervisor). A void after the closure is a post-close change: the order is held in any later run, never corrected automatically.

## Scope notes
- Tracking stops and ordinary incident closure belong to FIN-03/FIN-04 (not installed). Only delivered orders are eligible here, and delivered orders have no polling to stop.
- Apply order (not done here): image that tolerates a NULL date, then the migration (rehearsal first), then a fresh dry-run V2 manifest, a one-order pilot, then small batches.
- Production has four applied migrations that are not in this tree (`shalom_historical_silent` x2, `customer_template_isolation`, `order_recipient_phone`); this migration touches none of their objects.
