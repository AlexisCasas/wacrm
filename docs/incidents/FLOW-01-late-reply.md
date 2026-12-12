# FLOW-01 — Button / list taps after the 24 h expiry

## Problem
A run waiting on a menu is closed by the sweep after 24 h (`timed_out` / `stale_sweep`). A later tap found no run and was ignored silently.

## Fix
`src/lib/flows/late-reply.ts`. Only when there is no active run and no entry flow matches, a tap is matched, through `context.id`, to the expired run that sent that message. A new run starts at the node the option leads to. The 24 h expiry is unchanged. No age limit. No migration.

**Off by default.** `FLOW_LATE_REPLY_ACCOUNT_IDS=<ids>` (scope `allowlist`), or `FLOW_LATE_REPLY_SCOPE=all`; `off` is the kill switch. The environment is read from the app env file.

## When it does not answer
Recorded on the expired run as `late_reply_rejected` with a `code`:
`run_not_expired`, `prompt_already_answered`, `superseded_by_newer_run`, `service_window_closed`, `contact_blocked`, `automations_paused`, `order_confirmed`, `agent_intervened`, `flow_not_active`, `flow_version_changed`, `needs_parent_context`, `option_not_found`, `claim_lost`.
A deleted flow removes its runs (existing cascade), so nothing is left to record. Success is `late_reply_recovered` on the old run and `trigger_source: late_reply` on the new one.

## "Historical version"
WACRM keeps no flow versions. The branch is executed only when the current flow is the one that asked:
- menus sent with the feature on store `flow_graph_hash`, compared at tap time;
- older menus require that no node was saved after the menu was sent (saving rewrites every node).
An edited flow is **not** answered (`flow_version_changed`). Running the previous content would need real version storage.

Limit for older menus only: an in-place SQL edit of `flow_nodes.config` keeps the node timestamp and is not detected.

## Known limits
- A called flow is continued on its own; the caller is not resumed (`caller_not_resumed` on the new run).
- If the branch fails half way (Meta error), another tap does not retry: nothing is ever sent twice. A person can start the flow from the Inbox.
- While another run is active, taps keep today's behaviour.
- A recovered tap is consumed by the flow, like a tap within 24 h: `interactive_reply`, `new_message_received` and `keyword_match` automations do not also run for it.
- Phone-less (BSUID) contacts and ManyChat inbound are unchanged.
- There is no opt-out list in the product; "stop" is covered by blocked, paused and order confirmed.
- Old offers can be sent again if the flow was never edited.
- Contacts who tapped before activation are not messaged; only new taps are handled.

## Meta
A customer message opens a 24 h service window, outside which only templates are allowed. The tap is such a message; a webhook processed more than 23 h after the tap is not answered.

## Rollback
1. Fast: `FLOW_LATE_REPLY_SCOPE=off` and recreate the app container.
2. Full: return to the previous image. No schema change to revert. `end_reason = stale_sweep_recovered` is ignored by older code.

## Tests
`src/lib/flows/late-reply.engine.http.test.ts` (real engine and sweep, disposable Supabase, simulated sends), workflow `flow01-late-reply-qa.yml`. The same workflow runs the existing engine integration suites on the production commit and on the branch and requires identical results (`qa/late-reply/`).
