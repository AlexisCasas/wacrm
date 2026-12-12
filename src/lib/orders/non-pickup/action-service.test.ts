import { describe, expect, it, vi } from 'vitest'
import type { AccountContext } from '@/lib/auth/account'
import { applyNonPickupAction } from './action-service'

vi.mock('@/lib/orders/logistics/access', () => ({
  resolveLogisticsAccess: vi.fn(async () => ({ kind: 'ok' })),
  denyUnlessLogisticsInDatabase: vi.fn(async () => null),
}))

const caseId = '11111111-2222-4333-8444-555555555555'
const payload = { action: 'mark_offered', expected_version: 1, request_key: 'safe_request_001', reason: 'Evaluación registrada' }
function deps(enabled: boolean, result: unknown = { ok: true, changed: true, replayed: false, row_version: 2, case_id: caseId, status: 'offered' }) {
  const maybeSingle = vi.fn(async () => ({ data: { enabled }, error: null }))
  const eq = vi.fn(() => ({ maybeSingle }))
  const select = vi.fn(() => ({ eq }))
  const from = vi.fn(() => ({ select }))
  const rpc = vi.fn(async () => ({ data: result, error: null }))
  const ctx = { userId: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
    accountId: 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff', supabase: {} } as AccountContext
  return { ctx, admin: { rpc, from }, rpc, from }
}
describe('F3-NR-02 fail-closed server action boundary', () => {
  it('rejects all client supplied account/actor fields', async () => {
    const d = deps(true)
    const result = await applyNonPickupAction(d.ctx, d.admin as never, caseId, { ...payload, account_id: 'other' })
    expect(result).toMatchObject({ ok: false, status: 400 })
    expect(d.rpc).not.toHaveBeenCalled()
  })
  it('refuses disabled flags without a privileged mutation', async () => {
    const d = deps(false)
    expect(await applyNonPickupAction(d.ctx, d.admin as never, caseId, payload)).toMatchObject({ ok: false, status: 403 })
    expect(d.rpc).not.toHaveBeenCalled()
  })
  it('uses only server session identity and expected version', async () => {
    const d = deps(true)
    expect(await applyNonPickupAction(d.ctx, d.admin as never, caseId, payload)).toMatchObject({ ok: true, body: { status: 'offered', row_version: 2 } })
    expect(d.rpc).toHaveBeenCalledWith('apply_non_pickup_case_action', {
      p_account: d.ctx.accountId, p_actor: d.ctx.userId, p_case: caseId,
      p_request_key: payload.request_key, p_expected_version: 1,
      p_action: 'mark_offered', p_reason: payload.reason, p_assignee: null,
    })
  })
  it('does not accept a physical return without its evidence file, nor a referral without a colleague', async () => {
    const d = deps(true)
    expect(await applyNonPickupAction(d.ctx, d.admin as never, caseId, { ...payload, action: 'confirm_return' }))
      .toMatchObject({ ok: false, status: 400 })
    expect(await applyNonPickupAction(d.ctx, d.admin as never, caseId, { ...payload, action: 'refer' }))
      .toMatchObject({ ok: false, status: 400 })
    expect(d.rpc).not.toHaveBeenCalled()
  })
  it('maps conflicting versions to 409 and does not invent a successful write', async () => {
    const d = deps(true, { ok: false, reason: 'stale_version', row_version: 5 })
    expect(await applyNonPickupAction(d.ctx, d.admin as never, caseId, payload)).toMatchObject({ ok: false, status: 409 })
  })
  it('refuses unexpected privileged responses or foreign case identifiers', async () => {
    const d = deps(true, { ok: true, changed: true, replayed: false, row_version: 2, case_id: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee' })
    expect(await applyNonPickupAction(d.ctx, d.admin as never, caseId, payload)).toMatchObject({ ok: false, status: 500 })
  })
})
