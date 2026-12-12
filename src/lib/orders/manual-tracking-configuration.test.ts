import { describe, expect, it } from 'vitest'
import { parseTrackingConfiguration } from './manual-tracking-configuration'

describe('tracking configuration validation', () => {
  it('accepts explicit Shalom without an agency', () => {
    expect(parseTrackingConfiguration({ tracking_mode: 'shalom' })).toEqual({
      ok: true, status: 200, body: { trackingMode: 'shalom', agencyName: null },
    })
  })
  it('accepts a manually typed carrier', () => {
    expect(parseTrackingConfiguration({ tracking_mode: 'manual', manual_agency_name: '  Olva Courier  ' })).toEqual({
      ok: true, status: 200, body: { trackingMode: 'manual', agencyName: 'Olva Courier' },
    })
  })
  it.each([
    null,
    {},
    { tracking_mode: 'other' },
    { tracking_mode: 'manual' },
    { tracking_mode: 'manual', manual_agency_name: '' },
    { tracking_mode: 'manual', manual_agency_name: '    ' },
    { tracking_mode: 'manual', manual_agency_name: 'x'.repeat(121) },
    { tracking_mode: 'manual', manual_agency_name: 'Olva\nCourier' },
    { tracking_mode: 'shalom', manual_agency_name: 'Olva' },
  ])('rejects invalid payloads: %o', (payload) => {
    expect(parseTrackingConfiguration(payload)).toMatchObject({ ok: false, status: 400 })
  })
})
