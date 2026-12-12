// Synthetic seed of a disposable Supabase (GitHub Actions runner only). Refuses any URL that is not loopback. No real data, no secrets.
import { createClient } from '@supabase/supabase-js'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
const db = process.env.DB_URL
const loopback = /^(http|postgresql):\/\/([^@/]*@)?(127\.0\.0\.1|localhost)[:/]/
if (!url || !key || !db || !loopback.test(url) || !loopback.test(db)) throw new Error('refusing: not the local disposable Supabase')

const admin = createClient(url, key, { auth: { persistSession: false } })
const PASSWORD = 'Qa-synthetic-Passw0rd!'
const PEOPLE = {
  sup: 'Sara Supervisora', logi: 'Lucia Logistica', logi2: 'Mario Logistica', comm: 'Carla Comercial', supB: 'Beto Otra Cuenta', cob: 'Celia Cobranza',
}
const users = {}
for (const [name, fullName] of Object.entries(PEOPLE)) {
  const email = `f3-${name.toLowerCase()}@example.invalid`
  const { data, error } = await admin.auth.admin.createUser({ email, password: PASSWORD, email_confirm: true, user_metadata: { full_name: fullName } })
  if (error) throw error
  users[name] = { id: data.user.id, email, fullName }
}

const sql = (text) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const accountA = sql(`select account_id from public.profiles where user_id = '${users.sup.id}'`)
const accountB = sql(`select account_id from public.profiles where user_id = '${users.supB.id}'`)

// Two statements on purpose: moving a profile to another account clears its operational role (20261121000000), so the area is set after.
const profile = (u, account, accountRole, area) =>
  `update public.profiles set account_id = '${account}', account_role = '${accountRole}', full_name = '${u.fullName}' where user_id = '${u.id}';
   update public.profiles set operational_role = ${area === 'none' ? 'null' : `'${area}'`} where user_id = '${u.id}';`
const people = [
  [users.sup, accountA, 'owner', 'supervisor'],
  [users.logi, accountA, 'agent', 'logistics'],
  [users.logi2, accountA, 'agent', 'logistics'],
  [users.comm, accountA, 'agent', 'commercial'],
  [users.supB, accountB, 'owner', 'supervisor'],
  // D05: Collections is not a role. A plain agent with no operational area, who gets the limited permission below.
  [users.cob, accountA, 'agent', 'none'],
]
sql(people.map((p) => profile(...p)).join('\n'))
// A fixture without its role would make every denial check pass for the wrong reason.
for (const [u, account, accountRole, area] of people) {
  const got = sql(`select account_id::text || ' ' || account_role || ' ' || coalesce(operational_role::text, 'none') from public.profiles where user_id = '${u.id}'`)
  if (got !== `${account} ${accountRole} ${area}`) throw new Error(`fixture role not applied for ${u.email}: ${got}`)
}

// Switches first: orders created afterwards are tracked for payments.
for (const account of [accountA, accountB]) {
  sql(`
    insert into public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) values ('${account}', true, true)
      on conflict (account_id) do update set logistics_mvp_enabled = true;
    insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) values ('${account}', true)
      on conflict (account_id) do update set shalom_tracking_enabled = true;
    insert into public.order_payment_settings (account_id, order_payments_enabled) values ('${account}', true)
      on conflict (account_id) do update set order_payments_enabled = true;
    insert into public.non_pickup_case_settings (account_id, enabled) values ('${account}', true)
      on conflict (account_id) do update set enabled = true;
    insert into public.order_cancellation_refund_settings (account_id, recording_enabled) values ('${account}', true)
      on conflict (account_id) do update set recording_enabled = true;
    insert into public.logistics_incident_settings (account_id, enabled) values ('${account}', true)
      on conflict (account_id) do update set enabled = true;
    insert into public.late_cancellation_settings (account_id, requests_enabled) values ('${account}', true)
      on conflict (account_id) do update set requests_enabled = true;
    insert into public.order_advance_settings (account_id, enabled) values ('${account}', true)
      on conflict (account_id) do update set enabled = true;
    insert into public.non_pickup_unit_settings (account_id, enabled) values ('${account}', true)
      on conflict (account_id) do update set enabled = true;
    insert into public.recovery_candidate_settings (account_id, identification_enabled) values ('${account}', true)
      on conflict (account_id) do update set identification_enabled = true;
  `)
}

// Granted through the real function (account owner), not by writing the table. The logistics module must already be on.
const granted = await admin.rpc('set_advance_collections_member', { p_account: accountA, p_actor: users.sup.id, p_member: users.cob.id, p_allowed: true })
if (granted.error) throw granted.error

let n = 0
const order = (customer, price) => {
  n += 1
  return sql(`
    with c as (insert into public.contacts (user_id, account_id, phone, name) values ('${users.sup.id}', '${accountA}', '5199966000${n}', '${customer}') returning id),
         v as (insert into public.conversations (user_id, account_id, contact_id) select '${users.sup.id}', '${accountA}', id from c returning id)
    insert into public.order_confirmations (account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    select '${accountA}', id, '${customer}', '900000000', 'Producto sintetico', 1, ${price}, 'Agencia sintetica', 'Vendedor', 'Vendedor', 'f3-e2e-${n}', 'held' from v
    returning id`)
}

// Shalom arrivals by age in Lima days. D20 arrives as the provider really sends it (local date and time).
const arrival = (customer, days, localTime) => {
  const id = order(customer, 50)
  const day = `((now() at time zone 'America/Lima')::date - ${days})`
  const raw = localTime ? `${day}::text || ' 09:00:09'` : `${day}::text`
  const instant = localTime ? `(${day}::text || ' 09:00:09')::timestamp at time zone 'America/Lima'` : `${day}::timestamp at time zone 'UTC'`
  sql(`
    insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by) values ('${id}', '${accountA}', '7654321${n}', 'QA12', '${users.sup.id}');
    select public.apply_shipment_poll('${accountA}', '${id}', null, 1, now() - interval '2 seconds', now() - interval '2 seconds', 'cron', 'ok', 200, 10,
      'at_destination', jsonb_build_object('destino_fecha', ${raw}), 'h', ${instant}, null, false, null, now());
  `)
  return id
}
const orders = {
  d19: arrival('Cliente D19', 19, false),
  d20: arrival('Cliente D20', 20, true),
  d30: arrival('Cliente D30', 30, false),
  refund: order('Cliente Devolucion', 100),
  lateVoucher: order('Cliente Cancelacion', 80),
  latePlain: order('Cliente Sin Voucher', 80),
  candidate: arrival('Cliente Candidato', 18, true),
}

// a voucher on file is what makes an ordinary cancellation "late"
sql(`
  with d as (select gen_random_uuid() as id)
  insert into public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
  select d.id, '${accountA}', '${orders.lateVoucher}', 'voucher', 'pending_review', 'direct', 'f3-e2e-late-voucher',
         'account-${accountA}/orders/${orders.lateVoucher}/vouchers/' || d.id || '/v.pdf', 'v.pdf', 'application/pdf', 10,
         encode(sha256(convert_to('f3-e2e-late', 'UTF8')), 'hex'), 'upload', '${users.logi.id}' from d`)

execFileSync('psql', [db, '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-v', `order_id=${orders.candidate}`, '-v', `actor_id=${users.logi.id}`,
  '-v', `actor_name=${users.logi.fullName}`, '-f', 'supabase/ci/f3-browser-candidate.sql'], { encoding: 'utf8' })

// An incident of one of the rules that wait for a decision, made by the real detector (switched off again inside the fixture).
execFileSync('psql', [db, '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-v', `account_id=${accountA}`, '-v', `user_id=${users.sup.id}`,
  '-f', 'supabase/ci/f3-browser-policy-incident.sql'], { encoding: 'utf8' })
orders.idle = sql(`select id from public.order_confirmations where account_id = '${accountA}' and request_key = 'f3-e2e-idle'`)

fs.writeFileSync('scripts/qa/f3-browser/seed.json', JSON.stringify({ password: PASSWORD, accountA, accountB, users, orders }))
console.log('seeded', { accountA, accountB, orders })
