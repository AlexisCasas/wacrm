# PERF-02 — Inbox request cancellation corrective (QA only)

Base release 0e0977d1 via PR #229 (33574321). Separate from SQL evidence PR #230 (0eb36063). No merge, migration, deployment or Shalom change.

## Evidence reviewed
PERF-01A: 110 focused tests PASS; observed next page attempted after abort with a mock transport.
PERF-01B: workflow 47233839258, jobs 144707613791 and 144707614196 PASS; CI 47233839100 PASS.
1B concurrent valid/ready index, 3600 writers without error, rollback and lock timeout PASS. Supervisor list median 1241.922 -> 40.774 ms; 5000-row update median 80.816 -> 90.683 ms (+12.2%), HOT delta 1548/15000 -> 0/15000.
1B+1C synthetic list/contact/message (ms): supervisor 1288.577/1119.427/835.930 -> 22.375/58.271/185.163; logistics 742.198/729.440/717.451 -> 36.611/47.819/22.194. All tested payload hashes and tenant checks equal, rollback PASS.
Logistics point read 1.622 -> 3.192 ms (no matching visible row; not actual Realtime); must verify visible-row and Realtime effect. No production latency claim.

## Corrective scope
Check cancellation before/after pagination, exact contact RPC, historical phone windows and broad fallback. Abort remaining sibling on failure while preserving original error and retry. Preserve debounce 300ms, one-character searches, phone/BSUID fallback, account/blocked/status/order filters, pagination and no stale results. No artificial search length restriction without functional approval.
Mock tests simulate late successful responses after abort and branch failure. They do not prove PostgreSQL cancellation.
Focus/visibility coalescing remains separate: no change to message read or reconnect semantics in this increment.

## SQL release gates
1B candidate verified, use exact nontransactional SQL in PR #230 with guard and controlled rollback; no active migration registered or applied in this PR. Do not combine with 1C on first production change. Monitor write latency, HOT/WAL, timeouts by route and query latency.
1C remains QA only pending role/flag/routing changes, write authorization, message access, actual Realtime and RPC checks, production API schema review, and rollback including helper cleanup. Do not deploy yet. Short terms and overlapping queries still require server-side measurement. 
