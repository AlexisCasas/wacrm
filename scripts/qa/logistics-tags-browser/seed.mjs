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
const PEOPLE = { sup: 'Sara Supervisora', logi: 'Lucia Logistica', comm: 'Carla Comercial', supB: 'Beto Otra Cuenta' }
const users = {}
for (const [name, fullName] of Object.entries(PEOPLE)) {
  const email = `tags-${name.toLowerCase()}@example.invalid`
  const { data, error } = await admin.auth.admin.createUser({ email, password: PASSWORD, email_confirm: true, user_metadata: { full_name: fullName } })
  if (error) throw error
  users[name] = { id: data.user.id, email, fullName }
}
const sql = (text) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const accountA = sql(`select account_id from public.profiles where user_id = '${users.sup.id}'`)
const accountB = sql(`select account_id from public.profiles where user_id = '${users.supB.id}'`)

// Two statements on purpose: moving a profile to another account clears its operational role, so the area is set after.
const people = [[users.sup, accountA, 'owner', 'supervisor'], [users.logi, accountA, 'agent', 'logistics'], [users.comm, accountA, 'agent', 'commercial'], [users.supB, accountB, 'owner', 'supervisor']]
sql(people.map(([u, acc, role, area]) => `update public.profiles set account_id = '${acc}', account_role = '${role}', full_name = '${u.fullName}' where user_id = '${u.id}';
  update public.profiles set operational_role = '${area}' where user_id = '${u.id}';`).join('\n'))
for (const [u, acc, role, area] of people) {
  const got = sql(`select account_id::text || ' ' || account_role || ' ' || coalesce(operational_role::text, 'none') from public.profiles where user_id = '${u.id}'`)
  if (got !== `${acc} ${role} ${area}`) throw new Error(`fixture role not applied for ${u.email}: ${got}`)
}
for (const acc of [accountA, accountB]) {
  sql(`insert into public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) values ('${acc}', true, true)
       on conflict (account_id) do update set logistics_mvp_enabled = true;`)
}

const tags = {}
for (const [name, color] of [['Pagado', '#22c55e'], ['Urgente', '#ef4444']]) {
  tags[name] = sql(`insert into public.tags (user_id, account_id, name, color) values ('${users.sup.id}', '${accountA}', '${name}', '${color}') returning id`)
}
let n = 0
const chat = (customer, withOrder) => {
  n += 1
  const out = sql(`
    with c as (insert into public.contacts (user_id, account_id, phone, name) values ('${users.sup.id}', '${accountA}', '5199977000${n}', '${customer}') returning id),
         v as (insert into public.conversations (user_id, account_id, contact_id) select '${users.sup.id}', '${accountA}', id from c returning id, contact_id),
         m as (insert into public.messages (conversation_id, sender_type, content_type, content_text) select id, 'customer', 'text', 'hola ${customer}' from v returning 1)
    select (select contact_id from v) || ' ' || (select id from v)`)
  const [contact, conversation] = out.split(' ')
  if (withOrder) {
    const order = sql(`insert into public.order_confirmations (account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      values ('${accountA}', '${conversation}', '${customer}', '900000000', 'Producto sintetico', 1, 10, 'Agencia sintetica', 'Vendedor', 'Vendedor', 'tags-e2e-${n}', 'held') returning id`)
    sql(`select public.apply_order_confirmed_routing('${accountA}', '${conversation}', NULL, 'QA', '${order}')`)
  }
  return { contact, conversation }
}
const chats = {
  logistics: chat('Cliente Logistica Uno', true),
  logistics2: chat('Cliente Logistica Dos', true),
  commercial: chat('Cliente Comercial Uno', false),
}
fs.writeFileSync('scripts/qa/logistics-tags-browser/seed.json', JSON.stringify({ password: PASSWORD, accountA, accountB, users, tags, chats }))
console.log('seeded', { accountA, accountB, chats })
