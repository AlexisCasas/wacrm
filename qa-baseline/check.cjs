// prints the failed tests of a vitest JSON report and enforces the expected count
const fs = require('node:fs')
const [file, expected] = process.argv.slice(2)
const r = JSON.parse(fs.readFileSync(file, 'utf8'))
const failed = r.testResults.flatMap((f) => f.assertionResults.filter((a) => a.status === 'failed').map((a) => `${f.name.split('/src/')[1]} > ${a.fullName}`))
for (const x of failed) console.log('FAILED', x)
console.log(JSON.stringify({ total: r.numTotalTests, passed: r.numPassedTests, failed: r.numFailedTests, skipped: r.numPendingTests }))
if (failed.length !== Number(expected)) { console.error(`expected ${expected} failures, got ${failed.length}`); process.exit(1) }
