// Synthetic seed of the disposable Supabase (GitHub Actions runner only). Refuses any URL that is not loopback. No real data, no secrets.
import { createClient } from '@supabase/supabase-js'
import fs from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
const key = process.env.SUPABASE_SERVICE_ROLE_KEY
if (!url || !key || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('refusing: not the local disposable Supabase')
const admin = createClient(url, key, { auth: { persistSession: false } })
const must = async (p) => { const r = await p; if (r.error) throw new Error(JSON.stringify(r.error)); return r.data }
const PASSWORD = 'Qa-synthetic-Passw0rd!'

const mkUser = async (email) => {
  const { data, error } = await admin.auth.admin.createUser({ email, password: PASSWORD, email_confirm: true })
  if (error) throw error
  return data.user.id
}
const logiId = await mkUser('vd-logistics@example.invalid')
const commId = await mkUser('vd-commercial@example.invalid')

const profile = await must(admin.from('profiles').select('account_id').eq('user_id', logiId).single())
const accountId = profile.account_id
await must(admin.from('profiles').update({ operational_role: 'logistics', account_role: 'owner' }).eq('user_id', logiId))
// the commercial user joins the SAME account (so the 403 proves the role, not the account)
await must(admin.from('profiles').update({ account_id: accountId, account_role: 'agent', operational_role: 'commercial' }).eq('user_id', commId))
await must(admin.from('order_integration_settings').upsert({ account_id: accountId, confirm_enabled: true, logistics_mvp_enabled: true, multiproduct_enabled: true }, { onConflict: 'account_id' }))

const contact = await must(admin.from('contacts').insert({ user_id: logiId, account_id: accountId, phone: '51900000111', name: 'Cliente Sintetico' }).select('id').single())
const conv = await must(admin.from('conversations').insert({ user_id: logiId, account_id: accountId, contact_id: contact.id }).select('id').single())
const order = await must(
  admin
    .from('order_confirmations')
    .insert({
      account_id: accountId, conversation_id: conv.id, customer_name: 'Cliente Sintetico', phone: '51900000111', product: 'Producto sintetico', quantity: 1, price: 99,
      destination: 'Lima', seller_name: 'Vendedor', confirmed_by_name: 'Vendedor', request_key: 'vd-e2e-order-1', delivery_status: 'held',
    })
    .select('id')
    .single(),
)
fs.writeFileSync('scripts/qa/voucher-drafts/e2e/seed.json', JSON.stringify({ accountId, orderId: order.id, logiEmail: 'vd-logistics@example.invalid', commEmail: 'vd-commercial@example.invalid', password: PASSWORD }))
console.log('seeded', { accountId, orderId: order.id })
