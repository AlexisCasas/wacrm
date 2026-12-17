// @vitest-environment node
/**
 * LOGISTICS-CLOSE-01 (Mejora 4) · REAL local stack (disposable Supabase). Synthetic data only; no WhatsApp transport is involved at all (the closure sends nothing:
 * the tests assert that no message row is created). Covers: voucher gate, permissions, administrative closure != delivery, idempotency / concurrency,
 * routing back to Comercial, the "Finalizado" filter and Inbox state, other open orders of the chat, cancelled / delivered orders, history preservation and
 * that real delivery logic (order_ui_status, order_finalizations, order_manual_deliveries, shipments) is untouched. Skipped unless LOCAL_URL is set.
 */
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

import { uploadVoucher } from '@/lib/orders/logistics/documents'
import { reviewDocument } from '@/lib/orders/logistics/review'
import { createWorld, pdfBytes, QA_ENABLED, type QaActor, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { enablePayments } from '@/lib/orders/payments/test-support/payments-ops'

let w: QaWorld
let n = 0
const key = (p: string) => `${w.tag}-${p}-${(n += 1)}`
vi.setConfig({ testTimeout: 30_000, hookTimeout: 120_000 })

interface Prepared { order: string; conv: string }

async function conversation(label: string): Promise<string> {
  const { data: contact } = await w.admin.from('contacts').insert({ user_id: w.owner.id, account_id: w.acc, phone: `51900${Math.floor(100000 + Math.random() * 899999)}`, name: `QA ${label}` }).select('id').single()
  const { data: conv } = await w.admin.from('conversations').insert({ user_id: w.owner.id, account_id: w.acc, contact_id: (contact as { id: string }).id }).select('id').single()
  const id = (conv as { id: string }).id
  const r = await w.admin.from('conversation_routing').insert({ conversation_id: id, account_id: w.acc, stage: 'logistics', version: 1 })
  if (r.error) throw r.error
  return id
}

/** An order of `conv` whose voucher is uploaded, and validated when `validate` is true. */
async function order(label: string, conv: string, validate = true): Promise<string> {
  const { data: cv } = await w.admin.from('conversations').select('contact_id').eq('id', conv).single()
  const id = await w.mkOrder(w.acc, key(label), { conversation_id: conv, contact_id: (cv as { contact_id: string }).contact_id, customer_name: 'Cliente Prueba', product: 'Producto Uno' })
  const up = await uploadVoucher(w.ctxOf(w.logi, w.acc), w.admin, { fileName: `${label}.pdf`, bytes: pdfBytes(label), orderId: id, batchId: null, requestKey: key(label), allowDuplicate: false })
  if (!up.ok) throw new Error(`voucher upload failed: ${up.error}`)
  const { data: row } = await w.admin.from('order_documents').select('storage_path').eq('id', up.body.document.id).single()
  w.track((row as { storage_path: string }).storage_path)
  if (validate) {
    const v = await reviewDocument(w.ctxOf(w.logi, w.acc), w.admin, up.body.document.id, { action: 'validate', reviewedData: { dni: '12345678' } })
    if (!v.ok) throw new Error('validate failed')
  }
  return id
}

const close = (o: string, actor: QaActor = w.logi, acc = w.acc) => w.admin.rpc('close_order_administratively', { p_account: acc, p_actor: actor.id, p_order: o })
const eligibility = (o: string, actor: QaActor = w.logi, acc = w.acc) => w.admin.rpc('order_admin_close_eligibility', { p_account: acc, p_actor: actor.id, p_order: o })
const stage = async (conv: string) => ((await w.admin.from('conversation_routing').select('stage').eq('conversation_id', conv).single()).data as { stage: string }).stage
const uiStates = async (o: string) => ((await w.logi.client.rpc('order_ui_states', { p_account_id: w.acc, p_order_ids: [o] })).data as Array<{ ui_status: string }>)?.[0]?.ui_status
const inFilter = async (state: string, o: string) => {
  const { data, error } = await w.logi.client.rpc('confirmed_orders_by_ui_status', { p_account_id: w.acc, p_status: state })
  if (error) throw error
  return (data as Array<{ id: string }>).some((r) => r.id === o)
}
const count = async (table: string, col: string, v: string) => (await w.admin.from(table).select('*', { count: 'exact', head: true }).eq(col, v)).count ?? 0

describe.skipIf(!QA_ENABLED)('Administrative closure of an order from the Inbox Logistica tab (real local stack)', () => {
  beforeAll(async () => { w = await createWorld() }, 120_000)
  afterAll(async () => { if (w) await w.dispose() }, 120_000)

  it('FIN-FIX-03: closes without a voucher (none, or not validated): eligible, audited, finances and deliveries untouched', async () => {
    const conv = await conversation('gate')
    const none = await w.mkOrder(w.acc, key('none'), { conversation_id: conv })
    expect((await eligibility(none)).data).toMatchObject({ can_close: true, reason: null, voucher_validated: false, closed: false })
    const pending = await order('pending', conv, false)
    expect((await eligibility(pending)).data).toMatchObject({ can_close: true, reason: null, voucher_validated: false })
    const snap = async (o: string) => JSON.stringify([
      await count('order_payments', 'order_id', o), await count('order_manual_deliveries', 'order_id', o), await count('order_finalizations', 'order_id', o),
      await count('order_shipments', 'order_id', o), await count('order_documents', 'order_id', o),
      (await w.admin.from('order_financials').select('*').eq('order_id', o)).data,
      (await w.admin.from('order_documents').select('id,status').eq('order_id', o)).data,
    ])
    const before = await snap(none)
    const beforePending = await snap(pending)
    expect((await close(none)).data).toMatchObject({ ok: true, changed: true })
    expect(await snap(none)).toBe(before)
    const row = (await w.admin.from('order_admin_closures').select('closed_by,conversation_id').eq('order_id', none).single()).data
    expect(row).toMatchObject({ closed_by: w.logi.id, conversation_id: conv })
    expect(await uiStates(none)).toBe('finalized')
    // the other open order of the chat (voucher uploaded, NOT validated) keeps the chat in Logistica and can be closed as well; its document stays pending
    expect(await stage(conv)).toBe('logistics')
    expect((await close(pending, w.sup)).data).toMatchObject({ ok: true, changed: true, routing: 'returned' })
    expect(await snap(pending)).toBe(beforePending)
    expect(await stage(conv)).toBe('commercial')
    expect(await count('order_admin_closures', 'account_id', w.acc)).toBe(2)
    // still guarded: Comercial may not
    const other = await w.mkOrder(w.acc, key('comm'), { conversation_id: await conversation('gate2') })
    expect((await close(other, w.comm)).error?.code).toBe('42501')
    expect(await count('order_admin_closures', 'order_id', other)).toBe(0)
  })

  it('closes a validated order once: closure row + conversation back to Comercial in one step, "Finalizado" everywhere, nothing sent', async () => {
    const conv = await conversation('ok')
    const o = await order('ok', conv)
    expect(await uiStates(o)).not.toBe('finalized')
    expect(await inFilter('finalized', o)).toBe(false)
    const vouchersBefore = await count('order_documents', 'order_id', o)
    const messagesBefore = await count('messages', 'conversation_id', conv)
    const res = await close(o)
    expect(res.data).toMatchObject({ ok: true, changed: true, routing: 'returned' })
    const row = (await w.admin.from('order_admin_closures').select('*').eq('order_id', o).single()).data as Record<string, unknown>
    expect(row).toMatchObject({ closed_by: w.logi.id, conversation_id: conv, routing_result: 'returned' })
    expect(await stage(conv)).toBe('commercial')
    const ev = (await w.admin.from('conversation_routing_events').select('from_stage,to_stage,reason,actor_user_id,order_id').eq('conversation_id', conv).eq('reason', 'order_admin_closed')).data
    expect(ev).toEqual([{ from_stage: 'logistics', to_stage: 'commercial', reason: 'order_admin_closed', actor_user_id: w.logi.id, order_id: o }])
    // the "Finalizado" filter, the list label and the Inbox state
    expect(await uiStates(o)).toBe('finalized')
    expect(await inFilter('finalized', o)).toBe(true)
    expect(await inFilter('processed', o)).toBe(false)
    const inbox = (await w.sup.client.rpc('inbox_conversation_order_states', { p_account_id: w.acc, p_conversation_ids: [conv] })).data as Array<{ ui_status: string }>
    expect(inbox[0].ui_status).toBe('finalized')
    // history preserved, nothing sent, NOT a delivery
    expect(await count('order_documents', 'order_id', o)).toBe(vouchersBefore)
    expect(await count('messages', 'conversation_id', conv)).toBe(messagesBefore)
    expect(await count('order_finalizations', 'order_id', o)).toBe(0)
    expect(await count('order_manual_deliveries', 'order_id', o)).toBe(0)
    expect(await count('order_shipments', 'order_id', o)).toBe(0)
    const { data: logi } = await w.admin.from('order_logistics').select('status').eq('order_id', o).single()
    expect((logi as { status: string }).status).toBe('voucher_validated')
  })

  it('the pure delivery mapping is untouched: only a real delivered shipment means physical delivery', async () => {
    const f = async (a: string, b: string | null, c: string | null) => (await w.admin.rpc('order_ui_status', { p_logistics_status: a, p_shipment_logistic_status: b, p_shipment_tracking_state: c, p_shipment_error_kind: null, p_shipment_error_code: null })).data
    expect(await f('voucher_validated', null, null)).toBe('processed')
    expect(await f('voucher_validated', 'in_transit', 'active')).toBe('in_transit')
    expect(await f('packing', 'delivered', 'delivered')).toBe('finalized')
  })

  it('a new customer message after the return is attendable from Comercial, not from Logistica', async () => {
    const conv = await conversation('msg')
    const o = await order('msg', conv)
    expect((await close(o)).data).toMatchObject({ ok: true })
    const ins = await w.admin.from('messages').insert({ conversation_id: conv, sender_type: 'customer', content_type: 'text', content_text: 'hola de nuevo', message_id: `wamid.QA${n}` })
    expect(ins.error).toBeNull()
    expect(await stage(conv)).toBe('commercial')
    const access = async (a: QaActor) => (await a.client.rpc('conversation_operational_access', { p_account_id: w.acc, p_conversation_id: conv })).data
    expect(await access(w.comm)).toBe(true)
    expect(await access(w.logi)).toBe(false)
    expect(await access(w.sup)).toBe(true)
  })

  it('idempotent, also under double click / concurrency: one closure, one routing event', async () => {
    const conv = await conversation('race')
    const o = await order('race', conv)
    const results = await Promise.all(Array.from({ length: 6 }, () => close(o)))
    expect(results.every((r) => (r.data as { ok: boolean }).ok)).toBe(true)
    expect(results.filter((r) => (r.data as { changed: boolean }).changed)).toHaveLength(1)
    expect(await count('order_admin_closures', 'order_id', o)).toBe(1)
    const ev = await w.admin.from('conversation_routing_events').select('id').eq('conversation_id', conv).eq('reason', 'order_admin_closed')
    expect(ev.data).toHaveLength(1)
    expect((await close(o)).data).toMatchObject({ ok: true, changed: false })
    const version = ((await w.admin.from('conversation_routing').select('version').eq('conversation_id', conv).single()).data as { version: number }).version
    expect((await close(o)).data).toMatchObject({ changed: false })
    expect(((await w.admin.from('conversation_routing').select('version').eq('conversation_id', conv).single()).data as { version: number }).version).toBe(version)
  })

  it('Logistica and Supervisor may; Comercial, viewers, owners without area and another account may not', async () => {
    const conv = await conversation('perm')
    const o = await order('perm', conv)
    for (const a of [w.comm, w.viewer, w.owner]) expect((await close(o, a)).error?.code, a.email).toBe('42501')
    expect((await close(o, w.foreign)).error?.code).toBe('42501')
    expect((await close(o, w.foreign, w.accForeign)).error?.code).toBe('42501')
    expect(await count('order_admin_closures', 'order_id', o)).toBe(0)
    expect(await stage(conv)).toBe('logistics')
    expect((await close(o, w.sup)).data).toMatchObject({ ok: true, changed: true })
    expect(((await w.admin.from('order_admin_closures').select('closed_by').eq('order_id', o).single()).data as { closed_by: string }).closed_by).toBe(w.sup.id)
  })

  it('another open order of the same chat keeps the conversation in Logistica until it is closed too', async () => {
    const conv = await conversation('multi')
    const a = await order('multi-a', conv)
    const b = await order('multi-b', conv)
    expect((await close(a)).data).toMatchObject({ ok: true, changed: true, routing: 'kept_other_orders' })
    expect(await stage(conv)).toBe('logistics')
    expect(await uiStates(a)).toBe('finalized')
    expect((await close(b)).data).toMatchObject({ ok: true, changed: true, routing: 'returned' })
    expect(await stage(conv)).toBe('commercial')
  })

  it('closes a list-excluded order with a non-found Shalom guide; retains exclusion, finances and evidence', async () => {
    await enablePayments(w, w.acc)
    const conv = await conversation('excluded')
    const o = await order('excluded', conv)
    const exclusion = await w.admin.from('confirmed_order_list_exclusions').insert({ account_id: w.acc, order_id: o, excluded_by: w.logi.id })
    expect(exclusion.error).toBeNull()
    const shipment = await w.admin.from('order_shipments').insert({ account_id: w.acc, order_id: o, tracking_number: '12345678', tracking_code: 'AB12',
      logistic_status: 'at_origin', tracking_state: 'requires_attention', last_error_kind: 'order', last_error_code: 'not_found', created_by: w.logi.id })
    expect(shipment.error).toBeNull()
    const financialBefore = await w.admin.from('order_financials').select('*').eq('order_id', o).single()
    expect(financialBefore.error).toBeNull()
    const docs = await count('order_documents', 'order_id', o)
    const messages = await count('messages', 'conversation_id', conv)
    const canClose = await eligibility(o)
    expect(canClose.error, JSON.stringify(canClose.error)).toBeNull()
    expect(canClose.data).toMatchObject({ can_close: true, reason: null })
    expect((await close(o)).data).toMatchObject({ ok: true, changed: true })
    expect((await eligibility(o)).data).toMatchObject({ closed: true, can_close: false, reason: 'already_closed' })
    expect((await close(o)).data).toMatchObject({ ok: true, changed: false })
    expect(await count('confirmed_order_list_exclusions', 'order_id', o)).toBe(1)
    expect(await uiStates(o)).toBe('finalized')
    expect(await inFilter('finalized', o)).toBe(false)
    expect((await w.admin.from('order_shipments').select('tracking_state,stop_reason,next_poll_at,claim_token,lease_until,logistic_status').eq('order_id', o).single()).data)
      .toEqual({ tracking_state: 'stopped', stop_reason: 'admin_closed', next_poll_at: null, claim_token: null, lease_until: null, logistic_status: 'at_origin' })
    expect((await w.admin.from('order_financials').select('*').eq('order_id', o).single()).data).toEqual(financialBefore.data)
    expect(await count('order_documents', 'order_id', o)).toBe(docs)
    expect(await count('messages', 'conversation_id', conv)).toBe(messages)
    expect(await count('order_manual_deliveries', 'order_id', o)).toBe(0)
    expect(await stage(conv)).toBe('commercial')
    expect((await w.logi.client.rpc('order_admin_close_eligibility', { p_account: w.acc, p_actor: w.logi.id, p_order: o })).error).not.toBeNull()
    expect((await eligibility(o, w.comm)).error?.code).toBe('42501')
    expect((await eligibility(o, w.foreign, w.accForeign)).error?.code).toBe('42501')
  })

  it('refuses cancelled and physically delivered orders; none of them is altered', async () => {
    const conv = await conversation('inc')
    await enablePayments(w, w.acc)
    const cancelled = await order('cancel', conv)
    const c = await w.admin.rpc('cancel_order_confirmation', { p_account: w.acc, p_actor: w.logi.id, p_order: cancelled, p_reason: 'cliente desistió', p_ack_paid: false, p_now: new Date().toISOString() })
    expect(c.error, JSON.stringify(c.error)).toBeNull()
    expect((await eligibility(cancelled)).data).toMatchObject({ can_close: false, reason: 'order_cancelled' })
    expect((await close(cancelled)).data).toMatchObject({ ok: false, reason: 'order_cancelled' })
    const delivered = await order('delivered', conv)
    const md = await w.admin.from('order_manual_deliveries').insert({ order_id: delivered, account_id: w.acc, delivered_at: new Date().toISOString(), delivered_by: w.logi.id, delivered_by_name: 'QA' })
    expect(md.error).toBeNull()
    expect((await eligibility(delivered)).data).toMatchObject({ can_close: false, reason: 'already_delivered' })
    expect((await close(delivered)).data).toMatchObject({ ok: false, reason: 'already_delivered' })
    expect(await count('order_admin_closures', 'order_id', cancelled)).toBe(0)
    expect(await count('order_admin_closures', 'order_id', delivered)).toBe(0)
  })

  it('the closure is append-only and the browser cannot write or call the function', async () => {
    const conv = await conversation('guard')
    const o = await order('guard', conv)
    await close(o)
    expect((await w.admin.from('order_admin_closures').update({ closed_by: w.sup.id }).eq('order_id', o)).error?.code).toBe('42501')
    expect((await w.admin.from('order_admin_closures').delete().eq('order_id', o)).error?.code).toBe('42501')
    expect((await w.logi.client.from('order_admin_closures').insert({ order_id: o, account_id: w.acc, closed_by: w.logi.id, closed_by_name: 'x', routing_result: 'returned' })).error).not.toBeNull()
    expect((await w.logi.client.rpc('close_order_administratively', { p_account: w.acc, p_actor: w.logi.id, p_order: o })).error).not.toBeNull()
    // a closure of another account is not readable
    expect(((await w.foreign.client.from('order_admin_closures').select('order_id').eq('order_id', o)).data ?? [])).toHaveLength(0)
  })
})
