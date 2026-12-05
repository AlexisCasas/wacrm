// PHASE D (PACKAGING on, RECEIPT_SEND off) and PHASE E (RECEIPT_SEND on, WhatsApp simulated).
// Real browser, Next routes, Auth, RLS, Storage, PostgreSQL. Synthetic data only.
import { test, expect } from '@playwright/test'
import { admin, seed, login, base, png, setMode, metaCalls, blockedCalls, configureManual, uploadReceipt } from './common.mjs'

test.describe.configure({ mode: 'serial' })
const phase = process.env.FIX01_PHASE
let phoneSeq = phase === 'E' ? 51900000800 : 51900000500
async function newOrder(name) {
  phoneSeq += 1
  const c = await admin.from('contacts').insert({ account_id: seed.account, user_id: seed.sup, phone: String(phoneSeq), name }).select('id').single()
  const cv = await admin.from('conversations').insert({ account_id: seed.account, user_id: seed.sup, contact_id: c.data.id }).select('id').single()
  const o = await admin.from('order_confirmations').insert({
    account_id: seed.account, conversation_id: cv.data.id, customer_name: name, phone: String(phoneSeq), product: 'Producto sintético',
    quantity: 1, price: 99, destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: `de-${phase}-${name.replace(/[^A-Za-z0-9]/g, '-')}`, delivery_status: 'held',
  }).select('id').single()
  if (o.error) throw new Error(JSON.stringify(o.error))
  return o.data.id
}
const pack = async (o) => (await admin.from('order_manual_carrier_packaging').select('status,receipt_document_id').eq('order_id', o)).data
const receiptDispatches = async (o) => (await admin.from('order_manual_carrier_receipt_dispatches').select('id,status,request_key').eq('order_id', o)).data
async function as(browser, email) {
  const ctx = await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })
  const page = await ctx.newPage()
  await login(page, email)
  return { ctx, page }
}
async function manualWithReceipt(browser, name) {
  const o = await newOrder(name)
  const s = await as(browser, seed.emails.sup)
  await configureManual(s.page, o, 'Olva QA')
  const receipt = await uploadReceipt(s.page, o, `rk-${name.replace(/[^A-Za-z0-9]/g, '-')}`)
  await s.ctx.close()
  return { o, receipt }
}
async function openDrawer(page, name) {
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
  return page.getByRole('dialog', { name: /detalle/i })
}

if (phase === 'D') {
  test('D1 logistics starts packaging with a logistics receipt, no payment validation, no WhatsApp', async ({ browser }) => {
    const { o, receipt } = await manualWithReceipt(browser, 'D1 Logistica')
    const { count: vouchersBefore } = await admin.from('order_logistics').select('*', { count: 'exact', head: true }).eq('order_id', o)
    expect(vouchersBefore).toBe(0)
    const l = await as(browser, seed.emails.logi)
    const r = await l.page.request.post(`${base(o)}/manual-packaging/start`, { data: { receipt_document_id: receipt } })
    expect(r.status(), await r.text()).toBe(200)
    expect(await r.json()).toMatchObject({ status: 'packing', changed: true })
    expect(await pack(o)).toEqual([{ status: 'packing', receipt_document_id: receipt }])
    // payment/voucher side untouched: no logistics/voucher row was created or validated
    const { count } = await admin.from('order_logistics').select('*', { count: 'exact', head: true }).eq('order_id', o)
    expect(count).toBe(0)
    // idempotent second attempt
    const again = await l.page.request.post(`${base(o)}/manual-packaging/start`, { data: { receipt_document_id: receipt } })
    expect(again.status()).toBe(200)
    expect(await again.json()).toMatchObject({ status: 'packing', changed: false })
    expect(await pack(o)).toHaveLength(1)
    // a different receipt after the start is a definite 409
    const other = await uploadReceipt(l.page, o, 'rk-d1-second')
    const conflict = await l.page.request.post(`${base(o)}/manual-packaging/start`, { data: { receipt_document_id: other } })
    expect(conflict.status()).toBe(409)
    expect((await conflict.json()).error).toBe('packaging_already_started')
    expect(await pack(o)).toHaveLength(1)
    await l.ctx.close()
    expect(metaCalls()).toHaveLength(0)
    expect(blockedCalls()).toHaveLength(0)
  })

  test('D2 supervisor starts packaging; commercial and outsider cannot', async ({ browser }) => {
    const { o, receipt } = await manualWithReceipt(browser, 'D2 Supervisor')
    for (const email of [seed.emails.comm, seed.emails.out]) {
      const x = await as(browser, email)
      const denied = await x.page.request.post(`${base(o)}/manual-packaging/start`, { data: { receipt_document_id: receipt } })
      expect([403, 404], await denied.text()).toContain(denied.status())
      await x.ctx.close()
    }
    expect(await pack(o)).toHaveLength(0)
    const s = await as(browser, seed.emails.sup)
    const ok = await s.page.request.post(`${base(o)}/manual-packaging/start`, { data: { receipt_document_id: receipt } })
    expect(ok.status(), await ok.text()).toBe(200)
    expect(await pack(o)).toHaveLength(1)
    const anon = await fetch(`http://127.0.0.1:3100${base(o)}/manual-packaging/start`, { method: 'POST', redirect: 'manual' })
    expect([307, 401, 403, 404]).toContain(anon.status)
    await s.ctx.close()
  })

  test('D3 incompatible states are rejected and Shalom stays untouched', async ({ browser }) => {
    const s = await as(browser, seed.emails.sup)
    const shalomOrder = await newOrder('D3 Shalom')
    const wrong = await newOrder('D3 Otro')
    await configureManual(s.page, wrong, 'Olva QA')
    const foreignReceipt = await uploadReceipt(s.page, wrong, 'rk-d3-foreign')
    const rShalom = await s.page.request.post(`${base(shalomOrder)}/manual-packaging/start`, { data: { receipt_document_id: foreignReceipt } })
    expect(rShalom.status()).toBe(409)
    expect((await rShalom.json()).error).toBe('manual_mode_required')
    const m = await admin.from('order_tracking_modes').select('order_id').eq('order_id', shalomOrder)
    expect(m.data).toHaveLength(0)
    const sh = await admin.from('order_shipments').select('*', { count: 'exact', head: true }).eq('order_id', shalomOrder)
    expect(sh.count).toBe(0)
    // manual order, but the receipt belongs to another order
    const manual = await newOrder('D3 Manual')
    await configureManual(s.page, manual, 'Olva QA')
    const bad = await s.page.request.post(`${base(manual)}/manual-packaging/start`, { data: { receipt_document_id: foreignReceipt } })
    expect(bad.status()).toBe(409)
    expect((await bad.json()).error).toBe('manual_receipt_required')
    const badId = await s.page.request.post(`${base(manual)}/manual-packaging/start`, { data: { receipt_document_id: 'not-a-uuid' } })
    expect(badId.status()).toBe(400)
    expect((await pack(manual))).toHaveLength(0)
    // the seeded Shalom control order keeps its default
    const mode = await s.page.request.get(`${base(seed.S.order)}/tracking-mode`)
    expect((await mode.json()).tracking_mode).toBe('shalom')
    await s.ctx.close()
    expect(metaCalls()).toHaveLength(0)
  })

  test('D4 UI shows the real reason; unexpected responses fail closed; receipt send is disabled without side effects', async ({ browser }) => {
    const { o, receipt } = await manualWithReceipt(browser, 'D4 Interfaz')
    const s = await as(browser, seed.emails.sup)
    const page = s.page
    let drawer = await openDrawer(page, 'D4 Interfaz')
    await drawer.getByLabel('Boleta logística').selectOption(receipt)
    // (a) definite rejection: reason is shown and the form stays usable
    await page.route('**/manual-packaging/start', (route) => route.fulfill({ status: 403, contentType: 'application/json', body: JSON.stringify({ error: 'manual_packaging_not_enabled' }) }))
    page.once('dialog', (d) => d.accept())
    await drawer.getByRole('button', { name: 'Iniciar embalaje manual' }).click()
    await expect(drawer.getByText(/embalaje manual todavía no está habilitado/)).toBeVisible()
    await expect(drawer.getByRole('button', { name: 'Iniciar embalaje manual' })).toBeEnabled()
    expect(await pack(o)).toHaveLength(0)
    // (b) unexpected 500 and (c) non-JSON 200 fail closed with the review message
    await page.unroute('**/manual-packaging/start')
    await page.route('**/manual-packaging/start', (route) => route.fulfill({ status: 200, contentType: 'text/html', body: '<html>proxy</html>' }))
    page.once('dialog', (d) => d.accept())
    await drawer.getByRole('button', { name: 'Iniciar embalaje manual' }).click()
    await expect(drawer.getByText(/No se pudo confirmar el inicio/)).toBeVisible()
    expect(await pack(o)).toHaveLength(0)
    await page.unroute('**/manual-packaging/start')
    // real start now works after reload (blocked state is per page load)
    drawer = await openDrawer(page, 'D4 Interfaz')
    await drawer.getByLabel('Boleta logística').selectOption(receipt)
    page.once('dialog', (d) => d.accept())
    await drawer.getByRole('button', { name: 'Iniciar embalaje manual' }).click()
    await expect(drawer.getByText('En embalaje')).toBeVisible()
    expect(await pack(o)).toHaveLength(1)
    // RECEIPT_SEND is OFF server-side: UI says nothing was sent and offers a retry
    const sendBtn = drawer.getByRole('button', { name: 'Enviar boleta' })
    page.once('dialog', (d) => d.accept())
    await sendBtn.click()
    await expect(drawer.getByText(/todavía no está habilitado\. No se envió nada/)).toBeVisible()
    await expect(drawer.getByRole('button', { name: 'Enviar boleta' })).toBeEnabled()
    expect(await receiptDispatches(o)).toHaveLength(0)
    expect(metaCalls()).toHaveLength(0)
    expect(blockedCalls()).toHaveLength(0)
    await s.ctx.close()
  })
}

if (phase === 'E') {
  test('E1 receipt send: one delivery, replay is a no-op, uncertain stays blocked and is never resent', async ({ browser }) => {
    setMode('ok')
    const conv = await newOrder('E1 Envio')
    const s = await as(browser, seed.emails.sup)
    await configureManual(s.page, conv, 'Olva QA')
    const doc = await uploadReceipt(s.page, conv, 'rk-e1')
    const sendUrl = `${base(conv)}/manual-carrier-documents/${doc}/send`
    const first = await s.page.request.post(sendUrl, { data: { request_key: 'e1-key-1' } })
    expect(first.status(), await first.text()).toBe(200)
    expect(metaCalls()).toHaveLength(1)
    const replay = await s.page.request.post(sendUrl, { data: { request_key: 'e1-key-1' } })
    expect(replay.status()).toBe(200)
    expect((await replay.json()).replay).toBe(true)
    expect(metaCalls()).toHaveLength(1)

    // uncertain send through the UI: blocked, shows review text, a second click sends nothing
    const unc = await manualWithReceipt(browser, 'E1 Incierto')
    setMode('timeout')
    const page = s.page
    const drawer = await openDrawer(page, 'E1 Incierto')
    const before = metaCalls().length
    page.once('dialog', (d) => d.accept())
    await drawer.getByRole('button', { name: 'Enviar boleta' }).click()
    await expect(drawer.getByText(/no se reenviará automáticamente|No se pudo confirmar si el cliente recibió/)).toBeVisible()
    await expect(drawer.getByRole('button', { name: 'Revisar envío' })).toBeDisabled()
    const afterUncertain = metaCalls().length
    expect(afterUncertain).toBe(before + 1)
    setMode('ok')
    const rows = await receiptDispatches(unc.o)
    expect(rows).toHaveLength(1)
    expect(['uncertain', 'failed']).toContain(rows[0].status)
    const retry = await s.page.request.post(`${base(unc.o)}/manual-carrier-documents/${unc.receipt}/send`, { data: { request_key: rows[0].request_key } })
    expect([409, 200]).toContain(retry.status())
    expect(metaCalls().length).toBe(afterUncertain)
    const other = await s.page.request.post(`${base(unc.o)}/manual-carrier-documents/${unc.receipt}/send`, { data: { request_key: 'e1-brand-new-key' } })
    expect(other.status()).toBe(409)
    expect(metaCalls().length).toBe(afterUncertain)
    expect(blockedCalls()).toHaveLength(0)
    await s.ctx.close()
  })
}
