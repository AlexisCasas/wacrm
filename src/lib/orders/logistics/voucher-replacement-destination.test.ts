import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'

import { authorizeReplacementDestination } from './voucher-replacement-destination'

const ctx = {
  accountId: '11111111-1111-4111-8111-111111111111',
  userId: '22222222-2222-4222-8222-222222222222',
}
const orderId = '33333333-3333-4333-8333-333333333333'
const candidateId = '44444444-4444-4444-8444-444444444444'
const approvalId = '55555555-5555-4555-8555-555555555555'
const input = () => ({
  orderId, candidateId, candidateVersion: 2, logisticsVersion: 4,
  shipmentVersion: 1, reason: 'Cambio confirmado con el cliente por llamada',
  customerConfirmed: true,
})
const fake = (data: Record<string, unknown>) => {
  const rpc = vi.fn().mockResolvedValue({ data, error: null })
  return { rpc, admin: { rpc } as unknown as SupabaseClient }
}

describe('SHALOM-VR-05 supervisor destination authorization', () => {
  it('records approval with exact versions but never mutates an order itself', async () => {
    const f = fake({ ok: true, changed: true, authorization_id: approvalId })
    const result = await authorizeReplacementDestination(ctx, f.admin, input())
    expect(result).toEqual({ ok: true, status: 200,
      body: { authorization_id: approvalId, changed: true, activated: false } })
    expect(f.rpc).toHaveBeenCalledWith('authorize_shalom_voucher_destination', {
      p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId,
      p_candidate: candidateId, p_expected_candidate_version: 2,
      p_expected_logistics_version: 4, p_expected_shipment_version: 1,
      p_reason: 'Cambio confirmado con el cliente por llamada', p_ack_customer: true,
    })
  })
  it('rejects missing client acknowledgement or unsupported versions', async () => {
    const f = fake({})
    const bad = [
      { ...input(), customerConfirmed: false },
      { ...input(), reason: 'ok' },
      { ...input(), candidateVersion: -1 },
      { ...input(), logisticsVersion: null },
      { ...input(), shipmentVersion: '1' },
    ]
    for (const item of bad) {
      const res = await authorizeReplacementDestination(ctx, f.admin, item)
      expect(res.ok).toBe(false)
    }
    expect(f.rpc).not.toHaveBeenCalled()
  })
  it('rejects authorization for stale or in-transit candidates', async () => {
    for (const reason of ['stale_candidate', 'stale_guide', 'tracking_advanced', 'supervisor_required']) {
      const f = fake({ ok: false, reason })
      const res = await authorizeReplacementDestination(ctx, f.admin, input())
      expect(res.ok).toBe(false)
      if (!res.ok) expect(res.error).toBe(reason)
    }
  })
  it('retries safely and does not claim to activate V2', async () => {
    const f = fake({ ok: true, changed: false, authorization_id: approvalId })
    const res = await authorizeReplacementDestination(ctx, f.admin, input())
    expect(res.ok).toBe(true)
    if (res.ok) expect(res.body).toMatchObject({ changed: false, activated: false })
  })
})
