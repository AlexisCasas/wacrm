// F3-03B · Pure safety triage of an existing late-cancellation request.
// This contract NEVER approves or refuses cancellation, applies credits,
// returns funds, stops a shipment, changes stock or sends messages.
// D03/D05/D13 still require business approval before any live workflow.
import type { LateSituation } from './types'

export type ReviewGate =
  | 'business_policy_pending'
  | 'authorizer_policy_pending'
  | 'financial_reconciliation_required'
  | 'physical_status_verification_required'
  | 'source_discrepancy_review_required'

export interface LateCancellationReviewSnapshot {
  readonly situation_at_request: LateSituation
  readonly current_situation: LateSituation | null
  readonly has_confirmed_payment: boolean | null
  readonly has_unconfirmed_payment: boolean | null
  readonly financial_status: string | null
  readonly physical_receipt_verified: boolean
  readonly original_order_is_closed: boolean
}

export interface LateCancellationTriage {
  readonly can_approve: false
  readonly can_refund: false
  readonly can_release_stock: false
  readonly gates: readonly ReviewGate[]
  readonly requires_human_review: true
}

/** Flags are observations, never approvals or evidence of payment ownership. */
export function assessLateCancellationReview(input: LateCancellationReviewSnapshot): LateCancellationTriage {
  const gates: ReviewGate[] = ['business_policy_pending', 'authorizer_policy_pending']
  // Financial policy has not been signed. Unknown and explicit payment states
  // must receive reconciliation; absence of a payment is not refund authority.
  if (input.has_confirmed_payment !== false || input.has_unconfirmed_payment !== false ||
      input.financial_status === null || input.financial_status.trim() === '') {
    gates.push('financial_reconciliation_required')
  }
  // Physical proof matters for any packaged or dispatched order, even if
  // a tracking row claims delivery. Receipt proof alone never releases stock.
  if (input.situation_at_request !== 'voucher' && !input.physical_receipt_verified) {
    gates.push('physical_status_verification_required')
  }
  // A changed/missing source assessment is never silently approved.
  if (input.current_situation === null ||
      input.current_situation !== input.situation_at_request ||
      input.original_order_is_closed) {
    gates.push('source_discrepancy_review_required')
  }
  return {
    can_approve: false, can_refund: false, can_release_stock: false,
    requires_human_review: true, gates,
  }
}
