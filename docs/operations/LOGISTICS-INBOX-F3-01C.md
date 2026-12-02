# Logistics audit inbox — Fase 3 · F3-01C

Screen `/logistics-audit` on top of F3-01A/B. No migration, no detector run, no message, no change to orders, payments, vouchers or shipments.

**Hidden by default.** It needs `logistics_mvp_enabled`, `logistics_incident_settings.enabled` (default off; no screen turns it on) and a member
with operational area `logistics` or `supervisor` and account role agent+. It does not need any detection rule.

## Security

- Reads use the caller's own Supabase client: row-level security decides.
- Writes go through `POST /api/orders/incidents/[id]/actions`, which calls the F3-01A functions with the service role. Account and actor come from
  the session; the database re-validates role, transition and version.
- Evidence is stricter in the application than in the database: a reference must belong to the incident's own order (or be its voucher) and be
  readable by the caller. The database only checks the account. `message` evidence is not offered.

## Endpoints

| Method and path | Purpose |
|---|---|
| `GET /api/orders/incidents/access` | show or hide the menu entry |
| `GET /api/orders/incidents` | list: `status`, `type`, `priority`, `assignee`, `q` (order / voucher reference), `limit` ≤ 50, `cursor` |
| `GET /api/orders/incidents/assignees` | logistics and supervisor members (names only) |
| `GET /api/orders/incidents/[id]` | detail, order summary (no DNI, no phone), evidence, history (newest 200) |
| `POST /api/orders/incidents/[id]/actions` | `take`, `assign`, `resolve`, `reopen`, `evidence`; 60 per minute per user |

## Limits and open points

- There is no screen to create an incident by hand (not in the F3-01C scope).
- Evidence: notes and existing order documents. No file upload.
- The list queries have not run against a real PostgREST; the tests use a recording fake.
- No index by `(account_id, detected_at)` for the unfiltered list: measure before large volumes.
- "Open order" links to Pedidos confirmados, which pages until it finds the order; with the PR #188 cutoff an older order will not open there.
- `ko` has no order screens; texts exist in `es` and `en`.
