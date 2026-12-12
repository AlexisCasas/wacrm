// "Seguimientos manuales": real browser, Next routes, Auth, RLS and PostgreSQL on a disposable Supabase.
// WhatsApp simulated by olva-fix01/meta-mock.cjs. Synthetic data only.
import { test, expect } from '@playwright/test'
import { admin, seed, login, base, jpeg, setMode, configureManual, uploadReceipt, uploadPhoto } from '../olva-fix01/common.mjs'

test.describe.configure({ mode: 'serial' })
const LIST = '/api/orders/logistics/manual-pending?limit=50'
const U = {}
const O = {}
let phone = 51900005000

async function newOrder(name) {
  phone += 1
  const c = await admin.from('contacts').insert({ account_id: seed.account, user_id: seed.sup, phone: String(phone), name }).select('id').single()
  const cv = await admin.from('conversations').insert({ account_id: seed.account, user_id: seed.sup, contact_id: c.data.id }).select('id').single()
  const o = await admin.from('order_confirmations').insert({
    account_id: seed.account, conversation_id: cv.data.id, customer_name: name, phone: String(phone), product: 'Producto sintético',
    quantity: 1, price: 99, destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: `mp-${phone}`, delivery_status: 'held',
  }).select('id').single()
  if (o.error) throw new Error(JSON.stringify(o.error))
  return o.data.id
}
async function manualOrder(name) {
  const o = await newOrder(name)
  await configureManual(U.sup, o, 'Olva QA')
  return { o, doc: await uploadReceipt(U.sup, o, `mp-doc-${phone}`) }
}
const ok = async (response) => { expect(response.status(), await response.text()).toBe(200) }
const startPacking = async ({ o, doc }) => ok(await U.sup.request.post(`${base(o)}/manual-packaging/start`, { data: { receipt_document_id: doc } }))
async function list(who) {
  const r = await U[who].request.get(LIST)
  return { status: r.status(), body: await r.json() }
}
const statusByName = (body) => Object.fromEntries(body.orders.map((o) => [o.customer_name, o.manual_tracking_status]))
async function snapshot() {
  const read = async (table, order) => (await admin.from(table).select('*').eq('account_id', seed.account).order(order)).data
  return {
    orders: await read('order_confirmations', 'id'),
    modes: await read('order_tracking_modes', 'order_id'),
    packaging: await read('order_manual_carrier_packaging', 'order_id'),
    restarts: await read('order_manual_packaging_restarts', 'id'),
  }
}

test.beforeAll(async ({ browser }) => {
  for (const who of ['sup', 'logi', 'comm', 'out']) {
    const ctx = await browser.newContext({ baseURL: 'http://127.0.0.1:3100', viewport: { width: 1600, height: 950 } })
    U[who] = await ctx.newPage()
    await login(U[who], seed.emails[who])
  }
})

test('MP1 a restarted packaging no longer breaks the list (the production failure)', async () => {
  setMode('ok')
  O.pending = await manualOrder('MP Pendiente')
  O.restarted = await manualOrder('MP Reiniciado')
  O.packing = await manualOrder('MP Embalaje')
  O.finalized = await manualOrder('MP Finalizado')

  await startPacking(O.restarted)
  await ok(await U.logi.request.post(`${base(O.restarted.o)}/manual-packaging/restart`, { data: { request_key: 'mp-restart', reason: 'Iniciado por error' } }))
  await startPacking(O.packing)

  await startPacking(O.finalized)
  const photo = await uploadPhoto(U.sup, O.finalized.o, 'mp-photo', jpeg)
  expect(photo.status(), await photo.text()).toBe(201)
  await ok(await U.sup.request.post(`${base(O.finalized.o)}/manual-packaging/send`, { data: { request_key: 'mp-send', evidence_id: (await photo.json()).evidence.id } }))
  await ok(await U.sup.request.post(`${base(O.finalized.o)}/manual-status`, { data: { action: 'finalize' } }))

  const stored = (await admin.from('order_manual_carrier_packaging').select('status').eq('order_id', O.restarted.o).single()).data
  expect(stored.status).toBe('restarted')
})

test('MP2 Logística and Supervisor read active manual orders; nothing is written', async () => {
  const before = await snapshot()
  for (const who of ['logi', 'sup']) {
    const { status, body } = await list(who)
    expect(status, who).toBe(200)
    const rows = statusByName(body)
    expect(rows).toMatchObject({ 'MP Pendiente': 'pending', 'MP Reiniciado': 'pending', 'MP Embalaje': 'packing' })
    expect(Object.keys(rows)).not.toContain('MP Finalizado')
    expect(Object.keys(rows)).not.toContain('Shalom Control')
  }
  expect((await list('comm')).status).toBe(403)
  const outsider = await list('out')
  expect(outsider.status).toBe(200)
  expect(outsider.body.orders).toEqual([])
  expect(await snapshot()).toEqual(before)
})

test('MP3 a new Olva order appears; the Shalom/confirmed list is unaffected', async () => {
  const confirmed = async () => (await (await U.logi.request.get('/api/orders/confirmed?limit=50')).json())
  const before = await confirmed()
  await list('logi')
  expect(await confirmed()).toEqual(before)
  await manualOrder('MP Nuevo')
  expect(statusByName((await list('logi')).body)['MP Nuevo']).toBe('pending')
})

for (const who of ['logi', 'sup']) {
  test(`MP4 UI (${who}) shows the pending orders, including the restarted one`, async () => {
    const page = U[who]
    await page.goto('/confirmed-orders')
    const panel = page.getByRole('region', { name: 'Seguimientos manuales de otras agencias' })
    await panel.getByRole('button', { name: 'Ver pendientes' }).click()
    for (const name of ['MP Pendiente', 'MP Reiniciado', 'MP Embalaje', 'MP Nuevo']) await expect(panel.getByText(name)).toBeVisible()
    await expect(panel.getByText('MP Finalizado')).toHaveCount(0)
    await expect(panel.getByRole('alert')).toHaveCount(0)
  })
}

test('MP5 403, 500 and timeout are explained and Reintentar recovers', async () => {
  test.setTimeout(120_000)
  const page = U.logi
  const pattern = '**/api/orders/logistics/manual-pending?*'
  const cases = [
    [(route) => route.fulfill({ status: 403, json: { error: 'forbidden' } }), 'No tienes autorización'],
    [(route) => route.fulfill({ status: 500, json: { error: 'internal_error' } }), 'No se pudo consultar el seguimiento manual'],
    [() => { /* never answered: the client time limit must end it */ }, 'El servidor no respondió a tiempo'],
  ]
  for (const [handler, message] of cases) {
    await page.route(pattern, handler)
    await page.goto('/confirmed-orders')
    const panel = page.getByRole('region', { name: 'Seguimientos manuales de otras agencias' })
    await panel.getByRole('button', { name: 'Ver pendientes' }).click()
    await expect(panel.getByRole('alert')).toContainText(message, { timeout: 40_000 })
    await page.unroute(pattern)
    await panel.getByRole('button', { name: 'Reintentar' }).click()
    await expect(panel.getByText('MP Reiniciado')).toBeVisible()
    await expect(panel.getByRole('alert')).toHaveCount(0)
  }
})
