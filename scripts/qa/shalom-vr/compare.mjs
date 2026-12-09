// Regression verdict: anything that passes on production (baseline) and does not pass on the integration is a FAIL.
import fs from 'node:fs'
const load = (side) => {
  const map = new Map()
  for (const line of fs.readFileSync(`${side}/sql.txt`, 'utf8').split('\n').filter(Boolean)) { const [name, status] = line.split('|'); map.set(`sql · ${name}`, status === 'PASS' ? 'passed' : 'failed') }
  const v = JSON.parse(fs.readFileSync(`${side}/vitest.json`, 'utf8'))
  for (const file of v.testResults) {
    const path = file.name.replace(/^.*?\/(src\/)/, '$1')
    if (!file.assertionResults.length && file.status === 'failed') map.set(`${path} · (file)`, 'failed')
    for (const t of file.assertionResults) map.set(`${path} · ${t.fullName}`, t.status)
  }
  for (const line of fs.readFileSync(`${side}/static.txt`, 'utf8').split('\n').filter(Boolean)) { const [name, status] = line.split('|'); map.set(`static · ${name}`, status === 'PASS' ? 'passed' : 'failed') }
  return map
}
const base = load('baseline'); const head = load('integration')
const areas = [['Comercial', /commercial|payment-pending|pipeline|confirmed|contacts|inbox|quick-repl/i], ['Flows', /flows?\b|\/flows\/|automation/i], ['WhatsApp', /whatsapp|webhook|template|broadcast|calling/i],
  ['Pagos', /payment/i], ['Embalaje', /packaging|pack-skip/i], ['Tracking', /shalom|shipment|tracking|olva|carrier/i], ['Total', /./]]
const out = [`# Regresión: producción (${(process.env.PROD_SHA ?? '').slice(0, 8)}) vs comparado`, '', '| Área | Producción pasa/total | Integración pasa/total | Regresiones |', '|---|---|---|---|']
const regressions = [...base].filter(([k, s]) => s === 'passed' && head.get(k) !== 'passed').map(([k]) => k)
const fresh = [...head].filter(([k, s]) => !base.has(k) && s === 'failed').map(([k]) => k)
const pass = (m, re) => { const e = [...m].filter(([k]) => re.test(k)); return `${e.filter(([, s]) => s === 'passed').length}/${e.length}` }
for (const [name, re] of areas) out.push(`| ${name} | ${pass(base, re)} | ${pass(head, re)} | ${[...regressions, ...fresh].filter((k) => re.test(k)).length} |`)
const both = [...head].filter(([k, s]) => s === 'failed' && base.get(k) === 'failed').map(([k]) => k)
for (const [title, list] of [['Regresiones (pasaban en producción)', regressions], ['Pruebas nuevas que fallan', fresh], ['Fallan igual en producción (previas)', both]]) {
  out.push('', `## ${title}: ${list.length}`, ...list.slice(0, 80).map((k) => `- ${k}`))
}
const text = out.join('\n') + '\n'
fs.writeFileSync('regression.md', text)
if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, text)
console.log(text)
process.exit(regressions.length || fresh.length ? 1 : 0)
