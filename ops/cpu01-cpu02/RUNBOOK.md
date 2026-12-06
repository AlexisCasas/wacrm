# CPU-01 / CPU-02: deployment and rollback procedure (NOT executed)

Scope: only `public.inbox_conversation_order_states` (CPU-01) and the `conversations_select` policy plus schema `wacrm_rls_ctx` (CPU-02).
No containers, images, Caddy, Shalom or other modules are touched. Nothing here may be run without an explicit GO from the Product Owner.
All commands run as `postgres` inside the WACRM database container; no secrets are needed or printed.

## 0. Preconditions (all must hold, otherwise STOP)
1. Capacity: 15 minutes of read-only sampling (`scripts/qa/cpu-baseline/preflight-vps-readonly.sh --read-only` plus a per-30 s load/CPU/steal/connections series)
   with load average (1 min) never above 6 and mean below 3 on 4 vCPU, steal below 20 %, available RAM above 4 GB, no lock waits, no idle-in-transaction sessions.
2. Fresh logical backup of the affected objects and a database backup: REQUIRES separate authorization (the last one is stale). Not part of this task.
3. Installed version = the QA reference. Run the fingerprint (`scripts/qa/cpu-baseline/fingerprint.sql`, read-only) and compare the digests with
   `parity/reference-digests.tsv`: all categories except `extension_version` must be identical.
4. Installed definitions: `md5(btrim(regexp_replace(prosrc,'\s+',' ','g')))` of the RPC = `09c73b37c9e537deb6372163195d039a` and
   `conversations_select` = `(is_account_member(account_id) AND conversation_operational_access(account_id, id))`. (The migrations check this themselves and abort otherwise.)
5. Quiet window with few Inbox users; `ALTER POLICY` needs an exclusive table lock for a few milliseconds (2 s `lock_timeout`, it aborts instead of queueing).
6. All CI of the release PR green on the exact commit that will be applied (migrations QA, baseline, HTTP/PostgREST, WebSocket).

## 1. Apply (order: CPU-01, observe, then CPU-02)
```
docker exec -i supabase-db psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 < ops/cpu01-cpu02/migrations/20261226000001_cpu01_inbox_order_states_early_filter.sql
```
Verify: RPC md5 = `2b200f4dfd6a8d519318c6cb021a9147`; ACL and owner unchanged; `select * from inbox_conversation_order_states(...)` through the app returns the same orders.
Observe at least 15 minutes, then:
```
docker exec -i supabase-db psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 < ops/cpu01-cpu02/migrations/20261226000002_cpu02_conversations_select_cached_context.sql
```
If it fails with `lock timeout`, nothing changed: wait 10 s and retry, at most 5 times, then stop and report.

## 2. Checks after each step (read-only)
- Fingerprint digests: only `function` (step 1) or `policy` (step 2) change; function/relation privileges unchanged.
- `wacrm_rls_ctx`: 3 functions, owner postgres, SECURITY DEFINER, `search_path=public, pg_temp`, EXECUTE only for anon + authenticated (none for PUBLIC / service_role).
- Application health, PostgREST and Realtime logs (error counts, 401/403/5xx), `pg_stat_statements` for the RPC and conversation list (mean and max), load, connections.
- Functional smoke test with synthetic or the operators' own sessions only: Supervisor sees all chats, Commercial and Logistics only their stage, no-area users none.

## 3. Stop / revert criteria (any one)
- Any 5xx or PostgREST error rate above the pre-change level for 5 minutes; any unexpected 401/403 for a role that worked before.
- A user sees a chat they could not see before, or loses one they could see (functional test or report).
- RPC mean latency above its pre-change value for 10 minutes, or 1-minute load above 6 for 5 minutes, or lock waits above 10 s.
- Realtime events stop reaching an authorized role or reach an unauthorized one.

## 4. Rollback (independent; either one alone)
```
docker exec -i supabase-db psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 < ops/cpu01-cpu02/rollback/20261226000002_cpu02_rollback.sql   # CPU-02
docker exec -i supabase-db psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 < ops/cpu01-cpu02/rollback/20261226000001_cpu01_rollback.sql   # CPU-01
```
Rollback 02 restores the original policy and then removes the helpers; rollback 01 restores the exact previous function body. Both were proved in QA to return the
fingerprint and ACL listing to the original, alone and in either order. After rollback verify the md5 / policy text of section 0.4.

## 5. Not verified by QA
Production load behaviour and real percentage gains (QA timings are GitHub runner timings on synthetic data); lock hold time on the real table; Realtime under production connection counts.
