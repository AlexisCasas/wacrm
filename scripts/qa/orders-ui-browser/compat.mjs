// The PREVIOUS application (62973a82) running against the NEW schema, and again after the restore SQL. Disposable stack, synthetic data.
import { execFileSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { createClient } from '@supabase/supabase-js'
import { chromium } from 'playwright'

const { NEXT_PUBLIC_SUPABASE_URL: API, SUPABASE_SERVICE_ROLE_KEY: SERVICE, QA_DB_URL: DB, QA_APP_URL: APP } = process.env
for (const target of [API, DB, APP]) if (!/@?(127\.0\.0\.1|localhost):/.test(target ?? '')) throw new Error('QA runs only against a local disposable stack')
const sql = (text) => execFileSync('psql', [DB, '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', text]).toString().trim()
let failed = 0
const check = (name, ok, detail = '') => {
  if (!ok) failed++
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ` (${detail})` : ''}`)
}
const admin = createClient(API, SERVICE, { auth: { persistSession: false } })
const email = 'compat@orders-ui.qa.test'
const password = `Qa-${randomUUID()}`
const created = await admin.auth.admin.createUser({ email, password, email_confirm: true })
if (created.error) throw created.error
const user = created.data.user.id
const account = sql(`select account_id from public.profiles where user_id = '${user}'`)
sql(`insert into public.order_integration_settings (account_id, logistics_mvp_enabled) values ('${account}', true) on conflict (account_id) do update set logistics_mvp_enabled = true;
     insert into public.order_payment_settings (account_id, order_payments_enabled) values ('${account}', true);
     update public.profiles set operational_role = 'logistics', locale = 'es' where user_id = '${user}'`)
const ids = {}
for (const [i, name] of ['Alfa', 'Bravo', 'Oculto', 'India'].entries()) {
  ids[name] = randomUUID()
  sql(`insert into public.order_confirmations (id, account_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       values ('${ids[name]}', '${account}', now() - interval '${i + 1} minutes', 'Cliente ${name}', '900000000', 'Producto QA', 1, 100, 'Lima', 'Vendedor QA', 'QA', '${ids[name]}', 'held')`)
}
// Bravo: voucher validated, no template (old rule: processed; new rule: confirmed). Oculto: removed from the list by the new application.
const doc = randomUUID()
sql(`alter table public.order_logistics disable trigger user; alter table public.order_documents disable trigger user; alter table public.order_logistics drop constraint order_logistics_status_shape;
     insert into public.order_logistics (order_id, account_id, status) values ('${ids.Bravo}', '${account}', 'voucher_validated');
     insert into public.order_documents (id, account_id, order_id, kind, status, association, version, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, reviewed_data, validated_by, validated_at, uploaded_by)
       values ('${doc}', '${account}', '${ids.Bravo}', 'voucher', 'validated', 'direct', 1, '${doc}', 'account-${account}/${doc}.pdf', 'q.pdf', 'application/pdf', 10, '${'0'.repeat(64)}', 'upload', '{}'::jsonb, '${user}', now(), '${user}');
     update public.order_logistics set voucher_document_id = '${doc}' where order_id = '${ids.Bravo}';
     alter table public.order_logistics enable trigger user; alter table public.order_documents enable trigger user;
     update public.order_integration_settings set logistics_mvp_enabled = true where account_id = '${account}';
     insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) values ('${account}', true);
     alter table public.order_shipments disable trigger user;
     insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, created_by) values ('${ids.India}', '${account}', '1234567', 'QAX1', 'at_origin', 'active', '${user}');
     alter table public.order_shipments enable trigger user;
     insert into public.confirmed_order_list_exclusions (account_id, order_id, excluded_by) values ('${account}', '${ids.Oculto}', '${user}')`)

const browser = await chromium.launch()
const page = await browser.newPage({ viewport: { width: 1600, height: 1000 }, locale: 'es-PE' })
const errors = []
page.on('pageerror', (e) => errors.push(e.message))
const view = (name) => page.getByRole('button', { name: `Ver el pedido de Cliente ${name}` })
const rows = async () => {
  await page.waitForTimeout(2000)
  const out = []
  for (const name of Object.keys(ids)) if (await view(name).count()) out.push(name)
  return out.join(',')
}
const choose = async (option) => {
  await page.getByLabel('Filtrar por estado').filter({ hasText: 'Estado:' }).click()
  await page.getByRole('option', { name: option, exact: true }).click()
}
try {
  await page.goto(`${APP}/login`)
  await page.locator('#email').fill(email)
  await page.locator('#password').fill(password)
  await page.locator('button[type="submit"]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 60_000 })
  const open = async () => {
    await page.goto(`${APP}/confirmed-orders`)
    await view('Alfa').waitFor({ timeout: 60_000 })
  }
  await open()
  let got = await rows()
  check('old app + new schema: the list loads (it does not know about removed orders)', got === 'Alfa,Bravo,Oculto,India', got)
  await choose('Procesados')
  got = await rows()
  check('old app + new schema: Procesados already follows the new rule', got === '', got)
  await choose('Confirmado')
  got = await rows()
  check('old app + new schema: at origin is no longer processed and the removed order stays hidden in the Estado filter', got === 'Alfa,Bravo,India', got)

  sql(execFileSync('cat', [process.env.QA_RESTORE_SQL]).toString())
  await open()
  await choose('Procesados')
  got = await rows()
  check('after restore: Procesados follows the previous rule again (validated and at origin)', got === 'Bravo,India', got)
  await choose('Confirmado')
  got = await rows()
  check('after restore: the removed order is visible again in the Estado filter', got === 'Alfa,Oculto', got)
  const md5 = (n) => sql(`select md5(regexp_replace(prosrc, '\\s+', '', 'g')) from pg_proc where proname = '${n}'`)
  const production = { order_ui_status: '096417765bb0c0cc7bb0dc5f609b51e1', confirmed_orders_by_ui_status: '00058e66121bc03673f569c45645d839', inbox_conversation_order_states: '6b51a462dd7a679435a3fea972f9f992' }
  for (const [n, want] of Object.entries(production)) check(`after restore: ${n} is byte-equivalent to production`, md5(n) === want, md5(n))
  check('no uncaught page errors', errors.length === 0, errors.slice(0, 3).join(' | '))
} catch (error) {
  check('compat run completed', false, String(error.message ?? error).split('\n')[0])
} finally {
  await browser.close()
}
console.log(`COMPAT failed=${failed}`)
process.exit(failed ? 1 : 0)
