import { describe, expect, it, vi } from 'vitest'

import { applyRecoveredUnitAction } from './service'

vi.mock('@/lib/orders/non-pickup/gate', () => ({ refuseNonPickup: async () => null }))

const ID = '33333333-3333-4333-8333-333333333333'
const ctx = { accountId: 'a', userId: 'u' } as never
const admin = (data: unknown, enabled = true) => {
  const rpc = vi.fn(async (_name: string, _args: Record<string, unknown>) => ({ data, error: null }))
  const q = { select: () => q, eq: () => q, maybeSingle: async () => ({ data: { enabled }, error: null }) }
  return { rpc, client: { rpc, from: () => q } as never }
}
const base = { request_key: 'unit-key-0001', expected_version: 1, reason: 'motivo', unit_id: ID, case_id: ID }
const ok = { ok: true, status: 'reserved', row_version: 2 }

describe('recovered unit actions', () => {
  it('has no way to sell', async () => {
    const s = admin(ok)
    for (const action of ['sell', 'resold', 'authorize', '']) {
      expect(await applyRecoveredUnitAction(ctx, s.client, { ...base, action })).toMatchObject({ status: 400 })
    }
    expect(s.rpc).not.toHaveBeenCalled()
  })

  it('does nothing while the account has the feature off', async () => {
    const s = admin(ok, false)
    expect(await applyRecoveredUnitAction(ctx, s.client, { ...base, action: 'release' })).toMatchObject({ status: 403, error: 'feature_disabled' })
    expect(s.rpc).not.toHaveBeenCalled()
  })

  it('takes identity from the session and normalises the proposal', async () => {
    const s = admin(ok)
    await applyRecoveredUnitAction(ctx, s.client, {
      ...base, action: 'propose', negotiated_price: '95,50', expenses: [{ concept: ' flete ', amount: '12,5' }], new_order_id: '', account_id: 'x',
    })
    expect(s.rpc.mock.calls[0]).toEqual(['save_non_pickup_resale_proposal', expect.objectContaining({
      p_account: 'a', p_actor: 'u', p_negotiated_price: '95.50', p_expenses: [{ concept: 'flete', amount: 12.5 }], p_new_order: null,
    })])
  })

  it('reports the blockers and the area refusals', async () => {
    const blocked = admin({ ok: false, reason: 'blocked', blockers: ['original_pickup'] })
    expect(await applyRecoveredUnitAction(ctx, blocked.client, { ...base, action: 'reserve', held_for: 'x', hours: 24 }))
      .toMatchObject({ status: 409, error: 'blocked', extra: { blockers: ['original_pickup'] } })
    const area = admin({ ok: false, reason: 'logistics_verifier_required' })
    expect(await applyRecoveredUnitAction(ctx, area.client, { ...base, action: 'verify', product_matches: true, condition: 'intact' }))
      .toMatchObject({ status: 403, error: 'logistics_verifier_required' })
  })

  it.each([0, 169, 1.5])('refuses a hold of %s hours', async (hours) => {
    const s = admin(ok)
    expect(await applyRecoveredUnitAction(ctx, s.client, { ...base, action: 'reserve', held_for: 'x', hours })).toMatchObject({ status: 400 })
  })
})
