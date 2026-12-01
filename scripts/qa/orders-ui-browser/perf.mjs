// Latency of the first page of "Pedidos confirmados" on a DISPOSABLE database with synthetic volume, through PostgREST with a signed-in user (RLS).
// Compares: the previous default (table query), the new default (state=confirmed read model + order_ui_states) and the read model without the option B rule.
import { execFileSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { writeFileSync } from 'node:fs'
import { createClient } from '@supabase/supabase-js'

const { NEXT_PUBLIC_SUPABASE_URL: API, NEXT_PUBLIC_SUPABASE_ANON_KEY: ANON, SUPABASE_SERVICE_ROLE_KEY: SERVICE, QA_DB_URL: DB } = process.env
for (const target of [API, DB]) if (!/@?(127\.0\.0\.1|localhost):/.test(target ?? '')) throw new Error('QA runs only against a local disposable stack')
const sql = (text) => execFileSync('psql', [DB, '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', text], { maxBuffer: 1 << 24 }).toString().trim()
const admin = createClient(API, SERVICE, { auth: { persistSession: false } })
const COLUMNS = 'id, confirmed_at, customer_name, product, quantity, price, seller_name, order_status, delivery_status, agency, destination, department, conversation_id'
const report = []

for (const total of [2000, 10000]) {
  const email = `perf-${total}@orders-ui.qa.test`
  const password = `Qa-${randomUUID()}`
  const created = await admin.auth.admin.createUser({ email, password, email_confirm: true })
  if (created.error) throw created.error
  const user = created.data.user.id
  const account = sql(`select account_id from public.profiles where user_id = '${user}'`)
  sql(`insert into public.order_integration_settings (account_id, logistics_mvp_enabled) values ('${account}', true) on conflict (account_id) do update set logistics_mvp_enabled = true;
       insert into public.order_payment_settings (account_id, order_payments_enabled) values ('${account}', true);
       insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) values ('${account}', true);
       update public.profiles set operational_role = 'logistics' where user_id = '${user}'`)
  sql(`insert into public.order_confirmations (account_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       select '${account}', now() - (g || ' minutes')::interval, 'Cliente ' || g, '900000000', 'Producto', 1, 100, 'Lima', 'Vendedor', 'QA', '${total}-' || g, 'held' from generate_series(1, ${total}) g`)
  // 30 % with a logistics row (half of them with the voucher template sent) and 10 % with a shipment
  sql(`alter table public.order_logistics drop constraint if exists order_logistics_status_shape;
       alter table public.order_logistics disable trigger user; alter table public.order_documents disable trigger user; alter table public.order_shipments disable trigger user;
       insert into public.order_logistics (order_id, account_id, status)
         select id, account_id, 'voucher_validated' from (select id, account_id, row_number() over (order by confirmed_at) n from public.order_confirmations where account_id = '${account}') x where n % 10 in (0, 1, 2);
       insert into public.order_documents (account_id, order_id, kind, status, association, version, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, reviewed_data, validated_by, validated_at, uploaded_by)
         select account_id, order_id, 'voucher', 'validated', 'direct', 1, 'perf-' || order_id, 'account-' || account_id || '/' || order_id || '.pdf', 'q.pdf', 'application/pdf', 10, repeat('0', 64), 'upload', '{}'::jsonb, '${user}', now(), '${user}' from public.order_logistics where account_id = '${account}';
       update public.order_logistics l set voucher_document_id = d.id from public.order_documents d where d.order_id = l.order_id and l.account_id = '${account}';
       alter table public.order_logistics enable trigger user; alter table public.order_documents enable trigger user`)
  const contact = randomUUID()
  const chat = randomUUID()
  sql(`insert into public.contacts (id, user_id, account_id, phone) values ('${contact}', '${user}', '${account}', '900000001');
       insert into public.conversations (id, user_id, account_id, contact_id) values ('${chat}', '${user}', '${account}', '${contact}');
       insert into public.order_customer_template_dispatches (account_id, order_id, voucher_document_id, kind, status, conversation_id, template_name, template_language, actor_user_id)
         select account_id, order_id, voucher_document_id, 'voucher', 'sent', '${chat}', 'qa', 'es', '${user}' from (select *, row_number() over (order by order_id) n from public.order_logistics where account_id = '${account}') x where n % 2 = 0;
       insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, created_by)
         select id, account_id, '1234567', 'QAXX', 'in_transit', 'active', '${user}' from (select id, account_id, row_number() over (order by confirmed_at) n from public.order_confirmations where account_id = '${account}') x where n % 10 = 5;
       alter table public.order_shipments enable trigger user;
       analyze public.order_confirmations; analyze public.order_logistics; analyze public.order_shipments; analyze public.order_financials; analyze public.order_documents; analyze public.order_customer_template_dispatches`)
  const client = createClient(API, ANON, { auth: { persistSession: false } })
  const signed = await client.auth.signInWithPassword({ email, password })
  if (signed.error) throw signed.error

  const page = (q) => q.eq('account_id', account).order('confirmed_at', { ascending: false }).order('id', { ascending: false }).limit(26)
  const table = () => page(client.from('order_confirmations').select(`${COLUMNS},confirmed_order_list_exclusions!left(order_id)`)).is('confirmed_order_list_exclusions', null)
  const byState = () => page(client.rpc('confirmed_orders_by_ui_status', { p_account_id: account, p_status: 'confirmed', p_financial: null }).select(COLUMNS))
  const first = await table()
  if (first.error) throw first.error
  const ids = first.data.map((r) => r.id)
  const labels = () => client.rpc('order_ui_states', { p_account_id: account, p_order_ids: ids })

  const measure = async (label, run) => {
    const ms = []
    for (let i = 0; i < 23; i++) {
      const t = performance.now()
      const { data, error } = await run()
      if (error) throw error
      if (!data.length) throw new Error(`${label}: empty`)
      if (i >= 3) ms.push(performance.now() - t) // three warm-up calls
    }
    ms.sort((a, b) => a - b)
    const row = { orders: total, query: label, p50_ms: Math.round(ms[10]), p95_ms: Math.round(ms[18]), max_ms: Math.round(ms[19]) }
    report.push(row)
    console.log(`PERF ${JSON.stringify(row)}`)
  }
  await measure('previous default: table query', table)
  await measure('new default: state=confirmed (option B rule)', byState)
  await measure('labels of one page: order_ui_states', labels)
  sql(readRestore())
  await measure('state=confirmed without the option B rule', byState)
  sql(`\n${execFileSync('cat', ['supabase/migrations/20261207000002_processed_requires_voucher_notice.sql']).toString()}`)
}
writeFileSync('qa-perf.json', JSON.stringify(report, null, 2))

function readRestore() {
  // the read models as they were after 20261207000001 (no option B rule)
  return execFileSync('cat', ['docs/ops/sql/restore-order-state-read-models.sql']).toString()
}
