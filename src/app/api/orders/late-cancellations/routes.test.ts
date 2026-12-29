import { beforeEach, describe, expect, it, vi } from 'vitest'

// Route handlers of the late-cancellation screen against a RECORDING fake client: what is asked, of which client, with which account and actor.
// This does NOT prove row-level security, the request function or its locks: those live in the database and are proven by
// supabase/ci/late-cancellation-test.sql (F3-03A) and supabase/ci/late-cancellation-ui-test.sql (what this screen reads and writes).

const ACC = 'a0000000-0000-4000-8000-000000000001'
const ME = 'b0000000-0000-4000-8000-000000000001'
const ORDER = 'd0000000-0000-4000-8000-000000000001'
const ORDER2 = 'd0000000-0000-4000-8000-000000000002'
const INC = 'c0000000-0000-4000-8000-000000000001'
const REQ = 'f0000000-0000-4000-8000-000000000001'
const SITE = 'https://crm.example.com'

interface Call {
  table: string
  select?: string
  eq: Array<[string, unknown]>
  is: Array<[string, unknown]>
  in: Array<[string, unknown[]]>
  gte: Array<[string, unknown]>
  lte: Array<[string, unknown]>
  or: string[]
  order: Array<[string, boolean]>
  limit?: number
}

const h = vi.hoisted(() => ({
  calls: [] as unknown[],
  rows: {} as Record<string, Array<Record<string, unknown>>>,
  errors: {} as Record<string, { code: string }>,
  role: 'agent' as string,
  area: 'logistics' as string | null,
  mvp: true,
  cutoff: null as string | null,
  limitOk: true,
  adminTables: [] as string[],
  rpc: vi.fn(),
  account: vi.fn(),
}))

function builder(table: string) {
  const call: Call = { table, eq: [], is: [], in: [], gte: [], lte: [], or: [], order: [] }
  ;(h.calls as Call[]).push(call)
  // honour eq / is / in, so a foreign or unrelated id really finds nothing
  const matching = () =>
    (h.rows[table] ?? []).filter(
      (row) =>
        call.eq.every(([c, v]) => !(c in row) || row[c] === v) &&
        call.is.every(([c, v]) => !(c in row) || (row[c] ?? null) === v) &&
        call.in.every(([c, vs]) => !(c in row) || vs.includes(row[c])),
    )
  const result = () => (h.errors[table] ? { data: null, error: h.errors[table] } : { data: matching().slice(0, call.limit), error: null })
  const b: Record<string, unknown> = {
    select: (s: string) => ((call.select = s), b),
    eq: (c: string, v: unknown) => (call.eq.push([c, v]), b),
    is: (c: string, v: unknown) => (call.is.push([c, v]), b),
    in: (c: string, v: unknown[]) => (call.in.push([c, v]), b),
    gte: (c: string, v: unknown) => (call.gte.push([c, v]), b),
    lte: (c: string, v: unknown) => (call.lte.push([c, v]), b),
    or: (f: string) => (call.or.push(f), b),
    order: (c: string, o: { ascending: boolean }) => (call.order.push([c, o.ascending]), b),
    limit: (n: number) => ((call.limit = n), b),
    maybeSingle: async () => {
      if (table === 'profiles') return { data: { operational_role: h.area }, error: null }
      const r = result()
      return { data: r.data?.[0] ?? null, error: r.error }
    },
    then: (resolve: (v: unknown) => unknown) => resolve(result()),
  }
  return b
}

// No chat was derived here: the plain cutoff applies (the exception is covered in lib/orders/derived-visibility.test.ts).
vi.mock('@/lib/orders/derived-visibility', () => ({ derivedVisibleOrderIds: async () => [] }))
vi.mock('@/lib/auth/account', () => ({
  getCurrentAccount: () => h.account(),
  toErrorResponse: (e: Error) => new Response(JSON.stringify({ error: e.message }), { status: e.message === 'Unauthorized' ? 401 : 500 }),
}))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    rpc: h.rpc,
    from: (table: string) => {
      if (table === 'order_integration_settings') {
        return { select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { logistics_mvp_enabled: h.mvp, confirmed_orders_visible_from: h.cutoff }, error: null }) }) }) }
      }
      h.adminTables.push(table)
      return builder(table)
    },
  }),
}))
vi.mock('@/lib/rate-limit', () => ({
  checkRateLimit: () => ({ success: h.limitOk }),
  rateLimitResponse: () => new Response(JSON.stringify({ error: 'rate_limited' }), { status: 429 }),
}))

import { GET as ordersRoute } from './orders/route'
import { GET as listRoute, POST } from './route'

const calls = (table: string) => (h.calls as Call[]).filter((c) => c.table === table)
const list = (query = '') => listRoute(new Request(`http://x/api/orders/late-cancellations${query}`))
const orders = (query = '?q=Cliente') => ordersRoute(new Request(`http://x/api/orders/late-cancellations/orders${query}`))
const SAME_ORIGIN = { origin: SITE, 'content-type': 'application/json' }
const create = (body: unknown, headers: Record<string, string> = SAME_ORIGIN) => POST(new Request('http://x', { method: 'POST', body: JSON.stringify(body), headers }))
let keys = 0
const key = () => `request-${++keys}-abcdef`
const valid = (over: Record<string, unknown> = {}) => ({ order_id: ORDER, reason: 'El cliente pide anular', request_key: key(), ...over })

const requestRow = (over: Record<string, unknown> = {}) => ({
  id: REQ,
  account_id: ACC,
  order_id: ORDER,
  incident_id: INC,
  reason: 'El cliente pide anular',
  situation: 'in_transit',
  facts: { logistics_status: 'ready_for_dispatch', has_voucher: true, shipment_status: 'in_transit', tracking_state: 'active', pickup_state: 'none', financial_status: 'paid', has_confirmed_payment: true },
  requested_by_name: 'Ana',
  requested_by_role: 'logistics',
  created_at: '2026-12-01T10:00:00.000001+00:00',
  ...over,
})

beforeEach(() => {
  vi.stubEnv('NEXT_PUBLIC_SITE_URL', SITE)
  h.calls.length = 0
  h.errors = {}
  h.role = 'agent'
  h.area = 'logistics'
  h.mvp = true
  h.cutoff = null
  h.limitOk = true
  h.adminTables = []
  h.rows = {
    logistics_incident_settings: [{ account_id: ACC, enabled: true }],
    late_cancellation_settings: [{ account_id: ACC, requests_enabled: true }],
    late_cancellation_requests: [requestRow()],
    logistics_incidents: [{ id: INC, account_id: ACC, status: 'detected', assignee_name: null }],
    order_confirmations: [
      { id: ORDER, account_id: ACC, customer_name: 'Cliente Sintético', product: 'Prod', destination: 'Lima' },
      { id: ORDER2, account_id: ACC, customer_name: 'Cliente Dos', product: 'Prod', destination: 'Cusco' },
    ],
    order_cancellations: [],
    order_shipments: [],
    order_manual_deliveries: [],
    order_finalizations: [],
    order_logistics: [],
    order_documents: [],
  }
  h.rpc.mockReset().mockResolvedValue({ data: { ok: true, created: true, replayed: false, request_id: REQ, incident_id: INC, situation: 'voucher' }, error: null })
  h.account.mockReset().mockImplementation(async () => ({ supabase: { from: builder }, userId: ME, accountId: ACC, role: h.role }))
})

describe('access: refused by default, for every endpoint', () => {
  it.each([
    ['no incidents settings row', () => (h.rows.logistics_incident_settings = [])],
    ['incidents switch off', () => (h.rows.logistics_incident_settings = [{ account_id: ACC, enabled: false }])],
    ['no late-cancellation settings row', () => (h.rows.late_cancellation_settings = [])],
    ['requests switch off', () => (h.rows.late_cancellation_settings = [{ account_id: ACC, requests_enabled: false }])],
    ['settings lookup error', () => (h.errors.late_cancellation_settings = { code: '42P01' })],
    ['logistics module off', () => (h.mvp = false)],
    ['commercial (D05 pending)', () => (h.area = 'commercial')],
    ['no operational area', () => (h.area = null)],
    ['viewer in the logistics area', () => ((h.role = 'viewer'), (h.area = 'logistics'))],
  ])('%s: no data, no write', async (_name, arrange) => {
    arrange()
    for (const res of [await list(), await orders(), await create(valid())]) expect(res.status).toBe(403)
    expect(calls('late_cancellation_requests')).toEqual([])
    expect(calls('order_confirmations')).toEqual([])
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it.each(['logistics', 'supervisor'])('%s with both switches on gets in', async (area) => {
    h.area = area
    expect((await list()).status).toBe(200)
    expect((await orders()).status).toBe(200)
    expect((await create(valid())).status).toBe(201)
  })

  it('without a session every endpoint answers 401', async () => {
    h.account.mockRejectedValue(new Error('Unauthorized'))
    for (const res of [await list(), await orders(), await create(valid())]) expect(res.status).toBe(401)
    expect(h.rpc).not.toHaveBeenCalled()
  })
})

describe('list', () => {
  it('scopes by the SESSION account, joins the incident and drops financial facts', async () => {
    const res = await list('?account_id=evil')
    const body = await res.json()
    expect(calls('late_cancellation_requests')[0].eq).toEqual([['account_id', ACC]])
    expect(calls('logistics_incidents')[0].eq).toEqual([['account_id', ACC]])
    expect(calls('order_confirmations')[0].eq).toEqual([['account_id', ACC]])
    expect(res.headers.get('cache-control')).toBe('no-store')
    expect(body.requests).toHaveLength(1)
    expect(body.requests[0]).toMatchObject({ customer_name: 'Cliente Sintético', incident_status: 'detected', situation: 'in_transit', requested_by_name: 'Ana' })
    // states and yes/no only: nothing about money leaves the server
    expect(Object.keys(body.requests[0].facts).sort()).toEqual(['has_voucher', 'logistics_status', 'pickup_state', 'shipment_status', 'tracking_state'])
    expect(JSON.stringify(body)).not.toMatch(/financial|payment|confirmed_payment/)
    expect(body.me).toBe(ME)
  })

  it('shows null names and statuses when the caller may not read the order or the incident', async () => {
    h.rows.order_confirmations = []
    h.rows.logistics_incidents = []
    const body = await (await list()).json()
    expect(body.requests[0]).toMatchObject({ customer_name: null, incident_status: null })
  })

  it('searches only by order reference, as an id range', async () => {
    await list('?q=d0000000')
    expect(calls('late_cancellation_requests')[0].gte).toEqual([['order_id', 'd0000000-0000-0000-0000-000000000000']])
    expect(calls('late_cancellation_requests')[0].lte).toEqual([['order_id', 'd0000000-ffff-ffff-ffff-ffffffffffff']])
  })

  it.each([
    ['?q=abc', 'invalid_search'],
    ['?q=Juan%20Perez', 'invalid_search'],
    ['?q=d0000000),id.not.is.null', 'invalid_search'],
    ['?limit=500', 'invalid_limit'],
    ['?cursor=zzz', 'invalid_cursor'],
  ])('refuses %s before reading anything', async (query, error) => {
    const res = await list(query)
    expect(res.status).toBe(400)
    expect(await res.json()).toEqual({ error })
    expect(calls('late_cancellation_requests')).toEqual([])
  })

  it('pages by (created_at, id): one extra row, cursor only when there is more', async () => {
    h.rows.late_cancellation_requests = [requestRow(), requestRow({ id: 'f0000000-0000-4000-8000-000000000002', incident_id: 'c0000000-0000-4000-8000-000000000002' })]
    const first = await (await list('?limit=1')).json()
    expect(first.requests).toHaveLength(1)
    expect(calls('late_cancellation_requests')[0].limit).toBe(2)
    expect(calls('late_cancellation_requests')[0].order).toEqual([['created_at', false], ['id', false]])
    expect(first.next_cursor).toEqual(expect.any(String))
    h.calls.length = 0
    await list(`?limit=1&cursor=${first.next_cursor}`)
    expect(calls('late_cancellation_requests')[0].or[0]).toMatch(/^created_at\.lt\.2026-12-01T10:00:00\.000001\+00:00,and\(created_at\.eq\./)
    h.rows.late_cancellation_requests = [requestRow()]
    expect((await (await list('?limit=5')).json()).next_cursor).toBeNull()
  })

  it('a database error is an opaque 500', async () => {
    h.errors.late_cancellation_requests = { code: '42501' }
    const res = await list()
    expect(res.status).toBe(500)
    expect(await res.json()).toEqual({ error: 'internal_error' })
  })
})

describe('order search (read only, preview)', () => {
  const state = (over: Record<string, Array<Record<string, unknown>>>) => Object.assign(h.rows, over)
  // no request yet unless a test says so
  beforeEach(() => {
    h.rows.late_cancellation_requests = []
  })
  const first = async () => (await (await orders('?q=Sint')).json()).orders.find((o: { id: string }) => o.id === ORDER)

  it('scopes every read by the session account and never writes', async () => {
    const res = await orders('?q=Cliente&account_id=evil')
    expect(res.status).toBe(200)
    for (const c of h.calls as Call[]) expect(c.eq).toContainEqual(['account_id', ACC])
    expect(h.rpc).not.toHaveBeenCalled()
    expect(calls('order_finalizations')[0].is).toEqual([['cleared_at', null]])
    // the service role reads ONE table (no grant for signed-in users), only for the ids the caller's own client returned, and the other six stay on the caller's client
    expect(h.adminTables).toEqual(['order_finalizations'])
    expect(calls('order_finalizations')[0].in).toEqual([['order_id', [ORDER, ORDER2]]])
  })

  it('applies the visibility cutoff of the account', async () => {
    h.cutoff = '2026-11-01T00:00:00+00:00'
    await orders()
    expect(calls('order_confirmations')[0].gte).toEqual([['confirmed_at', '2026-11-01T00:00:00+00:00']])
  })

  it('matches by name and, for hex text, by order id range; the text cannot carry filter syntax', async () => {
    await orders('?q=d0000000')
    expect(calls('order_confirmations')[0].or[0]).toBe('customer_name.ilike.*d0000000*,and(id.gte.d0000000-0000-0000-0000-000000000000,id.lte.d0000000-ffff-ffff-ffff-ffffffffffff)')
    h.calls.length = 0
    await orders(`?q=${encodeURIComponent('Ana),id.not.is.null,(x')}`)
    expect(calls('order_confirmations')[0].or[0]).toBe('customer_name.ilike.*Ana id not is null x*')
    expect(calls('order_confirmations')[0].limit).toBe(10)
  })

  it.each(['?q=', '?q=a', '?q=%25%25', ''])('refuses the search %j', async (query) => {
    const res = await orders(query)
    expect(res.status).toBe(400)
    expect(await res.json()).toEqual({ error: 'invalid_search' })
    expect(calls('order_confirmations')).toEqual([])
  })

  it('confirmed without voucher or packing: use the existing cancellation', async () => {
    expect((await first()).eligibility).toEqual({ eligible: false, reason: 'use_existing_cancellation' })
  })

  it.each([
    ['voucher (document)', { order_documents: [{ order_id: ORDER, account_id: ACC }] }, 'voucher'],
    ['voucher validated', { order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'voucher_validated' }] }, 'voucher'],
    ['packing', { order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'packing' }] }, 'voucher'],
    ['packed', { order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'ready_for_dispatch' }] }, 'packed'],
    ['guide registered', { order_shipments: [{ order_id: ORDER, account_id: ACC, logistic_status: 'in_transit', tracking_state: 'active', pickup_state: 'none' }] }, 'in_transit'],
    ['guide without status yet', { order_shipments: [{ order_id: ORDER, account_id: ACC, logistic_status: null, tracking_state: 'active', pickup_state: 'none' }] }, 'in_transit'],
    ['at the agency', { order_shipments: [{ order_id: ORDER, account_id: ACC, logistic_status: 'at_destination', tracking_state: 'active', pickup_state: 'abandoned' }] }, 'at_destination'],
  ])('%s: can be requested as %s', async (_n, rows, situation) => {
    state(rows)
    const o = await first()
    expect(o.eligibility).toEqual({ eligible: true, situation })
    expect(o.open_request).toBeNull()
  })

  it.each([
    ['already cancelled', { order_cancellations: [{ order_id: ORDER, account_id: ACC }] }, 'order_cancelled'],
    ['delivered by Shalom', { order_shipments: [{ order_id: ORDER, account_id: ACC, logistic_status: 'delivered', tracking_state: 'delivered', pickup_state: 'completed' }] }, 'order_closed'],
    ['tracking says delivered', { order_shipments: [{ order_id: ORDER, account_id: ACC, logistic_status: 'at_destination', tracking_state: 'delivered', pickup_state: 'completed' }] }, 'order_closed'],
    ['delivered by hand', { order_manual_deliveries: [{ order_id: ORDER, account_id: ACC }] }, 'order_closed'],
    ['finalised', { order_finalizations: [{ order_id: ORDER, account_id: ACC, cleared_at: null }] }, 'order_closed'],
  ])('%s: refused with %s (cancelled wins over closed)', async (_n, rows, reason) => {
    state({ order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'packing' }], ...rows })
    expect((await first()).eligibility).toEqual({ eligible: false, reason })
  })

  it('a finalisation that was cleared does not close the order', async () => {
    state({ order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'packing' }], order_finalizations: [{ order_id: ORDER, account_id: ACC, cleared_at: '2026-12-01T00:00:00Z' }] })
    expect((await first()).eligibility).toEqual({ eligible: true, situation: 'voucher' })
  })

  it('an order with an OPEN request says so; a resolved one can be requested again', async () => {
    state({ order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'packing' }], late_cancellation_requests: [requestRow()] })
    const open = await first()
    expect(open.eligibility).toEqual({ eligible: false, reason: 'already_open' })
    expect(open.open_request).toEqual({ request_id: REQ, incident_id: INC })
    h.rows.logistics_incidents = [{ id: INC, account_id: ACC, status: 'resolved', assignee_name: null }]
    const resolved = await first()
    expect(resolved.eligibility).toEqual({ eligible: true, situation: 'voucher' })
    expect(resolved.open_request).toBeNull()
  })

  it('returns state and context only: no amounts, payments or phone', async () => {
    state({ order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'packing' }] })
    const o = await first()
    expect(Object.keys(o).sort()).toEqual(['customer_name', 'destination', 'eligibility', 'has_voucher', 'id', 'logistics_status', 'open_request', 'pickup_state', 'product', 'shipment_status', 'tracking_state'])
  })

  it('a read error is an opaque 500', async () => {
    h.errors.order_shipments = { code: '42501' }
    const res = await orders()
    expect(res.status).toBe(500)
    expect(await res.json()).toEqual({ error: 'internal_error' })
  })
})

describe('create: the only write', () => {
  it('calls the F3-03A function with the SESSION account and actor, never those of the body', async () => {
    const res = await create(valid({ account_id: 'evil', p_account: 'evil', actor: 'evil', p_actor: 'evil', requested_by: 'evil' }))
    expect(res.status).toBe(201)
    expect(h.rpc).toHaveBeenCalledTimes(1)
    const [fn, args] = h.rpc.mock.calls[0]
    expect(fn).toBe('request_late_cancellation')
    expect(args).toMatchObject({ p_account: ACC, p_actor: ME, p_order: ORDER, p_reason: 'El cliente pide anular' })
    expect(args.p_request_key).toMatch(/^ui:request-\d+-abcdef$/)
    expect(JSON.stringify(args)).not.toContain('evil')
    expect(Object.keys(args).sort()).toEqual(['p_account', 'p_actor', 'p_order', 'p_reason', 'p_request_key'])
    expect(await res.json()).toEqual({ ok: true, created: true, replayed: false, already_open: false, request_id: REQ, incident_id: INC, situation: 'voucher' })
  })

  it('trims the reason and checks the order is visible BEFORE the privileged call', async () => {
    await create(valid({ reason: '   motivo   ' }))
    expect(h.rpc.mock.calls[0][1].p_reason).toBe('motivo')
    const lookup = calls('order_confirmations')[0]
    expect(lookup.eq).toEqual([['account_id', ACC], ['id', ORDER]])
  })

  it('applies the visibility cutoff to the order lookup', async () => {
    h.cutoff = '2026-11-01T00:00:00+00:00'
    await create(valid())
    expect(calls('order_confirmations')[0].gte).toEqual([['confirmed_at', '2026-11-01T00:00:00+00:00']])
  })

  it('writes through no other path: no table is touched and no other function is called', async () => {
    await create(valid())
    expect(h.rpc.mock.calls.map((c) => c[0])).toEqual(['request_late_cancellation'])
    const touched = new Set((h.calls as Call[]).map((c) => c.table))
    for (const table of ['order_payments', 'order_cancellations', 'order_shipments', 'order_documents', 'order_logistics', 'messages']) expect(touched.has(table)).toBe(false)
  })

  it('an unknown or foreign order is a 404 and never reaches the database function', async () => {
    h.rows.order_confirmations = [{ id: ORDER, account_id: 'a0000000-0000-4000-8000-0000000000ff', customer_name: 'Otra cuenta' }]
    const res = await create(valid())
    expect(res.status).toBe(404)
    expect(await res.json()).toEqual({ error: 'not_found' })
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it.each([
    ['not an object', [], 'invalid_body'],
    ['no order', { reason: 'x', request_key: 'request-1-abcdef' }, 'invalid_order'],
    ['order not a uuid', valid({ order_id: 'nope' }), 'invalid_order'],
    ['order as a number', valid({ order_id: 5 }), 'invalid_order'],
    ['no key', { order_id: ORDER, reason: 'x' }, 'invalid_request_key'],
    ['short key', valid({ request_key: 'short' }), 'invalid_request_key'],
    ['key with spaces', valid({ request_key: 'has spaces in it' }), 'invalid_request_key'],
    ['key too long', valid({ request_key: 'a'.repeat(81) }), 'invalid_request_key'],
    ['no reason', valid({ reason: undefined }), 'reason_required'],
    ['blank reason', valid({ reason: '    ' }), 'reason_required'],
    ['reason as a number', valid({ reason: 7 }), 'reason_required'],
    ['reason of 301', valid({ reason: 'a'.repeat(301) }), 'reason_too_long'],
  ])('%s: 400 %s, nothing read or written', async (_n, body, error) => {
    const res = await create(body)
    expect(res.status).toBe(400)
    expect(await res.json()).toEqual({ error })
    expect(h.rpc).not.toHaveBeenCalled()
    expect(calls('order_confirmations')).toEqual([])
  })

  it('accepts a reason of exactly 300 characters', async () => {
    expect((await create(valid({ reason: 'a'.repeat(300) }))).status).toBe(201)
  })

  it('the same request again is a 200 replay, not a second record', async () => {
    h.rpc.mockResolvedValue({ data: { ok: true, created: false, replayed: true, request_id: REQ, incident_id: INC, situation: 'voucher' }, error: null })
    const res = await create(valid())
    expect(res.status).toBe(200)
    expect(await res.json()).toMatchObject({ created: false, replayed: true, already_open: false })
  })

  it('an order with an open request answers 200 already_open with the first one', async () => {
    h.rpc.mockResolvedValue({ data: { ok: true, created: false, replayed: false, reason: 'already_open', request_id: REQ, incident_id: INC, situation: 'packed' }, error: null })
    const res = await create(valid())
    expect(res.status).toBe(200)
    expect(await res.json()).toMatchObject({ created: false, already_open: true, request_id: REQ, incident_id: INC })
  })

  it.each(['order_cancelled', 'order_closed', 'use_existing_cancellation'])('the database refuses with %s: 409, as is', async (reason) => {
    h.rpc.mockResolvedValue({ data: { ok: false, reason }, error: null })
    const res = await create(valid())
    expect(res.status).toBe(409)
    expect(await res.json()).toEqual({ error: reason })
  })

  it('the database "disabled" answer is a 403 feature_disabled', async () => {
    h.rpc.mockResolvedValue({ data: { ok: false, reason: 'disabled' }, error: null })
    const res = await create(valid())
    expect(res.status).toBe(403)
    expect(await res.json()).toEqual({ error: 'feature_disabled' })
  })

  it.each([
    [{ code: '42501', message: 'feature_disabled' }, 403, 'feature_disabled'],
    [{ code: '42501', message: 'anything' }, 403, 'forbidden'],
    [{ code: '22023', message: 'invalid_request' }, 400, 'invalid_request'],
    [{ code: '22023', message: 'request_key_conflict' }, 409, 'request_key_conflict'],
    [{ code: '22023', message: 'something else' }, 500, 'internal_error'],
    [{ code: '23505', message: 'duplicate key value violates unique constraint "late_cancellation_requests_key"' }, 500, 'internal_error'],
  ])('database error %j: %i %s, without leaking the message', async (error, status, expected) => {
    h.rpc.mockResolvedValue({ data: null, error })
    const res = await create(valid())
    expect(res.status).toBe(status)
    const body = await res.json()
    expect(body).toEqual({ error: expected })
    expect(JSON.stringify(body)).not.toMatch(/duplicate|constraint/)
  })

  it('rate limit: 429 and nothing is called', async () => {
    h.limitOk = false
    expect((await create(valid())).status).toBe(429)
    expect(h.rpc).not.toHaveBeenCalled()
  })
})

describe('create: cross-origin protection comes before the session', () => {
  it.each([
    ['no Origin', { 'content-type': 'application/json' }, 403, 'cross_origin_refused'],
    ['another Origin', { origin: 'https://evil.example.com', 'content-type': 'application/json' }, 403, 'cross_origin_refused'],
    ['Origin "null"', { origin: 'null', 'content-type': 'application/json' }, 403, 'cross_origin_refused'],
    ['cross-site fetch', { ...SAME_ORIGIN, 'sec-fetch-site': 'cross-site' }, 403, 'cross_origin_refused'],
    ['form post (text/plain)', { origin: SITE, 'content-type': 'text/plain' }, 415, 'json_required'],
    ['urlencoded form', { origin: SITE, 'content-type': 'application/x-www-form-urlencoded' }, 415, 'json_required'],
  ])('%s: %i %s, no session read, no write', async (_n, headers, status, error) => {
    const res = await create(valid(), headers)
    expect(res.status).toBe(status)
    expect(await res.json()).toEqual({ error })
    expect(h.account).not.toHaveBeenCalled()
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('refuses everything when the site URL is not configured', async () => {
    vi.stubEnv('NEXT_PUBLIC_SITE_URL', '')
    const res = await create(valid())
    expect(res.status).toBe(403)
    expect(await res.json()).toEqual({ error: 'origin_not_configured' })
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('accepts a same-origin JSON body with charset', async () => {
    expect((await create(valid(), { origin: SITE, 'content-type': 'application/json; charset=utf-8', 'sec-fetch-site': 'same-origin' })).status).toBe(201)
  })
})
