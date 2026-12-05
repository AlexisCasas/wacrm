// @vitest-environment node
/**
 * SHALOM-PACK-SKIP-01 · the simplified packaging of FUTURE Shalom orders, end to end against the REAL local stack and the REAL WhatsApp send core
 * (sendMessageToConversation). Only the HTTP call to Meta is replaced (no real WhatsApp, no real number): `sendTemplateMessage` is mocked.
 * Skipped unless LOCAL_URL is set. LOCAL ONLY (see test-support/qa-env). Everything is synthetic and removed at the end.
 *
 *   pending_voucher -> voucher_validated -> (customer «Enviar voucher» confirmed) -> ready_for_dispatch      [new eligible orders only]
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
import { registerShipment } from '@/lib/orders/shalom/service'
import { createWorld, QA_ENABLED, type QaActor, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

let w: QaWorld
let n = 0
const key = (p: string) => `${w.tag}-${p}-${(n += 1)}`
const URL_ = process.env.LOCAL_URL
const okMeta = (wamid = `wamid.${randomBytes(6).toString('hex')}`) => async () => ({ messageId: wamid })
const jpeg = (seed: string) => Uint8Array.from([0xff, 0xd8, 0xff, 0xe0, ...new TextEncoder().encode(`${seed}-${randomBytes(6).toString('hex')}`), 0xff, 0xd9])
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))
let templateName = ''

interface Order {
  order: string
  conv: string
  docId: string
}

/** A confirmed order with its chat (and, optionally, a validated JPEG voucher with the guide data the customer template needs). */
async function mk(label: string, o: { acc?: string; actor?: QaActor; validate?: boolean } = {}): Promise<Order> {
  const acc = o.acc ?? w.acc
  const actor = o.actor ?? w.logi
  const owner = acc === w.acc ? w.owner : w.foreign
  const { data: contact } = await w.admin.from('contacts').insert({ user_id: owner.id, account_id: acc, phone: `51900${Math.floor(100000 + Math.random() * 899999)}`, name: `QA ${label}` }).select('id').single()
  const { data: conv } = await w.admin.from('conversations').insert({ user_id: owner.id, account_id: acc, contact_id: (contact as { id: string }).id }).select('id').single()
  const convId = (conv as { id: string }).id
  await w.admin.from('conversation_routing').insert({ conversation_id: convId, account_id: acc, stage: 'logistics', version: 1 })
  const order = await w.mkOrder(acc, label, { conversation_id: convId, customer_name: 'Cliente Prueba', dni: null, product: 'Producto Uno', price: 100 })
  await w.admin.from('order_financials').insert({ order_id: order, account_id: acc })

  const up = await uploadVoucher(w.ctxOf(actor, acc), w.admin, { fileName: `${label}.jpg`, bytes: jpeg(label), orderId: order, batchId: null, requestKey: key(label), allowDuplicate: false })
  if (!up.ok) throw new Error(`voucher upload failed: ${up.error}`)
  const { data: vrow } = await w.admin.from('order_documents').select('storage_path').eq('id', up.body.document.id).single()
  w.track((vrow as { storage_path: string }).storage_path)
  if (o.validate !== false) {
    const v = await reviewDocument(w.ctxOf(actor, acc), w.admin, up.body.document.id, { action: 'validate', reviewedData: { dni: '12345678', shalom_number: '12345678', shalom_code: 'ABCD', destination: 'Lima' } })
    if (!v.ok) throw new Error(`validate failed: ${v.error}`)
  }
  return { order, conv: convId, docId: up.body.document.id }
}

const sendVoucher = (order: string, actor: QaActor = w.logi, acc = w.acc) => sendOrderCustomerTemplate(w.ctxOf(actor, acc), w.admin, order, 'voucher')
const lg = async (order: string) => ((await w.admin.from('order_logistics').select('status, packaging_mode, ready_via_voucher_dispatch_id, evidence_document_id, packaging_started_at, completed_dispatch_id, version').eq('order_id', order).maybeSingle()).data ?? null) as null | {
  status: string; packaging_mode: string; ready_via_voucher_dispatch_id: string | null; evidence_document_id: string | null; packaging_started_at: string | null; completed_dispatch_id: string | null; version: number
}
const cdisp = async (order: string, kind = 'voucher') => ((await w.admin.from('order_customer_template_dispatches').select('id, status, attempt, error_code, resolution').eq('order_id', order).eq('kind', kind).order('created_at')).data ?? []) as Array<{ id: string; status: string; attempt: number; error_code: string | null; resolution: string | null }>
const panel = (order: string, actor: QaActor = w.logi, acc = w.acc) => getOrderPanel(w.ctxOf(actor, acc), order)
const events = async (order: string) => ((await w.admin.from('order_logistics_events').select('event_type, outcome, detail').eq('order_id', order).order('created_at')).data ?? []) as Array<{ event_type: string; outcome: string; detail: Record<string, unknown> }>
const setSwitch = (from: string | null, acc = w.acc) => w.admin.from('order_logistics_settings').update({ shalom_voucher_direct_from: from }).eq('account_id', acc)
const dbNow = async () => new Date((await w.admin.from('order_confirmations').select('created_at').eq('account_id', w.acc).order('created_at', { ascending: false }).limit(1).single()).data!.created_at as string)

vi.setConfig({ testTimeout: 40_000, hookTimeout: 120_000 })

describe.skipIf(!QA_ENABLED)('SHALOM-PACK-SKIP-01: voucher send -> ready_for_dispatch for NEW eligible Shalom orders only (real send core, Meta mocked)', () => {
  // orders that exist BEFORE the activation (the production situation)
  let oldValidated: Order // validated before the activation
  let oldLateValidated: Order // created before the activation, voucher validated AFTER it
  let oldPacking: Order // already in packing before the activation
  let oldNoRow: Order // created before the activation, no logistics row yet
  let foreignOrder: Order

  beforeAll(async () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = URL_
    process.env.SUPABASE_SERVICE_ROLE_KEY = process.env.LOCAL_SERVICE
    w = await createWorld()
    templateName = `${w.tag}_voucher`
    for (const [acc, user] of [[w.acc, w.owner], [w.accForeign, w.foreign]] as const) {
      const cfg = await w.admin.from('whatsapp_config').insert({ user_id: user.id, account_id: acc, phone_number_id: `10000000000${acc === w.acc ? 1 : 2}`, waba_id: `20000000000${acc === w.acc ? 1 : 2}`, access_token: encrypt('qa-token-not-real'), status: 'connected' })
      if (cfg.error) throw cfg.error
      const tpl = await w.admin.from('message_templates').insert({ user_id: user.id, account_id: acc, name: templateName, category: 'Utility', language: 'es', header_type: 'image', body_text: 'Hola {{1}}, {{2}}, destino {{3}}', status: 'APPROVED' })
      if (tpl.error) throw tpl.error
      const ps = await w.admin.from('order_payment_settings').upsert({ account_id: acc, order_payments_enabled: true, balance_trusted_since: '2000-01-01T00:00:00Z' })
      if (ps.error) throw ps.error
      const s = await w.admin.from('order_logistics_settings').insert({ account_id: acc, voucher_customer_template_name: templateName, voucher_customer_template_language: 'es' })
      if (s.error) throw s.error
    }
    meta.impl = okMeta()

    // ---- the world BEFORE the activation (switch NULL = OFF everywhere) ----
    oldValidated = await mk('oldval')
    oldPacking = await mk('oldpack')
    const s = await startPackaging(w.ctxOf(w.logi, w.acc), w.admin, oldPacking.order)
    if (!s.ok) throw new Error('start packaging failed')
    oldLateValidated = await mk('oldlate', { validate: false })
    oldNoRow = await mk('oldnorow', { validate: false })
    foreignOrder = await mk('foreign', { acc: w.accForeign, actor: w.foreign })
  }, 180_000)

  afterAll(async () => {
    if (!w) return
    await w.dispose()
  }, 90_000)

  it('switch OFF (default): every row is standard and a confirmed voucher send changes NOTHING in the logistics state', async () => {
    for (const o of [oldValidated, oldPacking]) expect(await lg(o.order)).toMatchObject({ packaging_mode: 'standard', ready_via_voucher_dispatch_id: null })
    meta.calls.length = 0
    const r = await sendVoucher(oldValidated.order)
    expect(r).toMatchObject({ ok: true, body: { status: 'sent' } })
    expect(meta.calls).toHaveLength(1)
    expect(await lg(oldValidated.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'standard', ready_via_voucher_dispatch_id: null })
    const p = await panel(oldValidated.order)
    expect(p.ok && p.body.packaging_simplified).toBe(false)
  })

  it('ACTIVATION: the account switch is stored as an instant; nothing is rewritten', async () => {
    const before = await dbNow()
    await sleep(1500)
    const { error } = await setSwitch(new Date(before.getTime() + 1000).toISOString())
    expect(error).toBeNull()
    await sleep(1500)
    // existing rows are exactly as they were
    expect(await lg(oldValidated.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'standard' })
    expect(await lg(oldPacking.order)).toMatchObject({ status: 'packing', packaging_mode: 'standard' })
  })

  it('OLD orders keep the previous flow whatever their state: validated, packing, and created-before-but-validated-after', async () => {
    // an order created before the activation whose voucher is validated AFTER it: its row is created now, and it is still standard
    const up = await w.admin.from('order_documents').select('id').eq('order_id', oldLateValidated.order).eq('kind', 'voucher').single()
    const v = await reviewDocument(w.ctxOf(w.logi, w.acc), w.admin, (up.data as { id: string }).id, { action: 'validate', reviewedData: { dni: '12345678', shalom_number: '12345678', shalom_code: 'ABCD', destination: 'Lima' } })
    expect(v.ok).toBe(true)
    expect(await lg(oldLateValidated.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'standard' })

    meta.calls.length = 0
    expect(await sendVoucher(oldLateValidated.order)).toMatchObject({ ok: true })
    expect(await lg(oldLateValidated.order)).toMatchObject({ status: 'voucher_validated', ready_via_voucher_dispatch_id: null })

    // the old packing order: the voucher send is allowed and does not move it; packaging keeps its own controls
    expect(await sendVoucher(oldPacking.order)).toMatchObject({ ok: true })
    expect(await lg(oldPacking.order)).toMatchObject({ status: 'packing', packaging_mode: 'standard', ready_via_voucher_dispatch_id: null })
    for (const o of [oldValidated, oldLateValidated, oldPacking]) {
      const p = await panel(o.order)
      expect(p.ok && p.body.packaging_simplified).toBe(false)
    }
    // old validated order can still start packaging (previous control intact)
    expect(await startPackaging(w.ctxOf(w.logi, w.acc), w.admin, oldValidated.order)).toMatchObject({ ok: true, body: { status: 'packing' } })
    expect(await lg(oldValidated.order)).toMatchObject({ status: 'packing' })
  })

  it('an old order with NO row yet that gets its first validation after the activation is standard', async () => {
    const up = await w.admin.from('order_documents').select('id').eq('order_id', oldNoRow.order).eq('kind', 'voucher').single()
    expect((await reviewDocument(w.ctxOf(w.logi, w.acc), w.admin, (up.data as { id: string }).id, { action: 'validate', reviewedData: { dni: '12345678' } })).ok).toBe(true)
    expect(await lg(oldNoRow.order)).toMatchObject({ packaging_mode: 'standard' })
  })

  describe('NEW eligible order', () => {
    it('pending voucher: no row, previous panel shape (not simplified), the customer send refuses', async () => {
      const o = await mk('new-pending', { validate: false })
      expect(await lg(o.order)).toBeNull()
      const p = await panel(o.order)
      expect(p.ok && p.body.logistics.status).toBe('pending_voucher')
      expect(p.ok && p.body.packaging_simplified).toBe(false)
      meta.calls.length = 0
      expect(await sendVoucher(o.order)).toMatchObject({ ok: false, status: 409, error: 'voucher_required' })
      expect(meta.calls).toHaveLength(0)
      expect(await lg(o.order)).toBeNull()
    })

    it('voucher registered but NOT validated: nothing is sent, nothing moves', async () => {
      const o = await mk('new-reg', { validate: false })
      meta.calls.length = 0
      expect(await sendVoucher(o.order)).toMatchObject({ ok: false, error: 'voucher_required' })
      expect(meta.calls).toHaveLength(0)
      expect(await lg(o.order)).toBeNull()
    })

    it('voucher validated: the row is voucher_direct, the panel is simplified, packaging data stays empty', async () => {
      const o = await mk('new-val')
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'voucher_direct', ready_via_voucher_dispatch_id: null })
      const p = await panel(o.order)
      expect(p.ok && p.body.packaging_simplified).toBe(true)
      expect(p.ok && p.body.logistics.status).toBe('voucher_validated')
    })

    it('SUCCESS: confirmed send -> ready_for_dispatch, persistent, linked to the dispatch, one audit event, survives reload; packaging fields stay empty', async () => {
      const o = await mk('new-ok')
      meta.calls.length = 0
      meta.impl = okMeta()
      const r = await sendVoucher(o.order)
      expect(r).toMatchObject({ ok: true, body: { status: 'sent' } })
      expect(meta.calls).toHaveLength(1)
      const d = (await cdisp(o.order))[0]
      expect(d.status).toBe('sent')
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch', packaging_mode: 'voucher_direct', ready_via_voucher_dispatch_id: d.id, evidence_document_id: null, packaging_started_at: null, completed_dispatch_id: null })
      const reload = await panel(o.order)
      expect(reload.ok && reload.body.logistics.status).toBe('ready_for_dispatch')
      expect(reload.ok && reload.body.packaging_simplified).toBe(true)
      const ev = (await events(o.order)).filter((e) => e.event_type === 'packaging_completed')
      expect(ev).toHaveLength(1)
      expect(ev[0].detail).toMatchObject({ mode: 'voucher_direct', customer_dispatch_id: d.id })
    })

    it('DOUBLE CLICK / resend: one WhatsApp message, one transition; the second answer is already_sent', async () => {
      const o = await mk('new-dbl')
      meta.calls.length = 0
      meta.impl = async () => {
        await sleep(300)
        return { messageId: `wamid.PAR${randomBytes(4).toString('hex')}` }
      }
      const results = await Promise.all([sendVoucher(o.order, w.logi), sendVoucher(o.order, w.logi2), sendVoucher(o.order, w.sup)])
      expect(results.filter((r) => r.ok)).toHaveLength(1)
      for (const r of results.filter((x) => !x.ok)) expect(r).toMatchObject({ status: 409 })
      expect(meta.calls).toHaveLength(1)
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch' })
      const version = (await lg(o.order))!.version
      expect(await sendVoucher(o.order)).toMatchObject({ ok: false, status: 409, error: 'already_sent' })
      expect(meta.calls).toHaveLength(1)
      expect((await lg(o.order))!.version).toBe(version)
      expect((await events(o.order)).filter((e) => e.event_type === 'packaging_completed')).toHaveLength(1)
      meta.impl = okMeta()
    })

    it('REJECTED by Meta: failed, the order does NOT advance, the retry works and then advances once', async () => {
      const o = await mk('new-fail')
      meta.calls.length = 0
      meta.impl = async () => {
        throw new Error('(#132000) Number of parameters does not match the expected number of params')
      }
      expect(await sendVoucher(o.order)).toMatchObject({ ok: false, status: 502, error: 'send_failed' })
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', ready_via_voucher_dispatch_id: null })
      expect((await cdisp(o.order))[0]).toMatchObject({ status: 'failed', attempt: 1 })
      const p = await panel(o.order)
      expect(p.ok && p.body.packaging_simplified).toBe(true)

      meta.impl = okMeta()
      expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
      expect((await cdisp(o.order))[0]).toMatchObject({ status: 'sent', attempt: 2 })
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch' })
    })

    it('UNCERTAIN (network ambiguity): the order does NOT advance, a new send is blocked, "confirmed not sent" keeps it, retry then advances', async () => {
      const o = await mk('new-unc')
      meta.impl = async () => {
        throw new Error('fetch failed')
      }
      expect(await sendVoucher(o.order)).toMatchObject({ ok: false, status: 409, error: 'send_uncertain' })
      expect((await cdisp(o.order))[0]).toMatchObject({ status: 'uncertain' })
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', ready_via_voucher_dispatch_id: null })
      meta.calls.length = 0
      meta.impl = okMeta()
      expect(await sendVoucher(o.order)).toMatchObject({ ok: false, status: 409, error: 'uncertain' })
      expect(meta.calls).toHaveLength(0)
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })

      const d = (await cdisp(o.order))[0]
      expect(await resolveOrderCustomerTemplate(w.ctxOf(w.logi, w.acc), w.admin, d.id, 'confirmed_not_sent')).toMatchObject({ ok: true, body: { status: 'failed' } })
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', ready_via_voucher_dispatch_id: null })
      expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch' })
    })

    it('UNCERTAIN then a person confirms it WAS sent: the order advances exactly once (and the confirmation is idempotent)', async () => {
      const o = await mk('new-unc-sent')
      meta.impl = async () => {
        throw new Error('fetch failed')
      }
      await sendVoucher(o.order)
      meta.impl = okMeta()
      const d = (await cdisp(o.order))[0]
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })
      expect(await resolveOrderCustomerTemplate(w.ctxOf(w.sup, w.acc), w.admin, d.id, 'confirmed_sent')).toMatchObject({ ok: true, body: { status: 'sent' } })
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch', ready_via_voucher_dispatch_id: d.id })
      expect(await resolveOrderCustomerTemplate(w.ctxOf(w.sup, w.acc), w.admin, d.id, 'confirmed_sent')).toMatchObject({ ok: false, status: 409 })
      expect((await events(o.order)).filter((e) => e.event_type === 'packaging_completed')).toHaveLength(1)
    })

    it('the SUMMARY send does not move the order; only the voucher send does', async () => {
      const o = await mk('new-sum')
      await w.admin.from('order_logistics_settings').update({ summary_template_name: `${templateName}_s`, summary_template_language: 'es' }).eq('account_id', w.acc)
      await w.admin.from('message_templates').insert({ user_id: w.owner.id, account_id: w.acc, name: `${templateName}_s`, category: 'Utility', language: 'es', body_text: '{{1}} {{2}} {{3}} {{4}} {{5}} {{6}} {{7}} {{8}} {{9}} {{10}}', status: 'APPROVED' })
      meta.impl = okMeta()
      const r = await sendOrderCustomerTemplate(w.ctxOf(w.logi, w.acc), w.admin, o.order, 'summary')
      expect(r).toMatchObject({ ok: true })
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })
    })

    it('Shalom tracking afterwards is unchanged: the order is eligible and the guide registers through the existing service', async () => {
      const o = await mk('new-shalom')
      expect((await w.admin.from('order_shipment_settings').upsert({ account_id: w.acc, shalom_tracking_enabled: true })).error).toBeNull() // disposable DB only: the existing Shalom tracking flag
      expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
      const reg = await registerShipment(w.ctxOf(w.logi, w.acc), w.admin, o.order, { numero: '98765432', codigo: 'XYZ1' })
      expect(reg).toMatchObject({ ok: true, body: { created: true } })
      const { data } = await w.admin.from('order_shipments').select('tracking_number, tracking_code').eq('order_id', o.order).single()
      expect(data).toMatchObject({ tracking_number: '98765432', tracking_code: 'XYZ1' })
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch' })
    })
  })

  describe('permissions and isolation', () => {
    it('commercial and viewer cannot send the voucher: nothing is sent, nothing moves', async () => {
      const o = await mk('perm')
      meta.calls.length = 0
      for (const actor of [w.comm, w.viewer]) {
        const r = await sendVoucher(o.order, actor)
        expect(r.ok).toBe(false)
      }
      expect(meta.calls).toHaveLength(0)
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })
      expect(await cdisp(o.order)).toEqual([])
    })

    it('another account: switch OFF there, its orders are standard; it cannot touch ours and we cannot touch theirs', async () => {
      expect(await lg(foreignOrder.order)).toMatchObject({ packaging_mode: 'standard' })
      meta.impl = okMeta()
      const mine = await mk('iso')
      expect((await sendVoucher(mine.order, w.foreign, w.accForeign)).ok).toBe(false)
      expect((await sendVoucher(foreignOrder.order, w.logi, w.acc)).ok).toBe(false)
      expect(await lg(mine.order)).toMatchObject({ status: 'voucher_validated' })
      // the foreign account, even if it sends its own voucher, does not advance
      expect(await sendVoucher(foreignOrder.order, w.foreign, w.accForeign)).toMatchObject({ ok: true })
      expect(await lg(foreignOrder.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'standard' })
      const p = await panel(foreignOrder.order, w.foreign, w.accForeign)
      expect(p.ok && p.body.packaging_simplified).toBe(false)
    })

    it('an order assigned to another agency (manual tracking) is never direct, and the switch of ours does not apply to it', async () => {
      const contact = await mk('olva', { validate: false })
      const t = await w.admin.from('order_tracking_modes').insert({ account_id: w.acc, order_id: contact.order, tracking_mode: 'manual', manual_agency_name: 'Olva Courier', configured_by: w.owner.id })
      expect(t.error).toBeNull()
      const up = await w.admin.from('order_documents').select('id').eq('order_id', contact.order).eq('kind', 'voucher').single()
      expect((await reviewDocument(w.ctxOf(w.logi, w.acc), w.admin, (up.data as { id: string }).id, { action: 'validate', reviewedData: { dni: '12345678' } })).ok).toBe(true)
      expect(await lg(contact.order)).toMatchObject({ packaging_mode: 'standard' })
    })
  })

  describe('kill switch and database guards', () => {
    it('switch turned OFF after the row was created: the send does not advance and the panel returns to the previous UI; turning it ON again resumes', async () => {
      const o = await mk('kill')
      expect(await lg(o.order)).toMatchObject({ packaging_mode: 'voucher_direct' })
      const keep = (await w.admin.from('order_logistics_settings').select('shalom_voucher_direct_from').eq('account_id', w.acc).single()).data!.shalom_voucher_direct_from as string
      await setSwitch(null)
      let p = await panel(o.order)
      expect(p.ok && p.body.packaging_simplified).toBe(false)
      meta.impl = okMeta()
      expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', ready_via_voucher_dispatch_id: null })
      p = await panel(o.order)
      expect(p.ok && p.body.logistics.status).toBe('voucher_validated')
      // the previous control works for it
      expect(await startPackaging(w.ctxOf(w.logi, w.acc), w.admin, o.order)).toMatchObject({ ok: true, body: { status: 'packing' } })
      await setSwitch(keep)
    })

    it('the database refuses every shortcut: no ready without a sent voucher dispatch, immutable mode, no promotion of an old row, no tampering with the link', async () => {
      const o = await mk('guard')
      const ready = await w.admin.from('order_logistics').update({ status: 'ready_for_dispatch', version: 99 }).eq('order_id', o.order)
      expect(ready.error).not.toBeNull()
      const toStandard = await w.admin.from('order_logistics').update({ packaging_mode: 'standard', version: 99 }).eq('order_id', o.order)
      expect(toStandard.error).not.toBeNull()
      const promote = await w.admin.from('order_logistics').update({ packaging_mode: 'voucher_direct', version: 99 }).eq('order_id', oldLateValidated.order)
      expect(promote.error).not.toBeNull()
      // a FAILED dispatch cannot be used as the link
      meta.impl = async () => {
        throw new Error('(#132000) rejected')
      }
      await sendVoucher(o.order)
      const failed = (await cdisp(o.order))[0]
      expect(failed.status).toBe('failed')
      const viaFailed = await w.admin.from('order_logistics').update({ status: 'ready_for_dispatch', ready_via_voucher_dispatch_id: failed.id, version: 99 }).eq('order_id', o.order)
      expect(viaFailed.error).not.toBeNull()
      // nor the dispatch of ANOTHER order
      const other = (await cdisp(oldLateValidated.order))[0]
      const viaOther = await w.admin.from('order_logistics').update({ status: 'ready_for_dispatch', ready_via_voucher_dispatch_id: other.id, version: 99 }).eq('order_id', o.order)
      expect(viaOther.error).not.toBeNull()
      // a standard row never gets a link
      const std = await w.admin.from('order_logistics').update({ ready_via_voucher_dispatch_id: other.id, version: 99 }).eq('order_id', oldLateValidated.order)
      expect(std.error).not.toBeNull()
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'voucher_direct', ready_via_voucher_dispatch_id: null })
      meta.impl = okMeta()
    })

    it('a ready_for_dispatch row is final (previous rule kept) and a direct row cannot be moved back', async () => {
      const o = await mk('final')
      meta.impl = okMeta()
      await sendVoucher(o.order)
      const back = await w.admin.from('order_logistics').update({ status: 'packing', version: 99 }).eq('order_id', o.order)
      expect(back.error).not.toBeNull()
      expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch' })
    })

    it('a cancelled order does not advance (the send is recorded, the logistics state is untouched)', async () => {
      const o = await mk('cancel')
      const c = await w.admin.from('order_cancellations').insert({ account_id: w.acc, order_id: o.order, reason: 'qa', actor_user_id: w.owner.id, actor_name: 'QA' })
      expect(c.error).toBeNull()
      meta.impl = okMeta()
      await sendVoucher(o.order)
      expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated' })
    })
  })
})
