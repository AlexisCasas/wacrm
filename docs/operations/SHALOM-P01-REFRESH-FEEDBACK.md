# SHALOM-P01 — Refresh feedback (candidate)

Base: 50b7bbdd2318567f802752ae8d80f20bdeb83837, reported production reference in PR #323. Confirm live image before deployment. No migration, no new provider request, no cron/config/circuit change.

The existing refresh API returns HTTP 200 with queried and outcome. The UI previously ignored both and always showed success. The candidate distinguishes a valid answer (queried true/outcome ok), an accepted request without confirmed immediate execution (queried false), a non-ok result and an incomplete response. HTTP errors keep the existing error handling. Reload and shipment-change event are preserved; no automatic retry is added. A valid provider response does not guarantee a state transition.

QA: component regression tests for success, queued, timeout, rate limit, unknown status, missing guide, incomplete/malformed responses and existing HTTP errors. Require full CI and review before build/deploy. P02+ remain separate. No production changes authorized by this PR.

Production-preservation guard: the production translation `OrderShipments.refreshedToast` is kept unchanged; the valid-response message uses the new key `OrderShipments.refreshOkToast`. `supabase/release/f3-approved-edits.json` gains two entries, exactly the production lines P01 removes in `shalom-section.tsx` (3) and `shalom-ui.test.tsx` (1). The guard itself is untouched.
