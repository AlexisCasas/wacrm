// F3-01C.1 · REAL integration of the logistics incidents inbox: the built application answers HTTP, with real Supabase Auth sessions (cookies),
// real PostgREST, row-level security and database functions. Nothing is mocked.
//
// Runs only against a DISPOSABLE local stack (.github/workflows/f3-inbox-integration.yml); skipped everywhere else. It needs:
//   LOCAL_URL=http://127.0.0.1:55321  LOCAL_ANON  LOCAL_SERVICE  APP_URL=http://127.0.0.1:3000
// Synthetic data only. Never print a key, a cookie or a token.
import { randomUUID, createHash } from 'node:crypto'

import { createServerClient } from '@supabase/ssr'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'

import { createWorld, QA_ENABLED, type QaActor, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

const APP = process.env.APP_URL ?? ''
if (APP && APP !== 'http://127.0.0.1:3000') throw new Error('refusing to run against a non-local application')
const ENABLED = QA_ENABLED && APP !== ''
// In the integration workflow a silent skip would look like success.
if (process.env.F3_QA_REQUIRED && !ENABLED) throw new Error('F3 integration required but the local stack / app is not configured')

type Cookie = { header: string; options: Array<Record<string, unknown>> }
type Reply = { status: number; body: Record<string, unknown>; headers: Headers }

let w: QaWorld
const sessions = new Map<string, Cookie>()
/** orders, incidents and documents created for the tests */
const ids: Record<string, string> = {}

/** The cookies a browser would hold after signing in: produced by the same library the application uses. */
async function signIn(actor: QaActor): Promise<Cookie> {
  const jar = new Map<string, string>()
  const options: Array<Record<string, unknown>> = []
  const client = createServerClient(process.env.LOCAL_URL!, process.env.LOCAL_ANON!, {
    cookies: {
      getAll: () => [...jar].map(([name, value]) => ({ name, value })),
      setAll: (list) =>
        list.forEach((c) => {
          if (c.value) {
            jar.set(c.name, c.value)
            options.push(c.options as Record<string, unknown>)
          } else jar.delete(c.name)
        }),
    },
  })
  const { error } = await client.auth.signInWithPassword({ email: actor.email, password: actor.password })
  if (error) throw new Error('synthetic sign-in failed')
  for (let i = 0; i < 50 && jar.size === 0; i++) await new Promise((r) => setTimeout(r, 100))
  if (jar.size === 0) throw new Error('no session cookie was produced')
  return { header: [...jar].map(([name, value]) => `${name}=${value}`).join('; '), options }
}

async function api(actor: QaActor | null, method: 'GET' | 'POST' | 'OPTIONS', path: string, body?: unknown, headers: Record<string, string> = {}): Promise<Reply> {
  const res = await fetch(`${APP}${path}`, {
    method,
    redirect: 'manual',
    headers: { ...(actor ? { cookie: sessions.get(actor.id)!.header } : {}), ...(body === undefined ? {} : { 'content-type': 'application/json' }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  })
  const text = await res.text()
  let json: Reply['body'] = {}
  try {
    json = JSON.parse(text)
  } catch {
    /* not JSON (page, preflight) */
  }
  return { status: res.status, body: json, headers: res.headers }
}

const BASE = '/api/orders/incidents'
const list = (actor: QaActor, query = '') => api(actor, 'GET', `${BASE}${query}`)
const detail = (actor: QaActor, id: string) => api(actor, 'GET', `${BASE}/${id}`)
const act = (actor: QaActor | null, id: string, body: Record<string, unknown>, headers?: Record<string, string>) =>
  api(actor, 'POST', `${BASE}/${id}/actions`, { request_key: randomUUID(), ...body }, headers)

type IncidentRow = { id: string; account_id: string; status: string; assignee_user_id: string | null; row_version: number; reopen_count: number }
async function row(id: string): Promise<IncidentRow> {
  const { data, error } = await w.admin.from('logistics_incidents').select('id, account_id, status, assignee_user_id, row_version, reopen_count').eq('id', id).single()
  if (error) throw error
  return data as IncidentRow
}
async function history(id: string) {
  const { data, error } = await w.admin.from('logistics_incident_events').select('version, event_type, actor_user_id, account_id').eq('incident_id', id).order('version')
  if (error) throw error
  return data as Array<{ version: number; event_type: string; actor_user_id: string; account_id: string }>
}
const evidenceCount = async (id: string) => (await w.admin.from('logistics_incident_evidence').select('id', { count: 'exact', head: true }).eq('incident_id', id)).count

/** Everything the inbox must never change. */
async function business(): Promise<string> {
  const parts: string[] = []
  for (const [table, key] of [
    ['order_confirmations', 'id'], ['order_documents', 'id'], ['order_payments', 'id'], ['order_financials', 'order_id'],
    ['order_shipments', 'id'], ['order_logistics', 'order_id'], ['notifications', 'id'],
  ] as const) {
    const { data, error } = await w.admin.from(table).select('*').in('account_id', [w.acc, w.accForeign]).order(key)
    if (error) throw new Error(`fingerprint ${table}: ${error.code}`)
    parts.push(JSON.stringify(data))
  }
  return createHash('sha256').update(parts.join('|')).digest('hex')
}

async function newIncident(name: string, over: { account?: string; actor?: string; type?: string; kind?: string; subject: string; cause?: string }) {
  const { data, error } = await w.admin.rpc('create_logistics_incident', {
    p_account: over.account ?? w.acc,
    p_actor: over.actor ?? w.sup.id,
    p_request_key: `qa-${name}-${randomUUID()}`,
    p_type: over.type ?? 'AUD-04',
    p_subject_kind: over.kind ?? 'order',
    p_subject_id: over.subject,
    p_cause_key: over.cause ?? name,
  })
  if (error) throw new Error(`create ${name}: ${error.code} ${error.message}`)
  ids[name] = (data as { incident_id: string }).incident_id
  return ids[name]
}

async function newDocument(name: string, account: string, order: string | null, uploader: string) {
  const id = randomUUID()
  const { error } = await w.admin.from('order_documents').insert({
    id,
    account_id: account,
    order_id: order,
    kind: 'voucher',
    status: 'pending_review',
    association: order ? 'direct' : 'pending',
    request_key: `${w.tag}-${name}`,
    storage_path: `account-${account}/orders/x/vouchers/${id}/v.pdf`,
    original_filename: 'v.pdf',
    mime_type: 'application/pdf',
    size_bytes: 10,
    content_hash: createHash('sha256').update(name).digest('hex'),
    source: 'upload',
    uploaded_by: uploader,
  })
  if (error) throw new Error(`document ${name}: ${error.code}`)
  ids[name] = id
}

describe.skipIf(!ENABLED)('F3-01C.1 · incidents inbox against a real stack', { timeout: 60_000 }, () => {
  beforeAll(async () => {
    w = await createWorld()
    for (const account of [w.acc, w.accForeign]) {
      const payments = await w.admin.from('order_payment_settings').upsert({ account_id: account, order_payments_enabled: true })
      if (payments.error) throw payments.error
      const inbox = await w.admin.from('logistics_incident_settings').insert({ account_id: account, enabled: true })
      if (inbox.error) throw inbox.error
    }
    ids.orderA = await w.mkOrder(w.acc, 'a', { customer_name: 'Cliente Alfa' })
    ids.orderB = await w.mkOrder(w.acc, 'b', { customer_name: 'Cliente Beta' })
    ids.orderOld = await w.mkOrder(w.acc, 'old', { customer_name: 'Cliente Antiguo', confirmed_at: '2026-01-01T00:00:00Z' })
    ids.orderForeign = await w.mkOrder(w.accForeign, 'f', { customer_name: 'Cliente Ajeno' })
    await newDocument('docA', w.acc, ids.orderA, w.sup.id)
    await newDocument('docB', w.acc, ids.orderB, w.sup.id)
    await newDocument('docForeign', w.accForeign, ids.orderForeign, w.foreign.id)
    await newDocument('docLoose', w.acc, null, w.sup.id)
    const shipment = await w.admin.from('order_shipments').insert({ order_id: ids.orderB, account_id: w.acc, tracking_number: '12345678', tracking_code: 'AB12', created_by: w.sup.id })
    if (shipment.error) throw shipment.error
    for (const [name, order] of [['payA', ids.orderA], ['payB', ids.orderB]] as const) {
      const { data, error } = await w.admin.rpc('register_order_payment', {
        p_account: w.acc, p_actor: w.sup.id, p_order: order, p_request_key: `${w.tag}-${name}`, p_amount: '5', p_kind: 'advance',
        p_method: null, p_operation_number: null, p_paid_at: new Date().toISOString(), p_evidence: null, p_notes: null,
      })
      if (error || !(data as { payment_id?: string }).payment_id) throw new Error(`payment ${name}`)
      ids[name] = (data as { payment_id: string }).payment_id
    }
    await newIncident('main', { subject: ids.orderA, type: 'AUD-07' })
    await newIncident('evid', { subject: ids.orderA })
    await newIncident('race', { subject: ids.orderA })
    await newIncident('csrf', { subject: ids.orderA })
    await newIncident('old', { subject: ids.orderOld })
    await newIncident('voucher', { subject: ids.docLoose, kind: 'document', type: 'AUD-03', cause: '' })
    await newIncident('foreign', { account: w.accForeign, actor: w.foreign.id, subject: ids.orderForeign })
    const foreignEvidence = await w.admin.rpc('add_logistics_incident_evidence', {
      p_account: w.accForeign, p_actor: w.foreign.id, p_request_key: randomUUID(), p_incident: ids.foreign, p_evidence: [{ kind: 'note', note: 'ajena' }],
    })
    if (foreignEvidence.error) throw new Error('foreign evidence')
    // one high-priority incident that already has a responsible, so the filters cannot pass on empty lists
    await newIncident('high', { subject: ids.orderA, type: 'AUD-08' })
    const taken = await w.admin.rpc('assign_logistics_incident', {
      p_account: w.acc, p_actor: w.sup.id, p_request_key: randomUUID(), p_incident: ids.high, p_expected_version: 1, p_assignee: w.sup.id,
    })
    if (taken.error) throw new Error('assign high')
    for (const actor of [w.logi, w.logi2, w.sup, w.comm, w.viewer, w.foreign]) sessions.set(actor.id, await signIn(actor))
  }, 120_000)

  afterAll(async () => {
    await w?.dispose()
  }, 60_000)

  // ---------------------------------------------------------------- A. authentication and row-level security
  describe('A. sessions, roles and accounts', () => {
    const routes = () =>
      [
        ['GET', `${BASE}/access`], ['GET', BASE], ['GET', `${BASE}/assignees`], ['GET', `${BASE}/${ids.main}`], ['POST', `${BASE}/${ids.main}/actions`],
      ] as const

    it('no session and a forged session get 401 on every route', async () => {
      const name = sessions.get(w.sup.id)!.header.split('=')[0]
      for (const [method, path] of routes()) {
        const body = method === 'POST' ? { action: 'take', expected_version: 1, request_key: randomUUID() } : undefined
        expect((await api(null, method, path, body)).status, `none ${method} ${path}`).toBe(401)
        expect((await api(null, method, path, body, { cookie: `${name}=base64-bm90LWEtc2Vzc2lvbg` })).status, `forged ${method} ${path}`).toBe(401)
      }
    })

    it.each(['logi', 'sup'] as const)('%s is let in', async (who) => {
      expect((await api(w[who], 'GET', `${BASE}/access`)).body).toEqual({ inbox: true })
      expect((await list(w[who])).status).toBe(200)
    })

    it.each(['comm', 'viewer'] as const)('%s gets nothing: no entry, no read, no action, also not straight from PostgREST', async (who) => {
      const before = await row(ids.main)
      expect((await api(w[who], 'GET', `${BASE}/access`)).body).toEqual({ inbox: false })
      expect((await list(w[who])).status).toBe(403)
      expect((await detail(w[who], ids.main)).status).toBe(403)
      expect((await api(w[who], 'GET', `${BASE}/assignees`)).status).toBe(403)
      expect((await act(w[who], ids.main, { action: 'take', expected_version: before.row_version })).status).toBe(403)
      expect((await w[who].client.from('logistics_incidents').select('id')).data).toEqual([])
      expect(await row(ids.main)).toEqual(before)
    })

    it('another account sees only its own, and cannot reach this one by id, search or action', async () => {
      const mine = (await list(w.foreign, '?limit=50')).body.incidents as unknown as Array<{ id: string }>
      expect(mine.map((i) => i.id)).toEqual([ids.foreign])
      expect((await detail(w.foreign, ids.main)).status).toBe(404)
      expect((await list(w.foreign, `?q=${ids.orderA.slice(0, 8)}`)).body.incidents).toEqual([])
      expect((await act(w.foreign, ids.main, { action: 'take', expected_version: 1 })).status).toBe(404)
      const people = (await api(w.foreign, 'GET', `${BASE}/assignees`)).body.assignees as unknown as Array<{ user_id: string }>
      expect(people.map((p) => p.user_id)).toEqual([w.foreign.id])
      expect((await detail(w.sup, ids.foreign)).status).toBe(404)
      for (const table of ['logistics_incidents', 'logistics_incident_events', 'logistics_incident_evidence']) {
        const direct = await w.foreign.client.from(table).select('account_id')
        expect(new Set((direct.data ?? []).map((r) => (r as { account_id: string }).account_id)), table).toEqual(new Set([w.accForeign]))
      }
    })

    it('a signed-in user cannot call the privileged functions or write the tables directly', async () => {
      const rpc = await w.sup.client.rpc('assign_logistics_incident', {
        p_account: w.acc, p_actor: w.sup.id, p_request_key: randomUUID(), p_incident: ids.main, p_expected_version: 1, p_assignee: w.sup.id,
      })
      expect(rpc.error?.code).toBe('42501')
      expect((await w.sup.client.from('logistics_incidents').update({ priority: 'low' }).eq('id', ids.main)).error?.code).toBe('42501')
      expect((await w.sup.client.from('logistics_incident_events').delete().eq('incident_id', ids.main)).error?.code).toBe('42501')
    })
  })

  // ---------------------------------------------------------------- B. actions
  describe('B. actions through the API', () => {
    it('take uses the SESSION actor and account, whatever the request claims', async () => {
      const forged = { account_id: w.accForeign, actor_id: w.foreign.id, p_account: w.accForeign, p_actor: w.foreign.id, assignee_user_id: w.foreign.id }
      const res = await api(w.logi, 'POST', `${BASE}/${ids.main}/actions?account_id=${w.accForeign}&actor_id=${w.foreign.id}`, {
        action: 'take', expected_version: 1, request_key: randomUUID(), ...forged,
      }, { 'x-account-id': w.accForeign, 'x-user-id': w.foreign.id })
      expect(res.status).toBe(200)
      expect(await row(ids.main)).toMatchObject({ account_id: w.acc, status: 'in_progress', assignee_user_id: w.logi.id, row_version: 2 })
      expect((await history(ids.main)).at(-1)).toMatchObject({ event_type: 'assigned', actor_user_id: w.logi.id, account_id: w.acc })
    })

    it('Logística cannot assign others nor resolve what is not theirs', async () => {
      expect((await act(w.logi, ids.main, { action: 'assign', expected_version: 2, assignee_user_id: w.logi2.id })).body.error).toBe('supervisor_required')
      expect((await act(w.logi2, ids.main, { action: 'resolve', expected_version: 2, resolution: 'no es mío' })).body.error).toBe('supervisor_required')
      expect(await row(ids.main)).toMatchObject({ assignee_user_id: w.logi.id, row_version: 2 })
    })

    it('Supervisor assigns within the account only, to Logística or Supervisor', async () => {
      for (const target of [w.comm.id, w.viewer.id, w.foreign.id]) {
        expect((await act(w.sup, ids.main, { action: 'assign', expected_version: 2, assignee_user_id: target })).body.error).toBe('invalid_assignee')
      }
      expect((await act(w.sup, ids.main, { action: 'assign', expected_version: 2, assignee_user_id: w.logi2.id })).status).toBe(200)
      expect(await row(ids.main)).toMatchObject({ assignee_user_id: w.logi2.id, row_version: 3 })
    })

    it('resolve, reopen with evidence, and the history says who did what', async () => {
      expect((await act(w.logi2, ids.main, { action: 'resolve', expected_version: 3, resolution: 'Revisado', evidence: [{ kind: 'note', note: 'confirmado' }] })).status).toBe(200)
      expect((await act(w.logi, ids.main, { action: 'reopen', expected_version: 4, reason: 'volvió' })).body.error).toBe('evidence_required')
      expect((await act(w.logi, ids.main, { action: 'reopen', expected_version: 4, reason: 'volvió', evidence: [{ kind: 'note', note: 'cliente avisó' }] })).status).toBe(200)
      expect(await row(ids.main)).toMatchObject({ status: 'detected', assignee_user_id: null, reopen_count: 1, row_version: 5 })
      const body = (await detail(w.sup, ids.main)).body as unknown as { events: Array<{ event_type: string; previous_resolution: string | null }>; evidence: unknown[] }
      expect(body.events.map((e) => e.event_type)).toEqual(['created', 'assigned', 'reassigned', 'resolved', 'reopened'])
      expect(body.events.at(-1)!.previous_resolution).toBe('Revisado')
      expect(body.evidence).toHaveLength(2)
      expect((await history(ids.main)).map((e) => e.actor_user_id)).toEqual([w.sup.id, w.logi.id, w.sup.id, w.logi2.id, w.logi.id])
    })
  })

  // ---------------------------------------------------------------- C. evidence
  describe('C. evidence must belong to the incident', () => {
    it('accepts the incident order’s own document and payment', async () => {
      const res = await act(w.logi, ids.evid, { action: 'evidence', evidence: [{ kind: 'order_document', ref_id: ids.docA }, { kind: 'payment', ref_id: ids.payA }] })
      expect(res.status).toBe(200)
      expect(await evidenceCount(ids.evid)).toBe(2)
    })

    it('rejects another order, another account, a missing id and a chat message, writing NOTHING', async () => {
      const before = { row: await row(ids.evid), events: (await history(ids.evid)).length, evidence: await evidenceCount(ids.evid) }
      const refused = [
        { kind: 'order_document', ref_id: ids.docB },
        { kind: 'payment', ref_id: ids.payB },
        { kind: 'order_document', ref_id: ids.docForeign },
        { kind: 'order_document', ref_id: randomUUID() },
        { kind: 'shipment_event', ref_id: randomUUID() },
        { kind: 'message', ref_id: randomUUID() },
      ]
      for (const item of refused) {
        const res = await act(w.sup, ids.evid, { action: 'evidence', evidence: [item] })
        expect([res.status, res.body.error], item.kind).toEqual([400, 'invalid_evidence'])
      }
      const mixed = await act(w.sup, ids.evid, { action: 'evidence', evidence: [{ kind: 'note', note: 'válida' }, { kind: 'order_document', ref_id: ids.docForeign }] })
      expect(mixed.status).toBe(400)
      expect({ row: await row(ids.evid), events: (await history(ids.evid)).length, evidence: await evidenceCount(ids.evid) }).toEqual(before)
    })

    it('KNOWN: the database function itself only checks the account (the order rule lives in the application)', async () => {
      const { data, error } = await w.admin.rpc('add_logistics_incident_evidence', {
        p_account: w.acc, p_actor: w.sup.id, p_request_key: randomUUID(), p_incident: ids.race, p_evidence: [{ kind: 'order_document', ref_id: ids.docB }],
      })
      expect(error).toBeNull()
      expect((data as { ok: boolean }).ok).toBe(true)
    })
  })

  // ---------------------------------------------------------------- D. integrity
  describe('D. integrity', () => {
    it('two takes of the same version: exactly one wins', async () => {
      const version = (await row(ids.race)).row_version
      const results = await Promise.all([w.logi, w.logi2].map((u) => act(u, ids.race, { action: 'take', expected_version: version })))
      expect(results.map((r) => r.status).sort()).toEqual([200, 409])
      expect(['stale_version', 'supervisor_required']).toContain(results.find((r) => r.status === 409)!.body.error)
      expect((await row(ids.race)).row_version).toBe(version + 1)
    })

    it('a stale version changes nothing and says the current one', async () => {
      const before = await row(ids.race)
      const res = await act(w.sup, ids.race, { action: 'assign', expected_version: before.row_version - 1, assignee_user_id: w.sup.id })
      expect([res.status, res.body.error, res.body.row_version]).toEqual([409, 'stale_version', before.row_version])
      expect(await row(ids.race)).toEqual(before)
    })

    it('the same request twice, also at once, applies once; the same key with another payload is refused', async () => {
      const request_key = randomUUID()
      const send = (note: string) => act(w.sup, ids.race, { action: 'evidence', request_key, evidence: [{ kind: 'note', note }] })
      const events = (await history(ids.race)).length
      const [a, b] = await Promise.all([send('una'), send('una')])
      expect([a.status, b.status]).toEqual([200, 200])
      expect([a.body.changed, b.body.changed].sort()).toEqual([false, true])
      expect((await send('una')).body.changed).toBe(false)
      expect((await send('otra')).body.error).toBe('request_key_conflict')
      expect((await history(ids.race)).length).toBe(events + 1)
    })

    it('switched off: no entry, no read, no write, nothing visible through PostgREST either; the data stays', async () => {
      const before = await row(ids.race)
      await w.admin.from('logistics_incident_settings').update({ enabled: false }).eq('account_id', w.acc)
      try {
        expect((await api(w.sup, 'GET', `${BASE}/access`)).body).toEqual({ inbox: false })
        expect((await list(w.sup)).body.error).toBe('feature_disabled')
        expect((await detail(w.sup, ids.race)).status).toBe(403)
        expect((await act(w.sup, ids.race, { action: 'take', expected_version: before.row_version })).status).toBe(403)
        expect((await w.sup.client.from('logistics_incidents').select('id')).data).toEqual([])
        expect(await row(ids.race)).toEqual(before)
      } finally {
        await w.admin.from('logistics_incident_settings').update({ enabled: true }).eq('account_id', w.acc)
      }
    })

    it('no action touches orders, documents, payments, shipments, logistics or notifications', async () => {
      const before = await business()
      await newIncident('immut', { subject: ids.orderB })
      expect((await act(w.sup, ids.immut, { action: 'take', expected_version: 1 })).status).toBe(200)
      expect((await act(w.sup, ids.immut, { action: 'evidence', evidence: [{ kind: 'order_document', ref_id: ids.docB }] })).status).toBe(200)
      expect((await act(w.sup, ids.immut, { action: 'resolve', expected_version: 3, resolution: 'ok' })).status).toBe(200)
      expect((await act(w.sup, ids.immut, { action: 'reopen', expected_version: 4, reason: 'otra vez', evidence: [{ kind: 'payment', ref_id: ids.payB }] })).status).toBe(200)
      expect(await business()).toBe(before)
    })
  })

  // ---------------------------------------------------------------- E. list
  describe('E. list, search, paging and limits', () => {
    type Item = { id: string; status: string; type_code: string; priority: string; assignee_user_id: string | null; customer_name: string | null }
    const items = async (actor: QaActor, query: string) => {
      const res = await list(actor, query)
      expect(res.status, query).toBe(200)
      return res.body.incidents as unknown as Item[]
    }

    it('filters run on the server', async () => {
      expect((await items(w.sup, '?type=AUD-07&limit=50')).map((i) => i.id)).toEqual([ids.main])
      const detected = await items(w.sup, '?status=detected&limit=50')
      expect(detected.length).toBeGreaterThan(0)
      expect(detected.every((i) => i.status === 'detected')).toBe(true)
      expect((await items(w.sup, '?priority=high&limit=50')).map((i) => i.id)).toEqual([ids.high])
      const unassigned = await items(w.sup, '?assignee=none&limit=50')
      expect(unassigned.length).toBeGreaterThan(0)
      expect(unassigned.every((i) => i.assignee_user_id === null)).toBe(true)
      const mine = await items(w.sup, '?assignee=me&limit=50')
      expect(mine.map((i) => i.id)).toContain(ids.high)
      expect(mine.every((i) => i.assignee_user_id === w.sup.id)).toBe(true)
      expect((await items(w.logi, `?assignee=${w.sup.id}&limit=50`)).map((i) => i.id)).toEqual(mine.map((i) => i.id))
    })

    it('searches by order and by voucher reference; anything else is refused', async () => {
      expect(new Set((await items(w.sup, `?q=${ids.orderB.slice(0, 8)}`)).map((i) => i.id))).toEqual(new Set([ids.immut]))
      expect((await items(w.sup, `?q=${ids.docLoose}`)).map((i) => i.id)).toEqual([ids.voucher])
      expect((await list(w.sup, '?q=Cliente%20Alfa')).body.error).toBe('invalid_search')
      expect((await list(w.sup, '?limit=51')).body.error).toBe('invalid_limit')
    })

    it('pages in (detected_at, id) order without repeating or skipping', async () => {
      const expected = ((await w.admin.from('logistics_incidents').select('id').eq('account_id', w.acc).order('detected_at', { ascending: false }).order('id', { ascending: false })).data ?? []).map(
        (r) => (r as { id: string }).id,
      )
      const seen: string[] = []
      let cursor = ''
      for (let page = 0; page < 20; page++) {
        const res = await list(w.sup, `?limit=2${cursor ? `&cursor=${cursor}` : ''}`)
        expect(res.status).toBe(200)
        seen.push(...(res.body.incidents as unknown as Item[]).map((i) => i.id))
        if (!res.body.next_cursor) break
        cursor = res.body.next_cursor as unknown as string
      }
      expect(seen).toEqual(expected)
    })

    it('an order confirmed before any later visibility cut is shown here with its customer; DNI and phone never leave', async () => {
      const res = await detail(w.sup, ids.old)
      expect((res.body as unknown as { order: { customer_name: string } }).order.customer_name).toBe('Cliente Antiguo')
      const everything = JSON.stringify([res.body, (await list(w.sup, '?limit=50')).body])
      expect(everything).not.toContain('51900000001')
      expect(everything).not.toMatch(/"dni"|"phone"/)
    })

    it('the history of the detail is bounded to the newest 200, oldest first', async () => {
      await newIncident('long', { subject: ids.orderA })
      for (let i = 0; i < 205; i++) {
        const { error } = await w.admin.rpc('add_logistics_incident_evidence', {
          p_account: w.acc, p_actor: w.sup.id, p_request_key: `long-${i}-${w.tag}`, p_incident: ids.long, p_evidence: [{ kind: 'note', note: `n${i}` }],
        })
        if (error) throw new Error(`history seed ${error.code}`)
      }
      const body = (await detail(w.sup, ids.long)).body as unknown as { events: Array<{ version: number }>; evidence: unknown[] }
      expect(body.events).toHaveLength(200)
      expect([body.events[0].version, body.events.at(-1)!.version]).toEqual([7, 206])
      expect(body.evidence).toHaveLength(200)
    })
  })

  // ---------------------------------------------------------------- F. web security: EFFECTIVE behaviour
  describe('F. cookies, cross-origin requests and headers', () => {
    const evil = { origin: 'https://attacker.example', 'sec-fetch-site': 'cross-site' }
    const raw = (id: string, headers: Record<string, string>, who: QaActor | null = w.sup) =>
      fetch(`${APP}${BASE}/${id}/actions`, {
        method: 'POST',
        headers: { ...(who ? { cookie: sessions.get(who.id)!.header } : {}), ...headers },
        body: JSON.stringify({ action: 'evidence', request_key: randomUUID(), evidence: [{ kind: 'note', note: 'cross-origin probe' }] }),
      })

    it('the session cookie is SameSite=Lax, readable by scripts and without an explicit Secure flag (library defaults)', () => {
      for (const options of sessions.get(w.sup.id)!.options) {
        expect(options.sameSite).toBe('lax')
        expect(options.httpOnly).toBe(false)
        expect(options.secure).toBeUndefined()
      }
    })

    // CURRENT BEHAVIOUR, finding CSRF-1 (docs/operations/LOGISTICS-INBOX-F3-01C1-QA.md): the server checks neither Origin nor Content-Type.
    // Only the browser's SameSite rule stands in the way, and that cannot be exercised from here. When it is fixed, turn this into a 403.
    it('CSRF-1: a cross-origin text/plain POST that carries the cookie IS accepted by the server', async () => {
      const before = await evidenceCount(ids.csrf)
      const res = await raw(ids.csrf, { ...evil, 'content-type': 'text/plain' })
      expect(res.status).toBe(200)
      expect(await evidenceCount(ids.csrf)).toBe((before ?? 0) + 1)
    })

    it('without the cookie it is refused, and no response opens CORS to another origin', async () => {
      expect((await raw(ids.csrf, { ...evil, 'content-type': 'text/plain' }, null)).status).toBe(401)
      const preflight = await api(null, 'OPTIONS', `${BASE}/${ids.csrf}/actions`, undefined, { ...evil, 'access-control-request-method': 'POST' })
      expect(preflight.headers.get('access-control-allow-origin')).toBeNull()
      const read = await api(w.sup, 'GET', BASE, undefined, evil)
      expect(read.headers.get('access-control-allow-origin')).toBeNull()
      expect(read.headers.get('access-control-allow-credentials')).toBeNull()
    })

    it('the screen cannot be framed', async () => {
      const page = await api(w.sup, 'GET', '/logistics-audit')
      expect(page.headers.get('x-frame-options')).toBe('DENY')
    })
  })
})
