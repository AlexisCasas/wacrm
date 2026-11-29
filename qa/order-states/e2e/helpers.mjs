import { execFileSync } from 'node:child_process'
import { expect } from '@playwright/test'

export const STATES = { confirmed: 'Confirmado', processed: 'Procesados', in_transit: 'En tránsito', at_destination: 'En destino', not_found: 'No encontrado en Shalom', finalized: 'Finalizado' }
export const FINANCIAL = { balance: 'Con saldo', unpaid: 'Sin pagar', partially_paid: 'Pago parcial', paid: 'Pagado' }

export const sql = (q) => execFileSync('psql', [process.env.QA_DB_URL, '-v', 'ON_ERROR_STOP=1', '-Atc', q], { encoding: 'utf8' }).trim()
const lines = (text) => text.split('\n').filter(Boolean).sort()
export const cobranza = (f, column) => (f === 'balance' ? `${column} in ('unpaid','partially_paid')` : `${column} = '${f}'`)
export const expectedOrders = (where) => lines(sql(`select e.customer from qa.expected e join public.order_confirmations o on o.id = e.order_id
  where o.account_id = (select a from qa.ids) and ${where}`))
export const expectedChats = (where) => lines(sql(`select e.name from qa.expected_conversation e where ${where}`))
// An empty oracle would let an empty screen pass.
export const nonEmpty = (list) => {
  expect(list.length, 'the oracle must not be empty').toBeGreaterThan(0)
  return list
}

export async function login(page, who) {
  await page.goto('/login')
  await page.locator('#email').fill(`${who}@qa.example.invalid`)
  await page.locator('#password').fill(process.env.QA_PASSWORD)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'))
}

// Follows the cursor and returns the customer names of every page; no order may appear twice.
export async function apiOrders(page, params, limit = 50) {
  const names = []
  const ids = new Set()
  let cursor = null
  do {
    const query = new URLSearchParams({ ...params, limit: String(limit), ...(cursor ? { cursor } : {}) })
    const res = await page.request.get(`/api/orders/confirmed?${query}`)
    expect(res.status()).toBe(200)
    const body = await res.json()
    for (const o of body.orders) {
      expect(ids.has(o.id)).toBe(false)
      ids.add(o.id)
      names.push(o.customer_name)
    }
    cursor = body.next_cursor
  } while (cursor)
  return names.sort()
}

// Customer names of the rows of "Pedidos confirmados" (one <li> per order, the name is its <p class="break-words">).
export const orderRows = async (page) =>
  (await page.locator('section[aria-labelledby="confirmed-orders-title"] li p.break-words').allInnerTexts()).sort()

export const chatRow = (page, name) => page.getByRole('button').filter({ has: page.getByText(name, { exact: true }) })
// Read from the message preview, which only the Inbox list shows (user names also start with "QA").
const PREVIEW = /^Mensaje sintético QA [^\n]*$/
export const previews = (page) => page.getByText(PREVIEW)
export const chatNames = async (page) => (await previews(page).allInnerTexts()).map((t) => t.replace('Mensaje sintético ', '')).sort()

export async function openInbox(page, who = 'logistica') {
  await login(page, who)
  await page.goto('/inbox')
  await expect(page.getByRole('button', { name: 'Estado', exact: true })).toBeVisible()
  await expect(previews(page).first()).toBeVisible()
}

// The trigger is labelled "Estado" / "Cobranza" whatever its current value.
export async function pick(page, filter, option) {
  await page.getByRole('button', { name: filter, exact: true }).click()
  await page.getByRole('menuitem', { name: option, exact: true }).click()
}
