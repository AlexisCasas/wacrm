// A returned order with several products, a new sale linked to it, and an approved cancellation executed with its parcel coming back, in a real
// browser against the real app + a disposable Supabase (synthetic data). Runs after requests.spec: it adds its own orders and switches.
import { test, expect } from '@playwright/test'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/f3-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const png = (tag) => Buffer.concat([Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c6360f8cfc0f00000030001015c9c6f940000000049454e44ae426082', 'hex'), Buffer.from(tag)])
const TRAY = '/logistics-audit/non-pickup-aging'
const UNITS = '/logistics-audit/recovered-units'
const LATE = '/logistics-audit/late-cancellations'

test.describe.configure({ mode: 'serial' })

// earlier specs end by proving the screens disappear when switched off: switch on again what this one uses
test.beforeAll(() => {
  const a = seed.accountA
  sql(`update public.non_pickup_case_settings set enabled = true where account_id = '${a}';
       update public.non_pickup_unit_settings set enabled = true where account_id = '${a}';`)
})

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

function order(customer, number, product, quantity, price) {
  const a = seed.accountA
  const u = seed.users.sup.id
  return sql(`
    with c as (insert into public.contacts (user_id, account_id, phone, name) values ('${u}', '${a}', '519977${number}', '${customer}') returning id),
         v as (insert into public.conversations (user_id, account_id, contact_id) select '${u}', '${a}', id from c returning id)
    insert into public.order_confirmations (account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    select '${a}', id, '${customer}', '900000000', '${product}', ${quantity}, ${price}, 'Agencia sintetica', 'V', 'V', 'f3-yy-${number}', 'held' from v returning id`)
}
function arrived(id, number, days) {
  const day = `((now() at time zone 'America/Lima')::date - ${days})`
  sql(`
    insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by) values ('${id}', '${seed.accountA}', '${number}', 'QA12', '${seed.users.sup.id}');
    select public.apply_shipment_poll('${seed.accountA}', '${id}', null, 1, now() - interval '2 seconds', now() - interval '2 seconds', 'cron', 'ok', 200, 10,
      'at_destination', jsonb_build_object('destino_fecha', ${day}::text), 'h', ${day}::timestamp at time zone 'UTC', null, false, null, now());`)
}

async function manage(page, customer, action, reason, extra) {
  await page.getByRole('row').filter({ hasText: customer }).getByRole('button', { name: 'Gestionar' }).click({ timeout: 30_000 })
  const form = page.getByRole('region', { name: 'Gestionar caso' })
  await form.getByLabel('Acción de seguimiento').selectOption({ label: action })
  if (extra) await extra(form)
  await form.getByLabel('Motivo').fill(reason)
  await form.getByRole('button', { name: 'Confirmar', exact: true }).click()
  await expect(form).toHaveCount(0, { timeout: 30_000 })
}
const evidence = (name) => async (form) => {
  await form.getByLabel('Evidencia del retorno').setInputFiles({ name: `${name}.png`, mimeType: 'image/png', buffer: png(name) })
  await form.getByLabel('Estado del paquete').selectOption({ label: 'Completo y en buen estado' })
}
const piece = (page, text) => page.getByRole('listitem').filter({ hasText: 'Cliente Multiproducto' }).filter({ hasText: text })
async function verify(item, condition) {
  await item.getByRole('button', { name: 'Gestionar' }).click()
  await item.getByLabel('Motivo u observación').fill('revisado contra el pedido')
  const check = item.getByRole('group', { name: 'Verificar producto' }).locator('select')
  await check.nth(0).selectOption({ label: 'Sí' })
  await check.nth(1).selectOption({ label: condition })
  await item.getByRole('button', { name: 'Verificar producto' }).click()
}

test('several products: each piece is inspected, held and proposed apart, and the new sale is linked to the original order', async ({ browser }) => {
  const original = order('Cliente Multiproducto', '70001', 'Producto A y B', 3, 110)
  sql(`insert into public.order_confirmation_items (order_id, account_id, line_number, product_name, quantity, unit_price)
       values ('${original}', '${seed.accountA}', 1, 'Producto A', 2, 30), ('${original}', '${seed.accountA}', 2, 'Producto B', 1, 50)`)
  arrived(original, '41410021', 21)
  const buyer = order('Comprador Nuevo', '70002', 'Producto A', 1, 25)

  const page = await as(browser, 'logi')
  await page.goto(TRAY)
  await page.getByRole('row').filter({ hasText: 'Cliente Multiproducto' }).getByRole('button', { name: 'Abrir caso' }).click({ timeout: 30_000 })
  const form = page.getByRole('region', { name: 'Gestionar caso' })
  await form.getByLabel('Motivo').fill('no recoge')
  await form.getByRole('button', { name: 'Confirmar', exact: true }).click()
  await expect(form).toHaveCount(0, { timeout: 30_000 })
  await manage(page, 'Cliente Multiproducto', 'Iniciar retorno', 'vuelve al almacen')
  await manage(page, 'Cliente Multiproducto', 'Confirmar retorno físico', 'recibido', evidence('multi'))

  await page.goto(UNITS)
  await expect(piece(page, 'Producto A · unidad 1 de 2')).toContainText('Retornado, por verificar', { timeout: 30_000 })
  await expect(piece(page, 'Producto B')).toContainText('Retornado, por verificar')

  await verify(piece(page, 'unidad 1 de 2'), 'Íntegro')
  await expect(piece(page, 'unidad 1 de 2')).toContainText('Disponible ·', { timeout: 30_000 })
  await expect(piece(page, 'unidad 2 de 2')).toContainText('Retornado, por verificar')
  await verify(piece(page, 'Producto B'), 'Dañado')
  await expect(piece(page, 'Producto B')).toContainText('No disponible ·', { timeout: 30_000 })

  // the damaged piece does not hold back the good one
  const good = piece(page, 'unidad 1 de 2')
  await good.getByRole('button', { name: 'Gestionar' }).click()
  await good.getByLabel('Motivo u observación').fill('interesado')
  await good.getByLabel('Reservado para').fill('Comprador Nuevo')
  await good.getByRole('button', { name: 'Reservar', exact: true }).click()
  await expect(good).toContainText('Reservado para Comprador Nuevo', { timeout: 30_000 })
  await good.getByLabel('Motivo u observación').fill('precio conversado')
  await good.getByLabel('Precio negociado (S/)').fill('25')
  await good.getByLabel('Buscar pedido nuevo por cliente').fill('Comprador Nuevo')
  await good.getByRole('button', { name: 'Buscar', exact: true }).click()
  await good.getByRole('radio').check({ timeout: 30_000 })
  await good.getByRole('button', { name: 'Guardar propuesta' }).click()
  await expect(page.getByText('Guardado', { exact: true }).last()).toBeVisible({ timeout: 30_000 })
  await expect(good).toContainText(`Pedido nuevo vinculado: ${buyer.slice(0, 8)}`, { timeout: 30_000 })
  await page.screenshot({ path: `${SHOTS}/yy1-several-pieces.png`, fullPage: true })

  expect(sql(`select string_agg(concat_ws(':', line_number, item_index, status), ' ' order by line_number, item_index)
                from public.non_pickup_recovered_units where order_id = '${original}'`)).toBe('1:1:reserved 2:1:not_available')
  expect(sql(`select count(*) from public.non_pickup_resale_proposals where new_order_id = '${buyer}'`)).toBe('1')
  // neither order was touched
  expect(sql(`select string_agg(price::numeric(12,2)::text, ',' order by request_key) from public.order_confirmations where id in ('${original}', '${buyer}')`)).toBe('110.00,25.00')
  await page.context().close()
})

test('approved cancellation: executed once, evidence kept, and the parcel is received back', async ({ browser }) => {
  const id = order('Cliente Retorno Anulado', '70003', 'Producto sintetico', 1, 60)
  arrived(id, '41410005', 5)
  sql(`update public.late_cancellation_settings set requests_enabled = true, decisions_enabled = true, execution_enabled = true where account_id = '${seed.accountA}';
       insert into public.late_cancellation_approvers (account_id, user_id, approval_reference) values ('${seed.accountA}', '${seed.users.sup.id}', 'TEST-ONLY') on conflict do nothing;`)

  const logistics = await as(browser, 'logi')
  const asked = await post(logistics, '/api/orders/late-cancellations', { order_id: id, reason: 'el cliente desiste', request_key: 'e2e-yy-request' })
  expect(asked.status, JSON.stringify(asked.body)).toBeLessThan(300)
  const request = sql(`select id from public.late_cancellation_requests where order_id = '${id}'`)

  const sup = await as(browser, 'sup')
  const decided = await post(sup, `/api/orders/late-cancellations/${request}/decision`, { decision: 'approved', reason: 'procede', evidence: 'llamada', expected_version: 0, request_key: 'e2e-yy-decision' })
  expect(decided.status, JSON.stringify(decided.body)).toBeLessThan(300)
  const outbound = () => sql(`select (select count(*) from public.messages)::text || '/' || (select count(*) from public.order_payments)::text || '/' || (select count(*) from public.order_cancellation_refunds)::text`)
  const before = outbound()

  await sup.goto(LATE)
  await sup.getByRole('row').filter({ hasText: 'Cliente Retorno Anulado' }).getByRole('button', { name: 'Ver revisión' }).click({ timeout: 30_000 })
  const section = sup.getByRole('region', { name: 'Ejecución y retorno' })
  await section.getByLabel('Motivo').fill('anulación aprobada', { timeout: 30_000 })
  await expect(section.getByRole('button', { name: 'Anular el pedido' })).toBeDisabled()
  await section.getByLabel('Confirmo que la anulación es irreversible').check()
  await section.getByRole('button', { name: 'Anular el pedido' }).click()
  await expect(section).toContainText('Anulación ejecutada: Sara Supervisora', { timeout: 30_000 })
  await expect(section.getByRole('button', { name: 'Anular el pedido' })).toHaveCount(0)
  await section.getByLabel('Motivo').fill('pedir el paquete a la agencia')
  await section.getByRole('button', { name: 'Registrar retorno del paquete' }).click()
  await expect(section).toContainText('Retorno registrado', { timeout: 30_000 })
  await sup.screenshot({ path: `${SHOTS}/yy2-cancellation-executed.png`, fullPage: true })
  expect(sql(`select count(*) from public.order_cancellations where order_id = '${id}'`)).toBe('1')
  expect(sql(`select count(*) from public.order_shipments where order_id = '${id}'`)).toBe('1')
  expect(outbound()).toBe(before)

  await logistics.goto(TRAY)
  await manage(logistics, 'Cliente Retorno Anulado', 'Iniciar retorno', 'agencia avisada')
  await manage(logistics, 'Cliente Retorno Anulado', 'Confirmar retorno físico', 'recibido', evidence('anulado'))
  await expect(logistics.getByRole('row').filter({ hasText: 'Cliente Retorno Anulado' })).toContainText('Retornado')
  expect(sql(`select origin || ':' || management_status from public.non_pickup_cases where order_id = '${id}'`)).toBe('cancellation:returned')
  await logistics.goto(UNITS)
  await expect(logistics.getByRole('listitem').filter({ hasText: 'Cliente Retorno Anulado' })).toContainText('Retornado, por verificar', { timeout: 30_000 })

  sql(`update public.late_cancellation_settings set requests_enabled = false, decisions_enabled = false, execution_enabled = false where account_id = '${seed.accountA}';`)
  await sup.context().close()
  await logistics.context().close()
})
