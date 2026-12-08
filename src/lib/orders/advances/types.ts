// D03: the editable decision about the customer's advance. Types only (safe for the browser).

export type AdvanceArea = 'logistics' | 'supervisor' | 'collections'
export type AdvanceDecision = 'yes' | 'no' | 'pending'
export type AdvanceContext = 'cancellation' | 'late_cancellation' | 'non_pickup'
export const ADVANCE_FILTERS = ['open', 'yes', 'no', 'all'] as const
export type AdvanceFilter = (typeof ADVANCE_FILTERS)[number]

export interface AdvanceRow {
  order_id: string
  customer_name: string
  product: string
  context: AdvanceContext
  cancelled: boolean
  paid_confirmed: number
  unconfirmed: number
  refunded: number
  decision: AdvanceDecision | null
  planned_amount: number | null
  version: number
  decided_by: string | null
  decided_at: string | null
}

export interface AdvanceRevision {
  version: number
  decision: AdvanceDecision
  planned_amount: number | null
  previous_decision: AdvanceDecision | null
  previous_amount: number | null
  reason: string
  support: string | null
  actor_name: string
  actor_area: AdvanceArea
  created_at: string
}

export interface AdvanceDetail {
  advance: AdvanceRow
  history: AdvanceRevision[]
}
