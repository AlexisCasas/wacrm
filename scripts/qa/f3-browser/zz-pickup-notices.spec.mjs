// F3-02B pickup reminders in a real browser against the real app + a disposable Supabase (synthetic data). Runs LAST on purpose: it adds
// its own arrivals. Sending stays off: nothing leaves the runner.
import { test, expect } from '@playwright/test'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/f3-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const PAGE = '/logistics-audit/pickup-notices'

test.describe.configure({ mode: 'serial' })

async function as(browser, who) {
  const context = await browser.newContext({ viewport: { width: 1600, height: 950 }, colorScheme: 'dark', locale: 'es-PE' })
  const page = await context.newPage()
  await page.goto('/login')
  await page.locator('#email').fill(seed.users[who].email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
  return page
}
const get = (page, path) => page.evaluate(async (p) => {
  const r = await fetch(p, { cache: 'no-store' })
  return { status: r.status, body: await r.json().catch(() => ({})) }
}, path)

const arrival = (customer, days, number) => {
  const a = seed.accountA
  const u = seed.users.sup.id
  const id = sql(`
    with c as (insert into public.contacts (user_id, account_id, phone, name) values ('${u}', '${a}', '519988${number}', '${customer}') returning id),
         v as (insert into public.conversations (user_id, account_id, contact_id) select '${u}', '${a}', id from c returning id)
    insert into public.order_confirmations (account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    select '${a}', id, '${customer}', '900000000', 'Producto sintetico', 1, 50, 'Agencia sintetica', 'V', 'V', 'f3-notices-${number}', 'held' from v returning id`)
  const day = `((now() at time zone 'America/Lima')::date - ${days})`
  sql(`
    insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by) values ('${id}', '${a}', '${number}', 'QA12', '${u}');
    select public.apply_shipment_poll('${a}', '${id}', null, 1, now() - interval '2 seconds', now() - interval '2 seconds', 'cron', 'ok', 200, 10,
      'at_destination', jsonb_build_object('destino_fecha', ${day}::text), 'h', ${day}::timestamp at time zone 'UTC', null, false, null, now());`)
  return id
}
const outbound = () => sql(`select (select count(*) from public.messages)::text || '/' || (select count(*) from public.order_shipment_messages)::text`)

test('the account is off until someone switches it on', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await page.goto(PAGE)
  await expect(page.getByRole('alert').filter({ hasText: 'no están activados' })).toBeVisible({ timeout: 30_000 })
  await page.context().close()
})

test('logistics simulates and prepares D+12 and D+16; nothing is sent', async ({ browser }) => {
  arrival('Cliente Aviso D12', 12, '31310012')
  arrival('Cliente Aviso D16', 16, '31310016')
  sql(`insert into public.shalom_pickup_notice_settings (account_id, enabled, notify_from) values ('${seed.accountA}', true, '2020-01-01')`)
  const before = outbound()
  const page = await as(browser, 'logi')
  await page.goto(PAGE)
  await expect(page.getByRole('status', { name: 'Estado del envío' })).toContainText('Envío real desactivado', { timeout: 30_000 })
  await expect(page.getByRole('button', { name: /^(enviar|aprobar|activar)/i })).toHaveCount(0)

  await page.getByRole('button', { name: 'Simular' }).click()
  const simulation = page.getByRole('region', { name: 'Resultado de la simulación' })
  await expect(simulation).toContainText('Cliente Aviso D12', { timeout: 30_000 })
  await expect(simulation).toContainText('Cliente Aviso D16')
  expect(sql(`select count(*) from public.shalom_pickup_notices`)).toBe('0')

  await page.getByRole('button', { name: 'Preparar avisos' }).click()
  const d12 = page.getByRole('listitem', { name: 'Cliente Aviso D12 · Recordatorio D+12' })
  await expect(d12).toContainText('Bloqueado', { timeout: 30_000 })
  await expect(d12).toContainText('Falta aprobar este aviso')
  await expect(d12).toContainText('Sin plantilla configurada')
  await expect(page.getByRole('listitem', { name: 'Cliente Aviso D16 · Recordatorio D+16' })).toBeVisible()
  await d12.getByRole('button', { name: 'Historial' }).click()
  await expect(d12.getByRole('list', { name: 'Historial' })).toContainText('Preparado')
  await page.screenshot({ path: `${SHOTS}/pickup-notices-blocked.png`, fullPage: true })

  // preparing again adds nothing
  const count = sql(`select count(*) from public.shalom_pickup_notices`)
  await page.getByRole('button', { name: 'Preparar avisos' }).click()
  await expect(page.getByText(/Preparados: 0 nuevos/)).toBeVisible({ timeout: 30_000 })
  expect(sql(`select count(*) from public.shalom_pickup_notices`)).toBe(count)
  expect(outbound()).toBe(before)

  // the runner exists but is off on this server
  const tick = await page.request.get('/api/orders/pickup-notices/runner', { headers: { 'x-cron-secret': process.env.AUTOMATION_CRON_SECRET } })
  expect(await tick.json()).toEqual({ enabled: false })
  await page.context().close()
})

test('commercial and another account see nothing', async ({ browser }) => {
  const id = sql(`select id from public.shalom_pickup_notices order by id limit 1`)
  const comm = await as(browser, 'comm')
  await comm.goto(PAGE)
  await expect(comm.getByRole('alert').filter({ hasText: 'Solo Logística' })).toBeVisible({ timeout: 30_000 })
  expect((await get(comm, '/api/orders/pickup-notices')).status).toBe(403)
  expect((await get(comm, `/api/orders/pickup-notices/${id}`)).status).toBe(403)
  await comm.context().close()

  sql(`insert into public.shalom_pickup_notice_settings (account_id, enabled, notify_from) values ('${seed.accountB}', true, '2020-01-01')`)
  const other = await as(browser, 'supB')
  await other.goto(PAGE)
  await expect(other.getByRole('button', { name: 'Preparar avisos' })).toBeVisible({ timeout: 30_000 })
  const list = await get(other, '/api/orders/pickup-notices')
  expect(list.body.notices).toEqual([])
  expect((await get(other, `/api/orders/pickup-notices/${id}`)).status).toBe(404)
  await other.context().close()
})
