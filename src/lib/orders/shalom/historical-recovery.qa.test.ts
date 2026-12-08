// @vitest-environment node
/**
 * Recovery of historical Shalom guides in supervised batches, with the real poller and the FAKE provider on a disposable local stack.
 * Synthetic data only: no Shalom, no WhatsApp, no production. Skipped unless LOCAL_URL is set.
 */
import { execFileSync } from 'node:child_process'

import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

import { uploadVoucher } from '@/lib/orders/logistics/documents'
import { reviewDocument } from '@/lib/orders/logistics/review'
import { enablePayments } from '@/lib/orders/payments/test-support/payments-ops'
import { createWorld, pdfBytes, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { readShalomConfig } from '@/lib/orders/shalom/config'
import { runShalomTick } from '@/lib/orders/shalom/poller'
import { createFakeProvider } from '@/lib/orders/shalom/providers'
import { acquireQaLock, releaseQaLock } from '@/lib/orders/shalom/test-support/qa-lock'
import { clearCredentialsBreaker } from '@/lib/orders/shalom/test-support/ready-order'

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
const tick = () => runShalomTick(w.admin, { provider: fake, cfg: CFG, now, sendMessage })
const mkNum = () => String(70_000_000 + Math.floor(Math.random() * 1_000_000) * 10 + (n += 1) % 10)

async function settings(patch: Record<string, unknown>) {
  const { error } = await w.admin.from('order_shipment_settings').update(patch).eq('account_id', w.acc)
  if (error) throw error
}
async function validated(label: string, numero = mkNum(), fields: Record<string, unknown> = {}) {
  const order = await w.mkOrder(w.acc, `rec-${label}`, fields)
  const up = await uploadVoucher(w.ctxOf(w.logi, w.acc), w.admin, { fileName: `${label}.pdf`, bytes: pdfBytes(`rec-${label}`), orderId: order, batchId: null, requestKey: `${w.tag}-rec-${label}`, allowDuplicate: false })
  if (!up.ok) throw new Error(`upload failed: ${up.error}`)
  const { data } = await w.admin.from('order_documents').select('storage_path').eq('id', up.body.document.id).single()
  w.track((data as { storage_path: string }).storage_path)
  const v = await reviewDocument(w.ctxOf(w.logi, w.acc), w.admin, up.body.document.id, { action: 'validate', reviewedData: { dni: '12345678', shalom_number: numero, shalom_code: 'qa01' } })
  if (!v.ok) throw new Error('validate failed')
  return { order, numero }
}
async function conversation(label: string) {
  const contact = await w.admin.from('contacts').insert({ user_id: w.owner.id, account_id: w.acc, phone: `51900${Math.floor(100000 + Math.random() * 899999)}`, name: `QA ${label}` }).select('id').single()
  if (contact.error) throw contact.error
  const conv = await w.admin.from('conversations').insert({ user_id: w.owner.id, account_id: w.acc, contact_id: contact.data.id }).select('id').single()
  if (conv.error) throw conv.error
  const routing = await w.admin.from('conversation_routing').insert({ conversation_id: conv.data.id, account_id: w.acc, stage: 'logistics', version: 1 })
  if (routing.error) throw routing.error
  return { conversation_id: conv.data.id as string, contact_id: contact.data.id as string }
}
const shipment = async (order: string) => (await w.admin.from('order_shipments').select('*').eq('order_id', order).maybeSingle()).data as Record<string, unknown> | null
const messages = async (order: string) => (((await w.admin.from('order_shipment_messages').select('kind').eq('order_id', order)).data ?? []) as Array<{ kind: string }>).map((m) => m.kind)
async function reconcile(orders: string[], apply: boolean) {
  const r = await w.admin.rpc('reconcile_shalom_historical_selected', { p_account: w.acc, p_actor: w.sup.id, p_orders: orders, p_apply: apply, p_now: now().toISOString() })
  return { error: r.error, items: ((r.data as { items?: Array<{ order_id: string; outcome: string }> } | null)?.items ?? []) }
}
const outcomes = async (orders: string[], apply: boolean) => {
  const r = await reconcile(orders, apply)
  expect(r.error).toBeNull()
  return orders.map((o) => r.items.find((i) => i.order_id === o)?.outcome)
}

vi.setConfig({ testTimeout: 90_000, hookTimeout: 570_000 })

describe.skipIf(!QA_ENABLED)('Shalom historical recovery: batches of five, silent first destination, nothing else touched', () => {
  const batch: Array<{ order: string; numero: string }> = []
  let outside: { order: string; numero: string }
  let working: { order: string; numero: string }

  beforeAll(async () => {
    await acquireQaLock()
    w = await createWorld()
    const { error } = await w.admin.from('order_shipment_settings').upsert({ account_id: w.acc, shalom_tracking_enabled: true, shalom_auto_register_from_voucher: false })
    if (error) throw error
    await settings({ destination_customer_message_enabled: true,
      arrival_message_template_name: 'qa_arrival', arrival_message_template_language: 'es', arrival_message_template_params: [],
      customer_message_template_name: 'qa_day15', customer_message_template_language: 'es', customer_message_template_params: [] })
    for (const label of ['delivered', 'destination', 'notfound', 'origin', 'transit']) batch.push(await validated(label))
    outside = await validated('outside')
    await settings({ shalom_auto_register_from_voucher: true })
    working = await validated('working')
  }, 570_000)
  afterAll(async () => {
    if (w) await w.dispose()
    if (w) await clearCredentialsBreaker(w)
    releaseQaLock()
  }, 90_000)

  it('refuses more than five or repeated orders, and the preview writes nothing', async () => {
    const ids = batch.map((b) => b.order)
    expect((await reconcile([...ids, outside.order], true)).error?.code).toBe('22023')
    expect((await reconcile([ids[0], ids[0]], true)).error?.code).toBe('22023')
    expect(await outcomes(ids, false)).toEqual(ids.map(() => 'eligible_register'))
    for (const id of ids) expect(await shipment(id)).toBeNull()
  })

  it('registers exactly the listed orders and leaves a working guide and the other orders as they were', async () => {
    const before = await shipment(working.order)
    expect(before).toMatchObject({ historical_first_status_pending: false })
    const ids = batch.map((b) => b.order)
    expect(await outcomes(ids, true)).toEqual(ids.map(() => 'registered'))
    for (const id of ids) {
      expect(await shipment(id)).toMatchObject({ identifier_source: 'voucher_auto', historical_first_status_pending: true, logistic_status: null })
      expect(await messages(id)).toEqual([])
    }
    expect(await shipment(outside.order)).toBeNull()
    expect(await shipment(working.order)).toEqual(before)
    expect(await outcomes(ids, true)).toEqual(ids.map(() => 'already_tracked'))
  })

  it('first answers delivered / old destination / not found send nothing; only a later real arrival notifies', async () => {
    const [delivered, destination, notfound, origin, transit] = batch
    const old = new Date(clockMs - 20 * 86_400_000).toISOString()
    scenarios.set(delivered.numero, 'delivered')
    scenarios.set(destination.numero, `destination@${old}`)
    scenarios.set(notfound.numero, 'not_found')
    scenarios.set(origin.numero, 'origin')
    scenarios.set(transit.numero, 'transit')
    advance(1)
    await tick()
    expect(await shipment(delivered.order)).toMatchObject({ tracking_state: 'delivered' })
    expect(await shipment(destination.order)).toMatchObject({ logistic_status: 'at_destination', historical_silent_episode: 1 })
    for (const b of batch) expect(await messages(b.order)).toEqual([])

    scenarios.set(notfound.numero, `destination@${old}`)
    scenarios.set(origin.numero, 'destination')
    scenarios.set(transit.numero, 'destination')
    advance(61)
    await tick()
    advance(61)
    await tick()
    expect(await messages(delivered.order)).toEqual([])
    expect(await messages(destination.order)).toEqual([])
    expect(await shipment(notfound.order)).toMatchObject({ logistic_status: 'at_destination', historical_silent_episode: 1 })
    expect(await messages(notfound.order)).toEqual([])
    expect(await messages(origin.order)).toEqual(['destination_arrival_customer'])
    expect(await messages(transit.order)).toEqual(['destination_arrival_customer'])
  })

  it('does not register a repeated guide or a cancelled order', async () => {
    await settings({ shalom_auto_register_from_voucher: false })
    const numero = mkNum()
    const a = await validated('dup-a', numero)
    const b = await validated('dup-b', numero)
    const cancelled = await validated('cancelled')
    await enablePayments(w, w.acc) // cancelling goes through the payments actor check
    const c = await w.admin.rpc('cancel_order_confirmation', { p_account: w.acc, p_actor: w.sup.id, p_order: cancelled.order, p_reason: 'cliente desistio', p_ack_paid: true, p_now: now().toISOString() })
    expect(c.error).toBeNull()
    await settings({ shalom_auto_register_from_voucher: true })
    expect(await outcomes([a.order, b.order, cancelled.order], true)).toEqual(['guide_in_use', 'guide_in_use', 'cancelled'])
    for (const x of [a, b, cancelled]) expect(await shipment(x.order)).toBeNull()
  })

  it('does not recover an administratively closed order, alone or mixed into a batch', async () => {
    await settings({ shalom_auto_register_from_voucher: false })
    const closed = await validated('closed', mkNum(), await conversation('closed'))
    const open = await validated('open')
    const r = await w.admin.rpc('close_order_administratively', { p_account: w.acc, p_actor: w.logi.id, p_order: closed.order })
    expect(r.data).toMatchObject({ ok: true })
    await settings({ shalom_auto_register_from_voucher: true })
    expect(await outcomes([closed.order, open.order], false)).toEqual(['admin_closed', 'eligible_register'])
    expect(await outcomes([closed.order, open.order], true)).toEqual(['admin_closed', 'registered'])
    expect(await shipment(closed.order)).toBeNull()
    expect(((await w.admin.from('order_shipment_events').select('id').eq('order_id', closed.order)).data ?? [])).toEqual([])
  })

  it.skipIf(!process.env.DB)('the operator script registers a whole batch or nothing', async () => {
    const apply = (orders: string[]) => execFileSync('psql', [process.env.DB!, '-X', '-v', `account=${w.acc}`, '-v', `actor=${w.sup.id}`, '-v', `orders=${orders.join(',')}`, '-f', 'scripts/ops/shalom-historical/apply-batch.sql'], { stdio: 'pipe' }).toString()
    await settings({ shalom_auto_register_from_voucher: false })
    const good = await validated('script-good')
    const closed = await validated('script-closed', mkNum(), await conversation('script-closed'))
    const other = await validated('script-other')
    expect((await w.admin.rpc('close_order_administratively', { p_account: w.acc, p_actor: w.logi.id, p_order: closed.order })).data).toMatchObject({ ok: true })
    await settings({ shalom_auto_register_from_voucher: true })
    expect(() => apply([good.order, closed.order])).toThrow(/batch_aborted_before_writing.*admin_closed/)
    expect(() => apply([good.order, batch[0].order])).toThrow(/batch_aborted_before_writing/)
    expect(await shipment(good.order)).toBeNull()
    apply([good.order, other.order])
    for (const x of [good, other]) expect(await shipment(x.order)).toMatchObject({ historical_first_status_pending: true })
    expect(await shipment(closed.order)).toBeNull()
  })

  it('rollback: stopping a recovered guide ends its polling and it cannot be registered again', async () => {
    expect(await outcomes([outside.order], true)).toEqual(['registered'])
    const stop = await w.admin.rpc('stop_order_shipment', { p_account: w.acc, p_actor: w.sup.id, p_order: outside.order, p_reason: 'recovery_rollback', p_now: now().toISOString() })
    expect(stop.data).toMatchObject({ ok: true, changed: true })
    scenarios.set(outside.numero, 'destination')
    advance(61)
    await tick()
    expect(await shipment(outside.order)).toMatchObject({ tracking_state: 'stopped', logistic_status: null, next_poll_at: null, last_polled_at: null })
    expect(await messages(outside.order)).toEqual([])
    expect(await outcomes([outside.order], true)).toEqual(['tracking_closed'])
  })
})
