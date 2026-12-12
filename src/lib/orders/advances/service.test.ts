import { describe, expect, it, vi } from 'vitest'

import { listAdvances, readAdvance, recordAdvanceDecision } from './service'

const ORDER = '22222222-2222-4222-8222-222222222222'
const ctx = { accountId: 'a', userId: 'u', supabase: { from: () => { throw new Error('not used') } } } as never
const admin = (data: unknown, error: { code: string; message?: string } | null = null) => {
  const rpc = vi.fn(async (_name: string, _args: Record<string, unknown>) => ({ data, error }))
  return { rpc, client: { rpc, from: vi.fn() } as never }
}
const body = { request_key: 'decision-key-1', expected_version: 0, decision: 'yes', planned_amount: '12,50', reason: 'acordado', support: '' }

describe('advance decision', () => {
  it('sends only server-side identity and a normalised amount', async () => {
    const s = admin({ ok: true, version: 1, replayed: false })
    expect(await recordAdvanceDecision(ctx, s.client, ORDER, { ...body, account_id: 'other', actor: 'other' })).toMatchObject({ ok: true })
    expect(s.rpc.mock.calls[0][1]).toMatchObject({ p_account: 'a', p_actor: 'u', p_planned_amount: '12.50', p_support: null })
  })

  it.each([
    ['unknown choice', { decision: 'maybe' }],
    ['yes without amount', { planned_amount: '' }],
    ['zero amount', { planned_amount: '0' }],
    ['no without support', { decision: 'no', planned_amount: '' }],
    ['pending with amount', { decision: 'pending' }],
    ['no reason', { reason: ' ' }],
    ['no version', { expected_version: undefined }],
  ])('refuses %s before calling the database', async (_label, over) => {
    const s = admin({ ok: true, version: 1 })
    expect(await recordAdvanceDecision(ctx, s.client, ORDER, { ...body, ...over })).toMatchObject({ status: 400 })
    expect(s.rpc).not.toHaveBeenCalled()
  })

  it('passes business refusals and the feature switch through', async () => {
    expect(await recordAdvanceDecision(ctx, admin({ ok: false, reason: 'exceeds_paid' }).client, ORDER, body)).toMatchObject({ status: 409, error: 'exceeds_paid' })
    expect(await recordAdvanceDecision(ctx, admin(null, { code: '42501', message: 'feature_disabled' }).client, ORDER, body)).toMatchObject({ status: 403, error: 'feature_disabled' })
    expect(await recordAdvanceDecision(ctx, admin(null, { code: '42501', message: 'forbidden' }).client, ORDER, body)).toMatchObject({ status: 403, error: 'forbidden' })
  })

  it('pages the tray and refuses an unknown filter', async () => {
    const rows = Array.from({ length: 26 }, (_, i) => ({ order_id: `o${i}`, paid_confirmed: '1', refunded: '0', planned_amount: null }))
    const page = await listAdvances(ctx, admin(rows).client, null, null)
    expect(page).toMatchObject({ ok: true, body: { next: 'o24' } })
    expect(await listAdvances(ctx, admin(rows).client, 'everything', null)).toMatchObject({ status: 400 })
    expect(await readAdvance(ctx, admin([]).client, ORDER)).toMatchObject({ status: 404 })
  })
})
