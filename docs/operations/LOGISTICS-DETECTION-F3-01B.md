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
| AUD-02 | matching result | voucher left pending because several orders match | a person associates it (`aud02-resolve.ts`) | — | — | outside the engine (recorded by the bulk upload) |
| AUD-03 | `order_documents` | `ocr_status='failed'`, pending review | OCR done / retrying, or reviewed | transient error that a retry fixes | — | implemented |
| AUD-04 | order fields | — | — | would invent required fields | D10 | prepared, off (see below) |
| AUD-05 | order age | — | — | would invent a deadline | D09 | prepared, off (see below) |
| AUD-06 | `order_logistics` | — | — | normal right after validation | D09 | prepared, off (see below) |
| AUD-07 | 4 send ledgers | latest packaging / customer dispatch failed; voucher notice of the current guide failed; destination message failed with no retry | resent, superseded, no longer applicable | failure already solved by another channel | — | implemented |
| AUD-08 | `order_ui_status()` | `not_found` | good answer, corrected guide or tracking ended (a manual refresh or provider error does not count) | mistyped guide (that is the case to fix) | — | implemented |
| AUD-09 | `order_shipments` | — | — | would invent a staleness limit | D09 | prepared, off (see below) |
| AUD-10 | Shalom arrival date | — | — | — | D08 | outside the engine (F3-02A) |
| AUD-11 | payments | — | — | "uncertain payment" has no definition | definition | prepared, off (see below) |
| AUD-12 | late-cancellation requests | — | — | — | D05 for the final decision | outside the engine (F3-03A) |
| AUD-13 | documents | — | — | duplicate files are explicitly allowed by an operator override | criterion, D17 | prepared, off (see below) |
| AUD-14 | shipments / manual delivery + `order_financials` | delivered, `unpaid`/`partially_paid`, confirmed after the trust cutoff | paid | payment registered but not yet confirmed; collected at delivery and typed later | — | implemented |

AUD-15 is outside the catalogue (needs an external source). Cancelled orders are excluded from every rule.

## Rules waiting for a decision (`20270105000000`)

Prepared, **off**, not accepted. Separate table (`logistics_policy_rules`) and runner (`run_logistics_policy_detection`); the five rules above
are untouched. Enabling needs the rule's criterion (`threshold_hours`, `required_from` or `signals`) plus `approved_by_name` and
`approval_reference`; every incident records that reference. Conditions and pending decisions: compliance matrix.

- Same incident lifecycle: never resolves, links an active incident of the same cause, reopens only after the condition went away.
- AUD-05/06/11: "gone" means the situation no longer exists; changing a deadline clears nothing. AUD-09: "gone" is a fresh answer.
- Cause keys: AUD-04 the field, AUD-11 the payment, AUD-13 the signal. A manual incident (`cause_key = ''`) can coexist, as with AUD-07.
- Extra refusal `source_unavailable`: AUD-09 while the Shalom circuit is not `normal`.
- `packaging_mode` and `order_admin_closures` exist only on the production line; both are read when present.
- AUD-04 on order fields never clears by itself: a confirmed order is immutable.
- Before applying: confirm that the function owner can read every source table, including `shalom_provider_circuit` (not checked).
- Read cost is not measured. Each run reads every current situation of the account; AUD-05 and AUD-04 grow with order history.

## Configuring, simulating and running the six rules (`20270106000000`)

**Screen** `/logistics-audit/rules` and `/api/orders/incidents/policy-rules`: owner or admin of the account who is also in a logistics or
supervisor area, with the audit switched on. `set_logistics_policy_rule` re-validates that inside the database, refuses activation without
criterion, approver and reference, and refuses a stale version. Every change is kept in `logistics_policy_rule_history`.

**Simulation** `simulate_logistics_policy_detection` (STABLE: it cannot write) answers what a run would create, reopen, link and clear with
a proposed criterion, plus up to 20 example orders and what would stop a real run today. The SQL test compares it with a real run.

**Periodic runner** `GET /api/orders/incidents/policy-runner` with header `x-cron-secret`. Nothing schedules it. Three switches, all off:

1. server variable `LOGISTICS_POLICY_RUNNER_ENABLED=true`;
2. a row in `logistics_policy_runner_accounts` with `enabled` (no screen or route writes it);
3. the rule itself, with its approved criterion (plus the account gates above: audit on and `detect_from`).

Limits per tick: 20 rule runs, 40 s to start them. Per run: `per_rule_limit` (100, max 500) and a minimum interval (60 min). One
transaction per rule and account; a run that is already going is skipped, not queued. A failure undoes its writes and is retried after
5, 10, 20… minutes up to 24 h. `logistics_policy_runs` keeps only runs that changed something or failed, for 90 days.
These numbers are technical limits, not business deadlines.

**Timeouts.** The functions declare `statement_timeout = '20s'` and `lock_timeout = '3s'`; the application also aborts the request after
25 s. PostgreSQL does not apply a function's `statement_timeout` to the statement already running: it takes effect only if PostgREST
hoists it (v12+). **Not verified against the production PostgREST version.**

## Measured cost (disposable database, GitHub runner, 8 December 2026)

20 000 orders in the account and 20 000 in another one (workflow `f3-policy-performance`).

| Rule | Simulation | First run (opens 500) | Run with nothing new |
|---|---|---|---|
| AUD-04 | 354 ms | 789 ms | 457 ms |
| AUD-05 | 274 ms | 795 ms | 385 ms |
| AUD-06 | 321 ms | 1325 ms | 579 ms |
| AUD-09 | 276 ms | 1028 ms | 416 ms |
| AUD-11 | 106 ms | 679 ms | 146 ms |
| AUD-13 | 291 ms | 487 ms | 293 ms |

- No missing index was found at this volume: the large tables are reached by their account indexes.
- The time goes mostly into `logistics_policy_order_out`, a function called once per candidate order.
- AUD-04/05 read the whole order history of the account on every run: cost grows with it.
- Growth: one incident, one event and one evidence row per situation (here 32 158 of each: ledger 45 MB before the daily-refresh change,
  events 14 MB, evidence 8.5 MB). **A first activation with a long backlog opens all of it**: choose `detect_from` carefully.
- AUD-09 can reopen repeatedly for a guide that alternates between fresh and stale if the deadline is close to the real polling interval.
- Figures come from synthetic data on a different machine: they are an order of magnitude, not a production prediction.

## Resolution and recurrence

- The engine never resolves. `logistics_incident_detections.present = false` records that the condition is gone. (AUD-02 is not an engine rule: the person's own association resolves it.)
- Condition still present after a person resolved it: nothing happens.
- Condition gone and back, or a new instance (OCR attempt, send attempt, guide version): the same incident is reopened, with the previous resolution in its history.
- An active incident for the same cause (also one opened by a person) is linked, never duplicated.
- System history rows: nil user id, `actor_role = 'system'`.

## F3-01B.1 hardening (`20261210000000`)

| Finding | Change |
|---|---|
| AUD-01 could flag a voucher between OCR and association | waits `OCR_STALE_SECONDS` (120 s) after the OCR claim; a technical window, not a business deadline |
| Reprocessing, OCR retry, send retry, `uncertain` or refresh recorded the condition as gone | "in progress" is not "solved" |
| AUD-03 flagged a failure already solved | excluded when a voucher of the order was validated after the upload |
| AUD-07 took the newest row, not the newest activity | latest activity |
| A new instance on an open incident left no history, and a concurrent resolution swallowed it | `evidence_added` event, version bump, row lock |
| Reopenings did not say why | `trigger`, previous fingerprint, `cleared_at` |
| Conditions read three times per run; failed rows not indexed by account | one read; partial indexes. **Effect not measured until CI prints the plans** |

## Decisions pending (current behaviour kept)

- **AUD-07 manual vs automatic.** A manual incident under another `cause_key` coexists with the system one. Options: (a) the engine treats any active
  manual AUD-07 incident of the order as covering all causes (can hide a second, different failure); (b) the creation path offers only the system's
  cause keys (needs the F3-01C screen); (c) keep both and let a person close one.
- **AUD-14 with an unconfirmed payment.** Options: (a) keep flagging (balance = confirmed payments, as everywhere else); (b) skip while a `recorded`
  payment covers the balance (hides unconfirmed money); (c) keep and mention it in the evidence.
- Business approval of every rule, and of reopening by the system.

## Reads per run

One evaluation per run. It still reads every current problem row of the account (needed to know what is gone); `detect_from` and `limit` bound
what is opened, not what is read. AUD-14 grows with delivered, unpaid history. Run with a caller-side `statement_timeout`.
`CREATE INDEX` blocks writes on its table while it builds: plan the production apply.

## Limits

- A run evaluates every current condition of the account for that rule; `limit` bounds what it opens, not what it reads.
- A condition that disappears and returns between two runs without a new instance is not seen.
- Manual incidents use `cause_key = ''`; AUD-07 system incidents use one cause per source, so both can coexist for one order.
- A first detection opens a new incident even if a person had already resolved a manual one for that cause.
