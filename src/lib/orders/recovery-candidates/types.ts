// Client-safe shapes of the recovery-candidates inbox (Fase 3 · F3-UI-02). No server import here.
// A candidate is an order that deserves an internal REVIEW. It is NOT a resellable product, NOT a reservation and NOT an authorisation to recover,
// resell, refund or cancel (F3-04A). The only write this screen can make is to set a candidate aside ("dismissed"), and only where it is enabled.

export const CANDIDATE_STATUSES = ['identified', 'dismissed', 'superseded'] as const
export type CandidateStatus = (typeof CANDIDATE_STATUSES)[number]

export const CANDIDATE_REASONS = ['no_pickup', 'cancellation_review'] as const
export type CandidateReason = (typeof CANDIDATE_REASONS)[number]

export const CANDIDATE_LOCATIONS = ['at_destination', 'in_transit'] as const
export type CandidateLocation = (typeof CANDIDATE_LOCATIONS)[number]

export const CANDIDATE_BLOCKERS = ['business_rules_pending', 'unreconciled_payment', 'cancellation_unapproved', 'refund_possible'] as const
export type CandidateBlocker = (typeof CANDIDATE_BLOCKERS)[number]

export const SUPERSEDED_REASONS = [
  'cancelled', 'closed', 'picked_up', 'tracking_stopped', 'guide_changed', 'left_destination', 'new_episode', 'location_changed', 'request_closed', 'basis_changed',
] as const

export const MAX_DISMISS_REASON = 300

export interface CandidateListItem {
  id: string
  order_id: string
  /** Null when the caller may not read the order. */
  customer_name: string | null
  reason: CandidateReason
  location: CandidateLocation
  status: CandidateStatus
  blockers: CandidateBlocker[]
  identified_at: string
  identified_by_name: string
  identified_by_role: string
  closed_at: string | null
  /** The reviewer's text for a dismissed row, a system code for a superseded one. */
  closed_reason: string | null
}

export interface CandidatePermissions {
  /** Whether this account / deployment lets the caller set a candidate aside. Off until Keyler decides who may (pending question of F3-04A). */
  dismiss: boolean
  /** Why it is off, when it is. */
  dismiss_blocked: 'not_authorized' | 'not_identified' | null
}

export interface CandidateList {
  candidates: CandidateListItem[]
  next_cursor: string | null
  me: string
}

/** The evidence keys that may leave the server: categories and dates only, never money. */
export interface CandidateEvidence {
  tracking_state: string | null
  pickup_state: string | null
  shipment_status: string | null
  arrival_date: string | null
  date_basis: string | null
  entered_source: string | null
  due_date: string | null
  days_since_arrival: number | null
  request_situation: string | null
  request_created_at: string | null
}

export interface CandidateOrderContext {
  customer_name: string
  product: string
  destination: string
  logistics_status: string | null
  has_voucher: boolean
  shipment_status: string | null
  tracking_state: string | null
  pickup_state: string | null
}

export interface CandidateRequestRef {
  id: string
  incident_id: string
  situation: string
  reason: string
  requested_by_name: string
  created_at: string
}

export interface CandidateHistoryEntry {
  kind: 'identified' | 'dismissed' | 'superseded'
  at: string
  by_name: string | null
  by_role: string | null
  /** The reviewer's text (dismissed) or the system code (superseded); null for the identification. */
  reason: string | null
}

export interface CandidateDetail {
  candidate: CandidateListItem & {
    guide_masked: string
    destination_episode: number
    rules_version: number
  }
  order: CandidateOrderContext | null
  evidence: CandidateEvidence
  /** The blockers read NOW (the stored ones are a snapshot). Null when not applicable or not readable. */
  current_blockers: CandidateBlocker[] | null
  request: CandidateRequestRef | null
  history: CandidateHistoryEntry[]
  permissions: CandidatePermissions
  me: string
}

export interface DismissResult {
  ok: true
  status: 'dismissed'
  /** False when this exact dismissal had already been applied (a repeated submit). */
  changed: boolean
}
