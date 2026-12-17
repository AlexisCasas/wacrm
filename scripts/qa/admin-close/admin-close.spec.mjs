// LOGISTICS-CLOSE-01 (Mejora 4) · real browser + real Next routes + Auth + RLS + PostgreSQL (disposable, synthetic). Reuses the olva-fix01 seed (accounts, users, roles).
// Evidence: the "Finalizar pedido" button is the LAST element of the Logistica panel (desktop); mobile has no right panel; auth / permission / other-account /
// error behaviour on the REAL HTTP route; multi-order rule; return to Comercial; "Finalizado" listing; no WhatsApp call at all (meta-mock log stays empty).
import { test, expect, request as pwRequest } from '@playwright/test'
import fs from 'node:fs'
import { admin, seed, login, metaCalls, blockedCalls } from '../olva-fix01/common.mjs'

test.describe.configure({ mode: 'serial' })
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const BASE = 'http://127.0.0.1:3100'
const api = (id) => `/api/orders/logistics/orders/${id}/admin-close`
const U = {}
let phone = 51900005000
let seq = 0

async function session(browser, email) {
  const page = await (await browser.newContext({ baseURL: BASE })).newPage()
  await login(page, email)
  return page
}
async function conversation(name, stage = 'logistics') {
  phone += 1
  const c = (await admin.from('contacts').insert({ account_id: seed.account, user_id: seed.sup, phone: String(phone), name }).select('id').single()).data
  const cv = (await admin.from('conversations').insert({ account_id: seed.account, user_id: seed.sup, contact_id: c.id }).select('id').single()).data
  const r = await admin.from('conversation_routing').insert({ conversation_id: cv.id, account_id: seed.account, stage, version: 1 })
  if (r.error) throw new Error(JSON.stringify(r.error))
  return { conv: cv.id, contact: c.id, name }
}
/** A confirmed, tracked order of the conversation; its voucher is uploaded and (optionally) validated through the REAL HTTP routes. */
async function order(cv, label, validate = true) {
  seq += 1
  const o = await admin.from('order_confirmations').insert({
    account_id: seed.account, conversation_id: cv.conv, contact_id: cv.contact, customer_name: cv.name, phone: String(phone), product: `Producto ${label}`,
    quantity: 1, price: 50, destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: `ac-${seq}-${label}`, delivery_status: 'held',
  }).select('id').single()
  if (o.error) throw new Error(JSON.stringify(o.error))
  const id = o.data.id
  if (validate === 'none') return id // FIN-FIX-03: a confirmed order with NO documents at all ("Pendiente voucher")
  const up = await U.logi.request.post('/api/orders/logistics/documents', {
    multipart: { request_key: `ac-v-${seq}`, order_id: id, file: { name: `v${seq}.pdf`, mimeType: 'application/pdf', buffer: Buffer.from(`%PDF-1.7\n% ac ${seq} ${Math.random()}\n`) } },
  })
  expect(up.status(), await up.text()).toBeLessThan(300)
  const docId = (await up.json()).document.id
  if (validate) {
    const v = await U.logi.request.post(`/api/orders/logistics/documents/${docId}/review`, { data: { action: 'validate', reviewed_data: { dni: '12345678' } } })
    expect(v.status(), await v.text()).toBe(200)
  }
  return id
}
const stage = async (conv) => (await admin.from('conversation_routing').select('stage').eq('conversation_id', conv).single()).data.stage
const closure = async (o) => (await admin.from('order_admin_closures').select('*').eq('order_id', o)).data
const msgCount = async (conv) => (await admin.from('messages').select('*', { count: 'exact', head: true }).eq('conversation_id', conv)).count ?? 0
const finalizeSection = (page) => page.locator('section[aria-label="Finalizar pedido"]')

test.beforeAll(async ({ browser }) => {
  // payments tracking ON for the synthetic account so the Logistica panel lists the orders of a chat (existing behaviour, not part of the change)
  const s = await admin.from('order_payment_settings').upsert({ account_id: seed.account, order_payments_enabled: true, activated_at: '2020-01-01T00:00:00Z' })
  if (s.error) throw new Error(JSON.stringify(s.error))
  U.logi = await session(browser, seed.emails.logi)
  U.sup = await session(browser, seed.emails.sup)
  U.comm = await session(browser, seed.emails.comm)
  U.out = await session(browser, seed.emails.out)
})

test('real HTTP route: authentication, permissions, other account, errors, idempotency, concurrency', async () => {
  const cv = await conversation('AC Http')
  const pending = await order(cv, 'sin-validar', false)
  const ready = await order(cv, 'validado', true)
  const anon = await pwRequest.newContext({ baseURL: BASE })
  // not authenticated
  expect((await anon.get(api(ready))).status()).toBe(401)
  expect((await anon.post(api(ready))).status()).toBe(401)
  // malformed id
  expect((await U.logi.request.get(api('not-a-uuid'))).status()).toBe(400)
  expect((await U.logi.request.post(api('not-a-uuid'))).status()).toBe(400)
  // an order that does not exist (valid uuid)
  expect((await U.logi.request.post(api('00000000-0000-4000-8000-000000000000'))).status()).toBe(404)
  // Comercial: refused on read and write; nothing changes
  expect((await U.comm.request.get(api(ready))).status()).toBe(403)
  expect((await U.comm.request.post(api(ready))).status()).toBe(403)
  // ANOTHER ACCOUNT (a supervisor of the outsider account) cannot read or close this account's order
  const foreignGet = await U.out.request.get(api(ready))
  const foreignPost = await U.out.request.post(api(ready))
  expect([403, 404]).toContain(foreignGet.status())
  expect([403, 404]).toContain(foreignPost.status())
  expect(await closure(ready)).toHaveLength(0)
  expect(await stage(cv.conv)).toBe('logistics')
  // FIN-FIX-03: an unvalidated voucher does NOT block; the server says can_close=true (voucher_validated stays informational). Closing it is covered below.
  const g1 = await U.logi.request.get(api(pending))
  expect(await g1.json()).toMatchObject({ closed: false, voucher_validated: false, can_close: true })
  // validated order: GET can_close, concurrent POSTs by the supervisor -> exactly one change, everything else idempotent
  expect(await (await U.logi.request.get(api(ready))).json()).toMatchObject({ closed: false, voucher_validated: true, can_close: true })
  const sentBefore = await msgCount(cv.conv)
  const rs = await Promise.all(Array.from({ length: 5 }, () => U.sup.request.post(api(ready))))
  expect(rs.map((r) => r.status())).toEqual([200, 200, 200, 200, 200])
  const bodies = await Promise.all(rs.map((r) => r.json()))
  expect(bodies.filter((b) => b.changed === true)).toHaveLength(1)
  expect(await closure(ready)).toHaveLength(1)
  expect(await msgCount(cv.conv)).toBe(sentBefore)
  expect(await (await U.logi.request.get(api(ready))).json()).toMatchObject({ closed: true, can_close: false })
  // the conversation still has another operative order (the unvalidated one) -> it stays in Logistica (approved multi-order rule)
  expect(bodies.find((b) => b.changed).routing).toBe('kept_other_orders')
  expect(await stage(cv.conv)).toBe('logistics')
  await anon.dispose()
})

test('FIN-FIX-02 real GET/POST: list exclusion permits closure; delivery blocks before click', async () => {
  const cv = await conversation('AC Excluded')
  const o = await order(cv, 'excluded', true)
  const x = await admin.from('confirmed_order_list_exclusions').insert({ account_id: seed.account, order_id: o, excluded_by: seed.sup })
  expect(x.error).toBeNull()
  expect(await (await U.logi.request.get(api(o))).json()).toMatchObject({ can_close: true, reason: null })
  expect((await U.logi.request.post(api(o))).status()).toBe(200)
  expect(await closure(o)).toHaveLength(1)
  expect((await admin.from('confirmed_order_list_exclusions').select('id').eq('order_id', o)).data).toHaveLength(1)
  const cv2 = await conversation('AC Delivered')
  const delivered = await order(cv2, 'delivered', true)
  const md = await admin.from('order_manual_deliveries').insert({ order_id: delivered, account_id: seed.account, delivered_at: new Date().toISOString(), delivered_by: seed.sup, delivered_by_name: 'QA' })
  expect(md.error).toBeNull()
  expect(await (await U.logi.request.get(api(delivered))).json()).toMatchObject({ can_close: false, reason: 'already_delivered' })
  const rejected = await U.logi.request.post(api(delivered))
  expect(rejected.status()).toBe(409)
  expect(await rejected.json()).toMatchObject({ error: 'already_delivered' })
})

test('desktop: the button is the LAST element of the Logistica panel; enabled without a voucher; confirmation; closure; return to Comercial; later message', async ({ browser }) => {
  // (a) FIN-FIX-03 acceptance: confirmed order, no documents ("Pendiente voucher") -> enabled for Logistica, asks for confirmation, closes, finances/deliveries untouched
  const waiting = await conversation('AC Espera')
  const w = await order(waiting, 'espera', 'none')
  await U.logi.goto(`/inbox?c=${waiting.conv}`)
  const sec0 = finalizeSection(U.logi)
  await expect(sec0).toBeVisible({ timeout: 30_000 })
  const btn0 = sec0.getByRole('button', { name: 'Finalizar pedido' })
  await expect(btn0).toBeEnabled()
  await expect(sec0.getByText('Disponible cuando el voucher esté validado.')).toHaveCount(0)
  expect((await admin.from('order_documents').select('id', { count: 'exact', head: true }).eq('order_id', w)).count).toBe(0)
  const payBefore = (await admin.from('order_payments').select('id', { count: 'exact', head: true }).eq('order_id', w)).count
  const finBefore = JSON.stringify((await admin.from('order_financials').select('*').eq('order_id', w)).data)
  let asked = ''
  U.logi.once('dialog', (d) => { asked = d.message(); void d.dismiss() })
  await btn0.click()
  await U.logi.waitForTimeout(500)
  expect(asked).toMatch(/¿Finalizar este pedido\?/)
  expect(await closure(w)).toHaveLength(0)
  U.logi.once('dialog', (d) => d.accept())
  await btn0.click()
  await expect(sec0.getByRole('button', { name: 'Pedido finalizado' })).toBeDisabled({ timeout: 30_000 })
  expect(await closure(w)).toHaveLength(1)
  expect((await closure(w))[0].closed_by).toBe(seed.logi)
  expect(await stage(waiting.conv)).toBe('commercial')
  expect((await admin.from('conversation_routing_events').select('reason').eq('conversation_id', waiting.conv).eq('reason', 'order_admin_closed')).data).toHaveLength(1)
  expect((await admin.from('order_payments').select('id', { count: 'exact', head: true }).eq('order_id', w)).count).toBe(payBefore)
  expect(JSON.stringify((await admin.from('order_financials').select('*').eq('order_id', w)).data)).toBe(finBefore)
  for (const t of ['order_finalizations', 'order_manual_deliveries', 'order_shipments', 'order_documents']) {
    expect((await admin.from(t).select('*', { count: 'exact', head: true }).eq('order_id', w)).count, t).toBe(0)
  }
  expect(JSON.stringify(await (await U.sup.request.get('/api/orders/confirmed?state=finalized')).json())).toContain(w)

  // (b) validated voucher -> enabled too, and it is the absolute end of the scrollable content
  const cv = await conversation('AC Desktop')
  const o = await order(cv, 'desktop', true)
  await U.logi.goto(`/inbox?c=${cv.conv}`)
  const sec = finalizeSection(U.logi)
  await expect(sec).toBeVisible({ timeout: 30_000 })
  const btn = sec.getByRole('button', { name: 'Finalizar pedido' })
  await expect(btn).toBeEnabled()
  const placement = await sec.evaluate((el) => {
    const scroller = el.closest('.overflow-y-auto')
    if (!scroller) return { ok: false, why: 'no scroll container' }
    // every ancestor up to the scroll container is the LAST element child of its parent: nothing follows the button in the panel content
    let node = el
    while (node && node !== scroller) {
      if (node.parentElement && node.parentElement.lastElementChild !== node) return { ok: false, why: `element after ${node.tagName}` }
      node = node.parentElement
    }
    scroller.scrollTop = scroller.scrollHeight
    const s = scroller.getBoundingClientRect(); const b = el.getBoundingClientRect()
    return { ok: b.bottom <= s.bottom + 1 && b.bottom > s.bottom - 200, bottom: b.bottom, scrollerBottom: s.bottom, aside: Boolean(el.closest('aside')) }
  })
  expect(placement, JSON.stringify(placement)).toMatchObject({ ok: true, aside: true })
  await U.logi.screenshot({ path: `${SHOTS}/desktop-logistics-panel-end.png` })

  // (c) confirmation: dismissing changes nothing
  U.logi.once('dialog', (d) => d.dismiss())
  await btn.click()
  await U.logi.waitForTimeout(500)
  expect(await closure(o)).toHaveLength(0)
  expect(await stage(cv.conv)).toBe('logistics')
  // accepting closes: label changes, conversation returns to Comercial, no message, not a delivery
  const before = await msgCount(cv.conv)
  U.logi.once('dialog', (d) => d.accept())
  await btn.click()
  await expect(sec.getByRole('button', { name: 'Pedido finalizado' })).toBeDisabled({ timeout: 30_000 })
  expect(await closure(o)).toHaveLength(1)
  expect(await stage(cv.conv)).toBe('commercial')
  expect(await msgCount(cv.conv)).toBe(before)
  expect((await admin.from('order_finalizations').select('*', { count: 'exact', head: true }).eq('order_id', o)).count).toBe(0)
  expect((await admin.from('order_manual_deliveries').select('*', { count: 'exact', head: true }).eq('order_id', o)).count).toBe(0)
  expect((await admin.from('order_shipments').select('*', { count: 'exact', head: true }).eq('order_id', o)).count).toBe(0)
  // "Finalizado" listing (same endpoint the Pedidos confirmados filter uses) includes it; the physical-delivery state is untouched
  const listed = await U.sup.request.get('/api/orders/confirmed?state=finalized')
  expect(listed.status()).toBe(200)
  expect(JSON.stringify(await listed.json())).toContain(o)
  const notDelivered = await U.sup.request.get('/api/orders/confirmed?state=delivered')
  if (notDelivered.status() === 200) expect(JSON.stringify(await notDelivered.json())).not.toContain(o)

  // (d) a NEW customer message afterwards is attendable from Comercial: the conversation is visible to the commercial user and carries no logistics button
  const m = await admin.from('messages').insert({ conversation_id: cv.conv, sender_type: 'customer', content_type: 'text', content_text: 'Hola, ¿ya llegó mi pedido?' })
  expect(m.error, JSON.stringify(m.error)).toBeNull()
  await U.comm.goto(`/inbox?c=${cv.conv}`)
  await expect(U.comm.getByText(cv.name).first()).toBeVisible({ timeout: 30_000 })
  await expect(finalizeSection(U.comm)).toHaveCount(0)
  await U.comm.screenshot({ path: `${SHOTS}/desktop-commercial-after-return.png` })
})

test('supervisor: button only in the Logistica tab, at the end; Comercial tab has none', async () => {
  const cv = await conversation('AC Supervisor')
  await order(cv, 'sup', true)
  await U.sup.goto(`/inbox?c=${cv.conv}`)
  await expect(finalizeSection(U.sup)).toHaveCount(0)
  await U.sup.getByRole('tab', { name: 'Logística' }).click()
  const sec = finalizeSection(U.sup)
  await expect(sec).toBeVisible({ timeout: 30_000 })
  await expect(sec.getByRole('button', { name: 'Finalizar pedido' })).toBeEnabled()
  const last = await sec.evaluate((el) => { let n = el; const sc = el.closest('.overflow-y-auto'); while (n && n !== sc) { if (n.parentElement && n.parentElement.lastElementChild !== n) return false; n = n.parentElement } return Boolean(sc) })
  expect(last).toBe(true)
  await U.sup.getByRole('tab', { name: 'Comercial' }).click()
  await expect(finalizeSection(U.sup)).toHaveCount(0)
  await U.sup.screenshot({ path: `${SHOTS}/desktop-supervisor-logistics-tab.png` })
})

test('multi-order rule: closing one order keeps the chat in Logistica; closing the last one returns it to Comercial', async () => {
  const cv = await conversation('AC Multi')
  const a = await order(cv, 'a', true)
  const b = await order(cv, 'b', true)
  expect((await (await U.logi.request.post(api(a))).json())).toMatchObject({ changed: true, routing: 'kept_other_orders' })
  expect(await stage(cv.conv)).toBe('logistics')
  // still reachable by Logistica while the other order is pending
  await U.logi.goto(`/inbox?c=${cv.conv}`)
  await expect(finalizeSection(U.logi)).toBeVisible({ timeout: 30_000 })
  expect((await (await U.logi.request.post(api(b))).json())).toMatchObject({ changed: true, routing: 'returned' })
  expect(await stage(cv.conv)).toBe('commercial')
  expect((await admin.from('conversation_routing_events').select('reason').eq('conversation_id', cv.conv).eq('reason', 'order_admin_closed')).data).toHaveLength(1)
})

test('mobile viewport: the right panel is hidden by the existing layout below lg (display:none), so the button is not visible (layout unchanged)', async ({ browser }) => {
  const cv = await conversation('AC Movil')
  await order(cv, 'movil', true)
  const ctx = await browser.newContext({ baseURL: BASE, viewport: { width: 390, height: 844 } })
  const page = await ctx.newPage()
  await login(page, seed.emails.logi)
  await page.goto(`/inbox?c=${cv.conv}`)
  await page.waitForLoadState('networkidle')
  await page.waitForTimeout(1500)
  // the panel is still mounted but display:none below lg (existing `hidden lg:block`): nothing of it, including the button, is visible or reachable
  await expect(finalizeSection(page)).toBeHidden()
  await expect(page.getByText('Gestión del pedido de esta conversación')).toBeHidden()
  await page.screenshot({ path: `${SHOTS}/mobile-inbox-no-right-panel.png` })
  await ctx.close()
})

test('rate limit on the write route (Comercial is refused before the limiter), and no WhatsApp call during the whole run', async () => {
  const cv = await conversation('AC Rate')
  const o = await order(cv, 'rate', true)
  // Comercial never reaches the limiter: 403 every time, nothing changes
  const denied = []
  for (let i = 0; i < 12; i += 1) denied.push((await U.comm.request.post(api(o))).status())
  expect(denied.every((s) => s === 403)).toBe(true)
  expect(await closure(o)).toHaveLength(0)
  // an allowed actor hammering the route: the first call closes, repeats are idempotent, and the per-user budget ends in 429
  const statuses = []
  for (let i = 0; i < 14; i += 1) statuses.push((await U.sup.request.post(api(o))).status())
  expect(statuses[0]).toBe(200)
  expect(statuses).toContain(429)
  expect(statuses.filter((s) => s !== 200 && s !== 429)).toHaveLength(0)
  expect(await closure(o)).toHaveLength(1)
  expect(metaCalls()).toHaveLength(0)
  expect(blockedCalls()).toHaveLength(0)
})
