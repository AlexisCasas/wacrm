# Logistics inbox — F3-01C.1 · real integration QA

Integration tests, their CI workflow and one bounded fix (CSRF-1). No permission or migration change.

- Test: `src/lib/orders/incidents/inbox.qa.test.ts` (skipped unless a local stack and app are configured).
- Workflow: `.github/workflows/f3-inbox-integration.yml`.

**Status: not executed yet.**

## Environment

GitHub-hosted `ubuntu-24.04` → `supabase start` (CLI 2.113.0: PostgreSQL 17, PostgREST, Auth, gateway) on port 55321 → every migration from zero →
`next build` and the standalone server on 127.0.0.1:3000 → real sign-ins producing the session cookies → HTTP calls. Users and data come from
the repository helper `test-support/qa-env.ts` (two accounts). Local keys are masked and never printed; `supabase stop` and the runner end it.
Outbound network is not blocked; the exercised routes call nothing external and no detector or cron runs.

## Findings

### CSRF-1 — fixed in this increment, effective behaviour pending CI

`POST /api/orders/incidents/[id]/actions` parsed the body whatever the `Content-Type` and compared no `Origin`; only `SameSite=Lax` stood in the
way, which does not stop another origin of the same site. Impact: an incident action performed as the signed-in logistics user (incident id and,
except for evidence, its version required). No order, payment or shipment can change through this route.

**Policy** (`src/lib/orders/incidents/same-origin.ts`, applied before the session is read):

| Request | Answer |
|---|---|
| no usable `NEXT_PUBLIC_SITE_URL` at runtime | 403 `origin_not_configured` |
| `Origin` absent, `null` or not exactly the site's origin | 403 `cross_origin_refused` |
| `Sec-Fetch-Site` present and not `same-origin` | 403 `cross_origin_refused` |
| `Sec-Fetch-Site` absent, everything else right | accepted |
| `Content-Type` not `application/json` (parameters allowed) | 415 `json_required` |

`Host`, `X-Forwarded-Host` and `Referer` are never consulted. Consequences: actions work only from the configured public address (an alias, an IP
or a preview address is refused), a non-browser client must send `Origin`, and local development needs `NEXT_PUBLIC_SITE_URL`.

**Not covered:** the other state-changing routes of the application (existing order routes included) keep the old behaviour; a script injected in
the application's own origin passes any origin check.

### Session cookie flags

`@supabase/ssr` defaults: `SameSite=Lax`, `HttpOnly=false`, no `Secure` flag set by the application. Any script injection could read the session.
This is application-wide and predates Fase 3.

### Evidence rule is application-only

The database function accepts a reference from another order of the same account; the inbox API refuses it. Only `service_role` can call the
function, so a browser cannot bypass the API, but any future server path must apply the same rule.

### Orders before the PR #188 cut

This base has no cut. The inbox reads orders with the user's session, so it will keep showing old orders' customer names after #188; only the
"open order" link would fail. Whether the inbox must honour the cut is a business decision.
