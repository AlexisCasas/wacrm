import { describe, expect, it } from 'vitest'
import { resolveCarrierUiGate } from './manual-carrier-ui-gate'

describe('Otras agencias UI safety gate', () => {
  it('accepts a valid backend Shalom default, not an absent response', () => {
    expect(resolveCarrierUiGate(true, { tracking_mode: 'shalom', manual_agency_name: null }))
      .toEqual({ kind: 'shalom', agencyName: null })
    expect(resolveCarrierUiGate(true, null)).toEqual({ kind: 'blocked', agencyName: null })
    expect(resolveCarrierUiGate(false, { tracking_mode: 'shalom' }))
      .toEqual({ kind: 'blocked', agencyName: null })
  })

  it('accepts only explicitly configured, nonempty manual agency', () => {
    expect(resolveCarrierUiGate(true, { tracking_mode: 'manual', manual_agency_name: '  Olva Courier  ' }))
      .toEqual({ kind: 'manual', agencyName: 'Olva Courier' })
    expect(resolveCarrierUiGate(true, { tracking_mode: 'manual', manual_agency_name: 'Mercosur' }))
      .toEqual({ kind: 'manual', agencyName: 'Mercosur' })
  })

  it.each([
    { tracking_mode: 'manual', manual_agency_name: null },
    { tracking_mode: 'manual', manual_agency_name: '  ' },
    { tracking_mode: 'manual', manual_agency_name: 'x'.repeat(121) },
    { tracking_mode: 'manual', manual_agency_name: 'Olva\nOtro' },
    { tracking_mode: 'other', manual_agency_name: 'Olva' },
    { tracking_mode: 'shalom', manual_agency_name: 'Olva' },
    {},
  ])('blocks malformed or contradictory responses: %o', (row) => {
    expect(resolveCarrierUiGate(true, row)).toEqual({ kind: 'blocked', agencyName: null })
  })
})
