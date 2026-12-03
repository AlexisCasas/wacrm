# WACRM-SHALOM-H2 — Provider resilience (draft, NOT deployable)

Base: H1 PR #225, commit 2bb618eccc7995d0a8db6183212351a733d3b612, five workflows green; reference Inkaclick v23 c0faf08220e99b3a301afed30d9615a7b00318dd.

## Scope and current status

This first draft provides the provider classification, strict diagnostic allowlist, Retry-After parser and pure circuit policy with unit tests. **The policy is not yet wired to the poller or stored in PostgreSQL. Do not merge or deploy this draft.** The existing H1 switch stays OFF. No production configuration, database, cron or provider requests have been changed. H2 is one consolidated PR; complete remaining work in this same branch.

## Decisions

- Existing per-order leases, identifier_version, suspension, cancellation, notifications, delivery/finalization and order-level retry policy remain intact.
- One provider-wide admission gate for the HTTP provider, shared by scheduled and manual refresh, across WACRM processes and accounts. It is NOT a lock shared with Inkaclick Cloud: polling ownership must be proven before activation.
- Explicit 503 shalom_rate_limited and 429 are immediate rate events. 502/503/504, timeouts and invalid responses are systemic; open on three consecutive failures or earlier if Retry-After instructs it. 401/403/auth failure opens immediately for >=60 min. A 404/invalid guide remains order-specific.
- Separate rate cooldown (1/2/5/10/15 minutes) from prolonged outages (5/10/20/40/60 minutes). Always wait at least Retry-After, not capped at 900 seconds. An unrepresentable duration is blocked pending human review, not truncated.
- Probe 1, recovery 3/5/10, capped at configured batch size and wall-clock budget. Only complete successfully persisted scheduled batches advance; neutral results, empty batches, manual refresh and persistence failures never advance.
- Preserve HTTP status and allowlisted provider code/request_id in safe structured diagnostics; never log response text, URL, identifiers or secrets.
- H1 business decision (paid + delivered finalizes even if packing incomplete) remains unchanged and pending confirmation before activation.

## Remaining implementation (required before approval)

1. Generate migration using the repository's migration workflow and Supabase CLI, respecting reserved versions and immutable H1 checksum; register in patch_migrations with SHA256. Add a singleton provider circuit table with RLS and service-role-only RPCs, explicit grants, constrained state, fence/owner token, lease expiry, and persisted next probe. Atomic acquisition must return bounded budget or deny; no read-then-write race. A stale owner cannot write/release another owner's state. If missing/malformed or write/lease error, fail closed. Expired lease must enter conservative open/probe, never restart normal admission blindly. No provider secret stored. SQL tests must prove permissions and contention.
2. Wire the same gate into runShalomTick and pollOrderNow before claiming or calling provider. Respect existing credentials breaker and kill switches. Persist outcome after every provider attempt; only a successfully applied poll counts as recovery success. On record_failed, RPC failure or lost fencing, stop and release all unused claims with checked errors. Preserve provider cooldown even if the poll write fails; if unable to persist it, leave lease unreleased and recover conservatively. Keep independent DB-only alerts/retention and existing message gates; don't send notices derived from unpersisted answers. Never change terminal or suspended shipment semantics. Make manual refresh unable to bypass open/recovery; it cannot consume the single probe or advance stages.
3. Remove artificial max from rateLimitPauseSeconds in actual scheduling path. Ensure per-order due calculation is representable or fails closed. Keep old order backoff at least as long as provider Retry-After. Document old max as compatibility only, not a provider ceiling. Update tests rather than weaken them.
4. Enforce wall-clock budget under 130s HTTP cron deadline and 140s wrapper, with margin for DB/message processing; cap claims and requests by remaining time and lease. If configuration cannot safely fit even one request, fail closed with explicit health reason. No sleep for long waits. Do not increase actual VPS cron rate or batch size yet. Use mock clocks and local DB.
5. Add health fields for mode, reason, failures, next allowed probe, recovery stage, last safe HTTP/code/request ID and infrastructure errors. No PII. Ensure operational visibility distinguishes 0 claims due to pause vs empty backlog.
6. Integration tests: simultaneous cron/manual/hosts; restart during open/recovery; fenced stale owner; expired lease; 503 rate and 429 including long Retry-After; ordinary 5xx; 404 neutral; 401/403; partial/empty batch; long/invalid delay; lost DB writes; release unused claims; no duplicate messages; global/account disabled; suspended/terminal excluded; config/time budget; sanitized diagnostics. Adapt local fixtures to reset circuit between independent scenarios and maintain historical clocks. Run full CI, Migrations, H1 integration, Voucher Drafts and Order Cancel UI; add H2 real-stack QA with no live Shalom or Meta. Update this document with exact evidence, migration checksum, rollback (turn tracking off before app rollback, preserve rows; no destructive rollback), unresolved ownership and activation steps.

## Operational gate

No deployment, real historical reconciliation, change to VPS, actual API calls or WhatsApp until full H2 PASS and H3/H4 authorization. The current branch has no migration because the editing environment lacks Supabase CLI and cannot run a disposable database; complete that work in an isolated development copy or CI, not production. Maintain the approved H1 source unchanged.
