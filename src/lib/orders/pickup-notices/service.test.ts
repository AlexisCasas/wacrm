// Fase 3 · F3-02B: who gets in, and that no operation of the screen can send or switch anything on.
import { beforeEach, describe, expect, it, vi } from 'vitest'

const access = vi.fn()
const denied = vi.fn()
vi.mock('@/lib/orders/logistics/access', () => ({ resolveLogisticsAccess: () => access(), denyUnlessLogisticsInDatabase: () => denied() }))

import { actOnPickupNotice, parseView, preparePickupNotices, refusePickupNotices, simulatePickupNotices } from './service'

const ctx = { accountId: 'acc', userId: 'user', role: 'agent', supabase: {} } as never
const NOTICE = '11111111-1111-4111-8111-111111111111'

function fakeAdmin(enabled: boolean, answer: unknown = { ok: true, status: 'pending' }) {
  const rpc = vi.fn(async () => ({ data: answer, error: null }))
  const q = { select: () => q, eq: () => q, maybeSingle: async () => ({ data: { enabled }, error: null }) }
  return { admin: { from: () => q, rpc } as never, rpc }
}

beforeEach(() => {
  access.mockResolvedValue({ kind: 'ok' })
  denied.mockResolvedValue(null)
})

describe('the gate', () => {
  it('is closed for an account that has not been switched on', async () => {
    expect(await refusePickupNotices(ctx, fakeAdmin(false).admin)).toMatchObject({ status: 403, error: 'feature_disabled' })
  })

  it('is closed for another area, whatever the switch', async () => {
    access.mockResolvedValue({ kind: 'forbidden' })
    const { admin, rpc } = fakeAdmin(true)
    expect(await preparePickupNotices(ctx, admin)).toMatchObject({ status: 403, error: 'operational_role_required' })
    expect(await simulatePickupNotices(ctx, admin)).toMatchObject({ status: 403 })
    expect(await actOnPickupNotice(ctx, admin, NOTICE, 'retry')).toMatchObject({ status: 403 })
    expect(rpc).not.toHaveBeenCalled()
  })

  it('asks the database too', async () => {
    denied.mockResolvedValue({ status: 404, error: 'not_found' })
    expect(await refusePickupNotices(ctx, fakeAdmin(true).admin)).toMatchObject({ status: 404 })
  })
})

describe('operations', () => {
  it('takes account and actor from the session and calls only the preparation', async () => {
    const { admin, rpc } = fakeAdmin(true, { ok: true, created: 2, changed: 0, ready: 0, blocked: 2, has_more: false })
    expect(await preparePickupNotices(ctx, admin)).toMatchObject({ status: 200, body: { created: 2, blocked: 2 } })
    expect(rpc.mock.calls).toEqual([['prepare_shalom_pickup_notices', { p_account: 'acc', p_actor: 'user' }]])
  })

  it('refuses an action that does not exist, such as sending', async () => {
    const { admin, rpc } = fakeAdmin(true)
    for (const action of ['send', 'approve', 'enable', null]) {
      expect(await actOnPickupNotice(ctx, admin, NOTICE, action)).toMatchObject({ status: 400, error: 'invalid_action' })
    }
    expect(await actOnPickupNotice(ctx, admin, 'x', 'retry')).toMatchObject({ status: 400 })
    expect(rpc).not.toHaveBeenCalled()
  })

  it('reports a permanent error as a conflict', async () => {
    const { admin } = fakeAdmin(true, { ok: false, reason: 'permanent_error' })
    expect(await actOnPickupNotice(ctx, admin, NOTICE, 'retry')).toMatchObject({ status: 409, error: 'permanent_error' })
  })

  it('unknown filters show everything', () => {
    expect(parseView('failed')).toBe('failed')
    expect(parseView('toString')).toBe('all')
    expect(parseView(null)).toBe('all')
  })
})
