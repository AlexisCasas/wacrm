// Builds the publishable evidence from raw/. Secrets come from BOTH qa.env and app.env. Fails closed: if a secret
// source is missing or anything secret-looking survives, the whole evidence directory is deleted.
// results.json is never published (error logs can quote typed values); only test titles and statuses are.
import { readdirSync, readFileSync, rmSync, writeFileSync, existsSync } from 'node:fs'

const dir = process.argv[2]
const discard = (why) => {
  rmSync(`${dir}/evidence`, { recursive: true, force: true })
  console.error(`QA_REDACTION=FAILED: ${why}; evidence discarded`)
  process.exit(1)
}

const REQUIRED = {
  'qa.env': ['QA_PG_PASSWORD', 'QA_JWT_SECRET', 'QA_ANON_KEY', 'QA_SERVICE_KEY', 'QA_PASSWORD', 'ENCRYPTION_KEY', 'META_APP_SECRET'],
  'app.env': ['NEXT_PUBLIC_SUPABASE_ANON_KEY', 'SUPABASE_SERVICE_ROLE_KEY', 'ENCRYPTION_KEY', 'META_APP_SECRET'],
}
const secrets = new Set()
for (const [file, required] of Object.entries(REQUIRED)) {
  if (!existsSync(`${dir}/${file}`)) discard(`${file} missing`)
  const values = Object.fromEntries(readFileSync(`${dir}/${file}`, 'utf8').split('\n').filter(Boolean)
    .map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]))
  for (const name of required) if (!values[name] || values[name].length < 16) discard(`${name} missing in ${file}`)
  for (const [name, value] of Object.entries(values)) {
    if (!/PASSWORD|SECRET|KEY|TOKEN/.test(name)) continue
    secrets.add(value)
    secrets.add(Buffer.from(value).toString('base64').replace(/=+$/, ''))
    secrets.add(encodeURIComponent(value))
  }
}

const JWT = /eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/g
const patterns = [
  [JWT, '[redacted]'],
  [/base64-[A-Za-z0-9_+/=-]{16,}/g, '[redacted]'],
  [/postgres(ql)?:\/\/[^\s"']+/g, '[redacted]'],
  [/((?:authorization|apikey|set-cookie|cookie|refresh_token|access_token|password)["']?\s*[:=]\s*)[^\r\n]+/gi, '$1[redacted]'],
  [/(alter\s+role\s+\S+[^\n]*password\s+)'[^']*'/gi, "$1'[redacted]'"],
]
const clean = (text) => {
  for (const s of secrets) text = text.split(s).join('[redacted]')
  for (const [pattern, replacement] of patterns) text = text.replace(pattern, replacement)
  return text
}
const publish = (name, text) => {
  const out = clean(text)
  if ([...secrets].some((s) => out.includes(s)) || new RegExp(JWT.source).test(out)) discard(`a secret survived in ${name}`)
  writeFileSync(`${dir}/evidence/${name}`, out)
}

let published = 0
for (const name of readdirSync(`${dir}/raw`).filter((n) => /\.(log|txt)$/.test(n))) {
  publish(name, readFileSync(`${dir}/raw/${name}`, 'utf8'))
  published++
}
if (existsSync(`${dir}/raw/results.json`)) {
  const rows = []
  const walk = (suite) => {
    for (const spec of suite.specs ?? []) {
      for (const t of spec.tests ?? []) rows.push(`${t.results?.at(-1)?.status ?? 'not-run'}\t${t.results?.at(-1)?.duration ?? 0}ms\t${spec.title}`)
    }
    for (const child of suite.suites ?? []) walk(child)
  }
  try {
    for (const s of JSON.parse(readFileSync(`${dir}/raw/results.json`, 'utf8')).suites ?? []) walk(s)
  } catch {
    rows.push('results.json could not be parsed')
  }
  publish('summary.tsv', rows.join('\n') + '\n')
  published++
}
console.log(`QA_REDACTION=PASS files=${published}`)
