import type { NonPickupManagementStatus } from './list-model'
import type { NonPickupAction, NonPickupOperatorArea } from './management-transitions'

// F3-NR-02: safe, PURE read model for the shared Logistics case timeline.
// The future server reader MUST scope account+case via authenticated RLS and
// paginate BEFORE projecting. Do not expose actor email, phone, DNI, payments,
// raw OCR, storage paths or receipts in this summary.
export interface NonPickupStoredEvent {
  readonly case_id: string
  readonly version: number
  readonly action: NonPickupAction | 'opened'
  readonly from_status: NonPickupManagementStatus | null
  readonly to_status: NonPickupManagementStatus
  readonly actor_user_id: string
  readonly actor_name: string
  readonly actor_area: NonPickupOperatorArea
  readonly assigned_name: string | null
  readonly reason: string
  readonly created_at: string
}
export interface NonPickupTimelineItem {
  readonly version: number
  readonly action: NonPickupStoredEvent['action']
  readonly from_status: NonPickupStoredEvent['from_status']
  readonly to_status: NonPickupManagementStatus
  readonly actor_name: string
  readonly actor_area: NonPickupStoredEvent['actor_area']
  readonly assigned_name: string | null
  readonly reason: string
  readonly created_at: string
}
export type NonPickupTimelineResult =
  | { readonly ok: true; readonly items: readonly NonPickupTimelineItem[]; readonly latestVersion: number }
  | { readonly ok: false; readonly reason: 'invalid_history' }

const STATES = new Set<NonPickupManagementStatus>([
  'in_review', 'offered', 'referred', 'in_return', 'returned', 'resolved',
])
const ACTIONS = new Set<NonPickupStoredEvent['action']>([
  'opened', 'mark_offered', 'refer', 'start_return', 'confirm_return', 'resolve', 'reopen',
])

/** Validates a complete, chronologically ascending synthetic page of one case. */
export function projectNonPickupTimeline(
  records: readonly NonPickupStoredEvent[],
  expectedCaseId: string,
): NonPickupTimelineResult {
  if (!expectedCaseId || records.length > 50) return { ok: false, reason: 'invalid_history' }
  if (records.length === 0) return { ok: true, items: [], latestVersion: 0 }
  let previous = 0
  let lastStatus: NonPickupManagementStatus | null = null
  const items: NonPickupTimelineItem[] = []
  for (const e of records) {
    if (e.case_id !== expectedCaseId || !Number.isSafeInteger(e.version) || e.version < 1
      || (previous !== 0 && e.version !== previous + 1)
      || !ACTIONS.has(e.action) || !STATES.has(e.to_status)
      || (e.from_status !== null && !STATES.has(e.from_status))
      || !['logistics', 'supervisor', 'collections'].includes(e.actor_area)
      || typeof e.actor_name !== 'string' || !e.actor_name
      || !e.actor_user_id || typeof e.reason !== 'string' || e.reason.trim().length < 1
      || e.reason.length > 500 || !Number.isFinite(Date.parse(e.created_at))
      || (previous !== 0 && e.from_status !== lastStatus)
      || (e.action === 'opened' && (previous !== 0 || e.from_status !== null))
      || (e.action !== 'opened' && previous === 0 && e.from_status === null)
    ) return { ok: false, reason: 'invalid_history' }
    previous = e.version
    lastStatus = e.to_status
    items.push({
      version: e.version, action: e.action,
      from_status: e.from_status, to_status: e.to_status,
      actor_name: e.actor_name, actor_area: e.actor_area, assigned_name: e.assigned_name ?? null,
      reason: e.reason.trim(), created_at: e.created_at,
    })
  }
  return { ok: true, items, latestVersion: previous }
}
