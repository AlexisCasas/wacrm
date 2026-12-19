# Product follow-ups that run next to other flows — design

Status: **proposed**. Only the schema foundation (FLOW-LANES-01) is implemented. Nothing here is active.

## 1. Goal (enabled account only)
Destination, price and payment flows, and vendor manual messages, must not stop the product follow-up — from the first node of the
product flow. A different product replaces the follow-up; order confirmation and contact block still stop everything.

## 2. Lanes
| lane | content | at most one active per contact |
|---|---|---|
| `main` | everything that exists today, and the side flows | yes |
| `follow_up` | the product flow, assigned **when the run is created** (not at its first wait) | yes |
| `follow_up_pending` | a different product that has not yet sent anything | yes |

A flow is a product flow only if it is explicitly classified as such. Unclassified flows behave as today (`main`).

## 3. Invariants
- I1. Accounts without `mode='on'` have only `main` runs, so "one active run per contact" is unchanged. Enforced by trigger.
- I2. One active run per (account, contact, lane). Enforced by unique index.
- I3. A run keeps one cursor; every yield or wait is persisted before anything else is sent.
- I4. A send with recorded intent and unknown result is never repeated (as today).
- I5. Order confirmation and block stop runs of **all** lanes.
- I6. A follow-up is replaced only once the new product run has actually sent something.
- I7. An inbound message is consumed by at most one run; other runs only record evidence, idempotently by message id.
- I8. While active non-main runs exist, the switch cannot be turned off, deleted or truncated, and the rollback refuses to run.
- I9. A non-main run cannot be created, moved or **reactivated** unless its account allows it. Triggers enforce I1/I9; a restore that
  disables triggers (`session_replication_role = replica`) bypasses them and must be followed by the I1 check.

## 4. Concurrency: who sends
Rule: **the customer's latest request goes first; the follow-up yields.**
- A `main` run that is actively sending holds a per-contact lease (expiry + heartbeat per node).
- Before each send, a follow-up run checks the lease. If held, it persists its cursor as a yield (due immediately) and stops the pass.
- The scheduler retries it. There is no maximum number of yields: a main run always parks or ends, and a dead one loses the lease by
  expiry. First-yield time and yield count are stored and shown in the run view.
- The only unavoidable overlap is one message already in flight.
- Open: the existing `schedule_flow_wait` assumes a delay node; a yield needs its own persisted shape.

## 5. Replies and buttons
- Button/list reply: routed to the run whose prompt it answers, in any lane.
- Text: consumed by `main` (input collection, fallback). The follow-up records "replied" evidence and never consumes it. With no
  `main` run, a follow-up waiting for input receives it.
- A third flow replaces only the `main` run, with today's rules.
- Open, to be proven by tests: late buttons after a follow-up was replaced; side flows with their own waits.

## 6. Vendor messages
| origin | effect on `main` | effect on follow-up |
|---|---|---|
| `manual_reply` (inbox, quick replies, person-triggered senders) | pauses (as today) | none |
| `automated`, `logistics_notice` | pauses (as today) | pauses (as today) |
| sent from the phone app | not recorded | none |

`automated` includes the public API (`/api/v1/messages`). An integration that sends on behalf of a vendor cannot be told apart from
a system notice, so an account using the API needs a decision before being enabled.

The audio-guide sequencer also stops on **any** agent message; it must apply the same origin rule to follow-up runs.

## 7. Other places that assume one active run
`loadActiveRunForContact`, replace/restore of a waiting run, manual start, late replies, deferred destination claim (must look at
`main` only), stale sweep, waits cron, recovery, contact merge, runs UI. Each needs a lane-aware change with tests before the old
index is dropped.

## 8. "Stop follow-up"
A conversation button (agent role or higher) ending only `follow_up` and `follow_up_pending`, idempotent, recorded as
`follow_up_stopped_by_agent`. Required before activation.

## 9. Rollout and rollback
Order: foundation migration → lane-aware engine (all accounts `off`) → drop old index → classify flows → `mode='on'`.

Rollback: `mode='draining'` → wait, or end non-main runs explicitly (counted, reason `followup_rollback`) → verify zero active
non-main runs → `mode='off'` → only then deploy an older application → recreate `idx_one_active_run_per_contact` (fails if any
duplicate remains, which is the verification) → optionally run `supabase/release/flow-lanes-01-rollback.sql`, which refuses while
a run is active outside `main`, any switch is not `off`, or the old index is missing. It discards the lane of historical runs.

| application | schema with foundation, all `off` | any account `on`/`draining` |
|---|---|---|
| current | compatible | **not supported** |
| lane-aware | compatible | compatible |

## 10. Increments
1. FLOW-LANES-01 schema foundation (this change).
2. The dispatcher reads lanes and routes replies; behaviour identical while `off` (nothing assigns a lane yet). Not yet lane-aware:
   assignment, the same-product check, the deferred-destination claim, the audio sequencer and the agent-message pause. 3. Assignment at creation, lease and yield, product replacement.
4. Vendor-origin rule, audio sequencer. 5. Stop button, classification screen or script, activation runbook.

## 11. Decisions taken (product owner)
- If the flow of a new product does not manage to attend it, the previous follow-up is kept and the reason is recorded.
- Two requests are the same product only with a reliable identification in the data; names are never matched approximately.
- Vendor manual messages stop neither the product follow-up nor the payment reminder, including the initial sequence.
- The new product replaces the old one once it can safely be attended. A confirmed order stops the commercial follow-up.

- **Open (D3):** many product follow-ups check "did the customer reply?" against every customer message. Asking for a destination or a
  price would count as a reply and silence the follow-up. Should messages consumed by a side flow be ignored by that check?

## 12. Same product: proposed criterion
What the data model offers today: the flow id, and the text a flow writes into the account's product contact field with
`set_contact_field`. There is no product id on a flow. Proposal, in this order: (1) same flow id; (2) both flows write the same
**literal** product value (exact string, no interpolation, no case or accent folding). Anything else counts as a different product.
Two flows of one product with different literals would be treated as different: the newer replaces the older, never two follow-ups.
A catalogue id on the flow would be the robust alternative and is not part of this design yet.
