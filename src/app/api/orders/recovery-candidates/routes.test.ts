import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

// Route handlers of the recovery-candidates inbox against a RECORDING fake client: what is asked, of which client, with which account and actor.
// This does NOT prove row-level security or the database functions: those are proven by supabase/ci/recovery-candidates-test.sql (F3-04A) and
// supabase/ci/recovery-candidates-ui-test.sql (what this screen reads, per role and account).

const ACC = 'a0000000-0000-4000-8000-000000000001'
const ME = 'b0000000-0000-4000-8000-000000000001'
const CAND = 'c0000000-0000-4000-8000-000000000001'
const CAND2 = 'c0000000-0000-4000-8000-000000000002'
const ORDER = 'd0000000-0000-4000-8000-000000000001'
const REQ = 'f0000000-0000-4000-8000-000000000001'
const INC = 'e0000000-0000-4000-8000-000000000001'
const SITE = 'https://crm.example.com'

interface Call {
  table: string
  select?: string
  eq: Array<[string, unknown]>
  is: Array<[string, unknown]>
  in: Array<[string, unknown[]]>
  gte: Array<[string, unknown]>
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
  rpc: vi.fn(),
  account: vi.fn(),
}))

function builder(table: string) {
  const call: Call = { table, eq: [], is: [], in: [], gte: [], or: [], order: [] }
  ;(h.calls as Call[]).push(call)
  const matching = () =>
    (h.rows[table] ?? []).filter(
      (row) => call.eq.every(([c, v]) => !(c in row) || row[c] === v) && call.in.every(([c, vs]) => !(c in row) || vs.includes(row[c])),
    )
  const result = () => (h.errors[table] ? { data: null, error: h.errors[table] } : { data: matching().slice(0, call.limit), error: null })
  const b: Record<string, unknown> = {
    select: (s: string) => ((call.select = s), b),
    eq: (c: string, v: unknown) => (call.eq.push([c, v]), b),
    is: (c: string, v: unknown) => (call.is.push([c, v]), b),
    in: (c: string, v: unknown[]) => (call.in.push([c, v]), b),
    gte: (c: string, v: unknown) => (call.gte.push([c, v]), b),
    or: (f: string) => (call.or.push(f), b),
    order: (c: string, o: { ascending: boolean }) => (call.order.push([c, o.ascending]), b),
    limit: (n: number) => ((call.limit = n), b),
    maybeSingle: async () => {
      // the role lookup of the access check asks for operational_role; the reviewer-name lookup asks for full_name
      if (table === 'profiles' && !call.select?.includes('full_name')) return { data: { operational_role: h.area }, error: null }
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
      if (table !== 'order_integration_settings') throw new Error(`the service role must not read ${table}`)
      return { select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { logistics_mvp_enabled: h.mvp, confirmed_orders_visible_from: h.cutoff }, error: null }) }) }) }
    },
  }),
}))
vi.mock('@/lib/rate-limit', () => ({
  checkRateLimit: () => ({ success: h.limitOk }),
  rateLimitResponse: () => new Response(JSON.stringify({ error: 'rate_limited' }), { status: 429 }),
}))

import { POST as dismissRoute } from './[id]/dismiss/route'
import { GET as detailRoute } from './[id]/route'
import { GET as listRoute } from './route'
import { DISMISS_AUTHORIZED_AREAS, dismissAuthorized, permissionsFor } from '@/lib/orders/recovery-candidates/service'

const calls = (table: string) => (h.calls as Call[]).filter((c) => c.table === table)
const list = (query = '') => listRoute(new Request(`http://x/api/orders/recovery-candidates${query}`))
const detail = (id = CAND) => detailRoute(new Request('http://x'), { params: Promise.resolve({ id }) })
const SAME_ORIGIN = { origin: SITE, 'content-type': 'application/json' }
const dismiss = (body: unknown, id = CAND, headers: Record<string, string> = SAME_ORIGIN) =>
  dismissRoute(new Request('http://x', { method: 'POST', body: JSON.stringify(body), headers }), { params: Promise.resolve({ id }) })

const candidate = (over: Record<string, unknown> = {}) => ({
  id: CAND,
  account_id: ACC,
  order_id: ORDER,
  reason: 'cancellation_review',
  location: 'in_transit',
  status: 'identified',
  blockers: ['business_rules_pending', 'cancellation_unapproved', 'internal_flag'],
  identified_at: '2026-12-01T10:00:00.000001+00:00',
  identified_by_name: 'Ana',
  identified_by_role: 'logistics',
  closed_at: null,
  closed_reason: null,
  closed_by: null,
  guide_masked: '****5678',
  destination_episode: 0,
  rules_version: 1,
  late_cancellation_request_id: REQ,
  evidence: {
    tracking_state: 'active',
    pickup_state: 'none',
    shipment_status: 'in_transit',
    financial_status: 'paid',
    has_confirmed_payment: true,
    has_unconfirmed_payment: false,
    request_id: REQ,
    request_situation: 'in_transit',
    request_created_at: '2026-12-01T09:00:00+00:00',
  },
  ...over,
})

beforeEach(() => {
  vi.stubEnv('NEXT_PUBLIC_SITE_URL', SITE)
  vi.stubEnv('RECOVERY_CANDIDATES_DISMISS_ENABLED', '')
  h.calls.length = 0
  h.errors = {}
  h.role = 'agent'
  h.area = 'logistics'
  h.mvp = true
  h.cutoff = null
  h.limitOk = true
  h.rows = {
    logistics_incident_settings: [{ account_id: ACC, enabled: true }],
    recovery_candidate_settings: [{ account_id: ACC, identification_enabled: true }],
    recovery_candidates: [candidate()],
    order_confirmations: [{ id: ORDER, account_id: ACC, customer_name: 'Cliente Sintético', product: 'Prod', destination: 'Lima' }],
    order_shipments: [{ order_id: ORDER, account_id: ACC, logistic_status: 'in_transit', tracking_state: 'active', pickup_state: 'none' }],
    order_logistics: [{ order_id: ORDER, account_id: ACC, status: 'ready_for_dispatch' }],
    order_documents: [{ id: 'doc1', order_id: ORDER, account_id: ACC }],
    late_cancellation_requests: [{ id: REQ, account_id: ACC, incident_id: INC, situation: 'in_transit', reason: 'El cliente pide anular', requested_by_name: 'Ana', created_at: '2026-12-01T09:00:00+00:00' }],
    profiles: [{ user_id: ME, account_id: ACC, full_name: 'Revisora', operational_role: 'supervisor' }],
  }
  h.rpc.mockReset().mockResolvedValue({ data: ['business_rules_pending', 'unreconciled_payment'], error: null })
  h.account.mockReset().mockImplementation(async () => ({ supabase: { from: builder }, userId: ME, accountId: ACC, role: h.role }))
})
afterEach(() => {
  vi.unstubAllEnvs()
})

describe('access: refused by default, for every endpoint', () => {
  it.each([
    ['no incidents settings row', () => (h.rows.logistics_incident_settings = [])],
    ['incidents switch off', () => (h.rows.logistics_incident_settings = [{ account_id: ACC, enabled: false }])],
    ['no candidates settings row', () => (h.rows.recovery_candidate_settings = [])],
    ['candidates switch off', () => (h.rows.recovery_candidate_settings = [{ account_id: ACC, identification_enabled: false }])],
    ['settings lookup error', () => (h.errors.recovery_candidate_settings = { code: '42P01' })],
    ['logistics module off', () => (h.mvp = false)],
    ['commercial', () => (h.area = 'commercial')],
    ['no operational area', () => (h.area = null)],
    ['viewer in the logistics area', () => ((h.role = 'viewer'), (h.area = 'logistics'))],
  ])('%s: no data, no call', async (_name, arrange) => {
    arrange()
    for (const res of [await list(), await detail(), await dismiss({ reason: 'x' })]) expect(res.status).toBe(403)
    expect(calls('recovery_candidates')).toEqual([])
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it.each(['logistics', 'supervisor'])('%s with both switches on gets in', async (area) => {
    h.area = area
    expect((await list()).status).toBe(200)
    expect((await detail()).status).toBe(200)
  })

  it('without a session every endpoint answers 401', async () => {
    h.account.mockRejectedValue(new Error('Unauthorized'))
    for (const res of [await list(), await detail(), await dismiss({ reason: 'x' })]) expect(res.status).toBe(401)
    expect(h.rpc).not.toHaveBeenCalled()
  })
})

describe('list', () => {
  it('scopes by the SESSION account, names the customer and keeps only known blockers; never evidence or money', async () => {
    const res = await list('?account_id=evil')
    const body = await res.json()
    expect(calls('recovery_candidates')[0].eq).toEqual([['account_id', ACC]])
    expect(calls('order_confirmations')[0].eq).toEqual([['account_id', ACC]])
    expect(res.headers.get('cache-control')).toBe('no-store')
    expect(body.candidates).toHaveLength(1)
    expect(body.candidates[0]).toMatchObject({ customer_name: 'Cliente Sintético', status: 'identified', reason: 'cancellation_review', blockers: ['business_rules_pending', 'cancellation_unapproved'] })
    expect(JSON.stringify(body)).not.toMatch(/evidence|financial|payment|guide_masked|closed_by/)
    expect(body.me).toBe(ME)
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('shows a null customer when the caller may not read the order', async () => {
    h.rows.order_confirmations = []
    expect((await (await list()).json()).candidates[0].customer_name).toBeNull()
  })

  it('applies status and reason', async () => {
    await list('?status=dismissed&reason=no_pickup')
    expect(calls('recovery_candidates')[0].eq).toEqual([['account_id', ACC], ['status', 'dismissed'], ['reason', 'no_pickup']])
  })

  it('searches by customer name or order reference: orders first, then only their candidates', async () => {
    await list('?q=Sint')
    const orders = calls('order_confirmations')[0]
    expect(orders.eq).toEqual([['account_id', ACC]])
    expect(orders.or[0]).toBe('customer_name.ilike.*Sint*')
    expect(orders.limit).toBe(100)
    expect(calls('recovery_candidates')[0].in).toEqual([['order_id', [ORDER]]])
    h.calls.length = 0
    await list('?q=d0000000')
    expect(calls('order_confirmations')[0].or[0]).toBe('customer_name.ilike.*d0000000*,and(id.gte.d0000000-0000-0000-0000-000000000000,id.lte.d0000000-ffff-ffff-ffff-ffffffffffff)')
  })

  it('a search with no matching order reads no candidate at all', async () => {
    h.rows.order_confirmations = []
    const body = await (await list('?q=nadie')).json()
    expect(body.candidates).toEqual([])
    expect(calls('recovery_candidates')).toEqual([])
  })

  it('the search text cannot carry filter syntax, and the cutoff applies', async () => {
    h.cutoff = '2026-11-01T00:00:00+00:00'
    await list(`?q=${encodeURIComponent('Ana),id.not.is.null,(x')}`)
    expect(calls('order_confirmations')[0].or[0]).toBe('customer_name.ilike.*Ana id not is null x*')
    expect(calls('order_confirmations')[0].gte).toEqual([['confirmed_at', '2026-11-01T00:00:00+00:00']])
  })

  it.each([
    ['?status=closed', 'invalid_status'],
    ['?reason=resale', 'invalid_reason'],
    ['?q=a', 'invalid_search'],
    ['?q=%25%25', 'invalid_search'],
    ['?limit=500', 'invalid_limit'],
    ['?cursor=zzz', 'invalid_cursor'],
  ])('refuses %s before reading anything', async (query, error) => {
    const res = await list(query)
    expect(res.status).toBe(400)
    expect(await res.json()).toEqual({ error })
    expect(calls('recovery_candidates')).toEqual([])
  })

  it('pages by (identified_at, id): one extra row, cursor only when there is more', async () => {
    h.rows.recovery_candidates = [candidate(), candidate({ id: CAND2 })]
    const first = await (await list('?limit=1')).json()
    expect(first.candidates).toHaveLength(1)
    expect(calls('recovery_candidates')[0].limit).toBe(2)
    expect(calls('recovery_candidates')[0].order).toEqual([['identified_at', false], ['id', false]])
    expect(first.next_cursor).toEqual(expect.any(String))
    h.calls.length = 0
    await list(`?limit=1&cursor=${first.next_cursor}`)
    expect(calls('recovery_candidates')[0].or[0]).toMatch(/^identified_at\.lt\.2026-12-01T10:00:00\.000001\+00:00,and\(identified_at\.eq\./)
    h.rows.recovery_candidates = [candidate()]
    expect((await (await list('?limit=5')).json()).next_cursor).toBeNull()
  })

  it('a database error is an opaque 500', async () => {
    h.errors.recovery_candidates = { code: '42501' }
    const res = await list()
    expect(res.status).toBe(500)
    expect(await res.json()).toEqual({ error: 'internal_error' })
  })
})

describe('detail', () => {
  it.each([['not-a-uuid'], ['c0000000-0000-4000-8000-0000000000ff']])('%s is a 404 and never reaches the service role', async (id) => {
    const res = await detail(id)
    expect(res.status).toBe(404)
    expect(await res.json()).toEqual({ error: 'not_found' })
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('a candidate of another account is the same 404', async () => {
    h.rows.recovery_candidates = [candidate({ account_id: 'a0000000-0000-4000-8000-0000000000ff' })]
    expect((await detail()).status).toBe(404)
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('returns context, only the permitted evidence, the request and the history; scoped by the session account', async () => {
    const res = await detail()
    const body = await res.json()
    expect(res.status).toBe(200)
    for (const c of h.calls as Call[]) if (c.table !== 'profiles') expect(c.eq).toContainEqual(['account_id', ACC])
    expect(body.candidate).toMatchObject({ id: CAND, guide_masked: '****5678', destination_episode: 0, customer_name: 'Cliente Sintético' })
    expect(body.order).toEqual({
      customer_name: 'Cliente Sintético', product: 'Prod', destination: 'Lima', logistics_status: 'ready_for_dispatch', has_voucher: true,
      shipment_status: 'in_transit', tracking_state: 'active', pickup_state: 'none',
    })
    expect(body.evidence).toMatchObject({ tracking_state: 'active', request_situation: 'in_transit', arrival_date: null })
    // categories and dates only: the money flags stored with the evidence never leave
    expect(JSON.stringify(body)).not.toMatch(/financial|has_confirmed|has_unconfirmed|paid/)
    expect(Object.keys(body.evidence).sort()).toEqual(['arrival_date', 'date_basis', 'days_since_arrival', 'due_date', 'entered_source', 'pickup_state', 'request_created_at', 'request_situation', 'shipment_status', 'tracking_state'])
    expect(body.request).toEqual({ id: REQ, incident_id: INC, situation: 'in_transit', reason: 'El cliente pide anular', requested_by_name: 'Ana', created_at: '2026-12-01T09:00:00+00:00' })
    expect(body.history).toEqual([{ kind: 'identified', at: '2026-12-01T10:00:00.000001+00:00', by_name: 'Ana', by_role: 'logistics', reason: null }])
  })

  it('reads the CURRENT blockers with the service role, for the session account and this order only', async () => {
    const body = await (await detail()).json()
    expect(h.rpc).toHaveBeenCalledTimes(1)
    expect(h.rpc).toHaveBeenCalledWith('recovery_candidate_blockers', { p_account: ACC, p_order: ORDER })
    expect(body.current_blockers).toEqual(['business_rules_pending', 'unreconciled_payment'])
  })

  it('a failure of that read leaves the detail usable', async () => {
    h.rpc.mockResolvedValue({ data: null, error: { code: '42501' } })
    const res = await detail()
    expect(res.status).toBe(200)
    expect((await res.json()).current_blockers).toBeNull()
  })

  it.each(['dismissed', 'superseded'])('a %s candidate does not read current blockers', async (status) => {
    h.rows.recovery_candidates = [candidate({ status, closed_at: '2026-12-02T10:00:00+00:00', closed_reason: status === 'dismissed' ? 'no relevante' : 'cancelled', closed_by: ME })]
    const body = await (await detail()).json()
    expect(h.rpc).not.toHaveBeenCalled()
    expect(body.current_blockers).toBeNull()
    expect(body.history).toHaveLength(2)
    expect(body.history[1]).toMatchObject({ kind: status, at: '2026-12-02T10:00:00+00:00', reason: status === 'dismissed' ? 'no relevante' : 'cancelled' })
    // the reviewer of a dismissal is named from the account's own members; a system closing names nobody
    expect(body.history[1].by_name).toBe(status === 'dismissed' ? 'Revisora' : null)
  })

  it('a no_pickup candidate has no request', async () => {
    h.rows.recovery_candidates = [candidate({ reason: 'no_pickup', location: 'at_destination', late_cancellation_request_id: null })]
    const body = await (await detail()).json()
    expect(body.request).toBeNull()
    expect(calls('late_cancellation_requests')).toEqual([])
  })

  it('says why dismissing is disabled: not authorised for an open candidate, not identified for a closed one', async () => {
    expect((await (await detail()).json()).permissions).toEqual({ dismiss: false, dismiss_blocked: 'not_authorized' })
    h.rows.recovery_candidates = [candidate({ status: 'dismissed', closed_at: '2026-12-02T10:00:00+00:00', closed_reason: 'x', closed_by: ME })]
    expect((await (await detail()).json()).permissions).toEqual({ dismiss: false, dismiss_blocked: 'not_identified' })
  })

  it.each(['logistics', 'supervisor'])('with the deployment variable on, %s may dismiss an open candidate', async (area) => {
    vi.stubEnv('RECOVERY_CANDIDATES_DISMISS_ENABLED', 'true')
    h.area = area
    expect((await (await detail()).json()).permissions).toEqual({ dismiss: true, dismiss_blocked: null })
  })

  it('an area outside the authorised list is never offered the dismissal, even with the variable on (the rule itself)', () => {
    const on = { RECOVERY_CANDIDATES_DISMISS_ENABLED: 'true' }
    for (const area of ['commercial', 'admin', 'none']) {
      expect(dismissAuthorized(area as never, on)).toBe(false)
      expect(permissionsFor('identified', area as never, on)).toEqual({ dismiss: false, dismiss_blocked: 'not_authorized' })
    }
    for (const area of ['logistics', 'supervisor']) expect(dismissAuthorized(area as never, on)).toBe(true)
    expect(dismissAuthorized('logistics' as never, { RECOVERY_CANDIDATES_DISMISS_ENABLED: 'TRUE' })).toBe(false)
  })

  it('commercial is refused by the route itself, before the detail is read', async () => {
    vi.stubEnv('RECOVERY_CANDIDATES_DISMISS_ENABLED', 'true')
    h.area = 'commercial'
    const res = await detail()
    expect(res.status).toBe(403)
    expect(await res.json()).toEqual({ error: 'operational_role_required' })
    expect(calls('recovery_candidates')).toEqual([])
  })

  it('a database error is an opaque 500', async () => {
    h.errors.order_shipments = { code: '42501' }
    const res = await detail()
    expect(res.status).toBe(500)
    expect(await res.json()).toEqual({ error: 'internal_error' })
  })
})

describe('dismiss: refused while the deployment variable is off or the area is not authorised, with no read and no write', () => {
  it('the authorised areas are exactly the ones the database already lets act on incidents', () => {
    expect([...DISMISS_AUTHORIZED_AREAS]).toEqual(['logistics', 'supervisor'])
  })

  it.each([
    ['variable unset', ''],
    ['variable false', 'false'],
  ])('%s: 403 dismiss_not_authorized for every area, nothing is read and no function is called', async (_n, value) => {
    vi.stubEnv('RECOVERY_CANDIDATES_DISMISS_ENABLED', value)
    for (const area of ['logistics', 'supervisor']) {
      h.area = area
      h.calls.length = 0
      const res = await dismiss({ reason: 'no relevante' })
      expect(res.status).toBe(403)
      expect(await res.json()).toEqual({ error: 'dismiss_not_authorized' })
      expect(calls('recovery_candidates')).toEqual([])
      expect(h.rpc).not.toHaveBeenCalled()
    }
  })

  it('the variable on does not let commercial dismiss: refused by the route before anything is read or called', async () => {
    vi.stubEnv('RECOVERY_CANDIDATES_DISMISS_ENABLED', 'true')
    h.area = 'commercial'
    const res = await dismiss({ reason: 'no relevante' })
    expect(res.status).toBe(403)
    expect(await res.json()).toEqual({ error: 'operational_role_required' })
    expect(calls('recovery_candidates')).toEqual([])
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('a refusal comes before any input is judged, so nothing about the candidate leaks', async () => {
    for (const body of [{}, { reason: '' }, { reason: 'a'.repeat(301) }, { reason: 'ok' }]) {
      const res = await dismiss(body, 'c0000000-0000-4000-8000-0000000000ff')
      expect(res.status).toBe(403)
    }
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it.each([
    ['no Origin', { 'content-type': 'application/json' }, 403, 'cross_origin_refused'],
    ['another Origin', { origin: 'https://evil.example.com', 'content-type': 'application/json' }, 403, 'cross_origin_refused'],
    ['cross-site fetch', { ...SAME_ORIGIN, 'sec-fetch-site': 'cross-site' }, 403, 'cross_origin_refused'],
    ['form post', { origin: SITE, 'content-type': 'text/plain' }, 415, 'json_required'],
  ])('%s: %i %s, before the session is read', async (_n, headers, status, error) => {
    const res = await dismiss({ reason: 'x' }, CAND, headers)
    expect(res.status).toBe(status)
    expect(await res.json()).toEqual({ error })
    expect(h.account).not.toHaveBeenCalled()
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('rate limit: 429 and nothing is called', async () => {
    h.limitOk = false
    expect((await dismiss({ reason: 'x' })).status).toBe(429)
    expect(h.rpc).not.toHaveBeenCalled()
  })
})

// The dismissal itself, with the deployment variable on and an authorised area. Nothing here mutates the authorised list.
describe('dismiss (authorised area, deployment variable on)', () => {
  beforeEach(() => {
    vi.stubEnv('RECOVERY_CANDIDATES_DISMISS_ENABLED', 'true')
    h.area = 'supervisor'
    h.rpc.mockResolvedValue({ data: { ok: true, changed: true, status: 'dismissed' }, error: null })
  })

  it('both locks are needed: the area alone, without the variable, does nothing', async () => {
    vi.stubEnv('RECOVERY_CANDIDATES_DISMISS_ENABLED', '')
    expect((await dismiss({ reason: 'x' })).status).toBe(403)
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('another area stays refused', async () => {
    h.area = 'commercial'
    expect((await dismiss({ reason: 'x' })).status).toBe(403)
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('calls the F3-04A function with the SESSION account and actor, never those of the body, after reading the candidate with the caller\'s client', async () => {
    const res = await dismiss({ reason: '  no relevante  ', account_id: 'evil', p_actor: 'evil', actor: 'evil' })
    expect(res.status).toBe(200)
    expect(await res.json()).toEqual({ ok: true, status: 'dismissed', changed: true })
    expect(h.rpc).toHaveBeenCalledTimes(1)
    expect(h.rpc).toHaveBeenCalledWith('dismiss_recovery_candidate', { p_account: ACC, p_actor: ME, p_candidate: CAND, p_reason: 'no relevante' })
    expect(calls('recovery_candidates')[0].eq).toEqual([['account_id', ACC], ['id', CAND]])
  })

  it('shows the dismissal as possible in the detail of an open candidate', async () => {
    expect((await (await detail()).json()).permissions).toEqual({ dismiss: true, dismiss_blocked: null })
  })

  it.each([
    ['no reason', {}, 400, 'reason_required'],
    ['blank reason', { reason: '   ' }, 400, 'reason_required'],
    ['reason as a number', { reason: 5 }, 400, 'reason_required'],
    ['reason of 301', { reason: 'a'.repeat(301) }, 400, 'reason_too_long'],
  ])('%s: %i %s, nothing read or called', async (_n, body, status, error) => {
    const res = await dismiss(body)
    expect(res.status).toBe(status)
    expect(await res.json()).toEqual({ error })
    expect(h.rpc).not.toHaveBeenCalled()
    expect(calls('recovery_candidates')).toEqual([])
  })

  it('accepts exactly 300 characters', async () => {
    expect((await dismiss({ reason: 'a'.repeat(300) })).status).toBe(200)
  })

  it('an unknown, malformed or foreign candidate is a 404 and never reaches the function', async () => {
    expect((await dismiss({ reason: 'x' }, 'nope')).status).toBe(404)
    h.rows.recovery_candidates = [candidate({ account_id: 'a0000000-0000-4000-8000-0000000000ff' })]
    expect((await dismiss({ reason: 'x' })).status).toBe(404)
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('a repeat of the same dismissal answers changed: false', async () => {
    h.rpc.mockResolvedValue({ data: { ok: true, changed: false, status: 'dismissed' }, error: null })
    expect(await (await dismiss({ reason: 'x' })).json()).toEqual({ ok: true, status: 'dismissed', changed: false })
  })

  it.each([
    [{ ok: false, reason: 'not_identified', status: 'superseded' }, 409, { error: 'not_identified', status: 'superseded' }],
    [{ ok: false, reason: 'not_found' }, 404, { error: 'not_found' }],
    [{ ok: false, reason: 'disabled' }, 403, { error: 'feature_disabled' }],
  ])('the database answer %j becomes %i', async (answer, status, expected) => {
    h.rpc.mockResolvedValue({ data: answer, error: null })
    const res = await dismiss({ reason: 'x' })
    expect(res.status).toBe(status)
    expect(await res.json()).toEqual(expected)
  })

  it.each([
    [{ code: '42501', message: 'feature_disabled' }, 403, 'feature_disabled'],
    [{ code: '42501', message: 'anything' }, 403, 'forbidden'],
    [{ code: '22023', message: 'invalid_request' }, 400, 'invalid_request'],
    [{ code: '23505', message: 'duplicate key value violates "recovery_candidates_basis_once"' }, 500, 'internal_error'],
  ])('database error %j: %i %s, without leaking the message', async (error, status, expected) => {
    h.rpc.mockResolvedValue({ data: null, error })
    const res = await dismiss({ reason: 'x' })
    const body = await res.json()
    expect(res.status).toBe(status)
    expect(body).toEqual({ error: expected })
    expect(JSON.stringify(body)).not.toMatch(/duplicate|basis_once/)
  })

  it('calls no other function and touches no table but the candidate read', async () => {
    await dismiss({ reason: 'x' })
    expect(h.rpc.mock.calls.map((c) => c[0])).toEqual(['dismiss_recovery_candidate'])
    const touched = new Set((h.calls as Call[]).map((c) => c.table))
    for (const table of ['order_payments', 'order_cancellations', 'order_shipments', 'order_documents', 'order_logistics', 'messages']) expect(touched.has(table)).toBe(false)
  })
})
