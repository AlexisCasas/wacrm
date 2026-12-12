// F3-03A late-cancellation requests and F3-04A recovery candidates, in a real browser against the real app + a disposable Supabase (synthetic data).
// RECOVERY_CANDIDATES_DISMISS_ENABLED is deliberately NOT set: dismissal must stay locked, as it is delivered.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/f3-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const admin = createClient(process.env.NEXT_PUBLIC_SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } })
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()

const LATE = '/logistics-audit/late-cancellations'
const CANDIDATES = '/logistics-audit/candidates'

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
const post = (page, path, payload) => page.evaluate(async ([p, body]) => {
  const r = await fetch(p, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) })
  return { status: r.status, body: await r.json().catch(() => ({})) }
}, [path, payload])
const get = (page, path) => page.evaluate(async (p) => {
  const r = await fetch(p, { cache: 'no-store' })
  return { status: r.status, body: await r.json().catch(() => ({})) }
}, path)

// Everything a request must never change, plus how many requests exist.
const business = () => sql(`
  select concat_ws('|',
    (select count(*) from public.order_cancellations),
    (select count(*) from public.order_payments where order_id = '${seed.orders.lateVoucher}'),
    (select string_agg(status || ':' || association, ',') from public.order_documents where order_id = '${seed.orders.lateVoucher}'),
    (select count(*) from public.messages),
    (select count(*) from public.order_shipments where order_id = '${seed.orders.lateVoucher}'))`)
const requests = () => Number(sql(`select count(*) from public.late_cancellation_requests where account_id = '${seed.accountA}'`))

async function choose(page, customer) {
  await page.getByLabel('Buscar pedido').fill(customer)
  await page.getByRole('button', { name: 'Buscar', exact: true }).click()
  await page.getByRole('button', { name: new RegExp(`^Elegir ${customer}`) }).click({ timeout: 30_000 })
}

test('late cancellation: Logistics registers a request once; nothing is cancelled, paid or sent', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await page.goto(LATE)
  await expect(page.getByText('Todavía no hay solicitudes.')).toBeVisible({ timeout: 30_000 })
  const before = business()

  await choose(page, 'Cliente Sin Voucher')
  await expect(page.getByText('corresponde la anulación habitual del pedido')).toBeVisible()
  await expect(page.getByRole('button', { name: 'Solicitar revisión' })).toHaveCount(0)
  await page.getByRole('button', { name: 'Cambiar pedido' }).click()

  await choose(page, 'Cliente Cancelacion')
  await page.getByLabel('Motivo de la solicitud').fill('el cliente ya no quiere el pedido')
  await page.getByRole('button', { name: 'Solicitar revisión' }).click()
  await expect(page.getByText(/Solicitud registrada\. Se abrió la incidencia AUD-12/)).toBeVisible({ timeout: 30_000 })
  await expect(page.getByRole('row').filter({ hasText: 'Cliente Cancelacion' })).toContainText('Con voucher o embalando')
  await page.screenshot({ path: `${SHOTS}/08-late-cancellation-requested.png`, fullPage: true })

  const again = await post(page, '/api/orders/late-cancellations', { order_id: seed.orders.lateVoucher, reason: 'otra vez', request_key: 'e2e-late-second' })
  expect(again.status, JSON.stringify(again.body)).toBe(200)
  expect(again.body.already_open).toBe(true)
  expect(requests()).toBe(1)
  expect(business()).toBe(before)
  await page.context().close()
})

test('late cancellation: observations are kept; a decision is only a record and only for a named approver', async ({ browser }) => {
  const page = await as(browser, 'sup')
  await page.goto(LATE)
  await page.getByRole('button', { name: 'Ver revisión' }).click({ timeout: 30_000 })
  const before = business()

  await expect(page.getByText('Las decisiones están desactivadas: falta definir quién puede aprobar.')).toBeVisible({ timeout: 30_000 })
  await expect(page.getByRole('button', { name: 'Registrar aprobación' })).toHaveCount(0)
  await page.getByLabel('Observación', { exact: true }).fill('el cliente confirma por teléfono')
  await page.getByRole('button', { name: 'Agregar observación' }).click()
  await expect(page.getByText(/General: el cliente confirma por teléfono/)).toBeVisible({ timeout: 30_000 })

  const id = sql(`select id from public.late_cancellation_requests where account_id = '${seed.accountA}'`)
  const decision = (key) => ({ decision: 'approved', reason: 'e2e', evidence: 'e2e', expected_version: 0, request_key: key })
  const off = await post(page, `/api/orders/late-cancellations/${id}/decision`, decision('e2e-late-decision-off'))
  expect(off.status, JSON.stringify(off.body)).toBe(403)

  // TEST-ONLY switch and approver, in the disposable database: nobody has been defined for real accounts.
  sql(`update public.late_cancellation_settings set decisions_enabled = true where account_id = '${seed.accountA}';
       insert into public.late_cancellation_approvers (account_id, user_id, approval_reference) values ('${seed.accountA}', '${seed.users.sup.id}', 'TEST-ONLY');`)
  const notNamed = await as(browser, 'logi')
  const refused = await post(notNamed, `/api/orders/late-cancellations/${id}/decision`, decision('e2e-late-decision-logi'))
  expect(refused.body.error).toBe('approver_required')
  await notNamed.context().close()

  await page.reload()
  await page.getByRole('button', { name: 'Ver revisión' }).click({ timeout: 30_000 })
  await page.getByLabel('Motivo', { exact: true }).fill('el cliente desiste')
  await page.getByLabel('Evidencia o sustento').fill('llamada registrada')
  await page.getByRole('button', { name: 'Registrar aprobación' }).click()
  await expect(page.getByText(/Aprobada: el cliente desiste — llamada registrada/)).toBeVisible({ timeout: 30_000 })
  await page.screenshot({ path: `${SHOTS}/08b-late-cancellation-decision.png`, fullPage: true })
  expect(business()).toBe(before)

  sql(`update public.late_cancellation_settings set decisions_enabled = false where account_id = '${seed.accountA}';`)
  await page.context().close()
})

test('late cancellation: commercial, another account and another origin are refused', async ({ browser }) => {
  const body = { order_id: seed.orders.lateVoucher, reason: 'no permitido', request_key: 'e2e-late-denied' }

  const commercial = await as(browser, 'comm')
  await commercial.goto(LATE)
  await expect(commercial.getByText('No tienes permiso para ver las solicitudes de cancelación tardía.')).toBeVisible({ timeout: 30_000 })
  expect((await get(commercial, '/api/orders/late-cancellations')).status).toBe(403)
  expect((await get(commercial, '/api/orders/late-cancellations/orders?q=Cliente')).status).toBe(403)
  expect((await post(commercial, '/api/orders/late-cancellations', body)).status).toBe(403)
  await commercial.context().close()

  const other = await as(browser, 'supB')
  await other.goto(LATE)
  await expect(other.getByText('Todavía no hay solicitudes.')).toBeVisible({ timeout: 30_000 })
  expect((await get(other, '/api/orders/late-cancellations/orders?q=Cliente')).body.orders).toEqual([])
  expect((await post(other, '/api/orders/late-cancellations', body)).status).toBe(404)
  await other.context().close()

  const sup = await as(browser, 'sup')
  const foreignOrigin = await sup.request.post('/api/orders/late-cancellations', { headers: { origin: 'https://evil.example.invalid', 'content-type': 'application/json' }, data: body })
  expect(foreignOrigin.status()).toBe(403)
  await sup.context().close()
  expect(requests()).toBe(1)
})

test('recovery candidates: read-only for Logistics, dismissal locked, invisible to the others', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await page.goto(CANDIDATES)
  const listed = await get(page, '/api/orders/recovery-candidates')
  expect(listed.status, JSON.stringify(listed.body)).toBe(200)
  const { id } = listed.body.candidates.find((c) => c.order_id === seed.orders.candidate)
  const candidate = page.getByRole('row').filter({ hasText: 'Cliente Candidato' })
  await expect(candidate).toContainText('No recojo en la agencia', { timeout: 30_000 })
  await expect(candidate).toContainText('Pendiente de revisión')
  await candidate.getByRole('button', { name: /^Ver candidato/ }).click()
  const detail = page.getByRole('dialog')
  await expect(detail).toContainText('La pantalla es solo de consulta', { timeout: 30_000 })
  await expect(detail.getByRole('button', { name: 'Apartar candidato' })).toBeDisabled()
  await expect(detail.getByLabel('Motivo para apartarlo')).toHaveCount(0)
  await page.screenshot({ path: `${SHOTS}/09-candidate-read-only.png` })
  const dismissal = await post(page, `/api/orders/recovery-candidates/${id}/dismiss`, { reason: 'no permitido' })
  expect(dismissal.status).toBe(403)
  expect(dismissal.body.error).toBe('dismiss_not_authorized')
  const after = await get(page, '/api/orders/recovery-candidates')
  expect(after.body.candidates.map((c) => [c.id, c.status])).toEqual([[id, 'identified']])
  await page.context().close()

  const commercial = await as(browser, 'comm')
  await commercial.goto(CANDIDATES)
  await expect(commercial.getByText('No tienes permiso para ver los candidatos de recuperación.')).toBeVisible({ timeout: 30_000 })
  expect((await get(commercial, `/api/orders/recovery-candidates/${id}`)).status).toBe(403)
  await commercial.context().close()

  const other = await as(browser, 'supB')
  await other.goto(CANDIDATES)
  await expect(other.getByText('No hay candidatos.')).toBeVisible({ timeout: 30_000 })
  expect((await get(other, `/api/orders/recovery-candidates/${id}`)).status).toBe(404)
  await other.context().close()
})

test('both screens disappear when their account switch is off', async ({ browser }) => {
  sql(`update public.late_cancellation_settings set requests_enabled = false where account_id = '${seed.accountA}';
       update public.recovery_candidate_settings set identification_enabled = false where account_id = '${seed.accountA}';`)
  const page = await as(browser, 'sup')
  await page.goto(LATE)
  await expect(page.getByText('Las solicitudes de cancelación tardía no están habilitadas para esta cuenta.')).toBeVisible({ timeout: 30_000 })
  await page.goto(CANDIDATES)
  await expect(page.getByText('Los candidatos de recuperación no están habilitados para esta cuenta.')).toBeVisible({ timeout: 30_000 })
  expect((await get(page, '/api/orders/recovery-candidates')).status).toBe(403)
  expect((await get(page, '/api/orders/late-cancellations')).status).toBe(403)
  expect((await admin.from('late_cancellation_requests').select('id').eq('account_id', seed.accountA)).data).toHaveLength(1)
  await page.context().close()
})
