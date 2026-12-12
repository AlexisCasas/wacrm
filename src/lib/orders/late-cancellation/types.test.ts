import { describe, expect, it } from 'vitest'

import { previewEligibility, type OrderStateFacts } from './types'

const base: OrderStateFacts = { cancelled: false, closed: false, has_shipment: false, shipment_status: null, logistics_status: null, has_voucher: false }

describe('previewEligibility mirrors request_late_cancellation (F3-03A)', () => {
  it.each<[string, Partial<OrderStateFacts>, ReturnType<typeof previewEligibility>]>([
    ['cancelled', { cancelled: true }, { eligible: false, reason: 'order_cancelled' }],
    ['cancelled beats closed and everything else', { cancelled: true, closed: true, has_shipment: true }, { eligible: false, reason: 'order_cancelled' }],
    ['closed', { closed: true, has_shipment: true, shipment_status: 'delivered' }, { eligible: false, reason: 'order_closed' }],
    ['nothing yet', {}, { eligible: false, reason: 'use_existing_cancellation' }],
    ['pending voucher without a voucher', { logistics_status: 'pending_voucher' }, { eligible: false, reason: 'use_existing_cancellation' }],
    ['a voucher', { has_voucher: true }, { eligible: true, situation: 'voucher' }],
    ['voucher validated', { logistics_status: 'voucher_validated' }, { eligible: true, situation: 'voucher' }],
    ['packing', { logistics_status: 'packing' }, { eligible: true, situation: 'voucher' }],
    ['ready for dispatch', { logistics_status: 'ready_for_dispatch' }, { eligible: true, situation: 'packed' }],
    ['ready for dispatch with a voucher is still packed', { logistics_status: 'ready_for_dispatch', has_voucher: true }, { eligible: true, situation: 'packed' }],
    ['a guide, no status yet', { has_shipment: true }, { eligible: true, situation: 'in_transit' }],
    ['at origin', { has_shipment: true, shipment_status: 'at_origin' }, { eligible: true, situation: 'in_transit' }],
    ['in transit', { has_shipment: true, shipment_status: 'in_transit', logistics_status: 'ready_for_dispatch' }, { eligible: true, situation: 'in_transit' }],
    ['at the agency', { has_shipment: true, shipment_status: 'at_destination' }, { eligible: true, situation: 'at_destination' }],
  ])('%s', (_name, over, expected) => {
    expect(previewEligibility({ ...base, ...over })).toEqual(expected)
  })
})
