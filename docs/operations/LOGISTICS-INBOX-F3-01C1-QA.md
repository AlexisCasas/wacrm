# Logistics inbox — F3-01C.1 · real integration QA

Tests only; no application, permission or migration change.

- Test: `src/lib/orders/incidents/inbox.qa.test.ts` (skipped unless a local stack and app are configured).
- Workflow: `.github/workflows/f3-inbox-integration.yml`.

**Status: not executed yet.**

## Environment

GitHub-hosted `ubuntu-24.04` → `supabase start` (CLI 2.113.0: PostgreSQL 17, PostgREST, Auth, gateway) on port 55321 → every migration from zero →
`next build` and the standalone server on 127.0.0.1:3000 → real sign-ins producing the session cookies → HTTP calls. Users and data come from
the repository helper `test-support/qa-env.ts` (two accounts). Local keys are masked and never printed; `supabase stop` and the runner end it.
Outbound network is not blocked; the exercised routes call nothing external and no detector or cron runs.

## Findings

### CSRF-1 — POST routes check neither origin nor content type

`POST /api/orders/incidents/[id]/actions` parses the body with `request.json()` whatever the `Content-Type`, and no route compares `Origin` or
`Sec-Fetch-Site`. The only barrier is the browser's `SameSite=Lax` on the session cookie.

- `SameSite=Lax` stops cross-**site** POSTs. It does not stop a page on the same site but another origin (a sibling subdomain, or a script injected
  there), which can send a `text/plain` form without preflight.
- Impact here: an incident action performed as the signed-in logistics user. It needs the incident id (a random UUID) and, except for adding
  evidence, its current version. No order, payment or shipment can change through this route.
- The same pattern is used by the existing order routes (not tested here).
- Proposed bounded fix (not applied): in this route, require `Content-Type: application/json` and reject a request whose `Origin` (or
  `Sec-Fetch-Site`) is not the application's own, before reading the body.

Found by reading the code; the test records the effective server behaviour. Browser enforcement of SameSite is not exercised.

### Session cookie flags

`@supabase/ssr` defaults: `SameSite=Lax`, `HttpOnly=false`, no `Secure` flag set by the application. Any script injection could read the session.
This is application-wide and predates Fase 3.

### Evidence rule is application-only

The database function accepts a reference from another order of the same account; the inbox API refuses it. Only `service_role` can call the
function, so a browser cannot bypass the API, but any future server path must apply the same rule.

### Orders before the PR #188 cut

This base has no cut. The inbox reads orders with the user's session, so it will keep showing old orders' customer names after #188; only the
"open order" link would fail. Whether the inbox must honour the cut is a business decision.
