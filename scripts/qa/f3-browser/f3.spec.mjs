// F3-02 non-pickup tray and F3-03 recorded refunds, in a real browser against the real app + a disposable Supabase (synthetic data).
// Run by .github/workflows/f3-browser-qa.yml.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/f3-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const admin = createClient(process.env.NEXT_PUBLIC_SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } })
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const rows = async (query) => { const r = await query; if (r.error) throw new Error(JSON.stringify(r.error)); return r.data }

// valid 1x1 PNG (the server sniffs the real bytes); a different trailing tag gives a different content hash
const png = (tag) => Buffer.concat([Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c6360f8cfc0f00000030001015c9c6f940000000049454e44ae426082', 'hex'), Buffer.from(tag)])
const file = (name, tag) => ({ name, mimeType: 'image/png', buffer: png(tag) })

test.use({ viewport: { width: 1600, height: 950 }, colorScheme: 'dark', locale: 'es-PE' })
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
// A POST exactly as the page would send it (same origin, session cookies).
const post = (page, path, payload) => page.evaluate(async ([p, body]) => {
  const r = await fetch(p, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) })
  return { status: r.status, body: await r.json().catch(() => ({})) }
}, [path, payload])
const get = (page, path) => page.evaluate(async (p) => {
  const r = await fetch(p, { cache: 'no-store' })
  return { status: r.status, body: await r.json().catch(() => ({})) }
}, path)

const TRAY = '/logistics-audit/non-pickup-aging'
const row = (page, customer) => page.getByRole('row').filter({ hasText: customer })
async function openTray(page) {
  await page.goto(TRAY)
  await expect(page.getByRole('heading', { name: 'Seguimiento de no recogidos' })).toBeVisible({ timeout: 30_000 })
}
async function manage(page, customer, action, reason, extra) {
  await row(page, customer).getByRole('button', { name: 'Gestionar' }).click()
  const form = page.getByRole('region', { name: 'Gestionar caso' })
  await form.getByLabel('Acción de seguimiento').selectOption({ label: action })
  if (extra) await extra(form)
  await form.getByLabel('Motivo').fill(reason)
  await form.getByRole('button', { name: 'Confirmar', exact: true }).click()
  await expect(form).toHaveCount(0, { timeout: 30_000 })
}
const actionsOf = async (page, customer) => {
  await row(page, customer).getByRole('button', { name: 'Gestionar' }).click()
  const form = page.getByRole('region', { name: 'Gestionar caso' })
  const options = await form.getByLabel('Acción de seguimiento').locator('option').allTextContents()
  await form.getByRole('button', { name: 'Cerrar' }).click()
  return options
}
const caseId = async () => (await rows(admin.from('non_pickup_cases').select('id,management_status,row_version').eq('order_id', seed.orders.d30)))[0]

test('tray: reached from Confirmados; D+19 stays out; open, refer to a colleague', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await page.goto('/confirmed-orders')
  await page.getByRole('link', { name: 'Seguimiento D+20 / D+30' }).click({ timeout: 30_000 })
  await expect(page).toHaveURL(new RegExp(`${TRAY}$`))
  await expect(row(page, 'Cliente D20')).toContainText('En evaluación de oferta', { timeout: 30_000 })
  await expect(row(page, 'Cliente D30')).toContainText('En abandono')
  await expect(row(page, 'Cliente D19')).toHaveCount(0)
  await page.screenshot({ path: `${SHOTS}/01-tray-d20-d30.png`, fullPage: true })

  await row(page, 'Cliente D30').getByRole('button', { name: 'Abrir caso' }).click()
  const form = page.getByRole('region', { name: 'Gestionar caso' })
  await form.getByLabel('Motivo').fill('cliente no responde')
  await form.getByRole('button', { name: 'Confirmar', exact: true }).click()
  await expect(row(page, 'Cliente D30')).toContainText('En revisión', { timeout: 30_000 })

  await manage(page, 'Cliente D30', 'Derivar a un compañero', 'turno de tarde', (f) => f.getByLabel('Compañero').selectOption({ label: seed.users.logi2.fullName }))
  await expect(row(page, 'Cliente D30')).toContainText(`A cargo: ${seed.users.logi2.fullName}`)
  await page.screenshot({ path: `${SHOTS}/02-referred.png`, fullPage: true })
  await page.context().close()
})

test('tray: the colleague sees the shared case, returns the parcel with evidence and resolves it', async ({ browser }) => {
  const page = await as(browser, 'logi2')
  await openTray(page)
  await expect(row(page, 'Cliente D30')).toContainText('Derivado', { timeout: 30_000 })
  await manage(page, 'Cliente D30', 'Iniciar retorno', 'se pide a la agencia')
  await expect(row(page, 'Cliente D30')).toContainText('En retorno')
  await manage(page, 'Cliente D30', 'Confirmar retorno físico', 'llego a almacen', async (f) => {
    await f.getByLabel('Evidencia del retorno').setInputFiles(file('retorno.png', 'return-proof'))
    await f.getByLabel('Estado del paquete').selectOption({ label: 'Dañado' })
  })
  // returned is still pending work
  await expect(row(page, 'Cliente D30')).toContainText('Retornado')

  const current = await caseId()
  const receipt = await get(page, `/api/orders/non-pickup/${current.id}/receipt`)
  expect(receipt.status).toBe(200)
  expect(receipt.body.condition).toBe('damaged')
  expect((await page.request.get(receipt.body.url)).status()).toBe(200)
  expect(JSON.stringify(receipt.body)).not.toContain('storage_path')

  await manage(page, 'Cliente D30', 'Marcar Atendido / Solucionado', 'paquete recibido y revisado')
  await expect(row(page, 'Cliente D30')).toHaveCount(0)
  await page.getByLabel('Filtrar seguimiento').selectOption({ label: 'Solucionados / histórico' })
  await expect(row(page, 'Cliente D30')).toContainText('Solucionado', { timeout: 30_000 })

  // Logistics cannot reopen: no control, and the server refuses a direct request
  await expect(row(page, 'Cliente D30').getByRole('button', { name: 'Gestionar' })).toHaveCount(0)
  const solved = await caseId()
  const refused = await post(page, `/api/orders/non-pickup/${solved.id}/actions`, { action: 'reopen', expected_version: solved.row_version, request_key: 'e2e-reopen-logi', reason: 'no permitido' })
  expect(refused.status).toBe(403)
  expect((await caseId()).management_status).toBe('resolved')
  await page.context().close()
})

test('tray: the Supervisor reopens with a reason and the history keeps every step', async ({ browser }) => {
  const page = await as(browser, 'sup')
  await openTray(page)
  await page.getByLabel('Filtrar seguimiento').selectOption({ label: 'Solucionados / histórico' })
  await expect(row(page, 'Cliente D30')).toBeVisible({ timeout: 30_000 })
  expect(await actionsOf(page, 'Cliente D30')).toEqual(['Reabrir'])
  await manage(page, 'Cliente D30', 'Reabrir', 'el cliente volvio a escribir')
  await page.getByLabel('Filtrar seguimiento').selectOption({ label: 'Pendientes' })
  await expect(row(page, 'Cliente D30')).toBeVisible({ timeout: 30_000 })

  await row(page, 'Cliente D30').getByRole('button', { name: 'Historial' }).click()
  const history = page.getByRole('region', { name: 'Historial del caso' })
  await expect(history.getByRole('listitem')).toHaveCount(6, { timeout: 30_000 })
  for (const text of ['cliente no responde', 'turno de tarde', 'se pide a la agencia', 'llego a almacen', 'paquete recibido y revisado', 'el cliente volvio a escribir']) {
    await expect(history).toContainText(text)
  }
  for (const person of [seed.users.logi, seed.users.logi2, seed.users.sup]) await expect(history).toContainText(person.fullName)
  await expect(history.getByRole('button', { name: 'Ver evidencia' })).toHaveCount(1)
  await page.screenshot({ path: `${SHOTS}/03-history-reopened.png`, fullPage: true })
  await page.context().close()
})

test('tray: commercial and another account get nothing', async ({ browser }) => {
  const current = await caseId()
  const action = { action: 'resolve', expected_version: current.row_version, request_key: 'e2e-foreign-resolve', reason: 'ajeno' }

  const commercial = await as(browser, 'comm')
  await commercial.goto(TRAY)
  await expect(commercial.getByText('No tienes permiso para consultar este seguimiento.')).toBeVisible({ timeout: 30_000 })
  expect((await get(commercial, '/api/orders/non-pickup?filter=active')).status).toBe(403)
  expect((await post(commercial, `/api/orders/non-pickup/${current.id}/actions`, action)).status).toBe(403)
  expect((await get(commercial, `/api/orders/non-pickup/${current.id}/receipt`)).status).toBe(403)
  await commercial.context().close()

  const other = await as(browser, 'supB')
  await openTray(other)
  await expect(other.getByText('No hay casos para este filtro.')).toBeVisible({ timeout: 30_000 })
  const history = await get(other, `/api/orders/non-pickup/${current.id}/history`)
  expect(history.status === 404 || (history.body.events ?? []).length === 0).toBe(true)
  expect((await get(other, `/api/orders/non-pickup/${current.id}/receipt`)).status).toBe(404)
  expect((await post(other, `/api/orders/non-pickup/${current.id}/actions`, action)).status).toBeGreaterThanOrEqual(400)
  expect(await caseId()).toEqual(current)
  await other.screenshot({ path: `${SHOTS}/04-other-account-empty.png`, fullPage: true })
  await other.context().close()
})

const ADVANCES = '/logistics-audit/advances'
const UNITS = '/logistics-audit/recovered-units'
// by attribute: the radio fieldset inside carries the same accessible name
const advancePanel = (page) => page.locator('[role=group][aria-label="Adelanto del cliente"]')
async function decide(page, choice, { amount, reason, support } = {}) {
  const panel = advancePanel(page)
  await panel.getByRole('radio', { name: choice }).check()
  if (amount) await panel.getByLabel('Monto previsto a devolver (S/)').fill(amount)
  await panel.getByLabel(/^Motivo( del cambio)?$/).fill(reason)
  if (support) await panel.getByLabel(/^Sustento/).fill(support)
  const saved = page.waitForResponse((r) => r.url().includes('/api/orders/advances/') && r.request().method() === 'POST')
  await panel.getByRole('button', { name: 'Guardar decisión' }).click()
  expect((await saved).status()).toBe(200)
  await expect(panel.getByRole('radio', { name: choice })).not.toBeChecked({ timeout: 30_000 })
}
async function openAdvance(page, customer) {
  await page.goto(ADVANCES)
  const item = page.getByRole('listitem').filter({ hasText: customer }).first()
  await item.getByRole('button', { name: 'Gestionar' }).click({ timeout: 30_000 })
  await expect(advancePanel(page)).toBeVisible({ timeout: 30_000 })
}
const d20Case = async () => (await rows(admin.from('non_pickup_cases').select('id,management_status,row_version').eq('order_id', seed.orders.d20)))[0]

test('advances: Collections keeps a not-picked-up order open, corrects the decision and records the refund; nobody can close it meanwhile', async ({ browser }) => {
  const sup = await as(browser, 'sup')
  const payments = `/api/orders/payments/orders/${seed.orders.d20}`
  const registered = await post(sup, payments, { action: 'register', request_key: 'e2e-d20-payment', amount: '20.00', kind: 'advance', method: 'Yape', operation_number: 'IN-D20', paid_at: new Date().toISOString() })
  expect(registered.status, JSON.stringify(registered.body)).toBeLessThan(300)
  const [payment] = await rows(admin.from('order_payments').select('id').eq('order_id', seed.orders.d20))
  expect((await post(sup, payments, { action: 'confirm', payment_id: payment.id })).status).toBeLessThan(300)
  await sup.context().close()

  const logistics = await as(browser, 'logi')
  await openTray(logistics)
  await row(logistics, 'Cliente D20').getByRole('button', { name: 'Abrir caso' }).click()
  const opening = logistics.getByRole('region', { name: 'Gestionar caso' })
  await opening.getByLabel('Motivo').fill('adelanto pendiente de revisar')
  await opening.getByRole('button', { name: 'Confirmar', exact: true }).click()
  await expect(row(logistics, 'Cliente D20')).toContainText('En revisión', { timeout: 30_000 })

  const collections = await as(browser, 'cob')
  await openAdvance(collections, 'Cliente D20')
  await decide(collections, 'Pendiente de decisión', { reason: 'falta hablar con el cliente' })
  await expect(advancePanel(collections)).toContainText('no se devuelve ni se retiene nada')

  // the open decision blocks closing the follow-up case, for the server too
  const open = await d20Case()
  const early = await post(logistics, `/api/orders/non-pickup/${open.id}/actions`, { action: 'resolve', expected_version: open.row_version, request_key: 'e2e-d20-early', reason: 'cerrar sin decidir' })
  expect(early.status, JSON.stringify(early.body)).toBe(409)
  expect(early.body.error).toBe('advance_decision_pending')
  expect((await d20Case()).management_status).toBe('in_review')

  await decide(collections, 'No, no se devolverá', { reason: 'cliente no recogio', support: 'condiciones informadas por chat' })
  await expect(advancePanel(collections)).toContainText('no autoriza retener el dinero')
  await decide(collections, 'Sí, se devolverá el adelanto', { amount: '15', reason: 'se acuerda devolver una parte' })
  await expect(collections.getByTestId('advance-current')).toHaveText(/Se devolverá S\/\s?15\.00/)
  await advancePanel(collections).getByText('Historial (3)').click()
  await expect(advancePanel(collections)).toContainText(`${seed.users.cob.fullName} · Cobranza`)

  const refunds = refundsPanel(collections)
  await fillRefund(refunds, { amount: '15.01', operation: 'D20-0', tag: 'd20-over' })
  await expect(collections.getByText('El monto supera lo previsto: corrija primero la decisión')).toBeVisible({ timeout: 20_000 })
  await fillRefund(refunds, { amount: '15', operation: 'D20-1', tag: 'd20-ok' })
  await expect(refunds).toContainText('Pendiente: S/ 0.00', { timeout: 30_000 })
  await expect(refunds.getByRole('button', { name: 'Anular registro' })).toHaveCount(0)
  const [record] = await rows(admin.from('order_cancellation_refunds').select('id').eq('order_id', seed.orders.d20))
  expect((await post(collections, `${payments}/refunds/${record.id}`, { reason: 'no permitido' })).status).toBe(403)
  await collections.screenshot({ path: `${SHOTS}/05a-advance-collections.png`, fullPage: true })

  // the permission is limited: no payment operations come with it
  expect((await post(collections, payments, { action: 'confirm', payment_id: payment.id })).status).toBe(403)
  await collections.context().close()
  await logistics.context().close()
})

test('recovered units: returned, verified by Logistics, one hold, a proposal; nothing can sell it', async ({ browser }) => {
  const logistics = await as(browser, 'logi')
  await openTray(logistics)
  await manage(logistics, 'Cliente D20', 'Iniciar retorno', 'vuelve al almacen')
  await manage(logistics, 'Cliente D20', 'Confirmar retorno físico', 'recibido en almacen', async (f) => {
    await f.getByLabel('Evidencia del retorno').setInputFiles(file('retorno-d20.png', 'return-d20'))
    await f.getByLabel('Estado del paquete').selectOption({ label: 'Completo y en buen estado' })
  })

  const openUnit = async (page) => {
    await page.goto(UNITS)
    const item = page.getByRole('listitem').filter({ hasText: 'Cliente D20' }).first()
    await item.getByRole('button', { name: 'Gestionar' }).click({ timeout: 30_000 })
    return item
  }
  const item = await openUnit(logistics)
  await item.getByLabel('Motivo u observación').fill('revisado contra el pedido')
  const check = item.getByRole('group', { name: 'Verificar producto' }).locator('select')
  await check.nth(0).selectOption({ label: 'Sí' })
  await check.nth(1).selectOption({ label: 'Íntegro' })
  await item.getByRole('button', { name: 'Verificar producto' }).click()
  await expect(item).toContainText('Disponible ·', { timeout: 30_000 })
  await expect(item).toContainText('Autorización de venta no definida')

  await item.getByLabel('Motivo u observación').fill('interesado en tienda')
  await item.getByLabel('Reservado para').fill('Comprador sintetico')
  await item.getByRole('button', { name: 'Reservar', exact: true }).click()
  await expect(item).toContainText('Reservado para Comprador sintetico', { timeout: 30_000 })

  // preparation only: the money is shown apart, an expense is recorded, and the original customer reappearing blocks the proposal
  const ledger = item.getByRole('region', { name: 'Dinero, plazos y cliente original' })
  await expect(ledger).toContainText('desde la llegada verificada', { timeout: 30_000 })
  await ledger.getByLabel('Tipo de gasto').selectOption({ label: 'Flete de retorno' })
  await ledger.getByLabel('Importe del gasto (S/)').fill('12.50')
  await ledger.getByLabel('Fecha del gasto').fill(new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Lima' }).format(new Date()))
  await ledger.getByLabel('Comprobante o referencia').fill('boleta e2e')
  await ledger.getByRole('button', { name: 'Registrar gasto realizado' }).click()
  await expect(ledger).toContainText('Gastos realizados: S/', { timeout: 30_000 })
  await expect(ledger).toContainText('boleta e2e')
  await ledger.getByLabel('Nota sobre el cliente o la anulación').fill('llamó preguntando por su pedido')
  await ledger.getByRole('button', { name: 'El cliente original apareció' }).click()
  await expect(item).toContainText('no se puede reservar ni proponer', { timeout: 30_000 })
  const [blocked] = await rows(admin.from('non_pickup_recovered_units').select('id,row_version').eq('order_id', seed.orders.d20))
  const refusedProposal = await post(logistics, '/api/orders/non-pickup/units', { action: 'propose', unit_id: blocked.id, expected_version: blocked.row_version,
    request_key: 'e2e-blocked-proposal', reason: 'no debe pasar', negotiated_price: '40', expenses: [], new_order_id: '' })
  expect(refusedProposal.body.error).toBe('blocked')
  const supervisor = await as(browser, 'sup')
  const supItem = await openUnit(supervisor)
  const supLedger = supItem.getByRole('region', { name: 'Dinero, plazos y cliente original' })
  await supLedger.getByLabel('Nota sobre el cliente o la anulación').fill('no era el titular', { timeout: 30_000 })
  await supLedger.getByRole('button', { name: 'Levantar el bloqueo del cliente' }).click()
  await expect(supLedger).toContainText('Bloqueo levantado', { timeout: 30_000 })
  await supervisor.context().close()

  const collections = await as(browser, 'cob')
  const unit = await openUnit(collections)
  await expect(unit.getByRole('button', { name: 'Verificar producto' })).toHaveCount(0)
  await expect(unit.getByRole('button', { name: 'Liberar reserva' })).toHaveCount(0)
  await unit.getByLabel('Motivo u observación').fill('precio conversado')
  await unit.getByLabel('Precio negociado (S/)').fill('45')
  await unit.getByRole('button', { name: 'Guardar propuesta' }).click()
  await expect(collections.getByText('Guardado', { exact: true })).toBeVisible({ timeout: 20_000 })
  await collections.screenshot({ path: `${SHOTS}/05b-recovered-unit-held.png`, fullPage: true })

  const [held] = await rows(admin.from('non_pickup_recovered_units').select('id,row_version,status').eq('order_id', seed.orders.d20))
  const release = await post(collections, '/api/orders/non-pickup/units', { action: 'release', unit_id: held.id, expected_version: held.row_version, request_key: 'e2e-cob-release', reason: 'no permitido' })
  expect(release.status, JSON.stringify(release.body)).toBe(403)
  const sale = await post(collections, '/api/orders/non-pickup/units', { action: 'sell', unit_id: held.id, expected_version: held.row_version, request_key: 'e2e-cob-sell', reason: 'no existe' })
  expect(sale.status).toBe(400)
  expect((await rows(admin.from('non_pickup_recovered_units').select('status').eq('id', held.id)))[0].status).toBe('reserved')
  await collections.context().close()

  const commercial = await as(browser, 'comm')
  expect((await get(commercial, '/api/orders/non-pickup/units')).status).toBe(403)
  expect((await get(commercial, '/api/orders/advances?filter=all')).status).toBe(403)
  await commercial.context().close()
  const other = await as(browser, 'supB')
  expect((await get(other, '/api/orders/non-pickup/units')).body.items).toEqual([])
  expect((await get(other, `/api/orders/advances/${seed.orders.d20}`)).status).toBeGreaterThanOrEqual(400)
  await other.context().close()
  await logistics.context().close()
})

async function openRefundOrder(page) {
  await page.goto('/confirmed-orders')
  await page.getByRole('combobox', { name: 'Filtrar por estado' }).click({ timeout: 30_000 })
  await page.getByRole('option', { name: 'Todos' }).click()
  await page.getByRole('button', { name: 'Ver el pedido de Cliente Devolucion' }).click({ timeout: 30_000 })
}
const refundsPanel = (page) => page.getByRole('group', { name: 'Devolución registrada' })
async function fillRefund(panel, { amount, operation, tag }) {
  await panel.getByLabel('Monto (S/)').fill(amount)
  await panel.getByLabel('Medio').fill('Yape')
  await panel.getByLabel('N.º de operación').fill(operation)
  await panel.getByLabel('Fecha de devolución').fill(new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Lima' }).format(new Date()))
  await panel.getByLabel('Detalle').fill('devuelto al cliente')
  await panel.getByLabel('Comprobante (PDF o imagen, máx. 8 MB)').setInputFiles(file(`${operation}.png`, tag))
  await panel.getByRole('button', { name: 'Registrar devolución' }).click()
}
const money = () => sql(`
  select coalesce(sum(amount) filter (where status = 'confirmed'), 0) || '|' || count(*) from public.order_payments where order_id = '${seed.orders.refund}'`)

test('refunds: after a real paid cancellation the Supervisor records, voids and records again', async ({ browser }) => {
  const page = await as(browser, 'sup')
  const base = `/api/orders/payments/orders/${seed.orders.refund}`
  const registered = await post(page, base, { action: 'register', request_key: 'e2e-payment-1', amount: '100.00', kind: 'full', method: 'Yape', operation_number: 'IN-1', paid_at: new Date().toISOString() })
  expect(registered.status, JSON.stringify(registered.body)).toBeLessThan(300)
  const [payment] = await rows(admin.from('order_payments').select('id').eq('order_id', seed.orders.refund))
  const confirmed = await post(page, base, { action: 'confirm', payment_id: payment.id })
  expect(confirmed.status, JSON.stringify(confirmed.body)).toBeLessThan(300)
  const cancelled = await post(page, base, { action: 'cancel_order', reason: 'cliente desiste', acknowledge_paid: true })
  expect(cancelled.status, JSON.stringify(cancelled.body)).toBeLessThan(300)
  const before = money()

  await openRefundOrder(page)
  const panel = refundsPanel(page)
  // D03: nothing can be recorded until somebody decides that the advance is returned
  await expect(panel).toBeVisible({ timeout: 30_000 })
  await expect(panel.getByRole('button', { name: 'Registrar devolución' })).toHaveCount(0)
  await decide(page, 'Sí, se devolverá el adelanto', { amount: '100', reason: 'devolucion total acordada' })
  await expect(panel).toContainText('Pendiente: S/ 100.00', { timeout: 30_000 })
  await fillRefund(panel, { amount: '40', operation: 'OUT-1', tag: 'refund-1' })
  await expect(panel).toContainText('Pendiente: S/ 60.00', { timeout: 30_000 })
  await panel.scrollIntoViewIfNeeded()
  await page.screenshot({ path: `${SHOTS}/05-refund-partial.png` })

  await fillRefund(panel, { amount: '10', operation: 'out-1', tag: 'refund-2' })
  await expect(page.getByText('Esa operación o ese comprobante ya está registrado')).toBeVisible({ timeout: 20_000 })
  await fillRefund(panel, { amount: '60.01', operation: 'OUT-2', tag: 'refund-3' })
  await expect(page.getByText('El monto supera lo pendiente de devolver')).toBeVisible({ timeout: 20_000 })
  await expect(panel).toContainText('Pendiente: S/ 60.00')

  const [record] = await rows(admin.from('order_cancellation_refunds').select('id').eq('order_id', seed.orders.refund))
  const proof = await get(page, `${base}/refunds/${record.id}`)
  expect(proof.status).toBe(200)
  expect((await page.request.get(proof.body.url)).status()).toBe(200)

  await panel.getByRole('button', { name: 'Anular registro' }).click()
  await panel.getByLabel('Motivo de la anulación').fill('monto mal digitado')
  await panel.getByRole('button', { name: 'Anular', exact: true }).click()
  await expect(panel).toContainText('Pendiente: S/ 100.00', { timeout: 30_000 })
  await expect(panel).toContainText('monto mal digitado')
  await fillRefund(panel, { amount: '100', operation: 'OUT-3', tag: 'refund-4' })
  await expect(panel).toContainText('Pendiente: S/ 0.00', { timeout: 30_000 })
  await page.screenshot({ path: `${SHOTS}/06-refund-complete-with-voided.png` })

  expect(money()).toBe(before)
  await page.context().close()
})

test('refunds: Logistics cannot void; commercial and another account get nothing; switched off it disappears', async ({ browser }) => {
  const base = `/api/orders/payments/orders/${seed.orders.refund}/refunds`
  const [record] = await rows(admin.from('order_cancellation_refunds').select('id').eq('order_id', seed.orders.refund).limit(1))

  const logistics = await as(browser, 'logi')
  await openRefundOrder(logistics)
  await expect(refundsPanel(logistics)).toContainText('Pendiente: S/ 0.00', { timeout: 30_000 })
  await expect(refundsPanel(logistics).getByRole('button', { name: 'Anular registro' })).toHaveCount(0)
  expect((await post(logistics, `${base}/${record.id}`, { reason: 'no permitido' })).status).toBe(403)
  await logistics.screenshot({ path: `${SHOTS}/07-refund-logistics-no-void.png` })
  await logistics.context().close()

  const commercial = await as(browser, 'comm')
  expect((await get(commercial, base)).status).toBe(403)
  expect((await get(commercial, `${base}/${record.id}`)).status).toBe(403)
  await commercial.context().close()

  const other = await as(browser, 'supB')
  expect((await get(other, base)).status).toBe(404)
  expect((await get(other, `${base}/${record.id}`)).status).toBe(404)
  expect((await post(other, `${base}/${record.id}`, { reason: 'ajeno' })).status).toBeGreaterThanOrEqual(400)
  await other.context().close()

  sql(`update public.order_cancellation_refund_settings set recording_enabled = false where account_id = '${seed.accountA}';
       update public.order_advance_settings set enabled = false where account_id = '${seed.accountA}';
       update public.non_pickup_case_settings set enabled = false where account_id = '${seed.accountA}';`)
  const page = await as(browser, 'sup')
  await openRefundOrder(page)
  await expect(page.getByText('cliente desiste')).toBeVisible({ timeout: 30_000 })
  await expect(refundsPanel(page)).toHaveCount(0)
  await expect(advancePanel(page)).toHaveCount(0)
  await expect(page.getByRole('link', { name: 'Seguimiento D+20 / D+30' })).toHaveCount(0)
  await page.goto(TRAY)
  await expect(page.getByText('Esta vista no está habilitada para esta cuenta.')).toBeVisible({ timeout: 30_000 })
  await page.context().close()
})

test('incidents: a detected "confirmed without progress" reaches the inbox, is taken and resolved, and keeps its history', async ({ browser }) => {
  const TITLE = 'Pedido confirmado sin avance'
  const incident = async () => (await rows(admin.from('logistics_incidents').select('status,row_version,resolution').eq('order_id', seed.orders.idle).eq('type_code', 'AUD-05')))
  expect((await incident()).map((i) => i.status)).toEqual(['detected'])

  const logistics = await as(browser, 'logi')
  await logistics.goto('/logistics-audit')
  const line = row(logistics, 'Cliente Sin Avance').filter({ hasText: TITLE })
  await line.getByRole('button', { name: new RegExp(TITLE) }).click({ timeout: 30_000 })
  const drawer = logistics.getByRole('dialog', { name: 'Incidencia' })
  await drawer.getByRole('button', { name: 'Tomar' }).click({ timeout: 30_000 })
  await drawer.getByRole('button', { name: 'Resolver' }).click({ timeout: 30_000 })
  await drawer.getByLabel('Explicación de la resolución').fill('Revisado con el vendedor')
  await drawer.getByRole('button', { name: 'Confirmar', exact: true }).click()
  await expect(drawer.getByText('Resolución: Revisado con el vendedor')).toBeVisible({ timeout: 30_000 })
  await expect(drawer.getByText('confirmed_without_progress')).toBeVisible()
  await logistics.screenshot({ path: `${SHOTS}/09-policy-incident-resolved.png`, fullPage: true })
  await logistics.context().close()
  expect((await incident()).map((i) => [i.status, i.resolution])).toEqual([['resolved', 'Revisado con el vendedor']])

  const other = await as(browser, 'supB')
  await other.goto('/logistics-audit')
  // wait for the loaded, empty list: an absence checked while loading would prove nothing
  await expect(other.getByText('No hay incidencias.')).toBeVisible({ timeout: 30_000 })
  await expect(other.getByText('Cliente Sin Avance')).toHaveCount(0)
  await other.context().close()
})

test('criteria: an admin sees pending rules, simulates without creating anything and can only activate with an approval', async ({ browser }) => {
  const incidentCount = async () => (await rows(admin.from('logistics_incidents').select('id').eq('account_id', seed.accountA))).length
  const stored = async () => (await rows(admin.from('logistics_policy_rules').select('enabled,threshold_hours,approval_reference').eq('account_id', seed.accountA).eq('type_code', 'AUD-06')))

  const page = await as(browser, 'sup')
  await page.goto('/logistics-audit')
  await page.getByRole('link', { name: 'Criterios de auditoría' }).click({ timeout: 30_000 })
  await expect(page.getByRole('heading', { name: 'Criterios de auditoría' })).toBeVisible({ timeout: 30_000 })
  await expect(page.getByText('La ejecución periódica está apagada')).toBeVisible()

  // no field is required until somebody chooses it, DNI included
  const fields = page.getByRole('region', { name: 'Datos incompletos' })
  await expect(fields.getByText('Pendiente de criterio aprobado')).toBeVisible()
  await expect(fields.getByLabel('DNI')).toHaveValue('')
  await expect(fields.getByRole('button', { name: 'Activar', exact: true })).toBeDisabled()

  const card = page.getByRole('region', { name: 'Voucher validado sin embalaje' })
  await expect(card.getByLabel('Plazo en horas')).toHaveValue('')
  await expect(card.getByRole('button', { name: 'Simular' })).toBeDisabled()
  await card.getByLabel('Plazo en horas').fill('1')
  const before = await incidentCount()
  await card.getByRole('button', { name: 'Simular' }).click()
  await expect(card.getByRole('status', { name: 'Simulación (no crea nada)' })).toContainText('Crearía', { timeout: 30_000 })
  expect(await incidentCount()).toBe(before)
  expect(await stored()).toEqual([])
  await expect(card.getByRole('button', { name: 'Activar', exact: true })).toBeDisabled()
  await page.screenshot({ path: `${SHOTS}/10-criteria-simulation.png`, fullPage: true })

  // the detectors already built can only be simulated here: no switch, nothing created
  const detector = page.getByRole('region', { name: 'Voucher sin pedido', exact: true })
  await expect(detector.getByRole('button', { name: /Activar|Desactivar/ })).toHaveCount(0)
  await detector.getByRole('button', { name: 'Simular' }).click()
  await expect(detector.getByRole('status', { name: 'Simulación (no crea nada)' })).toContainText('Crearía', { timeout: 30_000 })
  expect(await incidentCount()).toBe(before)

  await card.getByLabel('Responsable de la aprobación').fill('Prueba sintética')
  await card.getByLabel('Referencia de la aprobación').fill('TEST-ONLY')
  await card.getByRole('button', { name: 'Activar', exact: true }).click()
  await expect(card.getByText('Activa', { exact: true })).toBeVisible({ timeout: 30_000 })
  expect(await stored()).toEqual([{ enabled: true, threshold_hours: 1, approval_reference: 'TEST-ONLY' }])
  await card.getByRole('button', { name: 'Desactivar' }).click()
  await expect(card.getByText('Aprobada y apagada')).toBeVisible({ timeout: 30_000 })
  await page.context().close()
})

test('criteria: only an admin of the account; the runner is off until the server AND the account say so', async ({ browser }) => {
  for (const who of ['logi', 'comm']) {
    const page = await as(browser, who)
    expect((await get(page, '/api/orders/incidents/policy-rules')).status).toBe(403)
    await page.context().close()
  }
  const logistics = await as(browser, 'logi')
  await logistics.goto('/logistics-audit')
  await expect(logistics.getByRole('link', { name: 'Adelantos' })).toBeVisible({ timeout: 30_000 })
  await expect(logistics.getByRole('link', { name: 'Criterios de auditoría' })).toHaveCount(0)
  await logistics.context().close()
  const other = await as(browser, 'supB')
  const theirs = await get(other, '/api/orders/incidents/policy-rules')
  expect(theirs.body.rules.map((r) => r.status)).toEqual(Array(6).fill('pending'))
  await other.context().close()

  const tick = async (secret) => {
    const r = await fetch('http://127.0.0.1:3100/api/orders/incidents/policy-runner', { headers: secret ? { 'x-cron-secret': secret } : {} })
    return { status: r.status, body: await r.json() }
  }
  expect((await tick()).status).toBe(401)
  expect((await tick(process.env.AUTOMATION_CRON_SECRET)).body).toMatchObject({ enabled: true, due: 0 })

  sql(`update public.logistics_incident_settings set detect_from = now() - interval '15 days' where account_id = '${seed.accountA}';
       update public.logistics_policy_rules set enabled = true where account_id = '${seed.accountA}' and type_code = 'AUD-05';
       insert into public.logistics_policy_runner_accounts (account_id, enabled) values ('${seed.accountA}', true);`)
  try {
    expect((await tick(process.env.AUTOMATION_CRON_SECRET)).body).toMatchObject({ enabled: true, due: 1, ran: 1, failed: 0 })
    // run just now: not due again
    expect((await tick(process.env.AUTOMATION_CRON_SECRET)).body).toMatchObject({ due: 0 })
  } finally {
    sql(`update public.logistics_policy_rules set enabled = false where account_id = '${seed.accountA}';
         update public.logistics_policy_runner_accounts set enabled = false where account_id = '${seed.accountA}';
         update public.logistics_incident_settings set detect_from = null where account_id = '${seed.accountA}';`)
  }
})
