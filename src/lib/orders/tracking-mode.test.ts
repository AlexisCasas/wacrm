import { describe, expect, it } from 'vitest'
import { resolveTrackingMode } from './tracking-mode'

describe('resolveTrackingMode (Shalom default; manual opt-in only)', () => {
  it('defaults to Shalom when the optional configuration is absent', () => {
    expect(resolveTrackingMode(null)).toEqual({ tracking_mode: 'shalom', manual_agency_name: null })
    expect(resolveTrackingMode(undefined)).toEqual({ tracking_mode: 'shalom', manual_agency_name: null })
  })

  it('does not infer manual tracking from incomplete or unexpected records', () => {
    expect(resolveTrackingMode({ tracking_mode: 'manual', manual_agency_name: '   ' })).toEqual({
      tracking_mode: 'shalom', manual_agency_name: null,
    })
    expect(resolveTrackingMode({ tracking_mode: 'other', manual_agency_name: 'Olva' })).toEqual({
      tracking_mode: 'shalom', manual_agency_name: null,
    })
  })

  it('shows explicitly selected manual carrier without a hard-coded carrier catalogue', () => {
    expect(resolveTrackingMode({ tracking_mode: 'manual', manual_agency_name: 'Olva Courier' })).toEqual({
      tracking_mode: 'manual', manual_agency_name: 'Olva Courier',
    })
    expect(resolveTrackingMode({ tracking_mode: 'manual', manual_agency_name: 'Mercosur' })).toEqual({
      tracking_mode: 'manual', manual_agency_name: 'Mercosur',
    })
  })

  it('does not replace Shalom with a manual agency', () => {
    expect(resolveTrackingMode({ tracking_mode: 'shalom', manual_agency_name: 'Olva' })).toEqual({
      tracking_mode: 'shalom', manual_agency_name: null,
    })
  })
})
