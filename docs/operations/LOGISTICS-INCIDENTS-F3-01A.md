# Logistics incidents — Fase 3 · F3-01A

Data model and management functions only. No detection rules (F3-01B), no screen or API route (F3-01C), no cron, no notification, no message.
Migration: `supabase/migrations/20261208000000_logistics_incidents.sql`. Base: `086d311e58b26478667a07be1a56d68a89953baf`.

**Status: not applied anywhere.** Behaviour is proven only by the `Migrations` workflow (disposable PostgreSQL); do not apply before it is green.

## Contract

All functions are `SECURITY DEFINER`, executable by `service_role` only. The backend passes account and actor from the session; the database
re-validates them. Authorization and shape errors raise (`42501`, `22023`); business refusals return `{"ok": false, "reason": ...}` and write nothing.
Every call needs a `request_key`: repeating it replays; reusing it with other parameters or another actor raises `request_key_conflict`.

| Function | Transition | Logistics | Supervisor |
|---|---|---|---|
| `create_logistics_incident` | → detected | yes | yes |
| `assign_logistics_incident` | detected → in_progress, reassign | takes a free one, for itself | anyone |
| `resolve_logistics_incident` | in_progress → resolved (text required) | own | any |
| `reopen_logistics_incident` | resolved → detected (reason and evidence required) | yes | yes |
| `add_logistics_incident_evidence` | active incidents only | yes | yes |

Commercial, no area, viewers and other accounts: no read, no write.

## Decisions taken here, pending business validation (D09, D10, D17)

- The permission table above.
- Resolving requires going through "En gestión" first.
- Reopening returns to "Detectada" without assignee; the previous resolution stays in the history.
- Default priority and area per AUD code are provisional.
- Orders and documents are referenced without foreign key, so incidents neither block nor follow the deletion of an order.

## Switch

`logistics_incident_settings.enabled` (default `FALSE`, no row created) plus `order_integration_settings.logistics_mvp_enabled`.
`detect_from` is stored for F3-01B and not enforced yet. Disabling hides the incidents and keeps them.

## Before applying to production (separate authorization)

- Verify which database role must run it: the functions are owned by `postgres`, and some logistics migrations needed `supabase_admin`.
- Production has no `schema_migrations`: record the `.applied` file by hand, one migration per record.
- Rollback while unused: leave the objects in place with the switch off (nothing reads them). Dropping them destroys history.
