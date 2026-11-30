# Logistics detection — Fase 3 · F3-01B

Engine on top of F3-01A. Migration: `supabase/migrations/20261209000000_logistics_incident_detection.sql` (depends on `20261208000000`).

**Status: not applied anywhere.** Behaviour is proven only by the `Migrations` workflow on a disposable PostgreSQL; do not rely on it before that is green.
**Nothing runs by itself:** no cron, trigger, route or notification. One explicit call: `run_logistics_detection(account, rule, limit)` (`service_role` only).

## Gates (all required, all off by default)

`logistics_mvp_enabled` · `logistics_incident_settings.enabled` · `detect_from` set · `logistics_incident_rules` row enabled · source enabled
(AUD-08: Shalom tracking; AUD-14: payments and `balance_trusted_since`).

## Rules

"Feasible" is technical. Every implemented condition still needs business approval before an account enables it.

| Code | Source | Detects | Condition gone when | False-positive risk | Depends on | State |
|---|---|---|---|---|---|---|
| AUD-01 | `order_documents` | voucher, OCR done, still no order, pending review | associated or reviewed | a person simply has not got to it yet; a run between OCR and auto-association | — | implemented |
| AUD-02 | matching result | — | — | the `ambiguous` reason is returned to the screen and never stored | persisting the reason | not implemented |
| AUD-03 | `order_documents` | `ocr_status='failed'`, pending review | OCR done / retrying, or reviewed | transient error that a retry fixes | — | implemented |
| AUD-04 | order fields | — | — | would invent required fields | D10 | not implemented |
| AUD-05 | order age | — | — | would invent a deadline | D09 | not implemented |
| AUD-06 | `order_logistics` | — | — | normal right after validation | D09 | not implemented |
| AUD-07 | 4 send ledgers | latest packaging / customer dispatch failed; voucher notice of the current guide failed; destination message failed with no retry | resent, superseded, no longer applicable | failure already solved by another channel | — | implemented |
| AUD-08 | `order_ui_status()` | `not_found` | good answer, corrected guide or tracking ended (a manual refresh or provider error does not count) | mistyped guide (that is the case to fix) | — | implemented |
| AUD-09 | `order_shipments` | — | — | would invent a staleness limit | D09 | not implemented |
| AUD-10 | `order_shipment_alerts` | — | — | existing alert fires ON day 15; the Phase 3 document says "more than 15 days" (day 16) | day 15/16 decision, D08 | not implemented |
| AUD-11 | payments | — | — | "uncertain payment" has no definition | definition | not implemented |
| AUD-12 | cancellations | — | — | no late-cancellation request exists yet | F3-03A, D05 | not implemented |
| AUD-13 | documents | — | — | duplicate files are explicitly allowed by an operator override | criterion, D17 | not implemented |
| AUD-14 | shipments / manual delivery + `order_financials` | delivered, `unpaid`/`partially_paid`, confirmed after the trust cutoff | paid | payment registered but not yet confirmed; collected at delivery and typed later | — | implemented |

AUD-15 is outside the catalogue (needs an external source). Cancelled orders are excluded from every rule.

## Resolution and recurrence

- The engine never resolves. `logistics_incident_detections.present = false` records that the condition is gone.
- Condition still present after a person resolved it: nothing happens.
- Condition gone and back, or a new instance (OCR attempt, send attempt, guide version): the same incident is reopened, with the previous resolution in its history.
- An active incident for the same cause (also one opened by a person) is linked, never duplicated.
- System history rows: nil user id, `actor_role = 'system'`.

## Open findings (pre-CI review, not changed: they need a functional decision)

- AUD-07 manual and system incidents can coexist: the system uses `cause_key` `packaging`, `customer:<kind>`, `shipment:<kind>`; a person may use any.
- A new instance on an ACTIVE incident adds no history and does not change its version, so a person can resolve it without having seen it.
- AUD-07 and AUD-03 record the condition as gone while a retry is in flight.
- AUD-03 still flags a failed upload when the order already has another validated voucher.
- AUD-07 takes the newest dispatch by creation time; a later retry of an older row is not considered.
- AUD-14 flags a delivered order whose payment is registered but not yet confirmed.

## Reads per run

The candidate query runs three times per run and reads the whole account history of that rule; `detect_from` and `limit` do not reduce it.
`order_shipment_messages` and `order_shipment_voucher_messages` have no index by account. Measure with `EXPLAIN (ANALYZE, BUFFERS)` on synthetic
volume before enabling any rule, and run with a caller-side `statement_timeout`.

## Limits

- A run evaluates every current condition of the account for that rule; `limit` bounds what it opens, not what it reads.
- A condition that disappears and returns between two runs without a new instance is not seen.
- Manual incidents use `cause_key = ''`; AUD-07 system incidents use one cause per source, so both can coexist for one order.
- A first detection opens a new incident even if a person had already resolved a manual one for that cause.
