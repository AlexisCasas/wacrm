// D04: a returned parcel on its way to being offered again. Types only (safe for the browser). There is no sale operation.

export type UnitStage = 'returned' | 'available' | 'not_available' | 'reserved' | 'resold'
export type ViewerArea = 'logistics' | 'supervisor' | 'collections'

export interface ResaleProposal {
  version: number
  negotiated_price: number
  original_price: number
  expenses: Array<{ concept: string; amount: number }>
  expenses_total: number
  new_order_id: string | null
  note: string
  actor_name: string
  created_at: string
}

export interface RecoveredUnitRow {
  case_id: string
  order_id: string
  unit_id: string | null
  row_version: number
  stage: UnitStage
  customer_name: string
  product: string
  original_price: number
  unit_condition: 'intact' | 'damaged' | 'incomplete' | null
  product_matches: boolean | null
  held_for: string | null
  expires_at: string | null
  proposal: ResaleProposal | null
  blockers: string[]
  /** Which piece of which order line. A row without unit_id is the next piece of the line still to inspect. */
  line_number: number
  item_index: number
  line_quantity: number
  line_count: number
  pending_units: number
}

export interface RecoveredUnitsPage {
  items: RecoveredUnitRow[]
  next: string | null
  viewer_area: ViewerArea
}

export interface LinkableOrder {
  id: string
  customer_name: string
  product: string
  price: number
}

export const EXPENSE_CONCEPTS = ['outbound_freight', 'return_freight', 'storage', 'other'] as const
export type ExpenseConcept = (typeof EXPENSE_CONCEPTS)[number]

/** One returned case with every kind of money kept apart. Milestones inform; they authorise nothing. */
export interface CaseLedger {
  /** Null for a parcel returned because the order was cancelled: it has no age. */
  arrival_date: string | null
  days_since_arrival: number | null
  milestone: 'before_review' | 'review_offer' | 'abandonment_review' | 'cancellation_return'
  paid_confirmed: number
  payments_unconfirmed: number
  advance: { decision: 'yes' | 'no' | 'pending'; planned_amount: number | null } | null
  refunded: number
  customer_waiting: boolean
  customer_history: Array<{ kind: 'reappeared' | 'dismissed'; note: string; actor_name: string; created_at: string }>
  expenses: Array<{ id: string; concept: ExpenseConcept; amount: number; spent_on: string; reference: string; actor_name: string; void_reason: string | null }>
  expenses_total: number
}
