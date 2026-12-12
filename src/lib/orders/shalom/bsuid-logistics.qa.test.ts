// @vitest-environment node
/**
 * SHALOM-P05: the Shalom arrival notice sent to a contact known ONLY by a WhatsApp user id (BSUID), against the REAL local stack (disposable PostgreSQL with every
 * migration, PostgREST, Auth) and a SIMULATED Meta: only `sendTemplateMessage` is replaced, the real resolver, send core, ledger, claim/lease and database
 * authorization (bsuid_logistics_send_check) all run. Nothing here can reach WhatsApp. Skipped unless LOCAL_URL is set. LOCAL ONLY.
 *
 *   eval "$(npx supabase status -o env | sed 's/^/export /')"; LOCAL_URL=$API_URL LOCAL_ANON=$ANON_KEY LOCAL_SERVICE=$SERVICE_ROLE_KEY npx vitest run src/lib/orders/shalom/bsuid-logistics.qa.test.ts
 */
import { randomBytes } from 'node:crypto'

import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest'

const meta = vi.hoisted(() => ({ impl: null as null | (() => Promise<{ messageId: string }>), calls: [] as Array<Record<string, unknown>> }))
vi.mock('@/lib/whatsapp/meta-api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/lib/whatsapp/meta-api')>()
  return {
    ...actual,
    sendTemplateMessage: async (args: Record<string, unknown>) => {
      meta.calls.push(args)
      if (!meta.impl) throw new Error('Meta mock not configured')
      return meta.impl()
    },
  }
})

import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { readShalomConfig } from '@/lib/orders/shalom/config'
import { processCustomerMessages } from '@/lib/orders/shalom/customer-message'
import { acquireQaLock, releaseQaLock } from '@/lib/orders/shalom/test-support/qa-lock'
import { clearCredentialsBreaker, mkReadyOrder, setShipmentFlag } from '@/lib/orders/shalom/test-support/ready-order'
import { at, shalomOps } from '@/lib/orders/shalom/test-support/shalom-ops'
import { resetBsuidScopeCache } from '@/lib/whatsapp/bsuid-flow-auth'
import { encrypt } from '@/lib/whatsapp/encryption'

type Row = Record<string, any> // eslint-disable-line @typescript-eslint/no-explicit-any

let w: QaWorld
let o: ReturnType<typeof shalomOps>
const TEMPLATE = 'qa_pedido_llegada_destino'
const TEMPLATE_BALANCE = 'qa_pedido_llegada_destino_saldo'
const KIND = 'destination_arrival_customer'
const PHONE_ID = '100000000000779'
const WABA_ID = '200000000000779'
const ORDER_PHONE = '51900000001' // the phone written on every QA order: it must NEVER be used as a stand-in for the BSUID
const ARRIVED_AT = '2026-12-01T14:00:00Z'
const CFG = readShalomConfig({ SHALOM_CONFIG_JSON: JSON.stringify({ messageMaxAttempts: 2, messageBackoffMinutes: [5, 15], batchSize: 50 }) })

let clockMs = Date.parse(at(0))
const advanceMin = (m: number) => { clockMs += m * 60_000 }
const nowIso = () => new Date(clockMs).toISOString()
const tick = (admin: unknown = w.admin) => processCustomerMessages(admin as never, { cfg: CFG, now: () => new Date(clockMs) })

const ledger = async (order: string): Promise<Row> => ((await w.admin.from('order_shipment_messages').select('*').eq('order_id', order).eq('kind', KIND).single()).data ?? {}) as Row
const authRows = async (msg: string): Promise<Row[]> => ((await w.admin.from('bsuid_logistics_authorizations').select('*').eq('message_id', msg).order('created_at')).data ?? []) as Row[]
const chatOf = async (conv: string): Promise<Row[]> => ((await w.admin.from('messages').select('*').eq('conversation_id', conv)).data ?? []) as Row[]
const auditOf = async (contact: string, event: string): Promise<Row[]> => ((await w.admin.from('contact_identity_audit').select('*').eq('contact_id', contact).eq('event', event)).data ?? []) as Row[]
const setSwitch = async (patch: Record<string, unknown>) => { const r = await w.admin.from('bsuid_logistics_settings').upsert({ account_id: w.acc, ...patch }); if (r.error) throw r.error }
const metaOk = () => { meta.impl = async () => ({ messageId: `wamid.${randomBytes(6).toString('hex')}` }) }

interface Case { order: string; contactId: string; conv: string; bsuid: string; msg: string }
let seq = 0

/** A BSUID-only customer (no phone on the contact) whose order reaches En destino: one pending arrival notice in the order's own conversation. */
async function bsuidArrive(label: string): Promise<Case & { c: Awaited<ReturnType<typeof o.claim>>[number] }> {
  const bsuid = `PE.QA${randomBytes(8).toString('hex').toUpperCase()}`
  const r = await w.admin.rpc('resolve_bsuid_contact', { p_account_id: w.acc, p_owner_user_id: w.owner.id, p_bsuid: bsuid, p_parent_bsuid: null, p_username: null, p_name: `QA ${label}` })
  if (r.error) throw r.error
  const contactId = (r.data as Array<{ contact_id: string }>)[0].contact_id
  const conv = await w.admin.from('conversations').insert({ user_id: w.owner.id, account_id: w.acc, contact_id: contactId }).select('id').single()
  if (conv.error) throw conv.error
  const convId = (conv.data as { id: string }).id
  const order = await mkReadyOrder(w, w.acc, `bs-${label}-${(seq += 1)}`, { conversation_id: convId })
  const reg = await o.register(order)
  if ((reg.data as { ok?: boolean })?.ok !== true) throw new Error(`register failed: ${JSON.stringify(reg)}`)
  const [c] = await o.claim(at(1), order)
  const done = await o.apply(c, { p_normalized: 'at_destination', p_destination_at: ARRIVED_AT, p_started_at: at(1), p_finished_at: at(2), p_raw_hash: 'h-at-destination' })
  if ((done.data as { applied?: boolean })?.applied !== true) throw new Error(`apply failed: ${JSON.stringify(done)}`)
  const row = await ledger(order)
  return { order, contactId, conv: convId, bsuid, msg: row.id as string, c }
}

const authorize = async (msg: string, over: Record<string, unknown> = {}) => {
  const r = await w.admin.rpc('bsuid_logistics_authorize', { p_account_id: w.acc, p_message_id: msg, p_created_by: 'qa', p_ttl_minutes: 30, p_free_text_reviewed: true, p_note: 'qa', ...over })
  if (r.error) throw r.error
  return r.data as { ok: boolean; reason?: string; authorization_id?: string }
}

/** Puts the ledger row in `sending` with a live lease, exactly like the sender does just before it calls the send core (claim + mark). */
async function sending(c: Case): Promise<{ token: string }> {
  const claim = await w.admin.rpc('claim_shipment_messages', { p_limit: 20, p_lease_seconds: 600, p_max_attempts: 3, p_order: c.order, p_now: nowIso() })
  if (claim.error) throw claim.error
  const [m] = claim.data as Array<{ id: string; claim_token: string }>
  const mk = await w.admin.rpc('mark_shipment_message_sending', { p_account: w.acc, p_message: m.id, p_token: m.claim_token, p_lease_seconds: 600, p_now: nowIso() })
  if (mk.error || (mk.data as { ok?: boolean })?.ok !== true) throw new Error(`mark sending failed: ${JSON.stringify(mk)}`)
  return { token: m.claim_token }
}

const check = async (c: Case, token: string, over: Record<string, unknown> = {}) => {
  const r = await w.admin.rpc('bsuid_logistics_send_check', {
    p_account_id: w.acc, p_contact_id: c.contactId, p_message_id: c.msg, p_conversation_id: c.conv, p_template_name: TEMPLATE, p_template_language: 'es',
    p_claim_token: token, p_bsuid: c.bsuid, p_now: nowIso(), ...over,
  })
  if (r.error) throw r.error
  return r.data as string
}

vi.setConfig({ testTimeout: 60_000, hookTimeout: 570_000 })

describe.skipIf(!QA_ENABLED)('BSUID logistics notice (real stack, simulated Meta)', () => {
  beforeAll(async () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = process.env.LOCAL_URL
    process.env.SUPABASE_SERVICE_ROLE_KEY = process.env.LOCAL_SERVICE
    delete process.env.WHATSAPP_BSUID_PILOT
    await acquireQaLock()
    w = await createWorld()
    o = shalomOps(w)
    await setShipmentFlag(w, w.acc, true)
    const s = await w.admin.from('order_shipment_settings').update({
      destination_customer_message_enabled: true, arrival_message_template_name: TEMPLATE, arrival_message_template_language: 'es', arrival_message_template_params: ['customer_name', 'product', 'destination'],
    }).eq('account_id', w.acc)
    if (s.error) throw s.error
    const cfg = await w.admin.from('whatsapp_config').insert({ user_id: w.owner.id, account_id: w.acc, phone_number_id: PHONE_ID, waba_id: WABA_ID, access_token: encrypt('qa-token-not-real'), status: 'connected' })
    if (cfg.error) throw cfg.error
    const tpl = await w.admin.from('message_templates').insert([
      { user_id: w.owner.id, account_id: w.acc, name: TEMPLATE, category: 'Utility', language: 'es', body_text: 'Hola {{1}}, tu pedido de {{2}} ya llegó a destino ({{3}}). Puedes acercarte a la agencia a recogerlo con tu DNI.', status: 'APPROVED' },
    ])
    if (tpl.error) throw tpl.error
    const scope = await w.admin.from('bsuid_pilot_scopes').insert({ account_id: w.acc, phone_number_id: PHONE_ID, waba_id: WABA_ID, enabled: true, note: 'qa' })
    if (scope.error) throw scope.error
  }, 570_000)

  beforeEach(async () => {
    resetBsuidScopeCache()
    // park rows left by earlier tests so a tick only touches the notice under test
    await w.admin.from('order_shipment_messages').update({ next_attempt_at: '2999-01-01T00:00:00Z' }).eq('account_id', w.acc).in('status', ['pending', 'failed'])
    await setSwitch({ enabled: true, auto_authorize: false, allowed_templates: [TEMPLATE, TEMPLATE_BALANCE], max_per_hour: 10 })
    // the hourly cap is per account: age what earlier tests consumed so each test starts from an empty window
    await w.admin.from('bsuid_logistics_authorizations').update({ consumed_at: new Date(Date.now() - 2 * 3600_000).toISOString() }).eq('account_id', w.acc).not('consumed_at', 'is', null)
  })
  afterEach(async () => {
    meta.calls.length = 0
    meta.impl = null
    clockMs = Date.parse(at(0))
    await w.admin.rpc('bsuid_logistics_revoke_open', { p_account_id: w.acc })
  })
  afterAll(async () => {
    if (w) {
      await w.dispose()
      await clearCredentialsBreaker(w)
    }
    releaseQaLock()
  }, 90_000)

  // ------------------------------------------------------------------------------------------------------------ the success path
  it('an authorized notice is sent over the BSUID, persisted in the ORIGINAL conversation and reconciled in the ledger; the order phone is never used', async () => {
    const c = await bsuidArrive('ok')
    expect(await authorize(c.msg)).toMatchObject({ ok: true })
    metaOk()
    const convsBefore = (await w.admin.from('conversations').select('id', { count: 'exact', head: true }).eq('account_id', w.acc)).count
    expect(await tick()).toMatchObject({ claimed: 1, sent: 1, failed: 0, uncertain: 0 })
    expect(meta.calls).toHaveLength(1)
    const wire = JSON.stringify(meta.calls[0])
    expect(wire).toContain(c.bsuid)
    expect(wire).not.toContain(ORDER_PHONE)
    expect(meta.calls[0]).toMatchObject({ phoneNumberId: PHONE_ID, templateName: TEMPLATE })
    const chat = await chatOf(c.conv)
    expect(chat.filter((m) => m.template_name === TEMPLATE)).toHaveLength(1)
    expect((await w.admin.from('conversations').select('id', { count: 'exact', head: true }).eq('account_id', w.acc)).count).toBe(convsBefore)
    const row = await ledger(c.order)
    expect(row).toMatchObject({ status: 'sent', message_row_id: chat[0].id, wamid: chat[0].message_id })
    const [au] = await authRows(c.msg)
    expect(au.consumed_at).toBeTruthy()
    expect(au.consumed_claim_token).toBeTruthy()
    expect(await auditOf(c.contactId, 'logistics_notice_allowed')).toHaveLength(1)
    // no logistic or financial effect: the shipment is untouched
    expect(await o.shipment(c.order)).toMatchObject({ logistic_status: 'at_destination', tracking_state: 'active' })
    // a second tick finds nothing to send
    expect(await tick()).toMatchObject({ claimed: 0 })
    expect(meta.calls).toHaveLength(1)
  })

  // ------------------------------------------------------------------------------------------------------------ refusals: nothing reaches Meta
  describe('without a valid authorization nothing is sent, nothing automatic retries it, and the block is audited', () => {
    const expectBlocked = async (c: Case, templateMessagesBefore = 0) => {
      expect(await tick()).toMatchObject({ claimed: 1, sent: 0, failed: 1 })
      expect(meta.calls).toHaveLength(0)
      expect(await ledger(c.order)).toMatchObject({ status: 'failed', error_code: 'bsuid_send_blocked', next_attempt_at: null })
      expect((await chatOf(c.conv)).filter((m) => m.template_name === TEMPLATE)).toHaveLength(templateMessagesBefore)
      expect((await auditOf(c.contactId, 'send_blocked')).some((a) => a.origin === 'logistics_notice')).toBe(true)
      advanceMin(120)
      expect(await tick()).toMatchObject({ claimed: 0 })
      expect(meta.calls).toHaveLength(0)
    }

    it('no authorization at all', async () => { metaOk(); await expectBlocked(await bsuidArrive('noauth')) })

    it('the switch is OFF (authorization present)', async () => {
      const c = await bsuidArrive('switch')
      expect(await authorize(c.msg)).toMatchObject({ ok: true })
      await setSwitch({ enabled: false })
      metaOk()
      await expectBlocked(c)
      expect((await authRows(c.msg))[0].consumed_at).toBeNull()
    })

    it('an expired authorization', async () => {
      const c = await bsuidArrive('expired')
      await authorize(c.msg)
      const [au] = await authRows(c.msg)
      await w.admin.from('bsuid_logistics_authorizations').update({ expires_at: new Date(Date.parse(au.created_at) + 1).toISOString() }).eq('id', au.id)
      metaOk()
      await expectBlocked(c)
    })

    it('a revoked authorization', async () => {
      const c = await bsuidArrive('revoked')
      await authorize(c.msg)
      const n = await w.admin.rpc('bsuid_logistics_revoke_open', { p_account_id: w.acc })
      expect(n.data).toBeGreaterThanOrEqual(1)
      metaOk()
      await expectBlocked(c)
    })

    it('a consumed authorization is not reusable', async () => {
      const c = await bsuidArrive('consumed')
      await authorize(c.msg)
      const [au] = await authRows(c.msg)
      await w.admin.from('bsuid_logistics_authorizations').update({ consumed_at: new Date().toISOString() }).eq('id', au.id)
      metaOk()
      await expectBlocked(c)
    })

    it('an authorization created without the review confirmation does not exist', async () => {
      const c = await bsuidArrive('noreview')
      expect(await authorize(c.msg, { p_free_text_reviewed: false })).toMatchObject({ ok: false, reason: 'review_required' })
      expect(await authRows(c.msg)).toHaveLength(0)
    })

    it('an agent already notified the customer with the template (equivalent notice)', async () => {
      const c = await bsuidArrive('equiv')
      await w.admin.from('messages').insert({ conversation_id: c.conv, sender_type: 'agent', content_type: 'template', content_text: 'aviso', template_name: TEMPLATE })
      await authorize(c.msg)
      metaOk()
      await expectBlocked(c, 1) // the agent's own notice is the only one in the chat
    })

    it('an agent wrote free text AFTER the authorization (the person must look again)', async () => {
      const c = await bsuidArrive('freetext')
      await authorize(c.msg)
      await new Promise((r) => setTimeout(r, 25))
      await w.admin.from('messages').insert({ conversation_id: c.conv, sender_type: 'agent', content_type: 'text', content_text: 'ya te avisé que llegó' })
      metaOk()
      await expectBlocked(c)
    })

    it('the BSUID was replaced after the authorization: the new identity does not inherit it', async () => {
      const c = await bsuidArrive('swap')
      await authorize(c.msg)
      await w.admin.from('contact_identities').update({ superseded_at: new Date().toISOString() }).eq('contact_id', c.contactId).eq('kind', 'bsuid')
      const ins = await w.admin.from('contact_identities').insert({ account_id: w.acc, contact_id: c.contactId, kind: 'bsuid', value: `PE.QA${randomBytes(8).toString('hex').toUpperCase()}` })
      expect(ins.error).toBeNull()
      metaOk()
      await expectBlocked(c)
    })

    it('the contact is blocked', async () => {
      const c = await bsuidArrive('blocked')
      await authorize(c.msg)
      await w.admin.from('contacts').update({ blocked: true }).eq('id', c.contactId)
      metaOk()
      // the existing contact-blocking rule (or the check, whichever comes first) stops it: nothing reaches Meta or the chat, and it is never marked sent
      expect(await tick()).toMatchObject({ claimed: 1, sent: 0 })
      expect(meta.calls).toHaveLength(0)
      expect((await ledger(c.order)).status).not.toBe('sent')
      expect((await chatOf(c.conv)).filter((m) => m.template_name === TEMPLATE)).toHaveLength(0)
    })

    it('the order was delivered after the authorization: the existing policy skips it and nothing is sent', async () => {
      const c = await bsuidArrive('delivered')
      await authorize(c.msg)
      const [c2] = await o.claim(at(300), c.order)
      await o.apply(c2, { p_normalized: 'delivered', p_started_at: at(300), p_finished_at: at(301), p_raw_hash: 'h-delivered', p_now: at(301) })
      metaOk()
      expect(await tick()).toMatchObject({ claimed: 1, skipped: 1, sent: 0 })
      expect(meta.calls).toHaveLength(0)
      expect((await authRows(c.msg))[0].consumed_at).toBeNull()
    })
  })

  // ------------------------------------------------------------------------------------------------------------ the check itself, row by row
  it('every binding is re-verified at send time: claim, lease, template, language, BSUID; only the exact call is accepted, once', async () => {
    const c = await bsuidArrive('bind')
    await authorize(c.msg)
    const { token } = await sending(c)
    expect(await check(c, '00000000-0000-4000-8000-000000000000')).toBe('claim_mismatch')
    expect(await check(c, token, { p_now: new Date(clockMs + 11 * 60_000).toISOString() })).toBe('lease_expired')
    expect(await check(c, token, { p_template_name: TEMPLATE_BALANCE })).toBe('template_mismatch')
    expect(await check(c, token, { p_template_name: 'resumen_pedido_confirmado' })).toBe('template_not_allowed')
    expect(await check(c, token, { p_template_language: 'en' })).toBe('language_mismatch')
    expect(await check(c, token, { p_bsuid: 'PE.SUBSTITUTE0000' })).toBe('identity_mismatch')
    expect(await check(c, token, { p_conversation_id: '00000000-0000-4000-8000-000000000001' })).toBe('conversation_mismatch')
    expect((await authRows(c.msg))[0].consumed_at).toBeNull()
    expect(await check(c, token)).toBe('ok')
    expect(await check(c, token)).toBe('not_authorized')
  })

  it('another account cannot authorize or check our notice, and its switch does not open ours', async () => {
    const c = await bsuidArrive('iso')
    await authorize(c.msg)
    const f = await w.admin.from('bsuid_logistics_settings').upsert({ account_id: w.accForeign, enabled: true, allowed_templates: [TEMPLATE, TEMPLATE_BALANCE] })
    expect(f.error).toBeNull()
    const other = await w.admin.rpc('bsuid_logistics_authorize', { p_account_id: w.accForeign, p_message_id: c.msg, p_created_by: 'qa', p_ttl_minutes: 30, p_free_text_reviewed: true })
    expect(other.data).toMatchObject({ ok: false, reason: 'message_not_found' })
    const { token } = await sending(c)
    expect(await check(c, token, { p_account_id: w.accForeign })).toBe('message_not_found')
    await setSwitch({ enabled: false })
    expect(await check(c, token)).toBe('switch_off')
    expect((await authRows(c.msg))[0].consumed_at).toBeNull()
  })

  // ------------------------------------------------------------------------------------------------------------ concurrency
  it('two workers at the same moment on the same notice: ONE Meta call', async () => {
    const c = await bsuidArrive('twoworkers')
    await authorize(c.msg)
    meta.impl = async () => { await new Promise((r) => setTimeout(r, 150)); return { messageId: `wamid.${randomBytes(6).toString('hex')}` } }
    const [a, b] = await Promise.all([tick(), tick()])
    expect(a.sent + b.sent).toBe(1)
    expect(meta.calls).toHaveLength(1)
    expect((await chatOf(c.conv)).filter((m) => m.template_name === TEMPLATE)).toHaveLength(1)
  })

  it('two simultaneous checks of the same authorization: exactly one passes', async () => {
    const c = await bsuidArrive('twochecks')
    await authorize(c.msg)
    const { token } = await sending(c)
    const results = await Promise.all([check(c, token), check(c, token), check(c, token)])
    expect(results.filter((r) => r === 'ok')).toHaveLength(1)
    expect(results.filter((r) => r === 'not_authorized')).toHaveLength(2)
  })

  // ------------------------------------------------------------------------------------------------------------ automatic mode (20270127000000)
  describe('automatic mode: authorizes itself only when nobody but the customer wrote, every other control and the cap unchanged', () => {
    it('on: a notice with no authorization is sent once, persisted in the original conversation, marked automatic and audited', async () => {
      await setSwitch({ auto_authorize: true })
      const c = await bsuidArrive('auto-ok')
      metaOk()
      expect(await tick()).toMatchObject({ claimed: 1, sent: 1, failed: 0, uncertain: 0 })
      expect(meta.calls).toHaveLength(1)
      expect(JSON.stringify(meta.calls[0])).toContain(c.bsuid)
      expect((await chatOf(c.conv)).filter((m) => m.template_name === TEMPLATE)).toHaveLength(1)
      expect(await ledger(c.order)).toMatchObject({ status: 'sent' })
      const rows = await authRows(c.msg)
      expect(rows).toHaveLength(1)
      expect(rows[0]).toMatchObject({ created_by: 'auto', free_text_reviewed: false })
      expect(rows[0].consumed_at).toBeTruthy()
      expect((await auditOf(c.contactId, 'logistics_notice_allowed'))[0].detail).toMatchObject({ mode: 'auto' })
      expect(await tick()).toMatchObject({ claimed: 0 })
      expect(meta.calls).toHaveLength(1)
    })

    it('off (default): the same notice is refused, nothing is created', async () => {
      const c = await bsuidArrive('auto-off')
      metaOk()
      expect(await tick()).toMatchObject({ claimed: 1, sent: 0, failed: 1 })
      expect(meta.calls).toHaveLength(0)
      expect(await authRows(c.msg)).toHaveLength(0)
    })

    it('on, but an agent wrote free text since the arrival: refused, nothing created, nothing sent', async () => {
      await setSwitch({ auto_authorize: true })
      const c = await bsuidArrive('auto-agent')
      await w.admin.from('messages').insert({ conversation_id: c.conv, sender_type: 'agent', content_type: 'text', content_text: 'ya te avisé que llegó' })
      metaOk()
      expect(await tick()).toMatchObject({ claimed: 1, sent: 0, failed: 1 })
      expect(meta.calls).toHaveLength(0)
      expect(await authRows(c.msg)).toHaveLength(0)
      expect(await ledger(c.order)).toMatchObject({ status: 'failed', error_code: 'bsuid_send_blocked' })
    })

    it('on: two workers at the same moment on the same notice: ONE Meta call and one authorization', async () => {
      await setSwitch({ auto_authorize: true })
      const c = await bsuidArrive('auto-two')
      meta.impl = async () => { await new Promise((r) => setTimeout(r, 150)); return { messageId: `wamid.${randomBytes(6).toString('hex')}` } }
      const [a, b] = await Promise.all([tick(), tick()])
      expect(a.sent + b.sent).toBe(1)
      expect(meta.calls).toHaveLength(1)
      expect(await authRows(c.msg)).toHaveLength(1)
    })

    it('on: three simultaneous checks of one claim: exactly one passes, the others get nothing', async () => {
      await setSwitch({ auto_authorize: true })
      const c = await bsuidArrive('auto-three')
      const { token } = await sending(c)
      const results = await Promise.all([check(c, token), check(c, token), check(c, token)])
      expect(results.filter((r) => r === 'ok')).toHaveLength(1)
      expect(results.filter((r) => r === 'not_authorized')).toHaveLength(2)
      expect(await authRows(c.msg)).toHaveLength(1)
    })

    it('on: the hourly cap holds (cap 2, five notices checked at the same moment: 2 ok, 3 rate_limited)', async () => {
      await setSwitch({ auto_authorize: true, max_per_hour: 2 })
      const cases = await Promise.all([1, 2, 3, 4, 5].map((i) => bsuidArrive(`auto-cap-${i}`)))
      const tokens = await Promise.all(cases.map((c) => sending(c)))
      const results = await Promise.all(cases.map((c, i) => check(c, tokens[i].token)))
      expect(results.filter((r) => r === 'ok')).toHaveLength(2)
      expect(results.filter((r) => r === 'rate_limited')).toHaveLength(3)
    })
  })

  it('simultaneous checks of DIFFERENT notices never overshoot the hourly cap', async () => {
    await setSwitch({ max_per_hour: 2 })
    const cases: Case[] = []
    for (const i of [1, 2, 3, 4, 5]) cases.push(await bsuidArrive(`cap${i}`))
    const toks: string[] = []
    for (const c of cases) { await authorize(c.msg); toks.push((await sending(c)).token) }
    const results = await Promise.all(cases.map((c, i) => check(c, toks[i])))
    expect(results.filter((r) => r === 'ok')).toHaveLength(2)
    expect(results.filter((r) => r === 'rate_limited')).toHaveLength(3)
    const consumed = await w.admin.from('bsuid_logistics_authorizations').select('id', { count: 'exact', head: true }).eq('account_id', w.acc).not('consumed_at', 'is', null).gte('consumed_at', new Date(Date.now() - 3600_000).toISOString())
    expect(consumed.count).toBe(2)
  })

  // ------------------------------------------------------------------------------------------------------------ Meta outcomes
  it('Meta rejects before accepting: failed, the authorization stays spent, the automatic retry is refused (it needs a new authorization), no resend', async () => {
    const c = await bsuidArrive('rejected')
    await authorize(c.msg)
    meta.impl = async () => { throw new Error('Template rejected by Meta (132000)') }
    expect(await tick()).toMatchObject({ claimed: 1, failed: 1, sent: 0 })
    expect(meta.calls).toHaveLength(1)
    expect(await ledger(c.order)).toMatchObject({ status: 'failed', error_code: 'meta_rejected', wamid: null })
    expect((await chatOf(c.conv)).filter((m) => m.template_name === TEMPLATE)).toHaveLength(0)
    expect((await authRows(c.msg))[0].consumed_at).toBeTruthy()
    advanceMin(6)
    metaOk()
    expect(await tick()).toMatchObject({ failed: 1, sent: 0 })
    expect(meta.calls).toHaveLength(1)
    expect(await ledger(c.order)).toMatchObject({ status: 'failed', error_code: 'bsuid_send_blocked', next_attempt_at: null })
  })

  it('an uncertain result after sending: uncertain, never re-sent automatically', async () => {
    const c = await bsuidArrive('uncertain')
    await authorize(c.msg)
    meta.impl = async () => { throw new Error('socket hang up') }
    expect(await tick()).toMatchObject({ claimed: 1, uncertain: 1, sent: 0 })
    expect(await ledger(c.order)).toMatchObject({ status: 'uncertain', error_code: 'meta_unreachable' })
    for (const minutes of [10, 60, 600]) {
      advanceMin(minutes)
      metaOk()
      expect(await tick()).toMatchObject({ claimed: 0 })
    }
    expect(meta.calls).toHaveLength(1)
  })

  it('persistence fails AFTER Meta accepted: uncertain (persist_failed), the authorization stays spent, never re-sent', async () => {
    const c = await bsuidArrive('persist')
    await authorize(c.msg)
    metaOk()
    const flaky = new Proxy(w.admin, {
      get(target, prop, receiver) {
        if (prop === 'from') {
          return (table: string) => table === 'messages'
            ? { select: (...a: unknown[]) => (target.from('messages') as any).select(...a), insert: () => ({ select: () => ({ single: async () => ({ data: null, error: { message: 'forced failure' } }) }) }) } // eslint-disable-line @typescript-eslint/no-explicit-any
            : target.from(table)
        }
        const v = Reflect.get(target, prop, receiver)
        return typeof v === 'function' ? v.bind(target) : v
      },
    })
    expect(await tick(flaky)).toMatchObject({ claimed: 1, uncertain: 1, sent: 0 })
    expect(meta.calls).toHaveLength(1)
    expect(await ledger(c.order)).toMatchObject({ status: 'uncertain', error_code: 'persist_failed' })
    expect((await authRows(c.msg))[0].consumed_at).toBeTruthy()
    advanceMin(600)
    expect(await tick()).toMatchObject({ claimed: 0 })
    expect(meta.calls).toHaveLength(1)
  })

  // ------------------------------------------------------------------------------------------------------------ traditional contacts
  it('a traditional contact with a valid phone is sent exactly as before, with the logistics switch ON or OFF and without any authorization', async () => {
    for (const enabled of [false, true]) {
      await setSwitch({ enabled })
      const { order } = await o.shipAt(`trad-${enabled}`, 'at_destination', { destinationAt: ARRIVED_AT })
      metaOk()
      meta.calls.length = 0
      expect(await tick()).toMatchObject({ claimed: 1, sent: 1, failed: 0 })
      expect(meta.calls).toHaveLength(1)
      expect(JSON.stringify(meta.calls[0])).toMatch(/5190\d{7}/)
      expect(await ledger(order)).toMatchObject({ status: 'sent' })
      const contact = (await w.admin.from('order_confirmations').select('conversation_id').eq('id', order).single()).data as { conversation_id: string }
      const conv = (await w.admin.from('conversations').select('contact_id').eq('id', contact.conversation_id).single()).data as { contact_id: string }
      expect(await auditOf(conv.contact_id, 'logistics_notice_allowed')).toHaveLength(0)
    }
  })
})
