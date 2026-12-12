// Synthetic fixtures only. Refuse any non-loopback Supabase URL.
import { createClient } from '@supabase/supabase-js'
import { writeFileSync } from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
if (!url || !key || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) {
  throw new Error('Expected a disposable loopback Supabase')
}
const admin = createClient(url, key, { auth: { persistSession: false } })
const must = async (request) => {
  const { data, error } = await request
  if (error) throw new Error(JSON.stringify(error))
  return data
}
const password = 'Olva-synthetic-Passw0rd!'
async function user(email) {
  const { data, error } = await admin.auth.admin.createUser({ email, password, email_confirm: true })
  if (error) throw error
  return data.user.id
}
const supervisor = await user('olva-supervisor@example.invalid')
const commercial = await user('olva-commercial@example.invalid')
const outsider = await user('olva-outside@example.invalid')
const account = (await must(admin.from('profiles').select('account_id').eq('user_id', supervisor).single())).account_id
await must(admin.from('profiles').update({ account_role: 'owner', operational_role: 'supervisor' }).eq('user_id', supervisor))
await must(admin.from('profiles').update({ account_id: account, account_role: 'agent', operational_role: 'commercial' }).eq('user_id', commercial))
await must(admin.from('profiles').update({ account_role: 'owner', operational_role: 'supervisor' }).eq('user_id', outsider))
const outsideAccount = (await must(admin.from('profiles').select('account_id').eq('user_id', outsider).single())).account_id
for (const accountId of [account, outsideAccount]) {
  await must(admin.from('order_integration_settings').upsert({
    account_id: accountId, confirm_enabled: true, logistics_mvp_enabled: true, multiproduct_enabled: true,
  }, { onConflict: 'account_id' }))
  await must(admin.from('order_shipment_settings').upsert({
    account_id: accountId, shalom_tracking_enabled: true, shalom_auto_register_from_voucher: true,
  }, { onConflict: 'account_id' }))
}
async function order(name, requestKey) {
  return await must(admin.from('order_confirmations').insert({
    account_id: account, customer_name: name, phone: '51900000111',
    product: 'Producto sintético', quantity: 1, price: 99, destination: 'Lima',
    seller_name: 'QA', confirmed_by_name: 'QA', request_key: requestKey, delivery_status: 'held',
  }).select('id').single())
}
const manual = await order('Olva Sintético', 'olva-int04-manual')
const shalom = await order('Shalom Sintético', 'olva-int04-shalom')
writeFileSync('scripts/qa/olva-int04/e2e/seed.json', JSON.stringify({
  account, supervisor, manual: manual.id, shalom: shalom.id, password,
  supervisorEmail: 'olva-supervisor@example.invalid',
  commercialEmail: 'olva-commercial@example.invalid',
  outsideEmail: 'olva-outside@example.invalid',
}))
