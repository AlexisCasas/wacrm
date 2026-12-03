import { describe, expect, it } from 'vitest'
import { mergeManualPendingRows, parseManualPendingPage, type ManualPendingRow } from './manual-pending-page'
const row = (id: string): ManualPendingRow => ({
  id, customer_name: 'Cliente ficticio', product_summary: 'Producto de prueba',
  confirmed_at: '2026-12-01T10:00:00.000Z', manual_agency_name: 'Olva',
  manual_tracking_status: 'packing',
})
const one = row('11111111-1111-4111-8111-111111111111')
const two = row('22222222-2222-4222-8222-222222222222')

describe('manual pending list: safe read-only paging', () => {
  it('accepts an empty page, without treating it as an error', () => {
    expect(parseManualPendingPage({ orders: [], next_cursor: null })).toEqual({ orders: [], next_cursor: null })
  })
  it('accepts a complete page with a cursor', () => {
    expect(parseManualPendingPage({ orders: [one], next_cursor: 'cursor-test' })?.orders).toEqual([one])
  })
  it.each([
    undefined, {}, { orders: [], next_cursor: undefined },
    { orders: [], next_cursor: '' }, { orders: null, next_cursor: null },
    { orders: [{ ...one, manual_tracking_status: 'finalized' }], next_cursor: null },
    { orders: [{ ...one, manual_agency_name: '' }], next_cursor: null },
    { orders: [one, one], next_cursor: null },
    { orders: [{ ...one, id: 'not-uuid' }], next_cursor: null },
  ])('rejects malformed, duplicated or finalized rows', (input) => {
    expect(parseManualPendingPage(input)).toBeNull()
  })
  it.each(['in_transit', 'at_destination'] as const)('keeps active manual orders at %s in the pending list', (status) => {
    const active = { ...one, manual_tracking_status: status }
    expect(parseManualPendingPage({ orders: [active], next_cursor: null })?.orders).toEqual([active])
  })
  it('merges pages without repeated orders, preserving existing order', () => {
    expect(mergeManualPendingRows([one], [one, two])).toEqual([one, two])
  })
})
