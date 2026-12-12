import { describe, it, expect } from 'vitest'
import { assessPhysicalCustody, type PhysicalCustodyPreflightInput } from './physical-custody'

const base: PhysicalCustodyPreflightInput = {
  candidate_status: 'identified',
  unit_id: 'unit-synthetic-1',
  physical_receipt_id: 'receipt-synthetic-1',
  custody_location: 'warehouse',
  original_pickup_ruled_out: true,
  quantity_in_order: 1,
  quantity_physically_verified: 1,
}
describe('F3-04B safe preflight before policy decisions', () => {
  it('never enables reservation or re-sale even with apparently complete physical evidence', () => {
    for (const location of ['destination_agency', 'warehouse'] as const) {
      expect(assessPhysicalCustody({ ...base, custody_location: location }))
        .toMatchObject({ may_reserve: false, may_resell: false, physical_custody_confirmed: false })
    }
  })
  it('always exposes missing business policy gates', () => {
    expect(assessPhysicalCustody(base).blockers).toEqual(expect.arrayContaining([
      'missing_return_or_agency_policy', 'missing_approver_policy',
      'missing_cost_policy', 'missing_conflict_resolution_policy',
    ]))
  })
  it.each(['dismissed', 'superseded'] as const)('flags noncurrent candidate %s', status => {
    expect(assessPhysicalCustody({ ...base, candidate_status: status }).blockers)
      .toContain('candidate_not_current')
  })
  it('requires identity and a receipt reference, never trusting a null or empty value', () => {
    expect(assessPhysicalCustody({ ...base, unit_id: '  ', physical_receipt_id: null }).blockers)
      .toEqual(expect.arrayContaining(['missing_unit_identity', 'missing_physical_receipt']))
  })
  it('blocks unverified location and unresolved original pickup', () => {
    for (const location of ['in_return', 'unknown'] as const) {
      expect(assessPhysicalCustody({ ...base, custody_location: location }).blockers)
        .toContain('not_at_verified_custody')
    }
    expect(assessPhysicalCustody({ ...base, original_pickup_ruled_out: false }).blockers)
      .toContain('original_pickup_not_ruled_out')
  })
  it('flags quantity inconsistencies until multiproduct and partial recovery rules exist', () => {
    for (const quantity of [null, 0, -1, 0.5, 2]) {
      expect(assessPhysicalCustody({ ...base, quantity_physically_verified: quantity }).blockers)
        .toContain('missing_partial_recovery_policy')
    }
    expect(assessPhysicalCustody({ ...base, quantity_in_order: null }).blockers)
      .toContain('missing_partial_recovery_policy')
  })
  it('returns no personal, payment or inventory mutation payload', () => {
    expect(Object.keys(assessPhysicalCustody(base))).toEqual([
      'may_reserve', 'may_resell', 'physical_custody_confirmed', 'blockers',
    ])
  })
})
