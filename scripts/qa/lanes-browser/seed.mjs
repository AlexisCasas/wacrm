// Synthetic seed of a disposable Supabase (GitHub Actions runner only). Refuses any URL that is not loopback. No real data.
import { createClient } from '@supabase/supabase-js'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
const db = process.env.DB_URL
const loopback = /^(http|postgresql):\/\/([^@/]*@)?(127\.0\.0\.1|localhost)[:/]/
if (!url || !key || !db || !loopback.test(url) || !loopback.test(db)) throw new Error('refusing: not the local disposable Supabase')

const admin = createClient(url, key, { auth: { persistSession: false } })
const password = 'Qa-synthetic-Passw0rd!'
const users = {}
for (const name of ['agent', 'viewer', 'other']) {
  const email = `lanes-${name}@example.invalid`
  const { data, error } = await admin.auth.admin.createUser({ email, password, email_confirm: true, user_metadata: { full_name: `QA ${name}` } })
  if (error) throw error
  users[name] = { id: data.user.id, email }
}
const sql = (text) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const account = sql(`select account_id from public.profiles where user_id = '${users.agent.id}'`)
sql(`update public.profiles set account_id = '${account}', account_role = 'viewer' where user_id = '${users.viewer.id}'`)

const first = (q) => sql(q).split('\n')[0]
const product = first(`insert into public.custom_fields (user_id, account_id, field_name) values ('${users.agent.id}','${account}','QA producto') returning id`)
const destination = first(`insert into public.custom_fields (user_id, account_id, field_name) values ('${users.agent.id}','${account}','QA destino') returning id`)
sql(`insert into public.account_flow_followup_settings (account_id, mode, product_field_id, destination_field_id) values ('${account}','on','${product}','${destination}')`)
const flow = first(`insert into public.flows (user_id, account_id, name, trigger_type, trigger_config, entry_node_id) values ('${users.agent.id}','${account}','QA producto','keyword','{"keywords":["qa"]}','start') returning id`)
sql(`insert into public.flow_nodes (flow_id, node_key, node_type, config) values
  ('${flow}','start','start','{"next_node_key":"mark"}'),
  ('${flow}','mark','set_contact_field','{"field":"custom:${product}","value":"QA","next_node_key":"end"}'),
  ('${flow}','end','end','{}')`)
const contact = first(`insert into public.contacts (user_id, account_id, phone, name) values ('${users.agent.id}','${account}','+15610000001','Cliente QA') returning id`)
const conversation = first(`insert into public.conversations (user_id, account_id, contact_id) values ('${users.agent.id}','${account}','${contact}') returning id`)
sql(`insert into public.messages (conversation_id, sender_type, content_type, content_text, message_id, status) values ('${conversation}','customer','text','hola','wamid.qa.1','delivered');
  insert into public.flow_runs (flow_id, user_id, account_id, contact_id, conversation_id, status, lane, current_node_key) values ('${flow}','${users.agent.id}','${account}','${contact}','${conversation}','active','follow_up','mark');
  insert into public.flow_inbound_queue (account_id, contact_id, message_wamid, input, state, review_reason) values ('${account}','${contact}','wamid.qa.held','{}','review','ai_outcome_unknown')`)

const contact2 = first(`insert into public.contacts (user_id, account_id, phone, name) values ('${users.agent.id}','${account}','+15610000002','Cliente Recordatorio') returning id`)
const conversation2 = first(`insert into public.conversations (user_id, account_id, contact_id) values ('${users.agent.id}','${account}','${contact2}') returning id`)
sql(`insert into public.messages (conversation_id, sender_type, content_type, content_text, message_id, status) values ('${conversation2}','customer','text','hola','wamid.qa.2','delivered');
  insert into public.flow_runs (flow_id, user_id, account_id, contact_id, conversation_id, status, lane, current_node_key) values ('${flow}','${users.agent.id}','${account}','${contact2}','${conversation2}','active','reminder','mark')`)

fs.writeFileSync('scripts/qa/lanes-browser/seed.json', JSON.stringify({ password, users, account, contact, conversation, flow, contact2, conversation2 }))
