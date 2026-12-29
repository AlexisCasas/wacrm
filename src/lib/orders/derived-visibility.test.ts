import { beforeEach, describe, expect, it, vi } from 'vitest'

// "Pedidos confirmados" with a visibility cutoff, through the REAL list and detail routes over an in-memory database.
type Row = Record<string, unknown>
const db: Record<string, Row[]> = {}
const reads: string[] = []
let failing = ''

function from(table: string) {
  reads.push(table)
  const filters: Array<(r: Row) => boolean> = []
  let limit = Infinity
  let window: [number, number] = [0, Infinity]
  const where = (f: (r: Row) => boolean) => (filters.push(f), b)
  const time = (v: unknown) => Date.parse(String(v))
  const run = () => {
    if (table === failing) return { data: null, error: { code: 'X' } }
    const found = (db[table] ?? []).filter((r) => filters.every((f) => f(r)))
    return { data: found.slice(window[0], window[1] + 1).slice(0, limit), error: null }
  }
  const b: Record<string, unknown> = {
    select: () => b,
    order: () => b,
    eq: (c: string, v: unknown) => where((r) => r[c] === v),
    is: (c: string, v: unknown) => (c.includes('.') || c === 'confirmed_order_list_exclusions' ? b : where((r) => (r[c] ?? null) === v)),
    in: (c: string, v: unknown[]) => where((r) => v.includes(r[c])),
    lt: (c: string, v: unknown) => where((r) => time(r[c]) < time(v)),
    gte: (c: string, v: unknown) => where((r) => time(r[c]) >= time(v)),
    or: (f: string) => {
      const m = /^confirmed_at\.gte\.([^,]+),id\.in\.\(([^)]*)\)$/.exec(f)
      if (!m) throw new Error(`unexpected or(): ${f}`)
      return where((r) => time(r.confirmed_at) >= time(m[1]) || m[2].split(',').includes(String(r.id)))
    },
    range: (a: number, z: number) => ((window = [a, z]), b),
    limit: (n: number) => ((limit = n), b),
    maybeSingle: async () => {
      const { data, error } = run()
      return { data: data?.[0] ?? null, error }
    },
    then: (resolve: (v: unknown) => unknown) => resolve(run()),
  }
  return b
}

vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => ({ from }) }))
vi.mock('@/lib/auth/account', () => ({
  getCurrentAccount: async () => ({ supabase: { from, rpc: async () => ({ data: [], error: null }) }, userId: 'u1', accountId: 'acc' }),
  toErrorResponse: () => new Response('{}', { status: 500 }),
}))

import { GET as list } from '@/app/api/orders/confirmed/route'
import { GET as detail } from '@/app/api/orders/confirmed/[orderId]/route'

const CUTOFF = '2026-11-29T05:00:00+00:00'
const uuid = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const RECENT = uuid(1) // after the cutoff, derived
const OLD_DERIVED = uuid(2) // old order whose chat was derived
const OLD_PLAIN = uuid(3) // old, never derived
const CONFIRMED_AT = '2026-11-10T12:00:00+00:00'

const order = (id: string, conversation: string, confirmed_at = CONFIRMED_AT): Row => ({ id, account_id: 'acc', conversation_id: conversation, confirmed_at })
const derived = (conversation: string, created_at = '2026-12-15T12:00:00+00:00', over: Row = {}): Row => ({
  account_id: 'acc', conversation_id: conversation, reason: 'derived_to_commercial', created_at, ...over,
})
const ids = async () => ((await (await list(new Request('http://x/api/orders/confirmed'))).json()).orders as Array<{ id: string }>).map((o) => o.id).sort()
const open = async (id: string) => (await detail(new Request('http://x'), { params: Promise.resolve({ orderId: id }) })).status

beforeEach(() => {
  for (const key of Object.keys(db)) delete db[key]
  reads.length = 0
  failing = ''
  db.order_integration_settings = [{ account_id: 'acc', logistics_mvp_enabled: true, confirmed_orders_visible_from: CUTOFF }]
  db.profiles = [{ user_id: 'u1', account_id: 'acc', operational_role: 'logistics' }]
  db.order_confirmations = [order(RECENT, 'c1', '2026-12-10T10:00:00+00:00'), order(OLD_DERIVED, 'c2'), order(OLD_PLAIN, 'c3')]
  db.conversation_routing_events = [derived('c1'), derived('c2')]
})

describe('derived orders and the visibility cutoff', () => {
  it('recent derived stays, old derived comes back, old not derived stays hidden; confirmed_at is untouched', async () => {
    expect(await ids()).toEqual([RECENT, OLD_DERIVED])
    expect(await open(OLD_DERIVED)).toBe(200)
    expect(await open(OLD_PLAIN)).toBe(404)
    expect(db.order_confirmations[1].confirmed_at).toBe(CONFIRMED_AT)
  })

  it('deriving a chat without a confirmed order adds nothing', async () => {
    db.conversation_routing_events.push(derived('chat-without-order'))
    expect(await ids()).toEqual([RECENT, OLD_DERIVED])
  })

  it('only the derivation event counts, of this account, and only for orders that already existed', async () => {
    db.conversation_routing_events = [
      derived('c3', undefined, { reason: 'order_confirmed' }),
      derived('c3', undefined, { account_id: 'other' }),
      derived('c2', '2026-11-09T00:00:00+00:00'), // derived before the order was confirmed
    ]
    expect(await ids()).toEqual([RECENT])
  })

  it.each([
    ['cancelled', 'order_cancellations', {}],
    ['administratively closed', 'order_admin_closures', {}],
    ['finalized', 'order_finalizations', { cleared_at: null }],
    ['delivered by hand', 'order_manual_deliveries', {}],
    ['delivered by the carrier', 'order_shipments', { logistic_status: 'delivered' }],
  ])('once %s the old order leaves again', async (_name, table, extra) => {
    db[table] = [{ account_id: 'acc', order_id: OLD_DERIVED, ...extra }]
    expect(await ids()).toEqual([RECENT])
    expect(await open(OLD_DERIVED)).toBe(404)
  })

  it('processed or in transit is still operative, and so is a finalization that was cleared', async () => {
    db.order_shipments = [{ account_id: 'acc', order_id: OLD_DERIVED, logistic_status: 'in_transit', tracking_state: 'active' }]
    db.order_finalizations = [{ account_id: 'acc', order_id: OLD_DERIVED, cleared_at: '2026-12-30T00:00:00+00:00' }]
    expect(await ids()).toEqual([RECENT, OLD_DERIVED])
  })

  it('without a cutoff no exception lookup runs', async () => {
    db.order_integration_settings[0].confirmed_orders_visible_from = null
    expect(await ids()).toEqual([RECENT, OLD_DERIVED, OLD_PLAIN])
    expect(reads).not.toContain('conversation_routing_events')
  })

  it('a failed exception lookup is an error, never a silently shorter list', async () => {
    failing = 'conversation_routing_events'
    expect((await list(new Request('http://x/api/orders/confirmed'))).status).toBe(500)
  })

  it('a listed old order comes back without any derivation, once, and only for its account', async () => {
    db.confirmed_order_list_inclusions = [
      { account_id: 'acc', order_id: OLD_PLAIN },
      { account_id: 'acc', order_id: OLD_DERIVED }, // listed AND derived
      { account_id: 'other', order_id: uuid(9) },
    ]
    db.order_confirmations.push(order(uuid(9), 'c9'))
    expect(await ids()).toEqual([RECENT, OLD_DERIVED, OLD_PLAIN])
    expect(await open(OLD_PLAIN)).toBe(200)
    expect(await open(uuid(9))).toBe(404)
  })

  it('a listed order leaves again once it is no longer operative', async () => {
    db.confirmed_order_list_inclusions = [{ account_id: 'acc', order_id: OLD_PLAIN }]
    db.order_admin_closures = [{ account_id: 'acc', order_id: OLD_PLAIN }]
    expect(await ids()).toEqual([RECENT, OLD_DERIVED])
  })

  it('a failed inclusions lookup is an error too', async () => {
    failing = 'confirmed_order_list_inclusions'
    expect((await list(new Request('http://x/api/orders/confirmed'))).status).toBe(500)
  })

  it('commercial still has no access to Pedidos confirmados', async () => {
    db.profiles[0].operational_role = 'commercial'
    expect((await list(new Request('http://x/api/orders/confirmed'))).status).toBe(403)
  })
})
