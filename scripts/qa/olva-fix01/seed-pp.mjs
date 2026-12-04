// Synthetic fixtures for the payment-pending E2E (phase C). Extends seed.json; loopback Supabase only.
import { createClient } from '@supabase/supabase-js'
import { readFileSync, writeFileSync } from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
if (!url || !key || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('Expected a disposable loopback Supabase')
const admin = createClient(url, key, { auth: { persistSession: false } })
const must = async (request) => { const { data, error } = await request; if (error) throw new Error(JSON.stringify(error)); return data }
const seed = JSON.parse(readFileSync('scripts/qa/olva-fix01/seed.json', 'utf8'))

let phone = 51900000500
async function chat(acct, owner, name, routing) {
  phone += 1
  const contact = await must(admin.from('contacts').insert({ account_id: acct, user_id: owner, phone: String(phone), name }).select('id').single())
  const conv = await must(admin.from('conversations').insert({ account_id: acct, user_id: owner, contact_id: contact.id }).select('id').single())
  // The customer wrote just now: inside the 24h WhatsApp service window the manual Flow start requires.
  await must(admin.from('messages').insert({ conversation_id: conv.id, sender_type: 'customer', content_type: 'text', content_text: 'Hola, quiero pagar', status: 'delivered' }))
  if (routing) await must(admin.from('conversation_routing').insert({ conversation_id: conv.id, account_id: acct, stage: routing }))
  return conv.id
}
const payText = (amount) => `📌 Nombre completo:\n📌 DNI:\n📌 Dirección de destino:\n🤳Número de WhatsApp:\n\n💳 Adelanto de S/ ${amount}\n\n▶️ Plin: 900000000 - QA SINTETICO`
// Mirrors the real "Pregunta - Métodos de pago 2.0": four payment-instruction nodes (S/ 20/30/40/50) opted in,
// plus an unflagged "thanks" node. The start node is re-pointed per scenario (QA fixture only).
async function paymentFlow(name, flagged) {
  const f = await must(admin.from('flows').insert({
    user_id: seed.sup, account_id: seed.account, name, status: 'active', trigger_type: 'manual', entry_node_id: 'start',
  }).select('id').single())
  const nodes = [{ flow_id: f.id, node_key: 'start', node_type: 'start', config: { next_node_key: 'send_message_12' } }]
  for (const [key, amount] of [['send_message_12', 20], ['send_message_8', 30], ['send_message_5', 40], ['send_message_2', 50]]) {
    nodes.push({ flow_id: f.id, node_key: key, node_type: 'send_message',
      config: { text: payText(amount), next_node_key: 'fin', ...(flagged ? { mark_payment_pending_24h: true } : {}) } })
  }
  nodes.push({ flow_id: f.id, node_key: 'send_message_13', node_type: 'send_message', config: { text: '¡Muchas gracias por su compra!', next_node_key: 'fin' } })
  nodes.push({ flow_id: f.id, node_key: 'fin', node_type: 'end', config: {} })
  await must(admin.from('flow_nodes').insert(nodes))
  return f.id
}
const pp = {
  flowMarked: await paymentFlow('Pregunta - Métodos de pago 2.0', true),
  // Equivalent payment texts in ANOTHER flow, without the opt-in: must never activate the marker.
  flowPlain: await paymentFlow('Otro flow con texto equivalente', false),
  // 'shared' lets Logística open the chat, so "does not see the badge" is not just "does not see the chat".
  ok: await chat(seed.account, seed.sup, 'PP Uno', 'shared'),
  fail: await chat(seed.account, seed.sup, 'PP Dos', null),
  plain: await chat(seed.account, seed.sup, 'PP Tres', null),
  edge: await chat(seed.account, seed.sup, 'PP Borde', null),
  edgePlus: await chat(seed.account, seed.sup, 'PP BordeMas', null),
  other: await chat(seed.outAccount, seed.out, 'PP Ajena', null),
  amt30: await chat(seed.account, seed.sup, 'PP Treinta', null),
  amt40: await chat(seed.account, seed.sup, 'PP Cuarenta', null),
  amt50: await chat(seed.account, seed.sup, 'PP Cincuenta', null),
  thanks: await chat(seed.account, seed.sup, 'PP Gracias', null),
}
writeFileSync } from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
if (!url || !key || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('Expected a disposable loopback Supabase')
const admin = createClient(url, key, { auth: { persistSession: false } })
const must = async (request) => { const { data, error } = await request; if (error) throw new Error(JSON.stringify(error)); return data }
const seed = JSON.parse(readFileSync('scripts/qa/olva-fix01/seed.json', 'utf8'))

let phone = 51900000500
async function chat(acct, owner, name, routing) {
  phone += 1
  const contact = await must(admin.from('contacts').insert({ account_id: acct, user_id: owner, phone: String(phone), name }).select('id').single())
  const conv = await must(admin.from('conversations').insert({ account_id: acct, user_id: owner, contact_id: contact.id }).select('id').single())
  // The customer wrote just now: inside the 24h WhatsApp service window the manual Flow start requires.
  await must(admin.from('messages').insert({ conversation_id: conv.id, sender_type: 'customer', content_type: 'text', content_text: 'Hola, quiero pagar', status: 'delivered' }))
  if (routing) await must(admin.from('conversation_routing').insert({ conversation_id: conv.id, account_id: acct, stage: routing }))
  return conv.id
}
async function flow(name, marked) {
  const f = await must(admin.from('flows').insert({
    user_id: seed.sup, account_id: seed.account, name, status: 'active', trigger_type: 'manual', entry_node_id: 'start',
  }).select('id').single())
  await must(admin.from('flow_nodes').insert([
    { flow_id: f.id, node_key: 'start', node_type: 'start', config: { next_node_key: 'pay' } },
    { flow_id: f.id, node_key: 'pay', node_type: 'send_message',
      config: { text: 'Métodos de pago (texto sintético de QA)', next_node_key: 'fin', ...(marked ? { mark_payment_pending_24h: true } : {}) } },
    { flow_id: f.id, node_key: 'fin', node_type: 'end', config: {} },
  ]))
  return f.id
}
const pp = {
  flowMarked: await flow('PP flow marcado', true),
  flowPlain: await flow('PP flow sin marca', false),
  // 'shared' lets Logística open the chat, so "does not see the badge" is not just "does not see the chat".
  ok: await chat(seed.account, seed.sup, 'PP Uno', 'shared'),
  fail: await chat(seed.account, seed.sup, 'PP Dos', null),
  plain: await chat(seed.account, seed.sup, 'PP Tres', null),
  edge: await chat(seed.account, seed.sup, 'PP Borde', null),
  edgePlus: await chat(seed.account, seed.sup, 'PP BordeMas', null),
  other: await chat(seed.outAccount, seed.out, 'PP Ajena', null),
}
writeFileSync('scripts/qa/olva-fix01/seed.json', JSON.stringify({ ...seed, pp }))
console.log('seed-pp ok')
