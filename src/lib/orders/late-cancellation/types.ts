// Client-safe shapes of the late-cancellation requests screen (Fase 3 · F3-UI-01). No server import here.
// A request is only a RECORD plus its AUD-12 incident. It never cancels, approves, refunds, stops tracking or messages anyone (F3-03A).

export const LATE_SITUATIONS = ['voucher', 'packed', 'in_transit', 'at_destination'] as const
export type LateSituation = (typeof LATE_SITUATIONS)[number]

/** Why an order cannot take a request (the same reasons the database answers). */
export const LATE_REFUSALS = ['order_cancelled', 'order_closed', 'use_existing_cancellation'] as const
export type LateRefusal = (typeof LATE_REFUSALS)[number]

export const MAX_LATE_REASON = 300
export const MIN_ORDER_SEARCH = 2

export type Eligibility = { eligible: true; situation: LateSituation } | { eligible: false; reason: LateRefusal | 'already_open' }

/** What the server read about one order (states and yes/no only). */
export interface OrderStateFacts {
  cancelled: boolean
  closed: boolean
  has_shipment: boolean
  shipment_status: string | null
  logistics_status: string | null
  has_voucher: boolean
}

/**
 * PREVIEW of the situation, mirroring request_late_cancellation (F3-03A). It only decides what the screen offers: the database decides again,
 * after taking its locks, and its answer is the one that counts.
 */
export function previewEligibility(f: OrderStateFacts): Eligibility {
  if (f.cancelled) return { eligible: false, reason: 'order_cancelled' }
  if (f.closed) return { eligible: false, reason: 'order_closed' }
  if (f.has_shipment) return { eligible: true, situation: f.shipment_status === 'at_destination' ? 'at_destination' : 'in_transit' }
  if (f.logistics_status === 'ready_for_dispatch') return { eligible: true, situation: 'packed' }
  if (f.has_voucher || f.logistics_status === 'voucher_validated' || f.logistics_status === 'packing') return { eligible: true, situation: 'voucher' }
  return { eligible: false, reason: 'use_existing_cancellation' }
}

export interface OpenRequestRef {
  request_id: string
  incident_id: string
}

export interface OrderCandidate {
  id: string
  customer_name: string
  product: string
  destination: string
  logistics_status: string | null
  shipment_status: string | null
  tracking_state: string | null
  pickup_state: string | null
  has_voucher: boolean
  /** The screen's preview; the database decides on submit. */
  eligibility: Eligibility
  open_request: OpenRequestRef | null
}

export interface OrderCandidateList {
  orders: OrderCandidate[]
}

export interface LateRequestFacts {
  logistics_status: string | null
  has_voucher: boolean
  shipment_status: string | null
  tracking_state: string | null
  pickup_state: string | null
}

export interface LateRequestItem {
  id: string
  order_id: string
  /** Null when the caller may not read the order. */
  customer_name: string | null
  incident_id: string
  /** Null when the caller may not read the incident. */
  incident_status: 'detected' | 'in_progress' | 'resolved' | null
  incident_assignee: string | null
  situation: LateSituation
  reason: string
  requested_by_name: string
  requested_by_role: string
  created_at: string
  facts: LateRequestFacts
}

export interface LateRequestList {
  requests: LateRequestItem[]
  next_cursor: string | null
  me: string
  area: 'logistics' | 'supervisor'
}

export interface LateRequestCreated {
  ok: true
  created: boolean
  replayed: boolean
  already_open: boolean
  request_id: string
  incident_id: string
  situation: LateSituation
}
