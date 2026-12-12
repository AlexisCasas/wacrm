import { describe, expect, it } from 'vitest'
import { isValidTrackingModeRecord } from './tracking-mode-validation'

describe('mode row validity, distinct from Shalom default', () => {
  it('allows no configuration row (legitimate Shalom default)', () => {
    expect(isValidTrackingModeRecord(null)).toBe(true)
    expect(isValidTrackingModeRecord(undefined)).toBe(true)
  })
  it('accepts explicit valid modes', () => {
    expect(isValidTrackingModeRecord({ tracking_mode: 'shalom', manual_agency_name: null })).toBe(true)
    expect(isValidTrackingModeRecord({ tracking_mode: 'manual', manual_agency_name: 'Olva Courier' })).toBe(true)
    expect(isValidTrackingModeRecord({ tracking_mode: 'manual', manual_agency_name: 'Mercosur' })).toBe(true)
  })
  it.each([
    { tracking_mode: 'manual', manual_agency_name: null },
    { tracking_mode: 'manual', manual_agency_name: '' },
    { tracking_mode: 'manual', manual_agency_name: '   ' },
    { tracking_mode: 'manual', manual_agency_name: 'X'.repeat(121) },
    { tracking_mode: 'manual', manual_agency_name: 'Olva\nOther' },
    { tracking_mode: 'shalom', manual_agency_name: 'Olva' },
    { tracking_mode: 'unknown', manual_agency_name: null },
    {},
  ])('rejects inconsistent row rather than falling back to Shalom: %o', (row) => {
    expect(isValidTrackingModeRecord(row)).toBe(false)
  })
})
