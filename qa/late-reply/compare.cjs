// Test by test: the branch must give exactly the result the production commit gives. Usage: node compare.cjs <base-dir> <branch-dir>
const fs = require('node:fs')
const read = (dir) => {
  const results = new Map()
  for (const suite of ['customer-reply', 'durable-wait', 'replace-waiting-run', 'subflow-exec']) {
    const report = JSON.parse(fs.readFileSync(`${dir}/${suite}.json`, 'utf8'))
    for (const file of report.testResults) for (const t of file.assertionResults) results.set(`${suite} :: ${t.fullName}`, t.status)
  }
  return results
}
const [base, head] = process.argv.slice(2).map(read)
const count = (m, s) => [...m.values()].filter((v) => v === s).length
console.log(`production commit: ${count(base, 'passed')} passed, ${count(base, 'failed')} failed, of ${base.size}`)
console.log(`this branch:       ${count(head, 'passed')} passed, ${count(head, 'failed')} failed, of ${head.size}`)
for (const [name, status] of base) if (status !== 'passed') console.log(`PRE-EXISTING ${status}: ${name}`)
const diffs = [...new Set([...base.keys(), ...head.keys()])].filter((k) => base.get(k) !== head.get(k))
for (const k of diffs) console.log(`DIFFERENT ${base.get(k)} -> ${head.get(k)}: ${k}`)
if (!count(base, 'passed') || diffs.length) process.exit(1)
console.log('IDENTICAL')
