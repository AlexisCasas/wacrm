# Fase 3 — Preservation-first QA integration gate (planning only)

Status: **PLANNING / STOP**. This file is documentation only. It does not approve a deployment, migration, merge, service restart, feature activation, or a production write.

## Identity and scope

- **Provisional base, NOT VPS-verified:** `1719cfd049fd291b811bae5c92944b02276c3c94` (last reported WACRM production image for orders UI). This branch starts from that exact commit.
- **F3 source, frozen:** `e0eb66cb68448714a4437f2a8a902b76019e8542`, PR #224, draft, latest 3 checks SUCCESS (CI, RLS/Auth inbox, Chromium with synthetic actors). This does not prove release compatibility.
- GitHub comparison of the two SHAs: **diverged**; 16 commits exclusive to the orders-UI line, 77 exclusive to F3. Do not replace a live image with F3 source directly.
- **User requirement:** only add authorized F3 improvements; preserve existing WACRM production behaviour, orders, chats, payment records, vouchers, Shalom flows, and other services. For the F3 screens, Logistics and Supervisor must have authorized account-scoped access; do not broaden existing account-role restrictions silently.
- **No F3 changes are ported by this planning branch.** There are no schema, application, workflow, or settings changes here.

## Gate 0 — F3-00 read-only audit of the VPS (mandatory before implementation)

Obtain real observations through an authorized VPS session, without displaying secrets or customer data and without modifying any resources.

1. Identify WACRM live container/image/revision, readiness, uptime and running applications; distinguish WACRM, other stacks and Dentalpin. Confirm whether reported `1719cfd0` remains live.
2. Inventory *existing* QA environments, versions, storage, isolation, network/ports and DB bindings at a metadata-only level; do not start stopped stacks just to inspect them. Historical `parity-qa` reportedly held real data and must not be reused.
3. Prove QA databases, Auth, volumes, session storage and networks are isolated from production. An unknown or ambiguous endpoint is **STOP**.
4. Check load, CPU, RAM, disk/inodes and database connection headroom without changing anything; agree measurable acceptance thresholds before proposing a new stack.
5. Verify QA schema/migration compatibility with F3. No migrations in this read-only gate.
6. Establish synthetic-only fixture policy; no real contact, chat, order or voucher records in QA.

Deliver a per-gate PASS/FAIL/NOT VERIFIED table with observation timestamps in Lima and non-sensitive evidence. **An unverified gate blocks promotion.**

## Gate 1 — Preserve the exact *current* production tree

If F3-00 confirms `1719cfd0`, use that exact base; otherwise update the plan and recreate a new isolated candidate from the actual image/source tree, not main or an assumed branch. No changes to production, its image, database, or deployment configuration.

Preserve at minimum:
- Confirmados paper-bin / list-only exclusion (without cancelling or deleting orders); API `/api/orders/confirmed/[orderId]/exclusion`.
- Statuses and filters: confirmed by default, Procesado only with validated voucher **and** sent `voucher_pedido_validado` for that order/voucher; `En origen` alone is insufficient.
- Existing Inbox, payment collection, shipping Shalom, packing and vouchers, user conversations, notification behaviour and document upload.
- Any later production fixes absent from the provisional SHA.

## Gate 2 — Reconcile F3 dependencies, do not blanket-merge

Review source F3 PRs #189–#224 and the master planning document in #187. Classify every changed existing file as: `additive`, `intentional behaviour change (separate approval)`, or `regression risk`.

**Known overlapping files from GitHub three-way comparison against `62973a82`:**
- `messages/es.json`
- `messages/en.json`
- `supabase/release/migration-manifest.json`

These three overlap in Git history, but **limited textual overlap does not prove safe integration**.

**Preserve the reported production migrations**:
- `20261207000001_confirmed_order_list_exclusions.sql`
- `20261207000002_processed_requires_voucher_notice.sql`

F3 adds the `20261208000000` through `20261218000000` migration series, which must be reconciled and tested in order **on a disposable isolated DB only**. Manifest identifiers/checksums and dependency order must be verified; do not run against the VPS during planning.

**Existing business paths modified in the F3 stack require explicit regression/approval**:
- `src/lib/orders/logistics/packaging.ts`: cancelled order while packaging template is being sent.
- `src/lib/orders/logistics/review.ts`: `order_cancelled` response mapping.
- `src/app/(dashboard)/notifications/page.tsx`: new advisor notice type.
- `src/app/(dashboard)/dashboard-shell.tsx`, `src/components/layout/sidebar.tsx`, `header.tsx`: global layout/nav effects.

Do not silently ship these changes as 'only new screens'. Separate or gate those touching existing flows if behaviour differs from user-approved scope.

## Gate 3 — Access and business restrictions

- A session with matching account and `operational_role=logistics|supervisor` is necessary. Current F3 code also requires account role `agent+` and per-account feature switches. **Open product question:** does 'any Logistics or Supervisor user' include account-role `viewer`? Keep existing server-side denial until explicitly decided.
- Verify all four F3 screens and their underlying routes, direct URL access, and RLS isolation for users from other accounts.
- Commercial and unrelated roles must not gain access.
- Approval/cancellation, inventory reservation, product resale, D+16 messages, triggers, cron and external Shalom calls must stay disabled or absent unless separately authorized.
- Keyler decisions D03/D04/D05/D13 and the rest of pending decision register are not implemented by a screen passing QA.

## Gate 4 — Evidence before an isolated QA candidate

On a **new** candidate SHA (not PR #224's previous SHA), separately verify:

1. Lint, typecheck, unit and contract tests.
2. Full migration replay against disposable PostgreSQL, including the two existing orders-UI migrations, F3 migrations, dependencies and rollback compatibility assessment.
3. Account-scoped real PostgREST/RLS/Auth tests with logistics, supervisor, commercial, viewer and foreign-account users.
4. Browser desktop/mobile of four F3 screens **and** existing Confirmados, Inbox, order detail, vouchers, packaging, notifications; only synthetic data.
5. Security and regression of Confirmados exclusion, status, voucher sent condition, at-origin, notifications and API refusal paths; no production customer data.
6. Capacity assessment and deployment/rollback preparation, separate explicit user authorization.

## Decision

**NO-GO** to installing F3 into VPS QA until Gate 0 proves safe isolation and Gate 2 produces a minimal compatibility candidate. **NO-GO** production until all integration tests and user-approved business constraints are met.

Evidence: PR #187 master plan, PR #199 last reported orders-UI revision, PRs #212/#221/#224 F3 stack and QA, and GitHub commit comparison. None of these proves the currently running VPS state.

This file is an executable *review checklist*, not a deployment instruction. No code has been changed here.
