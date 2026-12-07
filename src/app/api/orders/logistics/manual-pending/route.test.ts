import { readdirSync, readFileSync } from 'node:fs'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { authorize } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { parseManualPendingPage } from '@/lib/orders/manual-pending-page'
import { GET } from './route'

vi.mock('@/lib/auth/account', () => ({ toErrorResponse: (e: unknown) => { throw e } }))
vi.mock('@/lib/orders/logistics/http', () => ({ authorize: vi.fn() }))
vi.mock('@/lib/orders/logistics/access', () => ({ denyUnlessLogisticsInDatabase: vi.fn() }))
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: vi.fn() }))

const id = (n: number) => `${String(n).repeat(8)}-1111-4111-8111-111111111111`

/** Every status the database allows on a manual packaging row, taken from the LAST migration that defines the CHECK. */
function storedStatuses(): string[] {
  const dir = 'supabase/migrations'
  let values: string[] = []
  for (const file of readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()) {
    const sql = readFileSync(`${dir}/${file}`, 'utf8')
    if (!sql.includes('order_manual_carrier_packaging')) continue
    const match = /CONSTRAINT manual_carrier_packaging_status_check\s+CHECK\s*\(\s*status IN\s*\(([^)]*)\)/i.exec(sql)
    if (match) values = [...match[1].matchAll(/'([a-z_]+)'/g)].map((m) => m[1])
  }
  return values
}

function session(rows: Array<{ status: string | null }>) {
  const found = rows.map((r, i) => ({
    order_id: id(i + 1), manual_agency_name: 'Olva', confirmed_at: '2026-12-07T10:00:00+00:00', manual_packaging_status: r.status,
  }))
  const headers = found.map((r) => ({
    id: r.order_id, confirmed_at: r.confirmed_at, customer_name: 'Cliente', product: 'Producto', quantity: 1, price: 10,
    seller_name: 'V', order_status: 'confirmed', delivery_status: 'held', agency: '', destination: 'Lima', department: null, conversation_id: null,
  }))
  const query = (data: unknown) => {
    const chain = { select: () => chain, eq: () => chain, in: () => chain, order: () => chain,
      then: (resolve: (v: unknown) => unknown) => resolve({ data, error: null }) }
    return chain
  }
  const supabase = {
    rpc: vi.fn().mockResolvedValue({ data: found, error: null }),
    from: (table: string) => query(table === 'order_confirmations' ? headers : []),
  }
  vi.mocked(authorize).mockResolvedValue({ ok: true, ctx: { supabase, accountId: 'acc', userId: 'u' } } as never)
}

const get = () => GET(new Request('http://localhost/api/orders/logistics/manual-pending?limit=20'))

beforeEach(() => {
  vi.mocked(denyUnlessLogisticsInDatabase).mockResolvedValue(null as never)
})

describe('GET /api/orders/logistics/manual-pending', () => {
  it('lists a restarted packaging as pending, together with the other orders', async () => {
    session([{ status: null }, { status: 'restarted' }, { status: 'packing' }, { status: 'processed' }])
    const res = await get()
    expect(res.status).toBe(200)
    const page = parseManualPendingPage(await res.json())
    expect(page?.orders.map((o) => o.manual_tracking_status)).toEqual(['pending', 'pending', 'packing', 'processed'])
  })

  it('produces a page the browser accepts for every non-finalized status the database allows', async () => {
    const statuses = storedStatuses()
    expect(statuses).toEqual(expect.arrayContaining(['packing', 'processed', 'finalized', 'restarted']))
    for (const status of statuses.filter((s) => s !== 'finalized')) {
      session([{ status }])
      const res = await get()
      expect(res.status, status).toBe(200)
      expect(parseManualPendingPage(await res.json()), status).not.toBeNull()
    }
  })

  it('answers 503 and logs, never 200, for a status it does not know', async () => {
    const log = vi.spyOn(console, 'error').mockImplementation(() => {})
    session([{ status: 'something_new' }])
    const res = await get()
    expect(res.status).toBe(503)
    expect(await res.json()).toEqual({ error: 'manual_pending_inconsistent' })
    expect(log).toHaveBeenCalledWith('[manual-pending] unknown packaging status')
    log.mockRestore()
  })

  it('keeps the 403 for a caller without logistics access', async () => {
    session([])
    vi.mocked(denyUnlessLogisticsInDatabase).mockResolvedValue({ error: 'forbidden', status: 403 } as never)
    expect((await get()).status).toBe(403)
  })
})
