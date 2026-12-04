// GitHub Actions diagnostics only. No network, application calls or source mutations.
import { readFileSync, appendFileSync } from 'node:fs'

const path = process.env.F3_VITEST_REPORT
let hint = 'report-unavailable'
try {
  const result = JSON.parse(readFileSync(path, 'utf8'))
  const failed = (result.testResults ?? []).filter((test) => test.status === 'failed')
  if (failed.length) {
    const file = String(failed[0].name ?? '').split(/[\\/]/).slice(-4).join('/')
    const failedTest = (failed[0].assertionResults ?? []).find((test) => test.status === 'failed')
    const title = failedTest?.title ? String(failedTest.title) : 'file-level-failure'
    hint = (file + ': ' + title).slice(0, 165)
  } else {
    hint = 'no-assertion-failure-in-report'
  }
} catch (error) {
  hint = 'report-unavailable'
}
hint = hint.replace(/[\r\n]/g, ' ').replace(/[^a-zA-Z0-9_.:/() -]/g, '_')
appendFileSync(process.env.GITHUB_OUTPUT, `hint=${hint}\n`)
console.log(`F3_VITEST_FAILURE_HINT=${hint}`)
