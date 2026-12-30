import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const state = vi.hoisted(() => ({ tables: {} as Record<string, unknown> }))

vi.mock('@/lib/orders/logistics/http', () => ({
  authorize: async () => ({ ok: true, ctx: { userId: 'user', accountId: 'account' } }),
}))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    from: (table: string) => {
      const answer = { data: state.tables[table] ?? null, error: null }
      const query: Record<string, unknown> = {
        maybeSingle: async () => answer,
        then: (resolve: (v: unknown) => unknown) => Promise.resolve(answer).then(resolve),
      }
      for (const method of ['select', 'eq', 'is', 'in', 'order', 'limit']) query[method] = () => query
      return query
    },
    rpc: async () => ({ data: null, error: null }),
  }),
}))

import { GET } from './route'

const ORDER = '11111111-1111-4111-8111-111111111111'
const candidate = (number: string) => ({
  id: 'candidate', status: 'pending_review', reason: 'other', row_version: 2, reviewed_at: '2026-12-30T00:00:00Z',
  reviewed_guide_number: number, reviewed_guide_code: 'ABC1', reviewed_destination: 'Lima', reviewed_dni: '44556677',
})

function seed(role: string, packagingMode: string, candidates: unknown[] = []) {
  state.tables = {
    order_confirmations: { id: ORDER, destination: 'Lima' },
    order_logistics: { status: 'ready_for_dispatch', packaging_mode: packagingMode, voucher_document_id: 'v1', version: 2 },
    order_shipments: { tracking_state: 'active', logistic_status: null, identifier_version: 1, tracking_number: '12345678', tracking_code: 'ABC1' },
    order_logistics_settings: { shalom_voucher_replacement_enabled: true },
    order_voucher_replacement_candidates: candidates,
    order_cancellations: [], order_finalizations: [], order_manual_deliveries: [],
    order_template_dispatches: [], order_customer_template_dispatches: [], order_shipment_voucher_messages: [],
    profiles: { operational_role: role },
  }
}

const read = async () => (await GET(new Request('http://test'), { params: Promise.resolve({ orderId: ORDER }) })).json()

describe('voucher replacement preflight: processed orders', () => {
  beforeEach(() => {
    for (const name of ['PREVIEW', 'WRITE_ENABLED', 'ACTIVATE_ENABLED']) {
      vi.stubEnv('WACRM_SHALOM_VOUCHER_REPLACEMENT_' + name, 'true')
    }
  })
  afterEach(() => vi.unstubAllEnvs())

  it('offers the replacement to Logistics when there was no packaging step', async () => {
    seed('logistics', 'voucher_direct')
    expect((await read()).staging_enabled).toBe(true)
  })

  it('keeps a packed order Supervisor-only', async () => {
    seed('logistics', 'standard')
    expect((await read()).staging_enabled).toBe(false)
    seed('supervisor', 'standard')
    expect((await read()).staging_enabled).toBe(true)
  })

  it('lets Logistics activate only when the guide stays the same', async () => {
    seed('logistics', 'voucher_direct', [candidate('12345678')])
    expect(await read()).toMatchObject({ activation_enabled: true, guide_change_requires_supervisor: false })
    seed('logistics', 'voucher_direct', [candidate('87654321')])
    expect(await read()).toMatchObject({ activation_enabled: false, guide_change_requires_supervisor: true })
    seed('supervisor', 'voucher_direct', [candidate('87654321')])
    expect(await read()).toMatchObject({ activation_enabled: true, guide_change_requires_supervisor: false })
  })
})
