import { beforeEach, describe, expect, it, vi } from 'vitest'

const h = vi.hoisted(() => ({ rpc: vi.fn(), dispatch: vi.fn(), read: vi.fn() }))
const supabase = { from: () => { const q = { select: () => q, eq: () => q, maybeSingle: async () => ({ data: { id: 'o' }, error: null }) }; return q } }
vi.mock('@/lib/orders/logistics/http', () => ({ authorize: async () => ({ ok: true, ctx: { supabase, accountId: 'a1', userId: 'u1' } }) }))
vi.mock('@/lib/orders/logistics/access', () => ({ denyUnlessLogisticsInDatabase: async () => null }))
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => ({ rpc: h.rpc }) }))
vi.mock('@/lib/rate-limit', () => ({ checkRateLimit: () => ({ success: true }), rateLimitResponse: vi.fn() }))
vi.mock('@/lib/auth/account', () => ({ toErrorResponse: (e: unknown) => { throw e } }))
vi.mock('@/lib/orders/admin-close-followup', () => ({ dispatchAdminCloseFollowups: h.dispatch, readAdminCloseFollowup: h.read }))

import { GET, POST } from './route'
import { POST as RETRY } from './followup/route'

const ORDER = '11111111-1111-4111-8111-111111111111'
const ctx = { params: Promise.resolve({ orderId: ORDER }) }
const req = () => new Request('http://localhost/x', { method: 'POST' })

beforeEach(() => { h.rpc.mockReset(); h.dispatch.mockReset(); h.read.mockReset() })

describe('administrative close and its offers follow-up', () => {
  it('dispatches once, only for the request that performed the transition', async () => {
    h.rpc.mockResolvedValueOnce({ data: { ok: true, changed: true, routing: 'returned' }, error: null })
    expect(await (await POST(req(), ctx)).json()).toEqual({ closed: true, changed: true, routing: 'returned' })
    h.rpc.mockResolvedValueOnce({ data: { ok: true, changed: false }, error: null }) // double click, browser retry, later save
    expect(await (await POST(req(), ctx)).json()).toEqual({ closed: true, changed: false })
    expect(h.dispatch).toHaveBeenCalledTimes(1)
    expect(h.dispatch).toHaveBeenCalledWith({ orderId: ORDER })
  })

  it('a refused closure dispatches nothing', async () => {
    h.rpc.mockResolvedValue({ data: { ok: false, reason: 'order_cancelled' }, error: null })
    expect((await POST(req(), ctx)).status).toBe(409)
    expect(h.dispatch).not.toHaveBeenCalled()
  })

  it('GET adds the follow-up only for accounts that use it', async () => {
    const eligibility = { closed: true, can_close: false }
    h.rpc.mockResolvedValue({ data: eligibility, error: null })
    h.read.mockResolvedValueOnce(undefined)
    expect(await (await GET(req(), ctx)).json()).toEqual(eligibility)
    h.read.mockResolvedValueOnce({ status: 'failed', reason: 'flow_not_found' })
    expect(await (await GET(req(), ctx)).json()).toEqual({ ...eligibility, followup_enabled: true, followup: { status: 'failed', reason: 'flow_not_found' } })
  })

  it('retry: only a closed order, only Logistics/Supervisor', async () => {
    h.rpc.mockResolvedValueOnce({ data: null, error: { code: '42501' } })
    expect((await RETRY(req(), ctx)).status).toBe(403)
    h.rpc.mockResolvedValueOnce({ data: { closed: false }, error: null })
    expect((await RETRY(req(), ctx)).status).toBe(409)
    expect(h.dispatch).not.toHaveBeenCalled()
    h.rpc.mockResolvedValueOnce({ data: { closed: true }, error: null })
    h.read.mockResolvedValue({ status: 'sent', reason: null })
    expect(await (await RETRY(req(), ctx)).json()).toEqual({ followup: { status: 'sent', reason: null } })
    expect(h.dispatch).toHaveBeenCalledWith({ orderId: ORDER, manual: true })
  })
})
