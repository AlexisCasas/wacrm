import { describe, expect, it, vi } from 'vitest'

import { applyCaseRecord, applyRecoveredUnitAction, getCaseLedger } from './service'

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

describe('records about a returned case', () => {
  const expense = { action: 'expense', case_id: ID, request_key: 'record-key-01', concept: 'storage', amount: '12,5', spent_on: '2026-12-01', reference: ' boleta 1 ' }

  it('takes identity from the session and normalises the expense', async () => {
    const s = admin({ ok: true, replayed: false })
    expect(await applyCaseRecord(ctx, s.client, { ...expense, account_id: 'x' })).toMatchObject({ status: 200 })
    expect(s.rpc.mock.calls[0]).toEqual(['record_non_pickup_expense', expect.objectContaining({
      p_account: 'a', p_actor: 'u', p_amount: '12.5', p_reference: 'boleta 1',
    })])
  })

  it('has no action that charges, refunds or sells', async () => {
    const s = admin({ ok: true })
    for (const action of ['charge', 'refund', 'transfer', 'sell']) {
      expect(await applyCaseRecord(ctx, s.client, { ...expense, action })).toMatchObject({ status: 400 })
    }
    expect(await applyCaseRecord(ctx, s.client, { ...expense, concept: 'commission' })).toMatchObject({ status: 400 })
    expect(await applyCaseRecord(ctx, s.client, { ...expense, amount: '0' })).toMatchObject({ status: 400 })
    expect(s.rpc).not.toHaveBeenCalled()
  })

  it('only the Supervisor lifts the block of a customer who came back', async () => {
    const s = admin({ ok: false, reason: 'supervisor_required' })
    expect(await applyCaseRecord(ctx, s.client, { action: 'customer_dismissed', case_id: ID, request_key: 'record-key-02', reason: 'no era' }))
      .toMatchObject({ status: 403, error: 'supervisor_required' })
    expect(s.rpc.mock.calls[0][1]).toMatchObject({ p_kind: 'dismissed' })
  })

  it('does nothing while the feature is off', async () => {
    const s = admin({ ok: true }, false)
    expect(await applyCaseRecord(ctx, s.client, expense)).toMatchObject({ status: 403, error: 'feature_disabled' })
    expect(await getCaseLedger(ctx, s.client, ID)).toMatchObject({ status: 403 })
    expect(s.rpc).not.toHaveBeenCalled()
  })

  it('returns the money of a case as numbers and hides a case that is not there', async () => {
    const s = admin({ ok: true, paid_confirmed: '50.00', refunded: '0', expenses_total: '12.50', expenses: [{ id: 'e', amount: '12.50' }] })
    expect(await getCaseLedger(ctx, s.client, ID)).toMatchObject({ body: { paid_confirmed: 50, expenses_total: 12.5, expenses: [{ amount: 12.5 }] } })
    expect(await getCaseLedger(ctx, admin({ ok: false }).client, ID)).toMatchObject({ status: 404 })
    expect(await getCaseLedger(ctx, s.client, 'x')).toMatchObject({ status: 400 })
  })
})
