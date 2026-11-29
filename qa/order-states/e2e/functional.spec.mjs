// Realtime and reconnection are NOT covered: the QA stack has no Realtime service.
import { test, expect } from '@playwright/test'
import { STATES, FINANCIAL, sql, cobranza, expectedOrders, expectedChats, nonEmpty, login, apiOrders, orderRows, chatRow, chatNames, previews, openInbox, pick } from './helpers.mjs'

const LIST = /\/rest\/v1\/(conversations|rpc\/inbox_conversations_by_order_state)\?.*contact(%3A|:)contacts/

test('Pedidos API: every state, collection filter and combination', async ({ page }) => {
  await login(page, 'logistica')
  for (const state of Object.keys(STATES)) {
    expect(await apiOrders(page, { state })).toEqual(nonEmpty(expectedOrders(`e.state = '${state}'`)))
    for (const financial of Object.keys(FINANCIAL)) {
      expect(await apiOrders(page, { state, financial })).toEqual(nonEmpty(expectedOrders(`e.state = '${state}' and ${cobranza(financial, 'e.financial')}`)))
    }
  }
  for (const financial of Object.keys(FINANCIAL)) {
    expect(await apiOrders(page, { financial })).toEqual(nonEmpty(expectedOrders(cobranza(financial, 'e.financial'))))
  }
  expect((await page.request.get('/api/orders/confirmed?state=nope')).status()).toBe(400)
})

test('Pedidos API: cursor paging and search combined with filters', async ({ page }) => {
  await login(page, 'logistica')
  const inTransit = nonEmpty(expectedOrders(`e.state = 'in_transit'`))
  expect(inTransit.length).toBeGreaterThan(3) // more than one page of 3
  expect(await apiOrders(page, { state: 'in_transit' }, 3)).toEqual(inTransit)
  expect(await apiOrders(page, { state: 'confirmed', q: 'QA 001' })).toEqual(['QA 001'])
  expect(await apiOrders(page, { state: 'at_destination', financial: 'partially_paid', q: 'QA multi' })).toEqual(['QA multi reciente'])
  expect(await apiOrders(page, { state: 'finalized', q: 'QA 001' })).toEqual([])
})

test('Pedidos screen: Estado + Cobranza, clear and En abandono', async ({ page }) => {
  await login(page, 'logistica')
  await page.goto('/confirmed-orders')
  await expect.poll(async () => (await orderRows(page)).length).toBeGreaterThan(0)
  // Exact accessible names: "Filtrar por estado" is also a substring of the integration filter "Filtrar por estado de integración".
  const stateFilter = page.getByLabel('Filtrar por estado', { exact: true })
  const financialFilter = page.getByLabel('Filtrar por cobranza', { exact: true })
  await stateFilter.click()
  await page.getByRole('option', { name: STATES.at_destination, exact: true }).click()
  await financialFilter.click()
  await page.getByRole('option', { name: FINANCIAL.partially_paid, exact: true }).click()
  const want = nonEmpty(expectedOrders(`e.state = 'at_destination' and e.financial = 'partially_paid'`))
  await expect.poll(() => orderRows(page)).toEqual(want)
  await page.getByRole('button', { name: 'Limpiar filtros' }).click()
  await expect(stateFilter).toContainText('Todos')
  await expect.poll(async () => (await orderRows(page)).length).toBeGreaterThan(want.length)
  await page.getByRole('button', { name: /^En abandono \(1\)$/ }).click()
  await expect.poll(() => orderRows(page)).toEqual(['QA abandono'])
})

// Positive proof first: the Inbox asked the database and was told "false". Without it, a page that failed to load would pass.
for (const who of ['comercial', 'sinarea', 'viewer', 'flagoff']) {
  test(`Access: ${who} is refused the order-state filters and chips`, async ({ page }) => {
    const chipCalls = []
    page.on('request', (r) => { if (/rpc\/inbox_conversation(s_by)?_order_state/.test(r.url())) chipCalls.push(r.url()) })
    await login(page, who)
    const answer = page.waitForResponse((r) => r.url().includes('/rest/v1/rpc/order_logistics_access') && r.request().method() === 'POST')
    await page.goto('/inbox')
    const response = await answer
    expect(response.status()).toBe(200)
    expect(await response.json()).toBe(false)
    await expect(page.getByPlaceholder('Buscar conversaciones...')).toBeVisible()
    await page.waitForTimeout(3000) // longer than the 250 ms chip debounce
    await expect(page.getByRole('button', { name: 'Estado', exact: true })).toHaveCount(0)
    await expect(page.getByRole('button', { name: 'Cobranza', exact: true })).toHaveCount(0)
    expect(chipCalls).toEqual([])
  })
}

test('Access: another account sees only its own order', async ({ page }) => {
  await login(page, 'otracuenta')
  // Without Estado the table is read directly; with Estado the rows come from confirmed_orders_by_ui_status. A failure shows which of the two diverged.
  expect(await apiOrders(page, {})).toEqual(['QA otra cuenta'])
  expect(await apiOrders(page, { state: 'in_transit' })).toEqual(['QA otra cuenta'])
})

test('Access: order-state RPCs over HTTP, per role and anonymous', async ({ request }) => {
  const account = sql('select a from qa.ids')
  const anon = process.env.QA_ANON_KEY
  const rpc = (token) => request.post('http://gw:8000/rest/v1/rpc/inbox_conversations_by_order_state', {
    headers: { apikey: anon, authorization: `Bearer ${token}` }, data: { p_account_id: account },
  })
  const refused = await rpc(anon)
  expect([401, 403]).toContain(refused.status())
  expect((await refused.json()).code).toBe('42501') // permission denied, not a missing function or a broken gateway
  const total = Number(sql('select count(*) from qa.expected_conversation'))
  for (const who of ['logistica', 'supervisor', 'comercial', 'viewer', 'sinarea', 'otracuenta', 'flagoff', 'owner']) {
    const auth = await request.post('http://gw:8000/auth/v1/token?grant_type=password', {
      headers: { apikey: anon }, data: { email: `${who}@qa.example.invalid`, password: process.env.QA_PASSWORD },
    })
    expect(auth.status()).toBe(200)
    const res = await rpc((await auth.json()).access_token)
    expect(res.status()).toBe(200)
    const rows = await res.json()
    if (['logistica', 'supervisor'].includes(who)) expect(rows.length, who).toBe(total)
    else expect(rows, who).toEqual([])
  }
})

for (const who of ['logistica', 'supervisor']) {
  test(`Inbox: ${who} loads the list exactly once`, async ({ page }) => {
    const loads = []
    page.on('request', (r) => { if (LIST.test(r.url())) loads.push(r.url()) })
    await openInbox(page, who)
    await page.waitForTimeout(5000)
    expect(loads).toHaveLength(1)
  })
}

test('Inbox: chips of the representative order, none without an order', async ({ page }) => {
  await openInbox(page)
  for (const [name, state, financial] of [['QA 007', STATES.confirmed, FINANCIAL.unpaid], ['QA multi abierto', STATES.in_transit, FINANCIAL.unpaid], ['QA multi reciente', STATES.at_destination, FINANCIAL.partially_paid]]) {
    await expect(chatRow(page, name).getByTitle('Estado', { exact: true })).toHaveText(state)
    await expect(chatRow(page, name).getByTitle('Cobranza', { exact: true })).toHaveText(financial)
  }
  await expect(chatRow(page, 'QA 001').getByTitle('Estado', { exact: true })).toHaveText(STATES.confirmed)
  await expect(chatRow(page, 'QA 001').getByTitle('Cobranza', { exact: true })).toHaveCount(0)
  // The chat without an order is in the Commercial stage and is not visible to Logistics.
  await expect(chatRow(page, 'QA sin pedido 101')).toHaveCount(0)
})

test('Inbox: Supervisor sees a chat without an order and no order-state chip', async ({ page }) => {
  await openInbox(page, 'supervisor')
  await expect(chatRow(page, 'QA sin pedido 101')).toHaveCount(1)
  await expect(chatRow(page, 'QA sin pedido 101').getByTitle('Estado', { exact: true })).toHaveCount(0)
  await expect(chatRow(page, 'QA sin pedido 101').getByTitle('Cobranza', { exact: true })).toHaveCount(0)
})

test('Inbox: Estado, Cobranza, combination and clear', async ({ page }) => {
  await openInbox(page)
  // Logistics sees only conversations handed off to the logistics stage (those with orders).
  const total = Number(sql('select count(*) from qa.expected_conversation'))
  await expect(previews(page)).toHaveCount(total)
  const all = await chatNames(page)
  await pick(page, 'Estado', STATES.in_transit)
  await expect.poll(() => chatNames(page)).toEqual(nonEmpty(expectedChats(`e.state = 'in_transit'`)))
  await pick(page, 'Cobranza', FINANCIAL.balance)
  await expect.poll(() => chatNames(page)).toEqual(nonEmpty(expectedChats(`e.state = 'in_transit' and ${cobranza('balance', 'e.financial')}`)))
  await pick(page, 'Estado', 'Todos')
  await expect.poll(() => chatNames(page)).toEqual(nonEmpty(expectedChats(cobranza('balance', 'e.financial'))))
  await page.getByRole('button', { name: 'Limpiar todo' }).click()
  await expect.poll(() => chatNames(page)).toEqual(all)
})

test('Inbox: search combined with a filter', async ({ page }) => {
  await openInbox(page)
  await page.getByPlaceholder('Buscar conversaciones...').fill('QA multi')
  await expect.poll(() => chatNames(page)).toEqual(['QA multi abierto', 'QA multi reciente'])
  await pick(page, 'Estado', STATES.at_destination)
  await expect.poll(() => chatNames(page)).toEqual(['QA multi reciente'])
})

// External changes: written straight to the QA database, as a worker or another user would. No provider is called.
// They run LAST and are not reverted (history guards may refuse deletes; the database is discarded).
test('Inbox: a cached chip does not hide a chat whose state changed', async ({ page }) => {
  await openInbox(page)
  await expect(chatRow(page, 'QA 001').getByTitle('Estado', { exact: true })).toHaveText(STATES.confirmed)
  sql(`insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by, logistic_status)
       select o.id, o.account_id, '95000001', 'QAEXT', (select owner from qa.ids), 'in_transit'
       from public.order_confirmations o where o.customer_name = 'QA 001'`)
  await pick(page, 'Estado', STATES.in_transit)
  await expect(chatRow(page, 'QA 001').getByTitle('Estado', { exact: true })).toHaveText(STATES.in_transit)
})

test('Inbox: a collection change is reflected by the filter and the chip', async ({ page }) => {
  await openInbox(page)
  await expect(chatRow(page, 'QA 007').getByTitle('Cobranza', { exact: true })).toHaveText(FINANCIAL.unpaid)
  sql(`update public.order_financials set financial_status = 'paid', paid_confirmed = 100, paid_at = now(), version = version + 1
       where order_id in (select id from public.order_confirmations where customer_name = 'QA 007')`)
  await pick(page, 'Cobranza', FINANCIAL.paid)
  await expect(chatRow(page, 'QA 007').getByTitle('Cobranza', { exact: true })).toHaveText(FINANCIAL.paid)
})
