// Merges Playwright JSON results, the two-session race lines and the SQL PASS notices into one matrix (job summary + artifact).
import fs from 'node:fs'
const rows = []
const dir = 'qa-results'
for (const file of fs.readdirSync(dir).filter((f) => f.endsWith('.json'))) {
  const walk = (suite) => {
    for (const s of suite.suites ?? []) walk(s)
    for (const spec of suite.specs ?? []) {
      const status = spec.tests.every((t) => t.results.every((r) => r.status === 'passed')) ? 'PASS' : 'FAIL'
      const error = spec.tests.flatMap((t) => t.results).map((r) => r.error?.message ?? '').find(Boolean) ?? ''
      rows.push({ source: `browser/API (${file.replace('.json', '')})`, status, title: spec.title, error: error.replace(/\u001b\[[0-9;]*m/g, '').split('\n').slice(0, 3).join(' ').slice(0, 220) })
    }
  }
  const json = JSON.parse(fs.readFileSync(`${dir}/${file}`, 'utf8'))
  for (const s of json.suites ?? []) walk(s)
}
const read = (f) => (fs.existsSync(f) ? fs.readFileSync(f, 'utf8').split('\n').filter(Boolean) : [])
for (const line of read(`${dir}/races.txt`)) { const [id, status, what] = line.split('|'); rows.push({ source: 'two DB sessions', status, title: `${id} ${what}`, error: '' }) }
for (const line of read(`${dir}/sql.log`)) { const m = line.match(/NOTICE: +PASS (.*)$/); if (m) rows.push({ source: 'SQL', status: 'PASS', title: m[1], error: '' }) }
for (const line of read(`${dir}/steps.txt`)) { const [name, status] = line.split('|'); rows.push({ source: 'step', status, title: name, error: '' }) }

const ids = [...Array.from({ length: 18 }, (_, i) => `VRQ-${String(i + 1).padStart(2, '0')}`), ...Array.from({ length: 6 }, (_, i) => `F-0${i + 1}`)]
const covers = (title, id) => title.replace(/-/g, '').includes(id.replace(/-/g, ''))
const out = ['# SHALOM-VR QA-01 + QA-02 + QA-03', '', `SHA \`${process.env.GITHUB_SHA ?? 'local'}\``, '', '| Caso | Resultado | Pruebas |', '|---|---|---|']
for (const id of ids) {
  const hit = rows.filter((r) => covers(r.title, id))
  out.push(`| ${id} | ${!hit.length ? 'SIN EVIDENCIA' : hit.every((r) => r.status === 'PASS') ? 'PASS' : 'FAIL'} | ${hit.filter((r) => r.status === 'PASS').length}/${hit.length} |`)
}
out.push('', '| Prueba | Origen | Resultado | Detalle |', '|---|---|---|---|')
for (const r of rows) out.push(`| ${r.title.replace(/\|/g, '/')} | ${r.source} | ${r.status} | ${r.error.replace(/\|/g, '/')} |`)
const text = out.join('\n') + '\n'
fs.writeFileSync(`${dir}/matrix.md`, text)
if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, text)
const failed = rows.filter((r) => r.status !== 'PASS')
const missing = ids.filter((id) => !rows.some((r) => covers(r.title, id)))
console.log(text)
console.log(`MATRIX: ${rows.length - failed.length}/${rows.length} PASS; missing: ${missing.join(',') || 'none'}`)
process.exit(failed.length || missing.length ? 1 : 0)
