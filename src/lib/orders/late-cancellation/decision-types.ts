// F3-03B · shapes of the evaluation and decision of a late-cancellation request. Safe for the browser.
// A decision is a RECORD: it cancels nothing, returns or keeps no money, stops no guide and messages nobody.

import { REVIEW_NOTE_KINDS, type ReviewNoteKind } from './review-note-input'

export { REVIEW_NOTE_KINDS, type ReviewNoteKind }

export const LATE_DECISIONS = ['approved', 'rejected'] as const
export type LateDecision = (typeof LATE_DECISIONS)[number]

export interface LateOrderFacts {
  cancelled: boolean
  delivered: boolean
  logistics_status: string | null
  guide: { logistic_status: string | null; tracking_state: string | null; pickup_state: string | null; identifier_version: number } | null
  documents: number
  messages_sent: number
  paid_confirmed: number
  payments_unconfirmed: number
  /** Money actually returned, as recorded. Not the same as what was decided. */
  refunded: number
  advance_decision: 'yes' | 'no' | 'pending' | null
  advance_planned_amount: number | null
  advance_version: number
}

export interface LateDecisionEntry {
  version: number
  decision: LateDecision
  reason: string
  evidence: string
  actor_name: string
  actor_role: string
  created_at: string
}

export interface LateNoteEntry {
  id: string
  note_kind: ReviewNoteKind
  note: string
  actor_name: string
  created_at: string
}

export interface LateDecisionView {
  request_id: string
  facts: LateOrderFacts
  case_open: boolean
  /** Why the person cannot record a decision, or null when they can. */
  blocked: 'decisions_disabled' | 'approver_required' | 'case_closed' | null
  decisions: LateDecisionEntry[]
  notes: LateNoteEntry[]
}
