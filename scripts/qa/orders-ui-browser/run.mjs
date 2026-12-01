// Browser QA of "Pedidos confirmados" on a DISPOSABLE stack with synthetic data only. Nothing is sent to anyone: states are seeded directly.
// Refuses anything that is not loopback.
import { execFileSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { mkdirSync, writeFileSync } from 'node:fs'
import { createClient } from '@supabase/supabase-js'
import { chromium } from 'playwright'

const { NEXT_PUBLIC_SUPABASE_URL: API, SUPABASE_SERVICE_ROLE_KEY: SERVICE, QA_DB_URL: DB, QA_APP_URL: APP } = process.env
for (const target of [API, DB, APP]) if (!/@?(127\.0\.0\.1|localhost):/.test(target ?? '')) throw new Error('QA runs only against a local disposable stack')
const OUT = 'qa-browser-out'
mkdirSync(OUT, { recursive: true })
const sql = (text) => execFileSync('psql', [DB, '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', text]).toString().trim()
const results = []
const check = (name, ok, detail = '') => {
  results.push({ name, ok: Boolean(ok), detail })
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ` (${detail})` : ''}`)
}

// ---------- synthetic data
const admin = createClient(API, SERVICE, { auth: { persistSession: false } })
const email = 'logistica@orders-ui.qa.test'
const password = `Qa-${randomUUID()}`
const created = await admin.auth.admin.createUser({ email, password, email_confirm: true, user_metadata: { full_name: 'Logistica QA' } })
if (created.error) throw created.error
const user = created.data.user.id
const account = sql(`select account_id from public.profiles where user_id = '${user}'`)
sql(`insert into public.order_integration_settings (account_id, logistics_mvp_enabled) values ('${account}', true) on conflict (account_id) do update set logistics_mvp_enabled = true;
     insert into public.order_payment_settings (account_id, order_payments_enabled) values ('${account}', true);
     insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) values ('${account}', true);
     update public.profiles set operational_role = 'logistics', locale = 'es' where user_id = '${user}'`)
const contact = randomUUID()
const chat = randomUUID()
sql(`insert into public.contacts (id, user_id, account_id, phone, name) values ('${contact}', '${user}', '${account}', '900000000', 'Cliente QA');
     insert into public.conversations (id, user_id, account_id, contact_id) values ('${chat}', '${user}', '${account}', '${contact}')`)

// name -> [logistics status, voucher template sent?, shipment, expected state]
const ORDERS = {
  Alfa: [null, false, null, 'confirmed'],
  Bravo: ['voucher_validated', false, null, 'confirmed'],
  Charlie: ['voucher_validated', true, null, 'processed'],
  Delta: [null, false, ['in_transit', 'active'], 'in_transit'],
  Eco: [null, false, ['at_destination', 'active'], 'at_destination'],
  Foxtrot: [null, false, ['delivered', 'delivered'], 'finalized'],
  Golf: [null, false, [null, 'requires_attention'], 'not_found'],
}
sql(`alter table public.order_logistics drop constraint order_logistics_status_shape;
     alter table public.order_logistics disable trigger user; alter table public.order_documents disable trigger user; alter table public.order_shipments disable trigger user`)
let n = 0
for (const [name, [logistics, sent, shipment]] of Object.entries(ORDERS)) {
  const id = randomUUID()
  sql(`insert into public.order_confirmations (id, account_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       values ('${id}', '${account}', now() - interval '${++n} minutes', 'Cliente ${name}', '900000000', 'Producto QA', 1, 100, 'Lima', 'Vendedor QA', 'QA', '${id}', 'held')`)
  if (logistics) {
    const doc = randomUUID()
    sql(`insert into public.order_logistics (order_id, account_id, status) values ('${id}', '${account}', '${logistics}');
         insert into public.order_documents (id, account_id, order_id, kind, status, association, version, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, reviewed_data, validated_by, validated_at, uploaded_by)
         values ('${doc}', '${account}', '${id}', 'voucher', 'validated', 'direct', 1, '${doc}', 'account-${account}/${doc}.pdf', 'qa.pdf', 'application/pdf', 10, '${'0'.repeat(64)}', 'upload', '{}'::jsonb, '${user}', now(), '${user}');
         update public.order_logistics set voucher_document_id = '${doc}' where order_id = '${id}'`)
    if (sent) {
      sql(`insert into public.order_customer_template_dispatches (account_id, order_id, voucher_document_id, kind, status, conversation_id, template_name, template_language, actor_user_id)
           values ('${account}', '${id}', '${doc}', 'voucher', 'sent', '${chat}', 'qa_voucher', 'es', '${user}')`)
    }
  }
  if (shipment) {
    const [status, tracking] = shipment
    const notFound = tracking === 'requires_attention'
    sql(`insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, last_error_kind, last_error_code, destination_episode, destination_entered_at, created_by)
         values ('${id}', '${account}', '123456${n}', 'QAX${n}', ${status ? `'${status}'` : 'null'}, '${tracking}', ${notFound ? "'order', 'not_found'" : 'null, null'}, ${status === 'at_destination' ? '1, now()' : '0, null'}, '${user}')`)
  }
}
sql(`alter table public.order_logistics enable trigger user; alter table public.order_documents enable trigger user; alter table public.order_shipments enable trigger user`)

// ---------- browser
const browser = await chromium.launch()
const page = await browser.newPage({ viewport: { width: 1600, height: 1000 }, locale: 'es-PE' })
const errors = []
page.on('pageerror', (e) => errors.push(e.message))
const shot = (name) => page.screenshot({ path: `${OUT}/${name}.png`, fullPage: true })
const view = (name) => page.getByRole('button', { name: `Ver el pedido de Cliente ${name}` })
const rows = async () => {
  await page.waitForTimeout(1200)
  const present = []
  for (const name of Object.keys(ORDERS)) if (await view(name).count()) present.push(name)
  return present
}
const expectRows = async (label, expected) => {
  const got = await rows()
  check(label, JSON.stringify(got) === JSON.stringify(expected), `rows=${got.join(',') || '-'}`)
}
const stateSelect = () => page.getByLabel('Filtrar por estado')
const choose = async (option) => {
  await stateSelect().click()
  await page.getByRole('option', { name: option, exact: true }).click()
}
const badge = async (name) => {
  const el = page.locator('li', { has: view(name) }).locator('[data-state]')
  if (!(await el.count())) return {}
  return { state: await el.getAttribute('data-state'), text: (await el.innerText()).trim(), color: await el.evaluate((e) => getComputedStyle(e).color), background: await el.evaluate((e) => getComputedStyle(e).backgroundColor) }
}

try {
  await page.goto(`${APP}/login`)
  await page.locator('#email').fill(email)
  await page.locator('#password').fill(password)
  await page.locator('button[type="submit"]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 60_000 })
  check('login', true)

  await page.goto(`${APP}/confirmed-orders`)
  await view('Alfa').waitFor({ timeout: 60_000 })
  await shot('01-default')
  check('state selector starts on Confirmados', (await stateSelect().innerText()).includes('Confirmados'))
  check('no technical selector', (await page.getByText('Todos los estados').count()) === 0)
  await expectRows('default view shows only confirmed orders (validated without template included)', ['Alfa', 'Bravo'])
  check('Alfa badge', (await badge('Alfa')).text === 'Confirmado')
  check('Bravo (voucher validated, no template) badge is Confirmado', (await badge('Bravo')).text === 'Confirmado')

  const colours = { Alfa: await badge('Alfa') }
  for (const [option, name, text] of [
    ['Procesados', 'Charlie', 'Procesado'],
    ['En tránsito', 'Delta', 'En tránsito'],
    ['En destino', 'Eco', 'En destino'],
    ['Finalizado', 'Foxtrot', 'Finalizado'],
    ['No encontrado en Shalom', 'Golf', 'No encontrado'],
  ]) {
    await choose(option)
    await expectRows(`filter ${option}`, [name])
    colours[name] = await badge(name)
    check(`badge ${text}`, colours[name].text === text, colours[name].text)
  }
  writeFileSync(`${OUT}/badge-colours.json`, JSON.stringify(colours, null, 2))
  check('six distinct badge colours', new Set(Object.values(colours).map((c) => `${c.color}|${c.background}`)).size === 6)

  await choose('Todos')
  await expectRows('Todos shows every order', Object.keys(ORDERS))
  await shot('02-all-states')
  await page.getByRole('button', { name: 'Limpiar filtros' }).click()
  await expectRows('Limpiar filtros returns to Confirmados', ['Alfa', 'Bravo'])

  await page.getByLabel('Buscar pedidos').fill('Bravo')
  await expectRows('search inside the default view', ['Bravo'])
  await page.getByRole('button', { name: 'Limpiar filtros' }).click()

  await view('Alfa').click()
  const drawer = page.getByRole('dialog', { name: 'Detalle del pedido' })
  await drawer.waitFor()
  await page.waitForTimeout(2500)
  check('detail shows the same badge', (await drawer.locator('[data-state="confirmed"]').count()) === 1)
  check('detail has no "Anular pedido"', (await drawer.getByRole('button', { name: 'Anular pedido' }).count()) === 0)
  await shot('03-detail')
  await page.getByRole('button', { name: 'Cerrar detalle' }).click()

  const trash = page.getByRole('button', { name: 'Quitar de la lista el pedido de Cliente Alfa' })
  await trash.click()
  const dialog = page.getByRole('dialog').filter({ hasText: '¿Quitar pedido de la lista?' })
  await dialog.waitFor()
  await shot('04-confirm-dialog')
  await dialog.getByRole('button', { name: 'Cancelar' }).click()
  await expectRows('Cancelar changes nothing', ['Alfa', 'Bravo'])
  check('nothing written on cancel', sql('select count(*) from public.confirmed_order_list_exclusions') === '0')
  await trash.click()
  await dialog.getByRole('button', { name: 'Quitar de la lista' }).click()
  await expectRows('confirmed removal hides the row', ['Bravo'])
  await page.reload()
  await view('Bravo').waitFor({ timeout: 60_000 })
  await expectRows('still hidden after reload', ['Bravo'])
  await choose('Todos')
  await expectRows('still hidden in Todos', ['Bravo', 'Charlie', 'Delta', 'Eco', 'Foxtrot', 'Golf'])
  check('the order itself is intact', sql(`select count(*) from public.order_confirmations where account_id = '${account}'`) === '7')

  await page.setViewportSize({ width: 390, height: 844 })
  await page.getByRole('button', { name: 'Limpiar filtros' }).click()
  await page.waitForTimeout(1500)
  await shot('05-mobile')
  check('no uncaught page errors', errors.length === 0, errors.slice(0, 3).join(' | '))
} catch (error) {
  await shot('99-failure').catch(() => {})
  check('run completed', false, String(error.message ?? error).split('\n')[0])
} finally {
  await browser.close()
  writeFileSync(`${OUT}/results.json`, JSON.stringify(results, null, 2))
}
const failed = results.filter((r) => !r.ok).length
console.log(`BROWSER_QA checks=${results.length} failed=${failed}`)
process.exit(failed ? 1 : 0)
