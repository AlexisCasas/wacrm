// CALL-ROUTE-01: synthetic seed of a disposable Supabase (GitHub Actions runner only). Refuses any URL that is not loopback.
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
const PEOPLE = { sup: 'Sara Supervisora', logi: 'Lucia Logistica', comm: 'Carla Comercial' }
const users = {}
for (const [name, fullName] of Object.entries(PEOPLE)) {
  const email = `calls-${name}@example.invalid`
  const { data, error } = await admin.auth.admin.createUser({ email, password: PASSWORD, email_confirm: true, user_metadata: { full_name: fullName } })
  if (error) throw error
  users[name] = { id: data.user.id, email, fullName }
}
const sql = (text) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const account = sql(`select account_id from public.profiles where user_id = '${users.sup.id}'`)

// Two statements on purpose: moving a profile to another account clears its operational role, so the area is set after.
for (const [u, role, area] of [[users.sup, 'owner', 'supervisor'], [users.logi, 'agent', 'logistics'], [users.comm, 'agent', 'commercial']]) {
  sql(`update public.profiles set account_id = '${account}', account_role = '${role}', full_name = '${u.fullName}' where user_id = '${u.id}';
       update public.profiles set operational_role = '${area}' where user_id = '${u.id}';`)
}
sql(`insert into public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) values ('${account}', true, true)
     on conflict (account_id) do update set confirm_enabled = true, logistics_mvp_enabled = true;`)
// Before any order: only orders confirmed after payments are on are tracked, and the Logistics panel reads through this switch.
sql(`insert into public.order_payment_settings (account_id, order_payments_enabled) values ('${account}', true)
     on conflict (account_id) do update set order_payments_enabled = true;`)
// The pilot number the server gate accepts. The token is not a real one and no test reaches Meta.
sql(`insert into public.whatsapp_config (user_id, account_id, phone_number_id, access_token, status)
     values ('${users.sup.id}', '${account}', '740434745820831', 'synthetic-not-a-token', 'connected')`)

let n = 0
const chat = (customer) => {
  n += 1
  const phone = `5190000030${n}`
  const [contact, conversation] = sql(`
    with c as (insert into public.contacts (user_id, account_id, phone, name) values ('${users.sup.id}', '${account}', '${phone}', '${customer}') returning id),
         v as (insert into public.conversations (user_id, account_id, contact_id) select '${users.sup.id}', '${account}', id from c returning id, contact_id),
         m as (insert into public.messages (conversation_id, sender_type, content_type, content_text) select id, 'customer', 'text', 'mensaje de ${customer}' from v returning 1)
    select (select contact_id from v) || ' ' || (select id from v)`).split(' ')
  return { customer, phone, contact, conversation }
}
const order = (c) => sql(`insert into public.order_confirmations (account_id, conversation_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
  values ('${account}', '${c.conversation}', '${c.contact}', '${c.customer}', '900000000', 'Producto sintetico', 1, 10, 'Agencia sintetica', 'V', 'V', 'calls-e2e-' || gen_random_uuid(), 'held')`)

const chats = {
  // no orders, commercial stage
  noOrder: chat('Cliente Sin Pedido'),
  // active order while the chat is still in the commercial stage: Logistics needs the temporary access
  activeOrder: chat('Cliente Con Pedido'),
  // no active order while the chat is in the logistics stage: Commercial needs the temporary access
  finished: chat('Cliente Ya Atendido'),
}
order(chats.activeOrder)
sql(`insert into public.conversation_routing (conversation_id, account_id, stage, updated_by, version)
     values ('${chats.finished.conversation}', '${account}', 'logistics', '${users.sup.id}', 1)`)

fs.writeFileSync('scripts/qa/call-routing-browser/seed.json', JSON.stringify({ password: PASSWORD, account, users, chats }))
console.log('seeded', { account, chats })
