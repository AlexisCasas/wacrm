import { beforeEach, describe, expect, it, vi } from 'vitest'

// Route handlers of the incidents inbox against a RECORDING fake client: what is asked, of which client, with which account and actor.
// This does NOT prove row-level security, transitions or versions: those live in the database and are proven by supabase/ci/logistics-*.sql.

const ACC = 'a0000000-0000-4000-8000-000000000001'
const ME = 'b0000000-0000-4000-8000-000000000001'
const OTHER = 'b0000000-0000-4000-8000-000000000002'
const INC = 'c0000000-0000-4000-8000-000000000001'
const ORDER = 'd0000000-0000-4000-8000-000000000001'
const DOC = 'e0000000-0000-4000-8000-000000000001'

interface Call {
  table: string
  select?: string
  eq: Array<[string, unknown]>
  neq: Array<[string, unknown]>
  is: Array<[string, unknown]>
  in: Array<[string, unknown[]]>
  or: string[]
  order: Array<[string, boolean]>
  limit?: number
}

const h = vi.hoisted(() => ({
  calls: [] as unknown[],
  rows: {} as Record<string, Array<Record<string, unknown>>>,
  errors: {} as Record<string, { code: string }>,
  role: 'agent' as string,
  area: 'supervisor' as string | null,
  mvp: true,
  rpc: vi.fn(),
  account: vi.fn(),
}))

function builder(table: string) {
  const call: Call = { table, eq: [], neq: [], is: [], in: [], or: [], order: [] }
  ;(h.calls as Call[]).push(call)
  // honour the eq filters, so a foreign or unrelated id really finds nothing
  const matching = () => (h.rows[table] ?? []).filter((row) =>
    call.eq.every(([c, v]) => !(c in row) || row[c] === v)
    && call.neq.every(([c, v]) => !(c in row) || row[c] !== v))
  const result = () => (h.errors[table] ? { data: null, error: h.errors[table] } : { data: matching().slice(0, call.limit), error: null })
  const b: Record<string, unknown> = {
    select: (s: string) => ((call.select = s), b),
    eq: (c: string, v: unknown) => (call.eq.push([c, v]), b),
    neq: (c: string, v: unknown) => (call.neq.push([c, v]), b),
    is: (c: string, v: unknown) => (call.is.push([c, v]), b),
    in: (c: string, v: unknown[]) => (call.in.push([c, v]), b),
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

vi.mock('@/lib/auth/account', () => ({
  getCurrentAccount: () => h.account(),
  toErrorResponse: (e: Error) => new Response(JSON.stringify({ error: e.message }), { status: e.message === 'Unauthorized' ? 401 : 500 }),
}))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    rpc: h.rpc,
    from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { logistics_mvp_enabled: h.mvp }, error: null }) }) }) }),
  }),
}))

import { POST } from './[id]/actions/route'
import { GET as detailRoute } from './[id]/route'
import { GET as accessRoute } from './access/route'
import { GET as assigneesRoute } from './assignees/route'
import { GET as listRoute } from './route'

const incident = (over: Record<string, unknown> = {}) => ({
  id: INC,
  account_id: ACC,
  type_code: 'AUD-07',
  subject_kind: 'order',
  order_id: ORDER,
  document_id: null,
  cause: null,
  priority: 'medium',
  status: 'in_progress',
  assignee_user_id: ME,
  assignee_name: 'Yo',
  detected_at: '2026-11-30T10:00:00.000001+00:00',
  updated_at: '2026-11-30T11:00:00+00:00',
  row_version: 3,
  reopen_count: 0,
  area: 'logistics',
  action: null,
  resolution: null,
  resolved_at: null,
  resolved_by_name: null,
  ...over,
})

const calls = (table: string) => (h.calls as Call[]).filter((c) => c.table === table)
const list = (query = '') => listRoute(new Request(`http://x/api/orders/incidents${query}`))
const detail = (id = INC) => detailRoute(new Request('http://x'), { params: Promise.resolve({ id }) })
const SITE = 'https://crm.example.com'
const SAME_ORIGIN = { origin: SITE, 'content-type': 'application/json' }
const act = (body: unknown, id = INC, headers: Record<string, string> = SAME_ORIGIN) =>
  POST(new Request('http://x', { method: 'POST', body: JSON.stringify(body), headers }), { params: Promise.resolve({ id }) })
let keys = 0
const key = () => `request-${++keys}-abcdef`

beforeEach(() => {
  vi.stubEnv('NEXT_PUBLIC_SITE_URL', SITE)
  h.calls.length = 0
  h.errors = {}
  h.role = 'agent'
  h.area = 'supervisor'
  h.mvp = true
  h.rows = {
    logistics_incident_settings: [{ account_id: ACC, enabled: true }],
    logistics_incidents: [incident()],
    logistics_incident_types: [{ code: 'AUD-07', title: 'Plantilla fallida' }],
    logistics_incident_events: [],
    logistics_incident_evidence: [],
    order_confirmations: [{ id: ORDER, account_id: ACC, customer_name: 'Cliente Sintético', product: 'Prod', price: '10', destination: 'Lima' }],
    order_documents: [{ id: DOC, account_id: ACC, order_id: ORDER, kind: 'voucher', status: 'pending_review', created_at: '2026-11-30T00:00:00Z' }],
    order_payments: [],
    profiles: [{ user_id: ME, account_id: ACC, full_name: 'Yo', operational_role: 'supervisor' }],
  }
  h.rpc.mockReset().mockResolvedValue({ data: { ok: true, status: 'in_progress', row_version: 4, changed: true }, error: null })
  h.account.mockReset().mockImplementation(async () => ({ supabase: { from: builder }, userId: ME, accountId: ACC, role: h.role }))
})

describe('access: hidden and refused by default', () => {
  it.each([
    ['no settings row', () => (h.rows.logistics_incident_settings = [])],
    ['switch off', () => (h.rows.logistics_incident_settings = [{ account_id: ACC, enabled: false }])],
    ['tables missing / lookup error', () => (h.errors.logistics_incident_settings = { code: '42P01' })],
    ['logistics module off', () => (h.mvp = false)],
    ['commercial', () => (h.area = 'commercial')],
    ['no operational area', () => (h.area = null)],
    ['viewer in the logistics area', () => ((h.role = 'viewer'), (h.area = 'logistics'))],
  ])('%s: no entry, no data, no action', async (_name, arrange) => {
    arrange()
    expect(await (await accessRoute()).json()).toEqual({ inbox: false })
    for (const res of [await list(), await detail(), await assigneesRoute(), await act({ action: 'take', request_key: key(), expected_version: 3 })]) {
      expect(res.status).toBe(403)
    }
    expect(calls('logistics_incidents')).toEqual([])
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it.each(['logistics', 'supervisor'])('%s with the switch on gets in', async (area) => {
    h.area = area
    expect(await (await accessRoute()).json()).toEqual({ inbox: true })
    expect((await list()).status).toBe(200)
  })

  it('without a session every endpoint answers 401', async () => {
    h.account.mockRejectedValue(new Error('Unauthorized'))
    for (const res of [await accessRoute(), await list(), await detail(), await act({})]) expect(res.status).toBe(401)
  })
})

describe('list: server-side filters, limits and pagination', () => {
  it('always scopes by the SESSION account, whatever the query says', async () => {
    const body = await (await list('?account_id=evil')).json()
    expect(calls('logistics_incidents')[0].eq).toEqual([['account_id', ACC]])
    expect(calls('order_confirmations')[0].eq).toEqual([['account_id', ACC]])
    expect(body.incidents[0]).toMatchObject({ type_title: 'Plantilla fallida', customer_name: 'Cliente Sintético' })
    expect(body.me).toBe(ME)
  })

  it('excludes financial AUD-14 incidents from logistics list without changing other categories', async () => {
    const financial = incident({ id: 'c0000000-0000-4000-8000-000000000009', type_code: 'AUD-14' })
    h.rows.logistics_incidents = [incident(), financial]
    const response = await list()
    expect(response.status).toBe(200)
    const body = await response.json()
    expect(body.incidents).toHaveLength(1)
    expect(body.incidents[0].type_code).toBe('AUD-07')
    expect(calls('logistics_incidents')[0].neq).toEqual([['type_code', 'AUD-14']])
  })

  it('shows only stored shipment context for the session account and a paged order', async () => {
    h.rows.order_shipments = [{ order_id: ORDER, account_id: ACC, logistic_status: 'at_destination' }]
    const body = await (await list('?account_id=another-account')).json()
    expect(body.incidents[0]).toMatchObject({
      customer_name: 'Cliente Sintético',
      product: 'Prod',
      shalom_status: 'at_destination',
    })
    expect(calls('order_confirmations')[0].eq).toEqual([['account_id', ACC]])
    expect(calls('order_shipments')[0].eq).toEqual([['account_id', ACC]])
    expect(calls('order_confirmations')[0].in).toEqual([['id', [ORDER]]])
    expect(calls('order_shipments')[0].in).toEqual([['order_id', [ORDER]]])
    expect(calls('order_shipments')[0].select).toBe('order_id, logistic_status')
  })

  it('has no invented Shalom status when no shipment exists or its read fails', async () => {
    expect((await (await list()).json()).incidents[0].shalom_status).toBeNull()
    h.calls.length = 0
    h.errors.order_shipments = { code: '42501' }
    const res = await list()
    expect(res.status).toBe(200)
    expect((await res.json()).incidents[0]).toMatchObject({
      customer_name: 'Cliente Sintético',
      product: 'Prod',
      shalom_status: null,
    })
  })

  it('does not query order or shipment context for an empty incident page', async () => {
    h.rows.logistics_incidents = []
    expect((await (await list()).json()).incidents).toEqual([])
    expect(calls('order_confirmations')).toEqual([])
    expect(calls('order_shipments')).toEqual([])
  })

  it('applies status, type, priority and responsible', async () => {
    await list('?status=detected&type=AUD-07&priority=high&assignee=me')
    expect(calls('logistics_incidents')[0].eq).toEqual([
      ['account_id', ACC],
      ['status', 'detected'],
      ['type_code', 'AUD-07'],
      ['priority', 'high'],
      ['assignee_user_id', ME],
    ])
    h.calls.length = 0
    await list('?assignee=none')
    expect(calls('logistics_incidents')[0].is).toEqual([['assignee_user_id', null]])
  })

  it('searches only by order / voucher reference, as an id range', async () => {
    await list('?q=d0000000')
    expect(calls('logistics_incidents')[0].or[0]).toBe(
      'and(order_id.gte.d0000000-0000-0000-0000-000000000000,order_id.lte.d0000000-ffff-ffff-ffff-ffffffffffff),and(document_id.gte.d0000000-0000-0000-0000-000000000000,document_id.lte.d0000000-ffff-ffff-ffff-ffffffffffff)',
    )
  })

  it.each([
    ['?q=abc', 'invalid_search'],
    ['?q=Juan%20Perez', 'invalid_search'],
    ['?q=d0000000),id.not.is.null', 'invalid_search'],
    ['?status=closed', 'invalid_status'],
    ['?type=AUD-15', 'invalid_type'],
    ['?priority=urgent', 'invalid_priority'],
    ['?assignee=evil', 'invalid_assignee'],
    ['?limit=500', 'invalid_limit'],
    ['?cursor=zzz', 'invalid_cursor'],
  ])('refuses %s', async (query, error) => {
    const res = await list(query)
    expect(res.status).toBe(400)
    expect(await res.json()).toEqual({ error })
    expect(calls('logistics_incidents')).toEqual([])
  })

  it('pages by (detected_at, id) and returns a cursor only when there is more', async () => {
    h.rows.logistics_incidents = [incident(), incident({ id: 'c0000000-0000-4000-8000-000000000002' })]
    const first = await (await list('?limit=1')).json()
    expect(first.incidents).toHaveLength(1)
    expect(calls('logistics_incidents')[0].limit).toBe(2)
    expect(calls('logistics_incidents')[0].order).toEqual([
      ['detected_at', false],
      ['id', false],
    ])
    h.calls.length = 0
    h.rows.logistics_incidents = [incident({ id: 'c0000000-0000-4000-8000-000000000002' })]
    const second = await (await list(`?limit=1&cursor=${first.next_cursor}`)).json()
    expect(calls('logistics_incidents')[0].or[0]).toContain('detected_at.lt.2026-11-30T10:00:00.000001+00:00')
    expect(second.next_cursor).toBeNull()
  })

  it('an empty account is an empty list', async () => {
    h.rows.logistics_incidents = []
    expect(await (await list()).json()).toMatchObject({ incidents: [], next_cursor: null })
  })

  it('a database error is a 500 without details', async () => {
    h.errors.logistics_incidents = { code: 'XX000' }
    const res = await list()
    expect(res.status).toBe(500)
    expect(await res.json()).toEqual({ error: 'internal_error' })
  })
})

describe('detail', () => {
  it('returns history oldest first, hides the engine name and only the listed detail keys', async () => {
    h.rows.logistics_incident_events = [
      { id: 'ev2', version: 2, event_type: 'reopened', from_status: 'resolved', to_status: 'detected', actor_name: 'system', actor_role: 'system', reason: 'x', detail: { trigger: 'returned', previous_resolution: 'ok', previous_resolved_by: 'secret' }, created_at: '2026-11-30T12:00:00Z' },
      { id: 'ev1', version: 1, event_type: 'created', from_status: null, to_status: 'detected', actor_name: 'Ana', actor_role: 'logistics', reason: null, detail: {}, created_at: '2026-11-30T10:00:00Z' },
    ]
    const body = await (await detail()).json()
    expect(body.events.map((e: { version: number }) => e.version)).toEqual([1, 2])
    expect(body.events[1]).toMatchObject({ actor_name: null, trigger: 'returned', previous_resolution: 'ok' })
    expect(JSON.stringify(body)).not.toContain('secret')
    expect(body.order).toMatchObject({ id: ORDER, total: 10 })
    expect(calls('order_confirmations')[0].select).not.toMatch(/dni|phone/)
  })

  it('an order the caller cannot read is simply absent', async () => {
    h.rows.order_confirmations = []
    const body = await (await detail()).json()
    expect(body.order).toBeNull()
    expect(body.incident.customer_name).toBeNull()
  })

  it.each(['not-an-id', 'c0000000-0000-4000-8000-00000000ffff'])('unknown or foreign id %s: 404', async (id) => {
    expect((await detail(id)).status).toBe(404)
  })

  it.each([
    ['supervisor', 'detected', null, { take: true, assign: true, resolve: false, reopen: false, evidence: true, dismiss: true }],
    ['supervisor', 'in_progress', OTHER, { take: true, assign: true, resolve: true, reopen: false, evidence: true, dismiss: true }],
    ['logistics', 'detected', null, { take: true, assign: false, resolve: false, reopen: false, evidence: true, dismiss: false }],
    ['logistics', 'in_progress', ME, { take: false, assign: false, resolve: true, reopen: false, evidence: true, dismiss: false }],
    ['logistics', 'in_progress', OTHER, { take: false, assign: false, resolve: false, reopen: false, evidence: true, dismiss: false }],
    ['logistics', 'resolved', OTHER, { take: false, assign: false, resolve: false, reopen: true, evidence: false, dismiss: false }],
  ])('offers to %s on %s (responsible %s) what the database would accept', async (area, status, assignee, expected) => {
    h.area = area
    h.rows.logistics_incidents = [incident({ status, assignee_user_id: assignee })]
    expect((await (await detail()).json()).permissions).toEqual(expected)
  })
})

describe('actions', () => {
  const params = () => h.rpc.mock.calls[0][1]

  it('take assigns the SESSION user in the SESSION account, ignoring anything the browser claims', async () => {
    const res = await act({ action: 'take', request_key: 'request-take-1', expected_version: 3, account_id: 'evil', actor_id: OTHER, assignee_user_id: OTHER })
    expect(res.status).toBe(200)
    expect(h.rpc.mock.calls[0][0]).toBe('assign_logistics_incident')
    expect(params()).toEqual({ p_account: ACC, p_actor: ME, p_request_key: 'ui:request-take-1', p_incident: INC, p_expected_version: 3, p_assignee: ME })
  })

  it('assign passes the chosen member', async () => {
    await act({ action: 'assign', request_key: key(), expected_version: 3, assignee_user_id: OTHER })
    expect(params()).toMatchObject({ p_actor: ME, p_assignee: OTHER })
  })

  it('resolve and reopen call their functions with the explanation and evidence', async () => {
    await act({ action: 'resolve', request_key: key(), expected_version: 3, resolution: '  revisado  ' })
    expect(h.rpc.mock.calls[0]).toEqual(['resolve_logistics_incident', expect.objectContaining({ p_resolution: 'revisado', p_evidence: null })])
    h.rpc.mockClear()
    await act({ action: 'reopen', request_key: key(), expected_version: 3, reason: 'volvió', evidence: [{ kind: 'note', note: 'visto' }] })
    expect(h.rpc.mock.calls[0]).toEqual(['reopen_logistics_incident', expect.objectContaining({ p_reason: 'volvió', p_evidence: [{ kind: 'note', note: 'visto' }] })])
  })

  it('add evidence accepts a document of the incident order and needs no version', async () => {
    await act({ action: 'evidence', request_key: key(), evidence: [{ kind: 'order_document', ref_id: DOC }] })
    expect(h.rpc.mock.calls[0][0]).toBe('add_logistics_incident_evidence')
    expect(params()).not.toHaveProperty('p_expected_version')
    const lookup = calls('order_documents').at(-1)!
    expect(lookup.eq).toEqual([['account_id', ACC], ['id', DOC], ['order_id', ORDER]])
  })

  it.each([
    ['a document of another order', { kind: 'order_document', ref_id: DOC }, () => (h.rows.order_documents = [{ id: DOC, account_id: ACC, order_id: 'd0000000-0000-4000-8000-00000000ffff' }])],
    ['a foreign account document', { kind: 'order_document', ref_id: DOC }, () => (h.rows.order_documents = [{ id: DOC, account_id: 'other', order_id: ORDER }])],
    ['a payment that is not there', { kind: 'payment', ref_id: DOC }, () => {}],
    ['a chat message', { kind: 'message', ref_id: DOC }, () => {}],
    ['an extra field', { kind: 'note', note: 'x', url: 'http://x' }, () => {}],
    ['a note with a reference', { kind: 'note', note: 'x', ref_id: DOC }, () => {}],
  ])('refuses %s as evidence and calls nothing privileged', async (_name, item, arrange) => {
    arrange()
    const res = await act({ action: 'evidence', request_key: key(), evidence: [item] })
    expect(res.status).toBe(400)
    expect(await res.json()).toEqual({ error: 'invalid_evidence' })
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it.each([
    [{ action: 'delete', request_key: 'request-aaaaaaa' }, 'invalid_action'],
    [{ action: 'take', request_key: 'x', expected_version: 1 }, 'invalid_request_key'],
    [{ action: 'take', request_key: 'request-aaaaaaa' }, 'invalid_version'],
    [{ action: 'assign', request_key: 'request-aaaaaaa', expected_version: 1, assignee_user_id: 'x' }, 'invalid_assignee'],
    [{ action: 'resolve', request_key: 'request-aaaaaaa', expected_version: 1, resolution: '  ' }, 'resolution_required'],
    [{ action: 'reopen', request_key: 'request-aaaaaaa', expected_version: 1, reason: 'x' }, 'evidence_required'],
    [{ action: 'reopen', request_key: 'request-aaaaaaa', expected_version: 1, reason: '', evidence: [{ kind: 'note', note: 'n' }] }, 'reason_required'],
    [{ action: 'evidence', request_key: 'request-aaaaaaa', evidence: [] }, 'evidence_required'],
  ])('refuses %j before the database', async (body, error) => {
    const res = await act(body)
    expect(res.status).toBe(400)
    expect(await res.json()).toEqual({ error })
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('an incident the caller cannot see is 404 and nothing runs', async () => {
    h.rows.logistics_incidents = []
    expect((await act({ action: 'take', request_key: key(), expected_version: 1 })).status).toBe(404)
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('a stale version is a 409 with the current version, and is not retried', async () => {
    h.rpc.mockResolvedValue({ data: { ok: false, reason: 'stale_version', row_version: 9 }, error: null })
    const res = await act({ action: 'take', request_key: key(), expected_version: 3 })
    expect(res.status).toBe(409)
    expect(await res.json()).toEqual({ error: 'stale_version', row_version: 9 })
    expect(h.rpc).toHaveBeenCalledTimes(1)
  })

  it.each([
    [{ code: '42501', message: 'forbidden' }, 403, 'forbidden'],
    [{ code: '42501', message: 'feature_disabled' }, 403, 'feature_disabled'],
    [{ code: '22023', message: 'request_key_conflict' }, 409, 'request_key_conflict'],
    [{ code: 'XX000', message: 'relation "secret" does not exist' }, 500, 'internal_error'],
  ])('maps database error %j without leaking it', async (error, status, name) => {
    h.rpc.mockResolvedValue({ data: null, error })
    const res = await act({ action: 'take', request_key: key(), expected_version: 3 })
    expect(res.status).toBe(status)
    expect(await res.json()).toEqual({ error: name })
  })
})

describe('cross-origin protection of the action route', () => {
  const body = { action: 'take', request_key: 'request-csrf-0001', expected_version: 3 }

  it.each<[string, Record<string, string>, number]>([
    ['another origin', { ...SAME_ORIGIN, origin: 'https://attacker.example' }, 403],
    ['a sibling subdomain', { ...SAME_ORIGIN, origin: 'https://other.example.com' }, 403],
    ['no Origin', { 'content-type': 'application/json' }, 403],
    ['Fetch Metadata cross-site', { ...SAME_ORIGIN, 'sec-fetch-site': 'cross-site' }, 403],
    ['text/plain', { ...SAME_ORIGIN, 'content-type': 'text/plain' }, 415],
  ])('refuses %s before reading the session or the database', async (_name, headers, status) => {
    const res = await act(body, INC, headers)
    expect(res.status).toBe(status)
    expect(h.account).not.toHaveBeenCalled()
    expect(h.calls).toEqual([])
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('with the right origin a missing session is still 401', async () => {
    h.account.mockRejectedValue(new Error('Unauthorized'))
    expect((await act(body)).status).toBe(401)
    expect(h.rpc).not.toHaveBeenCalled()
  })
})

describe('assignees', () => {
  it('lists only this account, without emails', async () => {
    const body = await (await assigneesRoute()).json()
    expect(body.assignees).toEqual([{ user_id: ME, name: 'Yo', operational_role: 'supervisor' }])
    const query = calls('profiles').at(-1)!
    expect(query.eq).toEqual([['account_id', ACC]])
    expect(query.select).not.toContain('email')
  })
})
