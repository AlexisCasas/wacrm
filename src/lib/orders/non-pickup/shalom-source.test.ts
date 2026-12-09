import { describe, expect, it } from 'vitest'
import { projectFromShalomEvaluation, type ExistingShalomRow, type ExistingShalomOutcome } from './shalom-source'

const day = (d: string) => new Date(`${d}T05:00:00Z`)
const row: ExistingShalomRow = {
  order_id: 'synthetic-order',
  arrival_date: '2026-07-02',
  date_basis: 'calendar_date',
  outcome: 'eligible',
}
const get = (changes: Partial<ExistingShalomRow> = {}, date = day('2026-08-01')) =>
  projectFromShalomEvaluation({ ...row, ...changes }, date)

describe('F3-NR-01: read-only source adapter for existing Shalom evaluator', () => {
  it('shows offer review from D+20 and abandonment review from D+30 only with confirmed eligible tracking', () => {
    expect(get({}, day('2026-07-22'))).toEqual({ bucket: 'review_offer', daysSinceArrival: 20, active: true })
    expect(get({}, day('2026-08-01'))).toEqual({ bucket: 'abandonment_review', daysSinceArrival: 30, active: true })
  })

  it.each(['picked_up', 'cancelled', 'closed', 'not_at_destination'] as ExistingShalomOutcome[])(
    '%s is excluded regardless of age', outcome => {
      expect(get({ outcome })).toEqual({ bucket: 'not_applicable', daysSinceArrival: null, active: false })
    },
  )

  it.each(['guide_change_ambiguous', 'no_reliable_date', 'delivery_ambiguous', 'tracking_attention', 'awaiting_confirmation'] as ExistingShalomOutcome[])(
    '%s requires review and cannot claim an abandoned item', outcome => {
      expect(get({ outcome })).toEqual({ bucket: 'requires_review', daysSinceArrival: null, active: false })
    },
  )

  it('the existing not_due result is allowed only at the early dates where its reliable arrival is not yet due', () => {
    expect(get({ outcome: 'not_due' }, day('2026-07-10'))).toEqual({ bucket: 'not_due', daysSinceArrival: 8, active: false })
  })

  it('refuses untrusted arrival dates even when a contradictory eligible outcome is supplied', () => {
    expect(get({ date_basis: 'first_observation' }).bucket).toBe('requires_review')
    expect(get({ arrival_date: null }).bucket).toBe('requires_review')
  })

  it('requires an explicit resolved state to leave an otherwise eligible active queue', () => {
    expect(projectFromShalomEvaluation(row, day('2026-08-01'), 'offered').active).toBe(true)
    expect(projectFromShalomEvaluation(row, day('2026-08-01'), 'returned').active).toBe(true)
    expect(projectFromShalomEvaluation(row, day('2026-08-01'), 'resolved')).toEqual({
      bucket: 'abandonment_review', daysSinceArrival: 30, active: false,
    })
  })
})
