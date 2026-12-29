// "Derivar a Comercial" on a confirmed order OLDER than the account's visibility cutoff, in a real browser against the real app + a disposable
// Supabase (synthetic data only). Run by .github/workflows/f3-browser-qa.yml. Runs last: it sets a cutoff on the account and removes it again.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/f3-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()

const DERIVED = 'Cliente Derivado Antiguo'
const PLAIN = 'Cliente Antiguo Sin Derivar'
const CONFIRMED_AT = '2000-01-10 12:00:00+00'
const made = {}

test.describe.configure({ mode: 'serial' })

function oldOrder(customer, phone) {
  const [order, conversation] = sql(`
    with c as (insert into public.contacts (user_id, account_id, phone, name) values ('${seed.users.sup.id}', '${seed.accountA}', '${phone}', '${customer}') returning id),
         v as (insert into public.conversations (user_id, account_id, contact_id, last_message_at) select '${seed.users.sup.id}', '${seed.accountA}', id, now() from c returning id, contact_id),
         o as (insert into public.order_confirmations (account_id, contact_id, conversation_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
               select '${seed.accountA}', contact_id, id, '${CONFIRMED_AT}', '${customer}', '000000000', 'Producto sintetico', 1, 10, 'Destino sintetico', 'Vendedor', 'Vendedor', 'derive-e2e-${phone}', 'held' from v
               returning id, conversation_id)
    select id || ' ' || conversation_id from o`).split(' ')
  sql(`insert into public.conversation_routing (conversation_id, account_id, stage) values ('${conversation}', '${seed.accountA}', 'logistics')
       on conflict (conversation_id) do update set stage = 'logistics'`)
  return { order, conversation }
}

// Everything the derivation must leave exactly as it was.
const snapshot = () => sql(`
  select jsonb_build_object(
    'orders', (select jsonb_agg(to_jsonb(o) order by o.id) from public.order_confirmations o where o.conversation_id = '${made.derived.conversation}'),
    'financials', (select jsonb_agg(to_jsonb(f)) from public.order_financials f where f.order_id = '${made.derived.order}'),
    'payments', (select jsonb_agg(to_jsonb(p) order by p.id) from public.order_payments p where p.order_id = '${made.derived.order}'),
    'logistics', (select jsonb_agg(to_jsonb(l)) from public.order_logistics l where l.order_id = '${made.derived.order}'),
    'shipment', (select jsonb_agg(to_jsonb(s)) from public.order_shipments s where s.order_id = '${made.derived.order}'))::text`)

async function as(browser, who) {
  const context = await browser.newContext({ viewport: { width: 1600, height: 950 }, locale: 'es-PE' })
  const page = await context.newPage()
  await page.goto('/login')
  await page.locator('#email').fill(seed.users[who].email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
  return page
}
const status = (page, path) => page.evaluate(async (p) => (await fetch(p, { cache: 'no-store' })).status, path)

/** What the database itself lets this user read (row-level security), independent of any screen. */
async function visibleConversations(who, id) {
  const client = createClient(process.env.NEXT_PUBLIC_SUPABASE_URL, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY, { auth: { persistSession: false } })
  const signed = await client.auth.signInWithPassword({ email: seed.users[who].email, password: seed.password })
  if (signed.error) throw signed.error
  const read = await client.from('conversations').select('id').eq('id', id)
  if (read.error) throw read.error
  return read.data.length
}

async function searchList(page, customer) {
  await page.goto('/confirmed-orders')
  await expect(page.getByRole('heading', { level: 2, name: 'Pedidos confirmados' })).toBeVisible({ timeout: 30_000 })
  const answered = page.waitForResponse((r) => r.url().includes('/api/orders/confirmed?') && r.url().includes('q='), { timeout: 30_000 })
  await page.getByRole('textbox', { name: 'Buscar pedidos' }).or(page.getByRole('searchbox', { name: 'Buscar pedidos' })).fill(customer)
  return (await (await answered).json()).orders.map((o) => o.id)
}

test.beforeAll(() => {
  made.derived = oldOrder(DERIVED, '00000000001')
  made.plain = oldOrder(PLAIN, '00000000002')
  sql(`update public.order_integration_settings set confirmed_orders_visible_from = '2001-01-01 00:00:00+00' where account_id = '${seed.accountA}'`)
})
test.afterAll(() => {
  sql(`update public.order_integration_settings set confirmed_orders_visible_from = null where account_id = '${seed.accountA}'`)
})

test('before deriving: the old order is hidden and Comercial cannot see the chat', async ({ browser }) => {
  const logi = await as(browser, 'logi')
  expect(await searchList(logi, DERIVED)).toEqual([])
  expect(await status(logi, `/api/orders/confirmed/${made.derived.order}`)).toBe(404)
  expect(await visibleConversations('comm', made.derived.conversation)).toBe(0)
  await logi.context().close()
})

test('Logistica derives from the chat: only the routing and its audit event change', async ({ browser }) => {
  const before = snapshot()
  const page = await as(browser, 'logi')
  await page.goto(`/inbox?c=${made.derived.conversation}`)
  await page.getByRole('button', { name: 'Derivar a Comercial' }).click({ timeout: 30_000 })
  await page.getByRole('dialog').getByRole('button', { name: 'Derivar', exact: true }).click()
  await expect(page.getByTestId('routing-shared')).toBeVisible({ timeout: 30_000 })
  await page.screenshot({ path: `${SHOTS}/derive-01-logistics-chat.png`, fullPage: true })

  expect(sql(`select stage from public.conversation_routing where conversation_id = '${made.derived.conversation}'`)).toBe('shared')
  expect(sql(`select count(*) from public.conversation_routing_events where conversation_id = '${made.derived.conversation}' and reason = 'derived_to_commercial'`)).toBe('1')
  expect(snapshot()).toBe(before) // same confirmed_at, no second order, payments / guide / logistics untouched
  await page.context().close()
})

test('Logistica: the old derived order is back, opens and keeps its state and actions; the other stays hidden', async ({ browser }) => {
  const page = await as(browser, 'logi')
  expect(await searchList(page, PLAIN)).toEqual([])
  expect(await status(page, `/api/orders/confirmed/${made.plain.order}`)).toBe(404)

  expect(await searchList(page, DERIVED)).toEqual([made.derived.order])
  await expect(page.getByRole('button', { name: `Quitar de la lista el pedido de ${DERIVED}` })).toBeVisible()
  await page.getByRole('button', { name: `Ver el pedido de ${DERIVED}` }).click()
  const detail = page.getByLabel('Detalle del pedido')
  await expect(detail).toContainText('Confirmado', { timeout: 30_000 })
  const openChat = detail.getByRole('button', { name: 'Abrir conversación' })
  await expect(openChat).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/derive-02-logistics-order.png`, fullPage: true })
  await openChat.click()
  await expect(page).toHaveURL(new RegExp(`/inbox\\?c=${made.derived.conversation}`), { timeout: 30_000 })
  await expect(page.getByTestId('routing-shared')).toBeVisible({ timeout: 30_000 })
  expect(await visibleConversations('logi', made.derived.conversation)).toBe(1)
  await page.context().close()
})

test('Comercial: sees and opens the shared chat, gets no access to Pedidos confirmados', async ({ browser }) => {
  const page = await as(browser, 'comm')
  expect(await visibleConversations('comm', made.derived.conversation)).toBe(1)
  expect(await visibleConversations('comm', made.plain.conversation)).toBe(0)
  await page.goto(`/inbox?c=${made.derived.conversation}`)
  await expect(page.getByTestId('routing-shared')).toBeVisible({ timeout: 30_000 })
  await expect(page.getByRole('button', { name: 'Derivar a Comercial' })).toHaveCount(0)
  await page.screenshot({ path: `${SHOTS}/derive-03-commercial-chat.png`, fullPage: true })
  expect(await status(page, '/api/orders/confirmed')).toBe(403)
  expect(await status(page, `/api/orders/confirmed/${made.derived.order}`)).toBe(403)
  await page.context().close()
})
