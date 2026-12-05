import { describe, expect, it, vi } from 'vitest'
import type { AccountContext } from '@/lib/auth/account'
import { readNonPickupCases } from './read-service'

vi.mock('@/lib/orders/logistics/access', () => ({
  resolveLogisticsAccess: vi.fn(async () => ({ kind: 'ok' })),
  denyUnlessLogisticsInDatabase: vi.fn(async () => null),
}))

const orderId = '11111111-2222-4333-8444-555555555555'
function deps(enabled: boolean, rows: unknown[] = []) {
  const maybeSingle = vi.fn(async () => ({ data: { enabled }, error: null }))
  const eq = vi.fn(() => ({ maybeSingle }))
  const select = vi.fn(() => ({ eq }))
  const from = vi.fn(() => ({ select }))
  const rpc = vi.fn(async () => ({ data: rows, error: null }))
  const ctx = { accountId: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', supabase: { from }, userId: orderId, role: 'agent' } as unknown as AccountContext
  return { ctx, admin: { rpc, from }, rpc, from }
}
const row = { order_id: orderId, arrival_date: '2026-11-15', date_basis: 'calendar_date',
  outcome: 'eligible', age_bucket: 'review_offer', days_since_arrival: 20, management_status: 'offered', case_id: '22222222-3333-4444-8555-666666666666', row_version: 2 }

describe('F3-NR-04 server-only read contract', () => {
  it('rejects browser-controlled identity before any privileged call', async () => {
    const d = deps(true)
    const result = await readNonPickupCases(d.ctx, d.admin as never, new URLSearchParams('account_id=other'))
    expect(result).toMatchObject({ ok: false, status: 400 })
    expect(d.rpc).not.toHaveBeenCalled()
  })
  it('fails closed when the feature is disabled', async () => {
    const d = deps(false)
    const result = await readNonPickupCases(d.ctx, d.admin as never, new URLSearchParams())
    expect(result).toMatchObject({ ok: false, status: 403 })
    expect(d.rpc).not.toHaveBeenCalled()
    expect(d.from).toHaveBeenCalledWith('non_pickup_case_settings')
  })
  it('passes only the session account and bounded parameters to the RPC', async () => {
    const d = deps(true, [row])
    const result = await readNonPickupCases(d.ctx, d.admin as never, new URLSearchParams('filter=review_offer&limit=5'))
    expect(result).toMatchObject({ ok: true, body: { cases: [row], next_cursor: null } })
    expect(d.rpc).toHaveBeenCalledWith('list_non_pickup_age_candidates', {
      p_account: d.ctx.accountId, p_filter: 'review_offer', p_after: null, p_limit: 5,
    })
  })
  it('does not leak unrecognized fields from a privileged RPC', async () => {
    const d = deps(true, [{ ...row, customer_phone: 'private' }])
    const result = await readNonPickupCases(d.ctx, d.admin as never, new URLSearchParams())
    expect(result.ok).toBe(true)
    if (result.ok) expect(JSON.stringify(result.body)).not.toContain('private')
  })
  it('fails closed on mismatched case version and identifier', async () => {
    const d = deps(true, [{ ...row, case_id: null }])
    expect(await readNonPickupCases(d.ctx, d.admin as never, new URLSearchParams())).toMatchObject({ ok: false, status: 500 })
  })
  it('rejects malformed privileged results instead of returning them', async () => {
    const d = deps(true, [{ ...row, order_id: 'bad-id' }])
    expect(await readNonPickupCases(d.ctx, d.admin as never, new URLSearchParams())).toMatchObject({ ok: false, status: 500 })
  })
})
