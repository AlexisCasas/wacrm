import { beforeEach, describe, expect, it, vi } from 'vitest'

const state = vi.hoisted(() => ({ role: 'agent', operational: 'commercial' as string | null, rows: {} as Record<string, unknown[]>, writes: [] as unknown[] }))

vi.mock('@/lib/auth/account', async (original) => {
  const real = await original<typeof import('@/lib/auth/account')>()
  return {
    ...real,
    requireRole: vi.fn(async () => ({
      role: state.role,
      accountId: 'acc',
      userId: 'me',
      supabase: { from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { operational_role: state.operational } }) }) }) }) },
    })),
  }
})

vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    rpc: async () => ({ data: [], error: null }),
    from: (table: string) => {
      const q: Record<string, unknown> = {}
      for (const m of ['select', 'eq', 'in', 'order', 'limit']) q[m] = () => q
      q.delete = () => { state.writes.push({ delete: table }); return q }
      q.upsert = async (row: unknown) => { state.writes.push(row); return { error: null } }
      q.then = (resolve: (v: unknown) => unknown) => resolve({ data: state.rows[table] ?? [], error: null })
      return q
    },
  }),
}))

import { GET, PUT } from './route'

const put = (body: unknown) => PUT(new Request('http://x', { method: 'PUT', body: JSON.stringify(body) }))

beforeEach(() => {
  state.role = 'admin'
  state.operational = null
  state.writes = []
  state.rows = { profiles: [{ user_id: 'seller', full_name: 'S' }], meta_ads_ads: [{ ad_id: '1' }], meta_ads_campaigns: [] }
})

describe('campaign sellers API', () => {
  it('refuses a commercial agent', async () => {
    state.role = 'agent'
    state.operational = 'commercial'
    expect((await GET()).status).toBe(403)
    expect((await put({ campaign_id: '2000001', seller_user_id: 'seller' })).status).toBe(403)
    expect(state.writes).toEqual([])
  })

  it('lets a supervisor agent configure', async () => {
    state.role = 'agent'
    state.operational = 'supervisor'
    expect((await put({ campaign_id: '2000001', seller_user_id: 'seller' })).status).toBe(200)
    expect(state.writes).toMatchObject([{ account_id: 'acc', campaign_id: '2000001', seller_user_id: 'seller', updated_by: 'me' }])
  })

  it('refuses a member who cannot sell', async () => {
    expect((await put({ campaign_id: '2000001', seller_user_id: 'logistics-user' })).status).toBe(422)
    expect(state.writes).toEqual([])
  })

  it('refuses a campaign of another account', async () => {
    state.rows.meta_ads_ads = []
    expect((await put({ campaign_id: '2000001', seller_user_id: 'seller' })).status).toBe(404)
  })

  it('removes the seller with null and rejects a malformed request', async () => {
    expect((await put({ campaign_id: '2000001', seller_user_id: null })).status).toBe(200)
    expect(state.writes).toEqual([{ delete: 'meta_campaign_sellers' }])
    expect((await put({ campaign_id: 'x', seller_user_id: null })).status).toBe(400)
  })
})
