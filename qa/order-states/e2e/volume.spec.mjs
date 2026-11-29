// 3000 extra orders. Correctness at volume plus measurements; no pass/fail threshold is set until the owner defines one.
import { test, expect } from '@playwright/test'
import { STATES, expectedOrders, login, apiOrders, chatRow, openInbox, pick } from './helpers.mjs'

test('Pedidos: complete paging of a large state, without duplicates', async ({ page }) => {
  await login(page, 'logistica')
  expect(await apiOrders(page, { state: 'in_transit' })).toEqual(expectedOrders(`e.state = 'in_transit'`))
})

test('Inbox: a filter finds the oldest chat, beyond the first page', async ({ page }) => {
  await openInbox(page)
  await expect(chatRow(page, 'QA antiguo')).toHaveCount(0)
  await pick(page, 'Estado', STATES.in_transit)
  await pick(page, 'Cobranza', 'Pagado')
  await expect(chatRow(page, 'QA antiguo')).toHaveCount(1, { timeout: 120_000 })
})

test('Timings of the first filtered page', async ({ page }) => {
  await login(page, 'logistica')
  const timings = {}
  for (const state of Object.keys(STATES)) {
    const start = Date.now()
    expect((await page.request.get(`/api/orders/confirmed?state=${state}`)).status()).toBe(200)
    timings[state] = Date.now() - start
  }
  console.log('TIMINGS_MS', JSON.stringify(timings))
})
