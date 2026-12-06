# WACRM — CPU-01 / CPU-02: security, rollback and VPS preflight

Date: 2026-12-06. Branch QA only. **Release decision: NO-GO until the live read-only preflight, formal SQL review, and user authorization.**

## Evidence checked

PR #294 commit `37aceba54737c6e759e1d8f20ee844c4c7f47efc`, all completed successful:
- CI: https://github.com/AlexisCasas/wacrm/actions/runs/47620069960
- Disposable SQL baseline: https://github.com/AlexisCasas/wacrm/actions/runs/47620069936
- HTTP/PostgREST: https://github.com/AlexisCasas/wacrm/actions/runs/47620069995
- Realtime WebSocket: https://github.com/AlexisCasas/wacrm/actions/runs/47620069971

Experiments source:
- `scripts/qa/cpu-baseline/cpu01/early-filter.sql`
- `scripts/qa/cpu-baseline/cpu02/context.sql`
- `scripts/qa/cpu-baseline/cpu02/select-variant.sql`
- Effective baseline routing: `supabase/migrations/20261204000002_conversation_routing.sql`
- Baseline RLS policy: `supabase/migrations/20261204000001_conversation_handoff_rls.sql`

## Security audit — preliminary

1. **CPU-01:** experimental `cpu01_qa.inbox_conversation_order_states` is SQL STABLE, default SECURITY INVOKER, execute granted only to `authenticated` inside a private QA schema. Its `p_account_id` is an input, not an authority; existing RLS and `order_logistics_access` must continue to reject foreign accounts. The variant uses an early `oc.contact_id` filter. The tested source body is pinned to the effective 20261207000002 order-state rule; verify the actual live function's OID/signature/body/owner/grants BEFORE preparing any production replacement. The experiment intentionally does **not** replace the public RPC.
2. **CPU-02:** experimental `conversations_select` compares each row's account to `caller_account()` and branches on `caller_mode()`. Both are STABLE SECURITY DEFINER SQL functions deriving the caller from `auth.uid()`; `stage_visible(account,conversation)` also derives caller identity internally and checks account membership. No function takes a client-supplied role, user ID or JSON authority. One-profile-per-user invariant is currently provided by `profiles.user_id UNIQUE`; verify against actual installed schema and hidden multi-account membership changes.
3. **Security-definer requirements:** review exact owner, `prosecdef`, `provolatile`, search_path, EXECUTE grants to PUBLIC/anon/authenticated/service_role, role privilege inheritance, schema CREATE privileges, RLS on all dependent tables and extension functions. Current QA helpers use `SET search_path = public, pg_temp` and unqualified references to `profiles` and `order_integration_settings`; security review should prefer fully qualified references and a minimal trusted search_path to prevent object shadowing. Do **not** promote the QA SQL without that review.
4. **Anon access:** policy invocation by anon requires narrowly scoped helper EXECUTE to return no rows (not permission denied). Check direct calls by anon only return NULL/none/false, and by authenticated users cannot disclose another account. Do not grant select on underlying private tables to fix helper errors.
5. **Scope:** CPU-02 candidate changes only `conversations_select`; UPDATE, DELETE, INSERT, messages, reactions and Realtime policy expressions must remain unchanged. Re-evaluate policy dependency effects and transaction/lock impact in actual installation. Published QA confirms functional parities on synthetic accounts, not mathematical proof over all schemas/data.
6. **Operational finding:** CPU-01 and CPU-02 are **not production migration files**. Before release, prepare narrowly scoped idempotent SQL applied on a disposable schema clone and approved independently, with exact object inventory and checksum. Reject unexpected diff/DDL, broad grants, and any Shalom/Caddy/Inbox business logic changes.

## Rollback design (NOT an execution plan)

**Golden rule:** capture the exact live installed definition, signature, owner and grants before release. Restore EXACTLY those definitions; do not rely solely on a historical migration if production drifted.

- Preflight capture: `pg_get_functiondef()`, `pg_get_expr(pg_policy.polqual, pg_policy.polrelid)`, `pg_get_userbyid(proowner)`, `pg_get_function_identity_arguments()`, `pg_get_function_result()`, `provolatile`, `prosecdef`, `proconfig`, `pg_get_functiondef` SHA-256; role grants, policy `roles`, `cmd`, `permissive`, schema ownership, extension versions. Store encrypted in a controlled operator vault, **not in a public Actions artifact**.
- CPU-02 rollback target from current baseline migrations: `ALTER POLICY conversations_select ON public.conversations USING (public.is_account_member(account_id) AND public.conversation_operational_access(account_id,id));`. **Only use after matching exact live expression** (object qualifiers/aliases can differ). Execute in controlled short transaction with `lock_timeout`, `statement_timeout`; do not run until capacity and lock gate satisfied.
- CPU-01 rollback target: restore the complete original `public.inbox_conversation_order_states(uuid,uuid[])` definition, owner, function volatility/security and GRANTs, from the captured real function. Do not drop/recreate dependent objects while users are active. The exact rollback SQL cannot be safely finalized without the live snapshot.
- Post-rollback checks: no new 403, no cross-account leakage, existing RLS matrices, HTTP/Realtime handoff, original RPC results, DB readiness, and runtime health; rollback on any discrepancy. Deleting QA helper schema is only safe after restoring the policy and verifying no remaining dependencies.
- No automatic rollback/prod deployment is executed or authorized by this document.

## Read-only VPS capacity gate

**Not performed from this conversation:** no SSH session or direct access to VPS is available. Do not claim actual CPU %, RSS, DB p95 or Postgres pressure.

Collect 15+ minutes across representative traffic, avoiding client PII and secrets:
1. Host: UTC timestamp, `uptime`, `/proc/loadavg`, `free -m`, `vmstat 1 5`, `df -h`, CPU count `nproc`, and memory/swap pressure. Compare load average with vCPU count and observe iowait and run queue. For a high-risk shared host, use user-defined load gate (historically <6 sustained for 15 minutes) but do not treat it as sufficient if only 4 vCPU.
2. Containers (read-only): `docker ps --format ...`, `docker stats --no-stream` for approved running WACRM and Supabase containers; record CPU%, MemUsage/Limit, PIDs, restarts, health. Do not run `docker compose up`, restart, images pull, prune, migrations or any QA container on production.
3. Database metadata (only via authorized read-only query interface): `select version()`, `show max_connections`, `select state, count(*) from pg_stat_activity group by 1`, `select wait_event_type, wait_event, count(*) from pg_stat_activity group by 1,2`, `select datname, numbackends, xact_commit, xact_rollback, blks_hit, blks_read from pg_stat_database where datname=current_database()`, indexes validity/catalog, live installed function/policy fingerprints. Avoid query text/parameters/row-level PII and any `EXPLAIN ANALYZE` that executes work on production.
4. Query p50/p95: only if sanctioned existing aggregate observability (e.g. pg_stat_statements cumulative stats) provides safe aggregation. Do not claim precise per-endpoint p95 from cumulative `mean_exec_time` alone. Sample with preapproved low-overhead read-only traces if available.
5. Optional compare in production: never install the QA SQL to benchmark; compare approved historical **aggregated** dashboard/slow-query statistics before and after ONLY following a separately authorized release.

### Capacity decision gate

**NO-GO if** host/DB under sustained pressure, lock waits, unhealthy containers, high memory/swap/iowait, unexpected schema drift, missing backup/restore approval as required by operator policy, missing rollback artifact, or evidence of permissions regression. A good synthetic result and green GitHub Actions do not override these gates.

## Deployment preparation (not deployed)

1. Authorized operator supplies a sanitized **read-only** VPS report and catalogs **privately**, never access keys/passwords.
2. Independently approve final SQL/locks/rollbacks/privileges and production parity against captured live SQL.
3. Re-run disposable CI with exact final release candidate and tests; verify no changes outside CPU-01 and CPU-02.
4. Review change window and explicit GO/NO-GO; no automatic production step, no merge, no Shalom/Caddy changes.
