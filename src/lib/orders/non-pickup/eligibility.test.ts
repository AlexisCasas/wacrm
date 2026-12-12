import { describe, expect, it } from 'vitest'
import { projectNonPickup, type NonPickupProjectionInput } from './eligibility'

const at = (day: string, hour = '05:00:00') => new Date(`${day}T${hour}Z`)
const base: NonPickupProjectionInput = {
  arrivalDayLima: '2026-07-02',
  dateBasis: 'calendar_date',
  now: at('2026-07-22'),
  atDestination: true,
  pickedUp: false,
  cancelled: false,
  finalized: false,
  guideAmbiguous: false,
  managementStatus: 'in_review',
}
const calc = (overrides: Partial<NonPickupProjectionInput>) => projectNonPickup({ ...base, ...overrides })

describe('F3-NR-01: shared Logistics non-pickup filter D+20 and D+30', () => {
  it('counts calendar days from verified destination arrival, in Lima', () => {
    expect(calc({ now: at('2026-07-21') })).toEqual({ bucket: 'not_due', daysSinceArrival: 19, active: false })
    expect(calc({ now: at('2026-07-22') })).toEqual({ bucket: 'review_offer', daysSinceArrival: 20, active: true })
    expect(calc({ now: at('2026-07-31') })).toEqual({ bucket: 'review_offer', daysSinceArrival: 29, active: true })
    expect(calc({ now: at('2026-08-01') })).toEqual({ bucket: 'abandonment_review', daysSinceArrival: 30, active: true })
  })

  it('does not cross the cutoff before 00:00 Lima', () => {
    expect(calc({ now: at('2026-07-22', '04:59:59') }).daysSinceArrival).toBe(19)
    expect(calc({ now: at('2026-07-22', '05:00:00') }).daysSinceArrival).toBe(20)
  })

  it.each(['offered','referred','in_return','returned'] as const)('%s keeps a D+30 case active until explicitly resolved', managementStatus => {
    expect(calc({ now: at('2026-08-01'), managementStatus }).active).toBe(true)
  })

  it('only resolved leaves the active filter and preserves the calculated age', () => {
    expect(calc({ managementStatus: 'resolved' })).toEqual({ bucket: 'review_offer', daysSinceArrival: 20, active: false })
  })

  it.each([
    { pickedUp: true }, { cancelled: true }, { finalized: true }, { atDestination: false },
  ])('excludes already delivered/cancelled/finalized/not-at-destination shipments: %o', override => {
    expect(calc(override)).toEqual({ bucket: 'not_applicable', daysSinceArrival: null, active: false })
  })

  it('never trusts first observations, unknown dates, guide conflicts or a future arrival', () => {
    expect(calc({ dateBasis: 'first_observation' }).bucket).toBe('requires_review')
    expect(calc({ dateBasis: 'unrecognized' }).bucket).toBe('requires_review')
    expect(calc({ dateBasis: null }).bucket).toBe('requires_review')
    expect(calc({ guideAmbiguous: true }).bucket).toBe('requires_review')
    expect(calc({ arrivalDayLima: null }).bucket).toBe('requires_review')
    expect(calc({ arrivalDayLima: '2026-02-30' }).bucket).toBe('requires_review')
    expect(calc({ arrivalDayLima: '2026-08-01' }).bucket).toBe('requires_review')
  })

  it('reads no shipment/payment states and has no side effects', () => {
    const original = Object.freeze({ ...base })
    expect(projectNonPickup(original).bucket).toBe('review_offer')
    expect(original).toEqual(base)
  })
})
