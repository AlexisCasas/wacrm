// A signed Meta status webhook against the local app, and a wait until the durable inbox has processed it. Synthetic secret, loopback only.
const { createHmac } = require('node:crypto')
const { execFileSync } = require('node:child_process')

const sql = (s) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: s, encoding: 'utf8' }).trim()

async function metaStatus(wamid, status, send = fetch) {
  const raw = JSON.stringify({
    object: 'whatsapp_business_account',
    entry: [{ id: '999', changes: [{ field: 'messages', value: {
      messaging_product: 'whatsapp', metadata: { display_phone_number: '51900000000', phone_number_id: '990000000001' },
      statuses: [{ id: wamid, status, timestamp: String(Math.floor(Date.now() / 1000)), recipient_id: '51998880001',
        ...(status === 'failed' ? { errors: [{ code: 131026, title: 'Message undeliverable' }] } : {}) }],
    } }] }],
  })
  const before = Number(sql(`select count(*) from public.whatsapp_webhook_inbox where state = 'processed'`))
  const res = await send('http://127.0.0.1:3100/api/whatsapp/webhook', {
    method: 'POST', body: raw,
    headers: { 'content-type': 'application/json', 'x-hub-signature-256': 'sha256=' + createHmac('sha256', process.env.META_APP_SECRET).update(raw).digest('hex') },
  })
  if (res.status !== 200) throw new Error('webhook refused: ' + res.status)
  for (let i = 0; i < 100; i++) {
    if (Number(sql(`select count(*) from public.whatsapp_webhook_inbox where state = 'processed'`)) > before) return
    await new Promise((r) => setTimeout(r, 200))
  }
  throw new Error('webhook not processed')
}
module.exports = { metaStatus, sql }
