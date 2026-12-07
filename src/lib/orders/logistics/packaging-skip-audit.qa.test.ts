// @vitest-environment node
/**
 * SHALOM-PACK-SKIP-01 · audit of 2026-12-07. CHARACTERISATION: these tests pin down what the deployed code does TODAY at the edges, so that the
 * activation can be decided with facts. A test marked GAP describes behaviour that should change before activating. Synthetic data, Meta mocked,
 * local stack only (isolated template owner role + SHALOM-FIX-01 included in the migrations).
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
import { sendOrderCustomerTemplate } from '@/lib/orders/logistics/customer-templates'
import { startPackaging } from '@/lib/orders/logistics/packaging'
import { getOrderPanel } from '@/lib/orders/logistics/panel'
import { reviewDocument } from '@/lib/orders/logistics/review'
import { createWorld, QA_ENABLED, type QaActor, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

let w: QaWorld
let n = 0
const key = (p: string) => `${w.tag}-${p}-${(n += 1)}`
const URL_ = process.env.LOCAL_URL
const okMeta = (wamid = `wamid.${randomBytes(6).toString('hex')}`) => async () => ({ messageId: wamid })
const jpeg = (seed: string) => Uint8Array.from([0xff, 0xd8, 0xff, 0xe0, ...new TextEncoder().encode(`${seed}-${randomBytes(6).toString('hex')}`), 0xff, 0xd9])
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
const panel = (order: string, actor: QaActor = w.logi, acc = w.acc) => getOrderPanel(w.ctxOf(actor, acc), order)
const setSwitch = (from: string | null, acc = w.acc) => w.admin.from('order_logistics_settings').update({ shalom_voucher_direct_from: from }).eq('account_id', acc)

vi.setConfig({ testTimeout: 40_000, hookTimeout: 120_000 })

describe.skipIf(!QA_ENABLED)('SHALOM-PACK-SKIP-01 audit: edges of the simplified flow', () => {
  let keep = ''

  beforeAll(async () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = URL_
    process.env.SUPABASE_SERVICE_ROLE_KEY = process.env.LOCAL_SERVICE
    w = await createWorld()
    templateName = `${w.tag}_voucher`
    const must = (r: { error: unknown }) => {
      if (r.error) throw r.error
    }
    must(await w.admin.from('whatsapp_config').insert({ user_id: w.owner.id, account_id: w.acc, phone_number_id: `1${randomBytes(6).readUIntBE(0, 6)}`, waba_id: `2${randomBytes(6).readUIntBE(0, 6)}`, access_token: encrypt('qa-token-not-real'), status: 'connected' }))
    must(await w.admin.from('message_templates').insert({ user_id: w.owner.id, account_id: w.acc, name: templateName, category: 'Utility', language: 'es', header_type: 'image', body_text: 'Hola {{1}}, {{2}}, destino {{3}}', status: 'APPROVED' }))
    must(await w.admin.from('order_payment_settings').upsert({ account_id: w.acc, order_payments_enabled: true, balance_trusted_since: '2000-01-01T00:00:00Z' }))
    keep = new Date(Date.now() - 60_000).toISOString()
    must(await w.admin.from('order_logistics_settings').insert({ account_id: w.acc, voucher_customer_template_name: templateName, voucher_customer_template_language: 'es', shalom_voucher_direct_from: keep }))
    must(await w.admin.from('order_shipment_settings').upsert({ account_id: w.acc, shalom_tracking_enabled: true, shalom_auto_register_from_voucher: true }))
    meta.impl = okMeta()
  }, 180_000)

  afterAll(async () => {
    if (w) await w.dispose()
  }, 90_000)

  const guide = async (order: string) => (await w.admin.from('order_shipments').select('identifier_source, identifier_version, logistic_status, tracking_state').eq('order_id', order)).data

  it('full path: the guide is registered at validation, the confirmed voucher send makes it ready, and the tracking row is not touched by the send', async () => {
    const o = await mk('full')
    expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'voucher_direct' })
    const before = await guide(o.order)
    expect(before).toEqual([expect.objectContaining({ identifier_source: 'voucher_auto' })])
    meta.calls.length = 0
    expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
    expect(meta.calls).toHaveLength(1)
    expect(await lg(o.order)).toMatchObject({ status: 'ready_for_dispatch', packaging_started_at: null, evidence_document_id: null, completed_dispatch_id: null })
    expect(await guide(o.order)).toEqual(before)
  })

  it('GAP 1 · a new eligible order is NOT simplified until its voucher is validated (the packaging step and section are still shown)', async () => {
    const o = await mk('pre', { validate: false })
    expect(await lg(o.order)).toBeNull()
    const p = await panel(o.order)
    expect(p.ok && p.body.packaging_simplified).toBe(false)
  })

  it('GAP 2 · packaging can still be started on a simplified order: it never advances by itself and the section stays hidden', async () => {
    const o = await mk('started')
    expect(await startPackaging(w.ctxOf(w.logi, w.acc), w.admin, o.order)).toMatchObject({ ok: true, body: { status: 'packing' } })
    meta.impl = okMeta()
    expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
    expect(await lg(o.order)).toMatchObject({ status: 'packing', packaging_mode: 'voucher_direct' })
    const p = await panel(o.order)
    expect(p.ok && p.body.packaging_simplified).toBe(true)
  })

  it('GAP 3 · voucher sent while the switch was OFF: turning it ON again leaves the order validated, with no new send possible and the section hidden', async () => {
    const o = await mk('toggled')
    expect((await setSwitch(null)).error).toBeNull()
    meta.impl = okMeta()
    expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
    expect((await setSwitch(keep)).error).toBeNull()
    expect(await sendVoucher(o.order)).toMatchObject({ ok: false, error: 'already_sent' })
    expect(await lg(o.order)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'voucher_direct' })
    const p = await panel(o.order)
    expect(p.ok && p.body.packaging_simplified).toBe(true)
  })

  it('once ready by the voucher send, the voucher is frozen and packaging cannot be started', async () => {
    const o = await mk('frozen')
    meta.impl = okMeta()
    expect(await sendVoucher(o.order)).toMatchObject({ ok: true })
    const up = await uploadVoucher(w.ctxOf(w.logi, w.acc), w.admin, { fileName: 'v2.jpg', bytes: jpeg('v2'), orderId: o.order, batchId: null, requestKey: key('v2'), allowDuplicate: false })
    expect(up.ok).toBe(false)
    expect(await startPackaging(w.ctxOf(w.logi, w.acc), w.admin, o.order)).toMatchObject({ ok: false, error: 'already_ready' })
  })
})
