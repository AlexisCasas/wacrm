import { beforeEach, describe, expect, it, vi } from 'vitest'

const state = {
  role: 'logistics' as string | null,
  flag: true,
  visibleFrom: null as string | null,
  found: true,
  lookupError: false,
  writeError: false,
}
const lookups: Array<{ table: string; eq: Array<[string, unknown]>; gte: Array<[string, unknown]> }> = []
const writes: Array<{ table: string; row: unknown; options: unknown }> = []

const caller = {
  from: (table: string) => {
    const call = { table, eq: [] as Array<[string, unknown]>, gte: [] as Array<[string, unknown]> }
    if (table !== 'profiles') lookups.push(call)
    const b: Record<string, unknown> = {
      select: () => b,
      eq: (c: string, v: unknown) => (call.eq.push([c, v]), b),
      gte: (c: string, v: unknown) => (call.gte.push([c, v]), b),
      maybeSingle: async () => {
        if (table === 'profiles') return { data: { operational_role: state.role }, error: null }
        if (state.lookupError) return { data: null, error: { code: 'X' } }
        return { data: state.found ? { id: call.eq[1][1] } : null, error: null }
      },
    }
    return b
  },
}
const getCurrentAccount = vi.fn()
// No chat was derived here: the plain cutoff applies (the exception is covered in lib/orders/derived-visibility.test.ts).
vi.mock('@/lib/orders/derived-visibility', () => ({ derivedVisibleOrderIds: async () => [] }))
vi.mock('@/lib/auth/account', () => ({
  getCurrentAccount: () => getCurrentAccount(),
  toErrorResponse: (e: Error) => new Response(JSON.stringify({ error: e.message }), { status: e.message === 'Unauthorized' ? 401 : 500 }),
}))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    from: (table: string) => ({
      select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { logistics_mvp_enabled: state.flag, confirmed_orders_visible_from: state.visibleFrom }, error: null }) }) }),
      upsert: async (row: unknown, options: unknown) => (writes.push({ table, row, options }), { error: state.writeError ? { code: 'X' } : null }),
    }),
  }),
}))

import { POST } from './route'

const ORDER = '11111111-1111-4111-8111-111111111111'
const post = (orderId = ORDER, body?: unknown) =>
  POST(new Request('http://x/api', { method: 'POST', body: body ? JSON.stringify(body) : undefined }), { params: Promise.resolve({ orderId }) })

beforeEach(() => {
  Object.assign(state, { role: 'logistics', flag: true, visibleFrom: null, found: true, lookupError: false, writeError: false })
  lookups.length = 0
  writes.length = 0
  getCurrentAccount.mockResolvedValue({ supabase: caller, userId: 'user-1', accountId: 'acc-1', role: 'agent' })
})

describe('POST /api/orders/confirmed/:orderId/exclusion', () => {
  it.each(['logistics', 'supervisor'])('%s: writes only the exclusion row, idempotently, for the session account and actor', async (role) => {
    state.role = role
    const res = await post(ORDER, { account_id: 'acc-2', excluded_by: 'someone-else' })
    expect(res.status).toBe(200)
    expect(await res.json()).toEqual({ excluded: true })
    expect(lookups).toEqual([{ table: 'order_confirmations', eq: [['account_id', 'acc-1'], ['id', ORDER]], gte: [] }])
    expect(writes).toEqual([
      { table: 'confirmed_order_list_exclusions', row: { account_id: 'acc-1', order_id: ORDER, excluded_by: 'user-1' }, options: { onConflict: 'account_id,order_id', ignoreDuplicates: true } },
    ])
  })

  it('applies the account visibility cutoff to the order lookup', async () => {
    state.visibleFrom = '2026-11-29T05:00:00Z'
    await post()
    expect(lookups[0].gte).toEqual([['confirmed_at', '2026-11-29T05:00:00Z']])
  })

  it.each([
    ['commercial', { role: 'commercial' }, 'agent', 403],
    ['no operational area', { role: null }, 'owner', 403],
    ['viewer with an area', {}, 'viewer', 403],
    ['feature off', { flag: false }, 'agent', 403],
    ['order of another account / unknown / cut off', { found: false }, 'agent', 404],
    ['lookup failure', { lookupError: true }, 'agent', 500],
  ])('%s: rejected and nothing is written', async (_name, over, accountRole, status) => {
    Object.assign(state, over)
    getCurrentAccount.mockResolvedValue({ supabase: caller, userId: 'user-1', accountId: 'acc-1', role: accountRole })
    expect((await post()).status).toBe(status)
    expect(writes).toEqual([])
  })

  it('no session: 401; malformed id: 400; neither writes', async () => {
    expect((await post('1 or 1=1')).status).toBe(400)
    getCurrentAccount.mockRejectedValue(new Error('Unauthorized'))
    expect((await post()).status).toBe(401)
    expect(writes).toEqual([])
  })

  it('a failed write is a 500, never a success', async () => {
    state.writeError = true
    expect((await post()).status).toBe(500)
  })
})
