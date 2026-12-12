import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

import {
  deriveOrderUiStatus,
  FINANCIAL_FILTERS,
  isFinancialFilter,
  isOrderUiStatus,
  ORDER_STATES,
  pickRepresentativeOrder,
  type OrderUiStatus,
} from './order-state'

// The SQL function public.order_ui_status() is the source of truth; this TypeScript mapping must say exactly the same.
describe('order state mapping', () => {
  it('Confirmado: no shipment and no logistics row, or pending_voucher', () => {
    expect(deriveOrderUiStatus({})).toBe('confirmed')
    expect(deriveOrderUiStatus({ logisticsStatus: null })).toBe('confirmed')
    expect(deriveOrderUiStatus({ logisticsStatus: 'pending_voucher' })).toBe('confirmed')
  })

  it.each(['voucher_validated', 'packing', 'ready_for_dispatch'])('Procesados: logistics %s without a shipment needs the voucher template sent', (logisticsStatus) => {
    expect(deriveOrderUiStatus({ logisticsStatus, voucherNoticeSent: true })).toBe('processed')
    expect(deriveOrderUiStatus({ logisticsStatus, voucherNoticeSent: false })).toBe('confirmed')
    expect(deriveOrderUiStatus({ logisticsStatus })).toBe('confirmed')
    expect(deriveOrderUiStatus({ logisticsStatus: 'pending_voucher', voucherNoticeSent: true })).toBe('confirmed')
  })

  it('the carrier\'s "at origin" alone is not processed; with both conditions it is', () => {
    expect(deriveOrderUiStatus({ shipmentLogisticStatus: 'at_origin', shipmentTrackingState: 'active' })).toBe('confirmed')
    expect(deriveOrderUiStatus({ logisticsStatus: 'pending_voucher', shipmentLogisticStatus: 'at_origin' })).toBe('confirmed')
    expect(deriveOrderUiStatus({ logisticsStatus: 'ready_for_dispatch', shipmentLogisticStatus: 'at_origin', voucherNoticeSent: false })).toBe('confirmed')
    expect(deriveOrderUiStatus({ logisticsStatus: 'ready_for_dispatch', shipmentLogisticStatus: 'at_origin', voucherNoticeSent: true })).toBe('processed')
  })

  it('a registered shipment that Shalom has not classified yet stays at its logistics state', () => {
    expect(deriveOrderUiStatus({ logisticsStatus: 'ready_for_dispatch', voucherNoticeSent: true, shipmentLogisticStatus: null, shipmentTrackingState: 'active' })).toBe('processed')
    expect(deriveOrderUiStatus({ logisticsStatus: 'ready_for_dispatch', shipmentLogisticStatus: null, shipmentTrackingState: 'active' })).toBe('confirmed')
  })

  it('En tránsito / En destino', () => {
    expect(deriveOrderUiStatus({ shipmentLogisticStatus: 'in_transit', shipmentTrackingState: 'active' })).toBe('in_transit')
    expect(deriveOrderUiStatus({ shipmentLogisticStatus: 'at_destination', shipmentTrackingState: 'active' })).toBe('at_destination')
  })

  it('Finalizado: delivered logistic status or delivered tracking state', () => {
    expect(deriveOrderUiStatus({ shipmentLogisticStatus: 'delivered', shipmentTrackingState: 'delivered' })).toBe('finalized')
    expect(deriveOrderUiStatus({ shipmentTrackingState: 'delivered' })).toBe('finalized')
  })

  it('No encontrado en Shalom: requires_attention + order error not_found / order_not_available', () => {
    const base = { shipmentTrackingState: 'requires_attention', shipmentErrorKind: 'order' }
    expect(deriveOrderUiStatus({ ...base, shipmentErrorCode: 'not_found' })).toBe('not_found')
    expect(deriveOrderUiStatus({ ...base, shipmentErrorCode: 'order_not_available' })).toBe('not_found')
  })

  it('requires_attention for any OTHER reason is not "not found"', () => {
    expect(deriveOrderUiStatus({ shipmentTrackingState: 'requires_attention', shipmentErrorKind: 'credentials', shipmentErrorCode: 'credentials', logisticsStatus: 'packing', voucherNoticeSent: true })).toBe('processed')
    expect(deriveOrderUiStatus({ shipmentTrackingState: 'requires_attention', shipmentErrorKind: 'order', shipmentErrorCode: 'invalid_identifier' })).toBe('confirmed')
    expect(deriveOrderUiStatus({ shipmentTrackingState: 'requires_attention', shipmentErrorKind: 'integration', shipmentErrorCode: 'not_found' })).toBe('confirmed')
    expect(deriveOrderUiStatus({ shipmentTrackingState: 'active', shipmentErrorKind: 'order', shipmentErrorCode: 'not_found' })).toBe('confirmed')
  })

  describe('precedence: finalized > not_found > at_destination > in_transit > processed > confirmed', () => {
    it('finalized beats not_found, destination, transit and logistics', () => {
      expect(deriveOrderUiStatus({ shipmentLogisticStatus: 'delivered', shipmentTrackingState: 'delivered', shipmentErrorKind: 'order', shipmentErrorCode: 'not_found', logisticsStatus: 'packing' })).toBe('finalized')
    })
    it('not_found beats a stale at_destination / in_transit status', () => {
      for (const shipmentLogisticStatus of ['at_destination', 'in_transit', 'at_origin']) {
        expect(deriveOrderUiStatus({ shipmentLogisticStatus, shipmentTrackingState: 'requires_attention', shipmentErrorKind: 'order', shipmentErrorCode: 'not_found' })).toBe('not_found')
      }
    })
    it('at_destination beats in_transit-era logistics, and shipment beats logistics', () => {
      expect(deriveOrderUiStatus({ shipmentLogisticStatus: 'at_destination', logisticsStatus: 'ready_for_dispatch' })).toBe('at_destination')
      expect(deriveOrderUiStatus({ shipmentLogisticStatus: 'in_transit', logisticsStatus: 'voucher_validated' })).toBe('in_transit')
    })
  })

  it('never produces an integration delivery state', () => {
    const forbidden = ['held', 'pending', 'sending', 'sent', 'acknowledged', 'failed', 'dead']
    for (const state of ORDER_STATES) expect(forbidden).not.toContain(state)
  })

  it('exposes exactly the six visible states and the four Cobranza filters', () => {
    expect([...ORDER_STATES]).toEqual(['confirmed', 'processed', 'in_transit', 'at_destination', 'not_found', 'finalized'])
    expect([...FINANCIAL_FILTERS]).toEqual(['balance', 'unpaid', 'partially_paid', 'paid'])
    expect(isOrderUiStatus('in_transit')).toBe(true)
    expect(isOrderUiStatus('held')).toBe(false)
    expect(isFinancialFilter('balance')).toBe(true)
    expect(isFinancialFilter('delivered')).toBe(false)
  })
})

describe('representative order of a conversation with several orders', () => {
  const o = (id: string, confirmedAt: string, status: OrderUiStatus) => ({ id, confirmedAt, status })

  it('a single order is itself; no orders is null', () => {
    expect(pickRepresentativeOrder([o('a', '2026-11-01', 'confirmed')])?.id).toBe('a')
    expect(pickRepresentativeOrder([])).toBeNull()
  })
  it('the most recent order wins', () => {
    expect(pickRepresentativeOrder([o('a', '2026-11-01', 'in_transit'), o('b', '2026-11-05', 'confirmed')])?.id).toBe('b')
  })
  it('an open order beats a more recent finalized one', () => {
    expect(pickRepresentativeOrder([o('a', '2026-11-01', 'in_transit'), o('b', '2026-11-09', 'finalized')])?.id).toBe('a')
  })
  it('when every order is finalized the most recent wins', () => {
    expect(pickRepresentativeOrder([o('a', '2026-11-01', 'finalized'), o('b', '2026-11-09', 'finalized')])?.id).toBe('b')
  })
  it('same instant: the highest id wins, whatever the input order', () => {
    const a = o('a', '2026-11-01T10:00:00Z', 'confirmed')
    const b = o('b', '2026-11-01T10:00:00Z', 'confirmed')
    expect(pickRepresentativeOrder([a, b])?.id).toBe('b')
    expect(pickRepresentativeOrder([b, a])?.id).toBe('b')
  })
})

describe('the SQL function says the same thing', () => {
  const sql = readFileSync(join(process.cwd(), 'supabase/migrations/20261206000002_order_state_filters.sql'), 'utf8')
  const body = sql.slice(sql.indexOf('create or replace function public.order_ui_status'), sql.indexOf('comment on function public.order_ui_status'))

  it('keeps the branches in the documented precedence order', () => {
    const order = ["then 'finalized'", "then 'not_found'", "then 'at_destination'", "then 'in_transit'", "then 'processed'", "else 'confirmed'"]
    const positions = order.map((needle) => body.indexOf(needle))
    expect(positions.every((p) => p > 0)).toBe(true)
    expect([...positions].sort((a, b) => a - b)).toEqual(positions)
  })
  it('uses the same triggers as the TypeScript mapping', () => {
    expect(body).toContain("p_shipment_logistic_status = 'delivered' or p_shipment_tracking_state = 'delivered'")
    expect(body).toContain("p_shipment_tracking_state = 'requires_attention'")
    expect(body).toContain("p_shipment_error_kind = 'order'")
    expect(body).toContain("in ('not_found', 'order_not_available')")
    expect(body).toContain("p_shipment_logistic_status = 'at_destination'")
    expect(body).toContain("p_shipment_logistic_status = 'in_transit'")
    expect(body).toContain("p_shipment_logistic_status = 'at_origin'")
    expect(body).toContain("in ('voucher_validated', 'packing', 'ready_for_dispatch')")
  })
  it('is immutable (a pure mapping, safe to index / inline)', () => {
    expect(body).toMatch(/\bimmutable\b/)
  })
})

describe('the mapping after option B (20261207000002)', () => {
  const sql = readFileSync(join(process.cwd(), 'supabase/migrations/20261207000002_processed_requires_voucher_notice.sql'), 'utf8')
  const start = sql.indexOf('create or replace function public.order_ui_status(')
  const body = sql.slice(start, sql.indexOf('$$;', start))

  it('keeps the precedence and no longer treats the carrier\'s at-origin as processed', () => {
    const order = ["then 'finalized'", "then 'not_found'", "then 'at_destination'", "then 'in_transit'", "then 'processed'", "else 'confirmed'"]
    const positions = order.map((needle) => body.indexOf(needle))
    expect(positions.every((p) => p > 0)).toBe(true)
    expect([...positions].sort((a, b) => a - b)).toEqual(positions)
    expect(body).not.toContain("'at_origin'")
    expect(body).toContain("when p_logistics_status in ('voucher_validated', 'packing', 'ready_for_dispatch') then 'processed'")
  })
})
