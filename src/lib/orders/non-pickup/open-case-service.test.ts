import { describe, expect, it, vi } from 'vitest'
import type { AccountContext } from '@/lib/auth/account'
import { openNonPickupCase } from './open-case-service'

vi.mock('@/lib/orders/logistics/access', () => ({
  resolveLogisticsAccess: vi.fn(async () => ({ kind: 'ok' })),
  denyUnlessLogisticsInDatabase: vi.fn(async () => null),
}))
const orderId = '11111111-2222-4333-8444-555555555555'
const caseId = '22222222-3333-4444-8555-666666666666'
const payload = { order_id: orderId, reason: 'Llegada verificada D+20' }
function deps(enabled = true, result: unknown = { ok: true, created: true, case_id: caseId, row_version: 1 }) {
  const rpc = vi.fn(async () => ({ data: result, error: null }))
  const maybeSingle = vi.fn(async () => ({ data: { enabled }, error: null }))
  const from = vi.fn(() => ({ select: () => ({ eq: () => ({ maybeSingle }) }) }))
  const ctx = { accountId: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
    userId: 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff' } as AccountContext
  return { rpc, from, ctx, admin: { rpc, from } }
}
describe('F3-NR-02 case opener', () => {
  it('fails closed on client identity fields and malformed order', async () => {
    const d = deps()
    expect(await openNonPickupCase(d.ctx, d.admin as never, { ...payload, account_id: 'other' })).toMatchObject({ ok: false, status: 400 })
    expect(await openNonPickupCase(d.ctx, d.admin as never, { ...payload, order_id: 'bad' })).toMatchObject({ ok: false, status: 400 })
    expect(d.rpc).not.toHaveBeenCalled()
  })
  it('keeps the feature off without enabled account settings', async () => {
    const d = deps(false)
    expect(await openNonPickupCase(d.ctx, d.admin as never, payload)).toMatchObject({ ok: false, status: 403 })
    expect(d.rpc).not.toHaveBeenCalled()
  })
  it('uses the session account and actor instead of browser identity', async () => {
    const d = deps()
    expect(await openNonPickupCase(d.ctx, d.admin as never, payload)).toMatchObject({ ok: true, status: 201 })
    expect(d.rpc).toHaveBeenCalledWith('open_non_pickup_case', {
      p_account: d.ctx.accountId, p_actor: d.ctx.userId, p_order: orderId,
      p_reason: payload.reason,
    })
  })
  it('supports idempotent replay and refuses ineligible episodes', async () => {
    const d = deps(true, { ok: true, created: false, case_id: caseId, row_version: 2 })
    expect(await openNonPickupCase(d.ctx, d.admin as never, payload)).toMatchObject({ ok: true, status: 200 })
    const e = deps(true, { ok: false, reason: 'not_eligible' })
    expect(await openNonPickupCase(e.ctx, e.admin as never, payload)).toMatchObject({ ok: false, status: 409 })
  })
  it('refuses malformed privileged success responses', async () => {
    const d = deps(true, { ok: true, created: true, case_id: 'foreign', row_version: 1 })
    expect(await openNonPickupCase(d.ctx, d.admin as never, payload)).toMatchObject({ ok: false, status: 500 })
  })
})
