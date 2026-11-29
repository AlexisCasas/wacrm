import { test, expect } from '@playwright/test'
import { sql, openInbox } from './helpers.mjs'
test('Synthetic fixture: 30k conversations, 1600 orders', async () => {
  expect(sql("select (select count(*) from public.conversations where account_id=(select a from qa.ids))::text || ',' || (select count(*) from public.order_confirmations where account_id=(select a from qa.ids))::text")).toBe('30000,1600')
})
test('Inbox: HTTP performance p50/p95 with authenticated RLS', async ({ request }) => {
  const anon = process.env.QA_ANON_KEY
  const auth = await request.post('http://gw:8000/auth/v1/token?grant_type=password', { headers: { apikey: anon }, data: { email: 'logistica@qa.example.invalid', password: process.env.QA_PASSWORD } })
  expect(auth.status()).toBe(200)
  const token = (await auth.json()).access_token
  const headers = { apikey: anon, authorization: 'Bearer ' + token }
  const account = sql('select a from qa.ids')
  const cases = [
    { name: 'inbox_first_page', method: 'GET', url: 'http://gw:8000/rest/v1/conversations?select=id&account_id=eq.' + account + '&order=last_message_at.desc&limit=50' },
    { name: 'inbox_estado', url: 'http://gw:8000/rest/v1/rpc/inbox_conversations_by_order_state?select=id&limit=1000', data: { p_account_id: account, p_status: 'confirmed', p_financial: null } },
    { name: 'inbox_cobranza', url: 'http://gw:8000/rest/v1/rpc/inbox_conversations_by_order_state?select=id&limit=1000', data: { p_account_id: account, p_status: 'in_transit', p_financial: 'unpaid' } },
    { name: 'inbox_chips', url: 'http://gw:8000/rest/v1/rpc/inbox_conversation_order_states?select=conversation_id,ui_status&limit=500', data: { p_account_id: account, p_conversation_ids: null } }
  ]
  for (const c of cases) {
    const samples = []
    for (let i=0;i<10;i++) {
      const started = Date.now()
      const res = c.method === 'GET' ? await request.get(c.url, { headers }) : await request.post(c.url, { headers, data: c.data })
      const ms = Date.now()-started
      expect(res.status(), c.name + ' iteration ' + i).toBe(200)
      expect(Array.isArray(await res.json())).toBe(true)
      if(i>0) samples.push(ms)
    }
    samples.sort((a,b)=>a-b)
    const p95=samples[Math.ceil(samples.length*0.95)-1]
    console.log('QA_PERF', JSON.stringify({query:c.name, samples:samples.length, p50_ms:samples[Math.ceil(samples.length*0.5)-1], p95_ms:p95, max_ms:samples.at(-1), proposed_2s_slo_met:p95<2000}))
  }
})
test('Logistics first Inbox page renders', async ({ page }) => {
  const start = Date.now()
  await openInbox(page,'logistica')
  console.log('QA_PERF', JSON.stringify({query:'inbox_ui_first_visible',elapsed_ms:Date.now()-start}))
})
