import { describe, expect, it } from 'vitest'
import { filterNonPickupList, isNonPickupManagementStatus, toNonPickupListItem, type NonPickupListSource } from './list-model'

const now = new Date('2026-08-01T05:00:00Z')
const base: NonPickupListSource = {
  order_id: 'synthetic-order-a', arrival_date: '2026-07-02',
  date_basis: 'calendar_date', outcome: 'eligible',
  management_status: 'in_review', management_updated_at: null,
}
const item = (changes: Partial<NonPickupListSource> = {}) => toNonPickupListItem({ ...base, ...changes }, now)

describe('F3-NR-04: shared Logistics list model, no DB or writes', () => {
  it('classifies D+20 vs D+30 while preserving independent management status', () => {
    expect(item().age_bucket).toBe('abandonment_review')
    expect(item({ arrival_date: '2026-07-12' }).age_bucket).toBe('review_offer')
    expect(item({ arrival_date: '2026-07-13' }).active).toBe(false)
  })

  it.each(['offered', 'referred', 'in_return', 'returned'] as const)(
    'a %s case stays active until a human resolves it', management_status => {
      const result = item({ management_status })
      expect(result.active).toBe(true)
      expect(result.management_status).toBe(management_status)
    },
  )

  it('resolved moves to history while retaining historical age and status', () => {
    const result = item({ management_status: 'resolved' })
    expect(result.active).toBe(false)
    expect(result.age_bucket).toBe('abandonment_review')
    expect(filterNonPickupList([result], 'resolved')).toEqual([result])
    expect(filterNonPickupList([result], 'active')).toEqual([])
  })

  it('invalid source or disputed delivery requires review, not abandonment', () => {
    const review = item({ outcome: 'awaiting_confirmation' })
    expect(review.age_bucket).toBe('requires_review')
    expect(review.active).toBe(false)
    expect(filterNonPickupList([review], 'requires_review')).toEqual([review])
    expect(item({ outcome: 'picked_up' }).age_bucket).toBe('not_applicable')
  })

  it('all same-account views use a bounded input page and do not mutate it', () => {
    const inputs = Object.freeze([
      item({ order_id: 'a', arrival_date: '2026-07-12' }),
      item({ order_id: 'b' }),
      item({ order_id: 'c', management_status: 'resolved' }),
      item({ order_id: 'd', outcome: 'delivery_ambiguous' }),
    ])
    expect(filterNonPickupList(inputs, 'active').map(x => x.order_id)).toEqual(['a', 'b'])
    expect(filterNonPickupList(inputs, 'review_offer').map(x => x.order_id)).toEqual(['a'])
    expect(filterNonPickupList(inputs, 'abandonment_review').map(x => x.order_id)).toEqual(['b'])
    expect(filterNonPickupList(inputs, 'resolved').map(x => x.order_id)).toEqual(['c'])
    expect(filterNonPickupList(inputs, 'requires_review').map(x => x.order_id)).toEqual(['d'])
    expect(inputs).toHaveLength(4)
  })

  it('rejects unknown management statuses, avoiding accidental closure', () => {
    expect(isNonPickupManagementStatus('resolved')).toBe(true)
    expect(isNonPickupManagementStatus('sold')).toBe(false)
    expect(item({ management_status: 'sold' as NonPickupListSource['management_status'] }).management_status).toBeNull()
  })

  it('exposes no customer DNI, phone, money, provider response or identifiers of other accounts', () => {
    expect(Object.keys(item()).sort()).toEqual([
      'active', 'age_bucket', 'arrival_date', 'days_since_arrival',
      'management_status', 'management_updated_at', 'order_id',
    ])
  })
})
