import { describe, expect, it } from 'vitest'
import { assessLateCancellationReview, type LateCancellationReviewSnapshot } from './review-safety'

const base: LateCancellationReviewSnapshot = {
  situation_at_request: 'at_destination',
  current_situation: 'at_destination',
  has_confirmed_payment: false,
  has_unconfirmed_payment: false,
  financial_status: 'no_payment',
  physical_receipt_verified: false,
  original_order_is_closed: false,
}
describe('F3-03B: safety triage while D03/D05 are not approved', () => {
  it('does not authorize cancellations, refunds or stock release for any late situation', () => {
    for (const situation of ['voucher', 'packed', 'in_transit', 'at_destination'] as const) {
      const result = assessLateCancellationReview({ ...base, situation_at_request: situation, current_situation: situation })
      expect(result).toMatchObject({ can_approve: false, can_refund: false, can_release_stock: false, requires_human_review: true })
      expect(result.gates).toContain('business_policy_pending')
      expect(result.gates).toContain('authorizer_policy_pending')
    }
  })
  it('requires physical evidence after packing, not for voucher-only request triage', () => {
    for (const situation of ['packed', 'in_transit', 'at_destination'] as const) {
      expect(assessLateCancellationReview({ ...base, situation_at_request: situation, current_situation: situation }).gates)
        .toContain('physical_status_verification_required')
    }
    expect(assessLateCancellationReview({ ...base, situation_at_request: 'voucher', current_situation: 'voucher' }).gates)
      .not.toContain('physical_status_verification_required')
  })
  it('never treats a physical receipt as authority to release stock', () => {
    const result = assessLateCancellationReview({ ...base, physical_receipt_verified: true })
    expect(result.can_release_stock).toBe(false)
    expect(result.gates).not.toContain('physical_status_verification_required')
  })
  it('requires financial reconciliation for unconfirmed/confirmed or unknown payment', () => {
    for (const variant of [
      { has_confirmed_payment: true }, { has_unconfirmed_payment: true },
      { has_confirmed_payment: null }, { has_unconfirmed_payment: null },
      { financial_status: null }, { financial_status: ' ' },
    ]) {
      expect(assessLateCancellationReview({ ...base, ...variant }).gates)
        .toContain('financial_reconciliation_required')
    }
  })
  it('flags closed orders, missing tracking and changes since the request', () => {
    for (const variant of [
      { original_order_is_closed: true },
      { current_situation: null },
      { current_situation: 'in_transit' as const },
    ]) {
      expect(assessLateCancellationReview({ ...base, ...variant }).gates)
        .toContain('source_discrepancy_review_required')
    }
  })
  it('never exposes payment amounts, personally identifying details or a fake approval', () => {
    const result = assessLateCancellationReview(base)
    expect(Object.keys(result)).toEqual(['can_approve', 'can_refund', 'can_release_stock', 'requires_human_review', 'gates'])
    expect(JSON.stringify(result)).not.toMatch(/amount|phone|dni|voucher_id|approved_by|customer_name/)
  })
})
