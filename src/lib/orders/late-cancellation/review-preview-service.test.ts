import { describe, expect, it, vi } from 'vitest'
import type { AccountContext } from '@/lib/auth/account'
import { previewLateCancellationReview } from './review-preview-service'

const requestId = '11111111-2222-4333-8444-555555555555'
const orderId = '22222222-3333-4444-8555-666666666666'
function deps(found = true, shipment: Record<string, unknown> | null = { logistic_status: 'at_destination' }) {
  const calls: string[] = []
  const request = found ? { id: requestId, order_id: orderId, situation: 'at_destination',
    facts: { has_confirmed_payment: true, has_unconfirmed_payment: false, customer_phone: 'PRIVATE' } } : null
  const results: Record<string, unknown> = {
    late_cancellation_requests: request,
    order_confirmations: { id: orderId },
    order_shipments: shipment,
    order_logistics: null,
    order_cancellations: null,
    order_manual_deliveries: null,
  }
  const from = vi.fn((table: string) => {
    calls.push(table)
    return {
      select: vi.fn(() => ({
        eq: vi.fn(() => ({
          eq: vi.fn(() => ({
            maybeSingle: vi.fn(async () => ({ data: results[table], error: null })),
          })),
        })),
      })),
    }
  })
  const ctx = { accountId: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
    supabase: { from } } as unknown as AccountContext
  return { ctx, calls, from, results }
}
describe('F3-03B caller-RLS review preview', () => {
  it('refuses malformed identifiers before database access', async () => {
    const d = deps()
    expect(await previewLateCancellationReview(d.ctx, 'not-a-uuid'))
      .toMatchObject({ ok: false, status: 400 })
    expect(d.from).not.toHaveBeenCalled()
  })
  it('returns 404 for a foreign or missing request and does not query orders', async () => {
    const d = deps(false)
    expect(await previewLateCancellationReview(d.ctx, requestId))
      .toMatchObject({ ok: false, status: 404 })
    expect(d.calls).toEqual(['late_cancellation_requests'])
  })
  it('reads live shipment status but never authorizes payments or cancellation', async () => {
    const d = deps()
    const result = await previewLateCancellationReview(d.ctx, requestId)
    expect(result).toMatchObject({ ok: true, body: {
      current_situation: 'at_destination', facts_currently_verified: false,
      historical_payment_flags: { has_confirmed_payment: true },
      review: { can_approve: false, can_refund: false, can_release_stock: false },
    } })
    if (!result.ok) return
    expect(result.body.review.gates).toContain('financial_reconciliation_required')
    expect(JSON.stringify(result.body)).not.toContain('PRIVATE')
    expect(d.calls).not.toContain('order_payments')
  })
  it('marks changed delivery as requiring discrepancy and physical review', async () => {
    const d = deps(true, { logistic_status: 'delivered', tracking_state: 'delivered' })
    const result = await previewLateCancellationReview(d.ctx, requestId)
    expect(result).toMatchObject({ ok: true, body: {
      current_situation: null,
      review: { can_approve: false, can_refund: false },
    } })
    if (!result.ok) return
    expect(result.body.review.gates).toContain('source_discrepancy_review_required')
    expect(result.body.review.gates).toContain('physical_status_verification_required')
  })
  it('does not show live state when the related order is no longer RLS-visible', async () => {
    const d = deps()
    d.results.order_confirmations = null
    expect(await previewLateCancellationReview(d.ctx, requestId))
      .toMatchObject({ ok: false, status: 404 })
  })
})
