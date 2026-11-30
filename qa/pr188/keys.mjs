// Generates every credential for ONE run, into a directory outside the workspace. Prints only GitHub mask commands.
import { createHmac, randomBytes } from 'node:crypto'
import { writeFileSync } from 'node:fs'

const dir = process.argv[2]
if (!dir?.startsWith('/home/runner/work/_temp/')) throw new Error('refusing output directory')
const hex = (n) => randomBytes(n).toString('hex')
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url')
const jwtSecret = hex(32)
const jwt = (role) => {
  const body = `${b64({ alg: 'HS256', typ: 'JWT' })}.${b64({ role, iss: 'qa-ephemeral', exp: Math.floor(Date.now() / 1000) + 7200 })}`
  return `${body}.${createHmac('sha256', jwtSecret).update(body).digest('base64url')}`
}
const secrets = {
  QA_PG_PASSWORD: hex(24), QA_JWT_SECRET: jwtSecret, QA_ANON_KEY: jwt('anon'), QA_SERVICE_KEY: jwt('service_role'),
  QA_PASSWORD: hex(16), ENCRYPTION_KEY: hex(32), META_APP_SECRET: hex(32),
}
const app = {
  NEXT_PUBLIC_SUPABASE_URL: 'http://gw:8000', NEXT_PUBLIC_SUPABASE_ANON_KEY: secrets.QA_ANON_KEY,
  NEXT_PUBLIC_SITE_URL: 'http://app:3000', NEXT_PUBLIC_APP_LOCALE: 'es', SUPABASE_SERVICE_ROLE_KEY: secrets.QA_SERVICE_KEY,
  ENCRYPTION_KEY: secrets.ENCRYPTION_KEY, META_APP_SECRET: secrets.META_APP_SECRET, WHATSAPP_TEMPLATES_DRY_RUN: 'true',
  INKACLICK_ORDERS_ENABLED: 'false', SHALOM_TRACKING_ENABLED: 'false', SHALOM_CUSTOMER_MESSAGES_ENABLED: 'false',
  ORDERS_SHEETS_EXPORT_ENABLED: 'false', META_ADS_ENABLED: 'false', WHATSAPP_CALLING_ENABLED: 'false',
}
// Allow-list check: every URL the app receives points inside the isolated network.
for (const [k, v] of Object.entries(app)) {
  if (v.includes('://') && !['gw', 'app', 'appbase'].includes(new URL(v).hostname)) throw new Error(`external URL in ${k}`)
}
const lines = (o) => Object.entries(o).map(([k, v]) => `${k}=${v}`).join('\n') + '\n'
writeFileSync(`${dir}/qa.env`, lines(secrets), { mode: 0o600 })
writeFileSync(`${dir}/app.env`, lines(app), { mode: 0o600 })
for (const v of Object.values(secrets)) console.log(`::add-mask::${v}`)
