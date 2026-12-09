#!/usr/bin/env node
// F3 release gate: offline and read-only. Prints blockers; never touches CI, DB or VPS.
// Evidence paths are not approvals. A human must verify each artifact/sign-off.
import { readFileSync } from 'node:fs'
const path = 'docs/operations/f3-full-scope-release-gates.json'
const document = JSON.parse(readFileSync(path, 'utf8'))
if (document.schema_version !== 1 || !Array.isArray(document.gates)) {
  console.error('F3_RELEASE_READINESS=INVALID_MANIFEST')
  process.exit(2)
}
const seen = new Set()
for (const g of document.gates) {
  if (!g.id || seen.has(g.id) || g.required !== true || typeof g.approved !== 'boolean' ||
    (g.approved && (typeof g.evidence !== 'string' || !g.evidence.trim()))) {
    console.error('F3_RELEASE_READINESS=INVALID_GATE')
    process.exit(2)
  }
  seen.add(g.id)
}
const blocked = document.gates.filter(g => !g.approved)
const result = {
  status: blocked.length ? 'NO-GO' : 'REQUIRES_INDEPENDENT_APPROVAL',
  // Even a completed local manifest cannot authorise production. This is a
  // developer/operator aid, NOT a verified GO or deployment command.
  gate_count: document.gates.length,
  blocked: blocked.map(({id,component,reason}) => ({id,component,reason})),
}
console.log(JSON.stringify(result, null, 2))
process.exitCode = blocked.length ? 1 : 0
