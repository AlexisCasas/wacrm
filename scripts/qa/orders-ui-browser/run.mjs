// Browser QA of "Pedidos confirmados" on a DISPOSABLE stack with synthetic data only. Nothing is sent to anyone: states are seeded directly.
// Refuses anything that is not loopback.
import { execFileSync } from 'node:child_process'
import { createCipheriv, randomBytes, randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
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
  India: [null, false, ['at_origin', 'active'], 'confirmed'],
  Juliett: ['ready_for_dispatch', true, ['at_origin', 'active'], 'processed'],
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
  await expectRows('default view shows only confirmed orders (validated without template included)', ['Alfa', 'Bravo', 'India'])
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
    await expectRows(`filter ${option}`, name === 'Charlie' ? ['Charlie', 'Juliett'] : [name])
    colours[name] = await badge(name)
    check(`badge ${text}`, colours[name].text === text, colours[name].text)
  }
  await choose('Confirmados')
  await view('India').waitFor({ timeout: 15_000 })
  await page.locator('li', { has: view('India') }).getByText('En origen').waitFor({ timeout: 15_000 })
  check('registered / at origin without both conditions: Confirmado, with the carrier indicator "En origen"', (await badge('India')).text === 'Confirmado' && (await page.locator('li', { has: view('India') }).getByText('En origen').count()) === 1)
  await choose('Procesados')
  await view('Juliett').waitFor({ timeout: 15_000 })
  await page.locator('li', { has: view('Juliett') }).getByText('En origen').waitFor({ timeout: 15_000 })
  check('at origin with both conditions: Procesado, indicator kept', (await badge('Juliett')).text === 'Procesado' && (await page.locator('li', { has: view('Juliett') }).getByText('En origen').count()) === 1)
  writeFileSync(`${OUT}/badge-colours.json`, JSON.stringify(colours, null, 2))
  check('six distinct badge colours', new Set(Object.values(colours).map((c) => `${c.color}|${c.background}`)).size === 6)

  await choose('Todos')
  await expectRows('Todos shows every order', Object.keys(ORDERS))
  await shot('02-all-states')
  await page.getByRole('button', { name: 'Limpiar filtros' }).click()
  await expectRows('Limpiar filtros returns to Confirmados', ['Alfa', 'Bravo', 'India'])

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
  await expectRows('Cancelar changes nothing', ['Alfa', 'Bravo', 'India'])
  check('nothing written on cancel', sql('select count(*) from public.confirmed_order_list_exclusions') === '0')
  await trash.click()
  await dialog.getByRole('button', { name: 'Quitar de la lista' }).click()
  await expectRows('confirmed removal hides the row', ['Bravo', 'India'])
  await page.reload()
  await view('Bravo').waitFor({ timeout: 60_000 })
  await expectRows('still hidden after reload', ['Bravo', 'India'])
  await choose('Todos')
  await expectRows('still hidden in Todos', ['Bravo', 'Charlie', 'Delta', 'Eco', 'Foxtrot', 'Golf', 'India', 'Juliett'])
  check('the order itself is intact', sql(`select count(*) from public.order_confirmations where account_id = '${account}'`) === '9')

  await page.setViewportSize({ width: 390, height: 844 })
  await page.getByRole('button', { name: 'Limpiar filtros' }).click()
  await page.waitForTimeout(1500)
  await shot('05-mobile')
  check('no uncaught page errors', errors.length === 0, errors.slice(0, 3).join(' | '))

  // ---------- layout: both actions reachable at common widths, with the detail closed and open
  await page.setViewportSize({ width: 1600, height: 1000 })
  await page.goto(`${APP}/confirmed-orders`)
  await view('Bravo').waitFor({ timeout: 60_000 })
  const hit = (locator) =>
    locator.evaluate((el) => {
      const r = el.getBoundingClientRect() // no horizontal scrolling: measured exactly where it is
      const at = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)
      return { ok: r.left >= 0 && r.right <= window.innerWidth && el.contains(at), left: Math.round(r.left), right: Math.round(r.right) }
    })
  const trashOf = (name) => page.getByRole('button', { name: `Quitar de la lista el pedido de Cliente ${name}` })
  for (const [width, height] of [[1366, 768], [1440, 900], [1600, 900], [1920, 1080]]) {
    await page.setViewportSize({ width, height })
    for (const open of [false, true]) {
      if (open) {
        await view('Bravo').click()
        await page.getByRole('dialog', { name: 'Detalle del pedido' }).waitFor()
      }
      await page.waitForTimeout(1200)
      const a = await hit(view('Bravo'))
      const b = await hit(trashOf('Bravo'))
      const pageOverflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
      check(`${width}px, detail ${open ? 'open' : 'closed'}: "Ver pedido" and remove are visible and clickable`, a.ok && b.ok, `view=${a.left}-${a.right} trash=${b.left}-${b.right}`)
      check(`${width}px, detail ${open ? 'open' : 'closed'}: no horizontal page overflow`, pageOverflow <= 0, `overflow=${pageOverflow}`)
      await shot(`layout-${width}-${open ? 'open' : 'closed'}`)
    }
    await trashOf('Bravo').click({ timeout: 5000 })
    const asked = page.getByRole('dialog').filter({ hasText: '¿Quitar pedido de la lista?' })
    await asked.waitFor({ timeout: 5000 })
    await asked.getByRole('button', { name: 'Cancelar' }).click()
    check(`${width}px, detail open: the remove button opens its confirmation`, true)
    const close = page.getByRole('button', { name: 'Cerrar detalle' })
    if (await close.count()) await close.click()
  }

  // ---------- the voucher template: real application send path, Meta replaced by a local double
  const hotel = randomUUID()
  const hotelDoc = randomUUID()
  const hotelContact = randomUUID()
  const hotelChat = randomUUID()
  const docPath = `account-${account}/${hotelDoc}.png`
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWpMIwAAAABJRU5ErkJggg==', 'base64')
  const up = await admin.storage.from('order-docs').upload(docPath, png, { contentType: 'image/png' })
  if (up.error) throw up.error
  const encrypt = (text) => {
    const iv = randomBytes(12)
    const cipher = createCipheriv('aes-256-gcm', Buffer.from(process.env.ENCRYPTION_KEY, 'hex'), iv)
    const data = cipher.update(text, 'utf8', 'hex') + cipher.final('hex')
    return `${iv.toString('hex')}:${data}:${cipher.getAuthTag().toString('hex')}`
  }
  sql(`update public.order_payment_settings set balance_trusted_since = '2020-01-01' where account_id = '${account}';
       insert into public.order_logistics_settings (account_id, voucher_customer_template_name, voucher_customer_template_language) values ('${account}', 'voucher_pedido_validado', 'es');
       insert into public.message_templates (user_id, account_id, name, category, language, header_type, body_text, status) values ('${user}', '${account}', 'voucher_pedido_validado', 'Utility', 'es', 'image', 'Hola {{1}}, pedido de {{2}} a {{3}}.', 'APPROVED');
       insert into public.whatsapp_config (user_id, account_id, phone_number_id, access_token, status) values ('${user}', '${account}', '100000000000000', '${encrypt('qa-token')}', 'connected');
       insert into public.contacts (id, user_id, account_id, phone, name) values ('${hotelContact}', '${user}', '${account}', '51911222333', 'Cliente Hotel');
       insert into public.conversations (id, user_id, account_id, contact_id) values ('${hotelChat}', '${user}', '${account}', '${hotelContact}');
       insert into public.conversation_routing (conversation_id, account_id, stage) values ('${hotelChat}', '${account}', 'logistics')`)
  sql(`insert into public.order_confirmations (id, account_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, contact_id, conversation_id)
       values ('${hotel}', '${account}', now(), 'Cliente Hotel', '51911222333', 'Producto QA', 1, 100, 'Lima', 'Vendedor QA', 'QA', '${hotel}', 'held', '${hotelContact}', '${hotelChat}')`)
  sql(`alter table public.order_logistics disable trigger user; alter table public.order_documents disable trigger user;
       insert into public.order_logistics (order_id, account_id, status) values ('${hotel}', '${account}', 'voucher_validated');
       insert into public.order_documents (id, account_id, order_id, kind, status, association, version, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, reviewed_data, validated_by, validated_at, uploaded_by)
       values ('${hotelDoc}', '${account}', '${hotel}', 'voucher', 'validated', 'direct', 1, '${hotelDoc}', '${docPath}', 'qa.png', 'image/png', ${png.length}, '${'1'.repeat(64)}', 'upload',
         '{"dni":"12345678","shalom_number":"1234567","shalom_code":"QA1B","destination":"Lima QA"}'::jsonb, '${user}', now(), '${user}');
       update public.order_logistics set voucher_document_id = '${hotelDoc}' where order_id = '${hotel}';
       alter table public.order_logistics enable trigger user; alter table public.order_documents enable trigger user`)

  await page.setViewportSize({ width: 1600, height: 1000 })
  await page.goto(`${APP}/confirmed-orders`)
  await view('Hotel').waitFor({ timeout: 60_000 })
  await page.waitForTimeout(1500)
  check('before sending: Hotel is in Confirmados with the Confirmado badge', (await badge('Hotel')).text === 'Confirmado')
  await page.evaluate(() => (window.__qaSamePage = true))
  await view('Hotel').click()
  const detail = page.getByRole('dialog', { name: 'Detalle del pedido' })
  await detail.waitFor()
  const dispatch = () => sql(`select status || '|' || attempt || '|' || coalesce(voucher_document_id::text, '') from public.order_customer_template_dispatches where order_id = '${hotel}' and kind = 'voucher'`)

  writeFileSync('qa-graph-mode', 'fail')
  await detail.getByRole('button', { name: 'Enviar voucher' }).click({ timeout: 30_000 })
  await detail.getByRole('button', { name: 'Reintentar voucher' }).waitFor({ timeout: 30_000 })
  await page.waitForTimeout(1500)
  check('rejected send: dispatch failed for this order and voucher', dispatch() === `failed|1|${hotelDoc}`, dispatch())
  check('rejected send: still Confirmado and still in the view', (await detail.locator('[data-state="confirmed"]').count()) === 1 && (await view('Hotel').count()) === 1)

  writeFileSync('qa-graph-mode', 'ok')
  await detail.getByRole('button', { name: 'Reintentar voucher' }).click()
  await detail.locator('[data-state="processed"]').waitFor({ timeout: 30_000 })
  await page.waitForTimeout(1500)
  await shot('template-sent')
  check('successful send: the detail turns Procesado without reloading', (await page.evaluate(() => window.__qaSamePage === true)) && (await detail.locator('[data-state="processed"]').count()) === 1)
  check('successful send: the row leaves Confirmados without reloading', (await view('Hotel').count()) === 0)
  check('successful send: dispatch sent, attempt 2, same voucher document', dispatch() === `sent|2|${hotelDoc}`, dispatch())
  check('one message stored for the order chat', sql(`select count(*) || '|' || max(status) || '|' || max(template_name) from public.messages where conversation_id = '${hotelChat}'`) === '1|sent|voucher_pedido_validado')
  check('logistics status itself is unchanged', sql(`select status from public.order_logistics where order_id = '${hotel}'`) === 'voucher_validated')

  const calls = existsSync(`${OUT}/outbound-calls.jsonl`) ? readFileSync(`${OUT}/outbound-calls.jsonl`, 'utf8').trim().split('\n').map((l) => JSON.parse(l)) : []
  const sends = calls.filter((c) => c.kind === 'send')
  const last = sends.at(-1)?.body
  check('double received exactly the two attempts', sends.length === 2, `sends=${sends.length}`)
  check('template, language and recipient are the expected ones', last?.template?.name === 'voucher_pedido_validado' && last?.template?.language?.code === 'es' && String(last?.to).replace('+', '') === '51911222333', `${last?.template?.name} ${last?.to}`)
  check('the header image is this voucher document', JSON.stringify(last?.template?.components ?? []).includes(hotelDoc))

  await choose('Procesados')
  await view('Hotel').waitFor({ timeout: 15_000 })
  check('the Procesados filter now contains it', (await badge('Hotel')).text === 'Procesado')
  await choose('Confirmados')
  await page.waitForTimeout(1200)
  check('and Confirmados no longer does', (await view('Hotel').count()) === 0)
  check('no uncaught page errors during the send', errors.length === 0, errors.slice(0, 3).join(' | '))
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
