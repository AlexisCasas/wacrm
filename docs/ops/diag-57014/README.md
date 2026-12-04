# Annex: PostgREST 57014 diagnosis (PERF-01B)

Report: [`../DIAG-REST-57014-20261203.md`](../DIAG-REST-57014-20261203.md).
Base: production release `0e0977d17f5fab02041622feeccd3b3cf7e65c03`. Complements PERF-01A (PR #229).
**Nothing here has been applied to production.** No migration, workflow or application code is added to its live location.

## Contents

| Path | Environment | What |
|---|---|---|
| `sql/candidate-1b.sql` | proposal | exact 1B index SQL and rollback |
| `../../../scripts/qa/inbox-cpu/` | QA, synthetic | verbatim from `qa/inbox-cpu-20261202` @ `f0b3e689`: 1B/1C candidates, rollbacks, seed + benchmark (`run.sh`) |
| `../../../scripts/qa/inbox-cpu-1b/` | QA, synthetic | verbatim from `perf/inbox-cpu-1b-20261202` @ `51f2e6d6`: `apply.sh`, `retire.sh`, seed + traffic benchmark (`run.sh`) |
| `qa-sources/` | QA | inert copies of both workflows and of the 1B migration (outside `.github/` and `supabase/`) |
| `qa-results/inbox-cpu-46802157018/` | **QA, synthetic** | `run.log` and `EXPLAIN (ANALYZE, BUFFERS)` plans per variant and user |
| `qa-results/inbox-cpu-1b-46803013798/` | **QA, synthetic, FAILED run** | same, see warning below |
| `prod/EXPLAIN-20261203.txt` | **Production** | available plans, buffers, cardinality, timings |
| `sql/prod-readonly-measurements.sql` | **Production** | script that produced those plans |
| `sql/prod-query-texts.sql` | **Production** | involved query texts with `pg_stat_statements` figures (captured 2026-12-04) |
| `sql/prod-current-definitions.sql` | **Production** | current indexes, policies and functions |

Production log counts (from `supabase-rest`) are in sections 2.1 and 2.3 of the report. Raw logs are not published.

## QA (synthetic): median ms of the default list query, run 46802157018

| User | Base | 1B | 1C | 1B+1C |
|---|---|---|---|---|
| supervisor | 1267 | 42 | 609 | 22 |
| viewer_supervisor | 1501 | 49 | 716 | 25 |
| commercial | 1296 | 45 | 616 | 25 |
| logistics | 744 | 447 | 49 | 36 |
| norole | 728 | 738 | 5 | 10 |
| accountB | 373 | 40 | 184 | 21 |
| accountC | 2 | 2 | 1.5 | 1.5 |

Seed: 33,657 / 10,112 / 4 conversations, 1,751 routing rows. Same visible rows (count and id hash) in all variants.

## Warning: run 46803013798 says nothing about the index

`scripts/qa/inbox-cpu-1b/apply.sh` counts `create index concurrently` including the migration's comment lines and aborts. The index was never created, so every "after", "during build" and "with index" figure in that run was measured **without** it. The scripts are published unmodified.

## How to run (GitHub Actions or another disposable environment only)

Both `run.sh` seed synthetic data and need a disposable local database (`DB_URL`). To reuse the workflows, copy them from `qa-sources/` to `.github/workflows/` and the migration to `supabase/migrations/`, checking their paths and the release manifest. They were written against base `62973a82`, not `0e0977d1`; compatibility with this base has not been verified. Never run them on the production server.

## Not covered by any existing benchmark

Both search branches, `HEAD` counts, unread counter, `/messages`, `inbox_conversation_order_states`, `/contacts`, Realtime per-row policy cost with 1C, sustained HOT-update effect of 1B.
`inbox_conversations_by_order_state` and the phone search RPCs should be part of the comparison too.

## Differences between production and the synthetic seed

Production routing is 1,870 `logistics` + 1 `shared` (QA: 1,651 + 50); the flagged account has 35,443 conversations (QA: 33,657) and, by role, 4 supervisors and 3 logistics and no commercial users. About 916k messages and 1,903 confirmed orders exist in production; the first benchmark seeds neither.
