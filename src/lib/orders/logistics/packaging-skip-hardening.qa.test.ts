// @vitest-environment node
/**
 * SHALOM-PACK-SKIP-01 · regression of the three problems found by the audit of 2026-12-07 (its characterisation tests, PR #302, turned around).
 * Real local stack, real send core, Meta mocked, synthetic data. Skipped unless LOCAL_URL is set. LOCAL ONLY.
 *
 *   1. a new simplified order hides packaging from the start;
 *   2. it can never start traditional packaging, by any entry point;
 *   3. a confirmed voucher send advances it even if the switch was turned off afterwards; a failed or uncertain one never does.
 */
import { randomBytes } from 'node:crypto'

import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

const meta = vi.hoisted(() => ({ impl: null as null | ((args: Record<string, unknown>) => Promise<{ messageId: string }>), calls: [] as Array<Record<string, unknown>> }))
vi.mock('@/lib/whatsapp/meta-api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/lib/whatsapp/meta-api')>()
  return {
    ...actual,
    sendTemplateMessage: async (args: Record<string, unknown>) => {
      meta.calls.push(args)
      if (!meta.impl) throw new Error('Meta mock not configured')
      return meta.impl(args)
    },
  }
})

import { encrypt } from '@/lib/whatsapp/encryption'
import { uploadVoucher } from '@/lib/orders/logistics/documents'
import { resolveOrderCustomerTemplate, sendOrderCustomerTemplate } from '@/lib/orders/logistics/customer-templates'
import { startPackaging } from '@/lib/orders/logistics/packaging'
import { getOrderPanel } from '@/lib/orders/logistics/panel'
import { reviewDocument } from '@/lib/orders/logistics/review'
import { createWorld, QA_ENABLED, type QaActor, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

let w: QaWorld
let n = 0
let keep = ''
let templateName = ''
const key = (p: string) => `${w.tag}-${p}-${(n += 1)}`
const okMeta = () => async () => ({ messageId: `wamid.${randomBytes(6).toString('hex')}` })
const rejected = async (): Promise<{ messageId: string }> => {
  throw new Error('(#132000) Number of parameters does not match the expected number of params')
}
const unreachable = async (): Promise<{ messageId: string }> => {
  throw new Error('fetch failed')
}
const jpeg = (seed: string) => Uint8Array.from([0xff, 0xd8, 0xff, 0xe0, ...new TextEncoder().encode(`${seed}-${randomBytes(6).toString('hex')}`), 0xff, 0xd9])
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

async function validate(docId: string) {
  const v = await reviewDocument(w.ctxOf(w.logi, w.acc), w.admin, docId, { action: 'validate', reviewedData: { dni: '12345678', shalom_number: `${70000000 + (n += 1)}`, shalom_code: 'ABCD', destination: 'Lima' } })
  if (!v.ok) throw new Error(`validate failed: ${v.error}`)
}

/** A confirmed order with its chat and a JPEG voucher (validated unless asked otherwise). */
async function mk(label: string, o: { validate?: boolean } = {}) {
  const { data: contact } = await w.admin.from('contacts').insert({ user_id: w.owner.id, account_id: w.acc, phone: `51900${Math.floor(100000 + Math.random() * 899999)}`, name: `QA ${label}` }).select('id').single()
  const { data: conv } = await w.admin.from('conversations').insert({ user_id: w.owner.id, account_id: w.acc, contact_id: (contact as { id: string }).id }).select('id').single()
  const convId = (conv as { id: string }).id
  await w.admin.from('conversation_routing').insert({ conversation_id: convId, account_id: w.acc, stage: 'logistics', version: 1 })
  const order = await w.mkOrder(w.acc, label, { conversation_id: convId, customer_name: 'Cliente Prueba', dni: null, product: 'Producto Uno', price: 100 })
  await w.admin.from('order_financials').insert({ order_id: order, account_id: w.acc })
  const up = await uploadVoucher(w.ctxOf(w.logi, w.acc), w.admin, { fileName: `${label}.jpg`, bytes: jpeg(label), orderId: order, batchId: null, requestKey: key(label), allowDuplicate: false })
  if (!up.ok) throw new Error(`voucher upload failed: ${up.error}`)
  const { data: vrow } = await w.admin.from('order_documents').select('storage_path').eq('id', up.body.document.id).single()
  w.track((vrow as { storage_path: string }).storage_path)
  if (o.validate !== false) await validate(up.body.document.id)
  return { order, docId: up.body.document.id }
}

const send = (order: string, actor: QaActor = w.logi) => sendOrderCustomerTemplate(w.ctxOf(actor, w.acc), w.admin, order, 'voucher')
const start = (order: string, actor: QaActor = w.logi) => startPackaging(w.ctxOf(actor, w.acc), w.admin, order)
const resolve = (dispatch: string, resolution: 'confirmed_sent' | 'confirmed_not_sent') => resolveOrderCustomerTemplate(w.ctxOf(w.sup, w.acc), w.admin, dispatch, resolution)
const lg = async (order: string) => (await w.admin.from('order_logistics').select('status, packaging_mode, ready_via_voucher_dispatch_id, packaging_started_at, version').eq('order_id', order).maybeSingle()).data as null | { status: string; packaging_mode: string; ready_via_voucher_dispatch_id: string | null; packaging_started_at: string | null; version: number }
const dispatches = async (order: string) => ((await w.admin.from('order_customer_template_dispatches').select('id, status, attempt').eq('order_id', order).eq('kind', 'voucher')).data ?? []) as Array<{ id: string; status: string; attempt: number }>
const eventTypes = async (order: string) => (((await w.admin.from('order_logistics_events').select('event_type').eq('order_id', order)).data ?? []) as Array<{ event_type: string }>).map((e) => e.event_type)
const simplified = async (order: string) => {
  const p = await getOrderPanel(w.ctxOf(w.logi, w.acc), order)
  if (!p.ok) throw new Error(p.error)
  return p.body.packaging_simplified
}
const setSwitch = async (from: string | null) => {
  const { error } = await w.admin.from('order_logistics_settings').update({ shalom_voucher_direct_from: from }).eq('account_id', w.acc)
  if (error) throw error
}
const toManual = async (order: string) => {
  const { error } = await w.admin.from('order_tracking_modes').insert({ account_id: w.acc, order_id: order, tracking_mode: 'manual', manual_agency_name: 'Olva Courier', configured_by: w.owner.id })
  if (error) throw error
}

vi.setConfig({ testTimeout: 60_000, hookTimeout: 120_000 })

describe.skipIf(!QA_ENABLED)('SHALOM-PACK-SKIP-01 hardening', () => {
  let before: { order: string; docId: string } // created before the activation, no logistics row

  beforeAll(async () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = process.env.LOCAL_URL
    process.env.SUPABASE_SERVICE_ROLE_KEY = process.env.LOCAL_SERVICE
    w = await createWorld()
    templateName = `${w.tag}_voucher`
    const must = (r: { error: unknown }) => {
      if (r.error) throw r.error
    }
    must(await w.admin.from('whatsapp_config').insert({ user_id: w.owner.id, account_id: w.acc, phone_number_id: `1${randomBytes(6).readUIntBE(0, 6)}`, waba_id: `2${randomBytes(6).readUIntBE(0, 6)}`, access_token: encrypt('qa-token-not-real'), status: 'connected' }))
    must(await w.admin.from('message_templates').insert({ user_id: w.owner.id, account_id: w.acc, name: templateName, category: 'Utility', language: 'es', header_type: 'image', body_text: 'Hola {{1}}, {{2}}, destino {{3}}', status: 'APPROVED' }))
    must(await w.admin.from('order_payment_settings').upsert({ account_id: w.acc, order_payments_enabled: true, balance_trusted_since: '2000-01-01T00:00:00Z' }))
    must(await w.admin.from('order_logistics_settings').insert({ account_id: w.acc, voucher_customer_template_name: templateName, voucher_customer_template_language: 'es' }))
    must(await w.admin.from('order_shipment_settings').upsert({ account_id: w.acc, shalom_tracking_enabled: true, shalom_auto_register_from_voucher: true }))
    meta.impl = okMeta()
    before = await mk('before', { validate: false })
    await sleep(1500)
    keep = new Date(Date.now() - 500).toISOString()
    await setSwitch(keep)
  }, 180_000)

  afterAll(async () => {
    if (w) await w.dispose()
  }, 90_000)

  describe('1 · the screen', () => {
    it('a new eligible order is simplified before it has any logistics row', async () => {
      const o = await mk('pre', { validate: false })
      expect(await lg(o.order)).toBeNull()
      expect(await simplified(o.order)).toBe(true)
      await validate(o.docId)
      expect(await lg(o.order)).toMatchObject({ packaging_mode: 'voucher_direct' })
      expect(await simplified(o.order)).toBe(true)
    })

    it('an order created before the activation keeps the traditional screen, with or without a row', async () => {
      expect(await simplified(before.order)).toBe(false)
      await validate(before.docId)
      expect(await lg(before.order)).toMatchObject({ packaging_mode: 'standard' })
      expect(await simplified(before.order)).toBe(false)
    })

    it('switch OFF: an order without a row is traditional again; a manual-agency order is never simplified', async () => {
      const o = await mk('norow', { validate: false })
      await setSwitch(null)
      expect(await simplified(o.order)).toBe(false)
      await setSwitch(keep)
      await toManual(o.order)
      expect(await simplified(o.order)).toBe(false)
    })
  })

  describe('2 · no traditional packaging, by any entry point', () => {
    it('start is refused for every role that may operate logistics: nothing moves, nothing is logged, nothing is sent', async () => {
      const o = await mk('nostart')
      const version = (await lg(o.order))!.version
      meta.calls.length = 0
      for (const actor of [w.logi, w.logi2, w.sup]) expect(await start(o.order, actor)).toMatchObject({ ok: false, status: 409, error: 'packaging_not_required' })
      for (const actor of [w.comm, w.viewer]) expect((await start(o.order, actor)).ok).toBe(false)
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', packaging_started_at: null, version })
      expect(await eventTypes(o.order)).not.toContain('packaging_started')
      expect(meta.calls).toHaveLength(0)
    })

    it('the browser cannot call the functions itself, and the internal advance stays closed to service_role', async () => {
      const o = await mk('acl')
      const args = { p_account: w.acc, p_actor: w.logi.id, p_order: o.order }
      expect((await w.logi.client.rpc('start_order_packaging', args)).error).not.toBeNull()
      const internal = { p_account: w.acc, p_actor: w.logi.id, p_actor_name: 'QA', p_dispatch: o.docId }
      expect((await w.logi.client.rpc('order_logistics_ready_from_voucher_dispatch', internal)).error).not.toBeNull()
      expect((await w.admin.rpc('order_logistics_ready_from_voucher_dispatch', internal)).error).not.toBeNull()
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })
    })

    it('the other packaging operations (evidence, packaging template) stay closed because the order is never "packing"', async () => {
      const o = await mk('others')
      const who = { p_account: w.acc, p_actor: w.logi.id, p_order: o.order }
      const template = await w.admin.rpc('begin_template_dispatch', { ...who, p_request_key: key('tpl'), p_template_name: 'qa_packaging', p_template_language: 'es' })
      expect(template.error).toBeNull()
      expect(template.data).toMatchObject({ ok: false, reason: 'not_packing' })
      const evidence = await w.admin.rpc('register_order_evidence_upload', { ...who, p_doc_id: crypto.randomUUID(), p_request_key: key('ev'), p_storage_path: `qa/${o.order}.jpg`, p_filename: 'e.jpg', p_mime: 'image/jpeg', p_size: 10, p_hash: 'a'.repeat(64) })
      expect(evidence.error).toBeNull()
      expect(evidence.data).toMatchObject({ ok: false, reason: 'not_packing' })
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })
    })

    it('CONCURRENCY: parallel starts racing the voucher send never reach "packing"; one message, one transition', async () => {
      const o = await mk('race')
      meta.calls.length = 0
      meta.impl = async () => {
        await sleep(300)
        return { messageId: `wamid.RACE${randomBytes(4).toString('hex')}` }
      }
      const [s1, s2, a, b, c] = await Promise.all([send(o.order, w.logi), send(o.order, w.sup), start(o.order, w.logi), start(o.order, w.logi2), start(o.order, w.sup)])
      expect([s1, s2].filter((r) => r.ok)).toHaveLength(1)
      for (const r of [a, b, c]) expect(r.ok).toBe(false)
      expect(await start(o.order)).toMatchObject({ ok: false, error: 'already_ready' })
      expect(meta.calls).toHaveLength(1)
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch', packaging_started_at: null })
      const events = await eventTypes(o.order)
      expect(events.filter((e) => e === 'packaging_completed')).toHaveLength(1)
      expect(events).not.toContain('packaging_started')
      meta.impl = okMeta()
    })

    it('a traditional order (switch OFF when its row is created) still starts packaging exactly as before', async () => {
      await setSwitch(null)
      const o = await mk('standard')
      expect(await simplified(o.order)).toBe(false)
      expect(await start(o.order)).toMatchObject({ ok: true, body: { status: 'packing', changed: true } })
      expect(await start(o.order)).toMatchObject({ ok: true, body: { status: 'packing', changed: false } })
      expect(await send(o.order)).toMatchObject({ ok: true })
      expect(await lg(o.order)).toMatchObject({ status: 'packing', packaging_mode: 'standard' })
      await setSwitch(keep)
      expect(await simplified(o.order)).toBe(false)
    })

    it('a simplified order moved to a manual agency recovers the traditional screen and controls, and the voucher send does not advance it', async () => {
      // No automatic guide here: a registered Shalom guide forbids moving the order to another agency.
      const autoGuide = async (on: boolean) => expect((await w.admin.from('order_shipment_settings').update({ shalom_auto_register_from_voucher: on }).eq('account_id', w.acc)).error).toBeNull()
      await autoGuide(false)
      const o = await mk('moved')
      await autoGuide(true)
      await toManual(o.order)
      expect(await lg(o.order)).toMatchObject({ packaging_mode: 'voucher_direct' })
      expect(await simplified(o.order)).toBe(false)
      await send(o.order)
      expect((await lg(o.order))!.status).toBe('voucher_validated')
      expect(await start(o.order)).toMatchObject({ ok: true, body: { status: 'packing' } })
      expect(await simplified(o.order)).toBe(false)
    })
  })

  describe('3 · the confirmed send advances it, whatever the switch says today', () => {
    it('switch OFF before sending: one message, ready for dispatch, the Shalom guide untouched, still simplified', async () => {
      const o = await mk('off-ok')
      const guide = async () => (await w.admin.from('order_shipments').select('identifier_source, identifier_version, logistic_status, tracking_state').eq('order_id', o.order)).data
      const guideBefore = await guide()
      expect(guideBefore).toEqual([expect.objectContaining({ identifier_source: 'voucher_auto' })])
      await setSwitch(null)
      meta.calls.length = 0
      meta.impl = okMeta()
      expect(await send(o.order)).toMatchObject({ ok: true, body: { status: 'sent' } })
      expect(meta.calls).toHaveLength(1)
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch', ready_via_voucher_dispatch_id: (await dispatches(o.order))[0].id, packaging_started_at: null })
      expect(await guide()).toEqual(guideBefore)
      expect(await simplified(o.order)).toBe(true)
      expect(await send(o.order)).toMatchObject({ ok: false, error: 'already_sent' })
      expect(meta.calls).toHaveLength(1)
      await setSwitch(keep)
    })

    it('switch OFF + FAILED send: it does not advance; the retry advances it once', async () => {
      const o = await mk('off-fail')
      await setSwitch(null)
      meta.impl = rejected
      expect(await send(o.order)).toMatchObject({ ok: false, error: 'send_failed' })
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', ready_via_voucher_dispatch_id: null })
      expect(await start(o.order)).toMatchObject({ ok: false, error: 'packaging_not_required' })
      meta.impl = okMeta()
      expect(await send(o.order)).toMatchObject({ ok: true })
      expect((await dispatches(o.order))[0]).toMatchObject({ status: 'sent', attempt: 2 })
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch' })
      await setSwitch(keep)
    })

    it('switch OFF + UNCERTAIN send: it does not advance and cannot be resent; "not sent" keeps it, "sent" advances it', async () => {
      const no = await mk('off-unc-no')
      const yes = await mk('off-unc-yes')
      await setSwitch(null)
      for (const o of [no, yes]) {
        meta.impl = unreachable
        expect(await send(o.order)).toMatchObject({ ok: false, error: 'send_uncertain' })
        meta.impl = okMeta()
        meta.calls.length = 0
        expect(await send(o.order)).toMatchObject({ ok: false, error: 'uncertain' })
        expect(meta.calls).toHaveLength(0)
        expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', ready_via_voucher_dispatch_id: null })
      }
      expect(await resolve((await dispatches(no.order))[0].id, 'confirmed_not_sent')).toMatchObject({ ok: true })
      expect(await lg(no.order)).toMatchObject({ status: 'voucher_validated' })
      expect(await resolve((await dispatches(yes.order))[0].id, 'confirmed_sent')).toMatchObject({ ok: true })
      expect(await lg(yes.order)).toMatchObject({ status: 'ready_for_dispatch' })
      await setSwitch(keep)
    })

    it('a cancelled simplified order still does not advance', async () => {
      const o = await mk('off-cancel')
      const c = await w.admin.from('order_cancellations').insert({ account_id: w.acc, order_id: o.order, reason: 'qa', actor_user_id: w.owner.id, actor_name: 'QA' })
      expect(c.error).toBeNull()
      meta.impl = okMeta()
      await send(o.order)
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })
    })
  })
})
