// @vitest-environment node
/**
 * WACRM-SHALOM-H1 · a validated voucher enters Shalom tracking by itself. The APPLICATION services (bulk upload, association, review, panel) and the real
 * poller against the REAL local stack with the FAKE provider and an injectable clock: no Shalom, no network, no WhatsApp, synthetic data only.
 * Skipped unless LOCAL_URL is set. LOCAL ONLY (see logistics/test-support/qa-env). The SQL half of the matrix is supabase/ci/shalom-auto-register-test.sql.
 */
import { randomUUID } from 'node:crypto'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

import { associateDocument } from '@/lib/orders/logistics/bulk'
import { uploadVoucher } from '@/lib/orders/logistics/documents'
import { startPackaging } from '@/lib/orders/logistics/packaging'
import { reviewDocument } from '@/lib/orders/logistics/review'
import { createWorld, pdfBytes, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { readShalomConfig } from '@/lib/orders/shalom/config'
import { runShalomTick } from '@/lib/orders/shalom/poller'
import { createFakeProvider, fakeResponse } from '@/lib/orders/shalom/providers'
import { correctShipment, getShipmentPanel } from '@/lib/orders/shalom/service'
import { acquireQaLock, releaseQaLock } from '@/lib/orders/shalom/test-support/qa-lock'
import { clearCredentialsBreaker } from '@/lib/orders/shalom/test-support/ready-order'
import type { ShalomTrackingProvider } from '@/lib/orders/shalom/types'

let w: QaWorld
let n = 0
let clockMs = Date.now() + 60_000
const now = () => new Date(clockMs)
const advance = (minutes: number) => { clockMs += minutes * 60_000 }
const scenarios = new Map<string, string>()
const CFG = readShalomConfig({
  SHALOM_CONFIG_JSON: JSON.stringify({ intervalMinutes: { at_origin: 10, in_transit: 10, at_destination: 60 }, backoffMinutes: [5, 10], attentionWindowHours: 24, timeoutMs: 2000, batchSize: 50, refreshMinIntervalSeconds: 300 }),
})
const sendMessage = vi.fn()
const fake = createFakeProvider((num) => scenarios.get(num) ?? 'origin')
const tick = (provider: ShalomTrackingProvider = fake) => runShalomTick(w.admin, { provider, cfg: CFG, now, sendMessage })
const mkNum = () => String(60_000_000 + Math.floor(Math.random() * 1_000_000) * 10 + (n += 1) % 10)
const ctx = () => w.ctxOf(w.logi, w.acc)

async function upload(orderId: string | null, seed: string, batchId: string | null = null) {
  const r = await uploadVoucher(ctx(), w.admin, { fileName: `${seed}.pdf`, bytes: pdfBytes(seed), orderId, batchId, requestKey: `${w.tag}-${seed}-${(n += 1)}`, allowDuplicate: false })
  if (!r.ok) throw new Error(`upload failed: ${r.status} ${r.error}`)
  const { data } = await w.admin.from('order_documents').select('storage_path').eq('id', r.body.document.id).single()
  w.track((data as { storage_path: string }).storage_path)
  return r.body.document.id
}
const validate = (doc: string, numero: string, codigo = 'qa01') => reviewDocument(ctx(), w.admin, doc, { action: 'validate', reviewedData: { dni: '12345678', shalom_number: numero, shalom_code: codigo } })
const shipment = async (order: string) => (await w.admin.from('order_shipments').select('*').eq('order_id', order).maybeSingle()).data as Record<string, unknown> | null
const logistics = async (order: string) => ((await w.admin.from('order_logistics').select('status').eq('order_id', order).single()).data as { status: string }).status
const eventTypes = async (order: string) => (((await w.admin.from('order_shipment_events').select('event_type').eq('order_id', order).order('created_at')).data ?? []) as Array<{ event_type: string }>).map((e) => e.event_type)
async function registered(label: string) {
  const order = await w.mkOrder(w.acc, `h1-${label}`)
  const doc = await upload(order, `h1-${label}`)
  const numero = mkNum()
  expect(await validate(doc, numero)).toMatchObject({ ok: true, body: { status: 'validated', changed: true } })
  return { order, doc, numero }
}

vi.setConfig({ testTimeout: 60_000, hookTimeout: 570_000 })

describe.skipIf(!QA_ENABLED)('WACRM-SHALOM-H1 · validated voucher → tracking (application services + poller, fake provider)', () => {
  beforeAll(async () => {
    await acquireQaLock()
    w = await createWorld()
    const { error } = await w.admin.from('order_shipment_settings').upsert({ account_id: w.acc, shalom_tracking_enabled: true, shalom_auto_register_from_voucher: true })
    if (error) throw error
  }, 570_000)
  afterAll(async () => {
    if (w) await w.dispose()
    if (w) await clearCredentialsBreaker(w)
    releaseQaLock()
  }, 90_000)

  it('historical reconciliation suppresses an already-arrived episode, while later arrivals still notify', async () => {
    const settings = async (patch: Record<string, unknown>) => {
      const r = await w.admin.from('order_shipment_settings').update(patch).eq('account_id', w.acc)
      expect(r.error).toBeNull()
    }
    await settings({ shalom_auto_register_from_voucher: false, destination_customer_message_enabled: true,
      arrival_message_template_name: 'qa_arrival', arrival_message_template_language: 'es', arrival_message_template_params: [],
      customer_message_template_name: 'qa_day15', customer_message_template_language: 'es', customer_message_template_params: [] })
    const makeHistorical = async (label: string) => {
      const order = await w.mkOrder(w.acc, `silent-${label}`)
      const doc = await upload(order, `silent-${label}`)
      expect((await validate(doc, mkNum())).ok).toBe(true)
      expect(await shipment(order)).toBeNull()
      return order
    }
    const alreadyArrived = await makeHistorical('arrived')
    const inTransit = await makeHistorical('transit')
    const held = await makeHistorical('held')
    await settings({ shalom_auto_register_from_voucher: true })
    const t = new Date(clockMs + 60_000).toISOString()
    const denied = await w.admin.rpc('reconcile_shalom_historical_selected', { p_account: w.acc, p_actor: w.logi.id, p_orders: [alreadyArrived], p_apply: true, p_now: t })
    expect(denied.error?.code).toBe('42501')
    const dry = await w.admin.rpc('reconcile_shalom_historical_selected', { p_account: w.acc, p_actor: w.sup.id, p_orders: [alreadyArrived], p_apply: false, p_now: t })
    expect(dry.data).toMatchObject({ ok: true, applied: false })
    expect(await shipment(alreadyArrived)).toBeNull()
    const rec = await w.admin.rpc('reconcile_shalom_historical_selected', { p_account: w.acc, p_actor: w.sup.id, p_orders: [alreadyArrived, inTransit], p_apply: true, p_now: t })
    expect(rec.error).toBeNull()
    expect(rec.data).toMatchObject({ ok: true })
    expect(await shipment(held)).toBeNull()
    const again = await w.admin.rpc('reconcile_shalom_historical_selected', { p_account: w.acc, p_actor: w.sup.id, p_orders: [alreadyArrived], p_apply: true, p_now: t })
    expect(again.data).toMatchObject({ ok: true, items: [{ order_id: alreadyArrived, outcome: 'already_tracked' }] })
    expect(await shipment(alreadyArrived)).toMatchObject({ historical_first_status_pending: true })
    expect(await shipment(inTransit)).toMatchObject({ historical_first_status_pending: true })
    const poll = async (order: string, status: string, offset: number, destination: string | null = null) => {
      const time = new Date(clockMs + offset * 60_000).toISOString()
      const claimed = await w.admin.rpc('claim_shipment_polls', { p_order: order, p_limit: 1, p_lease_seconds: 600, p_now: time })
      expect(claimed.error).toBeNull()
      const c = claimed.data[0]
      expect(c).toBeTruthy()
      const applied = await w.admin.rpc('apply_shipment_poll', { p_account: w.acc, p_order: order, p_claim_token: c.claim_token,
        p_identifier_version: c.identifier_version, p_started_at: time, p_finished_at: time, p_trigger: 'cron', p_outcome: 'ok', p_http_status: 200,
        p_latency_ms: 1, p_normalized: status, p_raw_summary: {}, p_raw_hash: `hash-${status}`, p_destination_at: destination,
        p_next_poll_at: new Date(clockMs + (offset + 1) * 60_000).toISOString(), p_attention: false, p_error_code: null, p_now: time })
      expect(applied.error).toBeNull()
      expect(applied.data).toMatchObject({ applied: true })
    }
    const messages = async (order: string) => ((await w.admin.from('order_shipment_messages').select('kind').eq('order_id', order)).data ?? [])
    await poll(alreadyArrived, 'at_destination', 2, new Date(clockMs - 20 * 86400_000).toISOString())
    expect(await shipment(alreadyArrived)).toMatchObject({ logistic_status: 'at_destination', historical_first_status_pending: false, historical_silent_episode: 1 })
    expect(await messages(alreadyArrived)).toEqual([])
    const day15 = await w.admin.rpc('evaluate_pickup_day15', { p_now: new Date(clockMs + 3 * 60_000).toISOString(), p_days: 15 })
    expect(day15.error).toBeNull()
    expect(await messages(alreadyArrived)).toEqual([])
    expect(await eventTypes(alreadyArrived)).toContain('destination_customer_message_skipped')
    await poll(inTransit, 'in_transit', 2)
    expect(await shipment(inTransit)).toMatchObject({ historical_first_status_pending: false, historical_silent_episode: null })
    await poll(inTransit, 'at_destination', 4)
    expect(await messages(inTransit)).toContainEqual({ kind: 'destination_arrival_customer' })
    await settings({ destination_customer_message_enabled: false })
  })

  it('QA01 / QA03: validating through the review service registers the guide; the panel shows it; no operator step, no provider call', async () => {
    const { order, doc, numero } = await registered('panel')
    expect(await shipment(order)).toMatchObject({ tracking_number: numero, tracking_code: 'QA01', identifier_source: 'voucher_auto', tracking_state: 'active', logistic_status: null, last_polled_at: null })
    expect(await validate(doc, numero)).toMatchObject({ ok: true, body: { changed: false } })
    expect(await eventTypes(order)).toEqual(['shipment_registered'])
    expect(await getShipmentPanel(ctx(), order, false)).toMatchObject({ ok: true, body: { shipment: { tracking_number: numero } } })
  })

  it('QA13 / QA21: bulk upload → later association → validation registers every voucher', async () => {
    const batch = randomUUID()
    const made: Array<{ order: string; doc: string; numero: string }> = []
    for (const label of ['bulk1', 'bulk2', 'bulk3']) made.push({ order: await w.mkOrder(w.acc, `h1-${label}`), doc: await upload(null, `h1-${label}`, batch), numero: mkNum() })
    for (const m of made) {
      expect(await associateDocument(ctx(), w.admin, m.doc, m.order)).toMatchObject({ ok: true })
      expect(await shipment(m.order)).toBeNull()
    }
    const results = await Promise.all(made.map((m) => validate(m.doc, m.numero)))
    expect(results.map((r) => r.ok)).toEqual([true, true, true])
    for (const m of made) expect(await shipment(m.order)).toMatchObject({ tracking_number: m.numero, identifier_source: 'voucher_auto' })
  })

  it('QA16 / QA17: the scheduled tick updates an order in packing by the existing rules; repeated ticks create no duplicate events or messages', async () => {
    const { order, doc, numero } = await registered('tick')
    expect(await startPackaging(ctx(), w.admin, order)).toMatchObject({ ok: true })
    advance(1)
    await tick()
    expect(await shipment(order)).toMatchObject({ logistic_status: 'at_origin', tracking_state: 'active' })
    scenarios.set(numero, `destination@${now().toISOString()}`)
    advance(11)
    await tick()
    advance(61)
    await tick()
    advance(61)
    await tick()
    expect(await validate(doc, numero)).toMatchObject({ ok: true, body: { changed: false } })
    expect(await shipment(order)).toMatchObject({ logistic_status: 'at_destination', destination_episode: 1 })
    expect(await logistics(order)).toBe('packing') // the carrier state never moves the packaging axis
    const events = await eventTypes(order)
    for (const type of new Set(events.filter((t) => t !== 'status_changed'))) expect(events.filter((t) => t === type), type).toHaveLength(1)
    expect(events.filter((t) => t === 'status_changed')).toHaveLength(2)
    const messages = ((await w.admin.from('order_shipment_messages').select('kind, destination_episode').eq('order_id', order)).data ?? []) as Array<{ kind: string; destination_episode: number }>
    expect(new Set(messages.map((m) => `${m.kind}:${m.destination_episode}`)).size).toBe(messages.length)
    expect(sendMessage).not.toHaveBeenCalled()
  })

  it('OBS02 / OBS03: the panel explains a pending voucher; the manual correction cannot take a guide that belongs to another order', async () => {
    const incomplete = await w.mkOrder(w.acc, 'h1-pending')
    const doc = await upload(incomplete, 'h1-pending')
    expect(await reviewDocument(ctx(), w.admin, doc, { action: 'validate', reviewedData: { dni: '12345678' } })).toMatchObject({ ok: true })
    expect(await getShipmentPanel(ctx(), incomplete, false)).toMatchObject({ ok: true, body: { shipment: null, voucher_pending: 'identifiers_missing' } })
    const first = await registered('dup-a')
    const second = await registered('dup-b')
    expect(await correctShipment(ctx(), w.admin, second.order, { numero: first.numero, codigo: 'QA01', expectedVersion: 1 })).toMatchObject({ ok: false, status: 409, error: 'guide_in_use' })
    expect(await shipment(second.order)).toMatchObject({ tracking_number: second.numero, identifier_version: 1 })
    expect(await getShipmentPanel(ctx(), first.order, false)).toMatchObject({ ok: true, body: { voucher_pending: null, shipment: { suspended_at: null } } })
  })

  it('QA05 / QA22: the guide is corrected by a new voucher WHILE the old one is being queried: the late answer is ignored', async () => {
    const { order, numero } = await registered('late')
    const corrected = mkNum()
    const replacement = await upload(order, 'h1-late-2')
    let swapped = false
    const racing: ShalomTrackingProvider = {
      name: 'fake',
      async fetchTracking(query) {
        if (query.numero === numero && !swapped) {
          swapped = true
          expect(await validate(replacement, corrected)).toMatchObject({ ok: true })
          return fakeResponse('delivered', query.numero)
        }
        return fakeResponse('origin', query.numero)
      },
    }
    advance(1)
    await tick(racing)
    expect(swapped).toBe(true)
    expect(await shipment(order)).toMatchObject({ tracking_number: corrected, identifier_version: 2, identifier_source: 'voucher_auto', logistic_status: null, tracking_state: 'active' })
    expect(await eventTypes(order)).not.toContain('delivered')
    advance(1)
    await tick(racing)
    expect(await shipment(order)).toMatchObject({ logistic_status: 'at_origin', identifier_version: 2 })
  })
})
