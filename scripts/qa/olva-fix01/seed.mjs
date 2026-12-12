// Synthetic fixtures only. Refuses any non-loopback Supabase URL.
import { createClient } from '@supabase/supabase-js'
import { createCipheriv, randomBytes } from 'node:crypto'
import { writeFileSync } from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
if (!url || !key || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('Expected a disposable loopback Supabase')
const admin = createClient(url, key, { auth: { persistSession: false } })
const must = async (request) => { const { data, error } = await request; if (error) throw new Error(JSON.stringify(error)); return data }
const password = 'Olva-synthetic-Passw0rd!'
const encrypt = (text) => {
  const iv = randomBytes(12)
  const c = createCipheriv('aes-256-gcm', Buffer.from(process.env.ENCRYPTION_KEY, 'hex'), iv)
  const enc = Buffer.concat([c.update(text, 'utf8'), c.final()])
  return `${iv.toString('hex')}:${enc.toString('hex')}:${c.getAuthTag().toString('hex')}`
}
async function user(email) {
  const { data, error } = await admin.auth.admin.createUser({ email, password, email_confirm: true })
  if (error) throw error
  return data.user.id
}
const sup = await user('fix01-supervisor@example.invalid')
const logi = await user('fix01-logistics@example.invalid')
const comm = await user('fix01-commercial@example.invalid')
const out = await user('fix01-outsider@example.invalid')
const account = (await must(admin.from('profiles').select('account_id').eq('user_id', sup).single())).account_id
const outAccount = (await must(admin.from('profiles').select('account_id').eq('user_id', out).single())).account_id
await must(admin.from('profiles').update({ account_role: 'owner', operational_role: 'supervisor' }).eq('user_id', sup))
await must(admin.from('profiles').update({ account_id: account, account_role: 'agent' }).eq('user_id', logi))
await must(admin.from('profiles').update({ operational_role: 'logistics' }).eq('user_id', logi))
await must(admin.from('profiles').update({ account_id: account, account_role: 'agent' }).eq('user_id', comm))
await must(admin.from('profiles').update({ operational_role: 'commercial' }).eq('user_id', comm))
await must(admin.from('profiles').update({ account_role: 'owner', operational_role: 'supervisor' }).eq('user_id', out))

for (const a of [account, outAccount]) {
  await must(admin.from('order_integration_settings').upsert({ account_id: a, confirm_enabled: true, logistics_mvp_enabled: true, multiproduct_enabled: true }, { onConflict: 'account_id' }))
  await must(admin.from('order_shipment_settings').upsert({ account_id: a, shalom_tracking_enabled: true, shalom_auto_register_from_voucher: true }, { onConflict: 'account_id' }))
}
await must(admin.from('whatsapp_config').insert({ account_id: account, user_id: sup, phone_number_id: '100000000000001', access_token: encrypt('synthetic-token-not-real') }))
await must(admin.from('message_templates').insert({
  account_id: account, user_id: sup, name: 'pedido_embalado_listo', language: 'es', status: 'APPROVED',
  header_type: 'image', category: 'Utility',
  body_text: 'Hola {{1}}, tu pedido de {{2}} con destino {{3}} está embalado y listo para despacho.',
}))
await must(admin.from('order_logistics_settings').upsert({
  account_id: account, packaging_template_name: 'pedido_embalado_listo', packaging_template_language: 'es',
  packaging_template_params: ['customer_name', 'product', 'destination'],
}, { onConflict: 'account_id' }))

let phone = 51900000100
async function order(acct, owner, name, requestKey) {
  phone += 1
  const contact = await must(admin.from('contacts').insert({ account_id: acct, user_id: owner, phone: String(phone), name }).select('id').single())
  const conv = await must(admin.from('conversations').insert({ account_id: acct, user_id: owner, contact_id: contact.id }).select('id').single())
  const o = await must(admin.from('order_confirmations').insert({
    account_id: acct, conversation_id: conv.id, customer_name: name, phone: String(phone), product: 'Producto sintético',
    quantity: 1, price: 99, destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: requestKey, delivery_status: 'held',
  }).select('id').single())
  return { order: o.id, conversation: conv.id }
}
const A = await order(account, sup, 'Olva Foto', 'fix01-a')
const B = await order(account, sup, 'Olva Falla', 'fix01-b')
// Logistics may only work conversations already handed off to its stage (routing rule); order B models that.
await must(admin.from('conversation_routing').insert({ conversation_id: B.conversation, account_id: account, stage: 'logistics' }))
const S = await order(account, sup, 'Shalom Control', 'fix01-shalom')
const X = await order(outAccount, out, 'Otra Cuenta', 'fix01-x')
writeFileSync('scripts/qa/olva-fix01/seed.json', JSON.stringify({
  account, outAccount, sup, logi, comm, out, password, A, B, S, X,
  emails: { sup: 'fix01-supervisor@example.invalid', logi: 'fix01-logistics@example.invalid', comm: 'fix01-commercial@example.invalid', out: 'fix01-outsider@example.invalid' },
}))
console.log('seed ok')
