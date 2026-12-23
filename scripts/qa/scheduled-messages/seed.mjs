// Synthetic fixtures only. Refuses any non-loopback Supabase.
import { createClient } from '@supabase/supabase-js'
import { createCipheriv, randomBytes } from 'node:crypto'
import { writeFileSync } from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
if (!url || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('Expected a disposable loopback Supabase')
const admin = createClient(url, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } })
const must = async (q) => { const { data, error } = await q; if (error) throw new Error(JSON.stringify(error)); return data }
const password = 'Qa-synthetic-Passw0rd!'
const emails = { sup: 'qa-supervisor@example.invalid', logi: 'qa-logistics@example.invalid', comm: 'qa-commercial@example.invalid', out: 'qa-outsider@example.invalid' }
const names = { sup: 'Sofia Supervisora', logi: 'Luis Logistica', comm: 'Carla Comercial', out: 'Otra Cuenta' }
const ids = {}
for (const k of Object.keys(emails)) {
  const { data, error } = await admin.auth.admin.createUser({ email: emails[k], password, email_confirm: true, user_metadata: { full_name: names[k] } })
  if (error) throw error
  ids[k] = data.user.id
  await must(admin.from('profiles').update({ full_name: names[k] }).eq('user_id', ids[k]))
}
const account = (await must(admin.from('profiles').select('account_id').eq('user_id', ids.sup).single())).account_id
const outAccount = (await must(admin.from('profiles').select('account_id').eq('user_id', ids.out).single())).account_id
for (const [k, role] of [['logi', 'logistics'], ['comm', 'commercial']]) {
  await must(admin.from('profiles').update({ account_id: account, account_role: 'agent' }).eq('user_id', ids[k]))
  await must(admin.from('profiles').update({ operational_role: role }).eq('user_id', ids[k]))
}
for (const k of ['sup', 'out']) await must(admin.from('profiles').update({ account_role: 'owner', operational_role: 'supervisor' }).eq('user_id', ids[k]))
for (const a of [account, outAccount]) {
  await must(admin.from('order_integration_settings').upsert({ account_id: a, confirm_enabled: true, logistics_mvp_enabled: true, multiproduct_enabled: true }, { onConflict: 'account_id' }))
  await must(admin.from('order_payment_settings').upsert({ account_id: a, order_payments_enabled: true, activated_at: '2020-01-01T00:00:00Z' }, { onConflict: 'account_id' }))
}
const iv = randomBytes(12)
const c = createCipheriv('aes-256-gcm', Buffer.from(process.env.ENCRYPTION_KEY, 'hex'), iv)
const enc = Buffer.concat([c.update('synthetic-token-not-real', 'utf8'), c.final()])
await must(admin.from('whatsapp_config').insert({ account_id: account, user_id: ids.sup, phone_number_id: '100000000000001', access_token: `${iv.toString('hex')}:${enc.toString('hex')}:${c.getAuthTag().toString('hex')}` }))
writeFileSync('scripts/qa/scheduled-messages/seed.json', JSON.stringify({ account, outAccount, ids, emails, password, names }))
console.log('seed ok')
