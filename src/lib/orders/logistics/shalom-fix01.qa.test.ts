// @vitest-environment node
/**
 * SHALOM-FIX-01 · the 2026-12-06 regression (WhatsApp accepts the summary / voucher template, WACRM cannot record it), its repair and the recovery,
 * against the REAL local stack and the REAL send core. Only the HTTP call to Meta is replaced. Synthetic data only; skipped unless LOCAL_URL is set.
 *
 *   FIX01_PHASE=broken     database exactly as production (without 20261230*): reproduce, and leave the stuck rows behind (state in FIX01_STATE)
 *   FIX01_PHASE=recovered  after the repair: preview, reconcile, reconcile again
 *   (unset)                after the repair: the normal flow, from scratch
 */
import { randomBytes } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'

import { createClient, type SupabaseClient } from '@supabase/supabase-js'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

const meta = vi.hoisted(() => ({ impl: null as null | (() => Promise<{ messageId: string }>), calls: 0 }))
vi.mock('@/lib/whatsapp/meta-api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/lib/whatsapp/meta-api')>()
  return {
    ...actual,
    sendTemplateMessage: async () => {
      meta.calls += 1
      if (!meta.impl) throw new Error('Meta mock not configured')
      return meta.impl()
    },
  }
})

import { encrypt } from '@/lib/whatsapp/encryption'
import { uploadVoucher } from '@/lib/orders/logistics/documents'
import { resolveOrderCustomerTemplate, sendOrderCustomerTemplate } from '@/lib/orders/logistics/customer-templates'
import { startPackaging } from '@/lib/orders/logistics/packaging'
import { reviewDocument } from '@/lib/orders/logistics/review'
import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

const PHASE = process.env.FIX01_PHASE ?? 'fixed'
const STATE = process.env.FIX01_STATE ?? '/tmp/shalom-fix01-state.json'

type Kind = 'summary' | 'voucher'
interface State {
  acc: string
  accForeign: string
  logi: { id: string; email: string; password: string }
  orders: Record<'ok' | 'uncertain' | 'deliveryFailed' | 'noEvidence' | 'ambiguous' | 'summaryOnly' | 'replaced' | 'cancelled' | 'mismatch' | 'edited' | 'untouched' | 'olva', string>
}

let w: QaWorld
const okMeta = () => async () => ({ messageId: `wamid.${randomBytes(8).toString('hex')}` })
const jpeg = () => Uint8Array.from([0xff, 0xd8, 0xff, 0xe0, ...randomBytes(24), 0xff, 0xd9])
const digits = () => String(Math.floor(10_000_000 + Math.random() * 89_999_999))

async function setup() {
  process.env.NEXT_PUBLIC_SUPABASE_URL = process.env.LOCAL_URL
  process.env.SUPABASE_SERVICE_ROLE_KEY = process.env.LOCAL_SERVICE
  w = await createWorld()
  const summary = `${w.tag}_summary`
  const voucher = `${w.tag}_voucher`
  const must = <T extends { error: unknown }>(r: T) => {
    if (r.error) throw r.error
    return r
  }
  must(await w.admin.from('whatsapp_config').insert({ user_id: w.owner.id, account_id: w.acc, phone_number_id: `1${digits()}`, waba_id: `2${digits()}`, access_token: encrypt('qa-token-not-real'), status: 'connected' }))
  must(await w.admin.from('message_templates').insert([
    { user_id: w.owner.id, account_id: w.acc, name: summary, category: 'Utility', language: 'es', body_text: '{{1}} {{2}} {{3}} {{4}} {{5}} {{6}} {{7}} {{8}} {{9}} {{10}}', status: 'APPROVED' },
    { user_id: w.owner.id, account_id: w.acc, name: voucher, category: 'Utility', language: 'es', header_type: 'image', body_text: 'Hola {{1}}, {{2}}, destino {{3}}', status: 'APPROVED' },
  ]))
  must(await w.admin.from('order_payment_settings').upsert({ account_id: w.acc, order_payments_enabled: true, balance_trusted_since: '2000-01-01T00:00:00Z' }))
  must(await w.admin.from('order_logistics_settings').insert({ account_id: w.acc, summary_template_name: summary, summary_template_language: 'es', voucher_customer_template_name: voucher, voucher_customer_template_language: 'es' }))
  must(await w.admin.from('order_shipment_settings').upsert({ account_id: w.acc, shalom_tracking_enabled: true, shalom_auto_register_from_voucher: true }))
}

/** A confirmed order with its chat and a validated voucher, exactly the point where Logistics presses the two send buttons. */
async function mk(label: string, o: { manual?: boolean } = {}): Promise<string> {
  const contact = await w.admin.from('contacts').insert({ user_id: w.owner.id, account_id: w.acc, phone: `519${digits()}`, name: `QA ${label}` }).select('id').single()
  const conv = await w.admin.from('conversations').insert({ user_id: w.owner.id, account_id: w.acc, contact_id: contact.data!.id as string }).select('id').single()
  const convId = conv.data!.id as string
  await w.admin.from('conversation_routing').insert({ conversation_id: convId, account_id: w.acc, stage: 'logistics', version: 1 })
  const order = await w.mkOrder(w.acc, label, { conversation_id: convId, dni: null, price: 100 })
  await w.admin.from('order_financials').insert({ order_id: order, account_id: w.acc })
  if (o.manual) {
    const t = await w.admin.from('order_tracking_modes').insert({ account_id: w.acc, order_id: order, tracking_mode: 'manual', manual_agency_name: 'Olva Courier', configured_by: w.owner.id })
    if (t.error) throw t.error
  }
  await attachVoucher(order, label, o)
  return order
}

async function attachVoucher(order: string, label: string, o: { manual?: boolean } = {}) {
  const up = await uploadVoucher(w.ctxOf(w.logi, w.acc), w.admin, { fileName: `${label}.jpg`, bytes: jpeg(), orderId: order, batchId: null, requestKey: `${w.tag}-${label}-up`, allowDuplicate: false })
  if (!up.ok) throw new Error(`voucher upload failed: ${up.error}`)
  w.track(((await w.admin.from('order_documents').select('storage_path').eq('id', up.body.document.id).single()).data as { storage_path: string }).storage_path)
  const reviewedData = o.manual ? { dni: '12345678' } : { dni: '12345678', shalom_number: digits(), shalom_code: 'ABCD', destination: 'Lima' }
  const v = await reviewDocument(w.ctxOf(w.logi, w.acc), w.admin, up.body.document.id, { action: 'validate', reviewedData })
  if (!v.ok) throw new Error(`validate failed: ${v.error}`)
}

const send = (order: string, kind: Kind) => sendOrderCustomerTemplate(w.ctxOf(w.logi, w.acc), w.admin, order, kind)

const dispatches = async (admin: SupabaseClient, order: string) =>
  ((await admin.from('order_customer_template_dispatches').select('id, kind, status, attempt, message_row_id, wamid, resolution, conversation_id, template_name, sending_at').eq('order_id', order).order('kind')).data ?? []) as Array<{
    id: string; kind: Kind; status: string; attempt: number; message_row_id: string | null; wamid: string | null; resolution: string | null; conversation_id: string; template_name: string; sending_at: string
  }>

const messagesOf = async (admin: SupabaseClient, order: string) => {
  const conv = (await admin.from('order_confirmations').select('conversation_id').eq('id', order).single()).data!.conversation_id as string
  return ((await admin.from('messages').select('id, template_name, status, message_id, created_at').eq('conversation_id', conv).order('created_at')).data ?? []) as Array<{ id: string; template_name: string; status: string; message_id: string | null; created_at: string }>
}

const uiState = async (client: SupabaseClient, account: string, order: string) =>
  ((await client.rpc('order_ui_states', { p_account_id: account, p_order_ids: [order] })).data as Array<{ ui_status: string }>)[0]?.ui_status

/** Moves a send 11 minutes into the past (dispatch and message together), as every stuck row in production already is. */
async function age(order: string) {
  const back = (iso: string) => new Date(new Date(iso).getTime() - 11 * 60_000).toISOString()
  for (const d of await dispatches(w.admin, order)) {
    if (d.sending_at) await w.admin.from('order_customer_template_dispatches').update({ sending_at: back(d.sending_at) }).eq('id', d.id)
  }
  for (const m of await messagesOf(w.admin, order)) await w.admin.from('messages').update({ created_at: back(m.created_at) }).eq('id', m.id)
}

vi.setConfig({ testTimeout: 60_000, hookTimeout: 240_000 })

describe.skipIf(!QA_ENABLED || PHASE !== 'broken')('SHALOM-FIX-01 · reproduction on a production-equivalent database', () => {
  const orders = {} as State['orders']

  beforeAll(async () => {
    await setup()
    meta.impl = okMeta()
    for (const k of ['ok', 'uncertain', 'deliveryFailed', 'noEvidence', 'ambiguous', 'summaryOnly', 'replaced', 'cancelled', 'mismatch', 'edited', 'untouched'] as const) orders[k] = await mk(k)
    orders.olva = await mk('olva', { manual: true })
    await w.admin.from('order_customer_template_dispatches').select('id').limit(1)
  })

  it('EXACT FAILURE: Meta accepts, the message is saved, and recording it fails: the dispatch stays "sending"', async () => {
    await startPackaging(w.ctxOf(w.logi, w.acc), w.admin, orders.ok)
    for (const kind of ['summary', 'voucher'] as const) {
      meta.calls = 0
      expect(await send(orders.ok, kind)).toMatchObject({ ok: false, status: 500, error: 'dispatch_record_failed' })
      expect(meta.calls).toBe(1)
    }
    const d = await dispatches(w.admin, orders.ok)
    expect(d.map((x) => [x.kind, x.status, x.wamid])).toEqual([['summary', 'sending', null], ['voucher', 'sending', null]])
    expect((await messagesOf(w.admin, orders.ok)).filter((m) => m.message_id)).toHaveLength(2)
    const direct = await w.admin.rpc('finish_order_customer_template', { p_account: w.acc, p_actor: w.logi.id, p_dispatch: d[0].id, p_outcome: 'sent' })
    expect(direct.error?.code).toBe('42501')
    expect(direct.error?.message).toContain('order_logistics_lock')
    expect(await uiState(w.logi.client, w.acc, orders.ok)).toBe('confirmed')
    // a second click does not send again
    meta.calls = 0
    expect(await send(orders.ok, 'voucher')).toMatchObject({ ok: false, error: 'in_progress' })
    expect(meta.calls).toBe(0)
  })

  it('the manual way out is broken too: a stale row turns "uncertain" and cannot be resolved', async () => {
    await send(orders.uncertain, 'summary')
    await age(orders.uncertain)
    meta.calls = 0
    expect(await send(orders.uncertain, 'summary')).toMatchObject({ ok: false, error: 'uncertain' })
    expect(meta.calls).toBe(0)
    const d = (await dispatches(w.admin, orders.uncertain))[0]
    expect((await resolveOrderCustomerTemplate(w.ctxOf(w.logi, w.acc), w.admin, d.id, 'confirmed_sent')).ok).toBe(false)
    expect((await dispatches(w.admin, orders.uncertain))[0].status).toBe('uncertain')
  })

  it('leaves the cases that must NOT be recovered: delivery failed, rejected by Meta, ambiguous', async () => {
    await send(orders.deliveryFailed, 'voucher')
    await w.admin.from('messages').update({ status: 'failed' }).eq('id', (await messagesOf(w.admin, orders.deliveryFailed))[0].id)

    meta.impl = async () => {
      throw new Error('(#132000) rejected')
    }
    expect(await send(orders.noEvidence, 'voucher')).toMatchObject({ ok: false, error: 'send_failed' })
    expect((await dispatches(w.admin, orders.noEvidence))[0].status).toBe('sending') // even the failure could not be recorded
    meta.impl = okMeta()

    await send(orders.ambiguous, 'voucher')
    const { data: original } = await w.admin.from('messages').select('*').eq('id', (await messagesOf(w.admin, orders.ambiguous))[0].id).single()
    const copy = await w.admin.from('messages').insert({ ...(original as Record<string, unknown>), id: undefined, message_id: `wamid.copy${randomBytes(6).toString('hex')}` })
    expect(copy.error).toBeNull()

    await send(orders.summaryOnly, 'summary')

    // the voucher changes after the notice of the previous one went out
    await send(orders.replaced, 'voucher')
    await age(orders.replaced)
    await attachVoucher(orders.replaced, 'replaced-v2')

    await send(orders.cancelled, 'voucher')
    expect((await w.admin.from('order_cancellations').insert({ account_id: w.acc, order_id: orders.cancelled, reason: 'qa', actor_user_id: w.owner.id, actor_name: 'QA' })).error).toBeNull()

    // the only candidate message does not carry this order's guide
    await send(orders.mismatch, 'summary')
    expect((await w.admin.from('messages').update({ content_text: 'texto de otro pedido' }).eq('id', (await messagesOf(w.admin, orders.mismatch))[0].id)).error).toBeNull()

    for (const k of ['ok', 'deliveryFailed', 'noEvidence', 'ambiguous', 'summaryOnly', 'cancelled', 'mismatch'] as const) await age(orders[k])

    // the customer name is corrected after the send, with its history (as happened once in production)
    await send(orders.edited, 'voucher')
    await age(orders.edited)
    const was = (await w.admin.from('order_confirmations').select('customer_name').eq('id', orders.edited).single()).data!.customer_name as string
    expect((await w.admin.from('order_confirmations').update({ customer_name: 'Nombre Corregido' }).eq('id', orders.edited)).error).toBeNull()
    expect((await w.admin.from('order_edits').insert({ account_id: w.acc, order_id: orders.edited, actor_user_id: w.logi.id, actor_name: 'QA', reason: 'qa', changes: { customer_name: { old: was, new: 'Nombre Corregido' } } })).error).toBeNull()

    // an old dispatch row retried today: the window must follow the send, not the creation of the row
    const retried = (await dispatches(w.admin, orders.ok))[0]
    expect((await w.admin.from('order_customer_template_dispatches').update({ created_at: '2001-01-01T00:00:00Z' }).eq('id', retried.id)).error).toBeNull()
    const state: State = { acc: w.acc, accForeign: w.accForeign, logi: { id: w.logi.id, email: w.logi.email, password: w.logi.password }, orders }
    writeFileSync(STATE, JSON.stringify(state))
  })
})

describe.skipIf(!QA_ENABLED || PHASE !== 'recovered')('SHALOM-FIX-01 · automatic recovery of the stuck rows', () => {
  let s: State
  let admin: SupabaseClient
  let logi: SupabaseClient
  let before: unknown
  const WINDOW = { p_since: '2020-01-01T00:00:00Z', p_until: '2100-01-01T00:00:00Z' }
  const reconcile = async (apply: boolean, account = s.acc) => {
    const r = await admin.rpc('reconcile_order_customer_templates', { p_account: account, ...WINDOW, p_apply: apply })
    if (r.error) throw r.error
    return r.data as Array<{ order_id: string; kind: Kind; previous_status: string; classification: string; applied: boolean; detail: string | null }>
  }
  const nameOf = (order: string) => Object.entries(s.orders).find(([, id]) => id === order)![0]
  const summarize = (rows: Awaited<ReturnType<typeof reconcile>>) => rows.map((r) => `${nameOf(r.order_id)}:${r.kind}:${r.previous_status}:${r.classification}:${r.applied}`).sort()
  /** Everything the recovery must NOT touch. */
  const frozen = async () => {
    const ids = Object.values(s.orders)
    const read = async (table: string, column: string) => (await admin.from(table).select('*').in(column, ids).order(column)).data
    const messages = await Promise.all(ids.map((o) => messagesOf(admin, o)))
    return { orders: await read('order_confirmations', 'id'), logistics: await read('order_logistics', 'order_id'), shipments: await read('order_shipments', 'order_id'), documents: await read('order_documents', 'order_id'), messages }
  }
  const allDispatches = async () => (await Promise.all(Object.values(s.orders).map((o) => dispatches(admin, o)))).flat()

  beforeAll(async () => {
    s = JSON.parse(readFileSync(STATE, 'utf8')) as State
    admin = createClient(process.env.LOCAL_URL!, process.env.LOCAL_SERVICE!, { auth: { persistSession: false, autoRefreshToken: false } })
    logi = createClient(process.env.LOCAL_URL!, process.env.LOCAL_ANON!, { auth: { persistSession: false, autoRefreshToken: false } })
    const signed = await logi.auth.signInWithPassword({ email: s.logi.email, password: s.logi.password })
    if (signed.error) throw signed.error
    before = await frozen()
  })

  const expected = (applied: boolean) => [
    `ambiguous:voucher:sending:ambiguous:false`,
    `cancelled:voucher:sending:cancelled_order:false`,
    `deliveryFailed:voucher:sending:delivery_failed:false`,
    `edited:voucher:sending:confirmed_sent:${applied}`,
    `mismatch:summary:sending:content_mismatch:false`,
    `noEvidence:voucher:sending:no_evidence:false`,
    `ok:summary:sending:confirmed_sent:${applied}`,
    `ok:voucher:sending:confirmed_sent:${applied}`,
    `replaced:voucher:sending:confirmed_sent:${applied}`,
    `summaryOnly:summary:sending:confirmed_sent:${applied}`,
    `uncertain:summary:uncertain:confirmed_sent:${applied}`,
  ]
  const events = async () =>
    ((await admin.from('order_logistics_events').select('detail').eq('account_id', s.acc).eq('detail->>source', 'shalom_fix01_reconcile')).data ?? []) as Array<{ detail: { customer_dispatch_id: string } }>

  it('preview classifies and writes nothing', async () => {
    const rows = await allDispatches()
    expect(summarize(await reconcile(false))).toEqual(expected(false))
    expect(await allDispatches()).toEqual(rows)
  })

  it('two simultaneous runs record each proven send exactly once, send nothing, and orders become Procesado only when it corresponds', async () => {
    meta.calls = 0
    const [one, two] = await Promise.all([reconcile(true), reconcile(true)])
    expect(summarize([...one, ...two].filter((r) => r.applied))).toEqual(expected(true).filter((x) => x.endsWith(':true')))
    expect(meta.calls).toBe(0)
    for (const d of await dispatches(admin, s.orders.ok)) {
      expect(d.status).toBe('sent')
      expect(d.message_row_id).not.toBeNull()
      expect(d.wamid).toMatch(/^wamid\./)
    }
    expect((await dispatches(admin, s.orders.uncertain))[0]).toMatchObject({ status: 'sent', resolution: 'confirmed_sent' })
    expect((await dispatches(admin, s.orders.uncertain))[0].message_row_id).not.toBeNull()
    expect(await uiState(logi, s.acc, s.orders.ok)).toBe('processed')
    expect(await uiState(logi, s.acc, s.orders.edited)).toBe('processed')
    // only the summary went out, or the notice belongs to a voucher that is no longer current: recorded, but NOT Procesado
    for (const k of ['summaryOnly', 'uncertain', 'replaced'] as const) expect(await uiState(logi, s.acc, s.orders[k])).toBe('confirmed')
    expect(await uiState(logi, s.acc, s.orders.cancelled)).not.toBe('processed')
    expect((await dispatches(admin, s.orders.mismatch))[0].status).toBe('sending')
    expect(await uiState(logi, s.acc, s.orders.mismatch)).toBe('confirmed')
    for (const k of ['deliveryFailed', 'noEvidence', 'ambiguous'] as const) {
      expect((await dispatches(admin, s.orders[k]))[0].status).toBe('sending')
      expect(await uiState(logi, s.acc, s.orders[k])).toBe('confirmed')
    }
    const ev = await events()
    expect(ev).toHaveLength(6)
    expect(new Set(ev.map((e) => e.detail.customer_dispatch_id)).size).toBe(6)
  })

  it('integrity: no order, logistics state, shipment, document or message changed (Olva and untouched orders included)', async () => {
    expect(await frozen()).toEqual(before)
    expect(await dispatches(admin, s.orders.untouched)).toEqual([])
    expect(await dispatches(admin, s.orders.olva)).toEqual([])
  })

  it('running it again changes nothing', async () => {
    const rows = await allDispatches()
    expect((await reconcile(true)).filter((r) => r.applied)).toEqual([])
    expect(await allDispatches()).toEqual(rows)
    expect(await events()).toHaveLength(6)
  })

  it('security: only the service role can run it, and another account sees nothing of this one', async () => {
    expect((await logi.rpc('reconcile_order_customer_templates', { p_account: s.acc, ...WINDOW, p_apply: true })).error).not.toBeNull()
    expect(await reconcile(true, s.accForeign)).toEqual([])
  })
})

describe.skipIf(!QA_ENABLED || PHASE !== 'fixed')('SHALOM-FIX-01 · the normal flow after the repair', () => {
  beforeAll(async () => {
    await setup()
    meta.impl = okMeta()
  })
  afterAll(async () => {
    if (w) await w.dispose()
  })

  it('confirm → voucher → summary + voucher sent and recorded → Procesado, with Shalom tracking and packaging as before', async () => {
    const order = await mk('flow')
    expect(await uiState(w.logi.client, w.acc, order)).toBe('confirmed')
    meta.calls = 0
    expect(await send(order, 'summary')).toMatchObject({ ok: true, body: { status: 'sent' } })
    expect(await send(order, 'voucher')).toMatchObject({ ok: true, body: { status: 'sent' } })
    expect(meta.calls).toBe(2)
    for (const d of await dispatches(w.admin, order)) expect(d).toMatchObject({ status: 'sent', attempt: 1 })
    expect(await uiState(w.logi.client, w.acc, order)).toBe('processed')
    expect((await w.admin.from('order_shipments').select('identifier_source').eq('order_id', order)).data).toEqual([{ identifier_source: 'voucher_auto' }])
    expect(await startPackaging(w.ctxOf(w.logi, w.acc), w.admin, order)).toMatchObject({ ok: true, body: { status: 'packing' } })
    expect(await send(order, 'voucher')).toMatchObject({ ok: false, error: 'already_sent' })
    expect(meta.calls).toBe(2)
  })

  it('double click: one WhatsApp message', async () => {
    const order = await mk('double')
    meta.calls = 0
    const r = await Promise.all([send(order, 'voucher'), send(order, 'voucher'), send(order, 'voucher')])
    expect(r.filter((x) => x.ok)).toHaveLength(1)
    expect(meta.calls).toBe(1)
    expect(await messagesOf(w.admin, order)).toHaveLength(1)
  })

  it('a rejected send is recorded as failed, is not Procesado, and the retry works', async () => {
    const order = await mk('fail')
    meta.impl = async () => {
      throw new Error('(#132000) rejected')
    }
    expect(await send(order, 'voucher')).toMatchObject({ ok: false, status: 502, error: 'send_failed' })
    expect((await dispatches(w.admin, order))[0]).toMatchObject({ status: 'failed' })
    expect(await uiState(w.logi.client, w.acc, order)).toBe('confirmed')
    meta.impl = okMeta()
    expect(await send(order, 'voucher')).toMatchObject({ ok: true })
    expect((await dispatches(w.admin, order))[0]).toMatchObject({ status: 'sent', attempt: 2 })
    expect(await uiState(w.logi.client, w.acc, order)).toBe('processed')
  })

  it('an ambiguous network result is "uncertain", never resent by itself, and can be resolved', async () => {
    const order = await mk('unc')
    meta.impl = async () => {
      throw new Error('fetch failed')
    }
    expect(await send(order, 'voucher')).toMatchObject({ ok: false, error: 'send_uncertain' })
    meta.impl = okMeta()
    meta.calls = 0
    expect(await send(order, 'voucher')).toMatchObject({ ok: false, error: 'uncertain' })
    expect(meta.calls).toBe(0)
    const d = (await dispatches(w.admin, order))[0]
    expect(await resolveOrderCustomerTemplate(w.ctxOf(w.sup, w.acc), w.admin, d.id, 'confirmed_not_sent')).toMatchObject({ ok: true, body: { status: 'failed' } })
    expect(await send(order, 'voucher')).toMatchObject({ ok: true })
  })

  it('commercial cannot send', async () => {
    const order = await mk('perm')
    meta.calls = 0
    expect((await sendOrderCustomerTemplate(w.ctxOf(w.comm, w.acc), w.admin, order, 'voucher')).ok).toBe(false)
    expect(meta.calls).toBe(0)
  })
})
